//! Experimental shell tab (`!!`): interactive shells on pseudo-terminals.
//!
//! The dispatcher thread spawns and closes shells; one reader thread per
//! shell polls the PTY master, hands output to the sink, and reaps the shell
//! when it exits. Output the consumer has not acknowledged past `ack_window`
//! pauses the reader, so a runaway program cannot outrun the daemon.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const c = std.c;

/// Unacknowledged output after which the reader stops draining the PTY.
pub const ack_window: usize = 1024 * 1024;
/// Maximum bytes buffered waiting for a stalled PTY to accept input.
pub const max_write_queue: usize = 256 * 1024;
const read_chunk: usize = 16 * 1024;
/// Poll timeout: how quickly the reader notices closing or a shell exit
/// that leaves the PTY held open by a background job.
const poll_ms: c_int = 100;
/// Output counts as settled after this much quiet...
pub const settle_quiet_ms: i64 = 1_000;
/// ...but settles at most this often, and at least this often while a
/// program keeps writing without pause.
pub const settle_interval_ms: i64 = 10_000;

const tiocswinsz: c_ulong = if (builtin.os.tag == .linux) std.os.linux.T.IOCSWINSZ else 0x80087467;
const tiocsctty: c_ulong = if (builtin.os.tag == .linux) std.os.linux.T.IOCSCTTY else 0x20007461;

extern "c" fn posix_openpt(oflag: c.O) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
extern "c" fn fork() c.pid_t;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn tcgetpgrp(fd: c_int) c.pid_t;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;

pub const Status = struct { code: ?i32 = null, signal: ?i32 = null };

pub const max_path = 1024;

/// A process's command line, arguments joined by spaces and cut to fit
/// `buf`; null when the OS will not say.
pub fn processCommand(gpa: std.mem.Allocator, pid: c.pid_t, buf: []u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {
            // KERN_PROCARGS2: argc, the executable path, NUL padding, then
            // argc NUL-terminated arguments, then the environment.
            const raw = gpa.alloc(u8, 1024 * 1024) catch return null;
            defer gpa.free(raw);
            var mib = [3]c_int{ 1, 49, pid }; // CTL_KERN, KERN_PROCARGS2
            var size: usize = raw.len;
            if (c.sysctl(&mib, mib.len, raw.ptr, &size, null, 0) != 0 or size < @sizeOf(c_int)) return null;
            const argc: usize = @intCast(@max(0, std.mem.readInt(c_int, raw[0..@sizeOf(c_int)], builtin.cpu.arch.endian())));
            var rest = raw[@sizeOf(c_int)..size];
            const exe_end = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
            rest = rest[exe_end..];
            while (rest.len > 0 and rest[0] == 0) rest = rest[1..];
            var args = std.mem.splitScalar(u8, rest, 0);
            return joinArgs(&args, argc, buf);
        },
        .linux => {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
            const fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (fd < 0) return null;
            defer _ = c.close(fd);
            var raw: [4096]u8 = undefined;
            const n = c.read(fd, &raw, raw.len);
            if (n <= 0) return null;
            var args = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw[0..@intCast(n)], "\x00"), 0);
            return joinArgs(&args, std.math.maxInt(usize), buf);
        },
        else => return null,
    }
}

fn joinArgs(args: *std.mem.SplitIterator(u8, .scalar), argc: usize, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        const arg = args.next() orelse break;
        if (len > 0 and len < buf.len) {
            buf[len] = ' ';
            len += 1;
        }
        const n = @min(arg.len, buf.len - len);
        @memcpy(buf[len..][0..n], arg[0..n]);
        len += n;
        if (len == buf.len) break;
    }
    return if (len == 0) null else buf[0..len];
}

