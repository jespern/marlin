//! Unit tests for render.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in render.zig.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");

const render = @import("render.zig");
const Palette = render.Palette;

test {
    std.testing.refAllDecls(render);
}

test "Bash assignments recede while the command and its arguments keep their accents" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const command = "ENV_VAR=stuff DIR=\"/tmp/my work\" zig build; export CACHE=/tmp/cache JOBS=4; result=$?; echo $result 10 ./a=b";
    const spans = try render.shellCommandSpans(scratch.allocator(), command, 0);
    for ([_][]const u8{ "ENV_VAR=stuff", "DIR=\"/tmp/my work\"", "CACHE=/tmp/cache", "JOBS=4", "result=$?" }) |token| {
        const start = std.mem.indexOf(u8, command, token).?;
        for (start..start + token.len) |i| {
            const style = render.syntaxForBytes(spans, i, i + 1) orelse return error.MissingShellStyle;
            try std.testing.expect(vaxis.Color.eql(style.fg, .{ .rgb = .{ 0x77, 0x7a, 0x80 } }));
        }
    }
    const zig = std.mem.indexOf(u8, command, "zig").?;
    try std.testing.expect(vaxis.Color.eql(render.syntaxForBytes(spans, zig, zig + 1).?.fg, Palette.shell_executable.fg));
    for ([_][]const u8{ "$result", "10", "./a=b" }) |token| {
        const start = std.mem.indexOf(u8, command, token).?;
        const style = render.syntaxForBytes(spans, start, start + token.len) orelse return error.MissingShellStyle;
        try std.testing.expect(vaxis.Color.eql(style.fg, Palette.soft_blue));
    }
}

test "informational accents are blue while attention states remain yellow" {
    try std.testing.expect(vaxis.Color.eql(Palette.note.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.md_code.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.shell_path.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.git_hash.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.syntax_constant.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.status_running.fg, Palette.soft_blue));
    try std.testing.expect(vaxis.Color.eql(Palette.status_notice.fg, Palette.soft_blue));

    const attention_yellow: vaxis.Color = .{ .index = 3 };
    try std.testing.expect(vaxis.Color.eql(Palette.status_approval.fg, attention_yellow));
    try std.testing.expect(vaxis.Color.eql(Palette.status_context_warn.fg, attention_yellow));
    try std.testing.expect(vaxis.Color.eql(Palette.approval_card.fg, attention_yellow));
}

test "links hidden behind a newline never underline the row's blank cells" {
    // Case: a Bash header shows `python3 - <<'EOF'`; a URL in the hidden
    // heredoc body drew a floating underline far right on the header row.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var screen = try vaxis.Screen.init(std.testing.allocator, .{ .rows = 1, .cols = 120, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(std.testing.allocator);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 1, .screen = &screen };
    var lines = [_]render.Line{.{
        .text = "  ⚙ Bash ",
        .style = .{},
        .text2 = "curl https://example.com/a <<'EOF'\nfetch('https://example.com/hidden')",
    }};
    try render.resolveLineLinks(arena_state.allocator(), &lines);
    _ = win.print(&.{
        .{ .text = lines[0].text },
        .{ .text = lines[0].text2 },
    }, .{ .wrap = .none });
    render.applyLineLinks(win, 0, lines[0]);

    var underlined: usize = 0;
    var last_text_col: usize = 0;
    for (0..120) |col| {
        const cell = win.readCell(@intCast(col), 0).?;
        if (!std.mem.eql(u8, cell.char.grapheme, " ") and cell.char.grapheme.len > 0) last_text_col = col;
        if (cell.style.ul_style == .single) {
            underlined += 1;
            try std.testing.expect(col <= last_text_col);
        }
    }
    try std.testing.expectEqual(@as(usize, "https://example.com/a".len), underlined);
}

test "program links: allowlisted schemes only, and found URLs never overlap them" {
    try std.testing.expect(render.allowedLinkUri("https://x.test/a?b=1"));
    try std.testing.expect(render.allowedLinkUri("file:///tmp/x"));
    try std.testing.expect(!render.allowedLinkUri("javascript:alert(1)"));
    try std.testing.expect(!render.allowedLinkUri("https://x.test/\x1b]52;c;evil"));
    try std.testing.expect(!render.allowedLinkUri("https://x.test/a b"));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const explicit = [_]render.LinkSpan{.{ .start = 0, .end = 5, .uri = "file:///a" }};
    const found = [_]render.LinkSpan{ .{ .start = 3, .end = 9, .uri = "https://overlap" }, .{ .start = 10, .end = 20, .uri = "https://free" } };
    const merged = try render.mergeLinks(arena.allocator(), &explicit, &found);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("file:///a", merged[0].uri);
    try std.testing.expectEqualStrings("https://free", merged[1].uri);
}
