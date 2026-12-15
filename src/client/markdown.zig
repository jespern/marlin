//! Terminal-native Markdown rendering for the Marlin TUI.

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

pub const InlineMarkdown = struct {
    text: []const u8,
    styles: []const SyntaxSpan,
    links: []const LinkSpan,
};

pub fn appendInlineStyle(
    arena: std.mem.Allocator,
    styles: *std.ArrayList(SyntaxSpan),
    start: usize,
    end: usize,
    style: vaxis.Style,
) !void {
    if (start >= end) return;
    if (styles.items.len > 0) {
        const last = &styles.items[styles.items.len - 1];
        if (last.end == start and std.meta.eql(last.style, style)) {
            last.end = end;
            return;
        }
    }
    try styles.append(arena, .{ .start = start, .end = end, .style = style });
}

fn isUriSafeByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '_' or byte == '.' or byte == '~';
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn lineFragment(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, "-L")) |dash|
        return allDigits(text[0..dash]) and allDigits(text[dash + 2 ..]);
    return allDigits(text);
}

/// Resolve against the guest's directory, never the TUI process's cwd.
/// Keep :line and #Lstart-Lend out of the percent-encoded file name.
fn localFileUri(arena: std.mem.Allocator, target: []const u8, cwd: []const u8) !?[]const u8 {
    var path = target;
    var line: []const u8 = "";
    if (std.mem.lastIndexOf(u8, target, "#L")) |hash| {
        if (lineFragment(target[hash + 2 ..])) {
            path = target[0..hash];
            line = target[hash + 2 ..];
        }
    }
    if (std.mem.lastIndexOfScalar(u8, path, ':')) |colon| {
        if (line.len == 0 and allDigits(path[colon + 1 ..])) {
            line = path[colon + 1 ..];
            path = path[0..colon];
        }
    }
    if (path.len == 0 or std.mem.startsWith(u8, path, "//")) return null;
    if (path[0] != '/') {
        // Other schemes and in-page anchors aren't local paths.
        if (!std.fs.path.isAbsolute(cwd) or path[0] == '~' or
            std.mem.indexOfAny(u8, path, ":#?") != null) return null;
        path = try std.fs.path.resolve(arena, &.{ cwd, path });
    }

    var uri: std.ArrayList(u8) = .empty;
    try uri.appendSlice(arena, "file://");
    const hex = "0123456789ABCDEF";
    for (path) |byte| {
        if (isUriSafeByte(byte)) {
            try uri.append(arena, byte);
        } else {
            try uri.appendSlice(arena, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        }
    }
    if (line.len > 0) {
        try uri.appendSlice(arena, "#L");
        try uri.appendSlice(arena, line);
    }
    return uri.items;
}

/// Extract the filesystem path only. Decoding can expose control characters
/// that were safe in an OSC 8 URI but must never reach the status line.
pub fn fileLinkPath(arena: std.mem.Allocator, target: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, target, "file://")) return null;
    const uri = std.Uri.parse(target) catch return null;
    const path = try uri.path.toRawMaybeAlloc(arena);
    if (!std.mem.startsWith(u8, path, "/")) return null;
    const view = std.unicode.Utf8View.init(path) catch return null;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return null;
    }
    return path;
}

fn fileUri(arena: std.mem.Allocator, target: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, target, "file://")) return null;
    // Require a non-empty path after `file://` (`file:///…` or `file://host/…`).
    const slash = std.mem.indexOfScalarPos(u8, target, "file://".len, '/') orelse return null;
    if (slash + 1 >= target.len) return null;
    var has_space = false;
    for (target) |byte| {
        if (byte < ' ' or byte == 0x7f) return null;
        if (byte == ' ') has_space = true;
    }
    if (!has_space) return target;
    var uri: std.ArrayList(u8) = .empty;
    for (target) |byte| {
        if (byte == ' ') {
            try uri.appendSlice(arena, "%20");
        } else {
            try uri.append(arena, byte);
        }
    }
    return uri.items;
}

fn linkUri(arena: std.mem.Allocator, raw_target: []const u8, cwd: []const u8) !?[]const u8 {
    var target = std.mem.trim(u8, raw_target, " \t");
    if (target.len >= 2 and target[0] == '<' and target[target.len - 1] == '>')
        target = target[1 .. target.len - 1];
    if (isUrlStart(target, 0)) return if (render.allowedLinkUri(target)) target else null;
    if (try fileUri(arena, target)) |uri| return uri;
    return localFileUri(arena, target, cwd);
}

const CodeSpan = struct { content: []const u8, next: usize };
const ParsedLink = struct { label: []const u8, target: []const u8, next: usize };

fn hasInlineStyle(style: vaxis.Style) bool {
    return !std.meta.eql(style, vaxis.Style{});
}

fn matchCodeSpan(source: []const u8, start: usize) ?CodeSpan {
    if (start >= source.len or source[start] != '`') return null;
    var ticks: usize = 0;
    while (start + ticks < source.len and source[start + ticks] == '`') : (ticks += 1) {}
    var j = start + ticks;
    while (j < source.len) {
        if (source[j] == '`') {
            var close_ticks: usize = 0;
            while (j + close_ticks < source.len and source[j + close_ticks] == '`') : (close_ticks += 1) {}
            if (close_ticks == ticks) {
                var content = source[start + ticks .. j];
                if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ') {
                    var non_space = false;
                    for (content) |byte| if (byte != ' ') {
                        non_space = true;
                        break;
                    };
                    if (non_space) content = content[1 .. content.len - 1];
                }
                return .{ .content = content, .next = j + ticks };
            }
            j += close_ticks;
            continue;
        }
        j += 1;
    }
    return null;
}