/// A process's current working directory, from the OS.
pub fn processDir(pid: c.pid_t, buf: *[max_path]u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {
            // struct proc_vnodepathinfo: the cwd's vnode_info_path (a 152-byte
            // vnode_info, then a MAXPATHLEN path), then the root directory's.
            const vnode_info_size = 152;
            const pathinfo_size = 2 * (vnode_info_size + max_path);
            var info: [pathinfo_size]u8 align(8) = undefined;
            const PROC_PIDVNODEPATHINFO = 9;
            if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, pathinfo_size) != pathinfo_size) return null;
            const path = std.mem.sliceTo(info[vnode_info_size..][0..max_path], 0);
            if (path.len == 0) return null;
            @memcpy(buf[0..path.len], path);
            return buf[0..path.len];
        },
        .linux => {
            var link_buf: [64]u8 = undefined;
            const link = std.fmt.bufPrintSentinel(&link_buf, "/proc/{d}/cwd", .{pid}, 0) catch return null;
            const n = c.readlink(link, buf, buf.len);
            if (n <= 0) return null;
            return buf[0..@intCast(n)];
        },
        else => return null,
    }
}

/// Callbacks run on the shell's reader thread.
pub const Sink = struct {
    ctx: *anyopaque,
    output: *const fn (ctx: *anyopaque, shell: *Shell, bytes: []const u8) void,
    exited: *const fn (ctx: *anyopaque, shell: *Shell, status: Status) void,
    /// Output has gone quiet since the last call (see settle_quiet_ms), a
    /// moment to save the shell's state. Never more often than
    /// settle_interval_ms.
    settled: ?*const fn (ctx: *anyopaque, shell: *Shell) void = null,
    foreground_check: ?*const fn (ctx: *anyopaque, shell: *Shell) void = null,
};

pub const Options = struct {
    /// Executable to run, and its argv (argv[0] included).
    path: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    environ: *const std.process.Environ.Map,
    size: Winsize,
};

pub const Winsize = struct {
    cols: u16,
    rows: u16,
    /// Pixel size of the whole grid; zero when unknown.
    width_px: u32 = 0,
    height_px: u32 = 0,
};

