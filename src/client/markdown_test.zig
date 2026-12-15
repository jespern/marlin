//! Unit tests for markdown.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in markdown.zig.

const std = @import("std");
const vaxis = @import("vaxis");
const render = @import("render.zig");
const Palette = render.Palette;
const LinkSpan = render.LinkSpan;
const SyntaxSpan = render.SyntaxSpan;
const Line = render.Line;
const lineText = render.lineText;
const SyntaxLanguage = render.SyntaxLanguage;
const appendSyntaxSpan = render.appendSyntaxSpan;
const syntaxSpans = render.syntaxSpans;
const isUrlStart = render.isUrlStart;
const findLinkSpans = render.findLinkSpans;
const linksForChunk = render.linksForChunk;
const blankLine = render.blankLine;
const wrapPrefixed = render.wrapPrefixed;
const displayWidth = render.displayWidth;
const hardCellBreak = render.hardCellBreak;
const wordBreak = render.wordBreak;
const spaces = render.spaces;
const appendGlyphNTimes = render.appendGlyphNTimes;

const markdown = @import("markdown.zig");
const inlineMarkdown = markdown.inlineMarkdown;
const markdown_gutter = markdown.markdown_gutter;
const markdown_max_body_width = markdown.markdown_max_body_width;
const wrapMarkdown = markdown.wrapMarkdown;

test {
    std.testing.refAllDecls(markdown);
}

test "assistant Markdown removes punctuation and retains styles and links" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rendered = try inlineMarkdown(
        arena_state.allocator(),
        "Use **M3** and `zig build`; see [the docs](https://marlin.wtf/docs).",
    );

    try std.testing.expectEqualStrings("Use M3 and zig build; see the docs.", rendered.text);
    try std.testing.expectEqual(@as(usize, 2), rendered.styles.len);
    try std.testing.expectEqual(@as(usize, 1), rendered.links.len);
    try std.testing.expectEqualStrings("the docs", rendered.text[rendered.links[0].start..rendered.links[0].end]);
    try std.testing.expectEqualStrings("https://marlin.wtf/docs", rendered.links[0].uri);
    try std.testing.expect(vaxis.Color.eql(rendered.styles[1].style.bg, Palette.md_inline_code_bg));
}

test "relative Markdown file links resolve in the guest cwd and preserve line anchors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rendered = try markdown.inlineMarkdownIn(arena, "/work/app", "**[approval handler](./src/guest.zig#L987)** and [here](../main.zig:325) or [range](/tmp/test.zig#L1-L5)");
    try std.testing.expectEqualStrings("approval handler and here or range", rendered.text);
    try std.testing.expectEqual(@as(usize, 3), rendered.links.len);
    try std.testing.expectEqualStrings("file:///work/app/src/guest.zig#L987", rendered.links[0].uri);
    try std.testing.expectEqualStrings("file:///work/main.zig#L325", rendered.links[1].uri);
    try std.testing.expectEqualStrings("file:///tmp/test.zig#L1-L5", rendered.links[2].uri);
    const invalid = "[a](javascript:alert(1)) [b](#anchor) [c](file://) [d](//server/path)";
    const literal = try markdown.inlineMarkdownIn(arena, "/work/app", invalid);
    try std.testing.expectEqualStrings(invalid, literal.text);
    try std.testing.expectEqual(@as(usize, 0), literal.links.len);
}

