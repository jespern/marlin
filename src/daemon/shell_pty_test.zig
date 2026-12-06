//! Unit tests for shell_pty.zig: real shells on real PTYs.
const std = @import("std");
const shell_pty = @import("shell_pty.zig");
const Shell = shell_pty.Shell;

/// Collects what a shell's reader thread reports.
const Recorder = struct {
    mutex: std.Io.Mutex = .init,
    output: std.ArrayList(u8) = .empty,
    status: ?shell_pty.Status = null,
    io: std.Io,

    fn sink(self: *Recorder) shell_pty.Sink {
        return .{ .ctx = self, .output = onOutput, .exited = onExited };
    }

    fn onOutput(ctx: *anyopaque, _: *Shell, bytes: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.output.appendSlice(std.testing.allocator, bytes) catch @panic("OOM");
    }

    fn onExited(ctx: *anyopaque, _: *Shell, status: shell_pty.Status) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.status = status;
    }

    fn deinit(self: *Recorder) void {
        self.output.deinit(std.testing.allocator);
    }

    const Snapshot = struct { len: usize, contains: bool, exited: ?shell_pty.Status };

    fn snapshot(self: *Recorder) Snapshot {
        return self.snapshotFor("");
    }

    fn snapshotFor(self: *Recorder, needle: []const u8) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .len = self.output.items.len,
            .contains = needle.len > 0 and std.mem.indexOf(u8, self.output.items, needle) != null,
            .exited = self.status,
        };
    }

    /// Wait until the shell exits (or `needle` appears), up to five seconds.
    fn wait(self: *Recorder, needle: []const u8) !void {
        for (0..500) |_| {
            const now = self.snapshotFor(needle);
            if (now.exited != null or now.contains) return;
            try self.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }
};

fn shEnviron() !std.process.Environ.Map {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    errdefer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("TERM", "xterm-256color");
    return environ;
}

fn spawnSh(io: std.Io, environ: *const std.process.Environ.Map, script: []const u8, recorder: *Recorder, cols: u16, rows: u16) !*Shell {
    return Shell.spawn(std.testing.allocator, io, 1, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", script },
        .cwd = "/",
        .environ = environ,
        .size = .{ .cols = cols, .rows = rows, .width_px = @as(u32, cols) * 9, .height_px = @as(u32, rows) * 18 },
    }, recorder.sink());
}

test "a shell sees its window size and TERM, and reports its exit code" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try spawnSh(io, &environ, "printf '%s|%s|%s' \"$(stty size)\" \"$TERM\" \"$(pwd)\"; exit 3", &recorder, 100, 30);
    defer shell.destroy();
    try recorder.wait("");
    try std.testing.expectEqual(@as(?i32, 3), recorder.status.?.code);
    try std.testing.expect(std.mem.indexOf(u8, recorder.output.items, "30 100|xterm-256color|/") != null);
}

test "input reaches the shell through the PTY" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try spawnSh(io, &environ, "read line; printf 'got:%s' \"$line\"", &recorder, 80, 24);
    defer shell.destroy();
    try shell.write("hello\r");
    try recorder.wait("");
    try std.testing.expect(std.mem.indexOf(u8, recorder.output.items, "got:hello") != null);
}

test "pipelines see default SIGPIPE handling, not the daemon's" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try spawnSh(io, &environ, "yes | head -1 2>&1; echo done", &recorder, 80, 24);
    defer shell.destroy();
    try recorder.wait("");
    try std.testing.expect(std.mem.indexOf(u8, recorder.output.items, "done") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorder.output.items, "Broken pipe") == null);
}

test "closing a running shell hangs it up promptly without an exit report" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try spawnSh(io, &environ, "trap '' HUP; sleep 30", &recorder, 80, 24);
    try io.sleep(.fromMilliseconds(100), .awake);
    const started = std.Io.Timestamp.now(io, .awake);
    shell.destroy();
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 2000);
    try std.testing.expect(recorder.snapshot().exited == null);
}

