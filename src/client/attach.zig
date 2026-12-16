//! Socket client shared by TUI and headless: connect (with daemon autostart),
//! handshake, NDJSON read/write.
//!
//! Two transports behind one Conn: the local unix socket, and a child
//! process speaking NDJSON on its stdio — `ssh <host> marlin _pipe` — which
//! is Mode B of ARCHITECTURE.md's remote-access design. The ssh destination
//! rides in MARLIN_REMOTE (set by `marlin --remote <host>` dispatch) so
//! every caller — TUI including reconnects, headless commands, the web
//! bridge — inherits it without signature churn. Marlin keeps no host
//! registry: naming, keys, agent, and jump hosts are all ssh config's.
//!
//! DEPENDENCY RULE: client/ imports only core/ (never daemon/). This is what
//! keeps "the TUI is just a client" true.

const std = @import("std");
const Io = std.Io;
const proto = @import("../core/proto.zig");

/// Environment key CLI dispatch uses to route a whole invocation at a
/// remote daemon; the value is an ssh destination, passed to ssh verbatim.
/// Empty/absent = local socket.
pub const remote_env = "MARLIN_REMOTE";
pub const rebuild_ready_marker = "MARLIN_REBUILD_READY";
pub const rebuild_started_marker = "MARLIN_REBUILD_STARTED";
/// SSH may read authentication prompts from /dev/tty, so it must stay in the
/// client's foreground process group rather than creating a background group.
pub const child_pgid: ?std.posix.pid_t = null;

pub const Transport = union(enum) {
    socket: Socket,
    child: Child,

    pub const Socket = struct {
        stream: Io.net.Stream,
        reader: Io.net.Stream.Reader,
        writer: Io.net.Stream.Writer,
    };

    pub const Child = struct {
        process: std.process.Child,
        stdin: Io.File,
        stdout: Io.File,
        reader: Io.File.Reader,
        writer: Io.File.Writer,
        stdin_closed: bool = false,
        /// Set by the handshake watchdog; deinit must not kill twice.
        killed: bool = false,
    };
};

