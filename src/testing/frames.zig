//! Measure visible changes in a real Marlin client. The Python driver owns
//! the synthetic store, environment and daemon. Nothing here ships in Marlin.
const std = @import("std");
const Io = std.Io;
const harness = @import("tty_harness.zig");
const PtyTerm = harness.PtyTerm;
const timeout = harness.default_timeout_ms;
const soak = @import("soak.zig");

fn now(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

fn elapsed(io: Io, start: i96) u64 {
    return @intCast(now(io) - start);
}

const Sample = struct {
    attach: u64,
    ready: u64,
    key: u64,
    tab: u64,
    page: u64,
    picker: u64,
    tree: u64,
    search: u64,
};

// Every transition has a precondition. A stale title, a cursor blink or an
// echoed search query must never count as a successful response.
fn actions(term: *PtyTerm, sample: *Sample, to_second: bool, tree: []const u8) !void {
    const io = term.io;
    const target = if (to_second) "BRAVOTAIL" else "ALPHATAIL";
    const previous = if (to_second) "ALPHATAIL" else "BRAVOTAIL";
    try term.waitForText(previous, timeout);
    try term.waitForAbsent(target, timeout);
    // The tab strip hides labels at high density. Check the actual root
    // count on the live tree before relying on Alt+number navigation.
    var start = now(io);
    try term.sendKey(.key_s, .{ .ctrl = true });
    try term.waitForText(tree, timeout);
    sample.tree = elapsed(io, start);
    try term.sendKey(.escape, .{});
    try term.waitForText(previous, timeout);

    start = now(io);
    try term.sendKey(if (to_second) .digit_2 else .digit_1, .{ .alt = true });
    try term.waitForText(target, timeout);
    sample.tab = elapsed(io, start);

    try term.sendText("keyprobe");
    try term.waitForText("keyprobe", timeout);
    try term.waitForAbsent("keyprobez", timeout);
    start = now(io);
    try term.sendText("z");
    try term.waitForText("keyprobez", timeout);
    sample.key = elapsed(io, start);
    try term.sendKey(.key_u, .{ .ctrl = true });
    try term.waitForAbsent("keyprobe", timeout);

    start = now(io);
    try term.sendKey(.page_up, .{});
    try term.waitForAbsent(target, timeout);
    try term.waitForText("historyline", timeout);
    sample.page = elapsed(io, start);
    try term.sendKey(.page_down, .{});
    try term.waitForText(target, timeout);

    const picker = "hosts · commands";
    try term.waitForAbsent(picker, timeout);
    start = now(io);
    try term.sendKey(.key_p, .{ .ctrl = true, .shift = true });
    try term.waitForText(picker, timeout);
    sample.picker = elapsed(io, start);
    try term.sendKey(.escape, .{});
    try term.waitForAbsent(picker, timeout);

    try term.sendText("/search frameprobe");
    try term.waitForText("frameprobe", timeout);
    try term.waitForAbsent("MATCHFOUND", timeout);
    start = now(io);
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "search results", "MATCHFOUND" }, timeout);
    sample.search = elapsed(io, start);
    try term.sendKey(.escape, .{});
    try term.waitForAbsent("MATCHFOUND", timeout);
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len != 8) return error.InvalidBenchmark;
    const io = init.io;
    const a = init.arena.allocator();
    const bin = args[0];
    const count = try std.fmt.parseInt(usize, args[1], 10);
    const daemon = try std.fmt.parseInt(std.posix.pid_t, args[2], 10);
    const handle = args[3];
    const remote = std.mem.eql(u8, args[4], "pipe");
    const idle_ms = try std.fmt.parseInt(u32, args[5], 10);
    const tree = try std.fmt.allocPrint(a, "work tree — {s} sessions", .{args[6]});
    const argv: []const []const u8 = if (remote)
        &.{ bin, "--remote", "bench", "attach", handle }
    else
        &.{ bin, "attach", handle };
    const samples = try a.alloc(Sample, count);
    // Warm up OS caches, then start a fresh client for each attach. Only
    // the final one stays connected for the steady-state key measurements.
    for (0..count + 1) |i| {
        const start = now(io);
        // Warmup explicitly selects alpha so subsequent bare launches exercise
        // saved focus, even though the newest root in this store is different.
        const launch = if (i > 0 and std.mem.eql(u8, args[7], "resume")) argv[0 .. argv.len - 2] else argv;
        const term = try PtyTerm.spawn(init.gpa, io, bin, launch, ".", init.environ_map, 120, 36);
        defer term.destroy();
        try term.waitForText("ALPHATAIL", timeout);
        if (i > 0) samples[i - 1].attach = elapsed(io, start);
        // A visible tail can precede the catalog by a whole round trip.
        try term.sendKey(.key_s, .{ .ctrl = true });
        try term.waitForText(tree, timeout);
        if (i > 0) samples[i - 1].ready = elapsed(io, start);
        try term.sendKey(.escape, .{});
        try term.waitForText("ALPHATAIL", timeout);
        if (i == count) {
            var warmup: Sample = undefined;
            try actions(term, &warmup, true, tree);
            try actions(term, &warmup, false, tree);
            for (samples, 0..) |*sample, j| try actions(term, sample, j % 2 == 0, tree);

            const pid = term.pty.?.pid;
            const client_stats = try soak.Sample.read(a, io, pid);
            const daemon_stats = try soak.Sample.read(a, io, daemon);
            const client_cpu = try soak.cpuTimeNs(io, pid);
            const daemon_cpu = try soak.cpuTimeNs(io, daemon);
            const before = generation(term);
            const idle_start = now(io);
            try io.sleep(.fromMilliseconds(idle_ms), .awake);
            const idle_ns = elapsed(io, idle_start);
            const chunks = generation(term) -% before;
            const report = try std.json.Stringify.valueAlloc(a, .{
                .samples_ns = samples,
                .client = client_stats,
                .daemon = daemon_stats,
                .idle_ns = idle_ns,
                .idle_client_cpu_ns = try soak.cpuTimeNs(io, pid) - client_cpu,
                .idle_daemon_cpu_ns = try soak.cpuTimeNs(io, daemon) - daemon_cpu,
                .idle_output_chunks = chunks,
            }, .{});
            try Io.File.stdout().writeStreamingAll(io, report);
        }
        try @import("tty_runner.zig").detachCleanly(term);
    }
}

fn generation(term: *PtyTerm) u64 {
    term.mutex.lockUncancelable(term.io);
    defer term.mutex.unlock(term.io);
    return term.generation;
}