fn parseMarkdownLink(source: []const u8, start: usize) ?ParsedLink {
    if (start >= source.len or source[start] != '[') return null;
    var j = start + 1;
    var brackets: usize = 0;
    const label_end: usize = blk: {
        while (j < source.len) {
            if (source[j] == '\n') return null;
            if (source[j] == '\\' and j + 1 < source.len) {
                j += 2;
                continue;
            }
            if (source[j] == '`') {
                if (matchCodeSpan(source, j)) |span| {
                    j = span.next;
                    continue;
                }
                while (j < source.len and source[j] == '`') : (j += 1) {}
                continue;
            }
            if (source[j] == '[') {
                brackets += 1;
                j += 1;
                continue;
            }
            if (source[j] == ']') {
                if (brackets > 0) {
                    brackets -= 1;
                    j += 1;
                    continue;
                }
                if (j + 1 < source.len and source[j + 1] == '(') break :blk j;
                return null;
            }
            j += 1;
        }
        return null;
    };

    const uri_start = label_end + 2;
    var k = uri_start;
    while (k < source.len and (source[k] == ' ' or source[k] == '\t')) : (k += 1) {}
    const uri_end: usize = blk: {
        if (k < source.len and source[k] == '<') {
            k += 1;
            while (k < source.len and source[k] != '>' and source[k] != '\n') : (k += 1) {}
            if (k >= source.len or source[k] != '>') return null;
            k += 1;
            while (k < source.len and (source[k] == ' ' or source[k] == '\t')) : (k += 1) {}
            if (k >= source.len or source[k] != ')') return null;
            break :blk k;
        }
        var parens: usize = 0;
        k = uri_start;
        while (k < source.len) {
            if (source[k] == '\n') return null;
            if (source[k] == '\\' and k + 1 < source.len) {
                k += 2;
                continue;
            }
            if (source[k] == '(') {
                parens += 1;
                k += 1;
                continue;
            }
            if (source[k] == ')') {
                if (parens == 0) break :blk k;
                parens -= 1;
                k += 1;
                continue;
            }
            k += 1;
        }
        return null;
    };
    return .{
        .label = source[start + 1 .. label_end],
        .target = source[uri_start..uri_end],
        .next = uri_end + 1,
    };
}

fn isUnderscoreWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn findClosingDelimiter(source: []const u8, start: usize, delim: []const u8, word_bounded: bool) ?usize {
    if (start >= source.len or source[start] == ' ' or source[start] == '\t') return null;
    var j = start;
    while (j < source.len) {
        if (source[j] == '\\' and j + 1 < source.len) {
            j += 2;
            continue;
        }
        if (source[j] == '`') {
            if (matchCodeSpan(source, j)) |span| {
                j = span.next;
                continue;
            }
            while (j < source.len and source[j] == '`') : (j += 1) {}
            continue;
        }
        if (source[j] == '[') {
            if (parseMarkdownLink(source, j)) |link| {
                j = link.next;
                continue;
            }
        }
        if (delim.len == 1 and source[j] == delim[0] and
            j + 1 < source.len and source[j + 1] == delim[0])
        {
            if (findClosingDelimiter(source, j + 2, source[j .. j + 2], word_bounded)) |inner| {
                j = inner + 2;
                continue;
            }
        }
        if (j > start and std.mem.startsWith(u8, source[j..], delim) and
            source[j - 1] != ' ' and source[j - 1] != '\t')
        {
            const valid_end = !word_bounded or
                (j + delim.len == source.len or !isUnderscoreWordChar(source[j + delim.len]));
            if (valid_end) return j;
        }
        j += 1;
    }
    return null;
}

