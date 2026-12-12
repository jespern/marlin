//! Real-TTY end-to-end harness: drives the actual `marlin` binary inside a
//! real POSIX PTY backed by `libghostty-vt`.
//!
//! Zero external dependencies and zero blind sleeps:
//! - `shell_pty.Shell` allocates the real PTY, handles `TIOCSWINSZ` resizes,
//!   non-blocking writes, and process-group teardown.
//! - `libghostty-vt` parses every escape sequence `marlin` emits into a real
//!   screen grid AND replies synchronously to `libvaxis.queryTerminal` probes
//!   (DA1, Kitty keyboard query, size reports), so startup is instant and
//!   Kitty-protocol keys (`Ctrl+Enter`, `Shift+Enter`, `Opt+←/→`) work just
//!   like in Ghostty.
//! - `waitFor*` methods block on an `Io.Condition` broadcast by the PTY reader
//!   thread (purely event-driven, with a hard wall-clock timeout and a framed
//!   screen dump on failure).

const std = @import("std");
const Io = std.Io;
const vt = @import("ghostty-vt");
const shell_pty = @import("shell_pty");
const process_io = @import("process_io");
const temp_dir = @import("temp_dir.zig");

pub const default_cols: u16 = 100;
pub const default_rows: u16 = 32;
pub const default_cell_w: u16 = 10;
pub const default_cell_h: u16 = 20;
pub const default_timeout_ms: u32 = 10_000;

pub const Key = vt.input.Key;
pub const Mods = vt.input.KeyMods;

