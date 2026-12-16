//! The driver owns a disposable store. Keep one PTY and one client alive
//! throughout, including across handovers to different daemon processes.
const std = @import("std");
const harness = @import("tty_harness.zig");
const timeout = harness.default_timeout_ms;
const PtyTerm = harness.PtyTerm;

fn daemonPid(init: std.process.Init, bin: []const u8, reboot: bool) !u64 {
    const res = try @import("process_io").run(init.gpa, init.io, .{
        .argv = if (reboot) &.{ bin, "reboot", "--then", "diagnostics", "--daemon", "--json" } else &.{ bin, "diagnostics", "--daemon", "--json" },
        .environ_map = init.environ_map,
        .timeout_ms = 30_000,
    });
    defer res.deinit(init.gpa);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("daemon command failed: {s}\n", .{res.stderr});
        return error.DaemonCommandFailed;
    }
    const identity = try std.json.parseFromSlice(struct { daemon_pid: u64 }, init.gpa, res.stdout, .{ .ignore_unknown_fields = true });
    defer identity.deinit();
    if (identity.value.daemon_pid == 0) return error.NoDaemon;
    return identity.value.daemon_pid;
}

fn overlay(term: *PtyTerm, tree: ?[]const u8) !void {
    const marker = tree orelse "hosts · commands";
    try term.waitForAbsent(marker, timeout);
    if (tree != null)
        try term.sendKey(.key_s, .{ .ctrl = true })
    else
        try term.sendKey(.key_p, .{ .ctrl = true, .shift = true });
    try term.waitForText(marker, timeout);
    try term.sendKey(.escape, .{});
    try term.waitForAbsent(marker, timeout);
}

fn clear(term: *PtyTerm, draft: []const u8) !void {
    try term.sendKey(.key_u, .{ .ctrl = true });
    try term.waitForAbsent(draft, timeout);
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len != 6) return error.InvalidDay;
    const bin = args[0];
    const steps = try std.fmt.parseInt(usize, args[2], 10);
    const roots = try std.fmt.parseInt(usize, args[3], 10);
    const seed = try std.fmt.parseInt(u64, args[4], 10);
    const restarts = try std.fmt.parseInt(usize, args[5], 10);
    if (roots < 2 or roots > steps or restarts >= steps) return error.InvalidDay;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const a = init.arena.allocator();
    const tree = try std.fmt.allocPrint(a, "work tree — {d} sessions", .{roots});
    const tails = try a.alloc([]const u8, roots);
    for (tails, 1..) |*tail, n| tail.* = try std.fmt.allocPrint(a, "END_{d}_", .{n});
    const term = try PtyTerm.spawn(init.gpa, init.io, bin, &.{ bin, "attach", args[1] }, ".", init.environ_map, 120, 36);
    defer term.destroy();
    var tab: usize = 0;
    try term.waitForText(tails[tab], timeout);
    try overlay(term, tree);
    var pid = try daemonPid(init, bin, false);
    var done: usize = 0;
    var tall = true;
    for (0..steps) |step| {
        const op = random.uintLessThan(u8, 7);
        errdefer std.debug.print("daily: seed {d}, step {d}, tab {d}, action {d}, restarts {d}\n", .{ seed, step, tab + 1, op, done });
        var buf: [64]u8 = undefined;
        const draft = try std.fmt.bufPrint(&buf, "draft-{d}-界", .{step});
        if (done < restarts and step == (done + 1) * steps / (restarts + 1)) {
            try term.sendText(draft);
            try term.waitForText(draft, timeout);
            const next = try daemonPid(init, bin, true);
            if (next == pid) return error.DaemonDidNotRestart;
            pid = next;
            done += 1;
            try term.waitForAll(&.{ "Marlin restarted", tails[tab], draft }, timeout);
            try clear(term, draft);
            try overlay(term, tree);
        }
        switch (op) {
            0 => try overlay(term, null),
            1 => try overlay(term, tree),
            2 => {
                try term.sendKey(.page_up, .{});
                try term.waitForAbsent(tails[tab], timeout);
                try term.waitForText("history ", timeout);
                try term.sendKey(.page_down, .{});
            },
            3 => {
                tall = !tall;
                try term.resize(random.intRangeAtMost(u16, 76, 144), if (tall) 36 else 24);
                try term.waitForRowContains(if (tall) 33 else 21, "❯", timeout);
            },
            4, 5 => {
                if (op == 4) try term.sendText(draft) else try term.sendPaste(draft);
                try term.waitForText(draft, timeout);
                try term.sendKey(.backspace, .{});
                try term.waitForAbsent(draft, timeout);
                try clear(term, "draft-");
            },
            else => {
                try term.sendText(draft);
                try term.waitForText(draft, timeout);
                // Alt+arrows are word motions with a draft. Normal-mode
                // arrows always move through the tab strip.
                try term.sendKey(.escape, .{});
                try term.waitForText(": draft-", timeout);
                try term.sendKey(.arrow_left, .{});
                try term.waitForText(tails[(tab + roots - 1) % roots], timeout);
                try term.waitForAbsent(draft, timeout);
                try term.sendKey(.arrow_right, .{});
                try term.waitForAll(&.{ tails[tab], draft }, timeout);
                try term.sendText("i");
                try term.waitForText("❯ draft-", timeout);
                try clear(term, draft);
            },
        }
        try term.waitForText(tails[tab], timeout);
        // Sweep every root before taking a random walk. Never count a tab
        // label as proof that the right transcript was restored.
        const forward = step < roots or random.boolean();
        const previous = tab;
        tab = (tab + (if (forward) @as(usize, 1) else roots - 1)) % roots;
        try term.sendKey(if (forward) .arrow_right else .arrow_left, .{ .alt = true });
        try term.waitForText(tails[tab], timeout);
        try term.waitForAbsent(tails[previous], timeout);
    }
    if (done != restarts) return error.MissedRestart;
    try @import("tty_runner.zig").detachCleanly(term);
    std.debug.print("daily: {d} steps, {d} tabs, {d} handovers, seed {d} passed\n", .{ steps, roots, done, seed });
}