fn inlineMarkdownInto(
    arena: std.mem.Allocator,
    cwd: []const u8,
    source: []const u8,
    inherited: vaxis.Style,
    out: *std.ArrayList(u8),
    styles: *std.ArrayList(SyntaxSpan),
    links: *std.ArrayList(LinkSpan),
    depth: u8,
) anyerror!void {
    if (depth >= 8) {
        const start = out.items.len;
        try out.appendSlice(arena, source);
        if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, start, out.items.len, inherited);
        return;
    }

    var run_start = out.items.len;
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] == '`') {
            if (matchCodeSpan(source, i)) |span| {
                if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                const start = out.items.len;
                try out.appendSlice(arena, span.content);
                var code_style = inherited;
                code_style.fg = Palette.md_code.fg;
                code_style.bg = Palette.md_code.bg;
                try appendInlineStyle(arena, styles, start, out.items.len, code_style);
                i = span.next;
                run_start = out.items.len;
                continue;
            }
            while (i < source.len and source[i] == '`') : (i += 1) {
                try out.append(arena, '`');
            }
            continue;
        }
        if (source[i] == '[') {
            if (parseMarkdownLink(source, i)) |parsed| {
                if (try linkUri(arena, parsed.target, cwd)) |uri| {
                    if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                    const start = out.items.len;
                    try inlineMarkdownInto(arena, cwd, parsed.label, inherited, out, styles, links, depth + 1);
                    if (start < out.items.len) {
                        try links.append(arena, .{ .start = start, .end = out.items.len, .uri = uri });
                    }
                    i = parsed.next;
                    run_start = out.items.len;
                    continue;
                }
            }
        }
        if (std.mem.startsWith(u8, source[i..], "***") or std.mem.startsWith(u8, source[i..], "___")) {
            const delim = source[i .. i + 3];
            const word_bounded = delim[0] == '_';
            const valid_start = !word_bounded or i == 0 or !isUnderscoreWordChar(source[i - 1]);
            if (valid_start) {
                if (findClosingDelimiter(source, i + 3, delim, word_bounded)) |close| {
                    if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                    var next_style = inherited;
                    next_style.bold = true;
                    next_style.italic = true;
                    try inlineMarkdownInto(arena, cwd, source[i + 3 .. close], next_style, out, styles, links, depth + 1);
                    i = close + 3;
                    run_start = out.items.len;
                    continue;
                }
            }
        }
        if (std.mem.startsWith(u8, source[i..], "**") or std.mem.startsWith(u8, source[i..], "__")) {
            const delim = source[i .. i + 2];
            const word_bounded = delim[0] == '_';
            const valid_start = !word_bounded or i == 0 or !isUnderscoreWordChar(source[i - 1]);
            if (valid_start) {
                if (findClosingDelimiter(source, i + 2, delim, word_bounded)) |close| {
                    if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                    var next_style = inherited;
                    next_style.bold = true;
                    try inlineMarkdownInto(arena, cwd, source[i + 2 .. close], next_style, out, styles, links, depth + 1);
                    i = close + 2;
                    run_start = out.items.len;
                    continue;
                }
            }
        }
        if (std.mem.startsWith(u8, source[i..], "~~")) {
            if (findClosingDelimiter(source, i + 2, "~~", false)) |close| {
                if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                var next_style = inherited;
                next_style.strikethrough = true;
                try inlineMarkdownInto(arena, cwd, source[i + 2 .. close], next_style, out, styles, links, depth + 1);
                i = close + 2;
                run_start = out.items.len;
                continue;
            }
        }
        if (source[i] == '*' or source[i] == '_') {
            const delim = source[i .. i + 1];
            const word_bounded = delim[0] == '_';
            const valid_start = !word_bounded or i == 0 or !isUnderscoreWordChar(source[i - 1]);
            if (valid_start) {
                if (findClosingDelimiter(source, i + 1, delim, word_bounded)) |close| {
                    if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
                    var next_style = inherited;
                    next_style.italic = true;
                    try inlineMarkdownInto(arena, cwd, source[i + 1 .. close], next_style, out, styles, links, depth + 1);
                    i = close + 1;
                    run_start = out.items.len;
                    continue;
                }
            }
        }
        if (source[i] == '\\' and i + 1 < source.len and
            std.mem.indexOfScalar(u8, "\\`*_~[]()", source[i + 1]) != null)
        {
            try out.append(arena, source[i + 1]);
            i += 2;
            continue;
        }
        try out.append(arena, source[i]);
        i += 1;
    }
    if (hasInlineStyle(inherited)) try appendInlineStyle(arena, styles, run_start, out.items.len, inherited);
}

/// Small, deliberately conservative inline Markdown pass. It removes the
/// punctuation users do not want to read in a terminal while retaining
/// nested emphasis, inline-code styling, and safe HTTP(S)/file link metadata.
pub fn inlineMarkdown(arena: std.mem.Allocator, source: []const u8) !InlineMarkdown {
    return inlineMarkdownIn(arena, "", source);
}

pub fn inlineMarkdownIn(arena: std.mem.Allocator, cwd: []const u8, source: []const u8) !InlineMarkdown {
    var out: std.ArrayList(u8) = .empty;
    var styles: std.ArrayList(SyntaxSpan) = .empty;
    var links: std.ArrayList(LinkSpan) = .empty;
    try inlineMarkdownInto(arena, cwd, source, .{}, &out, &styles, &links, 0);

    // Plain URLs remain clickable after the Markdown punctuation is removed.
    const plain_links = try findLinkSpans(arena, out.items);
    try links.appendSlice(arena, plain_links);
    return .{ .text = out.items, .styles = styles.items, .links = links.items };
}

pub fn stylesForChunk(
    arena: std.mem.Allocator,
    source: []const SyntaxSpan,
    chunk_start: usize,
    chunk_end: usize,
    prefix_len: usize,
) ![]const SyntaxSpan {
    var spans: std.ArrayList(SyntaxSpan) = .empty;
    for (source) |span| {
        const start = @max(span.start, chunk_start);
        const end = @min(span.end, chunk_end);
        if (start < end) try spans.append(arena, .{
            .start = prefix_len + start - chunk_start,
            .end = prefix_len + end - chunk_start,
            .style = span.style,
        });
    }
    return spans.items;
}

pub const markdown_gutter = "  ";
pub const markdown_max_body_width: usize = 112;
pub fn markdownGutter(width: usize) []const u8 {
    return if (width >= 32) markdown_gutter else "";
}

pub fn markdownMeasure(width: usize) usize {
    const gutter_width = displayWidth(markdownGutter(width));
    return @min(width, markdown_max_body_width + gutter_width);
}

/// Hard cell-width break that always lands on a grapheme boundary.
pub fn appendMarkdownLine(
    arena: std.mem.Allocator,
    cwd: []const u8,
    lines: *std.ArrayList(Line),
    raw: []const u8,
    first_prefix: []const u8,
    continuation_prefix: []const u8,
    base_style: vaxis.Style,
    width: usize,
    /// Display column where copying starts on the first row: decorative
    /// markers (paragraph •, heading ◆, quote │) sit before it; list
    /// markers stay copyable so a copied list still reads as one.
    copy_col: usize,
) !void {
    const first_copy: render.CopyRow = .{ .content_col = @intCast(@min(copy_col, std.math.maxInt(u16))) };
    const rendered = try inlineMarkdownIn(arena, cwd, raw);
    if (rendered.text.len == 0) {
        try lines.append(arena, .{ .text = first_prefix, .style = base_style, .copy = first_copy });
        return;
    }

    var start: usize = 0;
    var first = true;
    var consumed_space = false;
    while (start < rendered.text.len) {
        const line_prefix = if (first) first_prefix else continuation_prefix;
        const body_width = width -| displayWidth(line_prefix);
        if (body_width == 0) return;
        var end = wordBreak(rendered.text, start, body_width);
        if (end == start) end = hardCellBreak(rendered.text, start, body_width);
        const chunk = rendered.text[start..end];
        const full = if (line_prefix.len > 0)
            try std.fmt.allocPrint(arena, "{s}{s}", .{ line_prefix, chunk })
        else
            chunk;
        try lines.append(arena, .{
            .text = full,
            .style = base_style,
            .links = try linksForChunk(arena, rendered.links, start, end, line_prefix.len),
            .syntax = try stylesForChunk(arena, rendered.styles, start, end, line_prefix.len),
            .links_resolved = true,
            .copy = if (first) first_copy else render.continuationCopy(displayWidth(line_prefix), consumed_space),
        });
        first = false;
        start = end;
        consumed_space = false;
        while (start < rendered.text.len and (rendered.text[start] == ' ' or rendered.text[start] == '\t')) {
            start += 1;
            consumed_space = true;
        }
    }
}

