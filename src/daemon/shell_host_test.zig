//! Unit tests for shell_host.zig: the daemon's mirror of a shell.
const std = @import("std");
const vt = @import("ghostty-vt");
const shell_host = @import("shell_host.zig");
const shell_pty = @import("shell_pty.zig");

/// Plays the dispatcher: the reader thread hands output over, and the test
/// thread feeds it to the host.
const Relay = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(u8) = .empty,
    seen: std.ArrayList(u8) = .empty,
    exited: bool = false,

    fn sink(self: *Relay) shell_pty.Sink {
        return .{ .ctx = self, .output = onOutput, .exited = onExited };
    }

    fn onOutput(ctx: *anyopaque, _: *shell_pty.Shell, bytes: []const u8) void {
        const self: *Relay = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pending.appendSlice(std.testing.allocator, bytes) catch @panic("OOM");
    }

    fn onExited(ctx: *anyopaque, _: *shell_pty.Shell, _: shell_pty.Status) void {
        const self: *Relay = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.exited = true;
    }

    /// Feed what arrived to the host; true once the shell exited.
    fn pump(self: *Relay, host: *shell_host.Host) !bool {
        self.mutex.lockUncancelable(self.io);
        const bytes = std.testing.allocator.dupe(u8, self.pending.items) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        self.pending.clearRetainingCapacity();
        const exited = self.exited;
        self.mutex.unlock(self.io);
        defer std.testing.allocator.free(bytes);
        host.feed(bytes);
        if (host.pty) |pty| pty.acknowledge(bytes.len);
        try self.seen.appendSlice(std.testing.allocator, bytes);
        return exited;
    }

    fn deinit(self: *Relay) void {
        self.pending.deinit(std.testing.allocator);
        self.seen.deinit(std.testing.allocator);
    }
};

