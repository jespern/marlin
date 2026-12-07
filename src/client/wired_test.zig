//! Unit tests for wired.zig (the hidden `/lain` / `/animate wired` easter egg).

const std = @import("std");
const vaxis = @import("vaxis");
const visual_effect = @import("../core/visual_effect.zig");
const wired = @import("wired.zig");
const commands = @import("commands.zig");
const Editor = @import("editor.zig");
const tui = @import("tui.zig");

test {
    std.testing.refAllDecls(wired);
}

test "wired effect parses wired and lain aliases while staying hidden from usage and autocomplete" {
    try std.testing.expectEqual(visual_effect.Kind.wired, visual_effect.Kind.parse("wired").?);
    try std.testing.expectEqual(visual_effect.Kind.wired, visual_effect.Kind.parse("lain").?);
    try std.testing.expectEqual(visual_effect.Kind.wired, visual_effect.Kind.parse("LAIN").?);
    try std.testing.expect(visual_effect.Kind.wired.hidden());
    try std.testing.expect(!visual_effect.Kind.wired.configurable());
    try std.testing.expect(visual_effect.Kind.wired.cellCapable());
    try std.testing.expectEqual(visual_effect.Kind.wired, visual_effect.Kind.wired.fallback());
    try std.testing.expect(std.mem.indexOf(u8, visual_effect.usage_list, "wired") == null);
    try std.testing.expect(std.mem.indexOf(u8, visual_effect.configurable_usage_list, "wired") == null);
    try std.testing.expect(commands.skillInvocation("/lain") == null);
    try std.testing.expect(commands.skillInvocation("/wired") == null);

    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = tui.App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    app.view.editor.insertSlice("/animate w");
    const suggestions = try commands.commandSuggestions(&app, arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), suggestions.len);
}

test "wordmarkState transitions smoothly from marlin to lain and back" {
    const start = wired.wordmarkState(10);
    try std.testing.expectEqual(@as(f32, 0.0), start.drop_mr);
    try std.testing.expectEqual(@as(f32, 0.0), start.lain_blend);

    const mid = wired.wordmarkState(150);
    try std.testing.expectEqual(@as(f32, 1.0), mid.drop_mr);
    try std.testing.expectEqual(@as(f32, 1.0), mid.lain_blend);

    const next_tx = wired.wordmarkState(240);
    try std.testing.expectEqual(@as(usize, 1), next_tx.transmission_idx);
}

test "wired pixel renderer is deterministic and animates across marlin and lain phases" {
    const gpa = std.testing.allocator;
    const w: u16 = 160;
    const h: u16 = 90;
    const a = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, a.len);
    defer gpa.free(b);

    wired.render(a, w, h, 20, 7);
    wired.render(b, w, h, 20, 7);
    try std.testing.expectEqualSlices(u8, a, b);

    wired.render(b, w, h, 150, 7);
    try std.testing.expect(!std.mem.eql(u8, a, b));
}

test "wired cell renderer draws marlin then drops m and r for lain" {
    const gpa = std.testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 80,
        .height = 24,
        .screen = &screen,
    };

    var engine = wired.Engine.init(gpa, 11);
    defer engine.deinit();
    try engine.reset(80, 24, 11);

    // Phase 0..70: 'm' is drawn on the center row.
    engine.frame = 10;
    engine.draw(win, .full_screen, 255);
    const center_y: u16 = 12;
    try std.testing.expectEqualStrings("m", win.readCell(35, center_y).?.char.grapheme);

    // Phase 120..195: 'm' and 'r' have dropped out and 'l' sits left of 'a'.
    engine.frame = 150;
    engine.draw(win, .full_screen, 255);
    try std.testing.expectEqualStrings("l", win.readCell(37, center_y).?.char.grapheme);
    try std.testing.expectEqualStrings("a", win.readCell(39, center_y).?.char.grapheme);
    try std.testing.expectEqualStrings("i", win.readCell(41, center_y).?.char.grapheme);
    try std.testing.expectEqualStrings("n", win.readCell(43, center_y).?.char.grapheme);
}

test "hidden /lain and /wired slash commands launch the wired screensaver" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = tui.App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();

    app.runCommand("/lain");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(visual_effect.Kind.wired, app.effect_engine.?.kind());
    _ = app.dismissScreensaver();

    app.runCommand("/animate wired");
    try std.testing.expectEqual(visual_effect.Kind.wired, app.ui_animation.?);
    try std.testing.expectEqual(visual_effect.Kind.wired, app.effect_engine.?.kind());
}