pub fn tableCells(arena: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var trimmed = std.mem.trim(u8, raw, " \t\r");
    if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '|') == null) return &.{};
    if (trimmed[0] == '|') trimmed = trimmed[1..];
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '|') trimmed = trimmed[0 .. trimmed.len - 1];
    var cells: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, trimmed, '|');
    while (it.next()) |cell| try cells.append(arena, std.mem.trim(u8, cell, " \t\r"));
    return cells.items;
}

pub fn isTableDelimiter(arena: std.mem.Allocator, raw: []const u8) !bool {
    const cells = try tableCells(arena, raw);
    if (cells.len == 0) return false;
    for (cells) |cell| {
        var dashes: usize = 0;
        for (cell) |c| switch (c) {
            '-' => dashes += 1,
            ':', ' ', '\t' => {},
            else => return false,
        };
        if (dashes < 3) return false;
    }
    return true;
}

pub const TableBorder = enum { top, middle, bottom };

pub fn appendTableBorder(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    widths: []const usize,
    gutter: []const u8,
    border: TableBorder,
) !void {
    var out: std.ArrayList(u8) = .empty;
    const left: []const u8 = switch (border) {
        .top => "╭",
        .middle => "├",
        .bottom => "╰",
    };
    const joint: []const u8 = switch (border) {
        .top => "┬",
        .middle => "┼",
        .bottom => "┴",
    };
    const right: []const u8 = switch (border) {
        .top => "╮",
        .middle => "┤",
        .bottom => "╯",
    };
    try out.appendSlice(arena, left);
    for (widths, 0..) |column_width, column| {
        if (column > 0) try out.appendSlice(arena, joint);
        try appendGlyphNTimes(arena, &out, "─", column_width + 2);
    }
    try out.appendSlice(arena, right);
    try lines.append(arena, .{
        .text = gutter,
        .style = .{},
        .text2 = out.items,
        .style2 = Palette.md_table_border,
        .links_resolved = true,
    });
}

pub fn appendTranslatedInline(
    arena: std.mem.Allocator,
    styles: *std.ArrayList(SyntaxSpan),
    links: *std.ArrayList(LinkSpan),
    rendered: InlineMarkdown,
    start: usize,
    end: usize,
    output_offset: usize,
) !void {
    for (rendered.styles) |span| {
        const span_start = @max(span.start, start);
        const span_end = @min(span.end, end);
        if (span_start < span_end) try styles.append(arena, .{
            .start = output_offset + span_start - start,
            .end = output_offset + span_end - start,
            .style = span.style,
        });
    }
    for (rendered.links) |link| {
        const link_start = @max(link.start, start);
        const link_end = @min(link.end, end);
        if (link_start < link_end) try links.append(arena, .{
            .start = output_offset + link_start - start,
            .end = output_offset + link_end - start,
            .uri = link.uri,
        });
    }
}

pub fn appendTableRow(
    arena: std.mem.Allocator,
    cwd: []const u8,
    lines: *std.ArrayList(Line),
    cells: []const []const u8,
    widths: []const usize,
    gutter: []const u8,
    style: vaxis.Style,
) !void {
    const rendered = try arena.alloc(InlineMarkdown, widths.len);
    const positions = try arena.alloc(usize, widths.len);
    @memset(positions, 0);
    for (rendered, 0..) |*cell, column| {
        cell.* = try inlineMarkdownIn(arena, cwd, if (column < cells.len) cells[column] else "");
    }

    var first_visual = true;
    while (true) {
        var remaining = false;
        for (rendered, positions) |cell, position| {
            if (position < cell.text.len) {
                remaining = true;
                break;
            }
        }
        if (!first_visual and !remaining) break;

        var out: std.ArrayList(u8) = .empty;
        var styles: std.ArrayList(SyntaxSpan) = .empty;
        var links: std.ArrayList(LinkSpan) = .empty;
        try out.appendSlice(arena, "│ ");
        for (widths, 0..) |column_width, column| {
            if (column > 0) try out.appendSlice(arena, " │ ");
            const cell = rendered[column];
            const start = positions[column];
            var end = if (start < cell.text.len) wordBreak(cell.text, start, column_width) else start;
            if (end == start and start < cell.text.len) end = hardCellBreak(cell.text, start, column_width);
            const output_offset = gutter.len + out.items.len;
            try out.appendSlice(arena, cell.text[start..end]);
            try appendTranslatedInline(arena, &styles, &links, cell, start, end, output_offset);
            const used = displayWidth(cell.text[start..end]);
            if (used < column_width) try out.appendNTimes(arena, ' ', column_width - used);
            positions[column] = end;
            while (positions[column] < cell.text.len and
                (cell.text[positions[column]] == ' ' or cell.text[positions[column]] == '\t'))
            {
                positions[column] += 1;
            }
        }
        try out.appendSlice(arena, " │");
        {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, out.items, pos, "│")) |sep| {
                try appendSyntaxSpan(arena, &styles, sep, sep + "│".len, gutter.len, Palette.md_table_border);
                pos = sep + "│".len;
            }
        }
        try lines.append(arena, .{
            .text = gutter,
            .style = .{},
            .text2 = out.items,
            .style2 = style,
            .syntax = styles.items,
            .links = links.items,
            .links_resolved = true,
        });
        first_visual = false;
    }
}