test "assistant Markdown renders absolute local file links as labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try inlineMarkdown(arena, "See [HTTP transport](/Users/jespern/Work/marlin/src/daemon/provider/http.zig:504).");
    try std.testing.expectEqualStrings("See HTTP transport.", plain.text);
    try std.testing.expectEqual(@as(usize, 1), plain.links.len);
    try std.testing.expectEqualStrings("HTTP transport", plain.text[plain.links[0].start..plain.links[0].end]);
    try std.testing.expectEqualStrings("file:///Users/jespern/Work/marlin/src/daemon/provider/http.zig#L504", plain.links[0].uri);

    const spaced = try inlineMarkdown(arena, "Open [the report](</Users/jespern/Work/My Project/report.md:3>).");
    try std.testing.expectEqualStrings("Open the report.", spaced.text);
    try std.testing.expectEqualStrings("file:///Users/jespern/Work/My%20Project/report.md#L3", spaced.links[0].uri);

    const relative = try inlineMarkdown(arena, "Keep [this](src/main.zig:1) literal.");
    try std.testing.expectEqualStrings("Keep [this](src/main.zig:1) literal.", relative.text);
    try std.testing.expectEqual(@as(usize, 0), relative.links.len);

    const file_scheme = try inlineMarkdown(
        arena,
        "In [commands.zig](file:///Users/jespern/Work/marlin/src/client/commands.zig#L504-L506) and ([tui.zig](file://victory.local/Users/jespern/tui.zig#L10)).",
    );
    try std.testing.expectEqualStrings("In commands.zig and (tui.zig).", file_scheme.text);
    try std.testing.expectEqual(@as(usize, 2), file_scheme.links.len);
    try std.testing.expectEqualStrings("commands.zig", file_scheme.text[file_scheme.links[0].start..file_scheme.links[0].end]);
    try std.testing.expectEqualStrings("file:///Users/jespern/Work/marlin/src/client/commands.zig#L504-L506", file_scheme.links[0].uri);
    try std.testing.expectEqualStrings("tui.zig", file_scheme.text[file_scheme.links[1].start..file_scheme.links[1].end]);
    try std.testing.expectEqualStrings("file://victory.local/Users/jespern/tui.zig#L10", file_scheme.links[1].uri);

    const spaced_file_scheme = try inlineMarkdown(arena, "Open [the report](<file:///Users/jespern/My Project/report.md#L3>).");
    try std.testing.expectEqualStrings("Open the report.", spaced_file_scheme.text);
    try std.testing.expectEqual(@as(usize, 1), spaced_file_scheme.links.len);
    try std.testing.expectEqualStrings("file:///Users/jespern/My%20Project/report.md#L3", spaced_file_scheme.links[0].uri);

    const invalid_file_scheme = try inlineMarkdown(arena, "Keep [a](file://) [b](file:///) [c](file:///tmp/\x1b]8;;bad) literal.");
    try std.testing.expectEqualStrings("Keep [a](file://) [b](file:///) [c](file:///tmp/\x1b]8;;bad) literal.", invalid_file_scheme.text);
    try std.testing.expectEqual(@as(usize, 0), invalid_file_scheme.links.len);
}

