//! `marlin _keep <dir> -- <argv…>`: the keeper of one guest invocation
//! (`claude -p`, `codex app-server`). It starts the guest and outlives the
//! daemon that asked for it, so a daemon restart (graceful handover) or a
//! daemon crash does not end the guest's turn.
//!
//! Everything the guest says is journaled in `dir`, and everything said to it:
//!
//!   out   the guest's stdout, byte for byte
//!   err   its stderr
//!   in    what the daemon sent, as protocol lines (tag byte, payload)
//!   exit  its exit status ("exited N" or "signal N"), once it has ended
//!
//! and its socket, for one daemon at a time, is `socketPath(dir)`.
//!
//! A daemon reads `out` from the start and follows it; the socket only tells
//! it when there is more (`d`) and when the guest has ended (`x`), so a
//! successor rebuilds its view by replaying the journal, then follows live.
//! On connect the keeper sends `p<guest pid>\n` first.
//!
//! Daemon → keeper, one line each: `w<bytes>\n` writes `<bytes>\n` to the
//! guest's stdin (`s` the same, marking a steering message, which a
//! replaying daemon must not send again); `c\n` closes the guest's stdin.
//! A daemon that disconnects without `c` leaves stdin open for the next.
//!
//! The keeper exits once the guest has ended and its output is journaled.
//! It never deletes `dir`: the daemon that finishes the turn does.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const out_name = "out";
pub const err_name = "err";
pub const in_name = "in";
pub const exit_name = "exit";
pub const socket_name = "s";

pub const tag_write: u8 = 'w';
pub const tag_steer: u8 = 's';
pub const tag_close: u8 = 'c';
pub const note_data: u8 = 'd';
pub const note_exit: u8 = 'x';

/// Most bytes of one daemon → keeper line.
const max_line_bytes: usize = 64 * 1024 * 1024;

const Keeper = struct {
    io: Io,
    dir: []const u8,
    /// The connected daemon's socket, or -1. Guarded by `client_mutex` across
    /// writes, shutdown, and close so a closed fd can never be reused under a
    /// racing `note()` write.
    client_mutex: Io.Mutex = .init,
    client: i32 = -1,
    /// Guarded by `stdin_mutex` across writes and close so a concurrent
    /// closeStdin() cannot close or reuse the fd mid-write.
    stdin_mutex: Io.Mutex = .init,
    stdin_fd: i32 = -1,
    in_journal: std.posix.fd_t = -1,
    ended: std.atomic.Value(bool) = .init(false),
    active_serves: std.atomic.Value(usize) = .init(0),
    pid: std.posix.pid_t = 0,

    /// One byte to the daemon, if one is listening; non-blocking so a stalled
    /// daemon never blocks journal copying. A full or closed socket loses
    /// nothing, since the daemon reads the journal itself.
    fn note(self: *Keeper, byte: u8) void {
        self.client_mutex.lockUncancelable(self.io);
        defer self.client_mutex.unlock(self.io);
        const fd = self.client;
        if (fd < 0) return;
        _ = std.c.send(fd, @ptrCast(&byte), 1, std.c.MSG.DONTWAIT);
    }

    fn shutdownClient(self: *Keeper) void {
        self.client_mutex.lockUncancelable(self.io);
        defer self.client_mutex.unlock(self.io);
        const prior = self.client;
        if (prior >= 0) _ = std.c.shutdown(prior, std.c.SHUT.RDWR);
    }

    fn closeStdin(self: *Keeper) void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);
        const fd = self.stdin_fd;
        if (fd >= 0) {
            self.stdin_fd = -1;
            _ = std.c.close(fd);
        }
    }

    fn writeStdin(self: *Keeper, bytes: []const u8) void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);
        const fd = self.stdin_fd;
        if (fd < 0) return;
        writeAll(fd, bytes) catch {
            self.stdin_fd = -1;
            _ = std.c.close(fd);
        };
    }
};

