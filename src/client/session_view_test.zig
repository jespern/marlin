const std = @import("std");
const views = @import("session_view.zig");
const Editor = @import("editor.zig");

test {
    std.testing.refAllDecls(views);
}

test "settling one view releases provisional text and preserves another view" {
    const gpa = std.testing.allocator;
    var first: views.SessionView = .{ .sid = 1, .editor = Editor.init(gpa) };
    defer first.deinit(gpa);
    var second: views.SessionView = .{ .sid = 2, .editor = Editor.init(gpa) };
    defer second.deinit(gpa);
    try first.delta.appendSlice(gpa, "partial answer");
    try first.reasoning_delta.appendSlice(gpa, "partial reasoning");
    try first.model.appendSlice(gpa, "local/testing");
    try first.plan.append(gpa, .{ .step = try gpa.dupe(u8, "finish"), .status = .in_progress });
    try second.delta.appendSlice(gpa, "still streaming");
    first.releaseStreamingBuffers(gpa);
    try std.testing.expectEqual(@as(usize, 0), first.delta.capacity);
    try std.testing.expectEqual(@as(usize, 0), first.reasoning_delta.capacity);
    try std.testing.expectEqualStrings("local/testing", first.model.items);
    try std.testing.expect(views.hasUnfinishedPlan(first.plan.items));
    try std.testing.expectEqualStrings("still streaming", second.delta.items);
}

test "approval previews use guest descriptions and clip decoded UTF-8 independently" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pending = views.PendingApproval{};
    @memcpy(pending.tool_buf[0..4], "Bash");
    pending.tool_len = 4;
    const prefix: [1023]u8 = @splat('x');
    const long = try std.mem.concat(arena, u8, &.{ &prefix, "🔍" });
    pending.setPreview(arena, try std.json.Stringify.valueAlloc(arena, .{
        .command = long,
        .description = "Inspect the checkout",
    }, .{}), "");
    try std.testing.expectEqualStrings("Inspect the checkout", pending.view().reason);
    try std.testing.expect(std.mem.endsWith(u8, pending.view().arg, "…"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(pending.view().arg));

    pending.setPreview(arena, try std.json.Stringify.valueAlloc(arena, .{
        .command = "git status",
        .input = .{ .toolSummary = "Check changes" },
    }, .{}), "");
    try std.testing.expectEqualStrings("Check changes", pending.view().reason);
    pending.setPreview(arena, try std.json.Stringify.valueAlloc(arena, .{
        .command = "git status",
        .reason = "  ",
    }, .{}), "");
    try std.testing.expectEqualStrings("", pending.view().reason);
    try std.testing.expectEqualStrings("git status", pending.view().arg);
}

test "MCP approval preview shows tool-defined parameters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pending = views.PendingApproval{};
    const name = "MCP marlin/ask_user";
    @memcpy(pending.tool_buf[0..name.len], name);
    pending.tool_len = name.len;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .question = "Which branch?" }, .{});
    pending.setPreview(arena, args, "");
    try std.testing.expectEqualStrings(args, pending.view().arg);
}

test "only cwd changes invalidate cached transcript links" {
    const gpa = std.testing.allocator;
    var view: views.SessionView = .{ .sid = 1, .editor = Editor.init(gpa) };
    defer view.deinit(gpa);
    view.setCwd(gpa, "/work/a");
    const epoch = view.layout_epoch;
    try view.stream_layout_cache.update(gpa, "answer\n", 80);
    view.setCwd(gpa, "/work/a");
    try std.testing.expectEqual(epoch, view.layout_epoch);
    try std.testing.expect(view.stream_layout_cache.committedRows() > 0);
    view.setCwd(gpa, "/work/b");
    try std.testing.expect(view.layout_epoch != epoch);
    try std.testing.expectEqual(@as(usize, 0), view.stream_layout_cache.committedRows());
}