test "assistant Markdown parses links, inline code, and nested emphasis inside bold and link labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Regression: file:// links and inline code inside **...** were emitted raw.
    const bullet = try inlineMarkdown(
        arena,
        "**Permissions, `/review`, and UI ([permissions.zig](file:///Users/jespern/Work/marlin/src/daemon/permissions.zig), [commands.zig](file:///Users/jespern/Work/marlin/src/client/commands.zig)):** Auto-allowed mcp__marlin__task.",
    );
    try std.testing.expectEqualStrings(
        "Permissions, /review, and UI (permissions.zig, commands.zig): Auto-allowed mcp__marlin__task.",
        bullet.text,
    );
    try std.testing.expectEqual(@as(usize, 2), bullet.links.len);
    try std.testing.expectEqualStrings("permissions.zig", bullet.text[bullet.links[0].start..bullet.links[0].end]);
    try std.testing.expectEqualStrings("file:///Users/jespern/Work/marlin/src/daemon/permissions.zig", bullet.links[0].uri);
    try std.testing.expectEqualStrings("commands.zig", bullet.text[bullet.links[1].start..bullet.links[1].end]);
    try std.testing.expectEqualStrings("file:///Users/jespern/Work/marlin/src/client/commands.zig", bullet.links[1].uri);

    const code_pos = std.mem.indexOf(u8, bullet.text, "/review").?;
    const code_style = render.syntaxForBytes(bullet.styles, code_pos, code_pos + 1).?;
    try std.testing.expect(code_style.bold);
    try std.testing.expect(vaxis.Color.eql(code_style.bg, Palette.md_inline_code_bg));

    const perm_pos = std.mem.indexOf(u8, bullet.text, "permissions.zig").?;
    const perm_style = render.syntaxForBytes(bullet.styles, perm_pos, perm_pos + 1).?;
    try std.testing.expect(perm_style.bold);

    // Intra-word __ (mcp__marlin__task) stays literal and unstyled.
    const ident_pos = std.mem.indexOf(u8, bullet.text, "mcp__marlin__task").?;
    try std.testing.expect(render.syntaxForBytes(bullet.styles, ident_pos, ident_pos + 1) == null);

    // Nested emphasis, formatted link labels, multi-backtick code spans, and balanced URL parens.
    const nested = try inlineMarkdown(
        arena,
        "***both*** *it **bi** end* [`file.zig`](file:///tmp/a__b.zig) [Wiki](https://en.wikipedia.org/wiki/Bar_(baz)) **code `a**b` ok** ``tick ` inside``",
    );
    try std.testing.expectEqualStrings(
        "both it bi end file.zig Wiki code a**b ok tick ` inside",
        nested.text,
    );
    try std.testing.expectEqual(@as(usize, 2), nested.links.len);
    try std.testing.expectEqualStrings("file:///tmp/a__b.zig", nested.links[0].uri);
    try std.testing.expectEqualStrings("https://en.wikipedia.org/wiki/Bar_(baz)", nested.links[1].uri);
    const both_style = render.syntaxForBytes(nested.styles, 0, 1).?;
    try std.testing.expect(both_style.bold and both_style.italic);
    const bi_pos = std.mem.indexOf(u8, nested.text, "bi").?;
    const bi_style = render.syntaxForBytes(nested.styles, bi_pos, bi_pos + 1).?;
    try std.testing.expect(bi_style.bold and bi_style.italic);
    const label_code_pos = std.mem.indexOf(u8, nested.text, "file.zig").?;
    const label_code_style = render.syntaxForBytes(nested.styles, label_code_pos, label_code_pos + 1).?;
    try std.testing.expect(vaxis.Color.eql(label_code_style.bg, Palette.md_inline_code_bg));
}

test "assistant Markdown renders bounded tables with header surfaces and inline styles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(
        arena,
        &lines,
        "| Milestone | Status |\n|---|---|\n| **M0** | ✅ Complete with a deliberately long status that wraps cleanly |",
        44,
    );

    try std.testing.expect(lines.items.len > 5); // wrapped body + borders + spacer
    try std.testing.expect(std.mem.startsWith(u8, lines.items[0].text2, "╭"));
    try std.testing.expect(lines.items[1].style2.bold);
    try std.testing.expect(vaxis.Color.eql(lines.items[1].style2.bg, Palette.md_table_header_bg));
    const body = try lineText(arena, lines.items[3]);
    try std.testing.expect(std.mem.indexOf(u8, body, "M0") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "**") == null);
    try std.testing.expect(lines.items[3].syntax.len > 0);
    for (lines.items) |line| try std.testing.expect(displayWidth(try lineText(arena, line)) <= 44);
}

test "assistant Markdown has readable measure and hanging list indents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(
        arena,
        &lines,
        "# Milestones\n\n1. This ordered item is intentionally long enough to wrap beneath its text instead of beneath the marker, even when the terminal is very wide, because assistant prose should retain a readable measure across large desktop windows.\n  - [x] nested task",
        220,
    );

    try std.testing.expect(std.mem.startsWith(u8, lines.items[0].text, "  ◆ "));
    try std.testing.expect(lines.items[0].style.bold);
    for (lines.items) |line| try std.testing.expect(displayWidth(try lineText(arena, line)) <= markdown_max_body_width + markdown_gutter.len);

    var saw_continuation = false;
    var saw_task = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.startsWith(u8, text, "     ") and text.len > 5) saw_continuation = true;
        if (std.mem.startsWith(u8, text, "    ☑ ")) saw_task = true;
    }
    try std.testing.expect(saw_continuation);
    try std.testing.expect(saw_task);
}

