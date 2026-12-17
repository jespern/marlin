//! Unit tests for layout.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in layout.zig.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const proto = @import("../core/proto.zig");
const block = @import("../core/block.zig");
const render = @import("render.zig");
const markdown = @import("markdown.zig");
const Palette = render.Palette;
const LinkSpan = render.LinkSpan;
const SyntaxSpan = render.SyntaxSpan;
const Line = render.Line;
const spinner_frames = render.spinner_frames;
const shimmerSpans = render.shimmerSpans;
const lastNonEmptyLine = render.lastNonEmptyLine;
const utf8Floor = render.utf8Floor;
const clipText = render.clipText;
const isLegacyRehydration = render.isLegacyRehydration;
const rehydrationLabel = render.rehydrationLabel;
const isCompactionStatusNote = render.isCompactionStatusNote;
const nowWallMs = render.nowWallMs;
const lineText = render.lineText;
const SyntaxLanguage = render.SyntaxLanguage;
const diffLanguage = render.diffLanguage;
const syntaxSpans = render.syntaxSpans;
const shellCommandSpans = render.shellCommandSpans;
const gitLogSpans = render.gitLogSpans;
const findLinkSpans = render.findLinkSpans;
const linksForChunk = render.linksForChunk;
const resolveLineLinks = render.resolveLineLinks;
const blankLine = render.blankLine;
const wrapInto = render.wrapInto;
const wrapPrefixed = render.wrapPrefixed;
const displayWidth = render.displayWidth;
const hardCellBreak = render.hardCellBreak;
const wordBreak = render.wordBreak;
const spaces = render.spaces;
const inlineMarkdown = markdown.inlineMarkdown;
const markdownGutter = markdown.markdownGutter;
const markdownMeasure = markdown.markdownMeasure;
const appendTranslatedInline = markdown.appendTranslatedInline;
const lineWidthBytes = markdown.lineWidthBytes;
const wrapMarkdown = markdown.wrapMarkdown;

const layout = @import("layout.zig");
const repeat = @import("../testing/repeat.zig").repeat;
const ExpandPair = layout.ExpandPair;
const LayoutCache = layout.LayoutCache;
const RenderBlock = layout.RenderBlock;
const StreamLayoutCache = layout.StreamLayoutCache;
const StreamTraffic = layout.StreamTraffic;
const TailLayoutCache = layout.TailLayoutCache;
const Transcript = layout.Transcript;
const activePromptLineRange = layout.activePromptLineRange;
const appendNetworkSuccessLine = layout.appendNetworkSuccessLine;
const appendToolCallLine = layout.appendToolCallLine;
const currentInflightCall = layout.currentInflightCall;
const commentaryRestatedBy = layout.commentaryRestatedBy;
const diffIntroNote = layout.diffIntroNote;
const diffSummaryNote = layout.diffSummaryNote;
const layoutBlockRange = layout.layoutBlockRange;
const layoutLines = layout.layoutLines;
const max_layout_lines = layout.max_layout_lines;
const scanToolBatch = layout.scanToolBatch;
const streamTraffic = layout.streamTraffic;
const toolDisplayArg = layout.toolDisplayArg;
const toolDisplayArgDecoded = layout.toolDisplayArgDecoded;
const toolDisplayName = layout.toolDisplayName;
const workingDetail = layout.workingDetail;
const workingLabel = layout.workingLabel;
const wrapPromptCard = layout.wrapPromptCard;
const wrapReasoningCard = layout.wrapReasoningCard;

test {
    std.testing.refAllDecls(layout);
}

test "reasoning cards leave one separator row between transcript landmarks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;

    try wrapPromptCard(arena, &lines, "request", 80);
    try wrapReasoningCard(arena, &lines, "first update", 80);
    try wrapReasoningCard(arena, &lines, "second update", 80);
    try lines.append(arena, .{
        .text = "  • ",
        .style = Palette.note,
        .text2 = "Ran 6 commands",
        .style2 = Palette.assistant,
    });

    for (lines.items[1..], 1..) |line, i| {
        const previous = lines.items[i - 1];
        const previous_empty = previous.text.len == 0 and previous.text2.len == 0 and previous.text3.len == 0;
        const current_empty = line.text.len == 0 and line.text2.len == 0 and line.text3.len == 0;
        try std.testing.expect(!(previous_empty and current_empty));
    }
}

test "tool calls render semantic arguments instead of raw JSON" {
    const cwd = "/Users/example/Work/marlin";
    const args =
        \\{"file_path":"/Users/example/Work/marlin/src/client/layout.zig","offset":20}
    ;
    try std.testing.expectEqualStrings("Read", toolDisplayName("Read"));
    try std.testing.expectEqualStrings("Read", toolDisplayName("read_file"));
    try std.testing.expectEqualStrings("Edit", toolDisplayName("edit"));
    try std.testing.expectEqualStrings("Write", toolDisplayName("write_file"));
    try std.testing.expectEqualStrings("Bash", toolDisplayName("bash"));
    try std.testing.expectEqualStrings("src/client/layout.zig", toolDisplayArg("Read", args, cwd).?);
    try std.testing.expectEqualStrings("src/client/layout.zig", toolDisplayArg("Edit",
        \\{"file_path":"/Users/example/Work/marlin/src/client/layout.zig","old_string":"x","new_string":"y"}
    , cwd).?);
    try std.testing.expectEqualStrings("zig build test", toolDisplayArg("Bash",
        \\{"command":"zig build test","description":"verify"}
    , cwd).?);
    try std.testing.expectEqualStrings("sed -n '1,20p' src/main.zig", toolDisplayArg("Bash",
        \\{"command":"/bin/zsh -lc \"sed -n '1,20p' src/main.zig\""}
    , cwd).?);
    try std.testing.expectEqualStrings("src/main.zig", toolDisplayArg("mcp_read_source",
        \\{"path":"/Users/example/Work/marlin/src/main.zig"}
    , cwd).?);
    try std.testing.expectEqualStrings("secrets.txt", toolDisplayArg("Read",
        \\{"file_path":"/outside/private/secrets.txt"}
    , cwd).?);

    var decoded_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer decoded_arena_state.deinit();
    const decoded_arena = decoded_arena_state.allocator();
    try std.testing.expectEqualStrings(
        "grep -n -i \"cosign\" crates/src/main.rs | head -20",
        (try toolDisplayArgDecoded(decoded_arena, "Bash",
            \\{"command":"grep -n -i \"cosign\" crates/src/main.rs | head -20"}
        , cwd)).?,
    );

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try appendToolCallLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, args),
        .label = try arena.dupe(u8, "Read"),
    }, cwd, 100, null, null);
    try std.testing.expectEqual(@as(usize, 1), lines.items.len);
    try std.testing.expectEqualStrings("  ⚙ Read ", lines.items[0].text);
    try std.testing.expectEqualStrings("src/client/layout.zig", lines.items[0].text2);
    try std.testing.expect(std.mem.indexOfScalar(u8, lines.items[0].text2, '{') == null);

    lines.clearRetainingCapacity();
    try appendToolCallLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8,
            \\{"command":"grep -n -i \"cosign\" crates/src/main.rs | head -20"}
        ),
        .label = try arena.dupe(u8, "Bash"),
    }, cwd, 100, null, null);
    try std.testing.expectEqualStrings("grep -n -i \"cosign\" crates/src/main.rs | head -20", lines.items[0].text2);
    try std.testing.expect(lines.items[0].syntax.len >= 5);

    lines.clearRetainingCapacity();
    try appendToolCallLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, "{malformed}"),
        .label = try arena.dupe(u8, "Read"),
    }, cwd, 100, null, null);
    try std.testing.expectEqualStrings("", lines.items[0].text2);

    lines.clearRetainingCapacity();
    try appendToolCallLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, "{\"anything\":\"still private\"}"),
        .label = try arena.dupe(u8, "custom_tool"),
    }, cwd, 100, null, null);
    try std.testing.expectEqualStrings("  ⚙ custom_tool ", lines.items[0].text);
    try std.testing.expectEqualStrings("", lines.items[0].text2);

    lines.clearRetainingCapacity();
    try appendNetworkSuccessLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, "{\"url\":\"https://example.com/spec\"}"),
        .label = try arena.dupe(u8, "fetch"),
    }, .{
        .kind = .tool_result,
        .text = try arena.dupe(u8, "readable body"),
        .label = try arena.dupe(u8, ""),
        .payload_bytes = 43_212,
    }, cwd, 100);
    try std.testing.expectEqualStrings("  ✓ Fetched ", lines.items[0].text);
    try std.testing.expectEqualStrings("https://example.com/spec", lines.items[0].text2);
    try std.testing.expectEqualStrings(" · 42.2KiB", lines.items[0].text3);

    lines.clearRetainingCapacity();
    try appendNetworkSuccessLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, "{\"type\":\"webSearch\",\"query\":\"\"}"),
        .label = try arena.dupe(u8, "WebSearch"),
    }, .{
        .kind = .tool_result,
        .text = try arena.dupe(u8, "{\"type\":\"webSearch\",\"query\":\"tree-sitter bash grammar\",\"results\":[]}"),
        .label = try arena.dupe(u8, ""),
    }, cwd, 100);
    try std.testing.expectEqualStrings("  ✓ Searched ", lines.items[0].text);
    try std.testing.expectEqualStrings("tree-sitter bash grammar", lines.items[0].text2);
}

test "expanded batched searches use queries from their paired results" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{ .kind = .tool_call, .turn_id = 7, .text = @constCast("{\"type\":\"webSearch\",\"query\":\"\"}"), .label = @constCast("WebSearch") },
        .{ .kind = .tool_call, .turn_id = 7, .text = @constCast("{\"type\":\"webSearch\",\"query\":\"\"}"), .label = @constCast("WebSearch") },
        .{ .kind = .tool_result, .turn_id = 7, .text = @constCast("{\"query\":\"first query\",\"results\":[]}"), .label = @constCast("") },
        .{ .kind = .tool_result, .turn_id = 7, .text = @constCast("{\"query\":\"second query\",\"results\":[]}"), .label = @constCast("") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = true,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var lines: std.ArrayList(Line) = .empty;
    var last_tool_label: []const u8 = "";
    try layoutBlockRange(arena_state.allocator(), &transcript, &lines, 0, blocks.len, 120, &last_tool_label, false);

    var queries: [2][]const u8 = undefined;
    var found: usize = 0;
    for (lines.items) |line| {
        if (!std.mem.eql(u8, line.text, "  ⚙ Search ")) continue;
        queries[found] = line.text2;
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expectEqualStrings("first query", queries[0]);
    try std.testing.expectEqualStrings("second query", queries[1]);
}

test "diff intro notes distill to counts for the tool line" {
    try std.testing.expectEqualStrings("96 bytes", diffIntroNote("created /tmp/a.zig (96 bytes)\n@@ -0,0 +1,5 @@").?);
    try std.testing.expectEqualStrings("2 hunks", diffIntroNote("edited 2 hunks in src/x.zig\n@@ -1 +1 @@").?);
    try std.testing.expectEqualStrings("84 bytes", diffIntroNote("wrote 84 bytes to x\n@@ -1 +1 @@").?);
    try std.testing.expectEqualStrings("1 occurrence(s)", diffIntroNote("replaced 1 occurrence(s) in x\n@@ -1 +1 @@").?);
    try std.testing.expect(diffIntroNote("The file has been updated successfully.") == null);
}

test "Codex nested paths and bare unified diffs render filenames and counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("src/a file.zig, src/b.zig", (try toolDisplayArgDecoded(arena, "Edit",
        \\{"type":"fileChange","changes":[{"path":"/w/src/a file.zig","kind":{"type":"update"},"diff":"ignored"},{"path":"/w/src/b.zig"}]}
    , "/w")).?);
    try std.testing.expectEqualStrings("notes.ipynb", (try toolDisplayArgDecoded(arena, "NotebookEdit", "{\"notebook_path\":\"/w/notes.ipynb\"}", "/w")).?);
    const diff = "@@ -1,2 +1,2 @@\n-old\n---old code\n+new\n+++new code";
    try std.testing.expectEqualStrings("+2 -2", (try diffSummaryNote(arena, diff)).?);
    try std.testing.expect((try diffSummaryNote(arena, "updated successfully")) == null);

    var lines: std.ArrayList(Line) = .empty;
    const call = RenderBlock{ .kind = .tool_call, .label = @constCast("Edit"), .text = @constCast("{\"changes\":[]}") };
    const result = RenderBlock{ .kind = .tool_result, .label = @constCast(""), .text = @constCast("--- src/a.zig\n+++ src/a.zig\n@@ -1 +1 @@\n-old\n+new") };
    try layout.appendToolCallLine(arena, &lines, call, "/w", 80, try diffSummaryNote(arena, result.text), result);
    try std.testing.expectEqualStrings("src/a.zig", lines.items[0].text2);
    try std.testing.expectEqualStrings(" · +1 -1", lines.items[0].text3);
    try std.testing.expectEqual(@as(usize, 2), lines.items[0].syntax.len);
    try std.testing.expectEqual(Palette.diff_add.fg, lines.items[0].syntax[0].style.fg);
    try std.testing.expectEqual(Palette.diff_del.fg, lines.items[0].syntax[1].style.fg);
}