/// Keep 64 KiB reads for bursts without touching 64 KiB of stack on each
/// of three threads. Raw pages skip the allocator's safety-mode fill.
/// Only bytes initialized by read(2) are consumed. A mapping failure
/// reduces the chunk size but must never stop draining a guest pipe.
const ReadBuffer = struct {
    const capacity = 64 * 1024;
    const pages = std.heap.page_allocator;
    mapped: ?[*]u8,
    fallback: [4096]u8 = undefined,

    fn init() ReadBuffer {
        return .{ .mapped = pages.rawAlloc(capacity, .@"1", @returnAddress()) };
    }

    fn bytes(self: *ReadBuffer) []u8 {
        return if (self.mapped) |ptr| ptr[0..capacity] else &self.fallback;
    }

    fn deinit(self: *ReadBuffer) void {
        if (self.mapped) |ptr| pages.rawFree(ptr[0..capacity], .@"1", @returnAddress());
    }
};

const Copy = struct {
    keeper: *Keeper,
    from: std.posix.fd_t,
    to: std.posix.fd_t,

    fn run(c: *Copy) void {
        var storage = ReadBuffer.init();
        defer storage.deinit();
        const buf = storage.bytes();
        while (true) {
            const n = std.c.read(c.from, buf.ptr, buf.len);
            if (n < 0) {
                if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                return;
            }
            if (n == 0) return;
            writeAll(c.to, buf[0..@intCast(n)]) catch return;
            c.keeper.note(note_data);
        }
    }
};

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

fn openJournal(dir: []const u8, name: []const u8) !std.posix.fd_t {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0);
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.JournalOpenFailed;
    return fd;
}

/// The keeper's socket: `/tmp/marlin-<uid>/k-<journal dir name>`. Sockets
/// live apart from the journals because a Unix socket path is short (104
/// bytes on macOS) and a state directory need not be. The folder is the
/// user's alone (0700, owned by them), as tmux keeps its sockets.
pub fn socketPath(buf: []u8, dir: []const u8) ![:0]const u8 {
    const uid = std.c.getuid();
    var folder_buf: [64]u8 = undefined;
    const folder = try std.fmt.bufPrintSentinel(&folder_buf, "/tmp/marlin-{d}", .{uid}, 0);
    if (std.c.mkdir(folder, 0o700) != 0 and std.c._errno().* != @backingInt(std.c.E.EXIST)) return error.SocketDirUnavailable;
    const st = lstatOwnerMode(folder) orelse return error.SocketDirUnavailable;
    if ((st.mode & std.c.S.IFMT) != std.c.S.IFDIR or st.uid != uid or (st.mode & 0o077) != 0) return error.SocketDirUnsafe;
    const path = try std.fmt.bufPrintSentinel(buf, "{s}/k-{s}", .{ folder, std.fs.path.basename(dir) }, 0);
    if (path.len >= @typeInfo(@FieldType(std.c.sockaddr.un, "path")).array.len) return error.NameTooLong;
    return path;
}

/// Owner and mode of `path` itself, not of a symlink's target. Linux libc
/// has statx where the BSDs have fstatat.
fn lstatOwnerMode(path: [:0]const u8) ?struct { uid: std.c.uid_t, mode: u32 } {
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(std.c.AT.FDCWD, path, std.c.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &stx) != 0) return null;
        return .{ .uid = stx.uid, .mode = stx.mode };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &st, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .uid = st.uid, .mode = st.mode };
}

fn listen(dir: []const u8) !std.posix.fd_t {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try socketPath(&path_buf, dir);
    _ = std.c.unlink(path);
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return error.BindFailed;
    if (std.c.listen(fd, 4) != 0) return error.ListenFailed;
    return fd;
}