test "assistant paragraphs use a dotted rail with hanging continuation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(
        arena,
        &lines,
        "A distinct prose section gets a calm visual anchor and enough text to wrap onto another terminal row.",
        42,
    );

    try std.testing.expect(lines.items.len >= 2);
    try std.testing.expect(std.mem.startsWith(u8, lines.items[0].text, "  • "));
    try std.testing.expect(std.mem.startsWith(u8, lines.items[1].text, "    "));
    try std.testing.expect(!std.mem.startsWith(u8, lines.items[1].text, "  • "));

    var auxiliary: std.ArrayList(Line) = .empty;
    try wrapPrefixed(
        arena,
        &auxiliary,
        "  · ",
        "A reasoning section also remains inset when it crosses the available terminal width.",
        Palette.reasoning,
        34,
    );
    try std.testing.expect(auxiliary.items.len >= 2);
    try std.testing.expect(std.mem.startsWith(u8, auxiliary.items[0].text, "  · "));
    try std.testing.expect(std.mem.startsWith(u8, auxiliary.items[1].text, "    "));
}

test "assistant Markdown renders code panels and semantic callouts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(
        arena,
        &lines,
        "**Formal status:** ready to ship.\n\n```zig\nconst answer: usize = 42;\n```\n\n> [!WARNING]\n> Keep the rollback path.",
        80,
    );

    try std.testing.expect(lines.items[0].fill_style != null);
    try std.testing.expect(std.mem.startsWith(u8, lines.items[0].text2, "▌ "));
    try std.testing.expect(vaxis.Color.eql(lines.items[0].style2.bg, Palette.md_callout_bg));

    var saw_code_header = false;
    var saw_syntax = false;
    var saw_code_gutter = false;
    var saw_warning = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "╭─ zig ") != null) saw_code_header = true;
        if (std.mem.indexOf(u8, text, "const answer") != null and line.syntax.len >= 2) saw_syntax = true;
        if (std.mem.indexOf(u8, text, "│ 1 │") != null) saw_code_gutter = true;
        if (std.mem.indexOf(u8, text, "WARNING") != null and line.fill_style != null) saw_warning = true;
    }
    try std.testing.expect(saw_code_header);
    try std.testing.expect(saw_syntax);
    try std.testing.expect(saw_code_gutter);
    try std.testing.expect(saw_warning);
}

test "code panel headers carry a copy payload and advertise it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(
        arena,
        &lines,
        "```zig\nconst a = 1;\nconst b = 2;\n```",
        80,
    );

    var header: ?Line = null;
    for (lines.items) |line| {
        if (line.copy_payload != null) {
            try std.testing.expect(header == null); // exactly one per block
            header = line;
        }
    }
    // The payload is the raw code, unwrapped and without panel chrome.
    try std.testing.expectEqualStrings("const a = 1;\nconst b = 2;", header.?.copy_payload.?);
    const text = try lineText(arena, header.?);
    try std.testing.expect(std.mem.indexOf(u8, text, markdown.copy_affordance) != null);
    try std.testing.expect(header.?.syntax.len == 1);

    // Too narrow for the affordance: the label disappears, the click
    // target (payload on the header row) remains.
    var narrow: std.ArrayList(Line) = .empty;
    try wrapMarkdown(arena, &narrow, "```zig\nconst a = 1;\n```", 14);
    var narrow_header: ?Line = null;
    for (narrow.items) |line| {
        if (line.copy_payload != null) narrow_header = line;
    }
    const narrow_text = try lineText(arena, narrow_header.?);
    try std.testing.expect(std.mem.indexOf(u8, narrow_text, markdown.copy_affordance) == null);
    try std.testing.expectEqualStrings("const a = 1;", narrow_header.?.copy_payload.?);
}