pub fn appendTable(
    arena: std.mem.Allocator,
    cwd: []const u8,
    lines: *std.ArrayList(Line),
    logical: []const []const u8,
    start: usize,
    end: usize,
    measure: usize,
    gutter: []const u8,
) !void {
    const header = try tableCells(arena, logical[start]);
    if (header.len == 0) return;
    const widths = try arena.alloc(usize, header.len);
    @memset(widths, 1);
    var row = start;
    while (row < end) : (row += 1) {
        if (row == start + 1) continue;
        const cells = try tableCells(arena, logical[row]);
        for (cells[0..@min(cells.len, widths.len)], 0..) |cell_raw, column| {
            const cell = try inlineMarkdownIn(arena, cwd, cell_raw);
            widths[column] = @max(widths[column], @min(displayWidth(cell.text), 36));
        }
    }

    const overhead = displayWidth(gutter) + 3 * widths.len + 1;
    const available = @max(widths.len, measure -| overhead);
    const minimum = @max(@as(usize, 1), @min(@as(usize, 6), available / widths.len));
    for (widths) |*column_width| column_width.* = @max(column_width.*, minimum);
    while (true) {
        var sum: usize = 0;
        for (widths) |column_width| sum += column_width;
        if (sum <= available) break;
        var widest: ?usize = null;
        for (widths, 0..) |column_width, column| {
            if (column_width > minimum and (widest == null or column_width > widths[widest.?])) widest = column;
        }
        if (widest) |column| {
            widths[column] -= 1;
        } else break;
    }

    try appendTableBorder(arena, lines, widths, gutter, .top);
    try appendTableRow(arena, cwd, lines, header, widths, gutter, Palette.md_table_header);
    try appendTableBorder(arena, lines, widths, gutter, .middle);
    row = start + 2;
    while (row < end) : (row += 1) {
        try appendTableRow(arena, cwd, lines, try tableCells(arena, logical[row]), widths, gutter, Palette.assistant);
    }
    try appendTableBorder(arena, lines, widths, gutter, .bottom);
}

