//! A remote turn completes while the client's encrypted transport is down.
//! The observer attaches directly to the isolated daemon, so a replay cannot
//! accidentally pass merely because the turn finished after reconnection.
const std = @import("std");
const Io = std.Io;
const harness = @import("tty_harness.zig");
const timeout = harness.default_timeout_ms;
const process_io = @import("process_io");

fn event(a: std.mem.Allocator, text: []const u8, stop: bool) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .choices = .{.{ .delta = .{ .content = text }, .finish_reason = if (stop) @as(?[]const u8, "stop") else null }},
    }, .{});
}

fn nextLogin(server: *Io.net.Server, io: Io) !Io.net.Stream {
    var fds = [_]std.c.pollfd{.{ .fd = server.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
    if (std.c.poll(&fds, 1, timeout) != 1) return error.SshLoginTimedOut;
    const link = try server.accept(io);
    errdefer link.close(io);
    var writer = link.writer(io, &.{});
    try writer.interface.writeAll("R");
    try writer.interface.flush();
    return link;
}

pub fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len != 3) return error.ExpectedMarlinFakeProviderAndPeer;
    const io = init.io;
    const a = init.arena.allocator();
    const bin = try Io.Dir.cwd().realPathFileAlloc(io, args[0], a);
    const fake = try Io.Dir.cwd().realPathFileAlloc(io, args[1], a);
    const peer = try Io.Dir.cwd().realPathFileAlloc(io, args[2], a);
    var history: std.ArrayList(u8) = .empty;
    for (0..80) |i| try history.print(a, "Reading position {d:0>3}\n", .{i});
    try history.appendSlice(a, "HISTORY_END");
    const scenario = try std.json.Stringify.valueAlloc(a, .{ .steps = .{
        .{ .expect_contains = .{"seed history"}, .sse = .{ try event(a, history.items, true), "[DONE]" } },
        .{ .expect_contains = .{"finish while away"}, .pause_after_events = 1, .sse = .{
            try event(a, "TURN_STARTED", false), try event(a, "\nMore lines arrived\nwhile the laptop\nwas asleep.\nOFFLINE_RESULT", true), "[DONE]",
        } },
    } }, .{});
    var remote = try harness.Sandbox.create(init.gpa, io, bin, fake, "sh", .{ .scenario_json = scenario });
    defer remote.deinit();
    const observer = try remote.spawnMarlin(&.{}, 100, 32);
    defer observer.destroy();
    try observer.waitForText("local/testing", timeout);
    try observer.sendText("seed history\r");
    try observer.waitForAll(&.{ "HISTORY_END", "idle · local/testing" }, timeout);

    var local = try harness.Sandbox.create(init.gpa, io, bin, fake, "sc", .{});
    defer local.deinit();
    const keys = try process_io.run(init.gpa, io, .{
        .argv = &.{ peer, "setup" },
        .cwd = .{ .path = local.work_dir },
        .environ_map = &local.env,
        .timeout_ms = timeout,
    });
    defer keys.deinit(init.gpa);
    if (keys.term != .exited or keys.term.exited != 0) return error.SshSetupFailed;
    try local.env.put("MARLIN_TEST_PEER", peer);
    try local.env.put("MARLIN_TEST_BIN", bin);
    try local.env.put("MARLIN_TEST_SOCKET", remote.env.get("MARLIN_SOCKET").?);
    try local.env.put("PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{local.work_dir}));
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ local.work_dir, "ssh" }),
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\unset MARLIN_REMOTE
        \\export MARLIN_SOCKET="$MARLIN_TEST_SOCKET"
        \\exec /usr/bin/ssh -F config "$@"
        \\
        ,
    });
    const path = try std.fs.path.join(a, &.{ local.work_dir, "control" });
    const addr = try Io.net.UnixAddress.init(path);
    var control = try addr.listen(io, .{});
    defer control.deinit(io);
    const client = try local.spawnMarlin(&.{ "--remote", "sleep-test" }, 100, 32);
    defer client.destroy();
    errdefer client.dumpScreen("SSH sleep and resume");
    const row = 10;
    const anchor = blk: {
        const first = try nextLogin(&control, io);
        defer first.close(io);
        try client.waitForText("HISTORY_END", timeout);
        try client.sendText("finish while away\r");
        try client.waitForAll(&.{ "finish while away", "running · local/testing" }, timeout);
        try client.sendText("unsent-draft");
        try client.waitForText("unsent-draft", timeout);
        try client.sendKey(.page_up, .{});
        try client.waitForAbsent("HISTORY_END", timeout);
        try client.waitForRowContains(row, "Reading position", timeout);
        break :blk try client.rowText(a, row);
    };
    try client.waitForText("reconnecting", timeout);
    try remote.prov.?.child.stdin.?.writeStreamingAll(io, "R");
    try observer.waitForAll(&.{ "OFFLINE_RESULT", "idle · local/testing" }, timeout);
    try client.waitForAbsent("OFFLINE_RESULT", timeout);
    const second = try nextLogin(&control, io);
    defer second.close(io);
    try client.waitForAll(&.{ "reconnected", "unsent-draft", "idle · local/testing" }, timeout);
    try client.waitForRowContains(row, anchor, timeout);
    try client.waitForAbsent("Broken pipe", timeout);
    try client.sendText("G");
    try client.waitForAll(&.{ "OFFLINE_RESULT", "unsent-draft" }, timeout);
    const text = try client.screenText(a);
    if (std.mem.count(u8, text, "OFFLINE_RESULT") != 1) return error.DuplicateResult;
    try @import("tty_runner.zig").detachCleanly(client);
    try @import("tty_runner.zig").detachCleanly(observer);
    try remote.prov.?.waitAndExpectSuccess(timeout);
    std.debug.print("SSH sleep: encrypted reconnect, draft, reading position and offline result passed\n", .{});
}