test "authored diff notes include exact colored diffstats" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const native =
        "replaced 1 occurrence(s) in src/x.zig\n" ++
        "@@ -1,2 +1,3 @@\n" ++
        "-old\n" ++
        "+new\n" ++
        "+another";
    try std.testing.expectEqualStrings("1 occurrence(s) · +2 -1", (try diffSummaryNote(arena, native)).?);

    const guest =
        "edited 2 hunks in src/x.zig\n" ++
        "@@ -1 +1 @@\n-old\n+new\n" ++
        "@@ -8,2 +8,3 @@\n-gone\n+first\n+second";
    try std.testing.expectEqualStrings("2 hunks · +3 -2", (try diffSummaryNote(arena, guest)).?);

    const creation =
        "created src/big.zig (1000 bytes)\n" ++
        "@@ -0,0 +1,43 @@\n+one\n+two\n… 41 more new lines";
    try std.testing.expectEqualStrings("1000 bytes · +43 -0", (try diffSummaryNote(arena, creation)).?);

    var lines: std.ArrayList(Line) = .empty;
    try appendToolCallLine(arena, &lines, .{
        .kind = .tool_call,
        .text = try arena.dupe(u8, "{\"path\":\"src/x.zig\"}"),
        .label = try arena.dupe(u8, "edit"),
    }, "/repo", 100, "1 occurrence(s) · +18 -5", null);
    try std.testing.expectEqual(@as(usize, 2), lines.items[0].syntax.len);
    try std.testing.expect(vaxis.Color.eql(Palette.diff_add.fg, lines.items[0].syntax[0].style.fg));
    try std.testing.expect(vaxis.Color.eql(Palette.diff_del.fg, lines.items[0].syntax[1].style.fg));
    try std.testing.expect(lines.items[0].syntax[0].style.bold);
    try std.testing.expect(lines.items[0].syntax[1].style.bold);
}

test "successful tools collapse but diffs and failures stop the run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "grep") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "one match"), .label = try arena.dupe(u8, "") },
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "read_file") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "contents"), .label = try arena.dupe(u8, "") },
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "edit") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "@@ fn main()\n-old\n+new"), .label = try arena.dupe(u8, "") },
    };

    var expand: std.ArrayList(ExpandPair) = .empty;
    defer expand.deinit(arena);
    const first = try scanToolBatch(arena, &blocks, 0, &expand);
    try std.testing.expectEqual(@as(usize, 1), first.ok_count);
    try std.testing.expectEqual(@as(usize, 2), first.next);
    const second = try scanToolBatch(arena, &blocks, 2, &expand);
    try std.testing.expectEqual(@as(usize, 1), second.ok_count);
    try std.testing.expect(expand.items.len == 0);
    // The edit diff must stay visible: zero foldable, one expanded pair.
    const third = try scanToolBatch(arena, &blocks, 4, &expand);
    try std.testing.expectEqual(@as(usize, 0), third.ok_count);
    try std.testing.expectEqual(@as(usize, 1), expand.items.len);
    try std.testing.expectEqual(@as(usize, 4), expand.items[0].call);

    // Guest sessions label the same authored change "Edit" (Claude Code
    // vocabulary); it must stop the run exactly like the native "edit".
    const guest = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "Edit") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "edited 1 hunk in a.zig\n@@ -1 +1 @@\n-old\n+new"), .label = try arena.dupe(u8, "") },
    };
    var guest_expand: std.ArrayList(ExpandPair) = .empty;
    defer guest_expand.deinit(arena);
    const guest_batch = try scanToolBatch(arena, &guest, 0, &guest_expand);
    try std.testing.expectEqual(@as(usize, 0), guest_batch.ok_count);
    try std.testing.expectEqual(@as(usize, 1), guest_expand.items.len);

    // Network reads retain a compact receipt, but not the fetched page body.
    const network = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{\"url\":\"https://example.com/spec\"}"), .label = try arena.dupe(u8, "fetch") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "large fetched page body"), .label = try arena.dupe(u8, ""), .payload_bytes = 98_765 },
    };
    var network_expand: std.ArrayList(ExpandPair) = .empty;
    defer network_expand.deinit(arena);
    const network_batch = try scanToolBatch(arena, &network, 0, &network_expand);
    try std.testing.expectEqual(@as(usize, 0), network_batch.ok_count);
    try std.testing.expectEqual(@as(usize, 1), network_expand.items.len);
    try std.testing.expect(!network_expand.items[0].show_result);
}

test "diffs merely read via bash collapse like any other success" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "bash") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "diff --git a/x b/x\n@@ -1 +1 @@\n-old\n+new"), .label = try arena.dupe(u8, "") },
        .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "grep") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "one match"), .label = try arena.dupe(u8, "") },
    };

    // The bash `git diff` output looks like a diff but the agent changed
    // nothing — it folds like any other success.
    var expand: std.ArrayList(ExpandPair) = .empty;
    defer expand.deinit(arena);
    const batch = try scanToolBatch(arena, &blocks, 0, &expand);
    try std.testing.expectEqual(@as(usize, 1), batch.ok_count);
    try std.testing.expect(expand.items.len == 0);
}

test "tool collapse never crosses a durable turn boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = [_]RenderBlock{
        .{ .kind = .tool_call, .turn_id = 11, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "grep") },
        .{ .kind = .tool_result, .turn_id = 11, .text = try arena.dupe(u8, "match"), .label = try arena.dupe(u8, "") },
        .{ .kind = .tool_call, .turn_id = 12, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "read_file") },
        .{ .kind = .tool_result, .turn_id = 12, .text = try arena.dupe(u8, "contents"), .label = try arena.dupe(u8, "") },
    };

    var expand: std.ArrayList(ExpandPair) = .empty;
    defer expand.deinit(arena);
    const batch = try scanToolBatch(arena, &blocks, 0, &expand);
    try std.testing.expectEqual(@as(usize, 1), batch.ok_count);
    try std.testing.expectEqual(@as(usize, 2), batch.next);
}

test "stream layout is append-only and matches a one-shot provisional wrap" {
    const gpa = std.testing.allocator;
    const source =
        "This is a deliberately long streamed paragraph with enough words to wrap several times " ++
        "without reconsidering the completed rows on every provider delta.\n\n" ++
        "A second line keeps the prose rail stable while the durable block will later render **Markdown**.";

    var incremental = StreamLayoutCache{};
    defer incremental.reset(gpa);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);
    var at: usize = 0;
    while (at < source.len) {
        const end = @min(at + 7, source.len);
        try received.appendSlice(gpa, source[at..end]);
        try incremental.update(gpa, received.items, 52);
        at = end;
    }
    try std.testing.expectEqual(source.len, incremental.source_len);
    try std.testing.expect(incremental.lines.items.len > 2);

    var one_shot = StreamLayoutCache{};
    defer one_shot.reset(gpa);
    try one_shot.update(gpa, source, 52);

    const Render = struct {
        fn text(gpa_inner: std.mem.Allocator, cache: *const StreamLayoutCache) ![]u8 {
            var arena_state = std.heap.ArenaAllocator.init(gpa_inner);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var lines: std.ArrayList(Line) = .empty;
            try cache.appendTo(arena, &lines, std.math.maxInt(usize));
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa_inner);
            for (lines.items) |line| {
                try out.appendSlice(gpa_inner, try lineText(arena, line));
                try out.append(gpa_inner, '\n');
            }
            return out.toOwnedSlice(gpa_inner);
        }
    };
    const incremental_text = try Render.text(gpa, &incremental);
    defer gpa.free(incremental_text);
    const one_shot_text = try Render.text(gpa, &one_shot);
    defer gpa.free(one_shot_text);
    try std.testing.expectEqualStrings(one_shot_text, incremental_text);

    // A finalized/error-cleared delta restarts the cache instead of retaining
    // either its copied rows or a stale source cursor.
    try incremental.update(gpa, "", 52);
    try std.testing.expectEqual(@as(usize, 0), incremental.source_len);
    try std.testing.expectEqual(@as(usize, 0), incremental.lines.items.len);
}

test "layout line safety limit produces a visible truncation" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{.{
        .kind = .system_note,
        .text = @constCast("after limit"),
        .label = @constCast(""),
    }};
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try lines.resize(arena, max_layout_lines);
    var label: []const u8 = "";
    try layoutBlockRange(arena, &transcript, &lines, 0, 1, 120, &label, false);
    try std.testing.expectEqual(max_layout_lines + 1, lines.items.len);
    try std.testing.expectEqualStrings(
        "  [transcript rendering truncated at safety limit]",
        lines.items[lines.items.len - 1].text,
    );
}

test "commentary duplicate detection ignores casing, punctuation, and modest rewording" {
    try std.testing.expect(commentaryRestatedBy(
        "Isolating terminal-title hunks from concurrent workspace changes.",
        "Isolating terminal title hunks from concurrent workspace changes",
    ));
    try std.testing.expect(commentaryRestatedBy(
        "Staging only terminal-title hunks while preserving all other workspace changes.",
        "Only the terminal title implementation is staged; all other workspace changes are preserved.",
    ));
    try std.testing.expect(!commentaryRestatedBy(
        "Checking the approval gate in loop.zig.",
        "Running the focused TUI tests.",
    ));
    try std.testing.expect(!commentaryRestatedBy(
        "Reading layout.zig.",
        "Reviewing layout.zig.",
    ));
}

test "a short follow-up does not restate a long explanation it borrows words from" {
    const explanation =
        \\## The "Later" thing
        \\
        \\Every list lives in its own iCloud zone. The Inbox has a fixed name, so two
        \\devices creating it before they sync end up with one Inbox. Later gets a
        \\random name today, so two devices can each create a Later and you would see
        \\two. Giving Later a fixed identity fixes that, and neither list can then be
        \\deleted without breaking the guarantee.
    ;
    const decided = "Decided: Later gets a fixed identity, and neither Inbox nor Later can be deleted.";
    try std.testing.expect(!commentaryRestatedBy(explanation, decided));
    // The other direction is a genuine restatement and may still fold.
    try std.testing.expect(commentaryRestatedBy(decided, explanation));
}

test "default transcript suppresses repeated commentary within a turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{ .kind = .reasoning, .turn_id = 7, .text = @constCast("Isolating terminal-title hunks from concurrent workspace changes."), .label = @constCast(""), .commentary = true },
        .{ .kind = .reasoning, .turn_id = 7, .text = @constCast("Isolating terminal title hunks from concurrent workspace changes"), .label = @constCast(""), .commentary = true },
        .{ .kind = .reasoning, .turn_id = 7, .text = @constCast("Staging only terminal-title hunks while preserving all other workspace changes."), .label = @constCast(""), .commentary = true },
        .{ .kind = .assistant_msg, .turn_id = 7, .text = @constCast("Only the terminal title implementation is staged; all other workspace changes are preserved."), .label = @constCast("") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const collapsed = try layoutLines(arena, gpa, &transcript, 120);
    var commentary_count: usize = 0;
    var final_count: usize = 0;
    for (collapsed.items) |line| {
        if (std.mem.eql(u8, line.text, "  · ")) commentary_count += 1;
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Only the terminal title implementation") != null) final_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), commentary_count);
    try std.testing.expectEqual(@as(usize, 1), final_count);

    transcript.show_tool_transcript = true;
    const expanded = try layoutLines(arena, gpa, &transcript, 120);
    commentary_count = 0;
    for (expanded.items) |line| {
        if (std.mem.eql(u8, line.text, "  · ")) commentary_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), commentary_count);
}

test "active prompt range identifies the running turn card" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("old prompt"), .label = @constCast("") },
        .{ .kind = .assistant_msg, .turn_id = 1, .text = @constCast("old answer"), .label = @constCast("") },
        .{ .kind = .user_msg, .turn_id = 2, .text = @constCast("keep this visible"), .label = @constCast("") },
        .{ .kind = .reasoning, .turn_id = 2, .text = @constCast("working below it"), .label = @constCast(""), .commentary = true },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    const prompt = activePromptLineRange(&transcript).?;
    try std.testing.expect(prompt.start > 0);
    try std.testing.expectEqual(@as(usize, 3), prompt.rows.len);
    try std.testing.expect(lines.items[prompt.start].fill_style != null);
    try std.testing.expectEqualStrings("keep this visible", lines.items[prompt.start + 1].text2);
    try std.testing.expect(lines.items[prompt.start + prompt.rows.len].fill_style == null);

    transcript.state = .idle;
    try std.testing.expect(activePromptLineRange(&transcript) == null);

    // Replayed blocks can be painted before the subscription's live status.
    _ = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    transcript.state = .running;
    const resumed = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    const restored = activePromptLineRange(&transcript) orelse return error.MissingPrompt;
    try std.testing.expectEqualStrings("keep this visible", resumed.items[restored.start + 1].text2);
}