pub const PtyTerm = struct {
    gpa: std.mem.Allocator,
    io: Io,
    terminal: vt.Terminal,
    stream: vt.TerminalStream,
    pty: ?*shell_pty.Shell = null,
    cols: u16,
    rows: u16,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    generation: u64 = 0,
    exited: bool = false,
    exit_status: shell_pty.Status = .{},
    expected_clipboard: [256]u8 = undefined,
    expected_len: usize = 0,
    matched_len: usize = 0,

    pub fn spawn(
        gpa: std.mem.Allocator,
        io: Io,
        path: []const u8,
        argv: []const []const u8,
        cwd: []const u8,
        environ: *const std.process.Environ.Map,
        cols: u16,
        rows: u16,
    ) !*PtyTerm {
        const terminal: vt.Terminal = try .init(io, gpa, .{
            .cols = @max(cols, 1),
            .rows = @max(rows, 1),
            .max_scrollback_bytes = 2 * 1024 * 1024,
        });
        var owned_terminal = terminal;
        const self = gpa.create(PtyTerm) catch |err| {
            owned_terminal.deinit(gpa);
            return err;
        };
        errdefer {
            self.stream.deinit();
            self.terminal.deinit(gpa);
            gpa.destroy(self);
        }
        self.* = .{
            .gpa = gpa,
            .io = io,
            .terminal = owned_terminal,
            .stream = undefined,
            .cols = cols,
            .rows = rows,
        };
        var handler = self.terminal.vtHandler();
        handler.effects.write_pty = onWritePty;
        handler.effects.device_attributes = onDeviceAttributes;
        handler.effects.size = onSizeReport;
        self.stream = .init(.{
            .allocator = gpa,
            .handler = handler,
            .continuation_max_bytes = 64 * 1024,
        });
        self.terminal.resize(gpa, .{
            .cols = cols,
            .rows = rows,
            .cell_size_px = .{ .width = default_cell_w, .height = default_cell_h },
        }) catch {};

        self.pty = try shell_pty.Shell.spawn(gpa, io, 1, .{
            .path = path,
            .argv = argv,
            .cwd = cwd,
            .environ = environ,
            .size = .{
                .cols = cols,
                .rows = rows,
                .width_px = @as(u32, cols) * default_cell_w,
                .height_px = @as(u32, rows) * default_cell_h,
            },
        }, .{
            .ctx = self,
            .output = onOutput,
            .exited = onExited,
        });
        return self;
    }

    pub fn destroy(self: *PtyTerm) void {
        const gpa = self.gpa;
        if (self.pty) |pty| {
            pty.destroy();
            self.pty = null;
        }
        self.stream.deinit();
        self.terminal.deinit(gpa);
        gpa.destroy(self);
    }

    fn fromHandler(handler: *vt.TerminalStream.Handler) *PtyTerm {
        const stream: *vt.TerminalStream = @fieldParentPtr("handler", handler);
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn onWritePty(handler: *vt.TerminalStream.Handler, bytes: []const u8) void {
        const self = fromHandler(handler);
        if (self.pty) |pty| pty.write(bytes) catch {};
    }

    fn onDeviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{};
    }

    fn onSizeReport(handler: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        const self = fromHandler(handler);
        return .{
            .rows = self.rows,
            .columns = self.cols,
            .cell_width = default_cell_w,
            .cell_height = default_cell_h,
        };
    }

    fn onOutput(ctx: *anyopaque, pty: *shell_pty.Shell, bytes: []const u8) void {
        const self: *PtyTerm = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        if (self.expected_len != 0) for (bytes) |byte| {
            if (self.expected_clipboard[self.matched_len] == byte) {
                self.matched_len += 1;
                if (self.matched_len == self.expected_len) {
                    self.expected_len = 0;
                    break;
                }
            } else self.matched_len = @intFromBool(byte == self.expected_clipboard[0]);
        };
        self.stream.nextSlice(bytes);
        self.generation +%= 1;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        pty.acknowledge(bytes.len);
    }

    fn onExited(ctx: *anyopaque, _: *shell_pty.Shell, status: shell_pty.Status) void {
        const self: *PtyTerm = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        self.exited = true;
        self.exit_status = status;
        self.generation +%= 1;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    pub fn resize(self: *PtyTerm, cols: u16, rows: u16) !void {
        self.mutex.lockUncancelable(self.io);
        self.cols = cols;
        self.rows = rows;
        try self.terminal.resize(self.gpa, .{
            .cols = cols,
            .rows = rows,
            .cell_size_px = .{ .width = default_cell_w, .height = default_cell_h },
        });
        self.generation +%= 1;
        self.mutex.unlock(self.io);
        if (self.pty) |pty| pty.resize(.{
            .cols = cols,
            .rows = rows,
            .width_px = @as(u32, cols) * default_cell_w,
            .height_px = @as(u32, rows) * default_cell_h,
        });
    }

    pub fn sendRaw(self: *PtyTerm, bytes: []const u8) !void {
        const pty = self.pty orelse return error.ProcessExited;
        try pty.write(bytes);
    }

    /// Match the exact OSC 52 payload, even when split across PTY reads.
    /// No access to the machine's clipboard is involved.
    pub fn expectClipboard(self: *PtyTerm, command: []const u8, value: []const u8) !void {
        const encoder = std.base64.standard.Encoder;
        var buf: [240]u8 = undefined;
        if (encoder.calcSize(value.len) > buf.len) return error.TooLong;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.expected_len = (try std.fmt.bufPrint(&self.expected_clipboard, "\x1b]52;c;{s}\x1b\\", .{encoder.encode(&buf, value)})).len;
            self.matched_len = 0;
        }
        try self.sendText(command);
        const deadline = Io.Timestamp.now(self.io, .awake).nanoseconds + @as(i96, default_timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.expected_len != 0) {
            if (self.exited) return error.ProcessExited;
            const remaining = deadline - Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (remaining <= 0) {
                self.dumpScreenLocked("clipboard output mismatch");
                return error.WaitTimedOut;
            }
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromNanoseconds(remaining), .clock = .awake } }) catch {};
        }
    }

    pub fn sendText(self: *PtyTerm, text: []const u8) !void {
        try self.sendRaw(text);
    }

    /// Send text as a bracketed paste when the app enabled bracketed paste mode.
    pub fn sendPaste(self: *PtyTerm, text: []const u8) !void {
        const copy = try self.gpa.dupe(u8, text);
        defer self.gpa.free(copy);
        var buf: Io.Writer.Allocating = .init(self.gpa);
        defer buf.deinit();
        self.mutex.lockUncancelable(self.io);
        const parts = vt.input.encodePaste(copy, .fromTerminal(&self.terminal));
        self.mutex.unlock(self.io);
        for (parts) |part| try buf.writer.writeAll(part);
        try self.sendRaw(buf.written());
    }

    /// Encode and send a key press using the terminal's live negotiated mode
    /// (Kitty keyboard flags, application cursor keys, etc.).
    pub fn sendKey(self: *PtyTerm, key: Key, mods: Mods) !void {
        var buf: Io.Writer.Allocating = .init(self.gpa);
        defer buf.deinit();
        const unshifted: u21 = keyToUnshiftedCodepoint(key);
        const event: vt.input.KeyEvent = .{
            .action = .press,
            .key = key,
            .mods = mods,
            .unshifted_codepoint = unshifted,
        };
        self.mutex.lockUncancelable(self.io);
        var opts: vt.input.KeyEncodeOptions = .fromTerminal(&self.terminal);
        opts.macos_option_as_alt = .true;
        try vt.input.encodeKey(&buf.writer, event, opts);
        self.mutex.unlock(self.io);
        if (buf.written().len == 0) return error.KeyNotEncoded;
        try self.sendRaw(buf.written());
    }

    pub fn sendChar(self: *PtyTerm, ch: u8, mods: Mods) !void {
        const key: Key = switch (ch) {
            'a'...'z' => @fromBackingInt(@intCast(@backingInt(Key.key_a) + (ch - 'a'))),
            'A'...'Z' => @fromBackingInt(@intCast(@backingInt(Key.key_a) + (ch - 'A'))),
            '0'...'9' => @fromBackingInt(@intCast(@backingInt(Key.digit_0) + (ch - '0'))),
            '/' => .slash,
            '?' => .slash,
            ' ' => .space,
            else => return error.UnsupportedCharKey,
        };
        var actual_mods = mods;
        if (ch == '?' or (ch >= 'A' and ch <= 'Z')) actual_mods.shift = true;
        try self.sendKey(key, actual_mods);
    }

    /// Snapshot of the active viewport grid, one `\n`-separated line per row.
    pub fn screenText(self: *PtyTerm, alloc: std.mem.Allocator) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.screenTextLocked(alloc);
    }

    fn screenTextLocked(self: *PtyTerm, alloc: std.mem.Allocator) ![]const u8 {
        return self.terminal.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
    }

    pub fn rowText(self: *PtyTerm, alloc: std.mem.Allocator, row: usize) ![]u8 {
        const full = try self.screenText(alloc);
        defer alloc.free(full);
        var it = std.mem.splitScalar(u8, full, '\n');
        var i: usize = 0;
        while (it.next()) |line| : (i += 1) {
            if (i == row) return alloc.dupe(u8, std.mem.trimEnd(u8, line, " \r"));
        }
        return alloc.dupe(u8, "");
    }

    pub fn isAltScreen(self: *PtyTerm) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.terminal.screens.active_key == .alternate;
    }

    pub fn waitForAltScreen(self: *PtyTerm, expected: bool, timeout_ms: u32) !void {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if ((self.terminal.screens.active_key == .alternate) == expected) return;
            if (self.exited) {
                self.dumpScreenLocked("process exited while waiting for alt screen");
                return error.ProcessExited;
            }
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked("timed out waiting for alt screen");
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
    }

    pub fn waitForText(self: *PtyTerm, needle: []const u8, timeout_ms: u32) !void {
        return self.waitForAll(&.{needle}, timeout_ms);
    }

    pub fn waitForAll(self: *PtyTerm, needles: []const []const u8, timeout_ms: u32) !void {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            const screen = try self.screenTextLocked(self.gpa);
            defer self.gpa.free(screen);
            var matched = true;
            for (needles) |needle| {
                if (std.mem.indexOf(u8, screen, needle) == null) {
                    matched = false;
                    break;
                }
            }
            if (matched) return;
            if (self.exited) {
                self.dumpScreenLocked(needles[0]);
                return error.ProcessExited;
            }
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked(needles[0]);
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
    }

    pub fn waitForAbsent(self: *PtyTerm, needle: []const u8, timeout_ms: u32) !void {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            const screen = try self.screenTextLocked(self.gpa);
            defer self.gpa.free(screen);
            if (std.mem.indexOf(u8, screen, needle) == null) return;
            if (self.exited) {
                self.dumpScreenLocked(needle);
                return error.ProcessExited;
            }
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked(needle);
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
    }

    pub fn waitForRowContains(self: *PtyTerm, row: usize, needle: []const u8, timeout_ms: u32) !void {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            const screen = try self.screenTextLocked(self.gpa);
            defer self.gpa.free(screen);
            var it = std.mem.splitScalar(u8, screen, '\n');
            var i: usize = 0;
            while (it.next()) |line| : (i += 1) {
                if (i == row and std.mem.indexOf(u8, line, needle) != null) return;
            }
            if (self.exited) {
                self.dumpScreenLocked(needle);
                return error.ProcessExited;
            }
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked(needle);
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
    }

    /// Wait until the screen contains `needle` in one of the first `max_rows`
    /// rows below the tab bar (used to verify pinned prompts/queued banners).
    pub fn waitForTopRowsContain(self: *PtyTerm, max_rows: usize, needle: []const u8, timeout_ms: u32) !void {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            const screen = try self.screenTextLocked(self.gpa);
            defer self.gpa.free(screen);
            var it = std.mem.splitScalar(u8, screen, '\n');
            var i: usize = 0;
            while (it.next()) |line| : (i += 1) {
                if (i >= max_rows) break;
                if (std.mem.indexOf(u8, line, needle) != null) return;
            }
            if (self.exited) {
                self.dumpScreenLocked(needle);
                return error.ProcessExited;
            }
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked(needle);
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
    }

    pub fn waitForExit(self: *PtyTerm, timeout_ms: u32) !shell_pty.Status {
        const deadline_ns = Io.Timestamp.now(self.io, .awake).nanoseconds +
            @as(i96, timeout_ms) * std.time.ns_per_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.exited) {
            const now_ns = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) {
                self.dumpScreenLocked("timed out waiting for process exit");
                return error.WaitTimedOut;
            }
            const rem_ms: u64 = @intCast(@max(@divTrunc(deadline_ns - now_ns, std.time.ns_per_ms), 1));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(rem_ms, 500))), .clock = .awake } }) catch {};
        }
        return self.exit_status;
    }

    pub fn dumpScreen(self: *PtyTerm, reason: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.dumpScreenLocked(reason);
    }

    fn dumpScreenLocked(self: *PtyTerm, reason: []const u8) void {
        const screen = self.screenTextLocked(self.gpa) catch return;
        defer self.gpa.free(screen);
        const cur = self.terminal.screens.active.cursor;
        var buf: [4096]u8 = undefined;
        var w = Io.File.stderr().writer(self.io, &buf);
        const out = &w.interface;
        out.print("\n=== TTY SCREEN DUMP ({d}x{d}, alt={}, cur={d},{d}, kitty=0x{x}) — expected: {s} ===\n", .{
            self.cols,
            self.rows,
            self.terminal.screens.active_key == .alternate,
            cur.x,
            cur.y,
            self.terminal.screens.active.kitty_keyboard.current().int(),
            reason,
        }) catch {};
        var it = std.mem.splitScalar(u8, screen, '\n');
        var r: usize = 0;
        while (it.next()) |line| : (r += 1) {
            const trimmed = std.mem.trimEnd(u8, line, " \r");
            out.print("{d:0>2} | {s}\n", .{ r, trimmed }) catch {};
        }
        out.print("=== END SCREEN DUMP ===\n", .{}) catch {};
        out.flush() catch {};
    }
};