test "the daemon's mirror answers terminal queries with no viewer attached" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");

    const host = try shell_host.Host.create(gpa, io, 1, 9, "/", 0, .{ .cols = 80, .rows = 24, .cell_width = 9, .cell_height = 18 });
    var relay: Relay = .{ .io = io };
    defer relay.deinit();
    defer host.destroy(); // Join the PTY reader before freeing its sink.
    // Raw mode, ask for the cursor position, read the 6-byte reply.
    try host.start(io, .{
        .path = "/bin/sh",
        .argv = &.{ "sh", "-c", "stty raw -echo; printf '\\033[6n'; r=$(dd bs=1 count=6 2>/dev/null | od -An -c | tr -d ' \\n'); stty sane; printf 'got:%s|' \"$r\"" },
        .cwd = "/",
        .environ = &environ,
        .size = .{ .cols = 80, .rows = 24 },
    }, relay.sink());

    for (0..500) |_| {
        if (try relay.pump(host)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    _ = try relay.pump(host);
    try std.testing.expect(std.mem.indexOf(u8, relay.seen.items, "got:033[1;1R|") != null);
}

test "a host snapshot decodes to the same screen" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = try shell_host.Host.create(gpa, io, 1, 9, "/", 0, .{ .cols = 20, .rows = 4 });
    defer host.destroy();
    host.feed("\x1b]2;my title\x07hello\r\nworld\x1b[");
    try std.testing.expect(host.titleChanged());
    try std.testing.expect(!host.titleChanged());
    try std.testing.expectEqualStrings("my title", host.title());

    const bytes = try host.snapshot(gpa);
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var decoded = try vt.snapshot.decode(gpa, io, &reader, .{ .max_continuation_bytes = 1024 });
    defer decoded.deinit(gpa);
    try std.testing.expectEqualStrings("\x1b[", decoded.continuation.bytes);
    const text = try decoded.terminal.?.plainString(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("hello\nworld", text);
}

test "a successor's mirror restored from a snapshot is the same terminal" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const host = try shell_host.Host.create(gpa, io, 1, 9, "/", 0, .{ .cols = 20, .rows = 4 });
    defer host.destroy();
    // A half-sent colour escape: the successor's next bytes complete it.
    host.feed("\x1b]2;my title\x07hello\r\nworld \x1b[3");
    const bytes = try host.snapshot(gpa);
    defer gpa.free(bytes);

    const restored = try shell_host.Host.fromSnapshot(gpa, io, 1, 9, "/", 0, .{ .cols = 20, .rows = 4 }, bytes);
    defer restored.destroy();
    try restored.restore("htop", &.{.{ .command = "make", .exit_code = 0 }});
    // Already announced by the predecessor.
    try std.testing.expect(!restored.titleChanged());
    try std.testing.expectEqualStrings("htop", restored.ran.?);
    try std.testing.expectEqualStrings("make", restored.commands.items[0].command);
    restored.feed("1mred");
    const text = try restored.terminal.plainString(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("hello\nworld red", text);
}

test "the shell's directory follows its OSC 7 reports" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/start", 0, .{ .cols = 20, .rows = 4 });
    defer host.destroy();
    try std.testing.expect(!host.cwdChanged());
    try std.testing.expectEqualStrings("/start", host.cwd);

    host.feed("\x1b]7;file://victory.local/Users/j/My%20Work\x07");
    try std.testing.expect(host.cwdChanged());
    try std.testing.expect(!host.cwdChanged());
    try std.testing.expectEqualStrings("/Users/j/My Work", host.cwd);

    // The same directory reported at the next prompt is no change.
    host.feed("\x1b]7;file://victory.local/Users/j/My%20Work\x1b\\");
    try std.testing.expect(!host.cwdChanged());

    host.feed("\x1b]7;kitty-shell-cwd://victory.local/tmp\x07");
    try std.testing.expect(host.cwdChanged());
    try std.testing.expectEqualStrings("/tmp", host.cwd);

    // Not a path, or a broken escape: the last good directory stays.
    for ([_][]const u8{ "\x1b]7;file://victory.local\x07", "\x1b]7;file://h/bad%2\x07", "\x1b]7;relative/dir\x07" }) |report| {
        host.feed(report);
        try std.testing.expect(!host.cwdChanged());
        try std.testing.expectEqualStrings("/tmp", host.cwd);
    }
}

test "viewers attach once and detach cleanly" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 20, .rows = 4 });
    defer host.destroy();
    try host.attach(7);
    host.viewer(7).?.unacked = 99;
    try host.attach(7); // reattaching resets its window
    try std.testing.expectEqual(@as(usize, 1), host.viewers.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.viewer(7).?.unacked);
    host.detach(7);
    try std.testing.expect(host.viewer(7) == null);
}

test "the transcript joins soft wraps, keeps scrollback, and keeps the newest bytes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 10, .rows = 3 });
    defer host.destroy();
    host.feed("first\r\nsecond\r\nthird\r\na-line-longer-than-ten\r\n$ ");
    const text = try host.transcript(gpa, 1 << 20);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("first\nsecond\nthird\na-line-longer-than-ten\n$", text);

    const tail = try host.transcript(gpa, 12);
    defer gpa.free(tail);
    try std.testing.expectEqualStrings("$", tail);
}

test "the styled transcript keeps colors and joins soft wraps" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 10, .rows = 3 });
    defer host.destroy();
    host.feed("\x1b[31mred\x1b[0m plain\r\na-line-longer-than-ten\r\n$ ");
    const styled = try host.styledTranscript(gpa, 1 << 20);
    defer gpa.free(styled);
    try std.testing.expect(std.mem.indexOf(u8, styled, "\x1b[") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "a-line-longer-than-ten") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "red") != null);
}