test "completed plan moves immediately into transcript with timing summary" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var first_items = [_]block.PlanItem{
        .{ .step = "Inspect", .status = .completed, .duration_ms = 18_400 },
        .{ .step = "Implement", .status = .completed, .duration_ms = 65_000 },
    };
    var final_items = [_]block.PlanItem{
        .{ .step = "Inspect", .status = .completed, .duration_ms = 18_400 },
        .{ .step = "Implement", .status = .completed, .duration_ms = 68_000 },
    };
    const blocks = [_]RenderBlock{
        .{ .kind = .plan, .turn_id = 1, .text = @constCast(""), .label = @constCast(""), .plan_items = &first_items },
        .{ .kind = .plan, .turn_id = 1, .text = @constCast(""), .label = @constCast(""), .plan_items = &final_items },
        .{ .kind = .assistant_msg, .turn_id = 1, .text = @constCast("Implemented and verified the change."), .label = @constCast("") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var archived_lines: std.ArrayList(Line) = .empty;
    var label: []const u8 = "";
    transcript.blocks = &blocks;
    try layoutBlockRange(arena, &transcript, &archived_lines, 0, blocks.len, 80, &label, false);
    var top_count: usize = 0;
    var bottom_count: usize = 0;
    var saw_latest_duration = false;
    var saw_summary = false;
    var saw_recap = false;
    var summary_line: ?usize = null;
    var recap_line: ?usize = null;
    for (archived_lines.items, 0..) |line, index| {
        if (std.mem.startsWith(u8, line.text, "┌")) top_count += 1;
        if (std.mem.startsWith(u8, line.text, "└")) bottom_count += 1;
        if (std.mem.indexOf(u8, line.text, "1m 8s") != null) saw_latest_duration = true;
        if (std.mem.indexOf(u8, line.text, "Completed 2 steps in 1m 26s") != null) {
            saw_summary = true;
            summary_line = index;
        }
        if (std.mem.indexOf(u8, line.text, "Implemented and verified the change.") != null) {
            saw_recap = true;
            recap_line = index;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), top_count);
    try std.testing.expectEqual(@as(usize, 1), bottom_count);
    try std.testing.expect(saw_latest_duration);
    try std.testing.expect(saw_summary);
    try std.testing.expect(saw_recap);
    try std.testing.expect(summary_line.? < recap_line.?);
}

test "live reasoning uses assistant-priority text" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &.{},
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "checking the implementation",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    const reasoning = lines.items[lines.items.len - 1];

    try std.testing.expectEqualStrings("  · ", reasoning.text);
    try std.testing.expectEqualStrings("checking the implementation", reasoning.text2);
    try std.testing.expectEqual(Palette.assistant, reasoning.style2);

    transcript.reasoning_delta = repeat("Earlier context and investigation details. ", 200) ++ "Latest finding: the server is healthy.";
    const compact = try layoutLines(arena_state.allocator(), gpa, &transcript, 60);
    try std.testing.expectEqual(@as(usize, 3), compact.items.len);
    try std.testing.expect(std.mem.indexOf(u8, compact.items[2].text2, "healthy.") != null);
    transcript.show_tool_transcript = true;
    const expanded = try layoutLines(arena_state.allocator(), gpa, &transcript, 60);
    try std.testing.expect(expanded.items.len > 3);
    try std.testing.expect(std.mem.startsWith(u8, expanded.items[0].text2, "Earlier context"));

    const saved = [_]RenderBlock{.{ .kind = .reasoning, .text = @constCast(transcript.reasoning_delta), .label = @constCast("") }};
    transcript.blocks = &saved;
    transcript.reasoning_delta = "";
    transcript.guest = true;
    transcript.state = .done;
    transcript.show_tool_transcript = false;
    transcript.layout_epoch += 1;
    const saved_preview = try layoutLines(arena_state.allocator(), gpa, &transcript, 60);
    try std.testing.expectEqual(@as(usize, 3), saved_preview.items.len);
    try std.testing.expect(std.mem.startsWith(u8, saved_preview.items[0].text2, "Earlier context"));
    try std.testing.expectEqualStrings(" …", saved_preview.items[2].text3);
    transcript.show_tool_transcript = true;
    const saved_full = try layoutLines(arena_state.allocator(), gpa, &transcript, 60);
    try std.testing.expect(saved_full.items.len > 3);
    try std.testing.expect(std.mem.indexOf(u8, saved_full.items[saved_full.items.len - 1].text2, "healthy.") != null);
}

test "submitted prompt cards wrap whole words and preserve Unicode and source text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapPromptCard(arena, &lines, "hello marlin", 14);
    try std.testing.expectEqualStrings("hello ", lines.items[1].text2);
    try std.testing.expectEqualStrings("marlin", lines.items[2].text2);

    for ([_][]const u8{ "hello world next", "你好世界你好 🌍 café", "👩‍💻👩‍💻👩‍💻👩‍💻👩‍💻👩‍💻", "one\ttwo three", "abcdefghijklmnopqrstuv" }) |source| {
        lines.clearRetainingCapacity();
        try wrapPromptCard(arena, &lines, source, 14);
        var joined: std.ArrayList(u8) = .empty;
        for (lines.items) |line| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(line.text2));
            try std.testing.expect(render.displayWidth(line.text2) <= 10);
            try joined.appendSlice(arena, line.text2);
        }
        try std.testing.expectEqualStrings(source, joined.items);
    }
}

test "latest reasoning preview keeps link offsets after its continuation marker" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try layout.wrapReasoningPreview(arena, &lines, repeat("**check** [docs](https://example.com) ", 50), 30, true);
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqualStrings("  … ", lines.items[0].text);
    try std.testing.expect(lines.items[0].links.len > 0);
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        for (line.links) |link| {
            try std.testing.expectEqualStrings("docs", text[link.start..link.end]);
            try std.testing.expectEqualStrings("https://example.com", link.uri);
        }
    }
}

test "working activity names each operational phase" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &.{},
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    const now_ms = nowWallMs(transcript.io);

    const cases = [_]struct { phase: proto.TurnPhase, label: []const u8 }{
        .{ .phase = .starting, .label = "Starting turn thread…" },
        .{ .phase = .context, .label = "Preparing request context…" },
        .{ .phase = .provider, .label = "Waiting for model…" },
        .{ .phase = .approval, .label = "Waiting for approval…" },
        .{ .phase = .tool, .label = "Running tool…" },
        .{ .phase = .child, .label = "Waiting for child agent…" },
        .{ .phase = .compaction, .label = "Compacting context…" },
        .{ .phase = .finishing, .label = "Finalizing response…" },
    };
    for (cases) |case| {
        transcript.turn_phase = case.phase;
        try std.testing.expectEqualStrings(case.label, workingLabel(&transcript, now_ms));
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    transcript.turn_phase = .provider;
    transcript.stream_bytes = 4096;
    transcript.stream_status_at_ms = now_ms;
    try std.testing.expectEqualStrings("Receiving model response…", workingLabel(&transcript, now_ms));
    try std.testing.expectEqual(StreamTraffic.up, streamTraffic(&transcript, now_ms).?);
    const active_lines = try layoutLines(arena, gpa, &transcript, 80);
    const active = active_lines.items[active_lines.items.len - 1];
    const active_text = try lineText(arena, active);
    try std.testing.expect(std.mem.indexOf(u8, active_text, "streaming ↑ 4.0KiB") != null);
    const active_arrow = std.mem.indexOf(u8, active_text, "↑").?;
    try std.testing.expect(vaxis.Color.eql(
        render.syntaxForBytes(active.syntax, active_arrow, active_arrow + "↑".len).?.fg,
        Palette.stream_up.fg,
    ));

    transcript.stream_quiet_ms = 4000;
    try std.testing.expectEqualStrings("Receiving model response…", workingLabel(&transcript, now_ms));
    try std.testing.expectEqual(StreamTraffic.down, streamTraffic(&transcript, now_ms).?);
    const stalled_lines = try layoutLines(arena, gpa, &transcript, 80);
    const stalled = stalled_lines.items[stalled_lines.items.len - 1];
    const stalled_text = try lineText(arena, stalled);
    try std.testing.expect(std.mem.indexOf(u8, stalled_text, "streaming ↓ 4.0KiB") != null);
    const stalled_arrow = std.mem.indexOf(u8, stalled_text, "↓").?;
    try std.testing.expect(vaxis.Color.eql(
        render.syntaxForBytes(stalled.syntax, stalled_arrow, stalled_arrow + "↓".len).?.fg,
        Palette.stream_down.fg,
    ));
    transcript.stream_quiet_ms = 0;

    transcript.turn_started_ms = now_ms - 12_000;
    transcript.phase_started_ms = now_ms - 3_000;
    const detail = try workingDetail(arena, &transcript);
    try std.testing.expect(std.mem.indexOf(u8, detail.text, " total") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.text, " here") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.text, "streaming ↑ 4.0KiB") != null);
    transcript.guest = true;
    transcript.phase_started_ms = transcript.turn_started_ms;
    transcript.stream_status_at_ms = 0;
    transcript.blocks = &.{.{ .kind = .tool_result, .text = &.{}, .label = &.{}, .timestamp_ms = nowWallMs(transcript.io) - 2000 }};
    const after_tool = try workingDetail(arena, &transcript);
    try std.testing.expect(std.mem.indexOf(u8, after_tool.text, "2s since tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, after_tool.text, " here") == null);
}

test "guest activity renders a nested agent and process tree" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    const activity = [_]proto.GuestActivity{
        .{ .id = "agent-1", .kind = .agent, .name = "Scout", .detail = "inspect tests", .model = "gemini-4-neon-high" },
        .{ .id = "bash-1", .parent_id = "agent-1", .kind = .process, .name = "Bash", .detail = "zig build test" },
    };
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &.{},
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .guest = true,
        .guest_activity = &activity,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, gpa, &transcript, 100);

    var agent_line: ?usize = null;
    var process_line: ?usize = null;
    for (lines.items, 0..) |line, i| {
        const rendered = try lineText(arena, line);
        if (std.mem.indexOf(u8, rendered, "◇ Scout · inspect tests · gemini-4-neon/high") != null) agent_line = i;
        if (std.mem.indexOf(u8, rendered, "   └─ Bash · zig build test") != null) process_line = i;
    }
    try std.testing.expect(agent_line != null);
    try std.testing.expect(process_line != null);
    try std.testing.expect(agent_line.? < process_line.?);

    // A long command may be clipped in the activity snapshot. The matching
    // call has the whole script, including the end of the heredoc.
    const padding: [1024]u8 = @splat('x');
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "ssh host bash -se <<'REMOTE'\n# " ++ &padding ++ "\ngit status --short\nREMOTE", .want = "• SSH · host · git status --short" },
        .{
            .raw = "/bin/zsh -lc 'cd /work || exit 1; export PATH=/bin:$PATH; python3 - <<'\"'PY'\n# " ++ &padding ++ "\np=Path(\\\"OPERATIONS.md\\\")\ns=p.read_text()\np.write_text(s)\nPY\ngit diff --check\"",
            .want = "• Bash · edit OPERATIONS.md · git diff --check",
        },
        .{
            .raw = "/bin/zsh -lc 'export CI=yes; set -e\nexport PATH=/bin:$PATH\npython3 - <<PY\n# " ++ &padding ++ "\np=Path(\"internal/notifications/intro.go\")\ns=p.read_text()\np.write_text(s)\nPY\ngit diff --stat; git diff --check\n(make fmt-check && go vet ./...)'",
            .want = "• Bash · edit internal/notifications/intro.go · git diff --stat",
        },
    };
    for (cases) |case| {
        const args = try std.json.Stringify.valueAlloc(gpa, .{ .command = case.raw }, .{});
        defer gpa.free(args);
        transcript.blocks = &.{.{ .kind = .tool_call, .call_id = @constCast("long"), .label = @constCast("Bash"), .text = args }};
        transcript.guest_activity = &.{.{ .id = "long", .kind = .process, .name = "Bash", .detail = case.raw[0..1024] }};
        transcript.reasoning_delta = "reading";
        transcript.layout_epoch += 1;
        const live_lines = try layoutLines(arena, gpa, &transcript, 100);
        for (live_lines.items) |line| {
            if (std.mem.indexOf(u8, try lineText(arena, line), case.want) != null) break;
        } else return error.TestExpectedEqual;
    }

    transcript.blocks = &.{};
    transcript.guest_activity = &activity;
    transcript.layout_epoch += 1;
    transcript.reasoning_delta = "still reasoning";
    _ = arena_state.reset(.retain_capacity);
    const reasoning_lines = try layoutLines(arena, gpa, &transcript, 100);
    for (reasoning_lines.items) |line| {
        const rendered = try lineText(arena, line);
        if (std.mem.indexOf(u8, rendered, "◇ Scout") != null) return;
    }
    return error.TestExpectedEqual;
}

test "elapsed times share one shape: seconds, then minutes and seconds, then hours" {
    var buf: [layout.duration_buf_len]u8 = undefined;
    try std.testing.expectEqualStrings("0s", layout.formatSeconds(&buf, 0));
    try std.testing.expectEqualStrings("59s", layout.formatSeconds(&buf, 59));
    try std.testing.expectEqualStrings("1m 0s", layout.formatSeconds(&buf, 60));
    try std.testing.expectEqualStrings("8m 12s", layout.formatSeconds(&buf, 492));
    try std.testing.expectEqualStrings("59m 59s", layout.formatSeconds(&buf, 3599));
    try std.testing.expectEqualStrings("1h 0m", layout.formatSeconds(&buf, 3600));
    try std.testing.expectEqualStrings("26h 3m", layout.formatSeconds(&buf, 26 * 3600 + 3 * 60 + 9));
}

test "live guest work shows elapsed time as minutes and seconds, not raw seconds" {
    // Case: "◇ Agent · Research OpenCode 2 plugin API · 492s" beside a ticker
    // reading "53m 6s total".
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    const started = nowWallMs(threaded.io()) - 492_400;
    const activity = [_]proto.GuestActivity{
        .{ .id = "agent-1", .kind = .agent, .name = "Agent", .detail = "Research OpenCode 2 plugin API", .started_at_ms = started },
    };
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &.{},
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .guest = true,
        .guest_activity = &activity,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, gpa, &transcript, 120);
    for (lines.items) |line| {
        const rendered = try lineText(arena, line);
        if (std.mem.indexOf(u8, rendered, "◇ Agent · Research OpenCode 2 plugin API") == null) continue;
        try std.testing.expect(std.mem.indexOf(u8, rendered, " · 8m 12s") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "492s") == null);
        return;
    }
    return error.TestExpectedEqual;
}