pub const Conn = struct {
    gpa: std.mem.Allocator,
    io: Io,
    transport: Transport,
    /// Generic NDJSON endpoints into the active transport. Stable for the
    /// life of the Conn: they point into `transport`, and Conn is heap-pinned.
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    rbuf: []u8,
    wbuf: []u8,
    /// The TUI handshake already requested the catalog after the transcript.
    watching_sessions: bool = false,
    /// Daemon capabilities from hello_ok; populated by connect().
    sandbox_available: bool = false,
    session_recaps: bool = false,
    meditating: bool = false,
    git_status: bool = false,
    /// Experimental: the daemon serves the `!!` shell tab.
    remote_shell: bool = false,
    standalone_shells: bool = false,
    shell_capture: bool = false,
    /// The daemon sets up and transcribes dictation (hello_ok.voice).
    remote_voice: bool = false,
    pause_resume: bool = false,
    /// The daemon hands over gracefully on restart (hello_ok.handover).
    handover: bool = false,
    network_filtering: bool = false,
    network_configured: bool = false,
    /// OTLP exporter state at handshake; the /otel status reply refreshes it.
    otel_enabled: bool = false,
    otel_content: bool = false,
    network_feed_count: u64 = 0,
    network_rule_count: u64 = 0,
    /// Daemon build identity from hello_ok, for stale-daemon detection:
    /// version string plus the daemon executable's mtime at ITS startup
    /// (0 = unknown or a pre-field daemon).
    daemon_version_buf: [64]u8 = undefined,
    daemon_version_len: usize = 0,
    daemon_exe_mtime_ms: i64 = 0,
    daemon_pid: u64 = 0,
    daemon_started_at_ms: i64 = 0,
    daemon_exe_buf: [4096]u8 = undefined,
    daemon_exe_len: usize = 0,
    hostname_buf: [256]u8 = undefined,
    hostname_len: usize = 0,
    /// Local daemon authentication token read from `<daemon.sock>.token`, or
    /// per-session bridge token from `MARLIN_BRIDGE_TOKEN`. Zeroed on deinit.
    auth_token: ?[]u8 = null,
    bridge_token: ?[]u8 = null,

    pub fn hostname(self: *const Conn) []const u8 {
        return self.hostname_buf[0..self.hostname_len];
    }

    pub fn daemonExe(self: *const Conn) []const u8 {
        return self.daemon_exe_buf[0..self.daemon_exe_len];
    }

    pub fn deinit(self: *Conn) void {
        switch (self.transport) {
            .socket => |*s| s.stream.close(self.io),
            .child => |*c| {
                // Closing stdio first gives ssh/_pipe the EOF they exit on;
                // kill covers hung transports and reaps either way.
                if (!c.stdin_closed) c.stdin.close(self.io);
                c.stdout.close(self.io);
                if (!c.killed) c.process.kill(self.io);
            },
        }
        if (self.auth_token) |t| {
            @memset(t, 0);
            self.gpa.free(t);
        }
        if (self.bridge_token) |t| {
            @memset(t, 0);
            self.gpa.free(t);
        }
        self.gpa.free(self.rbuf);
        self.gpa.free(self.wbuf);
        self.gpa.destroy(self);
    }

    /// Force any blocked read/write on this connection to fail — the
    /// transport-aware release for reader threads (TUI exit) and the
    /// handshake watchdog. The owner deinits after joining those threads.
    pub fn shutdown(self: *Conn) void {
        switch (self.transport) {
            .socket => |*s| s.stream.shutdown(self.io, .both) catch {},
            .child => |*c| {
                c.process.kill(self.io);
                c.killed = true;
            },
        }
    }

    /// No command follows a shutdown/reboot ACK. Half-close that direction
    /// while retaining daemon output: on a remote child this releases
    /// `_pipe`'s stdin pump so the SSH process can exit after daemon EOF.
    pub fn closeWrite(self: *Conn) void {
        switch (self.transport) {
            .socket => |*s| s.stream.shutdown(self.io, .send) catch {},
            .child => |*c| if (!c.stdin_closed) {
                c.stdin.close(self.io);
                c.stdin_closed = true;
            },
        }
    }

    pub fn daemonVersion(self: *const Conn) []const u8 {
        return self.daemon_version_buf[0..self.daemon_version_len];
    }

    pub fn watchSessions(self: *Conn) !void {
        if (self.watching_sessions) return;
        try self.send(.{ .session_watch = proto.TuiAttach.watch });
        self.watching_sessions = true;
    }

    pub fn send(self: *Conn, msg: proto.ClientMsg) !void {
        const line = try proto.encode(self.gpa, msg);
        defer self.gpa.free(line);
        try self.writer.writeAll(line);
        try self.writer.flush();
    }

    pub fn sendSensitive(self: *Conn, msg: proto.ClientMsg) !void {
        const line = try proto.encode(self.gpa, msg);
        defer {
            @memset(line, 0);
            self.gpa.free(line);
        }
        try self.writer.writeAll(line);
        try self.writer.flush();
        @memset(self.wbuf, 0);
    }

    /// Read one owned wire record. Callers that need to retain the raw JSON
    /// (the TUI reader/SSE bridge) free it with this connection's allocator.
    pub fn readLine(self: *Conn) ![]u8 {
        return proto.readLineAlloc(self.gpa, self.reader);
    }

    /// Read one DaemonMsg. Returned value references `arena` memory.
    pub fn recv(self: *Conn, arena: std.mem.Allocator) !proto.DaemonMsg {
        const line = try self.readLine();
        defer self.gpa.free(line);
        return proto.decode(proto.DaemonMsg, arena, line);
    }

    /// Read messages until one matches the given tag; err messages become
    /// error.DaemonError (logged). Anything else is passed to `on_other`
    /// (may be null to ignore).
    pub fn recvUntil(
        self: *Conn,
        arena: std.mem.Allocator,
        comptime tag: std.meta.Tag(proto.DaemonMsg),
    ) !@FieldType(proto.DaemonMsg, @tagName(tag)) {
        while (true) {
            const msg = try self.recv(arena);
            if (msg == tag) return @field(msg, @tagName(tag));
            if (msg == .err) {
                std.log.err("daemon: {s}: {s}", .{ msg.err.code, msg.err.msg });
                return error.DaemonError;
            }
            // Ignore interleaved fan-out (deltas/blocks for other sessions).
        }
    }
};