pub fn languageForFence(info: []const u8) SyntaxLanguage {
    const label = std.mem.trim(u8, info, " \t\r");
    if (std.ascii.eqlIgnoreCase(label, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(label, "rust") or std.ascii.eqlIgnoreCase(label, "rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(label, "javascript") or std.ascii.eqlIgnoreCase(label, "js") or
        std.ascii.eqlIgnoreCase(label, "typescript") or std.ascii.eqlIgnoreCase(label, "ts")) return .javascript;
    if (std.ascii.eqlIgnoreCase(label, "python") or std.ascii.eqlIgnoreCase(label, "py")) return .python;
    if (std.ascii.eqlIgnoreCase(label, "shell") or std.ascii.eqlIgnoreCase(label, "bash") or
        std.ascii.eqlIgnoreCase(label, "sh") or std.ascii.eqlIgnoreCase(label, "zsh")) return .shell;
    if (std.ascii.eqlIgnoreCase(label, "json") or std.ascii.eqlIgnoreCase(label, "jsonc")) return .json;
    if (std.ascii.eqlIgnoreCase(label, "toml")) return .toml;
    if (std.ascii.eqlIgnoreCase(label, "yaml") or std.ascii.eqlIgnoreCase(label, "yml")) return .yaml;
    if (std.ascii.eqlIgnoreCase(label, "go")) return .go;
    if (std.ascii.eqlIgnoreCase(label, "ruby") or std.ascii.eqlIgnoreCase(label, "rb")) return .ruby;
    if (std.ascii.eqlIgnoreCase(label, "markdown") or std.ascii.eqlIgnoreCase(label, "md")) return .markdown;
    if (std.ascii.eqlIgnoreCase(label, "c") or std.ascii.eqlIgnoreCase(label, "cpp") or
        std.ascii.eqlIgnoreCase(label, "c++") or std.ascii.eqlIgnoreCase(label, "java") or
        std.ascii.eqlIgnoreCase(label, "swift") or std.ascii.eqlIgnoreCase(label, "kotlin")) return .c_like;
    return .generic;
}

pub fn expandCodeTabs(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\t') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    for (raw) |byte| {
        if (byte == '\t')
            try out.appendSlice(arena, "    ")
        else
            try out.append(arena, byte);
    }
    return out.items;
}

pub const copy_affordance = "⧉ copy";

pub fn appendCodeBorder(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    gutter: []const u8,
    panel_width: usize,
    label: ?[]const u8,
    copy_payload: ?[]const u8,
) !void {
    var panel: std.ArrayList(u8) = .empty;
    var styles: []const SyntaxSpan = &.{};
    if (label) |header| {
        try panel.appendSlice(arena, "╭─ ");
        const label_capacity = panel_width -| 5;
        const label_end = hardCellBreak(header, 0, label_capacity);
        try panel.appendSlice(arena, header[0..label_end]);
        try panel.append(arena, ' ');
        const used = displayWidth(panel.items) + 1;
        const copyw = displayWidth(copy_affordance) + 2;
        if (copy_payload != null and used + copyw + 2 <= panel_width) {
            // ╭─ zig ────── ⧉ copy ─╮  ·  the whole header row is the
            // click target; the label only advertises it.
            try appendGlyphNTimes(arena, &panel, "─", panel_width - used - copyw - 1);
            try panel.append(arena, ' ');
            const affordance_start = gutter.len + panel.items.len;
            try panel.appendSlice(arena, copy_affordance);
            const spans = try arena.alloc(SyntaxSpan, 1);
            spans[0] = .{
                .start = affordance_start,
                .end = gutter.len + panel.items.len,
                .style = Palette.md_code_copy,
            };
            styles = spans;
            try panel.appendSlice(arena, " ─");
        } else if (used < panel_width) {
            try appendGlyphNTimes(arena, &panel, "─", panel_width - used);
        }
        try panel.appendSlice(arena, "╮");
    } else {
        try panel.appendSlice(arena, "╰");
        try appendGlyphNTimes(arena, &panel, "─", panel_width -| 2);
        try panel.appendSlice(arena, "╯");
    }
    try lines.append(arena, .{
        .text = gutter,
        .style = .{},
        .text2 = panel.items,
        .style2 = Palette.md_code_border,
        .syntax = styles,
        .links_resolved = true,
        .copy_payload = copy_payload,
    });
}

pub fn decimalDigits(value: usize) usize {
    var digits: usize = 1;
    var rest = value;
    while (rest >= 10) : (rest /= 10) digits += 1;
    return digits;
}

pub fn appendCodeBlock(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    code_lines: []const []const u8,
    info: []const u8,
    measure: usize,
    gutter: []const u8,
) !void {
    const panel_width = measure -| displayWidth(gutter);
    if (panel_width < 12) return;
    const language_label = std.mem.trim(u8, info, " \t\r");
    const header = if (language_label.len > 0) language_label else "code";
    const copy_payload: ?[]const u8 = if (code_lines.len > 0)
        try std.mem.join(arena, "\n", code_lines)
    else
        null;
    try appendCodeBorder(arena, lines, gutter, panel_width, header, copy_payload);

    const language = languageForFence(language_label);
    const line_digits = decimalDigits(@max(code_lines.len, 1));
    const show_line_numbers = panel_width >= line_digits + 24;
    const panel_overhead = if (show_line_numbers) line_digits + 7 else 4;
    const body_width = panel_width -| panel_overhead;
    for (code_lines, 0..) |raw, line_number| {
        const code = try expandCodeTabs(arena, raw);
        var start: usize = 0;
        var first = true;
        while (first or start < code.len) {
            const end = if (start < code.len) hardCellBreak(code, start, body_width) else start;
            const chunk = code[start..end];
            var panel: std.ArrayList(u8) = .empty;
            try panel.appendSlice(arena, "│ ");
            if (show_line_numbers) {
                const number = try std.fmt.allocPrint(arena, "{d}", .{line_number + 1});
                if (number.len < line_digits) try panel.appendNTimes(arena, ' ', line_digits - number.len);
                if (first)
                    try panel.appendSlice(arena, number)
                else
                    try panel.appendNTimes(arena, ' ', number.len);
                try panel.appendSlice(arena, " │ ");
            }
            const code_offset = gutter.len + panel.items.len;
            try panel.appendSlice(arena, chunk);
            const used = displayWidth(chunk);
            if (used < body_width) try panel.appendNTimes(arena, ' ', body_width - used);
            const right_border_offset = gutter.len + panel.items.len;
            try panel.appendSlice(arena, " │");
            var styles: std.ArrayList(SyntaxSpan) = .empty;
            try styles.append(arena, .{
                .start = gutter.len,
                .end = code_offset,
                .style = Palette.md_code_border,
            });
            try styles.appendSlice(arena, try syntaxSpans(arena, chunk, language, code_offset));
            try styles.append(arena, .{
                .start = right_border_offset,
                .end = gutter.len + panel.items.len,
                .style = Palette.md_code_border,
            });
            // Copy only the code: the line number column, borders, and
            // padding are chrome, and a hard-wrapped code line rejoins as-is.
            const content_col = displayWidth(gutter) + displayWidth(panel.items[0 .. code_offset - gutter.len]);
            try lines.append(arena, .{
                .text = gutter,
                .style = .{},
                .text2 = panel.items,
                .style2 = Palette.md_code_panel,
                .syntax = styles.items,
                .links_resolved = true,
                .copy = .{
                    .join = if (first) .newline else .direct,
                    .content_col = @intCast(@min(content_col, std.math.maxInt(u16))),
                    .content_end_col = @intCast(@min(content_col + used, std.math.maxInt(u16))),
                },
            });
            first = false;
            start = end;
        }
    }
    try appendCodeBorder(arena, lines, gutter, panel_width, null, null);
}

pub const CalloutKind = enum { note, tip, important, warning, caution, status };

pub fn calloutLabel(kind: CalloutKind) []const u8 {
    return switch (kind) {
        .note => "NOTE",
        .tip => "TIP",
        .important => "IMPORTANT",
        .warning => "WARNING",
        .caution => "CAUTION",
        .status => "STATUS",
    };
}

pub fn calloutAccent(kind: CalloutKind) vaxis.Color {
    return switch (kind) {
        .note, .status => .{ .rgb = .{ 0x89, 0xdd, 0xff } },
        .tip => .{ .rgb = .{ 0x73, 0xd0, 0x91 } },
        .important => .{ .rgb = .{ 0xc7, 0x92, 0xea } },
        .warning => .{ .rgb = .{ 0xff, 0xcb, 0x6b } },
        .caution => .{ .rgb = .{ 0xf0, 0x71, 0x78 } },
    };
}

pub fn calloutMarker(raw: []const u8) ?CalloutKind {
    const marker = std.mem.trim(u8, raw, " \t\r");
    if (marker.len < 4 or !std.mem.startsWith(u8, marker, "[!") or marker[marker.len - 1] != ']') return null;
    const name = marker[2 .. marker.len - 1];
    inline for (std.meta.tags(CalloutKind)) |kind| {
        if (kind != .status and std.ascii.eqlIgnoreCase(name, calloutLabel(kind))) return kind;
    }
    return null;
}

pub fn semanticCallout(raw: []const u8) ?CalloutKind {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "**Formal status:**") or
        std.mem.startsWith(u8, trimmed, "**Status:**") or
        std.mem.startsWith(u8, trimmed, "**Result:**")) return .status;
    if (std.mem.startsWith(u8, trimmed, "✅") or std.mem.startsWith(u8, trimmed, "✓")) return .tip;
    if (std.mem.startsWith(u8, trimmed, "⚠")) return .warning;
    if (std.mem.startsWith(u8, trimmed, "❌") or std.mem.startsWith(u8, trimmed, "✗")) return .caution;
    return null;
}

