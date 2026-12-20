const std = @import("std");
const pane = @import("pane_ui.zig");
const tui = @import("tui.zig");
const proto = @import("../core/proto.zig");
const expect = std.testing.expect;
test {
    std.testing.refAllDecls(pane);
}

test "agent pane requests stay in their foreground session and keep question, stream, approval and input separate" {
    const a = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    var wire: std.Io.Writer.Allocating = .init(a);
    defer wire.deinit();
    var conn: @import("attach.zig").Conn = undefined;
    conn.gpa = a;
    conn.writer = &wire.writer;
    var ws: tui.Workspace = undefined;
    ws.panes = .{};
    ws.focus = null;
    defer ws.panes.deinit(a);
    const host = try a.create(tui.Host);
    defer a.destroy(host);
    host.workspace = &ws;
    const app = &host.app;
    app.* = .{ .host = host, .gpa = a, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = @import("editor.zig").init(a) } };
    defer app.deinit();
    app.view.editor.insertSlice("private draft");
    app.replaceSessionSummaries(&.{
        .{ .sid = 7, .title = "chat", .cwd = "/work", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 8, .title = "test", .cwd = "/work", .model = "m", .status = "idle", .created_at = 2, .running = false },
    });
    const request = proto.DaemonMsg{ .show_pane = .{ .sid = 7, .target_sid = 8 } };
    app.terminal_focused = false;
    app.handleDaemonLine(try proto.encode(a, request));
    try expect(!ws.panes.active());
    app.terminal_focused = true;
    app.handleDaemonLine(try proto.encode(a, request));
    try expect(ws.panes.active());
    const size = wire.written().len;
    app.handleDaemonLine(try proto.encode(a, request));
    try expect(size == wire.written().len);
    app.handleDaemonLine(try proto.encode(a, proto.DaemonMsg{ .delta = .{ .sid = 8, .turn_id = 1, .text = "BUILDING" } }));
    app.handleDaemonLine(try proto.encode(a, proto.DaemonMsg{ .question_request = .{ .sid = 8, .question_id = "q", .question = "Which?", .options = &.{ "1", "2" } } }));
    try expect(app.view.sid == 7 and app.view.question == null and app.view.delta.items.len == 0);
    try std.testing.expectEqualStrings("private draft", app.view.editor.text.items);
    const side = app.saved_views.get(8).?;
    try expect(side.question != null);
    try std.testing.expectEqualStrings("BUILDING", side.delta.items);
    const args = try std.json.Stringify.valueAlloc(a, .{ .command = "test" }, .{});
    defer a.free(args);
    app.handleDaemonLine(try proto.encode(a, proto.DaemonMsg{ .approval_request = .{ .sid = 8, .approval_id = "approved", .call_id = "id", .tool = "bash", .args_json = args } }));
    try expect(app.view.pending == null and side.pending != null);
    const screen = @import("panes.zig").Rect{ .w = 121, .h = 31, .y = 1 };
    const tree = &ws.panes;
    tree.at(tree.root).split.?.axis = .columns;
    tree.layout(screen);
    app.pane_rect = tree.at(tree.focus).rect;
    try expect(pane.mouse(app, .{ .type = .press, .button = .left, .mods = .{}, .col = 60, .row = 3 }) == null);
    _ = pane.mouse(app, .{ .type = .drag, .button = .left, .mods = .{}, .col = 75, .row = 3 });
    _ = pane.mouse(app, .{ .type = .release, .button = .left, .mods = .{}, .col = 75, .row = 3 });
    tree.layout(screen);
    try expect(tree.at(tree.focus).rect.w == 75 and tree.drag == null);
    try expect(pane.mouse(app, .{ .type = .press, .button = .left, .mods = .{}, .col = 80, .row = 3 }) == null);
    try expect(app.view.sid == 8 and app.view.pending != null);
    pane.key(app, .{ .codepoint = 'c' });
    try expect(app.view.sid == 7 and !ws.panes.active());
    try std.testing.expectEqualStrings("private draft", app.view.editor.text.items);
}

test "local window commands never become remote drafts" {
    const cmd = @import("commands.zig");
    try expect(cmd.isLocalShellInput("/split ! my secret"));
    try expect(cmd.isLocalShellInput("/vsplit !echo secret"));
    try expect(!cmd.isLocalShellInput("/split !! pwd"));
}