/// Connect to the daemon socket; returns null when nothing is listening.
pub fn tryConnect(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) !?*Conn {
    const sock_path = try proto.socketPath(gpa, environ);
    defer gpa.free(sock_path);

    const ua = Io.net.UnixAddress.init(sock_path) catch return null;
    const stream = ua.connect(io) catch return null;

    const conn = try gpa.create(Conn);
    errdefer gpa.destroy(conn);
    // Scratch space is intentionally much smaller than max_line_bytes;
    // readLine grows only for the occasional large record.
    const rbuf = try gpa.alloc(u8, 64 * 1024);
    errdefer gpa.free(rbuf);
    const wbuf = try gpa.alloc(u8, 256 * 1024);
    errdefer gpa.free(wbuf);
    const env_bridge = environ.get("MARLIN_BRIDGE_TOKEN");
    const bridge_tok: ?[]u8 = if (env_bridge) |t| (if (t.len > 0) try gpa.dupe(u8, t) else null) else null;
    errdefer if (bridge_tok) |t| {
        @memset(t, 0);
        gpa.free(t);
    };
    const auth_tok: ?[]u8 = if (bridge_tok == null) readAuthToken(gpa, io, environ) else null;
    errdefer if (auth_tok) |t| {
        @memset(t, 0);
        gpa.free(t);
    };
    conn.* = .{
        .gpa = gpa,
        .io = io,
        .transport = .{ .socket = .{
            .stream = stream,
            .reader = Io.net.Stream.Reader.init(stream, io, rbuf),
            .writer = Io.net.Stream.Writer.init(stream, io, wbuf),
        } },
        .reader = undefined,
        .writer = undefined,
        .rbuf = rbuf,
        .wbuf = wbuf,
        .auth_token = auth_tok,
        .bridge_token = bridge_tok,
    };
    conn.reader = &conn.transport.socket.reader.interface;
    conn.writer = &conn.transport.socket.writer.interface;
    return conn;
}

fn isTransientHandshakeError(err: anyerror) bool {
    return switch (err) {
        error.EndOfStream,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.BrokenPipe,
        error.NotOpenForReading,
        error.NotOpenForWriting,
        => true,
        else => false,
    };
}

pub fn isRetryableReconnectError(err: anyerror) bool {
    return isTransientHandshakeError(err) or switch (err) {
        error.DaemonHandshakeTimedOut, error.ReadFailed, error.WriteFailed => true,
        else => false,
    };
}

pub const handshake_timeout_ms: u32 = 2_000;
/// Remote handshakes cover ssh session setup, remote daemon autostart, and
/// possibly an interactive ssh auth prompt on /dev/tty; a local-socket
/// deadline would kill every one of them.
// Generous on purpose: the deadline spans the whole ssh session setup,
// including a human answering a first-connect host-key prompt or typing a
// key passphrase on /dev/tty.
const remote_handshake_timeout_ms: u32 = 120_000;

pub const ConnectCancel = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn cancel(self: *ConnectCancel) void {
        self.requested.store(true, .release);
    }

    pub fn isCancelled(self: *const ConnectCancel) bool {
        return self.requested.load(.acquire);
    }
};

fn connectCancelled(cancel: ?*const ConnectCancel) bool {
    return if (cancel) |signal| signal.isCancelled() else false;
}