test "assistant inline Markdown supports emphasis and strikethrough" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rendered = try inlineMarkdown(arena_state.allocator(), "*soft* ~~gone~~ snake_case_value");
    try std.testing.expectEqualStrings("soft gone snake_case_value", rendered.text);
    try std.testing.expectEqual(@as(usize, 2), rendered.styles.len);
    try std.testing.expect(rendered.styles[0].style.italic);
    try std.testing.expect(rendered.styles[1].style.strikethrough);
}

fn selectRows(arena: std.mem.Allocator, lines: []const Line, first: usize, last: usize) ![]const u8 {
    var screen = try vaxis.Screen.init(std.testing.allocator, .{ .rows = 4, .cols = 200, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(std.testing.allocator);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 200, .height = 4, .screen = &screen };
    return render.selectedText(arena, win, lines, render.Selection.init(.{ .line = first, .col = 0 }, .{ .line = last, .col = 199 }));
}

test "selecting a soft-wrapped code line copies the source line, not the screen" {
    // Case: a long markdown badge line wrapped at …/te | rma-cli… in its code
    // panel; dragging over it copied a newline at the wrap and panel chrome.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "[![shadybin](https://img.shields.io/endpoint?url=https://shadybin.dev/registry/github.com/miradorlabs/terma-cli/badge.json)](https://shadybin.dev/registry/github.com/miradorlabs/terma-cli/)";
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(arena, &lines, "```markdown\n" ++ source ++ "\nsecond line\n```", 80);
    var first_code: ?usize = null;
    var last_code: usize = 0;
    for (lines.items, 0..) |line, i| {
        if (line.copy.content_end_col == null) continue;
        if (first_code == null) first_code = i;
        last_code = i;
    }
    try std.testing.expect(last_code > first_code.? + 1); // the long line really wrapped
    const copied = try selectRows(arena, lines.items, first_code.?, last_code);
    try std.testing.expectEqualStrings(source ++ "\nsecond line", copied);
}

test "selecting word-wrapped prose restores the consumed spaces and drops the hanging indent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sentence = "It will read v0.2.7 not certified until there is a certified release, which needs credits and an API key secret first.";
    var lines: std.ArrayList(Line) = .empty;
    try wrapMarkdown(arena, &lines, "- " ++ sentence, 40);
    try std.testing.expect(lines.items.len >= 3);
    const copied = try selectRows(arena, lines.items, 0, lines.items.len - 1);
    try std.testing.expect(std.mem.indexOfScalar(u8, copied, '\n') == null);
    try std.testing.expect(std.mem.endsWith(u8, copied, sentence));
}

test "markdown HTTP(S) links reject control bytes and C1 ST to block OSC 8 injection" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "[click](https://example.com/\x1b\\]52;c;ZXY=\x07)",
        "[click](https://example.com/\x07evil)",
        "[click](https://example.com/\xc2\x9cevil)",
        "[click](https://example.com/a\x7fb)",
    }) |payload| {
        const rendered = try inlineMarkdown(arena, payload);
        for (rendered.links) |link| {
            try std.testing.expect(render.allowedLinkUri(link.uri));
            try std.testing.expect(std.mem.indexOf(u8, link.uri, "evil") == null);
            try std.testing.expect(std.mem.indexOf(u8, link.uri, "52") == null);
        }
        // The markdown link itself must NOT have been parsed as a clickable [click] label.
        try std.testing.expect(std.mem.indexOf(u8, rendered.text, "[click](") != null);
    }
    const ok = try inlineMarkdown(arena, "[ok](https://example.com/path?a=1)");
    try std.testing.expectEqual(@as(usize, 1), ok.links.len);
    try std.testing.expect(render.allowedLinkUri(ok.links[0].uri));
}

test "file link paths decode once, omit line references and reject terminal controls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/a #1/ø%20.zig", (try markdown.fileLinkPath(a, "file://victory.local/a%20%231/%C3%B8%2520.zig#L12-L15")).?);
    for ([_][]const u8{ "https://example.com/p", "file://host", "file:///x%0Ay", "file:///x%1B", "file:///x%C2%9C", "file:///x%FF" }) |uri| {
        try std.testing.expect(try markdown.fileLinkPath(a, uri) == null);
    }
}
