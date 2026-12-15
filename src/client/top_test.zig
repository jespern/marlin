//! Unit tests for top.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in top.zig.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const proto = @import("../core/proto.zig");
const session_handle = @import("../core/session_handle.zig");
const attach = @import("attach.zig");
const render = @import("render.zig");
const Palette = render.Palette;

const top = @import("top.zig");
const RowView = top.RowView;
const computeColumns = top.computeColumns;
const formatAge = top.formatAge;
const orderedRows = top.orderedRows;
const orderedActivityIndices = top.orderedActivityIndices;
const rowDepth = top.rowDepth;
const selectedWorkIndex = top.selectedWorkIndex;
const truncateLeft = top.truncateLeft;
const workRows = top.workRows;

test {
    std.testing.refAllDecls(top);
}

test "top age labels use compact units" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("-", formatAge(&buf, 0, 59_000));
    try std.testing.expectEqualStrings("59s", formatAge(&buf, 1_000, 60_000));
    try std.testing.expectEqualStrings("1m", formatAge(&buf, 1_000, 61_000));
    try std.testing.expectEqualStrings("2h", formatAge(&buf, 1_000, 1_000 + 2 * 60 * 60 * 1000));
    try std.testing.expectEqualStrings("2d", formatAge(&buf, 1_000, 1_000 + 48 * 60 * 60 * 1000));
}

test "top columns shed optional fields on narrow terminals" {
    try std.testing.expect(computeColumns(100).cwd > 0);
    try std.testing.expect(computeColumns(60).model > 0);
    try std.testing.expectEqual(@as(usize, 0), computeColumns(45).model);
    try std.testing.expectEqual(@as(usize, 0), computeColumns(70).cwd);
}

test "top truncation keeps utf8 boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const short = try truncateLeft(arena_state.allocator(), "alpha/βeta/file", 8);
    try std.testing.expect(std.unicode.utf8ValidateSlice(short));
    try std.testing.expect(render.displayWidth(short) <= 8);
}

test "top hierarchy depth follows parent chains" {
    const rows = [_]RowView{
        .{ .sid = 1, .parent_sid = null, .kind = .root, .state = .idle, .created_at = 1, .title = "root", .cwd = "/", .model = "m" },
        .{ .sid = 2, .parent_sid = 1, .kind = .task_child, .state = .idle, .created_at = 2, .title = "child", .cwd = "/", .model = "m" },
        .{ .sid = 3, .parent_sid = 2, .kind = .task_child, .state = .idle, .created_at = 3, .title = "grandchild", .cwd = "/", .model = "m" },
    };
    try std.testing.expectEqual(@as(usize, 0), rowDepth(&rows, rows[0]));
    try std.testing.expectEqual(@as(usize, 1), rowDepth(&rows, rows[1]));
    try std.testing.expectEqual(@as(usize, 2), rowDepth(&rows, rows[2]));
}

test "top orders oldest roots first while keeping descendants together" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = [_]RowView{
        .{ .sid = 30, .parent_sid = null, .kind = .root, .state = .idle, .created_at = 30, .title = "newest", .cwd = "/", .model = "m" },
        .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .state = .idle, .created_at = 22, .title = "later child", .cwd = "/", .model = "m" },
        .{ .sid = 10, .parent_sid = null, .kind = .root, .state = .idle, .created_at = 10, .title = "oldest", .cwd = "/", .model = "m" },
        .{ .sid = 20, .parent_sid = null, .kind = .root, .state = .idle, .created_at = 20, .title = "middle", .cwd = "/", .model = "m" },
        .{ .sid = 22, .parent_sid = 20, .kind = .task_child, .state = .idle, .created_at = 21, .title = "earlier child", .cwd = "/", .model = "m" },
    };
    const ordered = try orderedRows(arena_state.allocator(), &rows);
    try std.testing.expectEqualSlices(u64, &.{ 10, 20, 22, 21, 30 }, &.{
        ordered[0].sid,
        ordered[1].sid,
        ordered[2].sid,
        ordered[3].sid,
        ordered[4].sid,
    });
}

test "activity tree orders descendants and retains orphans and cycles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const items = [_]proto.GuestActivity{
        .{ .id = "nested", .parent_id = "agent", .kind = .process, .name = "Bash" },
        .{ .id = "orphan", .parent_id = "missing", .kind = .tool, .name = "Read" },
        .{ .id = "agent", .kind = .agent, .name = "Scout" },
        .{ .id = "cycle-a", .parent_id = "cycle-b", .kind = .agent, .name = "A" },
        .{ .id = "cycle-b", .parent_id = "cycle-a", .kind = .agent, .name = "B" },
    };
    const order = try orderedActivityIndices(arena_state.allocator(), &items);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0, 3, 4 }, order);
}

test "top row exposes live work counts in its title" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const segments = try top.rowSegments(arena_state.allocator(), .{
        .sid = 1,
        .parent_sid = null,
        .kind = .root,
        .state = .running,
        .created_at = 1,
        .title = "root",
        .cwd = "/",
        .model = "claudecode/sonnet",
        .activity_count = 3,
        .agent_count = 2,
        .process_count = 1,
    }, try top.CatalogHandles.init(arena_state.allocator(), &.{1}), .{ .title = 60 }, 1000, false);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (segments) |segment| try text.appendSlice(std.testing.allocator, segment.text);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "2 agents, 1 proc") != null);
}