test "a viewer's colors are the shell's defaults; a program's own colors still win" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 20, .rows = 4 });
    defer host.destroy();
    // Before any viewer says, there is no default to report (OSC 10/11
    // queries went unanswered).
    try std.testing.expect(host.terminal.colors.background.get() == null);

    var palette: [16]?[3]u8 = @splat(null);
    palette[1] = .{ 200, 10, 10 };
    host.setTheme(.{ .foreground = .{ 220, 220, 220 }, .background = .{ 0x28, 0x2c, 0x34 }, .palette = palette });
    const bg = host.terminal.colors.background.get().?;
    try std.testing.expectEqual([3]u8{ 0x28, 0x2c, 0x34 }, [3]u8{ bg.r, bg.g, bg.b });
    const red = host.terminal.colors.palette.current[1];
    try std.testing.expectEqual([3]u8{ 200, 10, 10 }, [3]u8{ red.r, red.g, red.b });

    // A program that sets its own background keeps it over the default.
    host.feed("\x1b]11;rgb:00/00/ff\x07");
    host.setTheme(.{ .background = .{ 1, 2, 3 } });
    const own = host.terminal.colors.background.get().?;
    try std.testing.expectEqual([3]u8{ 0, 0, 0xff }, [3]u8{ own.r, own.g, own.b });
}

test "bells, notifications, and progress from programs become signals for the user" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 4, 9, "/", 0, .{ .cols = 40, .rows = 4 });
    defer host.destroy();
    host.feed("make\x07\x1b]777;notify;Build;done in 3s\x1b\\\x1b]9;tests passed\x07\x1b]9;4;1;42\x07");
    const signals = host.takeSignals();
    try std.testing.expectEqual(@as(usize, 4), signals.len);
    try std.testing.expectEqual(.bell, signals[0].kind);
    try std.testing.expectEqual(@as(u64, 9), signals[0].sid);
    try std.testing.expectEqual(@as(u64, 4), signals[0].shell_id);
    try std.testing.expectEqual(.notification, signals[1].kind);
    try std.testing.expectEqualStrings("Build", signals[1].title);
    try std.testing.expectEqualStrings("done in 3s", signals[1].body);
    try std.testing.expectEqualStrings("tests passed", signals[2].body);
    try std.testing.expectEqual(.progress, signals[3].kind);
    try std.testing.expectEqual(.set, signals[3].progress);
    try std.testing.expectEqual(@as(?u8, 42), signals[3].percent);
    host.freeSignals();
    try std.testing.expectEqual(@as(usize, 0), host.takeSignals().len);
}

test "foreground activity follows semantic boundaries, not typed input or output" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 40, .rows = 6 });
    defer host.destroy();
    try std.testing.expect(host.commandRunning() == null);
    host.feed("\x1b]133;A\x07$ \x1b]133;B\x07zig build");
    try std.testing.expect(host.commandRunning() != true);
    host.feed("\r\n\x1b]133;");
    try std.testing.expect(host.commandRunning() != true);
    host.feed("C\x07");
    try std.testing.expect(host.commandRunning() == true);
    host.feed("progress\r\n");
    try std.testing.expect(host.commandRunning() == true);
    host.feed("\x1b]133;D\x07");
    try std.testing.expect(host.commandRunning() == false);
    host.feed("late background output\r\n");
    try std.testing.expect(host.commandRunning() == false);
    host.feed("\x1b]133;C\x07\x1b]133;A\x07");
    try std.testing.expect(host.commandRunning() == false);
    host.feed("\x1b]133;C\x07\x1b]133;D;130\x07");
    try std.testing.expect(host.commandRunning() == false);
    try host.restore("make install", &.{});
    try std.testing.expect(host.commandRunning() == true);
}