fn keyToUnshiftedCodepoint(key: Key) u21 {
    return switch (key) {
        .key_a, .key_b, .key_c, .key_d, .key_e, .key_f, .key_g, .key_h, .key_i, .key_j, .key_k, .key_l, .key_m, .key_n, .key_o, .key_p, .key_q, .key_r, .key_s, .key_t, .key_u, .key_v, .key_w, .key_x, .key_y, .key_z => @as(u21, 'a') + @as(u21, @intCast(@backingInt(key) - @backingInt(Key.key_a))),
        .digit_0, .digit_1, .digit_2, .digit_3, .digit_4, .digit_5, .digit_6, .digit_7, .digit_8, .digit_9 => @as(u21, '0') + @as(u21, @intCast(@backingInt(key) - @backingInt(Key.digit_0))),
        .slash => '/',
        .space => ' ',
        else => 0,
    };
}

/// Scripted fake provider instance for one TTY test scenario.
pub const FakeProv = struct {
    gpa: std.mem.Allocator,
    io: Io,
    child: std.process.Child,
    port: u16,
    stopped: bool = false,

    const PortReader = struct {
        io: Io,
        file: Io.File,
        done: std.atomic.Value(bool) = .init(false),
        port: ?u16 = null,

        fn run(job: *PortReader) void {
            defer job.done.store(true, .release);
            var buf: [64]u8 = undefined;
            var reader = job.file.reader(job.io, &buf);
            const line = reader.interface.takeDelimiterExclusive('\n') catch return;
            if (!std.mem.startsWith(u8, line, "PORT ")) return;
            job.port = std.fmt.parseInt(u16, std.mem.trim(u8, line[5..], " \r\n"), 10) catch null;
        }
    };

    pub fn start(
        gpa: std.mem.Allocator,
        io: Io,
        fakeprov_bin: []const u8,
        work_dir: []const u8,
        scenario_json: []const u8,
        repeat_last: bool,
    ) !FakeProv {
        const scenario_path = try std.fs.path.join(gpa, &.{ work_dir, "scenario.json" });
        defer gpa.free(scenario_path);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = scenario_path, .data = scenario_json });

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, fakeprov_bin);
        if (repeat_last) try argv.append(gpa, "--repeat-last");
        try argv.append(gpa, scenario_path);

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = work_dir },
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        });
        errdefer process_io.terminateProcessTree(&child, io, 50);

        var job = PortReader{ .io = io, .file = child.stdout.? };
        const thread = try std.Thread.spawn(.{}, PortReader.run, .{&job});
        const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 5_000 * std.time.ns_per_ms;
        while (!job.done.load(.acquire)) {
            if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                process_io.terminateProcessTree(&child, io, 50);
                thread.join();
                return error.ProviderStartTimedOut;
            }
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        thread.join();
        const port = job.port orelse return error.NoPortLine;
        return .{ .gpa = gpa, .io = io, .child = child, .port = port };
    }

    pub fn waitAndExpectSuccess(self: *FakeProv, timeout_ms: u32) !void {
        if (self.stopped) return;
        const WaitJob = struct {
            io: Io,
            child: *std.process.Child,
            done: std.atomic.Value(bool) = .init(false),
            term: ?std.process.Child.Term = null,

            fn run(j: *@This()) void {
                j.term = j.child.wait(j.io) catch null;
                j.done.store(true, .release);
            }
        };
        var job = WaitJob{ .io = self.io, .child = &self.child };
        const thread = try std.Thread.spawn(.{}, WaitJob.run, .{&job});
        const deadline = Io.Timestamp.now(self.io, .awake).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
        while (!job.done.load(.acquire)) {
            if (Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline) {
                process_io.terminateProcessTree(&self.child, self.io, 50);
                thread.join();
                self.stopped = true;
                return error.ProviderWaitTimedOut;
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        thread.join();
        self.stopped = true;
        const term = job.term orelse return error.ProviderWaitFailed;
        if (term != .exited or term.exited != 0) return error.ProviderExpectationFailed;
    }

    pub fn stop(self: *FakeProv) void {
        if (self.stopped) return;
        process_io.terminateProcessTree(&self.child, self.io, 50);
        self.stopped = true;
    }
};

/// Isolated test workspace, config, env, and daemon lifecycle for a TTY scenario.
pub const Sandbox = struct {
    gpa: std.mem.Allocator,
    io: Io,
    marlin_bin: []const u8,
    dir: temp_dir.Dir,
    work_dir: []u8,
    env: std.process.Environ.Map,
    prov: ?FakeProv = null,

    pub const InitOpts = struct {
        scenario_json: ?[]const u8 = null,
        repeat_last: bool = false,
        config_toml: ?[]const u8 = null,
        /// When true (default), writes a minimal config setting default_model
        /// to `local/testing` so scenarios land directly on the fake provider.
        /// Set false to test fresh zero-config onboarding.
        seed_local_model: bool = true,
    };

    pub fn create(
        gpa: std.mem.Allocator,
        io: Io,
        marlin_bin: []const u8,
        fakeprov_bin: []const u8,
        name: []const u8,
        opts: InitOpts,
    ) !Sandbox {
        const prefix = try std.fmt.allocPrint(gpa, "marlin-tty-{s}", .{name});
        defer gpa.free(prefix);
        var dir = try temp_dir.Dir.initFromProcess(gpa, io, prefix);
        errdefer dir.deinit();

        const work_dir = try std.fs.path.join(gpa, &.{ dir.path, "work" });
        errdefer gpa.free(work_dir);
        try Io.Dir.cwd().createDirPath(io, work_dir);

        const config_dir = try std.fs.path.join(gpa, &.{ dir.path, "config", "marlin" });
        defer gpa.free(config_dir);
        if (opts.config_toml != null or opts.seed_local_model) {
            try Io.Dir.cwd().createDirPath(io, config_dir);
            const config_path = try std.fs.path.join(gpa, &.{ config_dir, "config.toml" });
            defer gpa.free(config_path);
            const body = opts.config_toml orelse
                "setup_completed = true\n\n[model]\ndefault = \"local/testing\"\n";
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = body });
        }

        var prov: ?FakeProv = null;
        if (opts.scenario_json) |json| {
            prov = try FakeProv.start(gpa, io, fakeprov_bin, work_dir, json, opts.repeat_last);
        }
        errdefer if (prov) |*p| p.stop();

        var env = std.process.Environ.Map.init(gpa);
        errdefer env.deinit();
        const home_dir = try std.fs.path.join(gpa, &.{ dir.path, "home" });
        defer gpa.free(home_dir);
        try Io.Dir.cwd().createDirPath(io, home_dir);
        const cfg_root = try std.fs.path.join(gpa, &.{ dir.path, "config" });
        defer gpa.free(cfg_root);
        const state_root = try std.fs.path.join(gpa, &.{ dir.path, "state" });
        defer gpa.free(state_root);
        try Io.Dir.cwd().createDirPath(io, state_root);
        const sock_path = try std.fs.path.join(gpa, &.{ state_root, "daemon.sock" });
        defer gpa.free(sock_path);

        try env.put("HOME", home_dir);
        try env.put("TMPDIR", dir.path);
        try env.put("XDG_CONFIG_HOME", cfg_root);
        try env.put("XDG_STATE_HOME", state_root);
        try env.put("MARLIN_SOCKET", sock_path);
        try env.put("MARLIN_DAEMON_PGID", "inherit");
        try env.put("MARLIN_DISCOVERY", "0");
        try env.put("MARLIN_PERMISSIONS", "0");
        try env.put("MARLIN_NETWORK_BLOCKLISTS", "");
        try env.put("OTEL_EXPORTER_OTLP_ENDPOINT", "");
        try env.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "");
        try env.put("OTEL_EXPORTER_OTLP_HEADERS", "");
        try env.put("TERM", "xterm-256color");
        try env.put("COLORTERM", "truecolor");
        try env.put("SHELL", "/bin/sh");
        try env.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
        if (prov) |p| {
            const url = try std.fmt.allocPrint(gpa, "http://localhost:{d}/v1", .{p.port});
            defer gpa.free(url);
            try env.put("MARLIN_BASE_URL_LOCAL", url);
            try env.put("MARLIN_BASE_URL_OPENROUTER", url);
        }

        return .{
            .gpa = gpa,
            .io = io,
            .marlin_bin = marlin_bin,
            .dir = dir,
            .work_dir = work_dir,
            .env = env,
            .prov = prov,
        };
    }

    pub fn spawnMarlin(self: *Sandbox, args: []const []const u8, cols: u16, rows: u16) !*PtyTerm {
        return self.spawnMarlinInDir(self.work_dir, args, cols, rows);
    }

    pub fn spawnMarlinInDir(self: *Sandbox, cwd: []const u8, args: []const []const u8, cols: u16, rows: u16) !*PtyTerm {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.append(self.gpa, self.marlin_bin);
        for (args) |arg| try argv.append(self.gpa, arg);
        return PtyTerm.spawn(self.gpa, self.io, self.marlin_bin, argv.items, cwd, &self.env, cols, rows);
    }

    pub fn runMarlin(self: *Sandbox, args: []const []const u8) !process_io.Result {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.append(self.gpa, self.marlin_bin);
        for (args) |arg| try argv.append(self.gpa, arg);
        return process_io.run(self.gpa, self.io, .{
            .argv = argv.items,
            .environ_map = &self.env,
            .cwd = .{ .path = self.work_dir },
            .stdout_limit = 512 * 1024,
            .stderr_limit = 512 * 1024,
            .timeout_ms = 10_000,
        });
    }

    /// Wait until fakeprov creates `<gate>.ready` inside `work_dir`.
    pub fn waitForGateReady(self: *Sandbox, gate: []const u8, timeout_ms: u32) !void {
        const ready_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}.ready", .{ self.work_dir, gate });
        defer self.gpa.free(ready_path);
        const deadline = Io.Timestamp.now(self.io, .awake).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            if (Io.Dir.cwd().access(self.io, ready_path, .{})) |_| return else |_| {}
            if (Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline) return error.GateReadyTimedOut;
            self.io.sleep(.fromMilliseconds(15), .awake) catch {};
        }
    }

    /// Release a fakeprov gate by creating `<gate>.release` inside `work_dir`.
    pub fn releaseGate(self: *Sandbox, gate: []const u8) !void {
        const release_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}.release", .{ self.work_dir, gate });
        defer self.gpa.free(release_path);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = release_path, .data = "go\n" });
    }

    pub fn deinit(self: *Sandbox) void {
        if (self.prov) |*p| p.stop();
        // Shut down the isolated daemon cleanly before removing temp files.
        if (process_io.run(self.gpa, self.io, .{
            .argv = &.{ self.marlin_bin, "shutdown" },
            .environ_map = &self.env,
            .cwd = .{ .path = self.work_dir },
            .stdout_limit = 64 * 1024,
            .stderr_limit = 64 * 1024,
            .timeout_ms = 3_000,
        })) |res| {
            res.deinit(self.gpa);
        } else |_| {}
        self.env.deinit();
        self.gpa.free(self.work_dir);
        self.dir.deinit();
    }
};