test "work tree flattens sessions and their activity into one navigable order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = [_]RowView{
        .{ .sid = 20, .parent_sid = null, .kind = .root, .state = .running, .created_at = 20, .title = "root", .cwd = "/", .model = "m" },
        .{ .sid = 30, .parent_sid = null, .kind = .root, .state = .idle, .created_at = 30, .title = "next", .cwd = "/", .model = "m" },
    };
    const activity = [_]proto.GuestActivity{
        .{ .id = "shell", .parent_id = "agent", .kind = .process, .name = "Bash", .detail = "sleep 20" },
        .{ .id = "agent", .kind = .agent, .name = "Scout" },
    };
    const work = try workRows(arena_state.allocator(), &rows, &.{.{ .sid = 20, .items = &activity }});
    try std.testing.expectEqual(@as(usize, 4), work.len);
    try std.testing.expectEqual(@as(?usize, 0), selectedWorkIndex(work, 20, null));
    try std.testing.expectEqual(@as(?usize, 1), selectedWorkIndex(work, 20, 0));
    try std.testing.expectEqual(@as(?usize, 2), selectedWorkIndex(work, 20, 1));
    try std.testing.expectEqual(@as(?usize, 3), selectedWorkIndex(work, 30, null));
    try std.testing.expectEqual(@as(usize, 1), work[1].activity.depth);
    try std.testing.expectEqual(@as(usize, 2), work[2].activity.depth);
    try std.testing.expectEqualStrings("agent", work[1].activity.item.id);
    try std.testing.expectEqualStrings("shell", work[2].activity.item.id);
}

test "activity output preserves blank lines for the scrollable viewer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const lines = try top.outputLines(arena_state.allocator(), "one\n\nthree\n");
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    try std.testing.expectEqualStrings("one", lines[0]);
    try std.testing.expectEqualStrings("", lines[1]);
    try std.testing.expectEqualStrings("three", lines[2]);
    try std.testing.expectEqualStrings("", lines[3]);
}

test "top applies status updates so killed or finished task children stop reading running" {
    // Case: `x` on a running tree stopped the children in the daemon, but
    // top only listened for upserts, and untitled task children never get
    // one after creation — the rows stayed `running` indefinitely.
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var view = top.Top{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .now_ms = 0 };
    defer view.deinit();
    const child = proto.SessionInfo{
        .sid = 7,
        .parent_sid = 1,
        .kind = .task_child,
        .title = "child",
        .model = "m",
        .status = "running",
        .state = .running,
        .created_at = 0,
        .running = true,
    };
    view.handleLine(try proto.encode(gpa, proto.DaemonMsg{ .session_upsert = .{ .session = child } }));
    try std.testing.expectEqual(proto.SessionState.running, view.rows.items[0].state);
    view.handleLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 7, .state = .idle } }));
    try std.testing.expectEqual(proto.SessionState.idle, view.rows.items[0].state);
    // Unknown sids are ignored rather than inventing rows.
    view.handleLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 99, .state = .running } }));
    try std.testing.expectEqual(@as(usize, 1), view.rows.items.len);
}

test "standalone top owns global activity snapshots and clears them" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var view = top.Top{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .now_ms = 0 };
    defer view.deinit();
    view.handleLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{
        .sid = 7,
        .items = &.{.{ .id = "proc", .kind = .process, .name = "Bash", .detail = "sleep 20" }},
    } }));
    try std.testing.expectEqual(@as(usize, 1), view.activity(7).len);
    try std.testing.expectEqualStrings("sleep 20", view.activity(7)[0].detail);
    view.handleLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{ .sid = 7, .items = &.{} } }));
    try std.testing.expectEqual(@as(usize, 0), view.activity(7).len);
}

test "activity rows show a subagent's model, falling back to the work kind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("claude-haiku-5-5", try top.activityModelLabel(arena, .{ .id = "a", .kind = .agent, .name = "Agent", .model = "claude-haiku-5-5" }));
    try std.testing.expectEqualStrings("gpt-5.5", try top.activityModelLabel(arena, .{ .id = "a", .kind = .agent, .name = "Agent", .model = "openai/gpt-5.5" }));
    try std.testing.expectEqualStrings("gemini-4-neon/high", try top.activityModelLabel(arena, .{ .id = "a", .kind = .agent, .name = "Agent", .model = "gemini-4-neon-high" }));
    try std.testing.expectEqualStrings("agent", try top.activityModelLabel(arena, .{ .id = "a", .kind = .agent, .name = "Agent" }));
    try std.testing.expectEqualStrings("process", try top.activityModelLabel(arena, .{ .id = "p", .kind = .process, .name = "Bash" }));
}

test "live tree handles use the full catalog even if the colliding session is hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const known = [_]u64{ 64_176, 3, 42, 62_757, 117 };
    const catalog = try top.CatalogHandles.init(arena.allocator(), &known);
    for ([_]u64{ 62_757, 3, 64_176, 117, 91 }) |sid| {
        var expected: session_handle.Full = undefined;
        var fallback: session_handle.Full = undefined;
        try std.testing.expectEqualStrings(session_handle.display(&expected, sid, &known), catalog.get(sid, &fallback));
    }
}

test "a flat live tree preserves timestamp order with session IDs as tie breakers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rows: [1000]RowView = undefined;
    for (&rows, 0..) |*row, i| {
        const sid = rows.len - i;
        row.* = .{ .sid = sid, .parent_sid = null, .kind = .root, .state = .idle, .created_at = @intCast(sid / 2), .title = "", .cwd = "/", .model = "local" };
    }
    const ordered = try orderedRows(arena.allocator(), &rows);
    try std.testing.expectEqual(rows.len, ordered.len);
    for (ordered, 1..) |row, i| try std.testing.expectEqual(i, row.sid);
}