/// Serve one daemon connection: greet with the pid, then forward its lines.
fn serve(k: *Keeper, fd: std.posix.fd_t) void {
    defer _ = k.active_serves.fetchSub(1, .acq_rel);
    defer {
        k.client_mutex.lockUncancelable(k.io);
        if (k.client == fd) k.client = -1;
        _ = std.c.close(fd);
        k.client_mutex.unlock(k.io);
    }
    var greet_buf: [32]u8 = undefined;
    const greet = std.fmt.bufPrint(&greet_buf, "p{d}\n", .{k.pid}) catch return;
    writeAll(fd, greet) catch return;
    k.client_mutex.lockUncancelable(k.io);
    k.client = fd;
    // Ended while it connected: send the exit note under the lock so it
    // cannot be missed or reordered ahead of the greeting.
    if (k.ended.load(.acquire)) {
        const byte = note_exit;
        _ = std.c.send(fd, @ptrCast(&byte), 1, std.c.MSG.DONTWAIT);
    }
    k.client_mutex.unlock(k.io);
    var commands = CommandBuffer{};
    defer commands.deinit();
    var storage = ReadBuffer.init();
    defer storage.deinit();
    const buf = storage.bytes();
    while (true) {
        const n = std.c.read(fd, buf.ptr, buf.len);
        if (n < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
            return;
        }
        if (n == 0) return;
        commands.feed(buf[0..@intCast(n)], k, command) catch return;
    }
}

/// Commands usually fit in one socket read. Only a fragmented line needs
/// storage. Use pages so releasing an oversized line also returns its memory
/// to the OS for the rest of the guest's lifetime.
pub const CommandBuffer = struct {
    const pages = std.heap.page_allocator;
    partial: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *CommandBuffer) void {
        self.partial.deinit(pages);
    }

    /// The callback consumes the line synchronously, including its newline.
    pub fn feed(self: *CommandBuffer, chunk: []const u8, ctx: anytype, comptime consume: fn (@TypeOf(ctx), []const u8) void) !void {
        var rest = chunk;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const end = rest[0 .. nl + 1];
            rest = rest[nl + 1 ..];
            if (self.partial.items.len == 0) {
                consume(ctx, end);
                continue;
            }
            try self.partial.appendSlice(pages, end);
            consume(ctx, self.partial.items);
            if (self.partial.capacity > ReadBuffer.capacity)
                self.partial.clearAndFree(pages)
            else
                self.partial.clearRetainingCapacity();
        }
        if (self.partial.items.len + rest.len > max_line_bytes) return error.CommandTooLong;
        try self.partial.appendSlice(pages, rest);
    }
};

fn command(k: *Keeper, line: []const u8) void {
    if (line.len < 2) return;
    writeAll(k.in_journal, line) catch {};
    switch (line[0]) {
        tag_write, tag_steer => k.writeStdin(line[1..]),
        tag_close => k.closeStdin(),
        else => {},
    }
}

const Accept = struct {
    keeper: *Keeper,
    listen_fd: std.posix.fd_t,

    fn run(a: *Accept) void {
        while (!a.keeper.ended.load(.acquire)) {
            var pfd = [_]std.c.pollfd{.{ .fd = a.listen_fd, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&pfd, 1, 100);
            if (ready <= 0) continue;
            if (a.keeper.ended.load(.acquire)) return;
            const fd = std.c.accept(a.listen_fd, null, null);
            if (fd < 0) {
                if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                return;
            }
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            // One daemon at a time: a newer connection is the successor.
            a.keeper.shutdownClient();
            _ = a.keeper.active_serves.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, serve, .{ a.keeper, fd }) catch {
                _ = a.keeper.active_serves.fetchSub(1, .acq_rel);
                _ = std.c.close(fd);
                continue;
            };
            t.detach();
        }
    }
};