test "unacknowledged output pauses the reader until the client catches up" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const total = 3 * shell_pty.ack_window;
    var script_buf: [128]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf, "head -c {d} /dev/zero | tr '\\000' x; printf END", .{total});
    const shell = try spawnSh(io, &environ, script, &recorder, 80, 24);
    defer shell.destroy();

    // Fill the window (however long a loaded machine takes), then check the
    // reader stays stalled rather than racing past it.
    for (0..1000) |_| {
        if (recorder.snapshot().len >= shell_pty.ack_window) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expect(recorder.snapshot().len < shell_pty.ack_window + 64 * 1024);

    for (0..1000) |_| {
        shell.acknowledge(std.math.maxInt(u64));
        if (recorder.snapshotFor("END").contains) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    try std.testing.expect(recorder.snapshot().len >= total);
}

test "the shell's current directory follows its cd, as the OS reports it" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();
    const tmp = try std.Io.Dir.cwd().realPathFileAlloc(io, "/tmp", std.testing.allocator);
    defer std.testing.allocator.free(tmp);

    // Started in "/", then cd'd: the answer is where it is, not where it began.
    const shell = try spawnSh(io, &environ, "cd /tmp && printf ready && read line", &recorder, 80, 24);
    defer shell.destroy();
    try recorder.wait("ready");
    var buf: [shell_pty.max_path]u8 = undefined;
    try std.testing.expectEqualStrings(tmp, shell.currentDir(&buf).?);

    // Once the shell is gone there is no answer to give.
    try shell.write("\r");
    try recorder.wait("");
    for (0..500) |_| {
        if (shell.reaped.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(shell.currentDir(&buf) == null);
}

test "output settles after a quiet second, at most every interval, and during unbroken output" {
    const quiet = shell_pty.settle_quiet_ms;
    const interval = shell_pty.settle_interval_ms;
    var settle: shell_pty.Settle = .{};
    try std.testing.expect(!settle.quiet(0)); // nothing written yet
    try std.testing.expect(!settle.output(100));
    try std.testing.expect(!settle.quiet(100 + quiet - 1));
    try std.testing.expect(settle.quiet(100 + quiet)); // the first settle needs no interval
    try std.testing.expect(!settle.quiet(100 + quiet + 5_000)); // nothing new

    // More output soon after: it waits out the interval, then settles.
    const last = 100 + quiet;
    try std.testing.expect(!settle.output(last + 2_000));
    try std.testing.expect(!settle.quiet(last + 2_000 + quiet));
    try std.testing.expect(settle.quiet(last + interval));

    // Output that never pauses still settles once an interval has passed.
    var busy: shell_pty.Settle = .{};
    var now: i64 = 0;
    var fired: usize = 0;
    while (now < 3 * interval) : (now += 50) {
        if (busy.output(now)) fired += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), fired);
}

test "a process's command line comes back with its arguments" {
    var buf: [256]u8 = undefined;
    const command = shell_pty.processCommand(std.testing.allocator, std.c.getpid(), &buf) orelse return error.NoCommand;
    try std.testing.expect(command.len > 0);
    var small: [4]u8 = undefined;
    const cut = shell_pty.processCommand(std.testing.allocator, std.c.getpid(), &small) orelse return error.NoCommand;
    try std.testing.expectEqual(@as(usize, 4), cut.len);
}

test "the foreground command is what the shell runs, and nothing at its prompt" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    // Job control puts `sleep` in its own, foreground, process group.
    const shell = try spawnSh(io, &environ, "set -m; sleep 30", &recorder, 80, 24);
    defer shell.destroy();
    var buf: [64]u8 = undefined;
    var waited: usize = 0;
    const command = while (waited < 200) : (waited += 1) {
        if (shell.foregroundCommand(&buf)) |found| break found;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NoForegroundCommand;
    try std.testing.expectEqualStrings("sleep 30", command);
}

test "Ctrl+C interrupts the shell's foreground command" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try spawnSh(io, &environ, "sleep 30", &recorder, 80, 24);
    defer shell.destroy();
    try io.sleep(.fromMilliseconds(200), .awake);
    try shell.write("\x03");
    try recorder.wait("");
    try std.testing.expectEqual(@as(?i32, 2), recorder.status.?.signal);
}

test "Ctrl+C interrupts a command in an interactive job-control shell" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    const shell = try Shell.spawn(std.testing.allocator, io, 1, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-i" },
        .cwd = "/",
        .environ = &environ,
        .size = .{ .cols = 80, .rows = 24, .width_px = 720, .height_px = 432 },
    }, recorder.sink());
    defer shell.destroy();
    try shell.write("sleep 30\r");
    try io.sleep(.fromMilliseconds(500), .awake);
    try shell.write("\x03");
    try shell.write("echo after-$((6*7))\r");
    try recorder.wait("after-42");
    try std.testing.expect(recorder.snapshotFor("after-42").contains);
}

test "Shell.write stays non-blocking and enforces max_write_queue when slave stops reading" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = try shEnviron();
    defer environ.deinit();
    var recorder: Recorder = .{ .io = io };
    defer recorder.deinit();

    // Disable echo and never read stdin so the kernel PTY input buffer fills.
    const shell = try spawnSh(io, &environ, "stty -echo -icanon; printf ready; sleep 30", &recorder, 80, 24);
    defer shell.destroy();
    try recorder.wait("ready");

    const started = std.Io.Timestamp.now(io, .awake);
    const chunk: [8192]u8 = @splat('a');
    var rejected = false;
    for (0..128) |_| {
        shell.write(&chunk) catch |err| {
            try std.testing.expectEqual(error.PtyWriteFailed, err);
            rejected = true;
            break;
        };
    }
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try std.testing.expect(rejected);
    try std.testing.expect(elapsed_ms < 2000);
}