test "running Bash activity syntax-highlights the displayed command" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{
            .kind = .user_msg,
            .text = try gpa.dupe(u8, "verify it"),
            .label = try gpa.dupe(u8, ""),
        },
        .{
            .kind = .tool_call,
            .text = try gpa.dupe(u8, "{\"command\":\"zig build --summary all && printf 'done'\"}"),
            .label = try gpa.dupe(u8, "bash"),
        },
    };
    defer {
        for (@constCast(&blocks)) |*rb| rb.deinit(gpa);
    }
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, gpa, &transcript, 120);

    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Running tool…") == null) continue;
        const command_at = std.mem.indexOf(u8, text, "zig build").?;
        const flag_at = std.mem.indexOf(u8, text, "--summary").?;
        const operator_at = std.mem.indexOf(u8, text, "&&").?;
        const string_at = std.mem.indexOf(u8, text, "'done'").?;
        try std.testing.expect(vaxis.Color.eql(render.syntaxForBytes(line.syntax, command_at, command_at + 1).?.fg, Palette.shell_executable.fg));
        try std.testing.expect(vaxis.Color.eql(render.syntaxForBytes(line.syntax, flag_at, flag_at + 1).?.fg, Palette.shell_flag.fg));
        try std.testing.expect(vaxis.Color.eql(render.syntaxForBytes(line.syntax, operator_at, operator_at + 1).?.fg, Palette.shell_operator.fg));
        try std.testing.expect(vaxis.Color.eql(render.syntaxForBytes(line.syntax, string_at, string_at + 1).?.fg, Palette.shell_string.fg));
        return;
    }
    return error.TestExpectedEqual;
}

test "current in-flight call follows calls-first result order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var blocks = std.ArrayList(RenderBlock).empty;

    try blocks.append(arena, .{ .kind = .tool_call, .text = try arena.dupe(u8, "old"), .label = try arena.dupe(u8, "bash") });
    try blocks.append(arena, .{ .kind = .user_msg, .text = try arena.dupe(u8, "do things"), .label = try arena.dupe(u8, "") });
    try std.testing.expect(currentInflightCall(blocks.items) == null);

    try blocks.append(arena, .{ .kind = .tool_call, .text = try arena.dupe(u8, "first"), .label = try arena.dupe(u8, "read_file") });
    try blocks.append(arena, .{ .kind = .tool_call, .text = try arena.dupe(u8, "second"), .label = try arena.dupe(u8, "grep") });
    const first = currentInflightCall(blocks.items).?;
    try std.testing.expectEqualStrings("first", first.rb.text);
    try std.testing.expectEqual(@as(usize, 1), first.queued);

    try blocks.append(arena, .{ .kind = .tool_result, .text = try arena.dupe(u8, "done"), .label = try arena.dupe(u8, "") });
    const second = currentInflightCall(blocks.items).?;
    try std.testing.expectEqualStrings("second", second.rb.text);
    try std.testing.expectEqual(@as(usize, 0), second.queued);

    try blocks.append(arena, .{ .kind = .tool_result, .text = try arena.dupe(u8, "done"), .label = try arena.dupe(u8, "") });
    try std.testing.expect(currentInflightCall(blocks.items) == null);
}

test "handover notes render in full instead of a clipped system card" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const long_body = repeat("A", 600);
    const note = try std.fmt.allocPrint(gpa, "{s}{s}", .{ block.handover_prefix, long_body });
    defer gpa.free(note);
    const blocks = [_]RenderBlock{.{
        .kind = .system_note,
        .text = note,
        .label = "",
    }};
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    var label: []const u8 = "";
    try layoutBlockRange(arena, &transcript, &lines, 0, 1, 80, &label, false);
    var joined: std.ArrayList(u8) = .empty;
    for (lines.items) |line| try joined.appendSlice(arena, line.text);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "handover to guest") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "AAAA") != null);
}

test "handover in progress uses the generating-handover working word" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{.{
        .kind = .system_note,
        .text = @constCast("Switching to Claude Code (claudecode/fable). Generating a handover summary with the current model…"),
        .label = @constCast(""),
    }};
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    var found = false;
    for (lines.items) |line| {
        if (std.mem.indexOf(u8, line.text, "Generating handover") != null or
            std.mem.indexOf(u8, line.text2, "Generating handover") != null)
            found = true;
    }
    try std.testing.expect(found);

    transcript.show_working_ticker = false;
    const absorbed = try layoutLines(arena_state.allocator(), gpa, &transcript, 80);
    for (absorbed.items) |line| {
        try std.testing.expect(std.mem.indexOf(u8, line.text, "Generating handover") == null);
        try std.testing.expect(std.mem.indexOf(u8, line.text2, "Generating handover") == null);
    }
}

test "guest commentary renders as full assistant prose instead of a clipped reasoning card" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const long = "Starting the extraction now: moving the field declarations into the new struct, then the mechanical rename across about a thousand access sites, then the test literals, then a compile to find whatever the regex missed, and finally the fold-in of the saved view type so the two copy functions can go away for good.";
    try std.testing.expect(long.len > 280);
    var blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("go"), .label = @constCast("") },
        .{ .kind = .reasoning, .turn_id = 1, .text = @constCast(long), .label = @constCast(""), .commentary = true },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"command\":\"zig build test\"}"), .label = @constCast("Bash") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .guest = true,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lines = try layoutLines(arena, gpa, &transcript, 120);
    var joined: std.ArrayList(u8) = .empty;
    var card_marks: usize = 0;
    for (lines.items) |line| {
        if (std.mem.eql(u8, line.text, "  · ")) card_marks += 1;
        try joined.appendSlice(arena, try lineText(arena, line));
        try joined.append(arena, ' ');
    }
    // The tail of the narration survives (a reasoning card would clip at 280
    // cells with an ellipsis) and no dim card marker was used.
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "can go away for good.") != null);
    try std.testing.expectEqual(@as(usize, 0), card_marks);

    // Native sessions keep the clipped card.
    transcript.guest = false;
    transcript.layout_epoch = 1;
    const native = try layoutLines(arena, gpa, &transcript, 120);
    card_marks = 0;
    var clipped = false;
    for (native.items) |line| {
        if (std.mem.eql(u8, line.text, "  · ")) card_marks += 1;
        if (std.mem.indexOf(u8, try lineText(arena, line), "…") != null) clipped = true;
    }
    try std.testing.expectEqual(@as(usize, 1), card_marks);
    try std.testing.expect(clipped);

    // Expansion must expose both raw reasoning and commentary in either cache.
    transcript.show_tool_transcript = true;
    for ([_]bool{ false, true }) |guest| {
        transcript.guest = guest;
        for ([_]bool{ false, true }) |commentary| {
            blocks[1].commentary = commentary;
            transcript.layout_epoch += 1;
            for ([_]proto.SessionState{ .running, .done }) |state| {
                transcript.state = state;
                const expanded = try layoutLines(arena, gpa, &transcript, 120);
                joined.clearRetainingCapacity();
                for (expanded.items) |line| {
                    try joined.appendSlice(arena, try lineText(arena, line));
                    try joined.append(arena, ' ');
                }
                try std.testing.expect(std.mem.indexOf(u8, joined.items, "can go away for good.") != null);
            }
        }
    }
}

test "guest tool calls show as a one-line trail instead of folding into Ran N commands" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("go"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"file_path\":\"/w/src/client/tui.zig\"}"), .label = @constCast("Read") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("1\tconst std = @import(\"std\");\n2\t..."), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"command\":\"zig build test\"}"), .label = @constCast("Bash") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("Build Summary: 7/7 steps succeeded"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"file_path\":\"/w/README.md\"}"), .label = @constCast("Edit") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("<tool_use_error>File has been modified since read</tool_use_error>"), .label = @constCast(""), .status = .err },
        .{ .kind = .assistant_msg, .turn_id = 1, .text = @constCast("Done."), .label = @constCast("") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .guest = true,
        .cwd = "/w",
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lines = try layoutLines(arena, gpa, &transcript, 120);
    var calls: usize = 0;
    var ran_summary = false;
    var ok_body = false;
    var err_body = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.startsWith(u8, line.text, "  ⚙ ")) calls += 1;
        if (std.mem.indexOf(u8, text, "Ran 2 commands") != null or std.mem.indexOf(u8, text, "Ran 3 commands") != null) ran_summary = true;
        if (std.mem.indexOf(u8, text, "Build Summary") != null) ok_body = true;
        if (std.mem.indexOf(u8, text, "modified since read") != null) err_body = true;
    }
    try std.testing.expectEqual(@as(usize, 3), calls);
    try std.testing.expect(!ran_summary);
    try std.testing.expect(!ok_body);
    try std.testing.expect(err_body);

    // Native sessions still fold.
    transcript.guest = false;
    transcript.layout_epoch = 1;
    const native = try layoutLines(arena, gpa, &transcript, 120);
    ran_summary = false;
    for (native.items) |line| {
        if (std.mem.indexOf(u8, try lineText(arena, line), "Ran 2 commands") != null) ran_summary = true;
    }
    try std.testing.expect(ran_summary);
}

test "Sleep rows show compact requested durations without expanding the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { ms: u64, display: []const u8 }{
        .{ .ms = 0, .display = "0s" },
        .{ .ms = 250, .display = "250ms" },
        .{ .ms = 1_000, .display = "1s" },
        .{ .ms = 1_500, .display = "1.5s" },
        .{ .ms = 1_025, .display = "1.025s" },
        .{ .ms = 45_000, .display = "45s" },
        .{ .ms = 60_000, .display = "1m" },
        .{ .ms = 90_000, .display = "1m30s" },
        .{ .ms = 3_600_000, .display = "1h" },
        .{ .ms = 3_661_500, .display = "1h1m1.5s" },
    }) |case| {
        const args = try std.fmt.allocPrint(arena, "{{\"type\":\"sleep\",\"id\":\"call_sleep\",\"durationMs\":{d}}}", .{case.ms});
        var lines: std.ArrayList(Line) = .empty;
        try appendToolCallLine(arena, &lines, .{
            .kind = .tool_call,
            .text = try arena.dupe(u8, args),
            .label = try arena.dupe(u8, "Sleep"),
        }, "", 80, null, null);
        try std.testing.expectEqual(@as(usize, 1), lines.items.len);
        try std.testing.expectEqualStrings("  ⚙ Sleep ", lines.items[0].text);
        try std.testing.expectEqualStrings(case.display, lines.items[0].text2);
    }
    try std.testing.expectEqualStrings("1.5s", (try toolDisplayArgDecoded(arena, "sleep", "{\"duration_ms\":1500}", "")).?);
    for ([_][]const u8{ "{}", "{\"durationMs\":-1}", "{\"durationMs\":\"bad\"}", "{" }) |args| {
        try std.testing.expectEqual(@as(?[]const u8, null), try toolDisplayArgDecoded(arena, "Sleep", args, ""));
    }
}

test "a finished `!! <command>` names its command in the header" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{.{
        .kind = .shell_transcript,
        .turn_id = 1,
        .text = @constCast("ok"),
        .label = @constCast("exited 2"),
        .shell_ran = @constCast("make test"),
    }};
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = (try layoutLines(arena_state.allocator(), gpa, &transcript, 40)).items;
    var header: ?Line = null;
    for (lines) |line| if (std.mem.eql(u8, line.text, "  $ ")) {
        header = line;
    };
    try std.testing.expectEqualStrings("make test", header.?.text2);
    try std.testing.expectEqualStrings(" · exited 2", header.?.text3);
    // Inline `!! <command>` output is indented to align beneath its `$ ` header.
    const body = lines[lines.len - 1];
    try std.testing.expectEqualStrings("  ok", body.text);
    try std.testing.expectEqual(@as(?u16, 2), body.copy.content_col);
}

test "a finished shell keeps its colors and wraps long rows" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{.{
        .kind = .shell_transcript,
        .turn_id = 1,
        .text = @constCast("plain\n0123456789abcdef"),
        .label = @constCast("exited"),
        .styled = @constCast("\x1b[31mplain\x1b[0m\r\n0123456789\x1b[1mabcdef"),
    }};
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = (try layoutLines(arena_state.allocator(), gpa, &transcript, 12)).items;
    const n = lines.len;
    try std.testing.expectEqualStrings("plain", lines[n - 3].text);
    try std.testing.expect(vaxis.Color.eql(lines[n - 3].syntax[0].style.fg, .{ .index = 1 }));
    // An ended shell is drawn faint, colors and all.
    try std.testing.expect(lines[n - 3].syntax[0].style.dim);
    try std.testing.expect(lines[n - 2].style.dim);
    try std.testing.expectEqualStrings("0123456789ab", lines[n - 2].text);
    try std.testing.expectEqualStrings("cdef", lines[n - 1].text);
    try std.testing.expectEqual(@as(usize, 0), lines[n - 1].syntax[0].start);
    try std.testing.expect(lines[n - 1].syntax[0].style.bold);
    try std.testing.expect(lines[n - 1].copy.join == .direct);
}