pub fn run(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8) !u8 {
    if (args.len < 3 or !std.mem.eql(u8, args[1], "--")) {
        std.log.err("usage: marlin _keep <dir> -- <argv…> (internal)", .{});
        return 2;
    }
    const dir = args[0];
    const argv = args[2..];
    // Its own session: the daemon's terminal, process group and exit are
    // not this process's business.
    _ = std.c.setsid();

    var k = Keeper{ .io = io, .dir = dir };
    const out_fd = try openJournal(dir, out_name);
    defer _ = std.c.close(out_fd);
    const err_fd = try openJournal(dir, err_name);
    defer _ = std.c.close(err_fd);
    k.in_journal = try openJournal(dir, in_name);
    defer _ = std.c.close(k.in_journal);
    const listen_fd = try listen(dir);
    defer {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (socketPath(&path_buf, dir)) |path| _ = std.c.unlink(path) else |_| {}
        _ = std.c.close(listen_fd);
    }

    const argv_owned = try gpa.alloc([]const u8, argv.len);
    defer gpa.free(argv_owned);
    for (argv, argv_owned) |a, *o| o.* = a;
    var child = std.process.spawn(io, .{
        .argv = argv_owned,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        const text = std.fmt.allocPrint(gpa, "spawn failed: {t}\n", .{err}) catch "spawn failed\n";
        writeAll(err_fd, text) catch {};
        writeExit(dir, "exited 127");
        // Readiness after the journals say why: the daemon reads them.
        _ = std.c.write(1, "R", 1);
        return 1;
    };
    k.pid = child.id.?;
    k.stdin_fd = child.stdin.?.handle;
    child.stdin = null;
    var child_reaped = false;
    errdefer if (!child_reaped) {
        k.closeStdin();
        _ = std.c.kill(-k.pid, .KILL);
        _ = child.wait(io) catch {};
    };

    var out_copy = Copy{ .keeper = &k, .from = child.stdout.?.handle, .to = out_fd };
    var err_copy = Copy{ .keeper = &k, .from = child.stderr.?.handle, .to = err_fd };
    const out_thread = try std.Thread.spawn(.{}, Copy.run, .{&out_copy});
    errdefer {
        k.closeStdin();
        _ = std.c.kill(-k.pid, .KILL);
        out_thread.join();
    }
    const err_thread = try std.Thread.spawn(.{}, Copy.run, .{&err_copy});
    errdefer {
        k.closeStdin();
        _ = std.c.kill(-k.pid, .KILL);
        err_thread.join();
    }
    var acceptor = Accept{ .keeper = &k, .listen_fd = listen_fd };
    const accept_thread = try std.Thread.spawn(.{}, Accept.run, .{&acceptor});

    // Ready: the socket listens and the guest runs. Nothing more goes to
    // stdout, which the daemon closes after this byte.
    _ = std.c.write(1, "R", 1);
    _ = std.c.close(1);

    out_thread.join();
    err_thread.join();
    const term = child.wait(io) catch std.process.Child.Term{ .unknown = 0 };
    child_reaped = true;
    var status_buf: [32]u8 = undefined;
    const status = switch (term) {
        .exited => |code| std.fmt.bufPrint(&status_buf, "exited {d}", .{code}) catch "exited 255",
        .signal => |sig| std.fmt.bufPrint(&status_buf, "signal {d}", .{@backingInt(sig)}) catch "signal 0",
        else => "exited 255",
    };
    writeExit(dir, status);
    k.closeStdin();
    k.ended.store(true, .release);
    k.note(note_exit);
    k.shutdownClient();
    accept_thread.join();
    while (k.active_serves.load(.acquire) > 0) {
        k.shutdownClient();
        io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    // The connected daemon reads `x` and the rest of the journal itself;
    // defers unlink the socket and close the listener and journal fds.
    return 0;
}

/// `exit` appears whole (written aside, renamed into place).
fn writeExit(dir: []const u8, status: []const u8) void {
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}/{s}.tmp", .{ dir, exit_name }, 0) catch return;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir, exit_name }, 0) catch return;
    const fd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return;
    writeAll(fd, status) catch {};
    _ = std.c.close(fd);
    _ = std.c.rename(tmp, path);
}

/// Parse an `exit` file: the exit code, or null for a signal or garbage.
pub fn parseExit(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \n");
    if (!std.mem.startsWith(u8, trimmed, "exited ")) return null;
    return std.fmt.parseInt(i64, trimmed["exited ".len..], 10) catch null;
}
