//! Per-session state of a shell session (`!!`), owned by its SessionView so
//! it travels with the session between tabs.
const std = @import("std");
const shell_term = @import("shell_term.zig");
const Line = @import("render.zig").Line;
const vt = @import("ghostty-vt");

pub const ShellState = struct {
    gpa: std.mem.Allocator,
    request_id: u64 = 0,
    /// Null until the daemon confirms the shell.
    shell_id: ?u64 = null,
    /// The one command `!! <command>` is running; empty for an interactive `!!`.
    command: []u8 = &.{},
    /// Null until the first snapshot arrives.
    emulator: ?*shell_term.Emulator = null,
    /// False while the connection is down, until reattached.
    attached: bool = true,
    capture: bool = false,
    /// A one-off local command occupies its originating session's tab.
    /// Client-only, never sent to the local daemon.
    inline_sid: ?u64 = null,
    local_scroll: bool = false,
    screen_top: u16 = 0,
    screen_height: u16 = 0,
    finished: bool = false,
    exit_code: ?i32 = null,
    /// Input typed before the shell was confirmed.
    pending: std.ArrayList(u8) = .empty,
    /// Grid size last told to the daemon.
    sent_cols: u16 = 0,
    sent_rows: u16 = 0,
    /// Transcript rows of the terminal (scrollback then the screen down to
    /// its cursor or last text), rebuilt when its output or the width
    /// changes.
    lines_arena: std.heap.ArenaAllocator,
    lines: []const Line = &.{},
    /// The terminal row behind each of `lines`, to place images on them.
    pins: []const vt.Pin = &.{},
    lines_generation: u64 = std.math.maxInt(u64),
    lines_width: usize = 0,
    /// How many of the screen's rows end `lines`: the empty rows below the
    /// prompt are left out, so a new shell starts right under the session's
    /// transcript instead of filling the view.
    screen_rows_shown: usize = 0,

    pub fn create(gpa: std.mem.Allocator) !*ShellState {
        const self = try gpa.create(ShellState);
        self.* = .{ .gpa = gpa, .lines_arena = .init(gpa) };
        return self;
    }

    pub fn setCommand(self: *ShellState, command: []const u8) void {
        if (std.mem.eql(u8, self.command, command)) return;
        if (self.command.len > 0) self.gpa.free(self.command);
        self.command = if (command.len > 0) self.gpa.dupe(u8, command) catch &.{} else &.{};
        self.lines_generation = std.math.maxInt(u64);
    }

    pub fn destroy(self: *ShellState) void {
        const gpa = self.gpa;
        if (self.emulator) |emulator| emulator.destroy();
        if (self.command.len > 0) gpa.free(self.command);
        self.pending.deinit(gpa);
        self.lines_arena.deinit();
        gpa.destroy(self);
    }

    pub fn live(self: *const ShellState) ?*shell_term.Emulator {
        if (!self.attached) return null;
        return self.emulator;
    }
};