test "a message without text shows (empty input) in its card" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast(""), .label = @constCast("▣ clipboard.png · image/png · 440.4KiB") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = (try layoutLines(arena_state.allocator(), gpa, &transcript, 80)).items;
    var found = false;
    for (lines) |line| if (std.mem.eql(u8, line.text2, "(empty input)")) {
        found = true;
        try std.testing.expect(line.style2.italic);
        try std.testing.expectEqualStrings(" ❯ ", line.text);
    };
    try std.testing.expect(found);
}

fn streamText(gpa: std.mem.Allocator, cache: *const StreamLayoutCache) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try cache.appendTo(arena, &lines, std.math.maxInt(usize));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines.items) |line| {
        try out.appendSlice(gpa, try lineText(arena, line));
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn streamIn(gpa: std.mem.Allocator, cache: *StreamLayoutCache, received: *std.ArrayList(u8), more: []const u8, width: usize) !void {
    var at: usize = 0;
    while (at < more.len) {
        const end = @min(at + 5, more.len);
        try received.appendSlice(gpa, more[at..end]);
        try cache.update(gpa, received.items, width);
        at = end;
    }
}

test "streaming renders settled blocks as Markdown and keeps the tail raw" {
    const gpa = std.testing.allocator;
    var cache = StreamLayoutCache{};
    defer cache.reset(gpa);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);

    try streamIn(gpa, &cache, &received, "Intro with **bold** words.\n\nStill **writ", 80);
    var text = try streamText(gpa, &cache);
    // The first paragraph settled: its Markdown is rendered (no ** left).
    try std.testing.expect(std.mem.indexOf(u8, text, "Intro with bold words.") != null);
    // The tail is still raw prose.
    try std.testing.expect(std.mem.indexOf(u8, text, "Still **writ") != null);
    gpa.free(text);

    // A blank line inside an open fence settles nothing.
    const settled_before = cache.settled_len;
    try streamIn(gpa, &cache, &received, "ing**.\n\n```zig\nconst a = 1;\n\nconst b = 2;\n", 80);
    try std.testing.expect(cache.settled_len > settled_before); // the paragraph before the fence
    const before_fence = cache.settled_len;
    try std.testing.expect(std.mem.endsWith(u8, received.items[0..before_fence], "\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, received.items[before_fence..], "```zig") != null);
    text = try streamText(gpa, &cache);
    // The open fence already shows as a code panel that grows line by line.
    try std.testing.expect(std.mem.indexOf(u8, text, "```") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "const b = 2;") != null);
    gpa.free(text);

    // Closing the fence and a blank line settle the code block.
    try streamIn(gpa, &cache, &received, "```\n\nAfter.", 80);
    try std.testing.expect(cache.settled_len > before_fence);
    text = try streamText(gpa, &cache);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "```") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "const b = 2;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "After.") != null);
}

test "a fully settled stream matches the finished message's render" {
    const gpa = std.testing.allocator;
    const source = "# Heading\n\nSome *emphasis* and `code`.\n\n" ++
        "| a | b |\n|---|---|\n| 1 | 2 |\n\n" ++
        "- one\n- two\n\n```sh\necho hi\n```\n\n";
    var cache = StreamLayoutCache{};
    defer cache.reset(gpa);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);
    try streamIn(gpa, &cache, &received, source, 72);
    try std.testing.expectEqual(source.len, cache.settled_len);
    const streamed = try streamText(gpa, &cache);
    defer gpa.free(streamed);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var final: std.ArrayList(Line) = .empty;
    try markdown.wrapMarkdown(arena, &final, std.mem.trim(u8, source, "\n"), 72);
    var final_text: std.ArrayList(u8) = .empty;
    for (final.items) |line| {
        try final_text.appendSlice(arena, try lineText(arena, line));
        try final_text.append(arena, '\n');
    }
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, final_text.items, "\n"), std.mem.trimEnd(u8, streamed, "\n"));
}

test "a finished line gets Markdown before its block ends; a table stays raw until done" {
    const gpa = std.testing.allocator;
    var cache = StreamLayoutCache{};
    defer cache.reset(gpa);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(gpa);

    // No blank line yet, but the first line is complete: it is Markdown.
    try streamIn(gpa, &cache, &received, "- first **item**\n- seco", 80);
    var text = try streamText(gpa, &cache);
    try std.testing.expect(std.mem.indexOf(u8, text, "first item") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- seco") != null); // the preview is raw
    gpa.free(text);

    // A table being written keeps its pipes until a non-table line ends it.
    try streamIn(gpa, &cache, &received, "nd\n\n| a | b |\n|---|---|\n| 1 | 2 |\n", 80);
    text = try streamText(gpa, &cache);
    try std.testing.expect(std.mem.indexOf(u8, text, "| 1 | 2 |") != null);
    gpa.free(text);
    try streamIn(gpa, &cache, &received, "\nDone.\n", 80);
    text = try streamText(gpa, &cache);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "| 1 | 2 |") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Done.") != null);
}

test "streamed rows are revealed one per frame and catch up when behind" {
    var pacer: layout.StreamPacer = .{};
    // A small backlog drains one row per frame.
    try std.testing.expect(pacer.tick(3, 1000));
    try std.testing.expectEqual(@as(usize, 1), pacer.revealed);
    try std.testing.expect(pacer.tick(3, 1016));
    try std.testing.expect(!pacer.tick(3, 1032));
    try std.testing.expectEqual(@as(usize, 3), pacer.revealed);
    try std.testing.expect(!pacer.tick(3, 1048)); // nothing new

    // A burst deeper than the catch-up depth is shown at once.
    try std.testing.expect(!pacer.tick(3 + layout.StreamPacer.catch_up_rows + 1, 2000));
    try std.testing.expectEqual(@as(usize, 3 + layout.StreamPacer.catch_up_rows + 1), pacer.revealed);

    // A backlog that stays too long is flushed too.
    _ = pacer.tick(pacer.revealed + 3, 3000);
    try std.testing.expect(!pacer.tick(pacer.revealed + 2, 3000 + layout.StreamPacer.catch_up_age_ms + 1));
}

test "the preview of the unfinished line waits for revealed rows" {
    const gpa = std.testing.allocator;
    var cache = StreamLayoutCache{};
    defer cache.reset(gpa);
    try cache.update(gpa, "one\ntwo\nthr", 80);
    try std.testing.expectEqual(@as(usize, 2), cache.committedRows()); // "one", "two"; "thr" is the preview

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var none: std.ArrayList(Line) = .empty;
    try cache.appendTo(arena_state.allocator(), &none, 0);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
    var all: std.ArrayList(Line) = .empty;
    try cache.appendTo(arena_state.allocator(), &all, cache.committedRows());
    try std.testing.expect(all.items.len > cache.committedRows()); // rows + the preview
}

test "a shell lost with Marlin says so, and what was running" {
    const gpa = std.testing.allocator;
    const running = try layout.shellExitLabel(gpa, .{ .text = "", .lost = true, .command = "htop" });
    defer gpa.free(running);
    try std.testing.expectEqualStrings("ended when Marlin stopped · htop was running", running);
    const at_prompt = try layout.shellExitLabel(gpa, .{ .text = "", .lost = true });
    defer gpa.free(at_prompt);
    try std.testing.expectEqualStrings("ended when Marlin stopped", at_prompt);
    const exited = try layout.shellExitLabel(gpa, .{ .text = "", .exit_code = 2 });
    defer gpa.free(exited);
    try std.testing.expectEqualStrings("exited 2", exited);
    const ok = try layout.shellExitLabel(gpa, .{ .text = "", .exit_code = 0 });
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("exited 0", ok);
    const unknown = try layout.shellExitLabel(gpa, .{ .text = "" });
    defer gpa.free(unknown);
    try std.testing.expectEqualStrings("exited", unknown);
}

test "guest transcript groups consecutive and alternating repeated tool calls with ×N" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var blocks: std.ArrayList(RenderBlock) = .empty;
    defer blocks.deinit(gpa);
    // 3 full (Bash sleep 9, manage_task) cycles + 1 trailing Bash sleep 9, then a failure.
    const ids = [_][]const u8{ "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8" };
    for (0..3) |cycle| {
        const b_id = ids[cycle * 2];
        const m_id = ids[cycle * 2 + 1];
        try blocks.append(gpa, .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast(b_id), .label = @constCast("Bash"), .text = @constCast("{\"command\":\"sleep 9\"}") });
        try blocks.append(gpa, .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast(b_id), .label = @constCast(""), .status = .ok, .text = @constCast("") });
        try blocks.append(gpa, .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast(m_id), .label = @constCast("manage_task"), .text = @constCast("{}") });
        try blocks.append(gpa, .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast(m_id), .label = @constCast(""), .status = .ok, .text = @constCast("RUNNING") });
    }
    try blocks.append(gpa, .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast(ids[6]), .label = @constCast("Bash"), .text = @constCast("{\"command\":\"sleep 9\"}") });
    try blocks.append(gpa, .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast(ids[6]), .label = @constCast(""), .status = .ok, .text = @constCast("") });
    // A failing call must stay visible on its own row rather than folding.
    try blocks.append(gpa, .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast(ids[7]), .label = @constCast("Bash"), .text = @constCast("{\"command\":\"sleep 9\"}") });
    try blocks.append(gpa, .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast(ids[7]), .label = @constCast(""), .status = .err, .text = @constCast("killed") });

    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = blocks.items,
        .show_tool_transcript = false,
        .guest = true,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = (try layoutLines(arena_state.allocator(), gpa, &transcript, 80)).items;
    var bash_grouped = false;
    var task_grouped = false;
    var saw_err = false;
    for (lines) |line| {
        if (std.mem.eql(u8, line.text2, "sleep 9") and std.mem.eql(u8, line.text3, " · ×4")) bash_grouped = true;
        if (std.mem.eql(u8, line.text, "  ⚙ manage_task") and std.mem.eql(u8, line.text2, " · ×3")) task_grouped = true;
        if (std.mem.indexOf(u8, line.text, "killed") != null or std.mem.indexOf(u8, line.text2, "killed") != null) saw_err = true;
    }
    try std.testing.expect(bash_grouped);
    try std.testing.expect(task_grouped);
    try std.testing.expect(saw_err);

    // Expanding the full transcript (Ctrl+T) shows every call individually.
    transcript.show_tool_transcript = true;
    transcript.layout_epoch += 1;
    const expanded = (try layoutLines(arena_state.allocator(), gpa, &transcript, 80)).items;
    var sleep_rows: usize = 0;
    for (expanded) |line| if (std.mem.eql(u8, line.text2, "sleep 9")) {
        sleep_rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 5), sleep_rows);
}

fn questionTranscriptText(arena: std.mem.Allocator, blocks: []const RenderBlock, guest: bool) ![]const u8 {
    return transcriptText(arena, blocks, guest, false, 100);
}

fn transcriptText(arena: std.mem.Allocator, blocks: []const RenderBlock, guest: bool, expanded: bool, width: u16) ![]const u8 {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = blocks,
        .show_tool_transcript = expanded,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .guest = guest,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    const lines = try layoutLines(arena, gpa, &transcript, width);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items) |line| {
        try out.appendSlice(arena, try lineText(arena, line));
        try out.append(arena, '\n');
    }
    return out.items;
}