test "commands and their exit codes come from OSC 133, typed or sent" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{ .cols = 40, .rows = 6 });
    defer host.destroy();
    // A shell that sends no command line (Ghostty's zsh integration): the
    // command is read from the cells typed after the prompt.
    host.feed("\x1b]133;A\x07~ % \x1b]133;B\x07make test\r\n\x1b]133;C\x07FAIL\r\n\x1b]133;D;2\x07");
    // One that sends it.
    host.feed("\x1b]133;A\x07~ % \x1b]133;B\x07ls\r\n\x1b]133;C;cmdline_url=ls%20-la\x07x\r\n\x1b]133;D;0\x07");
    try std.testing.expectEqual(@as(usize, 2), host.commands.items.len);
    try std.testing.expectEqualStrings("make test", host.commands.items[0].command);
    try std.testing.expectEqual(@as(?i32, 2), host.commands.items[0].exit_code);
    try std.testing.expectEqualStrings("ls -la", host.commands.items[1].command);
    try std.testing.expectEqual(@as(?i32, 0), host.commands.items[1].exit_code);
}

test "a real zsh with the installed Ghostty's integration reports its commands" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-zsh-133");
    defer temp.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("HOME", temp.path);
    try environ.put("TERM", "xterm-256color");
    const shell_env = @import("shell_env.zig");
    std.Io.Dir.cwd().access(io, "/bin/zsh", .{}) catch return error.SkipZigTest;
    _ = try shell_env.integrate(gpa, &environ, "/bin/zsh", shell_env.fileExists, @constCast(&io));
    if (environ.get("ZDOTDIR") == null) return error.SkipZigTest; // no Ghostty on this host

    const host = try shell_host.Host.create(gpa, io, 1, 9, temp.path, 0, .{ .cols = 80, .rows = 24 });
    var relay: Relay = .{ .io = io };
    defer relay.deinit();
    defer host.destroy(); // Join the PTY reader before freeing its sink.
    try host.start(io, .{ .path = "/bin/zsh", .argv = &.{ "zsh", "-i" }, .cwd = temp.path, .environ = &environ, .size = .{ .cols = 80, .rows = 24 } }, relay.sink());
    try host.write("false\r");
    try host.write("echo done-$((4+4))\r");
    for (0..500) |_| {
        _ = try relay.pump(host);
        if (host.commands.items.len >= 2 and host.commands.items[1].exit_code != null) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
    try std.testing.expectEqualStrings("false", host.commands.items[0].command);
    try std.testing.expectEqual(@as(?i32, 1), host.commands.items[0].exit_code);
    try std.testing.expectEqualStrings("echo done-$((4+4))", host.commands.items[1].command);
    try std.testing.expectEqual(@as(?i32, 0), host.commands.items[1].exit_code);

    // `cd` is reported (OSC 7) at the next prompt, so the status line follows.
    const sub = try std.fmt.allocPrint(gpa, "{s}/sub dir", .{temp.path});
    defer gpa.free(sub);
    try std.Io.Dir.cwd().createDirPath(io, sub);
    _ = host.cwdChanged();
    try host.write("cd 'sub dir'\r");
    for (0..500) |_| {
        _ = try relay.pump(host);
        if (host.cwdChanged() and std.mem.endsWith(u8, host.cwd, "/sub dir")) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.Timeout;
}

test "Host.create and Host.resize clamp hostile dimensions to bounded limits" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const host = try shell_host.Host.create(gpa, threaded.io(), 1, 9, "/", 0, .{
        .cols = 65_535,
        .rows = 65_535,
        .cell_width = 10_000,
        .cell_height = 10_000,
    });
    defer host.destroy();
    try std.testing.expectEqual(shell_host.max_cols, host.geometry.cols);
    try std.testing.expectEqual(shell_host.max_rows, host.geometry.rows);
    try std.testing.expectEqual(shell_host.max_cell_px, host.geometry.cell_width);
    try std.testing.expectEqual(shell_host.max_cell_px, host.geometry.cell_height);

    host.resize(.{ .cols = 0, .rows = 0 });
    try std.testing.expectEqual(@as(u16, 1), host.geometry.cols);
    try std.testing.expectEqual(@as(u16, 1), host.geometry.rows);

    host.resize(.{ .cols = 40_000, .rows = 30_000 });
    try std.testing.expectEqual(shell_host.max_cols, host.geometry.cols);
    try std.testing.expectEqual(shell_host.max_rows, host.geometry.rows);
}