pub fn decorateCalloutLines(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    start: usize,
    gutter: []const u8,
    measure: usize,
    kind: CalloutKind,
) !void {
    for (lines.items[start..]) |*line| {
        if (!std.mem.startsWith(u8, line.text, gutter)) continue;
        const whole = line.text;
        line.text = whole[0..gutter.len];
        line.style = .{};
        line.text2 = whole[gutter.len..];
        line.style2 = Palette.md_callout;
        line.fill_style = Palette.md_callout;
        line.fill_start = @intCast(displayWidth(gutter));
        line.fill_width = @intCast(measure -| displayWidth(gutter));
        var spans: std.ArrayList(SyntaxSpan) = .empty;
        try spans.append(arena, .{
            .start = gutter.len,
            .end = gutter.len + "▌".len,
            .style = .{ .fg = calloutAccent(kind), .bg = Palette.md_callout_bg, .bold = true },
        });
        try spans.appendSlice(arena, line.syntax);
        line.syntax = spans.items;
    }
}

pub fn appendCallout(
    arena: std.mem.Allocator,
    cwd: []const u8,
    lines: *std.ArrayList(Line),
    bodies: []const []const u8,
    kind: CalloutKind,
    show_label: bool,
    measure: usize,
    gutter: []const u8,
) !void {
    const prefix = try std.fmt.allocPrint(arena, "{s}▌ ", .{gutter});
    const continuation = prefix;
    const first_line = lines.items.len;
    if (show_label) {
        const label = try std.fmt.allocPrint(arena, "**{s}**", .{calloutLabel(kind)});
        try appendMarkdownLine(arena, cwd, lines, label, prefix, continuation, Palette.md_callout, measure, displayWidth(prefix));
    }
    if (bodies.len == 0) {
        try appendMarkdownLine(arena, cwd, lines, "", prefix, continuation, Palette.md_callout, measure, displayWidth(prefix));
    } else for (bodies) |body| {
        try appendMarkdownLine(arena, cwd, lines, body, prefix, continuation, Palette.md_callout, measure, displayWidth(prefix));
    }
    try decorateCalloutLines(arena, lines, first_line, gutter, measure, kind);
}

pub const ListItem = struct {
    content: []const u8,
    marker: []const u8,
    indent: usize,
};

pub fn parseListItem(raw: []const u8) ?ListItem {
    var leading: usize = 0;
    while (leading < raw.len and (raw[leading] == ' ' or raw[leading] == '\t')) : (leading += 1) {}
    const trimmed = raw[leading..];
    var marker: []const u8 = undefined;
    var content: []const u8 = undefined;
    if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ") or
        std.mem.startsWith(u8, trimmed, "+ "))
    {
        marker = "•";
        content = trimmed[2..];
    } else {
        var digits: usize = 0;
        while (digits < trimmed.len and std.ascii.isDigit(trimmed[digits])) : (digits += 1) {}
        if (digits == 0 or digits + 1 >= trimmed.len or
            (trimmed[digits] != '.' and trimmed[digits] != ')') or trimmed[digits + 1] != ' ')
        {
            return null;
        }
        marker = trimmed[0 .. digits + 1];
        content = trimmed[digits + 2 ..];
    }
    if (std.mem.startsWith(u8, content, "[ ] ")) {
        marker = "☐";
        content = content[4..];
    } else if (std.mem.startsWith(u8, content, "[x] ") or std.mem.startsWith(u8, content, "[X] ")) {
        marker = "☑";
        content = content[4..];
    }
    return .{ .content = content, .marker = marker, .indent = @min(leading, 8) };
}

pub fn headingLevel(trimmed: []const u8) usize {
    var level: usize = 0;
    while (level < trimmed.len and level < 6 and trimmed[level] == '#') : (level += 1) {}
    return if (level > 0 and level < trimmed.len and trimmed[level] == ' ') level else 0;
}

pub fn isHorizontalRule(trimmed: []const u8) bool {
    var glyph: u8 = 0;
    var count: usize = 0;
    for (trimmed) |byte| {
        if (byte == ' ' or byte == '\t') continue;
        if (byte != '-' and byte != '*' and byte != '_') return false;
        if (glyph == 0) glyph = byte else if (glyph != byte) return false;
        count += 1;
    }
    return count >= 3;
}

pub fn ensureBlankLine(arena: std.mem.Allocator, lines: *std.ArrayList(Line)) !void {
    if (lines.items.len > 0 and lineWidthBytes(lines.items[lines.items.len - 1]) > 0) try blankLine(arena, lines);
}

pub fn lineWidthBytes(line: Line) usize {
    return line.text.len + line.text2.len + line.text3.len;
}