test "ask_user renders as the question, its options, and the answer on every backend" {
    // Case: a guest asked with context and choices; once answered the
    // transcript kept only "⚙ mcp__marlin__ask_user".
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = "{\"question\":\"Which way?\",\"options\":[\"Alpha\",\"Beta\"]}";
    const codex_args = "{\"type\":\"mcpToolCall\",\"tool\":\"ask_user\",\"arguments\":" ++ args ++ "}";
    const codex_answer = "{\"content\":[{\"type\":\"text\",\"text\":\"Beta\"}]}";
    const cases = [_]struct { name: []const u8, args: []const u8, answer: []const u8, guest: bool }{
        .{ .name = "mcp__marlin__ask_user", .args = args, .answer = "Beta", .guest = true },
        .{ .name = "MCP marlin/ask_user", .args = codex_args, .answer = codex_answer, .guest = true },
        .{ .name = "ask_user", .args = args, .answer = "Beta", .guest = false },
    };
    for (cases) |c| {
        const blocks = [_]RenderBlock{
            .{ .kind = .tool_call, .text = try arena.dupe(u8, "{}"), .label = try arena.dupe(u8, "grep") },
            .{ .kind = .tool_result, .text = try arena.dupe(u8, "one match"), .label = try arena.dupe(u8, "") },
            .{ .kind = .tool_call, .text = try arena.dupe(u8, c.args), .label = try arena.dupe(u8, c.name) },
            .{ .kind = .tool_result, .text = try arena.dupe(u8, c.answer), .label = try arena.dupe(u8, "") },
        };
        const text = try questionTranscriptText(arena, &blocks, c.guest);
        try std.testing.expect(std.mem.indexOf(u8, text, "  ? Which way?\n      1. Alpha\n    ✓ 2. Beta\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "ask_user") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "↳") == null);
    }

    // A typed answer shows in the user's words; a call that never returned
    // says so instead of printing Codex's `null` body.
    const typed = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, args), .label = try arena.dupe(u8, "mcp__marlin__ask_user") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "neither, try Gamma"), .label = try arena.dupe(u8, "") },
    };
    const typed_text = try questionTranscriptText(arena, &typed, true);
    try std.testing.expect(std.mem.indexOf(u8, typed_text, "      2. Beta\n  ↳ neither, try Gamma\n") != null);
    const failed = [_]RenderBlock{
        .{ .kind = .tool_call, .text = try arena.dupe(u8, codex_args), .label = try arena.dupe(u8, "MCP marlin/ask_user") },
        .{ .kind = .tool_result, .text = try arena.dupe(u8, "null"), .label = try arena.dupe(u8, ""), .status = .err },
    };
    const failed_text = try questionTranscriptText(arena, &failed, true);
    try std.testing.expect(std.mem.indexOf(u8, failed_text, "  ↳ no answer\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed_text, "null") == null);
}

// Case: Claude edits files with `python3 - <<'EOF'` scripts and reads them
// with `sed -n`; the transcript showed those as Bash. They show as what they
// do, with session-relative paths; a step that is not a file read or change
// keeps the call Bash.
test "Bash calls that only read or edit files show as Read, Write, or Edit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = "/Users/j/Work/marlin";
    const cases = [_]struct { args: []const u8, name: []const u8, arg: []const u8 }{
        .{ .args = "{\"command\":\"/bin/zsh -lc \\\"sed -n '1,20p' src/main.zig\\\"\"}", .name = "Read", .arg = "src/main.zig:1-20" },
        .{ .args = "{\"command\":\"cd /Users/j/Work/marlin && python3 - <<'EOF'\\np='src/web.zig'\\ns=open(p).read()\\nopen(p,'w').write(s)\\nEOF\"}", .name = "Edit", .arg = "src/web.zig" },
        .{ .args = "{\"command\":\"cat > notes.md <<'EOF'\\nhi\\nEOF\"}", .name = "Write", .arg = "notes.md" },
        // Mixed: still Bash, but each step says what it did.
        .{ .args = "{\"command\":\"sed -n 1,5p src/main.zig && zig build test\"}", .name = "Bash", .arg = "read src/main.zig:1-5 · zig build test" },
        .{ .args = "{\"command\":\"cd /Users/j/Work/marlin && sed -n 2370,2520p src/client/layout.zig | rg -v x; echo ---; head -40 /etc/hosts; zig build test 2>&1 | tail -3\"}", .name = "Bash", .arg = "read src/client/layout.zig:2370-2520 | rg -v x · read hosts:1-40 · zig build test 2>&1 | tail -3" },
        // No file steps: the command as typed.
        .{ .args = "{\"command\":\"zig build test && git status\"}", .name = "Bash", .arg = "zig build test && git status" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.name, layout.toolDisplayNameFor(arena, "Bash", case.args));
        try std.testing.expectEqualStrings(case.arg, (try toolDisplayArgDecoded(arena, "Bash", case.args, cwd)).?);
    }
    // Other tools are untouched.
    try std.testing.expectEqualStrings("Grep", layout.toolDisplayNameFor(arena, "grep", "{\"pattern\":\"x\"}"));
}

test "a message from another agent folds to one line; ctrl+t shows it whole" {
    // Case: cross-session messages filled the receiving session with full
    // prompt cards.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var message = RenderBlock{
        .kind = .user_msg,
        .text = try arena.dupe(u8, "1. I'm not changing gate or actuator now.\n2. Where the hold should live: in the ledger."),
        .label = try arena.dupe(u8, "phone/voice · 2e96c9d3"),
        .from_agent = true,
    };
    const folded = try questionTranscriptText(arena, &.{message}, true);
    try std.testing.expect(std.mem.indexOf(u8, folded, "← phone/voice · 2e96c9d3 · 1. I'm not changing gate or actuator now. · ctrl+t") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded, "in the ledger") == null);

    var expanded_lines: std.ArrayList(Line) = .empty;
    message.from_agent = true;
    const blocks = [_]RenderBlock{message};
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = true,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .guest = true,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    expanded_lines = try layoutLines(arena, gpa, &transcript, 100);
    var text: std.ArrayList(u8) = .empty;
    for (expanded_lines.items) |line| {
        try text.appendSlice(arena, try lineText(arena, line));
        try text.append(arena, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, text.items, "← from phone/voice · 2e96c9d3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "in the ledger") != null);
    // Never a prompt card: no filled rows.
    for (expanded_lines.items) |line| try std.testing.expect(line.fill_style == null);
}

test "Marlin's own tools say what they do and name the session or image, under every backend's name" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_][]const u8{ "wait_for_session", "mcp__marlin__wait_for_session", "mcp_marlin_wait_for_session", "MCP marlin/wait_for_session" }) |name|
        try std.testing.expectEqual(layout.MarlinTool.wait, layout.marlinTool(name).?);
    for ([_][]const u8{ "show_image", "mcp__marlin__show_image", "mcp_marlin_show_image", "MCP marlin/show_image" }) |name|
        try std.testing.expectEqual(layout.MarlinTool.show_image, layout.marlinTool(name).?);
    try std.testing.expect(layout.isAskUserTool("mcp_marlin_ask_user"));
    try std.testing.expect(layout.marlinTool("mcp__other__wait_for_session") == null);
    for ([_][]const u8{ "task", "mcp__marlin__task", "mcp_marlin_task", "MCP marlin/task" }) |name|
        try std.testing.expectEqualStrings("Task", layout.toolDisplayName(name));
    for ([_][]const u8{ "task_batch", "mcp__marlin__task_batch", "mcp_marlin_task_batch", "MCP marlin/task_batch" }) |name|
        try std.testing.expectEqualStrings("Tasks", layout.toolDisplayName(name));

    const session_handle = @import("../core/session_handle.zig");
    const jev = session_handle.full(42);
    const wait_args = try std.fmt.allocPrint(gpa, "{{\"handle\":\"{s}\"}}", .{jev[0..4]});
    defer gpa.free(wait_args);
    const message_args = try std.fmt.allocPrint(gpa, "{{\"handle\":\"{s}\",\"text\":\"Are you releasing?\\nDetails follow.\"}}", .{jev[0..8]});
    defer gpa.free(message_args);
    const codex_args = try std.fmt.allocPrint(gpa, "{{\"type\":\"mcpToolCall\",\"server\":\"marlin\",\"tool\":\"message_session\",\"status\":\"inProgress\",\"arguments\":{{\"handle\":\"{s}\",\"text\":\"Taking 072.\"}}}}", .{jev[0..8]});
    defer gpa.free(codex_args);
    const missing_args = try std.json.Stringify.valueAlloc(gpa, .{ .path = "missing.png" }, .{});
    defer gpa.free(missing_args);
    var shown_image = [_]layout.ImageRef{.{ .hash = @constCast("feedface") }};
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("go"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{}"), .label = @constCast("mcp__marlin__sessions") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("…"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = message_args, .label = @constCast("mcp__marlin__message_session") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("delivered"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"handle\":\"beef\"}"), .label = @constCast("read_session") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("…"), .label = @constCast("") },
        // Codex: the whole MCP item, as stored live, the arguments nested.
        .{ .kind = .tool_call, .turn_id = 1, .text = codex_args, .label = @constCast("MCP marlin/message_session") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("delivered"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast("{\"type\":\"mcpToolCall\",\"tool\":\"show_image\",\"arguments\":{\"path\":\"/tmp/robin-messages-preview.png\"}}"), .label = @constCast("MCP marlin/show_image") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("Shown to the user: robin-messages-preview.png"), .label = @constCast(""), .images = &shown_image },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("…"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = missing_args, .label = @constCast("MCP marlin/show_image") },
        .{ .kind = .tool_result, .turn_id = 1, .text = @constCast("clipped result"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .text = wait_args, .label = @constCast("mcp__marlin__wait_for_session") },
    };
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    const sessions = [_]layout.SessionRef{ .{ .sid = 42, .title = "jev" }, .{ .sid = 7, .title = "robin" } };
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .guest = true,
        .sessions = &sessions,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, gpa, &transcript, 120);
    var all: std.ArrayList(u8) = .empty;
    for (lines.items) |line| try all.print(arena, "{s}\n", .{try lineText(arena, line)});
    const text = all.items;
    const named = try std.fmt.allocPrint(arena, "jev · {s}", .{jev[0..8]});
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Listed sessions") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "→ Message to {s}: Are you releasing?\n", .{named})) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "→ Message to {s}: Taking 072.\n", .{named})) != null);
    // A shown image's row says so; the result's own words would repeat it.
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Showed robin-messages-preview.png\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Shown to the user") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Image unavailable · missing.png") != null);
    // A handle this client does not know stays as the agent typed it.
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Read session beef") != null);
    // Still waiting: present tense, the session by name.
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "Waiting on {s}", .{named})) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mcp__marlin__") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "MCP marlin/") == null);
}

fn sessionToolTranscriptText(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    blocks: []const RenderBlock,
    activity: []const proto.GuestActivity,
    sessions: []const layout.SessionRef,
) ![]const u8 {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .guest = true,
        .guest_activity = activity,
        .sessions = sessions,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    const lines = try layoutLines(arena, gpa, &transcript, 160);
    var all: std.ArrayList(u8) = .empty;
    for (lines.items) |line| try all.print(arena, "{s}\n", .{try lineText(arena, line)});
    return all.items;
}

test "a run of calls to one session tool says its sessions in one row" {
    // Case: Codex told five sessions about a release; the trail read
    // "Message to" five times, one row each.
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session_handle = @import("../core/session_handle.zig");
    const steward = session_handle.full(1);
    const postgres = session_handle.full(2);
    const sessions = [_]layout.SessionRef{ .{ .sid = 1, .title = "steward" }, .{ .sid = 2, .title = "postgres" } };
    const Codex = struct {
        fn call(a: std.mem.Allocator, id: []const u8, tool: []const u8, handle: []const u8, text: []const u8) !RenderBlock {
            return .{
                .kind = .tool_call,
                .turn_id = 1,
                .call_id = @constCast(id),
                .label = try std.fmt.allocPrint(a, "MCP marlin/{s}", .{tool}),
                .text = try std.fmt.allocPrint(a, "{{\"type\":\"mcpToolCall\",\"tool\":\"{s}\",\"arguments\":{{\"handle\":\"{s}\",\"text\":\"{s}\"}}}}", .{ tool, handle, text }),
            };
        }
        fn result(id: []const u8, status: block.ToolStatus) RenderBlock {
            return .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast(id), .text = @constCast("Delivered."), .label = @constCast(""), .status = status };
        }
    };
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("ship it"), .label = @constCast("") },
        // Four messages: one session twice, one this client does not know,
        // not all the same words.
        try Codex.call(arena, "m1", "message_session", steward[0..8], "Released."),
        Codex.result("m1", .ok),
        try Codex.call(arena, "m2", "message_session", postgres[0..8], "Released."),
        Codex.result("m2", .ok),
        try Codex.call(arena, "m3", "message_session", steward[0..8], "Released.\\nDetails."),
        Codex.result("m3", .ok),
        try Codex.call(arena, "m4", "message_session", "beef1234", "Your turn."),
        Codex.result("m4", .ok),
        .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast("b1"), .text = @constCast("{\"command\":\"git fetch origin\"}"), .label = @constCast("Bash") },
        .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast("b1"), .text = @constCast(""), .label = @constCast("") },
        // The same words to each: the run keeps them.
        try Codex.call(arena, "m5", "message_session", steward[0..8], "Done."),
        Codex.result("m5", .ok),
        try Codex.call(arena, "m6", "message_session", postgres[0..8], "Done."),
        Codex.result("m6", .ok),
        // A failed wait ends the run: its error stays under its own row.
        try Codex.call(arena, "w1", "wait_for_session", steward[0..8], ""),
        Codex.result("w1", .ok),
        try Codex.call(arena, "w2", "wait_for_session", postgres[0..8], ""),
        Codex.result("w2", .err),
        // Still running: present tense.
        try Codex.call(arena, "w3", "wait_for_session", steward[0..8], ""),
        Codex.result("w3", .ok),
        try Codex.call(arena, "w4", "wait_for_session", postgres[0..8], ""),
    };
    const text = try sessionToolTranscriptText(arena, gpa, &blocks, &.{}, &sessions);
    try std.testing.expect(std.mem.indexOf(u8, text, "→ Message to steward, postgres, beef1234\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Bash git fetch origin") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "→ Message to steward, postgres: Done.\n") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "Message to"));
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "⚙ Waited on steward · {s}\n", .{steward[0..8]})) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(arena, "⚙ Waited on postgres · {s}\n", .{postgres[0..8]})) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Waiting on steward, postgres\n") != null);
}

/// Each row that leads with a message arrow: its text, the leading arrow's
/// style, and the style of a "→" later in the row (a folded turn's reply).
const ArrowRow = struct { text: []const u8, style: vaxis.Style, reply: ?vaxis.Style = null };

fn messageArrowRows(arena: std.mem.Allocator, gpa: std.mem.Allocator, blocks: []const RenderBlock, sessions: []const layout.SessionRef, expanded: bool) ![]const ArrowRow {
    return (try arrowLayout(arena, gpa, blocks, sessions, expanded, .idle)).rows;
}

const ArrowLayout = struct { rows: []const ArrowRow, text: []const u8 };

