const std = @import("std");
const workspace = @import("workspace.zig");
const Io = std.Io;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

test "workspace names stay under the state directory" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", "/state");
    for ([_][]const u8{ "", "../work", "a/b", "." }) |bad| try expectError(error.InvalidWorkspace, workspace.path(a, &env, bad));
    const file = try workspace.path(a, &env, "work-2");
    defer a.free(file);
    try std.testing.expectEqualStrings("/state/marlin/workspaces/work-2.json", file);
}

test "workspace replacement keeps selections on hosts with overlapping session ids" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(a, io, "marlin-workspace");
    defer temp.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();
    const file = try std.fs.path.join(mem, &.{ temp.path, "nested", "work.json" });
    const local = workspace.Selection{ .name = "local", .sid = 1 };
    const remote = workspace.Selection{ .name = "work", .sid = 1, .positions = &.{.{ .sid = 1, .rows = 30 }} };
    try workspace.write(a, io, file, .{ .hosts = &.{ local, local }, .active = "local" });
    try expectError(error.InvalidWorkspace, workspace.read(mem, io, file));
    try workspace.write(a, io, file, .{ .hosts = &.{ remote, local }, .active = "work", .shell = .{ .id = 2, .created_at_ms = 99 } });
    const layout = try workspace.read(mem, io, file);
    try std.testing.expectEqualStrings("work", layout.active);
    try expect(layout.hosts[0].positions[0].rows == 30);
    try expect(layout.hosts[1].positions.len == 0);
    try expect(layout.shell.?.created_at_ms == 99);
}

test "compact host marks reserve home for local and stay distinct during parallel connects" {
    const tui = @import("tui.zig");
    var ws: tui.Workspace = undefined;
    ws.hosts = .empty;
    ws.connecting = .empty;
    defer ws.hosts.deinit(std.testing.allocator);
    defer ws.connecting.deinit(std.testing.allocator);
    var first: tui.Host = undefined;
    var second: tui.Host = undefined;
    var buf: [32]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try eq("⌂", ws.tabMark("local", &buf));
    try eq("l", ws.tabMark("ssh:local", &buf));
    first.tab_mark = ws.tabMark("jesper@Victory.local", &first.mark_buf);
    try eq("v", first.tab_mark);
    try ws.hosts.append(std.testing.allocator, &first);
    second.tab_mark = ws.tabMark("venus", &second.mark_buf);
    try eq("ve", second.tab_mark);
    try ws.connecting.append(std.testing.allocator, &second);
    try eq("ver", ws.tabMark("verona", &buf));
    try eq("v", first.tab_mark);
    try eq("@1·", ws.tabMark("10.0.0.1", &buf));
}

test "focus survives a fresh client and stays separate across local sockets and SSH hosts" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-focus");
    defer temp.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_STATE_HOME", temp.path);
    const local = workspace.Focus{ .sid = 9, .shell = .{ .id = 4, .created_at_ms = 80 } };
    const remote = workspace.Focus{ .sid = 12_345_678_901_234_567_890, .web = true };
    try expect(workspace.Focus.load(a, io, &env, "local") == null);
    try local.save(gpa, io, &env, "local");
    try remote.save(gpa, io, &env, "user@work");
    try std.testing.expectEqualDeep(local, workspace.Focus.load(a, io, &env, "local").?);
    try expect(workspace.Focus.load(a, io, &env, "other") == null);
    try env.put("MARLIN_SOCKET", "/tmp/other.sock");
    try expect(workspace.Focus.load(a, io, &env, "local") == null);
    try std.testing.expectEqualDeep(remote, workspace.Focus.load(a, io, &env, "user@work").?);
}