pub const Shell = struct {
    gpa: std.mem.Allocator,
    io: Io,
    id: u64,
    master: c_int,
    pid: c.pid_t,
    sink: Sink,
    thread: ?std.Thread = null,
    closing: std.atomic.Value(bool) = .init(false),
    reaped: std.atomic.Value(bool) = .init(false),
    check_foreground: std.atomic.Value(bool) = .init(false),
    unacked: std.atomic.Value(usize) = .init(0),
    /// Taken over from a predecessor daemon (handover.zig): the shell is not
    /// our child, so its exit is noticed but its status is unknown.
    adopted: bool = false,
    /// Non-blocking PTY write queue drained on POLLOUT by `readLoop`, plus a
    /// self-pipe to wake `poll()` when input is queued or the shell closes.
    write_mutex: Io.Mutex = .init,
    write_queue: std.ArrayList(u8) = .empty,
    wake: [2]c_int = .{ -1, -1 },

    pub fn spawn(gpa: std.mem.Allocator, io: Io, id: u64, opts: Options, sink: Sink) !*Shell {
        // Everything the child needs is prepared before fork: between fork
        // and exec only async-signal-safe calls are allowed.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const path_z = try arena.dupeSentinel(u8, opts.path, 0);
        const cwd_z = try arena.dupeSentinel(u8, opts.cwd, 0);
        const argv_z = try arena.allocSentinel(?[*:0]const u8, opts.argv.len, null);
        for (opts.argv, argv_z) |arg, *slot| slot.* = try arena.dupeSentinel(u8, arg, 0);
        const envp_z = try environBlock(arena, opts.environ);

        const master = posix_openpt(.{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (master < 0) return error.PtyUnavailable;
        errdefer _ = c.close(master);
        if (grantpt(master) != 0 or unlockpt(master) != 0) return error.PtyUnavailable;
        _ = c.fcntl(master, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        setNonBlocking(master);
        // macOS rejects terminal ioctls on the master until a slave is open,
        // so the parent opens it, sizes the terminal, and hands it to the
        // child, which makes it its controlling terminal.
        const slave = c.open(ptsname(master) orelse return error.PtyUnavailable, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        if (slave < 0) return error.PtyUnavailable;
        defer _ = c.close(slave);
        setWinsize(master, opts.size);

        var wake: [2]c_int = .{ -1, -1 };
        if (c.pipe(&wake) != 0) return error.PtyUnavailable;
        errdefer closeWake(wake);
        for (wake) |fd| {
            _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            setNonBlocking(fd);
        }

        const pid = fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            closeWake(wake);
            childExec(master, slave, cwd_z, path_z, argv_z, envp_z);
        }

        const self = gpa.create(Shell) catch |err| {
            _ = c.kill(-pid, .KILL);
            _ = c.waitpid(pid, null, 0);
            return err;
        };
        self.* = .{ .gpa = gpa, .io = io, .id = id, .master = master, .pid = pid, .sink = sink, .wake = wake };
        self.thread = std.Thread.spawn(.{}, readLoop, .{self}) catch |err| {
            self.thread = null;
            self.destroy();
            return err;
        };
        return self;
    }

    /// A shell a predecessor daemon started, its PTY master inherited at
    /// `master`. The master must not cross exec again: tools this daemon
    /// spawns would hold the terminal open.
    pub fn adopt(gpa: std.mem.Allocator, io: Io, id: u64, master: c_int, pid: c.pid_t, sink: Sink) !*Shell {
        _ = c.fcntl(master, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        setNonBlocking(master);
        var wake: [2]c_int = .{ -1, -1 };
        if (c.pipe(&wake) != 0) return error.PtyUnavailable;
        errdefer closeWake(wake);
        for (wake) |fd| {
            _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            setNonBlocking(fd);
        }
        const self = try gpa.create(Shell);
        self.* = .{ .gpa = gpa, .io = io, .id = id, .master = master, .pid = pid, .sink = sink, .adopted = true, .wake = wake };
        self.thread = std.Thread.spawn(.{}, readLoop, .{self}) catch |err| {
            gpa.destroy(self);
            return err;
        };
        return self;
    }

    /// Stop reading without touching the shell: unread output stays in the
    /// PTY for whoever reads next. Dispatcher only.
    pub fn pauseReader(self: *Shell) void {
        self.closing.store(true, .release);
        self.nudge();
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.closing.store(false, .release);
    }

    /// Read again after pauseReader (a handover that did not happen).
    pub fn resumeReader(self: *Shell) !void {
        if (self.thread != null) return;
        self.thread = try std.Thread.spawn(.{}, readLoop, .{self});
    }

    /// Let go of a shell a successor daemon now owns: stop reading, close
    /// this process's copy of the master, and free. The shell keeps running.
    pub fn release(self: *Shell) void {
        self.pauseReader();
        _ = c.close(self.master);
        closeWake(self.wake);
        self.write_queue.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Hang up the shell, stop the reader, reap, and free. Dispatcher only.
    pub fn destroy(self: *Shell) void {
        self.closing.store(true, .release);
        self.nudge();
        if (!self.reaped.load(.acquire)) {
            if (self.adopted) {
                // Not our child: never SIGKILL by stored pid (PID reuse risk).
                // Only SIGHUP the PTY's live foreground group while the master
                // fd is still open; closing the master below sends kernel HUP.
                const fg = tcgetpgrp(self.master);
                if (fg > 0) _ = c.kill(-fg, .HUP);
            } else {
                _ = c.kill(-self.pid, .HUP);
            }
        }
        if (self.thread) |thread| thread.join();
        _ = c.close(self.master);
        closeWake(self.wake);
        self.write_queue.deinit(self.gpa);
        if (!self.adopted and !self.reaped.load(.acquire)) {
            // The reader is gone, so reaping here cannot race it. A shell
            // that ignores SIGHUP gets SIGKILL rather than a stuck daemon.
            if (c.waitpid(self.pid, null, c.W.NOHANG) != self.pid) {
                _ = c.kill(-self.pid, .KILL);
                _ = c.waitpid(self.pid, null, 0);
            }
        }
        self.gpa.destroy(self);
    }

    /// Non-blocking write: never stalls the dispatcher thread when a shell's
    /// input buffer fills (e.g. XOFF / stopped reader). Remaining bytes are
    /// queued (bounded by `max_write_queue`) and drained on POLLOUT.
    pub fn write(self: *Shell, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);

        var rest = bytes;
        if (self.write_queue.items.len == 0) {
            while (rest.len > 0) {
                const n = c.write(self.master, rest.ptr, rest.len);
                if (n < 0) {
                    const err = c._errno().*;
                    if (err == @backingInt(c.E.INTR)) continue;
                    if (err == @backingInt(c.E.AGAIN)) break;
                    return error.PtyWriteFailed;
                }
                if (n == 0) break;
                rest = rest[@intCast(n)..];
            }
        }
        if (rest.len == 0) return;
        if (self.write_queue.items.len + rest.len > max_write_queue) return error.PtyWriteFailed;
        try self.write_queue.appendSlice(self.gpa, rest);
        self.nudge();
    }

    fn hasPendingWrite(self: *Shell) bool {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        return self.write_queue.items.len > 0;
    }

    fn flushWriteQueue(self: *Shell) void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        var sent: usize = 0;
        while (sent < self.write_queue.items.len) {
            const slice = self.write_queue.items[sent..];
            const n = c.write(self.master, slice.ptr, slice.len);
            if (n < 0) {
                const err = c._errno().*;
                if (err == @backingInt(c.E.INTR)) continue;
                if (err == @backingInt(c.E.AGAIN)) break;
                // Master closed / EIO: drop queued input.
                self.write_queue.clearRetainingCapacity();
                return;
            }
            if (n == 0) break;
            sent += @intCast(n);
        }
        if (sent > 0) {
            const remaining = self.write_queue.items.len - sent;
            if (remaining > 0)
                std.mem.copyForwards(u8, self.write_queue.items[0..remaining], self.write_queue.items[sent..]);
            self.write_queue.shrinkRetainingCapacity(remaining);
        }
    }

    fn nudge(self: *Shell) void {
        if (self.wake[1] >= 0) _ = c.write(self.wake[1], "!", 1);
    }

    fn drainWake(self: *Shell) void {
        if (self.wake[0] < 0) return;
        var scratch: [64]u8 = undefined;
        while (c.read(self.wake[0], &scratch, scratch.len) > 0) {}
    }

    /// Where the shell is now: the working directory of the PTY's foreground
    /// process (the shell at its prompt, or what it is running), else of the
    /// shell itself, as the OS reports it; tmux's pane_current_path. Asked
    /// when needed, so it never goes stale and needs nothing from the shell.
    /// Null once the shell is reaped (its pid may belong to another process).
    pub fn currentDir(self: *Shell, buf: *[max_path]u8) ?[]const u8 {
        if (self.reaped.load(.acquire)) return null;
        const foreground = tcgetpgrp(self.master);
        if (foreground > 0) if (processDir(foreground, buf)) |dir| return dir;
        return processDir(self.pid, buf);
    }

    /// Job control gives the terminal to a foreground process group for
    /// the duration of a command. No process names or arguments needed.
    pub fn foregroundJob(self: *Shell) ?bool {
        if (self.reaped.load(.acquire)) return null;
        const foreground = tcgetpgrp(self.master);
        if (foreground <= 0) return null;
        return foreground != self.pid;
    }

    /// The PTY may echo Enter before the shell gives a silent job the
    /// terminal. Check once after that input burst, even if no output follows.
    pub fn checkAfterInput(self: *Shell) void {
        if (self.sink.foreground_check == null) return;
        self.check_foreground.store(true, .release);
        self.nudge();
    }

    /// The command the shell is running in the foreground, with its
    /// arguments; null at the prompt (the shell itself is in front).
    pub fn foregroundCommand(self: *Shell, buf: []u8) ?[]const u8 {
        if (self.reaped.load(.acquire)) return null;
        const foreground = tcgetpgrp(self.master);
        if (foreground <= 0 or foreground == self.pid) return null;
        return processCommand(self.gpa, foreground, buf);
    }

    pub fn resize(self: *Shell, size: Winsize) void {
        setWinsize(self.master, size);
    }

    pub fn acknowledge(self: *Shell, bytes: u64) void {
        const n: usize = @intCast(@min(bytes, std.math.maxInt(usize)));
        var current = self.unacked.load(.acquire);
        while (self.unacked.cmpxchgWeak(current, current -| n, .acq_rel, .acquire)) |seen| current = seen;
    }

    fn readLoop(self: *Shell) void {
        var buf: [read_chunk]u8 = undefined;
        var settle: Settle = .{};
        while (!self.closing.load(.acquire)) {
            const paused_read = self.unacked.load(.acquire) >= ack_window;
            const want_write = self.hasPendingWrite();
            var master_events: i16 = 0;
            if (!paused_read) master_events |= c.POLL.IN;
            if (want_write) master_events |= c.POLL.OUT;
            var fds = [_]c.pollfd{
                .{ .fd = self.master, .events = master_events, .revents = 0 },
                .{ .fd = self.wake[0], .events = c.POLL.IN, .revents = 0 },
            };
            const timeout: c_int = if (paused_read and !want_write) 5 else poll_ms;
            const ready = c.poll(&fds, fds.len, timeout);
            if (ready > 0) {
                if (fds[1].revents != 0) self.drainWake();
                if (self.closing.load(.acquire)) break;
                if (fds[0].revents & c.POLL.OUT != 0) self.flushWriteQueue();
                if (fds[0].revents & c.POLL.IN != 0) {
                    const n = c.read(self.master, &buf, buf.len);
                    if (n > 0) {
                        self.emit(buf[0..@intCast(n)]);
                        if (settle.output(self.nowMs())) self.signalSettled();
                        continue;
                    }
                    if (n < 0) {
                        const err = c._errno().*;
                        if (err == @backingInt(c.E.INTR) or err == @backingInt(c.E.AGAIN)) continue;
                    }
                    // EOF, or EIO once every slave descriptor closed (Linux).
                    break;
                }
                if (fds[0].revents & (c.POLL.HUP | c.POLL.ERR | c.POLL.NVAL) != 0 and !paused_read) break;
                continue;
            }
            if (paused_read) continue;
            if (ready == 0 and !want_write and self.check_foreground.load(.acquire) and self.check_foreground.swap(false, .acq_rel)) {
                if (self.sink.foreground_check) |check| check(self.sink.ctx, self);
            }
            if (settle.quiet(self.nowMs())) self.signalSettled();
            // Idle: the shell may have exited while a background job holds
            // the PTY open, which never produces EOF.
            if (self.tryReap()) |status| return self.finish(status);
        }
        while (!self.closing.load(.acquire)) {
            if (self.tryReap()) |status| return self.finish(status);
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
    }

    fn signalSettled(self: *Shell) void {
        if (self.sink.settled) |settled| settled(self.sink.ctx, self);
    }

    fn nowMs(self: *Shell) i64 {
        return @intCast(@divTrunc(std.Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms));
    }

    fn emit(self: *Shell, bytes: []const u8) void {
        _ = self.unacked.fetchAdd(bytes.len, .acq_rel);
        self.sink.output(self.sink.ctx, self, bytes);
    }

    fn finish(self: *Shell, status: Status) void {
        // Output written just before exit is still buffered in the master.
        var buf: [read_chunk]u8 = undefined;
        while (true) {
            var fds = [_]c.pollfd{.{ .fd = self.master, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&fds, 1, 0) <= 0 or fds[0].revents & c.POLL.IN == 0) break;
            const n = c.read(self.master, &buf, buf.len);
            if (n < 0 and c._errno().* == @backingInt(c.E.INTR)) continue;
            if (n <= 0) break;
            self.emit(buf[0..@intCast(n)]);
        }
        if (!self.closing.load(.acquire)) self.sink.exited(self.sink.ctx, self, status);
    }

    fn tryReap(self: *Shell) ?Status {
        if (self.adopted) {
            // Not our child: waitpid cannot see it. Gone is all we can know.
            if (c.kill(self.pid, @fromBackingInt(@intCast(0))) == 0 or std.c._errno().* != @backingInt(c.E.SRCH)) return null;
            self.reaped.store(true, .release);
            return .{};
        }
        var raw: c_int = 0;
        if (c.waitpid(self.pid, &raw, c.W.NOHANG) != self.pid) return null;
        self.reaped.store(true, .release);
        const status: u32 = @bitCast(raw);
        if (c.W.IFEXITED(status)) return .{ .code = c.W.EXITSTATUS(status) };
        if (c.W.IFSIGNALED(status)) return .{ .signal = @intCast(@backingInt(c.W.TERMSIG(status))) };
        return .{};
    }
};

/// When output counts as settled: once it has been quiet for
/// settle_quiet_ms, at most every settle_interval_ms, and at least that
/// often while output never pauses.
pub const Settle = struct {
    /// When output began arriving since the last settle; null when none has.
    dirty_since_ms: ?i64 = null,
    last_output_ms: i64 = 0,
    /// Null before the first settle.
    last_settle_ms: ?i64 = null,

    /// Output arrived at `now`; true when it has run unbroken long enough
    /// that it is time to settle anyway.
    pub fn output(self: *Settle, now: i64) bool {
        const since = self.dirty_since_ms orelse now;
        self.dirty_since_ms = since;
        self.last_output_ms = now;
        if (now - since < settle_interval_ms or !self.intervalPassed(now)) return false;
        return self.fire(now);
    }

    /// The reader found nothing to read at `now`; true when it is time.
    pub fn quiet(self: *Settle, now: i64) bool {
        if (self.dirty_since_ms == null or now - self.last_output_ms < settle_quiet_ms) return false;
        if (!self.intervalPassed(now)) return false;
        return self.fire(now);
    }

    fn intervalPassed(self: *const Settle, now: i64) bool {
        const last = self.last_settle_ms orelse return true;
        return now - last >= settle_interval_ms;
    }

    fn fire(self: *Settle, now: i64) bool {
        self.dirty_since_ms = null;
        self.last_settle_ms = now;
        return true;
    }
};

fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return;
    const Backing = @typeInfo(c.O).@"struct".backing_integer.?;
    const o_nonblock: Backing = @bitCast(c.O{ .NONBLOCK = true });
    _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @intCast(o_nonblock)));
}

fn closeWake(wake: [2]c_int) void {
    for (wake) |fd| if (fd >= 0) {
        _ = c.close(fd);
    };
}

fn setWinsize(fd: c_int, size: Winsize) void {
    const ws: c.winsize = .{
        .row = @max(size.rows, 1),
        .col = @max(size.cols, 1),
        .xpixel = @intCast(@min(size.width_px, std.math.maxInt(u16))),
        .ypixel = @intCast(@min(size.height_px, std.math.maxInt(u16))),
    };
    _ = ioctl(fd, tiocswinsz, &ws);
}

fn environBlock(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![:null]?[*:0]const u8 {
    var entries: std.ArrayList(?[*:0]const u8) = .empty;
    var it = environ.iterator();
    while (it.next()) |entry| {
        try entries.append(arena, try arena.printSentinel("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0));
    }
    return entries.toOwnedSliceSentinel(arena, null);
}

/// The forked child: become a session leader with the PTY as controlling
/// terminal, restore default signal handling, and exec. Never returns.
fn childExec(
    master: c_int,
    slave: c_int,
    cwd: [*:0]const u8,
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) noreturn {
    _ = c.setsid();
    if (ioctl(slave, tiocsctty, @as(c_int, 0)) != 0) c._exit(126);
    // dup2 clears close-on-exec on the standard descriptors.
    for ([_]c_int{ 0, 1, 2 }) |fd| _ = c.dup2(slave, fd);
    if (slave > 2) _ = c.close(slave);
    _ = c.close(master);

    // Ignored signals survive exec, and the daemon ignores SIGPIPE: without
    // this, `yes | head` in the shell fails with EPIPE instead of exiting.
    const default_action: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]c.SIG{ .PIPE, .INT, .QUIT, .TSTP, .TTIN, .TTOU, .CHLD, .HUP, .TERM }) |sig| std.posix.sigaction(sig, &default_action, null);
    const empty = std.posix.sigemptyset();
    std.posix.sigprocmask(c.SIG.SETMASK, &empty, null);

    if (c.chdir(cwd) != 0) _ = c.chdir("/");
    _ = c.execve(path, argv, envp);
    c._exit(127);
}