fn arrowLayout(arena: std.mem.Allocator, gpa: std.mem.Allocator, blocks: []const RenderBlock, sessions: []const layout.SessionRef, expanded: bool, state: proto.SessionState) !ArrowLayout {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = blocks,
        .show_tool_transcript = expanded,
        .state = state,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .guest = true,
        .sessions = sessions,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };
    const lines = try layoutLines(arena, gpa, &transcript, 120);
    var rows: std.ArrayList(ArrowRow) = .empty;
    var all: std.ArrayList(u8) = .empty;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        try all.appendSlice(arena, text);
        try all.append(arena, '\n');
        const arrow = inline for ([_][]const u8{ layout.message_in_glyph, layout.message_out_glyph }) |glyph| {
            if (std.mem.startsWith(u8, text, "  " ++ glyph)) break glyph;
        } else continue;
        // Each span covers an arrow and nothing else: the leading one, and
        // on a folded turn the one before whom it messaged.
        try std.testing.expect(line.syntax.len == 1 or line.syntax.len == 2);
        try std.testing.expectEqualStrings(arrow, text[line.syntax[0].start..line.syntax[0].end]);
        var row: ArrowRow = .{ .text = text, .style = line.syntax[0].style };
        if (line.syntax.len == 2) {
            try std.testing.expectEqualStrings(layout.message_out_glyph, text[line.syntax[1].start..line.syntax[1].end]);
            row.reply = line.syntax[1].style;
        }
        try rows.append(arena, row);
    }
    return .{ .rows = rows.items, .text = all.items };
}

test "messages between sessions lead with an arrow in their direction's colour" {
    // Case: with sessions messaging each other a lot, a message sent or
    // received was lost among the tool rows around it.
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session_handle = @import("../core/session_handle.zig");
    const steward = session_handle.full(1);
    const sessions = [_]layout.SessionRef{.{ .sid = 1, .title = "steward" }};
    const call = try std.fmt.allocPrint(arena, "{{\"handle\":\"{s}\",\"text\":\"Taking 072.\"}}", .{steward[0..8]});
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("Are you releasing?"), .label = @constCast("steward · 00000001"), .from_agent = true },
        .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast("m1"), .label = @constCast("mcp__marlin__message_session"), .text = call },
        .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast("m1"), .text = @constCast("Delivered."), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast("w1"), .label = @constCast("mcp__marlin__wait_for_session"), .text = call },
        .{ .kind = .tool_result, .turn_id = 1, .call_id = @constCast("w1"), .text = @constCast("idle"), .label = @constCast("") },
    };
    const rows = try messageArrowRows(arena, gpa, &blocks, &sessions, true);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(std.mem.startsWith(u8, rows[0].text, "  ← "));
    try std.testing.expect(std.meta.eql(rows[0].style, Palette.message_in));
    try std.testing.expect(std.mem.startsWith(u8, rows[1].text, "  → Message to steward"));
    try std.testing.expect(std.meta.eql(rows[1].style, Palette.message_out));
    // Folded, the turn is one row with both arrows.
    const folded = try messageArrowRows(arena, gpa, &blocks, &sessions, false);
    try std.testing.expectEqual(@as(usize, 1), folded.len);
    try std.testing.expect(std.meta.eql(folded[0].style, Palette.message_in));
    try std.testing.expect(std.meta.eql(folded[0].reply.?, Palette.message_out));
    // Other session tools keep the tool glyph.
    const text = (try arrowLayout(arena, gpa, &blocks, &sessions, true, .idle)).text;
    try std.testing.expect(std.mem.indexOf(u8, text, "⚙ Waited on steward") != null);
}

test "a turn another session started folds to one row until ctrl+t" {
    // Case: back after a while, the user's own scrollback was buried under
    // sessions answering each other: the message, the thinking, the work,
    // and the full reply.
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session_handle = @import("../core/session_handle.zig");
    const steward = session_handle.full(1);
    const sessions = [_]layout.SessionRef{ .{ .sid = 1, .title = "steward" }, .{ .sid = 2, .title = "postgres" } };
    const to_steward = try std.fmt.allocPrint(arena, "{{\"handle\":\"{s}\",\"text\":\"Taking 072.\"}}", .{steward[0..8]});
    const to_postgres = try std.fmt.allocPrint(arena, "{{\"handle\":\"{s}\",\"text\":\"FYI\"}}", .{session_handle.full(2)[0..8]});
    const turn = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("Fix the build"), .label = @constCast("") },
        .{ .kind = .assistant_msg, .turn_id = 1, .text = @constCast("Fixed the build."), .label = @constCast("") },
        .{ .kind = .user_msg, .turn_id = 2, .text = @constCast("Are you releasing?\nSecond line"), .label = @constCast("steward · 00000001"), .from_agent = true },
        .{ .kind = .reasoning, .turn_id = 2, .text = @constCast("Thinking about the release"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 2, .call_id = @constCast("m1"), .label = @constCast("mcp__marlin__message_session"), .text = to_steward },
        .{ .kind = .tool_result, .turn_id = 2, .call_id = @constCast("m1"), .text = @constCast("Delivered."), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 2, .call_id = @constCast("m2"), .label = @constCast("mcp__marlin__message_session"), .text = to_postgres },
        .{ .kind = .tool_result, .turn_id = 2, .call_id = @constCast("m2"), .text = @constCast("Delivered."), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 2, .call_id = @constCast("m3"), .label = @constCast("mcp__marlin__message_session"), .text = to_steward },
        .{ .kind = .tool_result, .turn_id = 2, .call_id = @constCast("m3"), .text = @constCast("Delivered."), .label = @constCast("") },
        .{ .kind = .assistant_msg, .turn_id = 2, .text = @constCast("A long reply to steward that the user does not need."), .label = @constCast("") },
    };
    const folded = try arrowLayout(arena, gpa, &turn, &sessions, false, .idle);
    try std.testing.expectEqual(@as(usize, 1), folded.rows.len);
    try std.testing.expectEqualStrings("  ← steward · 00000001 · Are you releasing? · → steward, postgres · ctrl+t", folded.rows[0].text);
    // The user's own turn stays; the other session's is only that row.
    try std.testing.expect(std.mem.indexOf(u8, folded.text, "Fixed the build.") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded.text, "A long reply") == null);
    try std.testing.expect(std.mem.indexOf(u8, folded.text, "Delivered") == null);
    // ctrl+t shows all of it.
    const expanded = try arrowLayout(arena, gpa, &turn, &sessions, true, .idle);
    try std.testing.expect(std.mem.indexOf(u8, expanded.text, "A long reply") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded.text, "Second line") != null);

    // Still running, the row says so.
    const live = try arrowLayout(arena, gpa, turn[0..6], &sessions, false, .running);
    try std.testing.expectEqual(@as(usize, 1), live.rows.len);
    try std.testing.expectEqualStrings("  ← steward · 00000001 · Are you releasing? · → steward · working · ctrl+t", live.rows[0].text);

    // When the user spoke into that turn, nothing of it hides.
    var steered = turn;
    steered[5] = .{ .kind = .steer, .turn_id = 2, .text = @constCast("Don't release yet"), .label = @constCast("") };
    const open = try arrowLayout(arena, gpa, &steered, &sessions, false, .idle);
    try std.testing.expect(std.mem.indexOf(u8, open.text, "Don't release yet") != null);
    try std.testing.expect(std.mem.indexOf(u8, open.text, "A long reply") != null);
}

test "a guest's live session tool says what it does and which session, not its MCP name" {
    // Case: "• mcp__marlin__wait_for_session · 1m" while Claude Code waited
    // on another session.
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session_handle = @import("../core/session_handle.zig");
    const chat = session_handle.full(5);
    const sessions = [_]layout.SessionRef{.{ .sid = 5, .title = "chat" }};
    const args = try std.fmt.allocPrint(arena, "{{\"handle\":\"{s}\"}}", .{chat[0..8]});
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("ask chat"), .label = @constCast("") },
        .{ .kind = .tool_call, .turn_id = 1, .call_id = @constCast("toolu_1"), .text = args, .label = @constCast("mcp__marlin__wait_for_session") },
    };
    const activity = [_]proto.GuestActivity{.{ .id = "toolu_1", .kind = .tool, .name = "mcp__marlin__wait_for_session" }};
    const text = try sessionToolTranscriptText(arena, gpa, &blocks, &activity, &sessions);
    const said = try std.fmt.allocPrint(arena, "• Waiting on chat · {s} · ", .{chat[0..8]});
    try std.testing.expect(std.mem.indexOf(u8, text, said) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mcp__marlin__") == null);

    // Without the call's block (marlin top, a subagent's call), the
    // activity's own detail names the session: Codex's arguments as JSON,
    // Claude Code's bare handle. Any other detail is not a handle.
    const named = try std.fmt.allocPrint(arena, "Waiting on chat · {s}", .{chat[0..8]});
    const codex_detail = try std.fmt.allocPrint(arena, "{{\"handle\":\"{s}\"}}", .{chat[0..8]});
    for ([_]proto.GuestActivity{
        .{ .id = "x", .kind = .tool, .name = "MCP marlin/wait_for_session", .detail = codex_detail },
        .{ .id = "x", .kind = .tool, .name = "mcp__marlin__wait_for_session", .detail = chat[0..8] },
    }) |item|
        try std.testing.expectEqualStrings(named, (try layout.marlinActivityLabel(arena, item, &.{}, &sessions)).?);
    try std.testing.expectEqualStrings("Waiting on", (try layout.marlinActivityLabel(arena, .{ .id = "x", .kind = .tool, .name = "mcp__marlin__wait_for_session", .detail = "wait for it" }, &.{}, &sessions)).?);
    try std.testing.expect(try layout.marlinActivityLabel(arena, .{ .id = "x", .kind = .tool, .name = "Bash", .detail = "ls" }, &.{}, &sessions) == null);
}

test "recap notes render inline Markdown instead of raw backticks" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("hi"), .label = @constCast("") },
        .{
            .kind = .system_note,
            .turn_id = 1,
            .label = @constCast("Recap"),
            .text = @constCast("Exposed MCP `task` and `task_batch` for `/review`."),
        },
    };
    const text = try sessionToolTranscriptText(arena, gpa, &blocks, &.{}, &.{});
    try std.testing.expect(std.mem.indexOf(u8, text, "Exposed MCP task and task_batch for /review.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "`task`") == null);
}

test "layoutView matches materialized lines and copyRange across all segments" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);

    const blocks = [_]RenderBlock{
        .{ .kind = .user_msg, .turn_id = 1, .text = @constCast("first question"), .label = @constCast("") },
        .{ .kind = .assistant_msg, .turn_id = 1, .text = @constCast("first answer with [approval handler](src/daemon/guest/codex_turn.zig#L987)"), .label = @constCast("") },
        .{ .kind = .user_msg, .turn_id = 2, .text = @constCast("second question"), .label = @constCast("") },
    };
    const extra = [_]Line{
        .{ .text = "$ echo hi", .style = .{} },
        .{ .text = "hi", .style = .{} },
    };
    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = &blocks,
        .show_tool_transcript = false,
        .state = .running,
        .layout_epoch = 0,
        .cwd = "/work/my project",
        .delta = "streaming [here](src/daemon/guest/codex_turn.zig#L325)\n",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = .{ .tool = "bash", .arg = "ls" },
        .extra_lines = &extra,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const view = try layout.layoutView(arena, gpa, &transcript, 80);
    const materialized = try view.toArrayList(arena);
    try std.testing.expectEqual(materialized.items.len, view.len());
    try std.testing.expect(view.count >= 4);
    var links: std.ArrayList([]const u8) = .empty;
    for (materialized.items) |row| {
        for (row.links) |link| try links.append(arena, link.uri);
    }
    try std.testing.expectEqual(@as(usize, 2), links.items.len);
    try std.testing.expectEqualStrings("file:///work/my%20project/src/daemon/guest/codex_turn.zig#L987", links.items[0]);
    try std.testing.expectEqualStrings("file:///work/my%20project/src/daemon/guest/codex_turn.zig#L325", links.items[1]);
    for (materialized.items, 0..) |expected, idx| {
        const got = view.at(idx);
        try std.testing.expectEqualStrings(expected.text, got.text);
        try std.testing.expectEqualStrings(expected.text2, got.text2);
        try std.testing.expectEqualStrings(expected.text3, got.text3);
        try std.testing.expectEqual(expected.links.len, got.links.len);
    }

    // copyRange across multiple segments matches the corresponding subslice.
    const mid_start = @min(2, view.len() -| 1);
    const mid_end = view.len() -| 1;
    const ranged = try view.copyRange(arena, mid_start, mid_end);
    try std.testing.expectEqual(mid_end - mid_start, ranged.len);
    for (ranged, mid_start..) |got, idx| {
        try std.testing.expectEqualStrings(materialized.items[idx].text, got.text);
        try std.testing.expectEqualStrings(materialized.items[idx].text2, got.text2);
    }
}