/// Terminal-native Markdown renderer with a readable measure, hierarchical
/// headings/lists, rich tables and code panels, and semantic callouts. It
/// remains line-oriented so scrollback and selection retain stable rows.
pub fn wrapMarkdown(arena: std.mem.Allocator, lines: *std.ArrayList(Line), text: []const u8, width: usize) !void {
    return wrapMarkdownIn(arena, "", lines, text, width);
}

pub fn wrapMarkdownIn(
    arena: std.mem.Allocator,
    cwd: []const u8,
    lines: *std.ArrayList(Line),
    text: []const u8,
    width: usize,
) !void {
    var logical: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| try logical.append(arena, line);

    const gutter = markdownGutter(width);
    const measure = markdownMeasure(width);
    const paragraph_prefix = try std.fmt.allocPrint(arena, "{s}• ", .{gutter});
    const paragraph_continuation = try spaces(arena, displayWidth(paragraph_prefix));
    var i: usize = 0;
    while (i < logical.items.len) {
        const raw = logical.items[i];
        const trimmed = std.mem.trimStart(u8, raw, " \t");

        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            const fence = trimmed[0..3];
            const info = std.mem.trim(u8, trimmed[3..], " \t\r");
            var end = i + 1;
            while (end < logical.items.len and
                !std.mem.startsWith(u8, std.mem.trimStart(u8, logical.items[end], " \t"), fence)) : (end += 1)
            {}
            try ensureBlankLine(arena, lines);
            try appendCodeBlock(arena, lines, logical.items[i + 1 .. end], info, measure, gutter);
            try ensureBlankLine(arena, lines);
            i = if (end < logical.items.len) end + 1 else end;
            continue;
        }

        if (i + 1 < logical.items.len and
            (try tableCells(arena, raw)).len > 0 and
            try isTableDelimiter(arena, logical.items[i + 1]))
        {
            var end = i + 2;
            while (end < logical.items.len and (try tableCells(arena, logical.items[end])).len > 0) : (end += 1) {}
            try ensureBlankLine(arena, lines);
            try appendTable(arena, cwd, lines, logical.items, i, end, measure, gutter);
            try ensureBlankLine(arena, lines);
            i = end;
            continue;
        }

        if (std.mem.startsWith(u8, trimmed, "> ")) {
            const quote = trimmed[2..];
            if (calloutMarker(quote)) |kind| {
                var bodies: std.ArrayList([]const u8) = .empty;
                var end = i + 1;
                while (end < logical.items.len) : (end += 1) {
                    const next = std.mem.trimStart(u8, logical.items[end], " \t");
                    if (!std.mem.startsWith(u8, next, ">")) break;
                    const body = std.mem.trimStart(u8, next[1..], " ");
                    try bodies.append(arena, body);
                }
                try ensureBlankLine(arena, lines);
                try appendCallout(arena, cwd, lines, bodies.items, kind, true, measure, gutter);
                try ensureBlankLine(arena, lines);
                i = end;
                continue;
            }
            const prefix = try std.fmt.allocPrint(arena, "{s}│ ", .{gutter});
            try appendMarkdownLine(arena, cwd, lines, quote, prefix, prefix, Palette.md_quote, measure, displayWidth(prefix));
            i += 1;
            continue;
        }

        if (trimmed.len == 0) {
            try ensureBlankLine(arena, lines);
            i += 1;
            continue;
        }

        if (semanticCallout(trimmed)) |kind| {
            const body = [_][]const u8{trimmed};
            try ensureBlankLine(arena, lines);
            try appendCallout(arena, cwd, lines, &body, kind, false, measure, gutter);
            try ensureBlankLine(arena, lines);
            i += 1;
            continue;
        }

        const level = headingLevel(trimmed);
        if (level > 0) {
            try ensureBlankLine(arena, lines);
            const marker: []const u8 = if (level == 1) "◆ " else if (level == 2) "▸ " else "";
            const prefix = try std.fmt.allocPrint(arena, "{s}{s}", .{ gutter, marker });
            const continuation = try spaces(arena, displayWidth(prefix));
            const style = if (level == 1)
                Palette.md_heading_1
            else if (level == 2)
                Palette.md_heading_2
            else
                Palette.md_heading_3;
            try appendMarkdownLine(arena, cwd, lines, trimmed[level + 1 ..], prefix, continuation, style, measure, displayWidth(prefix));
            i += 1;
            continue;
        }

        if (parseListItem(raw)) |item| {
            const indent = try spaces(arena, item.indent);
            const prefix = try std.fmt.allocPrint(arena, "{s}{s}{s} ", .{ gutter, indent, item.marker });
            const continuation = try spaces(arena, displayWidth(prefix));
            try appendMarkdownLine(arena, cwd, lines, item.content, prefix, continuation, Palette.assistant, measure, displayWidth(gutter));
            i += 1;
            continue;
        }

        if (isHorizontalRule(trimmed)) {
            var rule: std.ArrayList(u8) = .empty;
            try appendGlyphNTimes(arena, &rule, "─", @min(measure -| displayWidth(gutter), 64));
            try lines.append(arena, .{ .text = gutter, .style = .{}, .text2 = rule.items, .style2 = Palette.md_rule, .links_resolved = true });
            i += 1;
            continue;
        }

        const lead = std.mem.startsWith(u8, trimmed, "**") and std.mem.endsWith(u8, trimmed, "**");
        try appendMarkdownLine(
            arena,
            cwd,
            lines,
            raw,
            paragraph_prefix,
            paragraph_continuation,
            if (lead) Palette.md_lead else Palette.assistant,
            measure,
            displayWidth(paragraph_prefix),
        );
        i += 1;
    }
}