const HandshakeDeadline = struct {
    conn: *Conn,
    timeout_ms: u32,
    cancel: ?*const ConnectCancel = null,
    done: Io.Event = .unset,
    fired: std.atomic.Value(bool) = .init(false),
    canceled: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *HandshakeDeadline) !void {
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    fn finish(self: *HandshakeDeadline) void {
        self.done.set(self.conn.io);
        self.thread.join();
    }

    fn watch(self: *HandshakeDeadline) void {
        var waited_ms: u32 = 0;
        while (waited_ms < self.timeout_ms) {
            if (connectCancelled(self.cancel)) {
                self.canceled.store(true, .release);
                self.conn.shutdown();
                return;
            }
            const slice_ms = @min(@as(u32, 100), self.timeout_ms - waited_ms);
            self.done.waitTimeout(self.conn.io, .{ .duration = .{
                .raw = .fromMilliseconds(slice_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {
                    waited_ms += slice_ms;
                    continue;
                },
                error.Canceled => return,
            };
            return;
        }
        self.fired.store(true, .release);
        self.conn.shutdown();
    }
};

/// An ACK means the command was accepted, not that cleanup finished. Require
/// the requesting connection to close too; timeout or missing ACK is uncertain
/// shutdown, never permission to announce a successful reboot.
pub fn requestStop(conn: *Conn, command: proto.ClientMsg, timeout_ms: u32) !void {
    switch (command) {
        .shutdown, .reboot => {},
        else => return error.InvalidArgument,
    }
    var deadline = HandshakeDeadline{ .conn = conn, .timeout_ms = timeout_ms };
    try deadline.start();
    defer deadline.finish();
    requestStopRun(conn, command) catch |err| {
        if (deadline.fired.load(.acquire)) return error.DaemonStopTimedOut;
        return err;
    };
    if (deadline.fired.load(.acquire)) return error.DaemonStopTimedOut;
}

fn requestStopRun(conn: *Conn, command: proto.ClientMsg) !void {
    try conn.send(command);
    var arena = std.heap.ArenaAllocator.init(conn.gpa);
    defer arena.deinit();
    _ = try conn.recvUntil(arena.allocator(), .ok);
    // A handover is accepted at once and closes this connection only when
    // the successor accepts on the socket, so what runs next reaches it; an
    // err means it was abandoned and this daemon carries on. Closing the
    // write side here would read as this client leaving.
    if (command == .reboot and command.reboot.handover) {
        while (true) {
            const line = conn.readLine() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            defer conn.gpa.free(line);
            if (std.mem.startsWith(u8, line, "{\"err\"")) return error.DaemonError;
        }
    }
    conn.closeWrite();
    while (true) {
        const line = conn.readLine() catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        conn.gpa.free(line);
    }
}

/// Read the local daemon's `0600` authentication token from `<daemon.sock>.token`.
/// Returns null if the file does not exist or cannot be read. Caller frees.
pub fn readAuthToken(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) ?[]u8 {
    const path = proto.tokenPath(gpa, environ) catch return null;
    defer gpa.free(path);
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256)) catch return null;
    defer gpa.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return gpa.dupe(u8, trimmed) catch null;
}

pub fn handshake(conn: *Conn, timeout_ms: u32, cancel: ?*const ConnectCancel) !void {
    return handshakeWithRead(conn, timeout_ms, cancel, null);
}

pub const Subscription = @FieldType(proto.ClientMsg, "sub");

/// Only reads that do not depend on negotiated capabilities can overlap hello.
pub const InitialRead = union(enum) {
    list: @FieldType(proto.ClientMsg, "session_list"),
    replay: Subscription,

    fn send(self: InitialRead, conn: *Conn) !void {
        switch (self) {
            .list => |list| try conn.send(.{ .session_list = list }),
            .replay => |sub| {
                try conn.send(.{ .sub = sub });
                try conn.watchSessions();
            },
        }
    }
};

pub fn handshakeWithRead(
    conn: *Conn,
    timeout_ms: u32,
    cancel: ?*const ConnectCancel,
    initial_read: ?InitialRead,
) !void {
    if (connectCancelled(cancel)) return error.ConnectCanceled;
    var deadline = HandshakeDeadline{ .conn = conn, .timeout_ms = timeout_ms, .cancel = cancel };
    try deadline.start();
    defer deadline.finish();

    try conn.send(.{ .hello = .{
        .proto_version = proto.proto_version,
        .lifecycle_events = true,
        .auth_token = conn.auth_token,
        .bridge_token = conn.bridge_token,
    } });
    // The dispatcher handles these records in order and authenticates hello
    // first. Leave the read reply buffered for the TUI after hello_ok.
    if (initial_read) |request| try request.send(conn);
    var arena_state = std.heap.ArenaAllocator.init(conn.gpa);
    defer arena_state.deinit();
    const hello = conn.recvUntil(arena_state.allocator(), .hello_ok) catch |err| {
        if (deadline.canceled.load(.acquire)) return error.ConnectCanceled;
        if (deadline.fired.load(.acquire)) return error.DaemonHandshakeTimedOut;
        return err;
    };
    if (deadline.canceled.load(.acquire)) return error.ConnectCanceled;
    if (deadline.fired.load(.acquire)) return error.DaemonHandshakeTimedOut;
    conn.sandbox_available = hello.sandbox_available;
    conn.hostname_len = @min(hello.hostname.len, conn.hostname_buf.len);
    @memcpy(conn.hostname_buf[0..conn.hostname_len], hello.hostname[0..conn.hostname_len]);
    conn.session_recaps = hello.session_recaps;
    conn.meditating = hello.meditating;
    conn.git_status = hello.git_status;
    conn.remote_shell = hello.remote_shell;
    conn.standalone_shells = hello.standalone_shells;
    conn.shell_capture = hello.shell_capture;
    conn.remote_voice = hello.voice;
    conn.pause_resume = hello.pause_resume;
    conn.handover = hello.handover;
    conn.network_filtering = hello.network_filtering;
    conn.network_configured = hello.network_configured;
    conn.otel_enabled = hello.otel_enabled;
    conn.otel_content = hello.otel_content;
    conn.network_feed_count = hello.network_feed_count;
    conn.network_rule_count = hello.network_rule_count;
    conn.daemon_version_len = @min(hello.daemon_version.len, conn.daemon_version_buf.len);
    @memcpy(conn.daemon_version_buf[0..conn.daemon_version_len], hello.daemon_version[0..conn.daemon_version_len]);
    conn.daemon_exe_mtime_ms = hello.daemon_exe_mtime_ms;
    conn.daemon_pid = hello.daemon_pid;
    conn.daemon_started_at_ms = hello.daemon_started_at_ms;
    conn.daemon_exe_len = @min(hello.daemon_exe.len, conn.daemon_exe_buf.len);
    @memcpy(conn.daemon_exe_buf[0..conn.daemon_exe_len], hello.daemon_exe[0..conn.daemon_exe_len]);
}

/// Connect, autostarting the daemon if needed. Handshakes (hello/hello_ok).
/// With MARLIN_REMOTE set, the "daemon" is reached through `ssh <host>
/// <bin> _pipe` instead of the local socket — autostart then happens on the
/// remote box, inside _pipe's own connect.
pub fn connect(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
) !*Conn {
    return connectCancelable(gpa, io, environ, self_exe, null);
}

pub fn connectCancelable(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    cancel: ?*const ConnectCancel,
) !*Conn {
    return connectWithMode(gpa, io, environ, self_exe, cancel, false, null);
}

pub fn reconnectCancelable(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    cancel: *const ConnectCancel,
    replay: ?Subscription,
) !*Conn {
    return connectWithMode(gpa, io, environ, self_exe, cancel, true, if (replay) |sub| .{ .replay = sub } else null);
}

/// Only a new TUI wants a catalog alongside hello. A reconnect already
/// knows its session and restores its own subscriptions.
pub fn connectTui(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    cancel: *const ConnectCancel,
    background: bool,
    lookup: ?[]const u8,
    replay: proto.TuiAttach,
) !*Conn {
    // A local launch still has to verify that the row belongs to its cwd.
    const remote = if (environ.get(remote_env)) |host| host.len > 0 else false;
    return connectWithMode(gpa, io, environ, self_exe, cancel, background, .{ .list = .{
        .include_archived = true,
        .lookup = lookup,
        .tui_attach = if (remote and lookup != null) replay else null,
    } });
}

fn connectWithMode(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    cancel: ?*const ConnectCancel,
    reconnecting: bool,
    initial_read: ?InitialRead,
) !*Conn {
    if (connectCancelled(cancel)) return error.ConnectCanceled;
    if (environ.get(remote_env)) |host| {
        if (host.len > 0) return connectRemote(gpa, io, host, cancel, reconnecting, initial_read);
    }
    var spawned = false;
    var ready_pipe: ?Io.File = null;
    defer if (ready_pipe) |p| p.close(io);
    var daemon_ready = false;
    var daemon_gone = false;
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        // Two budgets. Once a daemon is (or should be) listening, five
        // seconds of connect+hello polling is plenty. While OUR autostarted
        // child is still coming up — MCP discovery, sandbox canary, a cold
        // npm cache — it gets sixty, watched through its readiness pipe so a
        // crashed daemon fails fast instead of burning the whole budget.
        const budget: u32 = if (spawned and !daemon_ready and !daemon_gone) 1200 else 100;
        if (attempt >= budget) break;
        if (connectCancelled(cancel)) return error.ConnectCanceled;
        const conn = try tryConnect(gpa, io, environ);
        if (conn) |candidate| {
            handshake(candidate, handshake_timeout_ms, cancel) catch |err| {
                candidate.deinit();
                if (err == error.ConnectCanceled or !isTransientHandshakeError(err)) return err;
                io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            errdefer candidate.deinit();
            if (initial_read) |request| try request.send(candidate);
            return candidate;
        }

        if (!spawned) {
            // Autostart once, then poll the whole connect+hello handshake.
            // During reboot the old socket may accept one last connection
            // and close it before hello_ok; that is not daemon readiness.
            var child = try std.process.spawn(io, .{
                .argv = &.{ self_exe, "daemon", "--ready-stdout" },
                .environ_map = environ,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
                // Production daemons detach into their own group. The E2E
                // runner opts into inheritance so one outer cancellation can
                // reliably terminate its complete scenario tree.
                .pgid = if (environ.get("MARLIN_DAEMON_PGID")) |mode|
                    if (std.mem.eql(u8, mode, "inherit")) null else 0
                else
                    0,
            });
            ready_pipe = child.stdout;
            child.stdout = null;
            _ = &child; // deliberately not waited/killed
            spawned = true;
        }
        if (ready_pipe) |pipe| switch (pollReadiness(pipe)) {
            .pending => {},
            .ready => {
                daemon_ready = true;
                attempt = 0; // fresh connect budget from the moment it listens
                pipe.close(io);
                ready_pipe = null;
            },
            .gone => {
                daemon_gone = true;
                pipe.close(io);
                ready_pipe = null;
                if (!daemon_ready) return error.DaemonStartFailed;
            },
        };
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return error.DaemonStartFailed;
}

const Readiness = enum { pending, ready, gone };

/// Non-blocking read of the autostarted daemon's readiness byte ('R',
/// written right after listen()). HUP/EOF means the process died before
/// listening. Plain poll(2): no watchdog thread, no fd closed under a read.
fn pollReadiness(pipe: Io.File) Readiness {
    var fds = [_]std.posix.pollfd{.{ .fd = pipe.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, 0) catch return .gone;
    if (n == 0) return .pending;
    if (fds[0].revents & std.posix.POLL.IN != 0) {
        var byte: [1]u8 = undefined;
        const got = std.posix.read(pipe.handle, &byte) catch return .gone;
        if (got == 0) return .gone;
        return if (byte[0] == 'R') .ready else .gone;
    }
    return .gone;
}

/// How the far end finds marlin, as an `sh -lc` script ending in `exec
/// <marlin> `: the installers' home (~/.local/bin, where install.sh and
/// `make install` put it) first, then the login PATH. A login PATH alone
/// misses ~/.local/bin on macOS (`sh -l` reads no zsh or bash rc file) and
/// so can pick another install, such as a stale Homebrew one. Only double
/// quotes inside, so the single-quoted script survives any remote shell.
pub const remote_lookup = "m=\"$HOME/.local/bin/marlin\"; [ -x \"$m\" ] || m=marlin; exec \"$m\" ";
pub const remote_pipe_command = "sh -lc '" ++ remote_lookup ++ "_pipe'";

/// The `_rebuild` command for the far end. `daemon_exe` is the running
/// daemon's executable as its hello reported it: !rb rebuilds that checkout,
/// whatever `marlin` means on the remote PATH. A path that would need
/// quoting, or none, falls back to the lookup. Still a login shell: the
/// build needs zig on the login PATH. Caller owns the result.
pub fn remoteRebuildCommand(gpa: std.mem.Allocator, daemon_exe: []const u8) ![]u8 {
    if (daemon_exe.len > 0 and daemon_exe[0] == '/' and plainPath(daemon_exe))
        return std.fmt.allocPrint(gpa, "sh -lc 'exec {s} _rebuild'", .{daemon_exe});
    return gpa.dupe(u8, "sh -lc '" ++ remote_lookup ++ "_rebuild'");
}

fn plainPath(path: []const u8) bool {
    for (path) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '_', '-', '+', '@', ',', ':', '=' => {},
        else => return false,
    };
    return true;
}

pub fn remoteRebuildArgv(host: []const u8, command: []const u8) [9][]const u8 {
    return .{ "ssh", "-T", "-S", "none", "-o", "ConnectTimeout=10", "--", host, command };
}

/// `host` is an ssh destination, verbatim — ssh config owns naming, keys,
/// agent, and jump hosts; marlin keeps no host registry. No BatchMode: ssh
/// auth prompts use /dev/tty, so key-less setups still work at first
/// connect; the remote handshake deadline is the hang backstop.
pub fn spawnRemoteRebuild(gpa: std.mem.Allocator, io: Io, host: []const u8, daemon_exe: []const u8) !*Conn {
    if (host.len == 0 or host[0] == '-') return error.InvalidRemoteHost;
    const command = try remoteRebuildCommand(gpa, daemon_exe);
    defer gpa.free(command);
    const argv = remoteRebuildArgv(host, command);
    return spawnChildConn(gpa, io, &argv);
}

/// A dedicated connection makes the liveness settings effective even when
/// ssh config normally reuses a master. Reconnects must not steal TUI input
/// for an authentication prompt; initial connects remain interactive.
pub fn remoteArgv(host: []const u8, reconnecting: bool) [15][]const u8 {
    return .{
        "ssh", "-T",                    "-S",                "none",
        "-o",  "ServerAliveInterval=5", "-o",                "ServerAliveCountMax=3",
        "-o",  "ConnectTimeout=10",     "-o",                if (reconnecting) "BatchMode=yes" else "BatchMode=no",
        "--",  host,                    remote_pipe_command,
    };
}

fn connectRemote(
    gpa: std.mem.Allocator,
    io: Io,
    host: []const u8,
    cancel: ?*const ConnectCancel,
    reconnecting: bool,
    initial_read: ?InitialRead,
) !*Conn {
    if (host.len == 0 or host[0] == '-') return error.InvalidRemoteHost;
    // One transient retry, not the local loop's hundred: each attempt pays
    // full ssh session setup, and the case worth absorbing is a remote
    // daemon dying/rebooting mid-hello, not a slow start (the remote _pipe
    // owns autostart patience).
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        if (connectCancelled(cancel)) return error.ConnectCanceled;
        // remote_lookup finds marlin: plain `ssh host marlin _pipe` runs a
        // non-interactive shell whose PATH usually misses ~/.local/bin and
        // homebrew. ssh config owns naming, keys, agent, and jump hosts;
        // marlin keeps no host registry.
        const argv = remoteArgv(host, reconnecting);
        const conn = try spawnChildConnWithStderr(gpa, io, &argv, !reconnecting);
        handshakeWithRead(conn, remote_handshake_timeout_ms, cancel, initial_read) catch |err| {
            conn.deinit();
            if (err == error.ConnectCanceled) return err;
            if (!reconnecting and attempt < 1 and isTransientHandshakeError(err)) {
                io.sleep(.fromMilliseconds(250), .awake) catch {};
                continue;
            }
            if (!reconnecting) std.log.err(
                "could not reach marlin on {s} over ssh: {t}\n" ++
                    "  ssh's own messages (host-key prompts, auth errors, 'command\n" ++
                    "  not found') appear above this line. Most common cause: marlin\n" ++
                    "  is not installed on {s}, neither in ~/.local/bin nor on the\n" ++
                    "  login-shell PATH.\n" ++
                    "  Test by hand:  ssh {s} '~/.local/bin/marlin version'\n" ++
                    "            or:  ssh {s} \"sh -lc 'marlin version'\"",
                .{ host, err, host, host, host },
            );
            return err;
        };
        return conn;
    }
}

pub fn spawnChildConn(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) !*Conn {
    return spawnChildConnWithStderr(gpa, io, argv, true);
}

fn spawnChildConnWithStderr(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, inherit_stderr: bool) !*Conn {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        // Inherited on purpose: ssh's interactive prompts (first-connect
        // host key confirmation, key passphrases) and its failure text all
        // arrive on stderr. Swallowing them turned "unknown host key" into
        // a silent 30s hang — the prompt was waiting on /dev/tty while its
        // question went nowhere. Background retries are noninteractive and
        // report their state in the TUI instead of writing over its screen.
        .stderr = if (inherit_stderr) .inherit else .ignore,
        .pgid = child_pgid,
    });
    errdefer child.kill(io);
    const stdin_file = child.stdin.?;
    child.stdin = null;
    const stdout_file = child.stdout.?;
    child.stdout = null;

    const conn = try gpa.create(Conn);
    errdefer gpa.destroy(conn);
    const rbuf = try gpa.alloc(u8, 64 * 1024);
    errdefer gpa.free(rbuf);
    const wbuf = try gpa.alloc(u8, 256 * 1024);
    errdefer gpa.free(wbuf);
    conn.* = .{
        .gpa = gpa,
        .io = io,
        .transport = .{ .child = .{
            .process = child,
            .stdin = stdin_file,
            .stdout = stdout_file,
            .reader = stdout_file.reader(io, rbuf),
            .writer = stdin_file.writer(io, wbuf),
        } },
        .reader = undefined,
        .writer = undefined,
        .rbuf = rbuf,
        .wbuf = wbuf,
    };
    conn.reader = &conn.transport.child.reader.interface;
    conn.writer = &conn.transport.child.writer.interface;
    return conn;
}