test "layoutView warm frame allocates zero bytes for cached transcript" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var cache = LayoutCache{};
    defer cache.reset(gpa);
    var tail = TailLayoutCache{};
    defer tail.reset(gpa);
    var stream = StreamLayoutCache{};
    defer stream.reset(gpa);

    const turns: usize = 300;
    const blocks = try gpa.alloc(RenderBlock, turns * 2);
    defer gpa.free(blocks);
    for (0..turns) |i| {
        const tid: u64 = i + 1;
        blocks[i * 2] = .{ .kind = .user_msg, .turn_id = tid, .text = @constCast("prompt line"), .label = @constCast("") };
        blocks[i * 2 + 1] = .{ .kind = .assistant_msg, .turn_id = tid, .text = @constCast("reply line with https://marlin.wtf"), .label = @constCast("") };
    }

    var transcript = Transcript{
        .io = threaded.io(),
        .blocks = blocks,
        .show_tool_transcript = false,
        .state = .idle,
        .layout_epoch = 0,
        .delta = "",
        .reasoning_delta = "",
        .spinner_frame = 0,
        .turn_started_ms = 0,
        .call_started_ms = 0,
        .stream_bytes = 0,
        .stream_quiet_ms = 0,
        .stream_status_at_ms = 0,
        .approval = null,
        .layout_cache = &cache,
        .tail_layout_cache = &tail,
        .stream_layout_cache = &stream,
    };

    // First call warms the persistent caches.
    var warmup = std.heap.ArenaAllocator.init(gpa);
    defer warmup.deinit();
    const first = try layout.layoutView(warmup.allocator(), gpa, &transcript, 80);
    try std.testing.expect(first.len() > 1000);

    // Second idle call must not allocate from the frame arena at all.
    const second = try layout.layoutView(std.testing.failing_allocator, gpa, &transcript, 80);
    try std.testing.expectEqual(first.len(), second.len());
    try std.testing.expectEqualStrings(first.at(0).text, second.at(0).text);
    try std.testing.expectEqualStrings(first.at(first.len() - 1).text, second.at(second.len() - 1).text);
}

test "Antigravity input-wrapped MCP tool calls render question, options, session targets, and task prompts" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. ask_user wrapped in {"title":"Run mcp_marlin_ask_user","input":{...}}.
    const ask_args =
        \\{"title":"Run mcp_marlin_ask_user","input":{"question":"How should we prune the worktrees?","options":["Delete A + remove B worktree dirs (Recommended)","Keep everything"],"toolSummary":"Ask pruning choice"}}
    ;
    const parsed_q = layout.questionArgs(arena, ask_args);
    try std.testing.expectEqualStrings("How should we prune the worktrees?", parsed_q.question);
    try std.testing.expectEqual(@as(usize, 2), parsed_q.options.len);
    try std.testing.expectEqualStrings("Delete A + remove B worktree dirs (Recommended)", parsed_q.options[0]);

    var q_lines: std.ArrayList(Line) = .empty;
    try layout.appendQuestionRecord(
        arena,
        &q_lines,
        .{ .kind = .tool_call, .turn_id = 1, .text = @constCast(ask_args), .label = @constCast("mcp_marlin_ask_user") },
        .{ .kind = .tool_result, .turn_id = 1, .status = .ok, .text = @constCast("Delete A + remove B worktree dirs (Recommended)"), .label = @constCast("") },
        100,
    );
    var rendered: std.ArrayList(u8) = .empty;
    for (q_lines.items) |line| try rendered.print(arena, "{s}\n", .{try lineText(arena, line)});
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "? How should we prune the worktrees?") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "✓ 1. Delete A + remove B worktree dirs (Recommended)") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "  2. Keep everything") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "(question)") == null);

    // 2. Session tools wrapped in {"title":"Run mcp_marlin_...","input":{...}}.
    const session_handle = @import("../core/session_handle.zig");
    const jev = session_handle.full(42);
    const sessions = [_]layout.SessionRef{.{ .sid = 42, .title = "jev" }};
    const agy_read = try std.fmt.allocPrint(
        arena,
        "{{\"title\":\"Run mcp_marlin_read_session\",\"input\":{{\"handle\":\"{s}\",\"last\":8}}}}",
        .{jev[0..8]},
    );
    const read_line = (try layout.marlinToolLine(arena, "mcp_marlin_read_session", agy_read, &sessions, true)).?;
    try std.testing.expectEqualStrings("Read session", read_line.verb);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "jev · {s}", .{jev[0..8]}), read_line.target);

    const agy_msg = try std.fmt.allocPrint(
        arena,
        "{{\"title\":\"Run mcp_marlin_message_session\",\"input\":{{\"handle\":\"{s}\",\"text\":\"Status check\\nMore detail\"}}}}",
        .{jev[0..8]},
    );
    const msg_line = (try layout.marlinToolLine(arena, "mcp_marlin_message_session", agy_msg, &sessions, true)).?;
    try std.testing.expectEqualStrings("Message to", msg_line.verb);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "jev · {s}", .{jev[0..8]}), msg_line.target);
    try std.testing.expectEqualStrings("Status check", msg_line.note);

    const agy_img =
        \\{"title":"Run mcp_marlin_show_image","input":{"path":"/tmp/chart.png"}}
    ;
    const img_line = (try layout.marlinToolLine(arena, "mcp_marlin_show_image", agy_img, &sessions, true)).?;
    try std.testing.expectEqualStrings("Showed", img_line.verb);
    try std.testing.expectEqualStrings("chart.png", img_line.target);

    // 3. Generic toolDisplayArgDecoded falls back to nested input (e.g. mcp_marlin_task prompt).
    const agy_task =
        \\{"title":"Run mcp_marlin_task","input":{"prompt":"Inspect the test failure","toolSummary":"Check failure"}}
    ;
    try std.testing.expectEqualStrings(
        "Inspect the test failure",
        (try toolDisplayArgDecoded(arena, "mcp_marlin_task", agy_task, "/repo")).?,
    );
}

test "profile show wraps the entire profile beyond the ordinary system note limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try std.mem.concat(a, u8, &.{ "# Handwritten preferences\n\n", &@as([600]u8, @splat('x')), "\n\n# Learned preferences\n\n- Use muted blue." });
    const rendered = try questionTranscriptText(a, &.{.{ .kind = .system_note, .turn_id = 1, .label = @constCast("profile"), .text = body }}, true);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Handwritten preferences") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Use muted blue.") != null);
}

test "guest activity shows the operation after quoted shell setup and expands the original" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const prefix =
        \\/bin/zsh -lc 'cd ~/Work/checkout; export GOPROXY=off PATH="$PWD/bin:$HOME/bin:$PATH";
    ;
    const cases = [_]struct { cmd: []const u8, preview: []const u8 }{
        .{
            .cmd = "/bin/zsh -lc 'cd ~/Work/checkout || exit 1; export GOPROXY=off CGO_ENABLED=0 PATH=$PWD/bin:$HOME/bin:$PATH; sed -n '\"'707,984p' src/read.go\"",
            .preview = "Read src/read.go:707-984",
        },
        .{ .cmd = prefix ++ " sed -n " ++ "'\"'590,629p' src/service.go\"", .preview = "Read src/service.go:590-629" },
        .{ .cmd = prefix ++ " rg -n " ++ "'\"'graph|navigation' src\"", .preview = "Search graph|navigation" },
        .{ .cmd = prefix ++ " set -e\ngit -c credential.helper= -c \"credential.helper=!helper auth\" fetch origin main\ngit merge --ff-only origin/main'", .preview = "Bash git fetch origin main" },
        .{ .cmd = prefix ++ " set -e\ngit merge --ff-only origin/main\nif go test ./...; then exit 1; fi'", .preview = "Bash git merge --ff-only origin/main" },
        .{ .cmd = prefix ++ " go test ./...'", .preview = "Bash go test ./..." },
        .{ .cmd = prefix ++ " /opt/bin/ssh -o BatchMode=yes -p 22 user@host " ++ "'\"'cd /app; psql -X -c \\\"SELECT id FROM drafts\\\"'\"", .preview = "SSH user@host · psql" },
    };
    for (cases) |case| {
        const blocks = [_]RenderBlock{.{ .kind = .tool_call, .text = try std.json.Stringify.valueAlloc(arena, .{ .command = case.cmd }, .{}), .label = try arena.dupe(u8, "Bash") }};
        const compact = try transcriptText(arena, &blocks, true, false, 44);
        try std.testing.expect(std.mem.indexOf(u8, compact, case.preview) != null);
        try std.testing.expect(std.mem.indexOf(u8, compact, "GOPROXY") == null);
        const expanded = try transcriptText(arena, &blocks, true, true, 44);
        try std.testing.expect(std.mem.indexOf(u8, expanded, "/bin/zsh -lc") != null);
        try std.testing.expect(std.mem.indexOf(u8, expanded, "GOPROXY") != null);
    }
}

test "compact rows distinguish different setup and preserve shell fallbacks" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var blocks: [2]RenderBlock = undefined;
    for ([_][]const u8{ "cd /work/a && go test ./...", "cd /work/b && go test ./..." }, &blocks) |command, *call| {
        call.* = .{
            .kind = .tool_call,
            .text = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{}),
            .label = try arena.dupe(u8, "Bash"),
        };
    }
    const compact = try transcriptText(arena, &blocks, true, false, 80);
    try std.testing.expectEqual(2, std.mem.count(u8, compact, "go test ./..."));
    try std.testing.expect(std.mem.indexOf(u8, compact, "×2") == null);

    const cases = [_]struct { cmd: []const u8, preview: []const u8 }{
        .{ .cmd = "bash -c 'cat a' 'positional'", .preview = "bash -c 'cat a' 'positional'" },
        .{ .cmd = "cd /work || exit 1", .preview = "cd /work || exit 1" },
        .{ .cmd = "export A=$(make prepare); go test", .preview = "export A=$(make prepare); go test" },
        .{ .cmd = "export ONLY=one", .preview = "export ONLY=one" },
        .{ .cmd = "set -e\ngit -c key=value fetch origin main\ngit merge --ff-only origin/main", .preview = "git fetch origin main · git merge --ff-only origin/main" },
        .{ .cmd = "git -c alias.deploy=foo", .preview = "git -c alias.deploy=foo" },
        .{ .cmd = "git -c a.b=$(make prepare) fetch", .preview = "git -c a.b=$(make prepare) fetch" },
        .{ .cmd = "git -C /another status", .preview = "git -C /another status" },
        .{ .cmd = "set -eu; cat a; (make check && go vet ./...)", .preview = "read a · (make check && go vet ./...)" },
        .{ .cmd = "A=b B=c make check", .preview = "make check" },
        .{ .cmd = "ssh -i key -oBatchMode=yes host 'cd /project && git status'", .preview = "host · git status" },
        .{ .cmd = "cat a; ssh host 'psql -c \"DELETE FROM drafts\"'; git status", .preview = "SSH host · psql … DELETE … FROM drafts … · read a · git status" },
        .{ .cmd = "ssh -p 123 host 'psql -c \"SELECT id FROM drafts\"'", .preview = "host · psql … SELECT … FROM drafts …" },
    };
    for (cases) |case| {
        const args = try std.json.Stringify.valueAlloc(arena, .{ .command = case.cmd }, .{});
        try std.testing.expectEqualStrings(case.preview, (try toolDisplayArgDecoded(arena, "Bash", args, "")).?);
    }
}

test "SSH previews show shell input after setup and keep non-shell input out" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const command =
        \\ssh -o BatchMode=yes user@host 'bash -se' <<'REMOTE'
        \\export PATH=/bin:$PATH XDG_RUNTIME_DIR="/run/user/$(id -u)"
        \\cd ~/checkout
        \\dir="$HOME/current"
        \\query() {
        \\    psql -c 'SELECT id FROM unrelated'
        \\}
        \\# Check service
        \\set -o pipefail; systemctl --user show example.service -p ActiveState
        \\git status --short
        \\REMOTE
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
    const blocks = [_]RenderBlock{.{ .kind = .tool_call, .text = args, .label = try arena.dupe(u8, "Bash") }};
    const compact = try transcriptText(arena, &blocks, true, false, 80);
    try std.testing.expect(std.mem.indexOf(u8, compact, "SSH user@host · systemctl --user show example.service") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "unrelated") == null);
    const expanded = try transcriptText(arena, &blocks, true, true, 80);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "'bash -se' <<'REMOTE'") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "git status --short") != null);
    const cases = [_]struct { cmd: []const u8, preview: []const u8 }{
        .{ .cmd = "ssh host 'set -euo pipefail; cd work && make check'", .preview = "host · make check" },
        .{ .cmd = "ssh host sh <<EOF\nset -- args\necho ok\nEOF", .preview = "host · set -- args · echo ok" },
        .{ .cmd = "ssh host /bin/sh -s <<EOF\nset -eu\nmake check\nEOF", .preview = "host · make check" },
        .{ .cmd = "ssh host <<'EOF'\ncd work && git status\nEOF", .preview = "host · git status" },
        .{ .cmd = "ssh host sh <<EOF\ncd missing || recover\nEOF", .preview = "host · cd missing || recover" },
        .{ .cmd = "ssh host sh <<EOF\ncat <<DATA\nnot a command\nDATA\nEOF", .preview = "host · cat <<DATA …" },
        .{ .cmd = "ssh -n host bash -se <<EOF\nunrelated input\nEOF", .preview = "host · bash -se" },
        .{ .cmd = "ssh host cat <<EOF\nunrelated input\nEOF", .preview = "host · cat" },
        .{ .cmd = "ssh host bash -c 'cat' <<EOF\nunrelated input\nEOF", .preview = "host · bash -c cat" },
        .{ .cmd = "ssh host bash run.sh <<EOF\nunrelated input\nEOF", .preview = "host · bash run.sh" },
        .{ .cmd = "ssh host bash -se", .preview = "host · bash -se" },
    };
    for (cases) |case| {
        const input = try std.json.Stringify.valueAlloc(arena, .{ .command = case.cmd }, .{});
        try std.testing.expectEqualStrings(case.preview, (try toolDisplayArgDecoded(arena, "Bash", input, "")).?);
    }
}
