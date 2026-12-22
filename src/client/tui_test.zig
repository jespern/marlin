//! Unit tests for tui.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in tui.zig.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const vaxis = @import("vaxis");
const proto = @import("../core/proto.zig");
const block = @import("../core/block.zig");
const config = @import("../core/config.zig");
const session_handle = @import("../core/session_handle.zig");
const attach = @import("attach.zig");
const voice = @import("../core/voice.zig");
const Editor = @import("editor.zig");
const effects = @import("effects.zig");
const media = @import("media.zig");
const render = @import("render.zig");
const top_view = @import("top.zig");
const markdown = @import("markdown.zig");
const terminal_osc = @import("terminal_osc.zig");
const layout_mod = @import("layout.zig");
const commands = @import("commands.zig");
const keys = @import("keys.zig");
const setup_mod = @import("setup.zig");
const search_mod = @import("search.zig");
const temp_dir = @import("../testing/temp_dir.zig");
const LayoutCache = layout_mod.LayoutCache;
const TailLayoutCache = layout_mod.TailLayoutCache;
const StreamLayoutCache = layout_mod.StreamLayoutCache;
const RenderBlock = layout_mod.RenderBlock;
const allocDurableRenderBlock = layout_mod.allocDurableRenderBlock;
const layoutBlockRange = layout_mod.layoutBlockRange;
const wrapPromptCard = layout_mod.wrapPromptCard;
const wrapReasoningCard = layout_mod.wrapReasoningCard;
const ExpandPair = layout_mod.ExpandPair;
const scanToolBatch = layout_mod.scanToolBatch;
const Transcript = layout_mod.Transcript;
const InflightCall = layout_mod.InflightCall;
const currentInflightCall = layout_mod.currentInflightCall;
const toolDisplayArg = layout_mod.toolDisplayArg;
const toolDisplayName = layout_mod.toolDisplayName;
const DiffLineNumbers = layout_mod.DiffLineNumbers;
const appendDiffLine = layout_mod.appendDiffLine;
const Palette = render.Palette;
const Line = render.Line;
const nextCpEndFor = render.nextCpEndFor;
const nextWordCol = render.nextWordCol;
const prevWordCol = render.prevWordCol;
const isLegacyRehydration = render.isLegacyRehydration;
const rehydrationLabel = render.rehydrationLabel;
const isCompactionStatusNote = render.isCompactionStatusNote;
const nowWallMs = render.nowWallMs;
const lineWidth = render.lineWidth;
const lineText = render.lineText;
const SyntaxLanguage = render.SyntaxLanguage;
const diffLanguage = render.diffLanguage;
const shellCommandSpans = render.shellCommandSpans;
const gitLogSpans = render.gitLogSpans;
const urlEnd = render.urlEnd;
const findLinkSpans = render.findLinkSpans;
const syntaxForBytes = render.syntaxForBytes;
const applyLineSyntax = render.applyLineSyntax;
const applyLineLinks = render.applyLineLinks;
const SelectionPoint = render.SelectionPoint;
const Selection = render.Selection;
const selectedText = render.selectedText;
const wrapPrefixed = render.wrapPrefixed;
const displayWidth = render.displayWidth;
const hardCellBreak = render.hardCellBreak;
const utf8Floor = render.utf8Floor;
const spaces = render.spaces;
const spinner_frames = render.spinner_frames;

const tui = @import("tui.zig");
const repeat = @import("../testing/repeat.zig").repeat;
const App = tui.App;
const EditCommand = tui.EditCommand;
const Mode = tui.Mode;
const OwnedCouncil = tui.OwnedCouncil;
const PickerKind = tui.PickerKind;
const PlanItemOwned = tui.PlanItemOwned;
const PlanProposalAction = tui.PlanProposalAction;
const RebuildScope = tui.RebuildScope;
const SetupPrompt = tui.SetupPrompt;
const TabActivity = tui.TabActivity;
const TabMouseAction = tui.TabMouseAction;
const TransportVerdicts = tui.TransportVerdicts;
const history_window_blocks = tui.history_window_blocks;
const buildReviewPrompt = tui.buildReviewPrompt;
const commandQuery = tui.commandQuery;
const commandSuggestions = tui.commandSuggestions;
const completeSuggestion = tui.completeSuggestion;
const council_done_item = tui.council_done_item;
const dispatchEvent = tui.dispatchEvent;
const draw = tui.draw;
const drawUiAnimation = tui.drawUiAnimation;
const editCommand = tui.editCommand;
const formatModelPricing = tui.formatModelPricing;
const formatPlanDuration = tui.formatPlanDuration;
const handleKey = tui.handleKey;
const handleMouse = tui.handleMouse;
const linkAtMouse = tui.linkAtMouse;
const hasUnfinishedPlan = tui.hasUnfinishedPlan;
const inputPanelHeight = tui.inputPanelHeight;
const isArchiveCurrentKey = tui.isArchiveCurrentKey;
const isArchivePickerKey = tui.isArchivePickerKey;
const isCommandInput = tui.isCommandInput;
const isEnterKey = tui.isEnterKey;
const isNewSessionKey = tui.isNewSessionKey;
const isNewlineKey = tui.isNewlineKey;
const isNextInputRowKey = tui.isNextInputRowKey;
const isPlanToggleKey = tui.isPlanToggleKey;
const isPreviousInputRowKey = tui.isPreviousInputRowKey;
const layoutLines = tui.layoutLines;
const layoutTabBar = tui.layoutTabBar;
const nextRootTabSid = tui.nextRootTabSid;
const optionTabNavigationDirection = tui.optionTabNavigationDirection;
const optionArrowSwitchesTabs = tui.optionArrowSwitchesTabs;
const parseOtelCommand = tui.parseOtelCommand;
const pickerModelLine = tui.pickerModelLine;
const planDisplayRange = tui.planDisplayRange;
const planItemTimeMs = tui.planItemTimeMs;
const planMarker = tui.planMarker;
const planProposalAction = tui.planProposalAction;
const planRule = tui.planRule;
const planSurfaceLayout = tui.planSurfaceLayout;
const planTableWidths = tui.planTableWidths;
const reconcilePendingEcho = tui.reconcilePendingEcho;
const rootTabSidAtIndex = tui.rootTabSidAtIndex;
const run = tui.run;
const setup_provider_items = tui.setup_provider_items;
const shortcut_help_rows = tui.shortcut_help_rows;
const statusContext = tui.statusContext;
const statusGuestProcess = tui.statusGuestProcess;
const statusCwd = tui.statusCwd;
const statusModel = tui.statusModel;
const tabMouseAction = tui.tabMouseAction;
const tabNavigationDirection = tui.tabNavigationDirection;
const terminalTitle = tui.terminalTitle;
const terminalProgress = tui.terminalProgress;
const transient_animation_frames = tui.transient_animation_frames;
const validCatalogRate = tui.validCatalogRate;

test {
    std.testing.refAllDecls(tui);
}

test "terminal title follows focused project and running spinner" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("marlin", terminalTitle(&buf, "", .idle, 0));
    try std.testing.expectEqualStrings("marlin", terminalTitle(&buf, "/", .idle, 0));
    try std.testing.expectEqualStrings("alpha", terminalTitle(&buf, "/work/alpha", .idle, 0));
    try std.testing.expectEqualStrings("alpha", terminalTitle(&buf, "/work/alpha/", .awaiting_approval, 4));

    const running = terminalTitle(&buf, "/work/beta", .running, 3);
    try std.testing.expectEqualStrings(spinner_frames[3] ++ " beta", running);
    try std.testing.expectEqualStrings(
        spinner_frames[4] ++ " beta",
        terminalTitle(&buf, "/work/beta", .running, 4),
    );
}

test "terminal progress reflects active work and approvals" {
    const gpa = std.testing.allocator;
    var app = App{
        .gpa = gpa,
        .io = undefined,
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();

    try std.testing.expectEqual(terminal_osc.Progress.hidden, terminalProgress(&app));
    app.view.state = .running;
    try std.testing.expectEqual(terminal_osc.Progress.indeterminate, terminalProgress(&app));
    app.view.state = .awaiting_approval;
    try std.testing.expectEqual(terminal_osc.Progress.warning, terminalProgress(&app));
}

test "command input: / and ! lead, a leading space sends verbatim" {
    try std.testing.expect(isCommandInput("/model x"));
    try std.testing.expect(isCommandInput("!ls -la"));
    try std.testing.expect(isCommandInput("!"));
    try std.testing.expect(!isCommandInput(" /usr/local/lib/foo.so is missing"));
    try std.testing.expect(!isCommandInput("\t!important"));
    try std.testing.expect(!isCommandInput("plain prose"));
    try std.testing.expect(!isCommandInput(""));
}

test "normal-mode reflexes: Esc cancels pending state, `!cmd` glues, counts do not leak, q detaches" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;

    // Esc with a half-typed count/operator: cancel it, stay in normal —
    // never drop into insert with the cursor live. A bare Esc goes back to
    // typing, which is what normal mode is an excursion from.
    app.vim.pending_count = 5;
    app.vim.pending_op = 'd';
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.vim.pending_count);
    try std.testing.expectEqual(@as(u8, 0), app.vim.pending_op);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.insert, app.mode);
    app.mode = .normal;

    // `5G` consumes its count instead of arming the next `x`.
    try handleKey(&app, .{ .codepoint = '5' });
    try std.testing.expectEqual(@as(usize, 5), app.vim.pending_count);
    try handleKey(&app, .{ .codepoint = 'G' });
    try std.testing.expectEqual(@as(usize, 0), app.vim.pending_count);
    try std.testing.expectEqual(Mode.insert, app.mode);
    app.mode = .normal;

    // `:` on an empty composer opens the command menu.
    try handleKey(&app, .{ .codepoint = ':' });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqualStrings("/", app.view.editor.text.items);
    app.view.editor.clear();
    app.mode = .normal;

    // q detaches immediately, even with live sessions — they keep running
    // in the daemon, so nothing is lost.
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "busy", .model = "m", .status = "running", .state = .running, .created_at = 1, .running = true },
    });
    try handleKey(&app, .{ .codepoint = 'q' });
    try std.testing.expect(app.should_quit);

    // /detach and /exit are aliases for /quit.
    app.should_quit = false;
    app.runCommand("/detach");
    try std.testing.expect(app.should_quit);
    app.should_quit = false;
    app.runCommand("/exit");
    try std.testing.expect(app.should_quit);
    try std.testing.expect(!app.stop_daemon);

    // /shutdown also stops the daemon, but not over running work unforced.
    app.should_quit = false;
    app.runCommand("/shutdown");
    try std.testing.expect(!app.should_quit);
    try std.testing.expect(!app.stop_daemon);
    app.runCommand("/shutdown --force");
    try std.testing.expect(app.should_quit);
    try std.testing.expect(app.stop_daemon);
}

test "manners: notices expire, the plan offer is not a modal, a background approval rings once" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // Notice TTL: a fresh notice stays; a past deadline clears it on tick.
    app.setNotice("settings updated", .{});
    app.expireNotice();
    try std.testing.expectEqualStrings("settings updated", app.notice.items);
    app.notice_deadline_ms.store(1, .release);
    app.expireNotice();
    try std.testing.expectEqual(@as(usize, 0), app.notice.items.len);
    try std.testing.expectEqual(@as(i64, 0), app.notice_deadline_ms.load(.acquire));

    // A ready plan proposal lets unrelated keys through (j still scrolls)…
    app.mode = .normal;
    app.view.plan_mode = true;
    app.view.plan_proposal_ready = true;
    app.view.state = .idle;
    app.view.scroll_up = 5;
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(usize, 4), app.view.scroll_up);
    try std.testing.expect(app.view.plan_proposal_ready);
    // …and Esc dismisses the offer instead of being a no-op trap.
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!app.view.plan_proposal_ready);
    try std.testing.expect(app.view.plan_mode);

    // An approval parked on a NON-focused session arms the bell; the
    // focused session's own approval does not.
    app.bell_pending = false;
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"approval_request":{"sid":2,"approval_id":"7","call_id":"c","tool":"bash","args_json":"{}"}}
    ));
    try std.testing.expect(app.bell_pending);
    app.bell_pending = false;
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"approval_request":{"sid":1,"approval_id":"8","call_id":"c","tool":"bash","args_json":"{}"}}
    ));
    try std.testing.expect(!app.bell_pending);
    app.bell_enabled = false;
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"approval_request":{"sid":3,"approval_id":"9","call_id":"c","tool":"bash","args_json":"{}"}}
    ));
    try std.testing.expect(!app.bell_pending);

    // /help opens the panel at the COMMANDS section; keys scroll and close it.
    app.runCommand("/help");
    try std.testing.expect(app.shortcut_help);
    try std.testing.expectEqual(shortcut_help_rows.len, app.help_scroll);
    try handleKey(&app, .{ .codepoint = 'k' });
    try std.testing.expectEqual(shortcut_help_rows.len - 1, app.help_scroll);
    try handleKey(&app, .{ .codepoint = 'q' });
    try std.testing.expect(!app.shortcut_help);
    try std.testing.expectEqual(@as(usize, 0), app.help_scroll);
}

test "approval card keeps the command and reason after long guest metadata" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try std.json.Stringify.valueAlloc(arena, .{
        .metadata = @as([]const u8, &@as([512]u8, @splat('x'))),
        .reason = "The sandbox blocked writing .git/FETCH_HEAD.",
        .command = "/bin/zsh -lc 'git fetch origin main'",
    }, .{});
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .approval_request = .{
        .sid = 1,
        .approval_id = "7",
        .call_id = "c",
        .tool = "Bash",
        .args_json = args,
    } }));
    const lines = try layoutLines(arena, &app, 80);
    var saw_reason = false;
    var saw_command = false;
    var saw_keys = false;
    for (lines.items) |line| {
        if (std.mem.indexOf(u8, line.text, "The sandbox blocked writing .git/FETCH_HEAD.") != null) saw_reason = true;
        if (std.mem.indexOf(u8, line.text, "git fetch origin main") != null) saw_command = true;
        if (std.mem.indexOf(u8, line.text, "[y]es / [n]o") != null) saw_keys = true;
    }
    try std.testing.expect(saw_reason);
    try std.testing.expect(saw_command);
    try std.testing.expect(saw_keys);
}

test "composer WORD motions, %, i<, and vim's cw special case" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;

    // W/E/B are whitespace-delimited where w/e/b split on punctuation.
    app.view.editor.insertSlice("foo-bar baz(qux) end");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'W' });
    try std.testing.expectEqual(@as(usize, 8), app.view.editor.cursor); // "baz(qux)"
    try handleKey(&app, .{ .codepoint = 'E' });
    try std.testing.expectEqual(@as(usize, 16), app.view.editor.cursor); // past ")"
    try handleKey(&app, .{ .codepoint = 'B' });
    try std.testing.expectEqual(@as(usize, 8), app.view.editor.cursor);

    // % jumps between matching brackets, searching forward on the line first.
    try handleKey(&app, .{ .codepoint = '%' }); // from "b" of baz: first bracket is "(" at 11 → ")" at 15
    try std.testing.expectEqual(@as(usize, 15), app.view.editor.cursor);
    try handleKey(&app, .{ .codepoint = '%' });
    try std.testing.expectEqual(@as(usize, 11), app.view.editor.cursor);

    // dW from the start removes the whole punctuated WORD and its space.
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'W' });
    try std.testing.expectEqualStrings("baz(qux) end", app.view.editor.text.items);

    // i< is a text object like i( and i[.
    app.view.editor.clear();
    app.view.editor.insertSlice("see <the tag> here");
    app.view.editor.cursor = 7;
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'i' });
    try handleKey(&app, .{ .codepoint = '<' });
    try std.testing.expectEqualStrings("see <> here", app.view.editor.text.items);

    // vim's cw: on a non-blank it changes to the END of the word, keeping the
    // separator — the one place cw and dw legitimately differ.
    app.view.editor.clear();
    app.mode = .normal;
    app.view.editor.insertSlice("foo bar");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'c' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try std.testing.expectEqualStrings(" bar", app.view.editor.text.items);
    try std.testing.expectEqual(Mode.insert, app.mode);
    app.mode = .normal;
    app.view.editor.clear();
    app.view.editor.insertSlice("foo bar");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try std.testing.expectEqualStrings("bar", app.view.editor.text.items);
}

test {
    std.testing.refAllDecls(@This());
}

test "modified enter inserts a newline while plain enter submits" {
    try std.testing.expect(isNewlineKey(.{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }));
    try std.testing.expect(isNewlineKey(.{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } }));
    try std.testing.expect(isNewlineKey(.{ .codepoint = 'j', .mods = .{ .ctrl = true } }));
    try std.testing.expect(!isNewlineKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expect(!isNewlineKey(.{ .codepoint = vaxis.Key.enter, .text = "\r" }));
}

test "enter matching accepts terminal and keypad encodings" {
    try std.testing.expect(isEnterKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expect(isEnterKey(.{ .codepoint = '\n' }));
    try std.testing.expect(isEnterKey(.{ .codepoint = vaxis.Key.kp_enter }));
    try std.testing.expect(isEnterKey(.{ .codepoint = vaxis.Key.multicodepoint, .text = "\r" }));
    try std.testing.expect(isEnterKey(.{ .codepoint = vaxis.Key.multicodepoint, .text = "\n" }));
    try std.testing.expect(!isEnterKey(.{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }));
    try std.testing.expect(!isEnterKey(.{ .codepoint = 'x', .text = "x" }));
}

test "inline Ctrl+R search refines cycles and restores the draft" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.view.editor.pushHistory("banana launcher");
    app.view.editor.pushHistory("build release assets");
    app.view.editor.insertSlice("draft in progress");
    try app.history_search.draft.appendSlice(gpa, app.view.editor.text.items);
    app.history_search.draft_cursor = app.view.editor.cursor;
    app.history_search.active = true;
    app.refreshHistorySearch(true);
    try std.testing.expectEqualStrings("build release assets", app.view.editor.text.items);

    try app.history_search.query.append(gpa, 'b');
    app.refreshHistorySearch(true);
    app.cycleHistorySearch();
    try std.testing.expectEqualStrings("banana launcher", app.view.editor.text.items);

    app.history_search.query.clearRetainingCapacity();
    try app.history_search.query.appendSlice(gpa, "bln");
    app.refreshHistorySearch(true);
    try std.testing.expectEqualStrings("banana launcher", app.view.editor.text.items);

    app.cancelHistorySearch();
    try std.testing.expect(!app.history_search.active);
    try std.testing.expectEqualStrings("draft in progress", app.view.editor.text.items);
}

test "model picker formats provider pricing compactly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("$3 → $15 / 1M", try formatModelPricing(arena, .{
        .model = "openrouter/paid",
        .input_per_million = 3,
        .output_per_million = 15,
    }));
    try std.testing.expectEqualStrings("$0.125 → $2.5 / 1M · tiered", try formatModelPricing(arena, .{
        .model = "openrouter/tiered",
        .input_per_million = 0.125,
        .output_per_million = 2.5,
        .tiered = true,
    }));
    try std.testing.expectEqualStrings("free", try formatModelPricing(arena, .{ .model = "openrouter/free", .input_per_million = 0, .output_per_million = 0 }));
    try std.testing.expectEqualStrings("price n/a", try formatModelPricing(arena, .{ .model = "openrouter/unknown" }));
    try std.testing.expectEqualStrings(
        " (guest) claudecode/fable",
        try pickerModelLine(arena, "claudecode/fable", null, "", 40),
    );
    try std.testing.expect(std.mem.endsWith(
        u8,
        try pickerModelLine(arena, "openrouter/example/model", null, " ☑", 40),
        " ☑",
    ));
    try std.testing.expectEqual(@as(?f64, null), validCatalogRate(-1));
    try std.testing.expectEqual(@as(?f64, null), validCatalogRate(std.math.nan(f64)));
}

test "native to guest model selection updates status model before handover finishes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("openrouter/anthropic/claude-sonnet-4.5");

    app.applyModel("claudecode/fable");

    try std.testing.expectEqualStrings("claudecode/fable", app.view.model.items);
    try std.testing.expectEqualStrings("switching to fable — generating handover summary…", app.notice.items);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"session_set_model\"") != null);
}

test "guest to guest model selection is sent and announced as a handover, not refused" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("claudecode/fable");

    app.applyModel("codex/gpt-6-astra");

    try std.testing.expectEqualStrings("codex/gpt-6-astra", app.view.model.items);
    try std.testing.expectEqualStrings("switching to codex/gpt-6-astra — generating handover summary…", app.notice.items);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "codex/gpt-6-astra") != null);

    // Same guest, different model: a plain switch.
    app.applyModel("codex/gpt-5.5");
    try std.testing.expectEqualStrings("model → codex/gpt-5.5", app.notice.items);
}

test "cwd command waits for daemon canonical path and applies session upsert" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr("/old");

    app.runCommand("/cwd ../project");

    try std.testing.expectEqualStrings("/old", app.view.cwd.items);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"session_set_cwd\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "../project") != null);

    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"session_upsert":{"session":{"sid":42,"title":"","cwd":"/canonical/project","model":"openrouter/example/model","status":"idle","created_at":1,"running":false}}}
    ));
    try std.testing.expectEqualStrings("/canonical/project", app.view.cwd.items);
}

test "model picker accepts priced and legacy catalogs" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["openrouter/example/model"],"pricing":[{"model":"openrouter/example/model","input_per_million":3,"output_per_million":15}]}}
    ));
    try std.testing.expectEqualStrings("openrouter/example/model", app.catalog.items[0]);
    const pricing = app.pricingForModel("openrouter/example/model").?;
    try std.testing.expectEqual(@as(?f64, 3), pricing.input_per_million);
    try std.testing.expectEqual(@as(?f64, 15), pricing.output_per_million);

    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["openrouter/legacy/model"]}}
    ));
    try std.testing.expectEqualStrings("openrouter/legacy/model", app.catalog.items[0]);
    try std.testing.expect(app.pricingForModel("openrouter/legacy/model") == null);
}

test "model picker refreshes an existing catalog and preserves selection" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // Seed an initial catalog (as if the picker was opened before the first agy session).
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["agy/default","openrouter/example/model"]}}
    ));
    app.setModelStr("openrouter/example/model");

    // Re-opening /model must still request model_list even though catalog is non-empty.
    app.runCommand("/model");
    try std.testing.expectEqual(PickerKind.model, app.picker_kind);
    try std.testing.expectEqual(@as(?usize, 1), app.picker);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"model_list\"") != null);

    // When the refreshed catalog arrives with newly discovered agy models ahead of the
    // highlighted entry, keep the highlight on the same model.
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["agy/default","agy/gemini-4-neon","openrouter/example/model"]}}
    ));
    try std.testing.expectEqual(@as(usize, 3), app.catalog.items.len);
    try std.testing.expectEqualStrings("agy/gemini-4-neon", app.catalog.items[1]);
    try std.testing.expectEqual(@as(?usize, 2), app.picker);

    // If the highlighted model disappears on refresh, clamp within bounds.
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["agy/default","agy/gemini-4-neon"]}}
    ));
    try std.testing.expectEqual(@as(?usize, 1), app.picker);
}

test "Ctrl+R in the model picker asks the daemon to bypass its catalog cache" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.runCommand("/model");
    try std.testing.expectEqual(PickerKind.model, app.picker_kind);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"refresh\":true") == null);
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["codex/gpt-6-astra"]}}
    ));
    try std.testing.expect(!app.catalog_loading);

    output.clearRetainingCapacity();
    try handleKey(&app, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"model_list\":{\"refresh\":true}") != null);
    try std.testing.expect(app.catalog_loading);
    // The picker stays open and the filter is untouched.
    try std.testing.expect(app.picker != null);
    try std.testing.expectEqual(@as(usize, 0), app.picker_filter.items.len);
}

test "composer suggestions include commands, council actions, and council names" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    var council = OwnedCouncil{ .name = try gpa.dupe(u8, "adversarial") };
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/example/model"));
    try app.councils.append(gpa, council);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    app.view.editor.insertSlice("/com");
    var suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/compact", suggestions[0].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("/council n");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/council new", suggestions[0].label);
    try std.testing.expect(!suggestions[0].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("/council adv");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/council adversarial", suggestions[0].label);
    try std.testing.expect(suggestions[0].submit_on_enter);

    completeSuggestion(&app.view.editor, suggestions[0], false);
    try std.testing.expectEqualStrings("/council adversarial", app.view.editor.text.items);

    app.view.editor.clear();
    app.view.editor.insertSlice("/review adv");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/review adversarial", suggestions[0].label);
    try std.testing.expect(!suggestions[0].submit_on_enter);

    completeSuggestion(&app.view.editor, suggestions[0], false);
    try std.testing.expectEqualStrings("/review adversarial ", app.view.editor.text.items);
    try std.testing.expect(commandQuery(&app.view.editor) == null);

    app.view.editor.clear();
    app.view.editor.insertSlice("/otel s");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len);
    try std.testing.expectEqualStrings("/otel set", suggestions[0].label);
    try std.testing.expect(!suggestions[0].submit_on_enter);
    try std.testing.expectEqualStrings("/otel status", suggestions[1].label);
    try std.testing.expect(suggestions[1].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("/plan c");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/plan clear", suggestions[0].label);
    try std.testing.expect(suggestions[0].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("/animate m");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len); // matrix, metaballs
    try std.testing.expectEqualStrings("/animate matrix", suggestions[0].label);
    try std.testing.expectEqualStrings("/animate metaballs", suggestions[1].label);
    try std.testing.expect(suggestions[0].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("/animate s");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len); // strings, stars
    try std.testing.expectEqualStrings("/animate strings", suggestions[0].label);
    try std.testing.expectEqualStrings("/animate stars", suggestions[1].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("/animate d");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len); // demo, daybreak
    try std.testing.expectEqualStrings("/animate demo", suggestions[0].label);
    try std.testing.expectEqualStrings("/animate daybreak", suggestions[1].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("/screensaver p");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len); // plasma, pacman
    try std.testing.expectEqualStrings("/screensaver plasma", suggestions[0].label);
    try std.testing.expectEqualStrings("/screensaver pacman", suggestions[1].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("/screensaver o");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/screensaver orb", suggestions[0].label);
    try std.testing.expect(std.mem.indexOf(u8, suggestions[0].description, "particles") != null);

    app.view.editor.clear();
    app.view.editor.insertSlice("/screensaver tu");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/screensaver tunnel", suggestions[0].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("!rb c");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("!rb client", suggestions[0].label);
    try std.testing.expect(suggestions[0].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("!rbc");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("!rbc", suggestions[0].label);
    try std.testing.expect(suggestions[0].submit_on_enter);
}

test "named animations and screensavers share the selected effect engine" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.runCommand("/animate strings");
    try std.testing.expectEqual(effects.Kind.strings, app.ui_animation.?);
    try std.testing.expectEqual(effects.Kind.strings, app.effect_engine.?.kind());
    app.tickUiAnimation();
    try std.testing.expectEqual(@as(u64, 1), app.effect_engine.?.strings.frame);

    for (1..transient_animation_frames) |_| app.tickUiAnimation();
    try std.testing.expect(app.ui_animation == null);
    try std.testing.expect(!app.ui_animation_active.load(.acquire));

    app.runCommand("/screensaver tetris");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(effects.Kind.tetris, app.effect_engine.?.kind());
    try std.testing.expectEqual(effects.Kind.matrix, app.screensaver_kind);
    try std.testing.expect(app.dismissScreensaver());

    app.kitty_graphics = true;
    app.runCommand("/screensaver orb");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(effects.Kind.orb, app.effect_engine.?.kind());
    try std.testing.expect(app.fast_effect_active.load(.acquire));
    try std.testing.expect(app.dismissScreensaver());
    try std.testing.expect(!app.fast_effect_active.load(.acquire));
    app.kitty_graphics = false;

    app.runCommand("/screensaver stars");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(effects.Kind.matrix, app.screensaver_kind);
    try std.testing.expectEqual(effects.Kind.stars, app.effect_engine.?.kind());
    app.tickUiAnimation();
    try std.testing.expectEqual(@as(u64, 1), app.effect_engine.?.stars.frame);
    try std.testing.expect(app.dismissScreensaver());

    // `!s [effect]` is the /screensaver shortcut, not a shell escape.
    app.runCommand("!s strings");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expect(app.local.state == null);
    try std.testing.expectEqual(effects.Kind.strings, app.effect_engine.?.kind());
    try std.testing.expect(app.dismissScreensaver());

    // Ctrl+Backspace starts the orb from any mode; plain Backspace does not.
    app.mode = .normal;
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expect(!app.screensaver_active);
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace, .mods = .{ .ctrl = true } });
    try std.testing.expect(app.screensaver_active);
    // Without Kitty graphics the orb starts as its cell fallback.
    try std.testing.expectEqual(effects.Kind.orb.fallback(), app.effect_engine.?.kind());
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expect(app.dismissScreensaver());
}

test "manual-only Tetris cannot become the automatic screensaver" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.runCommand("/config screensaver tetris");
    try std.testing.expectEqual(effects.Kind.matrix, app.screensaver_kind);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "manual-only") != null);

    app.runCommand("/config screensaver 10m tetris");
    try std.testing.expectEqual(@as(u64, 0), app.screensaver_timeout_ms);
    try std.testing.expectEqual(effects.Kind.matrix, app.screensaver_kind);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "manual-only") != null);
}

test "all effects preserve text transiently and cover it as screensavers" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .term_cols = 48,
        .term_rows = 18,
    };
    defer app.deinit();

    var screen = try vaxis.Screen.init(gpa, .{
        .rows = 18,
        .cols = 48,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(gpa);
    const win = vaxis.Window{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 48,
        .height = 18,
        .screen = &screen,
    };
    const baseline: vaxis.Style = .{ .fg = .{ .index = 4 }, .bg = .{ .index = 5 } };

    for (effects.kinds) |kind| {
        try std.testing.expect(app.resetEffectEngine(kind));
        // No Kitty graphics in a test App: pixel kinds start as their cell sibling.
        try std.testing.expectEqual(kind.fallback(), app.effect_engine.?.kind());
        for (0..40) |_| app.effect_engine.?.tick();
        win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = baseline });
        win.writeCell(10, 8, .{ .char = .{ .grapheme = "x", .width = 1 }, .style = baseline });

        app.ui_animation = kind;
        app.ui_animation_frame = 30;
        app.screensaver_active = false;
        drawUiAnimation(&app, win);
        if (app.effect_engine.?.kind().fullScreenOnly()) {
            // The maze has no interleaved form: a transient run is opaque.
            try std.testing.expect(!std.mem.eql(u8, win.readCell(10, 8).?.char.grapheme, "x"));
        } else {
            try std.testing.expectEqualStrings("x", win.readCell(10, 8).?.char.grapheme);
        }

        app.ui_animation = null;
        app.screensaver_active = true;
        drawUiAnimation(&app, win);
        try std.testing.expect(!std.mem.eql(u8, win.readCell(10, 8).?.char.grapheme, "x"));
    }
}

test "pixel effects start as themselves only with Kitty graphics" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .term_cols = 80,
        .term_rows = 24,
    };
    defer app.deinit();

    try std.testing.expect(app.resetEffectEngine(.tunnel));
    try std.testing.expectEqual(effects.Kind.plasma, app.effect_engine.?.kind());
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "needs Kitty graphics") != null);
    // The games keep their kind and drop to their cell renderers.
    try std.testing.expect(app.resetEffectEngine(.tetris));
    try std.testing.expectEqual(effects.Kind.tetris, app.effect_engine.?.kind());
    try std.testing.expect(!app.effect_engine.?.isPixel());
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "tetris on cells") != null);
    try std.testing.expect(app.resetEffectEngine(.pacman));
    try std.testing.expectEqual(effects.Kind.pacman, app.effect_engine.?.kind());
    try std.testing.expect(!app.effect_engine.?.isPixel());
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "pacman on cells") != null);

    app.kitty_graphics = true;
    app.cell_px_w = 8;
    app.cell_px_h = 16;
    try std.testing.expect(app.resetEffectEngine(.tetris));
    try std.testing.expectEqual(effects.Kind.tetris, app.effect_engine.?.kind());
    try std.testing.expect(app.effect_engine.?.isPixel());
    try std.testing.expect(app.resetEffectEngine(.tunnel));
    try std.testing.expectEqual(effects.Kind.tunnel, app.effect_engine.?.kind());
    try std.testing.expect(app.effect_engine.?.isPixel());
    try std.testing.expect(!app.effect_engine.?.hasImage()); // nothing transmitted yet
    app.effect_engine.?.tick();
    try std.testing.expect(app.resetEffectEngine(.pacman));
    try std.testing.expectEqual(effects.Kind.pacman, app.effect_engine.?.kind());
    try std.testing.expect(app.effect_engine.?.isPixel());
}

test "manual screensaver wake consumes the first input event" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.startScreensaver(app.screensaver_kind);

    var verdicts = TransportVerdicts{};
    try dispatchEvent(
        &app,
        undefined,
        undefined,
        gpa,
        .{ .key_press = .{ .codepoint = 'a', .text = "a" } },
        &verdicts,
    );
    try std.testing.expect(!app.screensaver_active);
    try std.testing.expect(app.view.editor.isEmpty());
}

test "a lone modifier neither wakes the screensaver nor counts as activity" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .screensaver_timeout_ms = 1_000,
    };
    defer app.deinit();
    const deadline = nowWallMs(app.io) + 500;
    app.screensaver_deadline_ms.store(deadline, .release);
    app.startScreensaver(app.screensaver_kind);

    // cmd-tab away from the terminal: the kitty protocol reports the lone
    // cmd press itself, which must not tear the screensaver down.
    var verdicts = TransportVerdicts{};
    try dispatchEvent(
        &app,
        undefined,
        undefined,
        gpa,
        .{ .key_press = .{ .codepoint = vaxis.Key.left_super } },
        &verdicts,
    );
    try std.testing.expect(app.screensaver_active);
    try std.testing.expect(app.link_super_held);
    try std.testing.expectEqual(deadline, app.screensaver_deadline_ms.load(.acquire));

    try dispatchEvent(
        &app,
        undefined,
        undefined,
        gpa,
        .{ .key_release = .{ .codepoint = vaxis.Key.left_super } },
        &verdicts,
    );
    try std.testing.expect(!app.link_super_held);

    // A real key still dismisses.
    try dispatchEvent(
        &app,
        undefined,
        undefined,
        gpa,
        .{ .key_press = .{ .codepoint = 'a', .text = "a" } },
        &verdicts,
    );
    try std.testing.expect(!app.screensaver_active);
}

test "mouse activity neither wakes nor postpones the screensaver" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .screensaver_timeout_ms = 1_000,
    };
    defer app.deinit();
    const deadline = nowWallMs(app.io) + 500;
    app.screensaver_deadline_ms.store(deadline, .release);

    // The mouse path reads the Vaxis window, so it needs a real instance.
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vx = try vaxis.Vaxis.init(threaded.io(), gpa, &env, .{});
    defer vx.deinit(gpa, &out.writer);

    var verdicts = TransportVerdicts{};
    try dispatchEvent(
        &app,
        &vx,
        undefined,
        gpa,
        .{ .mouse = .{ .col = 0, .row = 0, .button = .none, .mods = .{}, .type = .motion } },
        &verdicts,
    );
    try std.testing.expectEqual(deadline, app.screensaver_deadline_ms.load(.acquire));

    app.startScreensaver(app.screensaver_kind);
    try dispatchEvent(
        &app,
        &vx,
        undefined,
        gpa,
        .{ .mouse = .{ .col = 0, .row = 0, .button = .none, .mods = .{}, .type = .motion } },
        &verdicts,
    );
    try std.testing.expect(app.screensaver_active);
}

test "idle deadline starts the screensaver without daemon activity" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .screensaver_timeout_ms = 1_000,
    };
    defer app.deinit();
    app.screensaver_deadline_ms.store(nowWallMs(app.io) - 1, .release);
    app.tickUiAnimation();
    try std.testing.expect(app.screensaver_active);
}

test "gs starts the screensaver and returns to insert mode" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .mode = .normal,
    };
    defer app.deinit();
    try handleKey(&app, .{ .codepoint = 'g' });
    try handleKey(&app, .{ .codepoint = 's' });
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(Mode.insert, app.mode);
}

test "command menu Tab completes and Enter runs the selection" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined, // completion and /help are entirely client-local
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.view.editor.insertSlice("/mo");
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/model ", app.view.editor.text.items);

    app.view.editor.clear();
    app.view.editor.insertSlice("/he");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.view.editor.isEmpty());
    try std.testing.expectEqualStrings("/help", app.view.editor.history.items[0]);
    try std.testing.expect(app.shortcut_help); // /help opens the panel at COMMANDS
}

test "history walks past recalled local commands without autocomplete capture" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.view.editor.pushHistory("ordinary prompt");
    app.view.editor.pushHistory("/help");
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("/help", app.view.editor.text.items);
    try std.testing.expect(app.view.editor.isWalkingHistory());

    // `/help` matches the command menu, but this second Up still belongs to
    // history because the text was recalled rather than freshly typed.
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("ordinary prompt", app.view.editor.text.items);
}

test "council list opens inspection before explicit editing" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    var council = OwnedCouncil{ .name = try gpa.dupe(u8, "core") };
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/example/model"));
    try app.councils.append(gpa, council);
    try app.catalog.append(gpa, try gpa.dupe(u8, "openrouter/example/model"));

    app.openCouncilList();
    try std.testing.expectEqual(PickerKind.council_list, app.picker_kind);
    try std.testing.expectEqual(@as(?usize, 0), app.picker);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const items = try app.pickerItems(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("core", items[0]);

    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.picker == null);
    try std.testing.expectEqualStrings("core", app.council_detail_name.items);
    try std.testing.expectEqual(@as(usize, 0), app.council_edit_models.items.len);

    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(usize, 0), app.council_detail_name.items.len);

    app.runCommand("/council core");
    try std.testing.expectEqualStrings("core", app.council_detail_name.items);
    try std.testing.expectEqual(@as(usize, 0), app.council_edit_models.items.len);

    try handleKey(&app, .{ .codepoint = 'e', .text = "e" });
    try std.testing.expectEqual(@as(usize, 0), app.council_detail_name.items.len);
    try std.testing.expectEqual(PickerKind.council, app.picker_kind);
    try std.testing.expectEqualStrings("core", app.council_edit_name.items);
    try std.testing.expect(app.councilModelSelected("openrouter/example/model"));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"model_list\"") != null);
}

test "council picker reuses catalog with Done and checked multi-select seats" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    try app.catalog.append(gpa, try gpa.dupe(u8, "openrouter/x-ai/grok-4.6"));
    try app.catalog.append(gpa, try gpa.dupe(u8, "openrouter/z-ai/glm-5.3"));
    var council = OwnedCouncil{ .name = try gpa.dupe(u8, "core") };
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/z-ai/glm-5.3"));
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/legacy/retired-model"));
    try app.councils.append(gpa, council);

    app.runCommand("/council edit core");
    try std.testing.expectEqual(PickerKind.council, app.picker_kind);
    try std.testing.expectEqual(@as(?usize, 0), app.picker);
    try std.testing.expectEqualStrings("core", app.council_edit_name.items);
    try std.testing.expect(app.councilModelSelected("openrouter/z-ai/glm-5.3"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const items = try app.pickerItems(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings(council_done_item, items[0]);
    try std.testing.expectEqualStrings("openrouter/legacy/retired-model", items[3]);

    app.picker = 1;
    try handleKey(&app, .{ .codepoint = vaxis.Key.multicodepoint, .text = "\r" });
    try std.testing.expect(app.councilModelSelected("openrouter/x-ai/grok-4.6"));
    try std.testing.expectEqual(@as(?usize, 1), app.picker);

    try app.picker_filter.appendSlice(gpa, "glm");
    arena_state.deinit();
    arena_state = std.heap.ArenaAllocator.init(gpa);
    const filtered = try app.pickerItems(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), filtered.len);
    try std.testing.expectEqualStrings(council_done_item, filtered[0]);
    try std.testing.expectEqualStrings("openrouter/z-ai/glm-5.3", filtered[1]);

    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.picker == null);
    try std.testing.expectEqual(@as(usize, 0), app.council_edit_models.items.len);
    try std.testing.expectEqualStrings("council edit cancelled", app.notice.items);
    try std.testing.expectEqual(@as(usize, 2), app.councils.items[0].models.items.len);
}

test "council Done refuses an empty roster without closing the picker" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .picker_kind = .council,
        .picker = 0,
    };
    defer app.deinit();
    try app.council_edit_name.appendSlice(gpa, "empty");
    try app.catalog.append(gpa, try gpa.dupe(u8, "openrouter/x-ai/grok-4.6"));

    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(?usize, 0), app.picker);
    try std.testing.expectEqualStrings("choose at least one model before Done", app.notice.items);
}

test "/effort loads Codex levels, preserves selection and sends advertised names" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const astra = "codex/gpt-6.3-astra";
    app.setModelStr(astra);
    app.view.effort = .high;
    app.runCommand("/effort");
    try std.testing.expect(app.catalog_loading);
    const line = try proto.encode(gpa, .{ .model_list_result = .{
        .models = .{ astra, "codex/other" },
        .efforts = .{
            .{ .model = astra, .levels = .{ "high", "ultra", "persistent", "future-level" } },
            .{ .model = "codex/other", .levels = .{ "low", "medium" } },
        },
    } });
    const saved = try gpa.dupe(u8, line);
    defer gpa.free(saved);
    app.handleDaemonLine(line);
    try std.testing.expectEqual(@as(?usize, 1), app.picker);
    try std.testing.expectEqual(@as(usize, 5), app.pickerSource().len);
    try std.testing.expectEqualStrings("auto", app.pickerSource()[0]);
    try std.testing.expectEqualStrings("ultra", app.pickerSource()[2]);
    app.applyPickerItem(app.pickerSource()[2]);
    try std.testing.expectEqualStrings("ultra", app.pickerCurrent());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"effort\":\"ultra\"") != null);
    app.runCommand("/effort PERSISTENT");
    try std.testing.expectEqualStrings("persistent", app.pickerCurrent());
    app.runCommand("/effort future-level");
    try std.testing.expectEqualStrings("future-level", app.pickerCurrent());
    app.setModelStr("codex/other");
    try std.testing.expectEqual(@as(usize, 3), app.pickerSource().len);
    const before = output.written().len;
    app.runCommand("/effort ultra");
    try std.testing.expectEqual(before, output.written().len);
    app.handleDaemonLine(try proto.encode(gpa, .{ .model_list_result = .{ .models = .{astra} } }));
    try std.testing.expectEqual(proto.ReasoningEffort.choices.len, app.pickerSource().len);

    // Direct commands on a reattached session can precede the first /model.
    app.closePicker();
    app.setModelStr(astra);
    app.handleDaemonLine(try proto.encode(gpa, .{ .model_list_result = .{ .models = [_][]const u8{} } }));
    app.runCommand("/effort ultra");
    try std.testing.expect(app.catalog_loading);
    app.handleDaemonLine(try gpa.dupe(u8, saved));
    try std.testing.expectEqualStrings("ultra", app.view.effort.name());
    app.handleDaemonLine(try proto.encode(gpa, .{ .model_list_result = .{ .models = [_][]const u8{} } }));
    app.runCommand("/effort persistent");
    app.view.sid += 1;
    const after_switch = output.written().len;
    app.handleDaemonLine(try gpa.dupe(u8, saved));
    try std.testing.expectEqual(after_switch, output.written().len);
}

test "/effort opens the shared selector vocabulary" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined, // opening and filtering the selector are local
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.view.effort = .high;
    app.runCommand("/effort");
    try std.testing.expectEqual(PickerKind.effort, app.picker_kind);
    try std.testing.expectEqual(@as(?usize, 5), app.picker);
    try std.testing.expectEqualStrings("auto", app.pickerSource()[0]);
    try std.testing.expectEqualStrings("max", app.pickerSource()[proto.ReasoningEffort.choices.len - 1]);
    try std.testing.expectEqualStrings("high", app.pickerCurrent());
}

test "OTEL command parsing is vendor-neutral and strict" {
    try std.testing.expect(parseOtelCommand(null, "").? == .status);
    try std.testing.expect(parseOtelCommand("status", "").? == .status);
    try std.testing.expect(parseOtelCommand("on", "").? == .on);
    try std.testing.expect(parseOtelCommand("off", "").? == .off);
    try std.testing.expect(parseOtelCommand("on", "extra") == null);
    const set = parseOtelCommand("set", " https://otel.example ").?;
    try std.testing.expectEqualStrings("https://otel.example", set.set);
    try std.testing.expect(parseOtelCommand("set", "") == null);
    try std.testing.expect(parseOtelCommand("set", "https://otel.example extra") == null);
    try std.testing.expect(parseOtelCommand("mirador", "") == null);
}

test "provider setup distinguishes installed guests and advances custom fields without history" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.setup.readiness.codex_available = true;
    try std.testing.expectEqualStrings("  · login needed", app.setupProviderNote(setup_provider_items[1]));
    app.setup.readiness.codex_authenticated = true;
    try std.testing.expectEqualStrings("  ✓ signed in", app.setupProviderNote(setup_provider_items[1]));

    app.setup.readiness.agy_available = true;
    try std.testing.expectEqualStrings("Antigravity · guest · Gemini 4 Neon on a Google login", setup_provider_items[3]);
    try std.testing.expectEqualStrings("  ✓ installed", app.setupProviderNote(setup_provider_items[3]));

    app.setupProviderChosen(setup_provider_items[8]);
    try std.testing.expectEqual(SetupPrompt.provider_name, app.setup.prompt);
    app.submitSetupPrompt("acme");
    try std.testing.expectEqual(SetupPrompt.base_url, app.setup.prompt);
    try std.testing.expectEqualStrings("ACME_API_KEY", app.setup.api_key_env.items);
    app.submitSetupPrompt("https://gateway.acme.test/v1");
    try std.testing.expectEqual(SetupPrompt.credential, app.setup.prompt);
    app.submitSetupPrompt("");
    try std.testing.expectEqual(SetupPrompt.model, app.setup.prompt);
    try std.testing.expectEqualStrings("NONE", app.setup.api_key_env.items);
    try std.testing.expectEqualStrings("acme/", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.history.items.len);
    app.submitSetupPrompt("acme/");
    try std.testing.expectEqual(SetupPrompt.model, app.setup.prompt);
    try std.testing.expectEqualStrings("model id needs a name after provider/", app.notice.items);
}

test "required provider setup still permits an explicit quit" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .setup = .{ .required = true },
    };
    defer app.deinit();

    app.submitInput("/quit");
    try std.testing.expect(app.should_quit);
}

test "bang command captures a local one-shot and keeps its history" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    conn.shell_capture = true;
    app.local.conn = &conn;
    app.submitInput("! printf 'hello world'");
    try std.testing.expect(app.local.state != null);
    try std.testing.expect(!app.should_quit);
    try std.testing.expectEqualStrings("printf 'hello world'", app.local.state.?.command);
    try std.testing.expectEqualStrings("! printf 'hello world'", app.view.editor.history.items[0]);

    try app.view.cwd.appendSlice(gpa, "/workspace");
    try std.testing.expectEqualStrings("/workspace", app.localShellCwd());
}

test "a local command occupies its session tab across host catalogs and tab switches" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    conn.shell_capture = true;
    var ws: tui.Workspace = undefined;
    ws.hosts = .empty;
    ws.panes = .{};
    var hosts: [2]tui.Host = undefined;
    for (&hosts) |*host| {
        host.workspace = &ws;
        host.app = .{ .gpa = gpa, .io = std.testing.io, .conn = &conn, .host = host, .view = .{ .sid = 3, .editor = Editor.init(gpa) } };
        host.app.local.conn = &conn;
        try ws.hosts.append(arena.allocator(), host);
    }
    defer for (&hosts) |*host| host.app.deinit();
    const app = &hosts[0].app;
    const other = &hosts[1].app;
    app.runCommand("! make install");
    const command = app.local.state.?;
    try std.testing.expectEqual(3, command.inline_sid.?);
    const list = proto.DaemonMsg{ .shell_list_result = .{ .shells = &.{ .{ .shell_id = 5 }, .{ .shell_id = 6 }, .{ .shell_id = 7 } } } };
    other.local.handle(other, try proto.encode(gpa, list));
    app.local.handle(app, try proto.encode(gpa, proto.DaemonMsg{ .shell_opened = .{ .shell_id = 6, .request_id = command.request_id } }));
    app.local.handle(app, try proto.encode(gpa, list));
    app.local.switchAway(app);
    other.local.handle(other, try proto.encode(gpa, list));
    for (&hosts) |*host| {
        const tabs = host.app.local.catalog;
        try std.testing.expectEqual(2, tabs.len);
        try std.testing.expect(tabs[0].shell_id == 5 and tabs[1].shell_id == 7);
    }
    app.local.handle(app, try proto.encode(gpa, proto.DaemonMsg{ .shell_exited = .{ .shell_id = 6, .code = 0 } }));
    app.local.syncSession(app);
    try std.testing.expect(app.local.state == command and command.finished);
    app.removeSessionSummary(3);
    try std.testing.expect(app.local.forSession(3) == null);
}

// Case: a half-written prompt was gone after a reboot. The client hands the
// daemon each tab's draft when the tab is parked and before it exits; the
// daemon hands it back on the next attach.
test "a late subscription echo cannot undo clearing a restored draft" {
    const gpa = std.testing.allocator;
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = std.testing.io, .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.editor.insertSlice("parked draft");
    try app.saveActiveView();
    const saved = app.saved_views.fetchRemove(1).?.value;
    app.restoreSavedView(saved);
    gpa.destroy(saved);
    app.view.editor.clear();
    app.restoreDraft(1, "parked draft");
    try std.testing.expect(app.view.editor.isEmpty());
    output.clearRetainingCapacity();
    try app.saveActiveView();
    try std.testing.expect(output.written().len > 0);
    app.view.sid = 2;
    // The old reply can also arrive after sending the deletion and leaving
    // the tab. It must not be visible on a later visit.
    app.restoreDraft(1, "parked draft");
    const again = app.saved_views.fetchRemove(1).?.value;
    app.restoreSavedView(again);
    gpa.destroy(again);
    try std.testing.expect(app.view.editor.isEmpty());
    app.restoreDraft(1, "new draft from the other laptop");
    try std.testing.expectEqualStrings("new draft from the other laptop", app.view.editor.text.items);
}

test "drafts go to the daemon when a tab is parked or the client leaves, and come back" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Sent = struct {
        /// The drafts sent since the last call, as "sid:text".
        fn drafts(out: *std.Io.Writer.Allocating, a: std.mem.Allocator) ![]const []const u8 {
            var list: std.ArrayList([]const u8) = .empty;
            var lines = std.mem.splitScalar(u8, out.written(), '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const msg = try proto.decode(proto.ClientMsg, a, try a.dupe(u8, line));
                if (msg == .session_draft) try list.append(a, try std.fmt.allocPrint(a, "{d}:{s}", .{ msg.session_draft.sid, msg.session_draft.text }));
            }
            out.clearRetainingCapacity();
            return list.items;
        }
    };

    // Parking a tab keeps its draft, which a later eviction would drop.
    app.view.editor.insertSlice("half a thought");
    try app.saveActiveView();
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"1:half a thought"}), try Sent.drafts(&output, arena.allocator()));
    // Unchanged drafts are not sent again when the client leaves.
    app.view.sid = 2;
    app.view.editor.insertSlice("other tab");
    app.syncAllDrafts();
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"2:other tab"}), try Sent.drafts(&output, arena.allocator()));

    // Reattached: the kept draft fills an empty composer, never typed text.
    app.view.editor.clear();
    app.handleDaemonLine(try gpa.dupe(u8, "{\"draft\":{\"sid\":2,\"text\":\"kept words\"}}"));
    try std.testing.expectEqualStrings("kept words", app.view.editor.text.items);
    app.handleDaemonLine(try gpa.dupe(u8, "{\"draft\":{\"sid\":2,\"text\":\"stale\"}}"));
    try std.testing.expectEqualStrings("kept words", app.view.editor.text.items);
    app.syncAllDrafts();
    try std.testing.expectEqual(@as(usize, 0), (try Sent.drafts(&output, arena.allocator())).len);

    // Sent: the kept draft goes too, so it cannot come back after the next reboot.
    const text = try app.view.editor.takeExpandedWithImages(0);
    defer gpa.free(text);
    app.submitInput(text);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"2:"}), try Sent.drafts(&output, arena.allocator()));
}

// Case: attached from the MacBook, /voice set up the MacBook. Over --remote
// the daemon's machine sets voice up and transcribes; this one only records.
test "/voice over --remote sets up and transcribes on the daemon's machine" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-remote-voice");
    defer temp.deinit();
    // The microphone is this machine's: recording needs a local ffmpeg.
    const ffmpeg = try std.fmt.allocPrintSentinel(gpa, "{s}/ffmpeg", .{temp.path}, 0);
    defer gpa.free(ffmpeg);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ffmpeg, .data = "#!/bin/sh\n" });
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(ffmpeg, 0o700));
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", temp.path);

    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    conn.remote_voice = true;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .environ = &env, .remote_transport = true, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Sent = struct {
        fn last(out: *std.Io.Writer.Allocating, a: std.mem.Allocator) !proto.ClientMsg {
            const line = std.mem.trimEnd(u8, out.written(), "\n");
            const at = if (std.mem.lastIndexOfScalar(u8, line, '\n')) |nl| nl + 1 else 0;
            const msg = try proto.decode(proto.ClientMsg, a, try a.dupe(u8, line[at..]));
            out.clearRetainingCapacity();
            return msg;
        }
    };
    const status_off =
        \\{"voice_status_result":{"enabled":false,"host":"victory","ffmpeg":true,"engines":[{"name":"whisper-turbo","available":false,"install_hint":"brew install whisper-cpp"},{"name":"whisper-base","available":false,"install_hint":"brew install whisper-cpp"},{"name":"parakeet","available":true,"install_hint":"uv tool install parakeet-mlx"}]}}
    ;

    // The engines offered are the daemon's machine's.
    app.runCommand("/voice setup");
    try std.testing.expect(try Sent.last(&output, arena.allocator()) == .voice_status);
    app.handleDaemonLine(try gpa.dupe(u8, status_off));
    try std.testing.expectEqual(PickerKind.voice_engine, app.picker_kind);
    app.voiceWizardEngineChosen(voice.Engine.whisper_turbo.label());
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "brew install whisper-cpp") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "on victory") != null);
    app.voiceWizardEngineChosen(voice.Engine.parakeet.label());
    try std.testing.expectEqual(PickerKind.voice_mode, app.picker_kind);
    app.voiceWizardModeChosen("toggle · press ctrl+space to start, press again to stop");
    const setup = (try Sent.last(&output, arena.allocator())).voice_setup;
    try std.testing.expectEqualStrings("parakeet", setup.engine);
    try std.testing.expectEqualStrings("toggle", setup.mode);

    app.handleDaemonLine(try gpa.dupe(u8, "{\"voice_setup_progress\":{\"done\":524288000,\"total\":1048576000}}"));
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "voice model on victory") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "50%") != null);
    app.handleDaemonLine(try gpa.dupe(u8, "{\"voice_setup_result\":{\"ok\":true}}"));
    try std.testing.expect(try Sent.last(&output, arena.allocator()) == .voice_status);
    app.handleDaemonLine(try gpa.dupe(u8, "{\"voice_status_result\":{\"enabled\":true,\"engine\":\"parakeet\",\"mode\":\"toggle\",\"host\":\"victory\",\"ffmpeg\":true}}"));
    try std.testing.expect(app.voice_rt.enabled);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "voice ready on victory") != null);

    // A recording goes to the daemon; the transcript to the tab it was for.
    app.voice_rt.phase = .transcribing;
    app.voice_rt.target_sid = 1;
    app.handleVoiceEvent(.{ .clip = try gpa.dupe(u8, "AUDIO") });
    const clip = (try Sent.last(&output, arena.allocator())).voice_transcribe;
    try std.testing.expectEqualStrings("QVVESU8=", clip.audio_base64);
    try app.saveActiveView();
    app.view.sid = 2;
    app.handleDaemonLine(try std.fmt.allocPrint(gpa, "{{\"voice_transcript\":{{\"request_id\":{d},\"text\":\"hello there\"}}}}", .{clip.request_id}));
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.text.items.len);
    try std.testing.expectEqualStrings("hello there", app.saved_views.get(1).?.editor.text.items);
    try std.testing.expect(app.voice_rt.phase == .idle);
}

// Case: a client new enough for remote voice, attached to a daemon from
// before it: no mic segment and ctrl+space did nothing, silently. An older
// daemon now leaves this client doing voice itself, from its own [voice].
test "over --remote, a daemon without remote voice leaves dictation local" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-old-daemon-voice");
    defer temp.deinit();
    const ffmpeg = try std.fmt.allocPrintSentinel(gpa, "{s}/ffmpeg", .{temp.path}, 0);
    defer gpa.free(ffmpeg);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ffmpeg, .data = "#!/bin/sh\n" });
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(ffmpeg, 0o700));
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", temp.path);

    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    conn.remote_voice = false;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .environ = &env, .remote_transport = true, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.cfg.voice_enabled = true;
    app.cfg.voice_engine = "whisper-turbo";
    app.cfg.voice_model = "/models/ggml-large-v3-turbo.bin";
    app.cfg.voice_stt_bin = "/usr/bin/whisper-cli";

    try std.testing.expect(!app.voiceOnDaemon());
    // Startup takes this machine's [voice], as before remote voice.
    app.initVoiceFromConfig();
    try std.testing.expect(app.voice_rt.enabled);
    try std.testing.expectEqualStrings("/usr/bin/whisper-cli", app.voice_rt.setup.?.stt_bin);
    // /voice setup is this machine's wizard, not a question to the daemon.
    app.runCommand("/voice setup");
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expectEqual(PickerKind.voice_engine, app.picker_kind);

    // A daemon that knows remote voice takes over.
    conn.remote_voice = true;
    try std.testing.expect(app.voiceOnDaemon());
}

test "bang stays local over SSH, double bang goes to the session daemon" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var remote: std.Io.Writer.Allocating = .init(gpa);
    defer remote.deinit();
    var local: std.Io.Writer.Allocating = .init(gpa);
    defer local.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &remote.writer;
    conn.remote_shell = true;
    var local_conn: attach.Conn = undefined;
    local_conn.gpa = gpa;
    local_conn.writer = &local.writer;
    local_conn.shell_capture = true;
    conn.shell_capture = true;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
        .remote_transport = true,
    };
    defer app.deinit();
    app.local.conn = &local_conn;
    try app.terminal_restore_cwd.appendSlice(gpa, "/client");
    try app.view.cwd.appendSlice(gpa, "/server");
    try std.testing.expectEqualStrings("/client", app.localShellCwd());
    for ([_][]const u8{ "! pwd", "!pwd", "!c pwd" }) |line| {
        app.runCommand(line);
        try std.testing.expect(app.local.state != null and !app.should_quit);
        try std.testing.expectEqualStrings("pwd", app.local.state.?.command);
        try std.testing.expectEqual(line[1] == 'c', app.local.state.?.capture);
        const req = app.local.state.?.request_id;
        app.local.leave(&app);
        if (line[1] == 'c') {
            // Switching hosts before the daemon answers must keep this
            // viewer until exit. Ignore output from unrelated tabs.
            app.local.handle(&app, try proto.encode(gpa, proto.DaemonMsg{ .shell_opened = .{ .request_id = req, .shell_id = 71 } }));
            app.local.handle(&app, try proto.encode(gpa, proto.DaemonMsg{ .shell_exited = .{ .shell_id = 72, .code = 0, .output = "other" } }));
            try std.testing.expect(app.clipboard_pending.items.len == 0);
            app.local.handle(&app, try proto.encode(gpa, proto.DaemonMsg{ .shell_exited = .{ .shell_id = 71, .code = 0, .output = "/client" } }));
            try std.testing.expectEqualStrings("/client", app.clipboard_pending.items);
        }
        local.clearRetainingCapacity();
    }
    app.view.editor.insertSlice("!c private argument");
    app.syncDraft(&app.view);
    app.view.editor.clear();
    app.view.editor.insertSlice("! private argument");
    app.syncDraft(&app.view);
    app.view.editor.clear();
    app.view.state = .running;
    app.reconnecting = true;
    app.submitInput("!");
    try std.testing.expect(!app.should_quit and app.local.state != null);
    try std.testing.expectEqual(@as(usize, 0), remote.written().len);
    const a = arena.allocator();
    const local_open = (try proto.decode(proto.ClientMsg, a, try a.dupe(u8, local.written()))).shell_open;
    try std.testing.expectEqual(@as(u64, 0), local_open.sid);
    try std.testing.expectEqualStrings("/client", local_open.cwd.?);
    try std.testing.expect(local_open.command == null);
    app.updateCompletionUnread(1, .running, .idle);
    try std.testing.expect(app.unread_completions.contains(1));
    app.local.leave(&app);
    try std.testing.expect(!app.unread_completions.contains(1));
    app.restoreDraft(1, "!pwd");
    try std.testing.expect(app.view.editor.isEmpty());
    try std.testing.expect(!app.inputBlockedDuringReconnect("!ls"));
    try std.testing.expect(!app.inputBlockedDuringReconnect("/host local"));
    try std.testing.expect(!app.inputBlockedDuringReconnect("/go work"));
    try std.testing.expect(app.inputBlockedDuringReconnect(" /host local"));
    try std.testing.expect(app.inputBlockedDuringReconnect("/hostile"));
    try std.testing.expect(app.inputBlockedDuringReconnect("!! ls"));
    try std.testing.expect(app.inputBlockedDuringReconnect("!rb"));
    app.reconnecting = false;
    app.view.state = .idle;
    app.runCommand("!!c pwd");
    const remote_open = (try proto.decode(proto.ClientMsg, a, try a.dupe(u8, remote.written()))).shell_open;
    try std.testing.expectEqual(@as(u64, 1), remote_open.sid);
    try std.testing.expectEqualStrings("pwd", remote_open.command.?);
    try std.testing.expect(remote_open.cwd == null and remote_open.capture);
}

test "a delayed search response cannot finish a newer search on another host" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var host: tui.Host = undefined;
    var origin = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer origin.deinit();
    host.app = .{ .host = &host, .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer host.app.deinit();
    origin.openSearchPrompt(0);
    origin.search.all_hosts = true;
    origin.search.pending = true;
    origin.search.waiting = 1;
    host.search_id = 2;
    host.search_target = &origin;
    host.app.replaceSearchHits(.{ .request_id = 1, .query = "build", .hits = &.{} });
    try std.testing.expect(origin.search.pending and host.search_target == &origin);
    host.app.replaceSearchHits(.{ .request_id = 2, .query = "build", .hits = &.{} });
    try std.testing.expect(!origin.search.pending and host.search_target == null);
}

test "bang rb expands to reboot with build" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    // A daemon without graceful handover: the client exits and re-execs.
    var legacy_conn: attach.Conn = undefined;
    legacy_conn.handover = false;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &legacy_conn,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.submitInput("!rb");
    try std.testing.expect(app.reboot_request.requested);
    try std.testing.expectEqual(RebuildScope.attached, app.reboot_request.rebuild);
    try std.testing.expect(!app.reboot_request.force);
    try std.testing.expect(app.should_quit);
    try std.testing.expectEqualStrings("!rb", app.view.editor.history.items[0]);
}

test "a reboot that hands over keeps this client running unless it rebuilds it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_]struct { input: []const u8, remote: bool, build: ?bool }{
        // Sent in place: this client is moved across like any other.
        .{ .input = "/reboot", .remote = false, .build = false },
        .{ .input = "/reboot --force", .remote = true, .build = false },
        // A remote daemon rebuilds its own checkout.
        .{ .input = "!rb", .remote = true, .build = true },
        // A local build replaces this client too: exit and re-exec.
        .{ .input = "!rb", .remote = false, .build = null },
        .{ .input = "!rbc", .remote = true, .build = null },
    }) |case| {
        var output: std.Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        conn.handover = true;
        var app = App{
            .gpa = gpa,
            .io = threaded.io(),
            .conn = &conn,
            .view = .{ .sid = 1, .editor = Editor.init(gpa) },
            .remote_transport = case.remote,
        };
        defer app.deinit();
        app.runCommand(case.input);
        const build = case.build orelse {
            try std.testing.expect(app.should_quit);
            try std.testing.expect(app.reboot_request.requested);
            try std.testing.expectEqual(@as(usize, 0), output.written().len);
            continue;
        };
        try std.testing.expect(!app.should_quit);
        try std.testing.expect(!app.reboot_request.requested);
        const line = std.mem.trimEnd(u8, output.written(), "\n");
        const reboot = (try proto.decode(proto.ClientMsg, arena.allocator(), try arena.allocator().dupe(u8, line))).reboot;
        try std.testing.expect(reboot.handover and reboot.suspend_sessions);
        try std.testing.expectEqual(build, reboot.build);
        try std.testing.expectEqual(std.mem.indexOf(u8, case.input, "--force") != null, reboot.force);
    }
}

test "bang rb supports client and both scopes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    // A daemon without graceful handover: the client exits and re-execs.
    var legacy_conn: attach.Conn = undefined;
    legacy_conn.handover = false;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &legacy_conn,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.runCommand("!rb client");
    try std.testing.expectEqual(RebuildScope.client, app.reboot_request.rebuild);

    app.should_quit = false;
    app.reboot_request = .{};
    app.runCommand("!rbc");
    try std.testing.expectEqual(RebuildScope.client, app.reboot_request.rebuild);
    try std.testing.expect(!app.reboot_request.force);
    try std.testing.expect(app.should_quit);

    app.should_quit = false;
    app.reboot_request = .{};
    app.runCommand("!rb both --force");
    try std.testing.expectEqual(RebuildScope.both, app.reboot_request.rebuild);
    try std.testing.expect(app.reboot_request.force);
}

test "plain reboot refuses a focused approval unless forced" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    // A daemon without graceful handover: the client exits and re-execs.
    var legacy_conn: attach.Conn = undefined;
    legacy_conn.handover = false;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &legacy_conn,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .state = .awaiting_approval,
        },
    };
    defer app.deinit();

    app.runCommand("/reboot");
    try std.testing.expect(!app.reboot_request.requested);
    try std.testing.expect(!app.should_quit);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "approval pending") != null);

    app.runCommand("/reboot --build --force");
    try std.testing.expect(app.reboot_request.requested);
    try std.testing.expectEqual(RebuildScope.attached, app.reboot_request.rebuild);
    try std.testing.expect(app.reboot_request.force);
    try std.testing.expect(app.should_quit);
}

test "pause commands preserve drafts and paused state survives tab metadata refresh" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .pause_supported = true, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.runCommand("/pause all --force");
    app.runCommand("/resume all");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"session_pause\":{\"sid\":7,\"all\":true,\"force\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"session_resume\":{\"sid\":7,\"all\":true}") != null);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 7, .state = .idle, .pause = .paused } }));
    app.view.editor.insertSlice("keep my draft");
    const before = output.written().len;
    app.submitInput(app.view.editor.text.items);
    try std.testing.expectEqual(before, output.written().len);
    try std.testing.expectEqualStrings("keep my draft", app.view.editor.text.items);
    app.replaceSessionSummaries(&.{.{ .sid = 7, .model = "local/testing", .title = "paused", .state = .idle, .status = "idle", .pause = .paused, .created_at = 0, .running = false }});
    try std.testing.expectEqual(proto.PauseState.paused, app.view.pause);
    app.view.state = .awaiting_approval;
    app.runCommand("!rb both");
    try std.testing.expect(app.reboot_request.requested);
    try std.testing.expect(app.should_quit);
}

test "guest login failures remain visible until the session is retried" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const guests = @import("../core/guest.zig");
    for ([_]guests.Backend{ .claude_code, .codex }) |which| {
        const note = guests.loginRequiredNote(which);
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 7, .state = .err, .err_text = note } }));
        try std.testing.expect(app.view.login_required);
        try std.testing.expectEqualStrings(note, app.notice.items);
        // Reattach can report the same error state without repeating its text.
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 7, .state = .err } }));
        try std.testing.expect(app.view.login_required);
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 7, .state = .running } }));
        try std.testing.expect(!app.view.login_required);
    }
}

test "standard editor key bindings map to commands" {
    const Case = struct { key: vaxis.Key, command: EditCommand };
    const cases = [_]Case{
        .{ .key = .{ .codepoint = vaxis.Key.left }, .command = .move_left },
        .{ .key = .{ .codepoint = 'b', .mods = .{ .ctrl = true } }, .command = .move_left },
        .{ .key = .{ .codepoint = vaxis.Key.right }, .command = .move_right },
        .{ .key = .{ .codepoint = 'f', .mods = .{ .ctrl = true } }, .command = .move_right },
        .{ .key = .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true } }, .command = .move_word_left },
        .{ .key = .{ .codepoint = 'b', .mods = .{ .alt = true } }, .command = .move_word_left },
        .{ .key = .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } }, .command = .move_word_right },
        .{ .key = .{ .codepoint = 'f', .mods = .{ .alt = true } }, .command = .move_word_right },
        .{ .key = .{ .codepoint = vaxis.Key.home }, .command = .move_line_start },
        .{ .key = .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, .command = .move_line_start },
        .{ .key = .{ .codepoint = vaxis.Key.end }, .command = .move_line_end },
        .{ .key = .{ .codepoint = 'e', .mods = .{ .ctrl = true } }, .command = .move_line_end },
        .{ .key = .{ .codepoint = vaxis.Key.backspace }, .command = .delete_before },
        .{ .key = .{ .codepoint = 'h', .mods = .{ .ctrl = true } }, .command = .delete_before },
        .{ .key = .{ .codepoint = vaxis.Key.delete }, .command = .delete_after },
        .{ .key = .{ .codepoint = 'd', .mods = .{ .ctrl = true } }, .command = .delete_after },
        .{ .key = .{ .codepoint = vaxis.Key.backspace, .mods = .{ .alt = true } }, .command = .delete_word_before },
        .{ .key = .{ .codepoint = 'w', .mods = .{ .ctrl = true } }, .command = .delete_word_before_whitespace },
        .{ .key = .{ .codepoint = vaxis.Key.delete, .mods = .{ .alt = true } }, .command = .delete_word_after },
        .{ .key = .{ .codepoint = 'd', .mods = .{ .alt = true } }, .command = .delete_word_after },
        .{ .key = .{ .codepoint = 'u', .mods = .{ .ctrl = true } }, .command = .delete_to_line_start },
        .{ .key = .{ .codepoint = 'k', .mods = .{ .ctrl = true } }, .command = .delete_to_line_end },
    };
    for (cases) |case| try std.testing.expectEqual(case.command, editCommand(case.key).?);

    try std.testing.expect(isPreviousInputRowKey(.{ .codepoint = vaxis.Key.up }));
    try std.testing.expect(isPreviousInputRowKey(.{ .codepoint = 'p', .mods = .{ .ctrl = true } }));
    try std.testing.expect(isNextInputRowKey(.{ .codepoint = vaxis.Key.down }));
    try std.testing.expect(!isNextInputRowKey(.{ .codepoint = 'n', .mods = .{ .ctrl = true } }));
    try std.testing.expect(isNewSessionKey(.{ .codepoint = 'n', .mods = .{ .ctrl = true } }));
    try std.testing.expect(!isNewSessionKey(.{ .codepoint = 'n' }));
}

test "tab shortcuts recognize option-arrows and normal-mode keys" {
    try std.testing.expectEqual(@as(?i8, 1), optionTabNavigationDirection(.{
        .codepoint = vaxis.Key.right,
        .mods = .{ .alt = true },
    }));
    try std.testing.expectEqual(@as(?i8, -1), optionTabNavigationDirection(.{
        .codepoint = vaxis.Key.left,
        .mods = .{ .alt = true },
    }));
    // macOS terminals commonly encode Option+Arrow as readline's Esc-f/Esc-b.
    try std.testing.expectEqual(@as(?i8, 1), optionTabNavigationDirection(.{
        .codepoint = 'f',
        .mods = .{ .alt = true },
    }));
    try std.testing.expectEqual(@as(?i8, -1), optionTabNavigationDirection(.{
        .codepoint = 'b',
        .mods = .{ .alt = true },
    }));
    try std.testing.expectEqual(@as(?i8, null), optionTabNavigationDirection(.{ .codepoint = vaxis.Key.right }));
    try std.testing.expectEqual(@as(?i8, null), optionTabNavigationDirection(.{
        .codepoint = vaxis.Key.right,
        .mods = .{ .alt = true, .shift = true },
    }));

    try std.testing.expectEqual(@as(?i8, 1), tabNavigationDirection(.{ .codepoint = '>' }));
    try std.testing.expectEqual(@as(?i8, -1), tabNavigationDirection(.{ .codepoint = '<' }));
    try std.testing.expectEqual(@as(?i8, 1), tabNavigationDirection(.{ .codepoint = vaxis.Key.right }));
    try std.testing.expectEqual(@as(?i8, -1), tabNavigationDirection(.{ .codepoint = vaxis.Key.left }));
    // Kitty reports the physical key plus shifted codepoint in its enhanced
    // keyboard mode; Key.matches must recognize that real terminal shape too.
    try std.testing.expectEqual(@as(?i8, 1), tabNavigationDirection(.{
        .codepoint = '.',
        .shifted_codepoint = '>',
        .text = ">",
        .mods = .{ .shift = true },
    }));
    try std.testing.expectEqual(@as(?i8, null), tabNavigationDirection(.{ .codepoint = 'h' }));
}

test "Ctrl+L clears transient view state without touching the draft" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .scroll_up = 12,
            .sel_anchor = .{ .line = 2, .col = 3 },
            .sel_dragging = true,
            .copy_pending = true,
        },
    };
    defer app.deinit();
    app.view.editor.insertSlice("draft survives");
    app.setNotice("old notice", .{});

    try handleKey(&app, .{ .codepoint = 'l', .mods = .{ .ctrl = true } });

    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expect(app.view.sel_anchor == null);
    try std.testing.expect(!app.view.sel_dragging);
    try std.testing.expect(!app.view.copy_pending);
    try std.testing.expect(app.refresh_requested);
    try std.testing.expectEqualStrings("", app.notice.items);
    try std.testing.expectEqualStrings("draft survives", app.view.editor.text.items);
}

test "Ctrl+C never exits an idle TUI or destroys its draft" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.view.editor.insertSlice("draft survives");

    try handleKey(&app, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });

    try std.testing.expect(!app.should_quit);
    try std.testing.expectEqualStrings("draft survives", app.view.editor.text.items);
    try std.testing.expectEqualStrings("nothing to interrupt · q or /quit exits", app.notice.items);
}

test "correlated session creation replies clear only the matching pending request" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .awaiting_new_session = true,
        .pending_new_session_request_id = 77,
        .reset_after_new_session = true,
    };
    defer app.deinit();
    try app.pending_new_cwd.appendSlice(gpa, "/work");

    const unrelated = try proto.encode(gpa, proto.DaemonMsg{ .err = .{
        .code = "request_failed",
        .msg = "other request failed",
        .request_id = 76,
    } });
    app.handleDaemonLine(unrelated);
    try std.testing.expect(app.awaiting_new_session);
    try std.testing.expect(app.reset_after_new_session);
    try std.testing.expectEqual(@as(u64, 77), app.pending_new_session_request_id);

    const matching = try proto.encode(gpa, proto.DaemonMsg{ .err = .{
        .code = "request_failed",
        .msg = "create failed",
        .request_id = 77,
    } });
    app.handleDaemonLine(matching);
    try std.testing.expect(!app.awaiting_new_session);
    try std.testing.expect(!app.reset_after_new_session);
    try std.testing.expectEqual(@as(u64, 0), app.pending_new_session_request_id);
    try std.testing.expectEqual(@as(usize, 0), app.pending_new_cwd.items.len);
}

test "ctrl-n opens the new session in the current tab's directory and model" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr("/tmp/some/project");
    app.setModelStr("vendor/tab-model");
    app.view.effort = .high;
    try handleKey(&app, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try std.testing.expect(app.awaiting_new_session);
    try std.testing.expectEqualStrings("/tmp/some/project", app.pending_new_cwd.items);
    const line = std.mem.trimEnd(u8, output.written(), "\n");
    const msg = try proto.decode(proto.ClientMsg, arena.allocator(), line);
    try std.testing.expectEqualStrings("/tmp/some/project", msg.session_create.cwd);
    try std.testing.expectEqualStrings("vendor/tab-model", msg.session_create.model);
    try std.testing.expectEqual(proto.ReasoningEffort.high, msg.session_create.effort);
    // Not a shell: no shell to ask where it is.
    try std.testing.expectEqual(@as(u64, 0), msg.session_create.cwd_from_sid);

    // The created tab keeps both even before the daemon's upsert lands.
    app.handleSessionCreated(2, app.pending_new_session_request_id);
    try std.testing.expectEqual(@as(u64, 2), app.view.sid);
    try std.testing.expectEqualStrings("vendor/tab-model", app.view.model.items);
    try std.testing.expectEqualStrings("/tmp/some/project", app.view.cwd.items);
}

test "ctrl-n from a shell session asks the daemon for the shell's current directory" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 7, .title = "", .cwd = "/where/it/opened", .model = "m", .status = "idle", .created_at = 7, .running = false, .shell_id = 3 },
    });
    app.setCwdStr("/where/it/opened");
    try app.newSession();
    const msg = try proto.decode(proto.ClientMsg, arena.allocator(), std.mem.trimEnd(u8, output.written(), "\n"));
    try std.testing.expectEqual(@as(u64, 7), msg.session_create.cwd_from_sid);
    // The tab's directory still goes along, for a shell that has gone.
    try std.testing.expectEqualStrings("/where/it/opened", msg.session_create.cwd);
}

test "reset opens a blank session before archiving idle trees and preserves active work" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_]bool{ false, true }) |has_active| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        const original_sid: u64 = if (has_active) 30 else 10;
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = original_sid, .editor = Editor.init(gpa) } };
        defer app.deinit();
        app.replaceSessionSummaries(&.{
            .{ .sid = 10, .title = "old", .model = "m", .status = "idle", .created_at = 10, .running = false },
            .{ .sid = 11, .parent_sid = 10, .kind = .task_child, .title = "finished", .model = "m", .status = "done", .state = .done, .created_at = 11, .running = false },
            .{ .sid = 20, .title = "parent", .model = "m", .status = "idle", .created_at = 20, .running = false },
            .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .title = "approval", .model = "m", .status = "idle", .state = if (has_active) .awaiting_approval else .idle, .created_at = 21, .running = false },
            .{ .sid = 22, .parent_sid = 20, .kind = .task_child, .title = "failed", .model = "m", .status = "err", .state = .err, .created_at = 22, .running = false },
            .{ .sid = 30, .title = "working", .model = "m", .status = "idle", .state = if (has_active) .running else .idle, .created_at = 30, .running = has_active },
        });
        app.pushBlock(.assistant_msg, "old transcript", "", .ok);
        app.view.editor.insertSlice("/rese");
        const suggestions = try commandSuggestions(&app, arena.allocator());
        try std.testing.expectEqual(@as(usize, 1), suggestions.len);
        try std.testing.expectEqualStrings("/reset", suggestions[0].replacement);
        app.view.editor.clear();
        app.runCommand("/reset");
        try std.testing.expect(app.reset_after_new_session);
        try std.testing.expect(app.awaiting_new_session);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "session_create") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "session_archive") == null);
        const request_id = app.pending_new_session_request_id;
        const before_repeat = output.written().len;
        app.runCommand("/reset");
        try std.testing.expectEqual(before_repeat, output.written().len);
        app.handleSessionCreated(99, request_id + 1);
        try std.testing.expectEqual(original_sid, app.view.sid);
        app.handleSessionCreated(99, request_id);
        try std.testing.expectEqual(@as(u64, 99), app.view.sid);
        try std.testing.expect(!app.reset_after_new_session);
        try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.view.editor.text.items.len);
        try std.testing.expectEqual(Mode.insert, app.mode);

        var archived: std.ArrayList(u64) = .empty;
        defer archived.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
        while (lines.next()) |line| {
            const msg = try proto.decode(proto.ClientMsg, arena.allocator(), line);
            switch (msg) {
                .session_archive => |a| try archived.append(gpa, a.sid),
                .session_kill, .interrupt => return error.ResetInterruptedWork,
                else => {},
            }
        }
        try std.testing.expectEqual(@as(usize, if (has_active) 2 else 3), archived.items.len);
        for (archived.items) |sid| {
            try std.testing.expect(sid == 10 or (if (has_active) sid == 22 else sid == 20 or sid == 30));
        }
        // Deliver the daemon's archive deltas and empty replay. Only a fresh
        // session remains when everything was idle; active trees survive.
        for ([_]u64{ 10, 11, 20, 21, 22, 30 }) |sid| {
            if (has_active and (sid == 20 or sid == 21 or sid == 30)) continue;
            app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_remove = .{ .sid = sid } }));
        }
        app.upsertSessionSummary(.{ .sid = 99, .title = "", .model = "m", .status = "idle", .created_at = 99, .running = false });
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{ .sid = 99, .oldest_seq = 0, .newest_seq = 0, .has_older = false } }));
        try std.testing.expectEqual(@as(usize, if (has_active) 4 else 1), app.sessions.items.len);
        try std.testing.expect(!app.view.history_loading);
        try std.testing.expectEqual(proto.SessionState.idle, app.view.state);
        try std.testing.expectEqual(@as(usize, if (has_active) 1 else 0), app.saved_views.count());
        if (has_active) {
            const saved = app.saved_views.get(30).?;
            try std.testing.expectEqual(proto.SessionState.running, saved.state);
            try std.testing.expectEqualStrings("old transcript", saved.blocks.items[0].text);
        }
    }
}

test "reset does not hijack a pending new session or accept arguments" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) }, .awaiting_new_session = true };
    defer app.deinit();
    app.runCommand("/reset");
    try std.testing.expect(!app.reset_after_new_session);
    try std.testing.expectEqualStrings("new session already being created", app.notice.items);
    app.awaiting_new_session = false;
    app.runCommand("/reset force");
    try std.testing.expect(!app.reset_after_new_session);
    try std.testing.expectEqualStrings("usage: /reset", app.notice.items);
}

test "idle recap stays in scrollback across Escape and the next turn" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .recaps_supported = true, .view = .{ .sid = 1, .editor = Editor.init(gpa), .last_seq = 3 } };
    defer app.deinit();
    app.view.recap.changed(1000);
    app.maybeRequestRecap(180_999);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    app.view.editor.insertSlice("draft");
    app.maybeRequestRecap(181_000);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    app.view.editor.clear();
    app.maybeRequestRecap(181_000);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "session_recap") != null);
    const sent = output.written().len;
    app.maybeRequestRecap(190_000);
    try std.testing.expectEqual(sent, output.written().len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_recap = .{ .sid = 1, .seq = 2, .text = "stale" } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_recap = .{ .sid = 1, .seq = 3, .text = "Login fixed; deploy next.", .generated = true } }));
    try std.testing.expectEqualStrings("Login fixed; deploy next.", app.view.blocks.items[0].text);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    app.maybeRequestRecap(999_000);
    try std.testing.expectEqual(sent, output.written().len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 1, .state = .running } }));
    try std.testing.expectEqualStrings("Login fixed; deploy next.", app.view.blocks.items[0].text);
    app.maybeRequestRecap(std.math.maxInt(i64));
    try std.testing.expectEqual(sent, output.written().len);
}

test "recap renders in the transcript while drafting without reserving composer space" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &env, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.pushBlock(.assistant_msg, "Work complete.", "", .ok);
    try app.view.appendRecap(gpa, 3, "Login fixed. Deployment is pending.", true);
    try app.view.appendRecap(gpa, 3, "duplicate", true);
    try std.testing.expectEqual(@as(usize, 2), app.view.blocks.items.len);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try draw(&app, &vx, arena.allocator());
    const with_recap = app.view.last_view_h;
    var recap_row: ?u16 = null;
    for (0..app.view.last_view_h) |row| {
        if (vx.window().readCell(2, @intCast(row + app.tabBarRows()))) |cell| {
            if (std.mem.eql(u8, cell.char.grapheme, "R")) recap_row = @intCast(row + app.tabBarRows());
        }
    }
    try std.testing.expect(recap_row != null);
    app.view.editor.insertSlice("draft");
    try draw(&app, &vx, arena.allocator());
    try std.testing.expectEqual(with_recap, app.view.last_view_h);
    try std.testing.expectEqualStrings("R", vx.window().readCell(2, recap_row.?).?.char.grapheme);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expectEqualStrings("Login fixed. Deployment is pending.", app.view.blocks.items[1].text);
}

test "session picker reserves archive chords without stealing filter text" {
    try std.testing.expect(isArchivePickerKey(.session, .{ .codepoint = vaxis.Key.delete }));
    try std.testing.expect(isArchivePickerKey(.session, .{ .codepoint = 'd', .mods = .{ .ctrl = true } }));
    try std.testing.expect(!isArchivePickerKey(.session, .{ .codepoint = 'a' }));
    try std.testing.expect(!isArchivePickerKey(.session, .{ .codepoint = 'q' }));
    try std.testing.expect(!isArchivePickerKey(.model, .{ .codepoint = vaxis.Key.delete }));
}

test "Ctrl+N aliases /new in either mode while pickers keep navigation" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        // Avoid touching the deliberately absent test connection: this also
        // verifies key repeat cannot issue a second create request.
        .awaiting_new_session = true,
    };
    defer app.deinit();
    app.view.editor.insertSlice("draft survives");

    for ([_]Mode{ .insert, .normal }) |mode| {
        app.mode = mode;
        try handleKey(&app, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
        try std.testing.expectEqualStrings("new session already being created", app.notice.items);
        try std.testing.expectEqualStrings("draft survives", app.view.editor.text.items);
    }

    app.awaiting_new_session = false;
    app.picker_kind = .effort;
    app.picker = 0;
    try handleKey(&app, .{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(?usize, 1), app.picker);
    try std.testing.expect(!app.awaiting_new_session);
}

test "staging images inserts numbered prompt placeholders" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.view.editor.insertSlice("compare");
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "first.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "AA=="),
    });
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "second.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "AA=="),
    });

    try std.testing.expectEqualStrings("compare [image #1] [image #2] ", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 2), app.view.attachments.items.len);
}

test "deleting an image placeholder removes the block atomically and drops it from submit" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();

    // Paste image #1, delete trailing space + whole [image #1] block, submit plain text -> 0 attachments.
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "one.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "T05F"),
    });
    try std.testing.expectEqualStrings("[image #1] ", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqualStrings("[image #1]", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqualStrings("", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), app.view.attachments.items.len);

    // Submitting an empty prompt after deleting the only image sends nothing.
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 0), output.written().len);

    // Submitting text after deleting the image sends only the text.
    app.view.editor.insertSlice("just text");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const first_line = std.mem.trimEnd(u8, output.written(), "\n");
    const first_msg = try proto.decode(proto.ClientMsg, arena.allocator(), first_line);
    try std.testing.expectEqualStrings("just text", first_msg.input.text);
    try std.testing.expectEqual(@as(usize, 0), first_msg.input.attachments.len);

    // Paste two images, delete [image #1], keep [image #2] -> only #2 is uploaded and its label is stripped.
    output.clearRetainingCapacity();
    app.view.state = .idle;
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "first.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "RklSU1Q="),
    });
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "second.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "U0VDT05E"),
    });
    try std.testing.expectEqualStrings("[image #1] [image #2] ", app.view.editor.text.items);
    app.view.editor.cursor = 0;
    try handleKey(&app, .{ .codepoint = vaxis.Key.delete });
    try std.testing.expectEqualStrings(" [image #2] ", app.view.editor.text.items);
    app.view.editor.moveLineEnd();
    app.view.editor.insertSlice("only second");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    const second_line = std.mem.trimEnd(u8, output.written(), "\n");
    const second_msg = try proto.decode(proto.ClientMsg, arena.allocator(), second_line);
    try std.testing.expectEqualStrings("only second", second_msg.input.text);
    try std.testing.expectEqual(@as(usize, 1), second_msg.input.attachments.len);
    try std.testing.expectEqualStrings("second.png", second_msg.input.attachments[0].name);
    try std.testing.expectEqualStrings("U0VDT05E", second_msg.input.attachments[0].data_base64);

    // Ctrl+U followed by Esc u (undo) brings the image back and submits it.
    output.clearRetainingCapacity();
    app.view.state = .idle;
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "undo.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "VU5ETw=="),
    });
    try handleKey(&app, .{ .codepoint = 'u', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try handleKey(&app, .{ .codepoint = 'u' });
    try std.testing.expectEqualStrings("[image #1] ", app.view.editor.text.items);
    app.mode = .insert;
    app.view.editor.insertSlice("restored");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    const third_line = std.mem.trimEnd(u8, output.written(), "\n");
    const third_msg = try proto.decode(proto.ClientMsg, arena.allocator(), third_line);
    try std.testing.expectEqualStrings("restored", third_msg.input.text);
    try std.testing.expectEqual(@as(usize, 1), third_msg.input.attachments.len);
    try std.testing.expectEqualStrings("undo.png", third_msg.input.attachments[0].name);

    // Deleting one of four images frees a slot for a new attachment, and submitting
    // recalled history does not carry a stashed draft's image with it.
    output.clearRetainingCapacity();
    app.view.state = .idle;
    app.view.editor.pushHistory("previous prompt");
    for (0..4) |_| {
        app.addAttachment(.{
            .name = try gpa.dupe(u8, "slot.png"),
            .mime = try gpa.dupe(u8, "image/png"),
            .data_base64 = try gpa.dupe(u8, "U0xPVA=="),
        });
    }
    try std.testing.expectEqual(@as(usize, 4), app.activeAttachmentCount());
    // Delete the 4th placeholder (trailing space + [image #4]) to free one slot.
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace });
    try handleKey(&app, .{ .codepoint = vaxis.Key.backspace });
    try std.testing.expectEqual(@as(usize, 3), app.activeAttachmentCount());
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "fifth.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "RklGVEg="),
    });
    try std.testing.expectEqual(@as(usize, 4), app.activeAttachmentCount());
    // Recall history with Up and submit -> sends history text with 0 attachments.
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("previous prompt", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    const fourth_line = std.mem.trimEnd(u8, output.written(), "\n");
    const fourth_msg = try proto.decode(proto.ClientMsg, arena.allocator(), fourth_line);
    try std.testing.expectEqualStrings("previous prompt", fourth_msg.input.text);
    try std.testing.expectEqual(@as(usize, 0), fourth_msg.input.attachments.len);
}

test "Ctrl+W opens pane commands at an empty prompt and Ctrl+D alone archives" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    const ctrl_d = vaxis.Key{ .codepoint = 'd', .mods = .{ .ctrl = true } };
    const ctrl_w = vaxis.Key{ .codepoint = 'w', .mods = .{ .ctrl = true } };

    try std.testing.expect(isArchiveCurrentKey(&app, ctrl_d));
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_w));
    try handleKey(&app, ctrl_w);
    try std.testing.expect(app.pane_prefix);
    app.pane_prefix = false;
    app.mode = .normal;
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_d));
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_w));
    try handleKey(&app, ctrl_w);
    try std.testing.expect(app.pane_prefix);
    app.pane_prefix = false;
    app.mode = .insert;
    try std.testing.expect(!isArchiveCurrentKey(&app, .{ .codepoint = 'd' }));
    try std.testing.expect(!isArchiveCurrentKey(&app, .{ .codepoint = 'w' }));

    app.view.editor.insertSlice("draft survives");
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_d));
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_w));
    try handleKey(&app, ctrl_w);
    try std.testing.expect(!app.pane_prefix);
    try std.testing.expectEqualStrings("draft ", app.view.editor.text.items);
    app.view.editor.clear();

    try app.view.attachments.append(gpa, .{
        .name = try gpa.dupe(u8, "image.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "AA=="),
    });
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_d));
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_w));
    app.clearAttachments();

    app.copy_cursor = .{ .line = 0, .col = 0 };
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_d));
    try std.testing.expect(!isArchiveCurrentKey(&app, ctrl_w));
    app.copy_cursor = null;

    // The shared /archive path retains its running-session guard.
    app.view.state = .running;
    try handleKey(&app, ctrl_w);
    try std.testing.expect(app.pane_prefix);
    app.pane_prefix = false;
    try handleKey(&app, ctrl_d);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "interrupt it first") != null);
}

test "Escape closes an active picker, then a bare Escape returns to insert" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .mode = .normal,
        .picker = 0,
    };
    defer app.deinit();
    app.view.editor.insertSlice("draft survives");

    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expect(app.picker == null);

    // Nothing pending: Esc is the way back to typing; the draft survives.
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqualStrings("draft survives", app.view.editor.text.items);
}

test "question mark opens modal shortcut help in normal mode" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .scroll_up = 8,
        },
        .mode = .normal,
    };
    defer app.deinit();

    try handleKey(&app, .{ .codepoint = '?' });
    try std.testing.expect(app.shortcut_help);

    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(usize, 8), app.view.scroll_up);
    try std.testing.expect(app.shortcut_help);

    try handleKey(&app, .{ .codepoint = 'q' });
    try std.testing.expect(!app.shortcut_help);
    try std.testing.expect(!app.should_quit);

    try handleKey(&app, .{ .codepoint = '?' });
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!app.shortcut_help);
    try std.testing.expectEqual(Mode.normal, app.mode);
}

test "a A I enter insert mode with vim cursor placement" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.editor.insertSlice("hello");
    app.view.editor.moveLineStart();
    app.mode = .normal;

    try handleKey(&app, .{ .codepoint = 'A', .mods = .{ .shift = true } });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqual(app.view.editor.text.items.len, app.view.editor.cursor);

    app.mode = .normal;
    try handleKey(&app, .{ .codepoint = 'I', .mods = .{ .shift = true } });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.cursor);

    app.mode = .normal;
    try handleKey(&app, .{ .codepoint = 'a' });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqual(@as(usize, 1), app.view.editor.cursor);
}

test "archive has no single-key binding; a enters insert even mid-turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .state = .running,
        },
        .mode = .normal,
    };
    defer app.deinit();

    try handleKey(&app, .{ .codepoint = 'a' });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqual(@as(usize, 0), app.notice.items.len);
}

test "selection is character precise on one or many lines" {
    const same = Selection.init(.{ .line = 4, .col = 8 }, .{ .line = 4, .col = 2 });
    const same_cols = same.columns(4, 20).?;
    try std.testing.expectEqual(@as(usize, 2), same_cols.start);
    try std.testing.expectEqual(@as(usize, 9), same_cols.end);

    const multi = Selection.init(.{ .line = 2, .col = 3 }, .{ .line = 4, .col = 5 });
    const first = multi.columns(2, 10).?;
    try std.testing.expectEqual(@as(usize, 3), first.start);
    try std.testing.expectEqual(@as(usize, 10), first.end);
    const middle = multi.columns(3, 10).?;
    try std.testing.expectEqual(@as(usize, 0), middle.start);
    try std.testing.expectEqual(@as(usize, 10), middle.end);
    const last = multi.columns(4, 10).?;
    try std.testing.expectEqual(@as(usize, 0), last.start);
    try std.testing.expectEqual(@as(usize, 6), last.end);
    try std.testing.expect(multi.columns(1, 10) == null);
}

test "one-line composer and scrollback prompt cards are three rows" {
    try std.testing.expectEqual(@as(usize, 3), inputPanelHeight(1));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapPromptCard(arena, &lines, "ship it", 80);

    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expect(lines.items[0].fill_style != null);
    try std.testing.expectEqualStrings(" ❯ ", lines.items[1].text);
    try std.testing.expectEqualStrings("ship it", lines.items[1].text2);
    try std.testing.expect(lines.items[2].fill_style != null);
}

test "reasoning cards use assistant-priority text and remain inset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;
    try wrapReasoningCard(
        arena,
        &lines,
        "I am checking the implementation evidence before mapping it against the milestone exit criteria.",
        38,
    );

    // Content-only: no leading/trailing blanks — the layout loop owns air.
    try std.testing.expect(lines.items.len >= 2); // wrapped body
    try std.testing.expectEqualStrings("  · ", lines.items[0].text);
    try std.testing.expect(lines.items[0].style.bold);
    try std.testing.expect(lines.items[lines.items.len - 1].text2.len > 0);
    // Commentary has the same foreground priority as final assistant prose.
    try std.testing.expect(!lines.items[0].style2.italic);
    try std.testing.expect(!lines.items[0].style2.bold);
    try std.testing.expectEqual(Palette.assistant, lines.items[0].style2);
    try std.testing.expectEqual(Palette.assistant, Palette.reasoning);
    for (lines.items) |line| {
        // Flat CC-style narration: no background panel, ever — a filled
        // card highlighted the least important content and its padding
        // could not sit symmetric against reused separator rows.
        try std.testing.expect(line.fill_style == null);
        try std.testing.expect(displayWidth(try lineText(arena, line)) <= 36);
    }
}

test "bash previews distinguish commands flags operators strings and paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = "git log --oneline --decorate -8 && printf '\\n--- current ---\\n' && git diff --stat ./src";
    const spans = try shellCommandSpans(arena, command, 0);

    const first_git = syntaxForBytes(spans, 0, 1).?;
    const flag_at = std.mem.indexOf(u8, command, "--oneline").?;
    const operator_at = std.mem.indexOf(u8, command, "&&").?;
    const string_at = std.mem.indexOfScalar(u8, command, '\'').?;
    const printf_at = std.mem.indexOf(u8, command, "printf").?;
    const path_at = std.mem.indexOf(u8, command, "./src").?;

    try std.testing.expect(vaxis.Color.eql(first_git.fg, Palette.shell_executable.fg));
    try std.testing.expect(vaxis.Color.eql(syntaxForBytes(spans, flag_at, flag_at + 1).?.fg, Palette.shell_flag.fg));
    try std.testing.expect(vaxis.Color.eql(syntaxForBytes(spans, operator_at, operator_at + 1).?.fg, Palette.shell_operator.fg));
    try std.testing.expect(vaxis.Color.eql(syntaxForBytes(spans, string_at, string_at + 1).?.fg, Palette.shell_string.fg));
    try std.testing.expect(vaxis.Color.eql(syntaxForBytes(spans, printf_at, printf_at + 1).?.fg, Palette.shell_executable.fg));
    try std.testing.expect(vaxis.Color.eql(syntaxForBytes(spans, path_at, path_at + 1).?.fg, Palette.shell_path.fg));
}

test "git oneline output separates hash refs and subject" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const line = "d892bef (HEAD -> main) Polish TUI output and reasoning controls";
    const spans = try gitLogSpans(arena_state.allocator(), line, 4);

    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(@as(usize, 4), spans[0].start);
    try std.testing.expectEqual(@as(usize, 11), spans[0].end);
    try std.testing.expect(vaxis.Color.eql(spans[0].style.fg, Palette.git_hash.fg));
    try std.testing.expect(vaxis.Color.eql(spans[1].style.fg, Palette.git_ref.fg));
    try std.testing.expectEqual(@as(usize, 0), (try gitLogSpans(arena_state.allocator(), "not a git log line", 4)).len);
}

test "status metadata is compact without losing its identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "anthropic/claude-sonnet-4.5",
        try statusModel(arena, "openrouter/anthropic/claude-sonnet-4.5"),
    );
    try std.testing.expectEqualStrings(
        "◇ fable",
        try statusModel(arena, "claudecode/fable"),
    );
    try std.testing.expectEqualStrings(
        "◇ codex/default",
        try statusModel(arena, "codex/default"),
    );
    try std.testing.expectEqualStrings("ctx n/a", try statusContext(arena, true, false, 0, 0));
    try std.testing.expectEqualStrings("(using api credits)", try statusContext(arena, true, true, 0, 0));
    // A guest that has reported its window gets the gauge.
    try std.testing.expectEqualStrings("ctx 3%", try statusContext(arena, true, false, 30_000, 1_000_000));
    try std.testing.expectEqualStrings("ctx 3% (using api credits)", try statusContext(arena, true, true, 30_000, 1_000_000));
    try std.testing.expectEqualStrings("ctx 12%", try statusContext(arena, false, false, 24_000, 200_000));
    try std.testing.expectEqualStrings("", try statusContext(arena, false, false, 0, 0));
    try std.testing.expectEqualStrings(
        "~/Work/marlin",
        try statusCwd(arena, "/Users/jespern/Work/marlin", "/Users/jespern"),
    );
    try std.testing.expectEqualStrings(
        "/opt/marlin",
        try statusCwd(arena, "/opt/marlin", "/Users/jespern"),
    );
}

test "status location identifies the daemon host and strips its domain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("buildbox:~/project", try tui.statusLocation(arena, "buildbox.example.com", "/home/me/project", "/home/me"));
    try std.testing.expectEqualStrings("laptop:/s/project", try tui.statusLocation(arena, "laptop", "/srv/project", ""));
    try std.testing.expectEqualStrings("⌂:~/W/marlin", try tui.statusLocation(arena, "⌂", "/home/me/Work/marlin", "/home/me"));
    try std.testing.expectEqualStrings("v:~/.c/日本語", try tui.statusLocation(arena, "v", "/home/me/.config/日本語", "/home/me"));
    try std.testing.expectEqualStrings("~/日/project", try tui.statusLocation(arena, "", "/home/me/日本語/project", "/home/me"));
    try std.testing.expectEqualStrings("~/project", try tui.statusLocation(arena, "", "/home/me/project", "/home/me"));
}

test "diff language comes from edit summaries or git target paths" {
    try std.testing.expectEqual(
        SyntaxLanguage.zig,
        diffLanguage("replaced 1 occurrence(s) in src/client/tui.zig\n@@ -1,2 +1,2 @@"),
    );
    try std.testing.expectEqual(
        SyntaxLanguage.javascript,
        diffLanguage("diff --git a/web/app.ts b/web/app.ts\n--- a/web/app.ts\n+++ b/web/app.ts\n@@ -1 +1 @@"),
    );
    try std.testing.expectEqual(SyntaxLanguage.generic, diffLanguage("@@ -1 +1 @@"));
}

test "diff rows combine subtle surfaces with syntax foregrounds" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.ArrayList(Line) = .empty;

    var nums: DiffLineNumbers = .{};
    _ = try appendDiffLine(arena, &lines, "  ", "+    const msg = \"hello\";", .zig, Palette.tool_out, &nums);
    // A hunk header renders only its enclosing-declaration context…
    try std.testing.expect(try appendDiffLine(arena, &lines, "  ", "@@ -4,1 +4,1 @@ pub fn greet() void {", .zig, Palette.tool_out, &nums));
    _ = try appendDiffLine(arena, &lines, "  ", "+    greet();", .zig, Palette.tool_out, &nums);
    _ = try appendDiffLine(arena, &lines, "  ", "-    farewell();", .zig, Palette.tool_out, &nums);
    try std.testing.expectEqual(@as(usize, 4), lines.items.len);
    // …while a bare one (no context) feeds the gutter and renders nothing.
    try std.testing.expect(!try appendDiffLine(arena, &lines, "  ", "@@ -9,1 +9,1 @@", .zig, Palette.tool_out, &nums));
    try std.testing.expectEqual(@as(usize, 4), lines.items.len);

    // Before any hunk header: no number. After: new-file numbers for adds,
    // old-file numbers for deletions.
    try std.testing.expectEqualStrings("     4 +", lines.items[2].text);
    try std.testing.expectEqualStrings("     4 -", lines.items[3].text);

    const added = lines.items[0];
    try std.testing.expectEqualStrings("  +", added.text);
    try std.testing.expectEqualStrings("    const msg = \"hello\";", added.text2);
    try std.testing.expect(added.fill_style != null);
    try std.testing.expect(vaxis.Color.eql(added.fill_style.?.bg, Palette.diff_add_bg));
    try std.testing.expect(added.syntax.len >= 2); // `const` + string

    const hunk = lines.items[1];
    try std.testing.expect(std.mem.indexOf(u8, hunk.text, "@@") == null); // machinery hidden
    try std.testing.expect(std.mem.indexOf(u8, hunk.text2, "pub fn greet") != null);
    try std.testing.expect(hunk.syntax.len >= 3); // pub + fn + greet

    var screen = try vaxis.Screen.init(gpa, .{
        .rows = 1,
        .cols = 48,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(gpa);
    const win = vaxis.Window{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 48,
        .height = 1,
        .screen = &screen,
    };
    win.fill(.{ .style = added.fill_style.? });
    _ = win.print(&.{
        .{ .text = added.text, .style = added.style },
        .{ .text = added.text2, .style = added.style2 },
    }, .{ .wrap = .none });
    applyLineSyntax(win, 0, added);

    // Three gutter cells + four spaces puts the `c` in `const` at column 7.
    const keyword_cell = win.readCell(7, 0).?;
    try std.testing.expect(vaxis.Color.eql(keyword_cell.style.bg, Palette.diff_add_bg));
    try std.testing.expect(vaxis.Color.eql(keyword_cell.style.fg, Palette.syntax_keyword.fg));
}

test "plain and Markdown URLs become safe clickable spans" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "See https://marlin.wtf/docs, then [the repo](https://github.com/jespern/marlin).";
    const spans = try findLinkSpans(arena, text);

    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expectEqualStrings("https://marlin.wtf/docs", spans[0].uri);
    try std.testing.expectEqualStrings("the repo", text[spans[1].start..spans[1].end]);
    try std.testing.expectEqualStrings("https://github.com/jespern/marlin", spans[1].uri);
    try std.testing.expectEqualStrings(spans[1].uri, spans[2].uri);

    const unsafe = try findLinkSpans(arena, "[nope](javascript:alert(1)) file:///tmp/secret");
    try std.testing.expectEqual(@as(usize, 0), unsafe.len);
}

test "wrapped URL pieces retain the complete OSC 8 destination" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const uri = "https://example.test/really/long/path";
    const text = "see " ++ uri;
    var lines: std.ArrayList(Line) = .empty;
    try wrapPrefixed(arena, &lines, "", text, Palette.assistant, 16);

    var linked_lines: usize = 0;
    for (lines.items) |line| {
        if (line.links.len == 0) continue;
        linked_lines += 1;
        for (line.links) |link| try std.testing.expectEqualStrings(uri, link.uri);
    }
    try std.testing.expect(linked_lines >= 2);
}

test "link spans attach OSC 8 metadata to rendered cells" {
    const gpa = std.testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{
        .rows = 1,
        .cols = 32,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    defer screen.deinit(gpa);
    const win = vaxis.Window{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 32,
        .height = 1,
        .screen = &screen,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const text = "go https://marlin.wtf";
    const line = Line{
        .text = text,
        .style = Palette.assistant,
        .links = try findLinkSpans(arena_state.allocator(), text),
        .links_resolved = true,
    };
    _ = win.printSegment(.{ .text = text }, .{ .wrap = .none });
    applyLineLinks(win, 0, line);

    const linked = win.readCell(3, 0).?;
    try std.testing.expectEqualStrings("https://marlin.wtf", linked.link.uri);
    try std.testing.expectEqual(vaxis.Cell.Style.Underline.single, linked.style.ul_style);
    try std.testing.expectEqualStrings("", win.readCell(0, 0).?.link.uri);
}

test "file links preview and copy their path while drags select the visible label" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &env, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    conn.otel_enabled = false;
    conn.otel_content = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.applyBlock(.{ .id = 1, .session_id = 1, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .assistant_msg = .{ .text = "See [notes](</My Files/notes.md:42>)" } } });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    var verdicts = TransportVerdicts{};
    try draw(&app, &vx, arena);
    try vx.render(&output.writer);
    const row = try paintedRow(arena, vx.window(), 1);
    try std.testing.expect(std.mem.indexOf(u8, row, "See notes") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "/My Files") == null);
    const col = for (0..80) |x| {
        if (vx.window().readCell(@intCast(x), 1).?.link.uri.len > 0) break x;
    } else return error.MissingFileLink;
    var mouse = vaxis.Mouse{ .row = 1, .col = @intCast(col), .button = .none, .mods = .{}, .type = .motion };
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    try draw(&app, &vx, arena);
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, vx.window(), 11), "/My Files/notes.md") != null);
    try dispatchEvent(&app, &vx, undefined, gpa, .mouse_leave, &verdicts);
    try draw(&app, &vx, arena);
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, vx.window(), 11), "/My Files") == null);

    mouse.type = .press;
    mouse.button = .left;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    try draw(&app, &vx, arena);
    try vx.render(&output.writer);
    mouse.type = .release;
    mouse.button = .none;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    try std.testing.expect(!app.view.copy_pending and app.view.sel_anchor == null);
    const start = output.written().len;
    try app.flushFileCopy(&vx, &output.writer, arena);
    try std.testing.expectEqualStrings("\x1b]52;c;L015IEZpbGVzL25vdGVzLm1k\x1b\\", output.written()[start..]);
    try std.testing.expectEqualStrings("copied file path", app.notice.items);

    // A redraw can put a different destination under the same label.
    mouse.type = .press;
    mouse.button = .left;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    var changed = vx.window().readCell(@intCast(col), 1).?;
    changed.link.uri = "file:///other";
    vx.window().writeCell(@intCast(col), 1, changed);
    try vx.render(&output.writer);
    mouse.type = .release;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    try std.testing.expect(!app.file_copy_pending);

    mouse.type = .press;
    mouse.button = .left;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    mouse.type = .drag;
    mouse.col += 2;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    mouse.type = .release;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = mouse }, &verdicts);
    try std.testing.expect(app.view.copy_pending and !app.file_copy_pending);
}

test "ctrl or command click resolves the OSC 8 link under the pointer" {
    const gpa = std.testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .rows = 2, .cols = 32, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 32, .height = 2, .screen = &screen };
    var cell = win.readCell(4, 1).?;
    cell.link = .{ .uri = "https://marlin.wtf/docs" };
    win.writeCell(4, 1, cell);

    try std.testing.expectEqualStrings(
        "https://marlin.wtf/docs",
        linkAtMouse(win, .{ .row = 1, .col = 4, .button = .left, .mods = .{ .ctrl = true }, .type = .press }, false).?,
    );
    try std.testing.expectEqualStrings(
        "https://marlin.wtf/docs",
        linkAtMouse(win, .{ .row = 1, .col = 4, .button = .left, .mods = .{}, .type = .press }, true).?,
    );
    cell.link = .{ .uri = "file:///Users/me/project/main.zig#L4" };
    win.writeCell(4, 1, cell);
    try std.testing.expectEqualStrings(
        "file:///Users/me/project/main.zig#L4",
        linkAtMouse(win, .{ .row = 1, .col = 4, .button = .left, .mods = .{ .ctrl = true }, .type = .press }, false).?,
    );
    try std.testing.expect(linkAtMouse(win, .{ .row = 1, .col = 4, .button = .left, .mods = .{}, .type = .press }, false) == null);
    try std.testing.expect(linkAtMouse(win, .{ .row = 1, .col = 3, .button = .left, .mods = .{ .ctrl = true }, .type = .press }, false) == null);
}

test "URL punctuation trimming keeps balanced path delimiters" {
    const text = "https://example.test/wiki/Foo_(bar)).";
    const end = urlEnd(text, 0);
    try std.testing.expectEqualStrings("https://example.test/wiki/Foo_(bar)", text[0..end]);
}

test "calls-first parallel tool batches collapse as one transcript run" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    const entries = [_]struct { block.BlockKind, []const u8, []const u8 }{
        .{ .tool_call, "{}", "read_file" },
        .{ .tool_call, "{}", "read_file" },
        .{ .tool_call, "{}", "grep" },
        .{ .tool_result, "first file", "" },
        .{ .tool_result, "second file", "" },
        .{ .tool_result, "matches", "" },
    };
    for (entries) |entry| {
        try app.view.blocks.append(gpa, .{
            .kind = entry[0],
            .turn_id = 9,
            .text = try gpa.dupe(u8, entry[1]),
            .label = try gpa.dupe(u8, entry[2]),
        });
    }

    var expand: std.ArrayList(ExpandPair) = .empty;
    defer expand.deinit(gpa);
    const batch = try scanToolBatch(gpa, app.view.blocks.items, 0, &expand);
    try std.testing.expectEqual(@as(usize, 3), batch.ok_count);
    try std.testing.expectEqual(@as(usize, 6), batch.next);
    try std.testing.expect(batch.complete);
    try std.testing.expect(expand.items.len == 0);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), &app, 100);
    var summaries: usize = 0;
    for (lines.items) |line| {
        if (std.mem.eql(u8, line.text2, "Ran 3 commands")) summaries += 1;
        try std.testing.expect(std.mem.indexOf(u8, line.text, "first file") == null);
        try std.testing.expect(std.mem.indexOf(u8, line.text2, "first file") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), summaries);
}

test "in-flight calls-first batch renders one compact running line" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .state = .running,
        },
    };
    defer app.deinit();
    for ([_][]const u8{ "read_file", "grep", "glob" }) |name| {
        try app.view.blocks.append(gpa, .{
            .kind = .tool_call,
            .turn_id = 9,
            .text = try gpa.dupe(u8, "{}"),
            .label = try gpa.dupe(u8, name),
        });
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), &app, 100);
    var summaries: usize = 0;
    for (lines.items) |line| {
        if (std.mem.eql(u8, line.text2, "Running 3 commands")) summaries += 1;
        try std.testing.expect(std.mem.indexOf(u8, line.text, "⚙") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), summaries);
}

test "failed tool output uses red only for its marker and salient diagnostics" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .show_tool_transcript = true,
        },
    };
    defer app.deinit();
    try app.view.blocks.append(gpa, .{
        .kind = .tool_call,
        .text = try gpa.dupe(u8, "{}"),
        .label = try gpa.dupe(u8, "bash"),
    });
    try app.view.blocks.append(gpa, .{
        .kind = .tool_result,
        .text = try gpa.dupe(
            u8,
            "compiler output\n/opt/zig/std.zig:10:2: stack frame\nerror: command failed\ncase one FAIL PermissionDenied\n[exit code: 1]",
        ),
        .label = try gpa.dupe(u8, ""),
        .status = .err,
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), &app, 100);

    var saw_marker = false;
    var saw_neutral_continuation = false;
    var saw_red_error = false;
    var saw_red_fail = false;
    for (lines.items) |line| {
        if (std.mem.eql(u8, line.text2, "compiler output")) {
            saw_marker = std.mem.eql(u8, line.text, "    ✗ ") and
                vaxis.Color.eql(line.style.fg, Palette.tool_err.fg) and
                vaxis.Color.eql(line.style2.fg, Palette.tool_out.fg) and
                line.style2.dim;
        } else if (std.mem.indexOf(u8, line.text2, "stack frame") != null) {
            saw_neutral_continuation = std.mem.eql(u8, line.text, "      ") and
                vaxis.Color.eql(line.style.fg, Palette.tool_out.fg) and
                vaxis.Color.eql(line.style2.fg, Palette.tool_out.fg);
        } else if (std.mem.startsWith(u8, line.text2, "error:")) {
            saw_red_error = vaxis.Color.eql(line.style2.fg, Palette.tool_err.fg);
        } else if (std.mem.indexOf(u8, line.text2, " FAIL ") != null) {
            saw_red_fail = vaxis.Color.eql(line.style2.fg, Palette.tool_err.fg);
        }
    }
    try std.testing.expect(saw_marker);
    try std.testing.expect(saw_neutral_continuation);
    try std.testing.expect(saw_red_error);
    try std.testing.expect(saw_red_fail);
}

test "durable user block reconciles optimistic local echo" {
    const gpa = std.testing.allocator;
    var rendered = [_]RenderBlock{.{
        .kind = .user_msg,
        .text = try gpa.dupe(u8, "hello"),
        .label = try gpa.dupe(u8, ""),
        .pending_echo = true,
    }};
    defer rendered[0].deinit(gpa);

    try std.testing.expect(reconcilePendingEcho(&rendered, .user_msg, "hello", 9, 3, 123456));
    try std.testing.expect(!rendered[0].pending_echo);
    try std.testing.expectEqual(@as(u64, 9), rendered[0].seq);
    try std.testing.expectEqual(@as(u64, 3), rendered[0].turn_id);
    try std.testing.expectEqual(@as(?i64, 123456), rendered[0].timestamp_ms);
    try std.testing.expect(!reconcilePendingEcho(&rendered, .user_msg, "hello", 9, 3, 123456));
}

test "correlated daemon error removes only its optimistic input and restores state" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.view.state = .done;
    app.pushInputEcho(.user_msg, "rejected", 41, app.view.state);
    app.pushInputEcho(.steer, "unrelated", 42, null);
    app.view.state = .running;
    app.animation_active.store(true, .release);

    const line = try proto.encode(gpa, proto.DaemonMsg{ .err = .{
        .code = "archived",
        .msg = "read only",
        .request_id = 41,
    } });
    app.handleDaemonLine(line);

    try std.testing.expectEqual(proto.SessionState.done, app.view.state);
    try std.testing.expect(!app.animation_active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqualStrings("unrelated", app.view.blocks.items[0].text);
    try std.testing.expectEqual(@as(u64, 42), app.view.blocks.items[0].pending_request_id);
    try std.testing.expectEqualStrings("rejected", app.view.editor.text.items);
}

test "correlated ok accepts the echo while generic errors cannot reject it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.pushInputEcho(.user_msg, "accepted", 55, .idle);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .ok = .{ .request_id = 55 } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expect(app.view.blocks.items[0].pending_echo);
    try std.testing.expectEqual(@as(u64, 0), app.view.blocks.items[0].pending_request_id);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .err = .{
        .code = "other_command",
        .msg = "unrelated",
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
}

test "replay marker completes a bounded tail without needing a connection" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .history_complete = false,
            .history_loading = true,
        },
    };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .oldest_seq = 20,
        .newest_seq = 275,
        .has_older = true,
        .plan_items = &.{
            .{ .step = "Inspect", .status = .completed, .duration_ms = 18_400 },
            .{ .step = "Implement", .status = .in_progress, .started_at_ms = 20_000 },
        },
    } }));
    try std.testing.expectEqual(@as(u64, 20), app.view.oldest_seq);
    try std.testing.expect(!app.view.history_complete);
    try std.testing.expect(!app.view.history_loading);
    try std.testing.expectEqual(@as(usize, 2), app.view.plan.items.len);
    try std.testing.expectEqual(@as(u64, 18_400), app.view.plan.items[0].duration_ms);
    try std.testing.expectEqualStrings("Implement", app.view.plan.items[1].step);
    try std.testing.expectEqual(block.PlanStatus.in_progress, app.view.plan.items[1].status);
    try std.testing.expectEqual(@as(i64, 20_000), app.view.plan.items[1].started_at_ms);
}

test "replay marker never repins a completed plan" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.setPlan(&.{.{ .step = "Done", .status = .completed, .duration_ms = 1_000 }});

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .plan_pinned = true,
        .plan_items = &.{.{ .step = "Done", .status = .completed, .duration_ms = 1_000 }},
    } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.plan.items.len);
}

test "older replay page is prepended atomically in transcript order" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .last_seq = 3,
            .oldest_seq = 3,
            .history_complete = false,
            .history_loading = true,
            .history_before_seq = 3,
        },
    };
    defer app.deinit();
    try app.view.blocks.append(gpa, .{
        .kind = .user_msg,
        .seq = 3,
        .turn_id = 2,
        .text = try gpa.dupe(u8, "newest"),
        .label = try gpa.dupe(u8, ""),
    });

    app.view.editor.pushHistory("newest");

    for ([_]struct { u64, []const u8 }{
        .{ 1, "oldest" },
        .{ 2, "middle" },
    }) |entry| {
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{
            .sid = 7,
            .b = .{
                .id = entry[0],
                .session_id = 7,
                .turn_id = 1,
                .seq = entry[0],
                .ts = 0,
                .body = .{ .user_msg = .{ .text = entry[1] } },
            },
        } }));
    }
    // The visible list does not change before the page marker.
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.view.history_backfill.items.len);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .oldest_seq = 1,
        .newest_seq = 2,
        .has_older = false,
    } }));
    try std.testing.expectEqual(@as(usize, 3), app.view.blocks.items.len);
    try std.testing.expectEqualStrings("oldest", app.view.blocks.items[0].text);
    try std.testing.expectEqualStrings("middle", app.view.blocks.items[1].text);
    try std.testing.expectEqualStrings("newest", app.view.blocks.items[2].text);
    try std.testing.expectEqual(@as(u64, 1), app.view.oldest_seq);
    try std.testing.expect(app.view.history_complete);
    try std.testing.expect(!app.view.history_loading);
    try std.testing.expectEqual(@as(usize, 0), app.view.history_backfill.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.view.editor.history.items.len);
    try std.testing.expectEqualStrings("newest", app.view.editor.history.items[0]);
}

test "live blocks remain live while an older page is loading" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .last_seq = 20,
            .oldest_seq = 10,
            .history_loading = true,
            .history_before_seq = 10,
        },
    };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
        .id = 21,
        .session_id = 7,
        .turn_id = 3,
        .seq = 21,
        .ts = 0,
        .body = .{ .assistant_msg = .{ .text = "live" } },
    } } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 21), app.view.blocks.items[0].seq);
    try std.testing.expectEqual(@as(usize, 0), app.view.history_backfill.items.len);
}

test "failed replay request releases buffered page and can be retried" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .oldest_seq = 3,
            .history_complete = false,
            .history_loading = true,
            .history_before_seq = 3,
        },
    };
    defer app.deinit();
    try app.view.history_backfill.append(gpa, .{
        .kind = .user_msg,
        .seq = 2,
        .text = try gpa.dupe(u8, "owned page text"),
        .label = try gpa.dupe(u8, ""),
    });

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .err = .{
        .code = "request_failed",
        .msg = "store unavailable",
    } }));
    try std.testing.expect(!app.view.history_loading);
    try std.testing.expectEqual(@as(u64, 0), app.view.history_before_seq);
    try std.testing.expectEqual(@as(usize, 0), app.view.history_backfill.items.len);
    try std.testing.expect(!app.view.history_complete);
}

test "live transcript storage stays inside the sliding block window" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();

    for (1..history_window_blocks + 33) |seq| {
        const durable_seq: u64 = @intCast(seq);
        app.applyBlock(.{
            .id = durable_seq,
            .session_id = 7,
            .turn_id = durable_seq,
            .seq = durable_seq,
            .ts = 0,
            .body = .{ .user_msg = .{ .text = "bounded" } },
        });
    }
    try std.testing.expectEqual(history_window_blocks, app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 33), app.view.blocks.items[0].seq);
    try std.testing.expect(!app.view.history_complete);
}

test "live output cannot evict a full scrollback window while reading" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    for (1..history_window_blocks + 1) |seq| {
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
            .id = seq,
            .session_id = 7,
            .turn_id = seq,
            .seq = seq,
            .ts = 0,
            .body = .{ .assistant_msg = .{ .text = "Saved output" } },
        } } }));
    }
    app.view.scroll_up = 20;
    for (history_window_blocks + 1..history_window_blocks + 101) |seq| {
        // First block arrives during forward replay, the rest arrive live.
        app.view.history_loading = seq == history_window_blocks + 1;
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
            .id = seq,
            .session_id = 7,
            .turn_id = seq,
            .seq = seq,
            .ts = 0,
            .body = .{ .assistant_msg = .{ .text = "Later output" } },
        } } }));
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .delta = .{ .sid = 7, .turn_id = seq, .text = "live output" } }));
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .reasoning_delta = .{ .sid = 7, .turn_id = seq, .text = "live reasoning" } }));
    }
    try std.testing.expectEqual(history_window_blocks, app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 1), app.view.blocks.items[0].seq);
    try std.testing.expectEqual(@as(u64, history_window_blocks), app.view.blocks.items[history_window_blocks - 1].seq);
    try std.testing.expectEqual(@as(u64, history_window_blocks + 100), app.view.last_seq);
    try std.testing.expect(app.view.history_has_newer);
    try std.testing.expectEqual(@as(usize, 0), app.view.delta.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.view.reasoning_delta.items.len);
    app.view.scroll_up = 0;
    app.maybeRequestHistoryAtBottom();
    try std.testing.expectEqual(@as(u64, history_window_blocks + 1), app.view.history_after_seq);
    try std.testing.expect(app.view.history_loading);
}

test "reconnecting restores the same guest commentary styling and line breaks" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("codex/default");
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    const update = block.Block{ .id = 2, .session_id = 7, .turn_id = 1, .seq = 2, .ts = 0, .body = .{ .reasoning = .{
        .text = "All 63 end-to-end scenarios passed. The rendering tests also confirmed that 13 session tabs plus the web tab stay clickable at 120, 80, 40, and 20 columns.",
        .commentary = true,
    } } };
    const msg = proto.DaemonMsg{ .blk = .{ .sid = 7, .b = update } };
    app.handleDaemonLine(try proto.encode(gpa, msg));
    const live = try layoutLines(arena, &app, 200);
    var rows: std.ArrayList([]const u8) = .empty;
    for (live.items) |line| try rows.append(arena, try arena.dupe(u8, try lineText(arena, line)));
    app.view.history_loading = true;
    app.view.history_tail_reload = true;
    app.handleDaemonLine(try proto.encode(gpa, msg));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .oldest_seq = 2,
        .newest_seq = 2,
        .has_older = true,
    } }));
    try std.testing.expect(app.view.blocks.items[0].commentary);
    const replay = try layoutLines(arena, &app, 200);
    try std.testing.expectEqual(rows.items.len, replay.items.len);
    for (rows.items, replay.items) |expected, line| try std.testing.expectEqualStrings(expected, try lineText(arena, line));
}

test "centered replay replaces the window without catching up to the tail" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .history_loading = true,
        .history_tail_reload = true,
    } };
    defer app.deinit();
    app.search.target_seq = 50;

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
        .id = 50,
        .session_id = 7,
        .turn_id = 1,
        .seq = 50,
        .ts = 0,
        .body = .{ .assistant_msg = .{ .text = "match" } },
    } } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .oldest_seq = 40,
        .newest_seq = 60,
        .has_older = true,
        .has_newer = true,
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expect(app.view.history_has_newer);
    try std.testing.expect(!app.view.history_loading);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
}

test "newer replay accepts blocks below the known durable frontier" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .last_seq = 20,
        .oldest_seq = 10,
        .history_has_newer = true,
    } };
    defer app.deinit();
    try app.view.blocks.append(gpa, .{
        .kind = .assistant_msg,
        .seq = 10,
        .text = try gpa.dupe(u8, "ten"),
        .label = try gpa.dupe(u8, ""),
    });

    app.requestNewerHistory();
    try std.testing.expect(app.view.history_loading);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
        .id = 11,
        .session_id = 7,
        .turn_id = 2,
        .seq = 11,
        .ts = 0,
        .body = .{ .assistant_msg = .{ .text = "eleven" } },
    } } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 7,
        .oldest_seq = 11,
        .newest_seq = 11,
        .has_newer = true,
        .forward = true,
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 11), app.view.blocks.items[1].seq);
    try std.testing.expectEqual(@as(u64, 10), app.view.history_target_seq);
    try std.testing.expect(app.view.history_has_newer);
}

test "diagnostics render in scrollback with the full latest-turn waterfall" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    const rounds = [_]proto.DiagnosticRound{.{
        .round = 0,
        .duration_ms = 1250,
        .ttft_ms = 340,
        .pre_provider_ms = 90,
        .context_load_ms = 12,
        .store_wait_ms = 2,
        .context_rows = 40,
        .context_bytes = 8192,
        .context_vm_steps = 500,
        .setup_ms = 8,
        .assemble_ms = 4,
        .body_ms = 3,
        .bytes = 4096,
        .status = "ok",
        .provider = "openrouter",
        .generation_id = "gen-test-123",
        .tokens_in = 120,
        .tokens_out = 45,
    }};
    const tools = [_]proto.DiagnosticTool{.{
        .name = "read_file",
        .status = "ok",
        .duration_ms = 80,
    }};
    const msg: proto.DaemonMsg = .{ .diagnostics_result = .{
        .sid = 7,
        .sample_turns = 3,
        .successful_turns = 2,
        .failed_turns = 1,
        .interrupted_turns = 0,
        .abandoned_turns = 0,
        .checkpoint_turns = 1,
        .provider_requests = 4,
        .tool_calls = 1,
        .provider_p50_ms = 1000,
        .provider_p95_ms = 2200,
        .ttft_p50_ms = 250,
        .ttft_p95_ms = 500,
        .local_prep_p50_ms = 20,
        .local_prep_p95_ms = 35,
        .pre_provider_p50_ms = 40,
        .pre_provider_p95_ms = 90,
        .pre_provider_max_ms = 1200,
        .pre_provider_slow_turns = 1,
        .last_turn_id = 9,
        .last_trace_id = "0123456789abcdef0123456789abcdef",
        .last_outcome = "error",
        .last_error = "collector response retained in full",
        .last_duration_ms = 1500,
        .last_rounds = &rounds,
        .last_tools = &tools,
        .otlp_enabled = true,
        .otlp_pending = 2,
        .otlp_last_error = "HTTP 401 authorization failed",
    } };
    app.handleDaemonLine(try proto.encode(gpa, msg));

    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqual(block.BlockKind.system_note, app.view.blocks.items[0].kind);
    try std.testing.expectEqualStrings("diagnostics", app.view.blocks.items[0].label);
    try std.testing.expect(std.mem.indexOf(u8, app.view.blocks.items[0].text, "Provider #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.view.blocks.items[0].text, "Legacy pre-provider") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.view.blocks.items[0].text, "500 steps") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.view.blocks.items[0].text, "HTTP 401 authorization failed") != null);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, &app, 52);
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(gpa);
    for (lines.items) |line| {
        try rendered.appendSlice(gpa, try lineText(arena, line));
        try rendered.append(gpa, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "diagnostics") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "gen-test-123") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "read_file") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "HTTP 401") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "authorization failed") != null);
}

test "synthetic and legacy rehydration render as notes, not prompts or history" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.applyBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 4,
        .seq = 1,
        .ts = 0,
        .body = .{ .user_msg = .{
            .text = "[rehydrated after compaction] docs/PLAN.md:\nprivate contents",
            .synthetic = true,
        } },
    });
    app.applyBlock(.{
        .id = 2,
        .session_id = 1,
        .turn_id = 4,
        .seq = 2,
        .ts = 0,
        // Pre-marker durable blocks are recognized by their legacy prefix.
        .body = .{ .user_msg = .{ .text = "[rehydrated after compaction] src/main.zig:\nold contents" } },
    });

    try std.testing.expectEqual(@as(usize, 2), app.view.blocks.items.len);
    try std.testing.expectEqual(block.BlockKind.system_note, app.view.blocks.items[0].kind);
    try std.testing.expectEqualStrings("rehydrated docs/PLAN.md", app.view.blocks.items[0].text);
    try std.testing.expectEqualStrings("rehydrated src/main.zig", app.view.blocks.items[1].text);
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.history.items.len);
}

test "compaction renders one marker without exposing its summary" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.applyBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 4,
        .seq = 1,
        .ts = 0,
        .body = .{ .compaction = .{
            .summary = "## Accomplished\nA huge internal summary that must stay hidden",
            .covers_from_seq = 1,
            .covers_to_seq = 10,
        } },
    });
    app.applyBlock(.{
        .id = 2,
        .session_id = 1,
        .turn_id = 4,
        .seq = 2,
        .ts = 0,
        .body = .{ .system_note = .{ .text = "context compacted automatically (headroom); summary + rehydrated files above replace the older conversation" } },
    });

    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), &app, 100);
    var markers: usize = 0;
    for (lines.items) |line| {
        const rendered = try lineText(arena_state.allocator(), line);
        if (std.mem.indexOf(u8, rendered, "context compacted") != null) markers += 1;
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Accomplished") == null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "huge internal summary") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), markers);
}

test "legacy provider error notes are display-bounded" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    const old_raw_error = "provider returned HTTP 400: " ++ (repeat("x", 1600)) ++ " NEVER_RENDER_THIS_TAIL";
    app.pushBlock(.system_note, old_raw_error, "", .ok);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const lines = try layoutLines(arena_state.allocator(), &app, 100);
    var rendered_len: usize = 0;
    for (lines.items) |line| {
        const rendered = try lineText(arena_state.allocator(), line);
        rendered_len += rendered.len;
        try std.testing.expect(std.mem.indexOf(u8, rendered, "NEVER_RENDER_THIS_TAIL") == null);
    }
    try std.testing.expect(rendered_len < 550);
}

test "session labels round-trip ids and preserve inactive view state" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    // Parking the tab hands its draft to the daemon.
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{
            .sid = 0x2a,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.replaceSessionSummaries(&.{.{
        .sid = 0x2a,
        .title = "review",
        .cwd = "/tmp/project",
        .model = "provider/model",
        .status = "running",
        .state = .running,
        .created_at = 1,
        .running = true,
    }});
    try std.testing.expectEqual(@as(?u64, 0x2a), app.sessionIdForLabel(app.session_labels.items[0]));
    try std.testing.expectEqual(@as(?u64, null), app.sessionIdForLabel("no session label"));
    try std.testing.expectEqual(proto.SessionState.running, app.view.state);

    app.view.editor.insertSlice("draft survives");
    app.view.scroll_up = 17;
    app.pushBlock(.assistant_msg, "scrollback survives", "", .ok);
    try app.saveActiveView();
    try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);

    const saved = app.saved_views.get(0x2a).?;
    _ = app.saved_views.remove(0x2a);
    app.restoreSavedView(saved);
    gpa.destroy(saved);
    try std.testing.expectEqualStrings("draft survives", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 17), app.view.scroll_up);
    try std.testing.expectEqualStrings("scrollback survives", app.view.blocks.items[0].text);
}

test "incremental session catalog upserts preserve hierarchy and remove owned state" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 20,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.replaceSessionSummaries(&.{.{
        .sid = 10,
        .title = "older",
        .model = "m",
        .status = "idle",
        .created_at = 10,
        .running = false,
    }});
    app.upsertSessionSummary(.{
        .sid = 20,
        .title = "new root",
        .cwd = "/work",
        .model = "m",
        .status = "idle",
        .created_at = 20,
        .running = false,
    });
    app.upsertSessionSummary(.{
        .sid = 21,
        .parent_sid = 20,
        .kind = .task_child,
        .title = "child",
        .cwd = "/work",
        .model = "m",
        .status = "running",
        .state = .running,
        .created_at = 21,
        .running = true,
    });
    try std.testing.expectEqualSlices(u64, &.{ 20, 21, 10 }, &.{
        app.sessions.items[0].sid,
        app.sessions.items[1].sid,
        app.sessions.items[2].sid,
    });
    // Restoring an older archived root inserts by durable catalog order; it
    // must not jump ahead of sessions created while it was hidden.
    app.upsertSessionSummary(.{
        .sid = 15,
        .title = "restored",
        .model = "m",
        .status = "idle",
        .created_at = 15,
        .running = false,
    });
    try std.testing.expectEqualSlices(u64, &.{ 20, 21, 15, 10 }, &.{
        app.sessions.items[0].sid,
        app.sessions.items[1].sid,
        app.sessions.items[2].sid,
        app.sessions.items[3].sid,
    });

    app.upsertSessionSummary(.{
        .sid = 20,
        .title = "renamed",
        .cwd = "/work",
        .model = "new-model",
        .status = "running",
        .state = .running,
        .created_at = 20,
        .running = true,
        .sandboxed = true,
    });
    try std.testing.expectEqual(proto.SessionState.running, app.view.state);
    try std.testing.expectEqualStrings("new-model", app.sessions.items[0].model);
    try std.testing.expect(app.sessions.items[0].sandboxed);
    try std.testing.expect(app.session_labels.items[0].ptr == app.sessions.items[0].label.ptr);

    app.removeSessionSummary(21);
    try std.testing.expectEqual(@as(usize, 3), app.sessions.items.len);
    try std.testing.expect(app.sessionSummary(21) == null);
}

test "top overlay opens from command and Ctrl+S, tracks selection, and closes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 20,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 20, .title = "root", .model = "m", .status = "idle", .created_at = 20, .running = false },
        .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .title = "child", .model = "m", .status = "running", .state = .running, .created_at = 21, .running = true },
        .{ .sid = 10, .title = "older", .model = "m", .status = "idle", .created_at = 10, .running = false },
    });

    app.runCommand("/top");
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.selected_sid);
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(?u64, 21), app.top_view.?.selected_sid);
    app.removeSessionSummary(21);
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.selected_sid);
    try handleKey(&app, .{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try std.testing.expect(app.top_view == null);
    try handleKey(&app, .{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.selected_sid);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.top_view == null);
}

test "top overlay uses one cursor across sessions agents and processes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 20, .editor = Editor.init(gpa) },
    };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 20, .title = "root", .model = "m", .status = "running", .state = .running, .created_at = 20, .running = true },
        .{ .sid = 30, .title = "next", .model = "m", .status = "idle", .created_at = 30, .running = false },
    });
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{
        .sid = 20,
        .items = &.{
            .{ .id = "agent", .kind = .agent, .name = "Scout" },
            .{ .id = "shell", .parent_id = "agent", .kind = .process, .name = "Bash", .detail = "sleep 20" },
        },
    } }));
    app.openTop();
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.selected_sid);
    try std.testing.expectEqual(@as(?usize, 0), app.top_view.?.selected_activity);
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(?usize, 1), app.top_view.?.selected_activity);
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(?u64, 30), app.top_view.?.selected_sid);
    try std.testing.expect(app.top_view.?.selected_activity == null);
    try handleKey(&app, .{ .codepoint = 'k' });
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.selected_sid);
    try std.testing.expectEqual(@as(?usize, 1), app.top_view.?.selected_activity);
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.top_view.?.inspecting_activity);
    try std.testing.expectEqual(@as(u64, 20), app.view.sid);
    try handleKey(&app, .{ .codepoint = 'k' });
    try std.testing.expectEqual(@as(usize, 1), app.top_view.?.activity_output_scroll);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!app.top_view.?.inspecting_activity);
    try std.testing.expectEqual(@as(?usize, 1), app.top_view.?.selected_activity);
}

test "top overlay kill requires confirmation before sending" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 20,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.replaceSessionSummaries(&.{.{ .sid = 20, .title = "root", .model = "m", .status = "idle", .created_at = 20, .running = false }});
    app.openTop();

    try handleKey(&app, .{ .codepoint = 'x' });
    try std.testing.expectEqual(@as(?u64, 20), app.top_view.?.confirm_kill);
    try handleKey(&app, .{ .codepoint = 'n' });
    try std.testing.expect(app.top_view.?.confirm_kill == null);
}

test "top overlay keeps the cursor in place so archives cascade across siblings" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    // Storage order deliberately differs from the overlay's tree order
    // (oldest roots first, descendants under their parent).
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "newest root", .model = "m", .status = "idle", .created_at = 50, .running = false },
        .{ .sid = 23, .parent_sid = 20, .kind = .task_child, .title = "c", .model = "m", .status = "idle", .created_at = 23, .running = false },
        .{ .sid = 20, .title = "parent", .model = "m", .status = "idle", .created_at = 20, .running = false },
        .{ .sid = 10, .title = "oldest root", .model = "m", .status = "idle", .created_at = 10, .running = false },
        .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .title = "a", .model = "m", .status = "idle", .created_at = 21, .running = false },
        .{ .sid = 22, .parent_sid = 20, .kind = .task_child, .title = "b", .model = "m", .status = "idle", .created_at = 22, .running = false },
    });
    app.openTop();
    app.top_view.?.selected_sid = 21;
    app.normalizeTopSelection();

    // Each archive removes the focused row; the next sibling takes its place.
    app.removeSessionSummary(21);
    try std.testing.expectEqual(@as(?u64, 22), app.top_view.?.selected_sid);
    app.removeSessionSummary(22);
    try std.testing.expectEqual(@as(?u64, 23), app.top_view.?.selected_sid);
    // Past the last child the cursor moves on to the next row, not upwards.
    app.removeSessionSummary(23);
    try std.testing.expectEqual(@as(?u64, 1), app.top_view.?.selected_sid);
    // Removing a row that is not focused leaves the cursor alone.
    app.removeSessionSummary(10);
    try std.testing.expectEqual(@as(?u64, 1), app.top_view.?.selected_sid);
}

test "top overlay kills the selected running child, not its tree" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{
            .sid = 20,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 20, .title = "root", .model = "m", .status = "running", .state = .running, .created_at = 20, .running = true },
        .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .title = "a", .model = "m", .status = "running", .state = .running, .created_at = 21, .running = true },
        .{ .sid = 22, .parent_sid = 20, .kind = .task_child, .title = "b", .model = "m", .status = "running", .state = .running, .created_at = 22, .running = true },
    });
    app.runCommand("/top");
    try handleKey(&app, .{ .codepoint = 'j' });
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(?u64, 22), app.top_view.?.selected_sid);
    try handleKey(&app, .{ .codepoint = 'x' });
    try handleKey(&app, .{ .codepoint = 'y' });
    try std.testing.expectEqualStrings("{\"session_kill\":{\"sid\":22}}\n", output.written());
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .ok = .{} }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 22, .state = .idle } }));
    try std.testing.expectEqual(proto.SessionState.idle, app.sessionSummary(22).?.state);
    try std.testing.expectEqual(proto.SessionState.running, app.sessionSummary(21).?.state);
    try std.testing.expect(app.top_view != null);
}

test "inactive session view cache evicts least recently used transcripts" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    for (1..App.max_saved_views + 4) |sid| {
        app.view.sid = sid;
        app.pushBlock(.assistant_msg, "cached transcript", "", .ok);
        try app.saveActiveView();
    }
    try std.testing.expectEqual(@as(usize, App.max_saved_views), app.saved_views.count());
    try std.testing.expect(app.saved_views.get(1) == null);
    try std.testing.expect(app.saved_views.get(App.max_saved_views + 3) != null);
}

test "tab layout rolls up out-of-order descendants without losing unread or paused state" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 33, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 32, .parent_sid = 30, .kind = .task_child, .title = "", .model = "m", .status = "err", .state = .err, .created_at = 2, .running = false },
        .{ .sid = 33, .parent_sid = 32, .kind = .task_child, .title = "", .model = "m", .status = "running", .state = .running, .created_at = 3, .running = true },
        .{ .sid = 34, .parent_sid = 33, .kind = .task_child, .title = "", .model = "m", .status = "awaiting_approval", .state = .awaiting_approval, .created_at = 4, .running = false },
        .{ .sid = 30, .title = "active", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 40, .title = "paused", .model = "m", .status = "idle", .pause = .paused, .created_at = 5, .running = false },
        .{ .sid = 60, .parent_sid = 61, .kind = .task_child, .title = "", .model = "m", .status = "err", .state = .err, .created_at = 7, .running = false },
        .{ .sid = 61, .parent_sid = 60, .kind = .task_child, .title = "", .model = "m", .status = "idle", .created_at = 8, .running = false },
        .{ .sid = 50, .parent_sid = 99, .kind = .task_child, .title = "", .model = "m", .status = "err", .state = .err, .created_at = 6, .running = false },
    });
    try app.unread_completions.put(gpa, 40, {});
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const first = try layoutTabBar(frame.allocator(), &app, 120);
    try std.testing.expectEqual(@as(usize, 2), first.items.len);
    try std.testing.expect(first.items[0].active);
    try std.testing.expectEqual(TabActivity.approval, first.items[0].activity);
    try std.testing.expectEqual(TabActivity.done, first.items[1].activity);
    app.updateSessionSummaryState(34, .done);
    _ = app.unread_completions.remove(40);
    const second = try layoutTabBar(frame.allocator(), &app, 120);
    try std.testing.expectEqual(TabActivity.err, second.items[0].activity);
    try std.testing.expectEqual(TabActivity.paused, second.items[1].activity);
}

test "tab bar is permanent, root-only, chronological, and rolls up child activity" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 30, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.replaceSessionSummaries(&.{
        .{ .sid = 20, .title = "", .cwd = "/work/beta", .model = "m", .status = "running", .state = .running, .created_at = 20, .running = true },
        .{ .sid = 30, .parent_sid = 20, .kind = .task_child, .title = "review crypto", .cwd = "/work/beta", .model = "m", .status = "err", .state = .err, .created_at = 21, .running = false },
        .{ .sid = 10, .title = "latest prompt", .cwd = "/work/alpha", .model = "m", .status = "idle", .created_at = 10, .running = false },
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const layout = try layoutTabBar(arena_state.allocator(), &app, 120);
    try std.testing.expectEqual(@as(usize, 2), layout.items.len);
    try std.testing.expectEqual(@as(u64, 10), layout.items[0].sid);
    try std.testing.expectEqual(@as(u64, 20), layout.items[1].sid);
    try std.testing.expectEqual(@as(usize, 1), layout.items[0].index);
    try std.testing.expectEqual(@as(usize, 2), layout.items[1].index);
    try std.testing.expect(!layout.items[0].active);
    try std.testing.expect(layout.items[1].active); // focused child highlights its root
    try std.testing.expectEqual(TabActivity.err, layout.items[1].activity);
    try std.testing.expectEqualStrings("alpha", layout.items[0].label);

    try std.testing.expectEqualStrings("latest prompt", app.sessionSummary(10).?.title);
    var updated = proto.SessionInfo{ .sid = 10, .title = "next prompt", .cwd = "/work/new-dir/", .model = "m", .status = "idle", .created_at = 10, .running = false };
    app.upsertSessionSummary(updated);
    try std.testing.expectEqualStrings("new-dir", (try layoutTabBar(arena_state.allocator(), &app, 120)).items[0].label);
    updated.title = "my name";
    updated.title_locked = true;
    app.upsertSessionSummary(updated);
    try std.testing.expectEqualStrings("my name", (try layoutTabBar(arena_state.allocator(), &app, 120)).items[0].label);

    var empty = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 99, .editor = Editor.init(gpa) } };
    defer empty.deinit();
    const fallback = try layoutTabBar(arena_state.allocator(), &empty, 80);
    try std.testing.expectEqual(@as(usize, 1), fallback.items.len);
    try std.testing.expect(fallback.items[0].active);
    try std.testing.expectEqual(@as(u64, 99), fallback.items[0].sid);
}

test "tab labels share space, preserve short names and never split wide characters" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 2, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "", .cwd = "/go", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 2, .title = "", .cwd = "/long-project", .model = "m", .status = "idle", .created_at = 2, .running = false },
        .{ .sid = 3, .title = "", .cwd = "/中文目录", .model = "m", .status = "idle", .created_at = 3, .running = false },
    });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const bar = try layoutTabBar(frame.allocator(), &app, 30);
    try std.testing.expectEqualStrings("go", bar.items[0].label);
    try std.testing.expectEqualStrings("long-", bar.items[1].label);
    try std.testing.expectEqualStrings("中文", bar.items[2].label);
    for (1..55) |width| {
        const layout = try layoutTabBar(frame.allocator(), &app, width);
        if (width >= 3) try std.testing.expectEqual(3, layout.items.len);
        var end: usize = 0;
        for (layout.items) |item| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(item.label));
            try std.testing.expect(item.x >= end and item.width > displayWidth(item.label));
            end = item.x + item.width;
            try std.testing.expect(end <= width);
        }
    }
}

test "tab navigation keeps the source label and only visible titles get clipped" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 2, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const prefix = "一二三四五六七八九十中文";
    const title = prefix ++ "more";
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = title, .title_locked = true, .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 2, .title = title, .title_locked = true, .model = "m", .status = "running", .state = .running, .created_at = 2, .running = true },
    });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    const tabs = try @import("draw.zig").tabCandidates(arena, &app);
    try std.testing.expectEqualStrings(title, tabs[0].label);
    const tiny = try layoutTabBar(arena, &app, 3);
    try std.testing.expectEqual(.activity, tiny.density);
    try std.testing.expectEqual(2, tiny.items.len);
    try std.testing.expectEqual(2, tiny.items[1].x);
    try std.testing.expect(tiny.items[1].active);
    try std.testing.expectEqual(TabActivity.running, tiny.items[1].activity);
    for (tiny.items) |item| try std.testing.expectEqualStrings("", item.label);
    const wide = try layoutTabBar(arena, &app, 120);
    for (wide.items) |item| try std.testing.expectEqualStrings(prefix, item.label);
}

test "occupied tab clicks and recent session jumps keep the current pane" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var ws: tui.Workspace = undefined;
    ws.panes = .{};
    defer ws.panes.deinit(gpa);
    var h: tui.Host = undefined;
    h.workspace = &ws;
    const app = &h.app;
    app.* = .{ .host = &h, .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 3, .editor = Editor.init(gpa) } };
    defer app.deinit();
    try ws.panes.divide(gpa, .{ .host = &h, .sid = 3 }, .{ .host = &h, .sid = 4 }, .rows);
    const upper = ws.panes.find(.{ .host = &h, .sid = 3 }).?;
    ws.panes.select(upper);
    try app.tab_hits.append(gpa, .{ .start_col = 3, .end_col = 11, .sid = 4 });
    handleMouse(app, .{ .row = 0, .col = 4, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expectEqualStrings("tab already in another pane", app.notice.items);
    try app.recent_sessions.appendSlice(gpa, &.{ 3, 4 });
    app.cycleSession(1);
    app.cycleSession(-1);
    app.jumpToSession(2);
    try std.testing.expectEqual(0, app.recent_cursor);
    try std.testing.expectEqual(3, app.view.sid);
    try std.testing.expectEqual(upper, ws.panes.focus);
}

test "mixed hosts use one cell each and preserve the tab label and click target" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var ws: tui.Workspace = undefined;
    ws.panes = .{};
    ws.hosts = .empty;
    var hosts: [2]tui.Host = undefined;
    for (&hosts, [_][]const u8{ "⌂", "v" }) |*h, mark| {
        h.tab_mark = mark;
        h.workspace = &ws;
        h.app = .{ .host = h, .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
        try ws.hosts.append(arena.allocator(), h);
        try h.app.view.cwd.appendSlice(gpa, "/work/api");
    }
    defer for (&hosts) |*h| h.app.deinit();
    const app = &hosts[1].app;
    const bar = try layoutTabBar(arena.allocator(), app, 25);
    try std.testing.expectEqual(2, bar.items.len);
    for (bar.items, &hosts, 0..) |item, *h, i| {
        try std.testing.expectEqualStrings("api", item.label);
        try std.testing.expectEqualStrings(h.tab_mark, item.mark);
        try std.testing.expectEqual(10, item.width);
        try std.testing.expectEqual(10 * i, item.x);
        try std.testing.expect(item.host == h and item.active == (h == &hosts[1]));
    }
    const narrow = try layoutTabBar(arena.allocator(), app, 14);
    try std.testing.expectEqual(2, narrow.items.len);
    try std.testing.expect(!narrow.hidden_left and !narrow.hidden_right);
    try std.testing.expectEqualStrings("v", narrow.items[1].mark);
    try std.testing.expectEqual(2, narrow.items[1].index);
    try std.testing.expect(narrow.items[1].host == app.host and narrow.items[1].active);

    // A host waiting on its catalog occupies the same slot for Alt+N.
    app.jumpToTab(1);
    try std.testing.expect(ws.focus == &hosts[0]);
    hosts[0].app.replaceSessionSummaries(&.{
        .{ .sid = 2, .title = "later", .model = "m", .status = "idle", .created_at = 2, .running = false },
        .{ .sid = 1, .title = "first", .model = "m", .status = "idle", .created_at = 1, .running = false },
    });
    app.jumpToTab(3);
    try std.testing.expect(ws.focus == &hosts[1]);
    app.jumpToTab(1);
    try std.testing.expect(ws.focus == &hosts[0]);
}

test "tab bar marks shell tabs apart from agent tabs and sizes for the glyph" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 10, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.replaceSessionSummaries(&.{
        .{ .sid = 10, .title = "agent", .cwd = "/work/alpha", .model = "m", .status = "idle", .created_at = 10, .running = false },
        .{ .sid = 20, .title = "", .cwd = "/work/beta", .model = "m", .status = "idle", .created_at = 20, .running = false, .shell_id = 7 },
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const layout = try layoutTabBar(arena_state.allocator(), &app, 120);
    try std.testing.expectEqual(@as(usize, 2), layout.items.len);
    try std.testing.expect(!layout.items[0].shell);
    try std.testing.expect(layout.items[1].shell);
    // The glyph marks the shell, so its label no longer carries a "$ ".
    try std.testing.expectEqualStrings("beta", layout.items[1].label);
    try std.testing.expectEqual(TabActivity.idle, layout.items[1].activity);
    app.sessions.items[1].shell_running = true;
    const running = try layoutTabBar(arena_state.allocator(), &app, 120);
    try std.testing.expectEqual(TabActivity.running, running.items[1].activity);
    try std.testing.expectEqualStrings("●", tui.tabActivityText(running.items[1].activity));
    try std.testing.expectEqual(layout.items[1].width, running.items[1].width);
    try std.testing.expectEqual(TabActivity.idle, running.items[0].activity);
    try std.testing.expectEqual(" 1 alpha   ".len, layout.items[0].width);
    try std.testing.expectEqual(" $ 2 beta   ".len, layout.items[1].width);
}

test "background completion is unread until its root tab is focused" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 10, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 10, .title = "active", .model = "m", .status = "idle", .state = .idle, .created_at = 10, .running = false },
        .{ .sid = 20, .title = "background", .model = "m", .status = "idle", .state = .idle, .created_at = 20, .running = false },
        .{ .sid = 21, .parent_sid = 20, .kind = .task_child, .title = "worker", .model = "m", .status = "running", .state = .running, .created_at = 21, .running = true },
    });

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 21, .state = .done } }));
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const before = try layoutTabBar(frame.allocator(), &app, 120);
    try std.testing.expectEqual(TabActivity.done, before.items[1].activity);
    try std.testing.expectEqual(TabActivity.idle, before.items[0].activity);

    try app.focusSession(20, true);
    const after = try layoutTabBar(frame.allocator(), &app, 120);
    try std.testing.expectEqual(TabActivity.idle, after.items[1].activity);
}

test "tab navigation follows chronological roots and wraps" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 30, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.replaceSessionSummaries(&.{
        .{ .sid = 20, .title = "second", .model = "m", .status = "idle", .created_at = 20, .running = false },
        .{ .sid = 30, .parent_sid = 20, .kind = .task_child, .title = "child", .model = "m", .status = "idle", .created_at = 21, .running = false },
        .{ .sid = 40, .title = "third", .model = "m", .status = "idle", .created_at = 20, .running = false },
        .{ .sid = 10, .title = "first", .model = "m", .status = "idle", .created_at = 10, .running = false },
    });

    // Alt+N indexing matches the rendered strip order: children never get a
    // slot, ties break on sid, and out-of-range indices are null (notice).
    try std.testing.expectEqual(@as(?u64, 10), rootTabSidAtIndex(&app, app.root_tabs.items, 1));
    try std.testing.expectEqual(@as(?u64, 20), rootTabSidAtIndex(&app, app.root_tabs.items, 2));
    try std.testing.expectEqual(@as(?u64, 40), rootTabSidAtIndex(&app, app.root_tabs.items, 3));
    try std.testing.expectEqual(@as(?u64, null), rootTabSidAtIndex(&app, app.root_tabs.items, 4));
    try std.testing.expectEqual(@as(?u64, null), rootTabSidAtIndex(&app, app.root_tabs.items, 0));

    // Focused children navigate relative to their highlighted root. Equal
    // timestamps use sid as the same deterministic tie-break as the renderer.
    try std.testing.expectEqual(@as(?u64, 40), nextRootTabSid(&app, app.rootSessionId(30), 1));
    try std.testing.expectEqual(@as(?u64, 10), nextRootTabSid(&app, app.rootSessionId(30), -1));
    try std.testing.expectEqual(@as(?u64, 20), nextRootTabSid(&app, 10, 1));
    try std.testing.expectEqual(@as(?u64, 40), nextRootTabSid(&app, 10, -1));
    try std.testing.expectEqual(@as(?u64, 10), nextRootTabSid(&app, 40, 1));

    // With a draft in insert mode, Option-arrows are the composer's word
    // motions and never leave the session.
    app.view.editor.insertSlice("draft here");
    app.view.editor.cursor = 2;
    try handleKey(&app, .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(u64, 30), app.view.sid);
    try std.testing.expect(app.view.editor.cursor > 2);
    // A draft parked in normal mode (Escape) is still a draft: word motion,
    // same session.
    app.mode = .normal;
    app.view.editor.cursor = 2;
    try handleKey(&app, .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(u64, 30), app.view.sid);
    try std.testing.expect(app.view.editor.cursor > 2);
    // An empty composer cycles the visible tab order from either mode.
    // Switching from a child starts relative to its root.
    app.view.editor.clear();
    try handleKey(&app, .{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(u64, 40), app.view.sid);
    try handleKey(&app, .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(u64, 20), app.view.sid);
    try handleKey(&app, .{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true } });
    try std.testing.expectEqual(@as(u64, 10), app.view.sid);
    app.mode = .insert;

    // With one visible root, every shortcut is a no-op and never repurposes
    // Left/Right as composer movement in normal mode.
    var one = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 10, .editor = Editor.init(gpa) } };
    defer one.deinit();
    one.replaceSessionSummaries(&.{.{ .sid = 10, .title = "only", .model = "m", .status = "idle", .created_at = 10, .running = false }});
    one.view.editor.insertSlice("draft");
    one.view.editor.cursor = 2;
    one.mode = .normal;
    try handleKey(&one, .{ .codepoint = '>' });
    try handleKey(&one, .{ .codepoint = vaxis.Key.left });
    try handleKey(&one, .{ .codepoint = '<' });
    try handleKey(&one, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(@as(usize, 2), one.view.editor.cursor);
}

test "a staged image stays with its own tab's draft instead of following tab switches" {
    // Case: an image pasted in one tab "for later", then a new tab opened —
    // the image went out with the new tab's message, and the original tab
    // was left with a bare [image #N] placeholder.
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 10, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 10, .title = "first", .model = "m", .status = "idle", .created_at = 10, .running = false },
        .{ .sid = 20, .title = "second", .model = "m", .status = "idle", .created_at = 20, .running = false },
    });

    app.view.editor.insertSlice("for later ");
    app.addAttachment(.{
        .name = try gpa.dupe(u8, "shot.png"),
        .mime = try gpa.dupe(u8, "image/png"),
        .data_base64 = try gpa.dupe(u8, "QUFBQQ=="),
    });
    try std.testing.expectEqual(@as(usize, 1), app.view.attachments.items.len);

    try app.switchSession(20, false);
    try std.testing.expectEqual(@as(u64, 20), app.view.sid);
    try std.testing.expectEqual(@as(usize, 0), app.view.attachments.items.len);
    output.clearRetainingCapacity();
    app.submitInput("hello from the other tab");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "hello from the other tab") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "QUFBQQ==") == null);

    try app.switchSession(10, false);
    try std.testing.expectEqual(@as(usize, 1), app.view.attachments.items.len);
    try std.testing.expectEqualStrings("for later [image #1] ", app.view.editor.text.items);
}

test "a tab left mid-stream comes back without its stale live text" {
    // Case: Jesper switched away while a guest's note streamed and came back
    // to the note twice: once as the commentary it became, once as the
    // leftover live text below the next tool call.
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 10, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 10, .title = "first", .model = "m", .status = "running", .created_at = 10, .running = true },
        .{ .sid = 20, .title = "second", .model = "m", .status = "idle", .created_at = 20, .running = false },
    });

    try app.view.delta.appendSlice(gpa, "The daemon builds. Before writing");
    try app.view.reasoning_delta.appendSlice(gpa, "thinking about");
    try app.switchSession(20, false);
    try app.switchSession(10, false);
    try std.testing.expectEqual(@as(usize, 0), app.view.delta.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.view.reasoning_delta.items.len);
}

test "live text sent whole on subscribe replaces a partial stream instead of extending it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .delta = .{ .sid = 7, .turn_id = 0, .text = "est the" } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .delta = .{ .sid = 7, .turn_id = 0, .text = "Test the", .replace = true } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .delta = .{ .sid = 7, .turn_id = 0, .text = " parser" } }));
    try std.testing.expectEqualStrings("Test the parser", app.view.delta.items);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .reasoning_delta = .{ .sid = 7, .turn_id = 0, .text = "inking" } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .reasoning_delta = .{ .sid = 7, .turn_id = 0, .text = "Thinking", .replace = true } }));
    try std.testing.expectEqualStrings("Thinking", app.view.reasoning_delta.items);
}

test "crowded tabs compress before overflow and retain the active click target" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 4, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "one", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 2, .title = "two", .model = "m", .status = "idle", .created_at = 2, .running = false },
        .{ .sid = 3, .title = "three", .model = "m", .status = "idle", .created_at = 3, .running = false },
        .{ .sid = 4, .title = "four", .model = "m", .status = "running", .state = .running, .created_at = 4, .running = true },
        .{ .sid = 5, .title = "five", .model = "m", .status = "idle", .created_at = 5, .running = false },
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const layout = try layoutTabBar(arena_state.allocator(), &app, 24);
    try std.testing.expectEqual(5, layout.items.len);
    try std.testing.expect(!layout.hidden_left and !layout.hidden_right);
    const tiny = try layoutTabBar(arena_state.allocator(), &app, 3);
    try std.testing.expect(tiny.hidden_left or tiny.hidden_right);
    try std.testing.expect(for (tiny.items) |item| {
        if (item.sid == 4 and item.active and item.x + item.width <= 3) break true;
    } else false);
    var found_active = false;
    for (layout.items) |item| {
        if (item.sid == 4) found_active = item.active;
        try std.testing.expect(item.x + item.width <= 24);
    }
    try std.testing.expect(found_active);

    try app.tab_hits.append(gpa, .{ .start_col = 3, .end_col = 11, .sid = 4 });
    try std.testing.expectEqual(@as(?u64, 4), app.tabAtColumn(3));
    try std.testing.expectEqual(@as(?u64, 4), app.tabAtColumn(10));
    try std.testing.expectEqual(@as(?u64, null), app.tabAtColumn(11));
    try std.testing.expectEqual(TabMouseAction.activate, tabMouseAction(.{ .row = 0, .col = 4, .button = .left, .mods = .{}, .type = .press }).?);
    try std.testing.expectEqual(TabMouseAction.context_menu, tabMouseAction(.{ .row = 0, .col = 4, .button = .right, .mods = .{}, .type = .press }).?);
    try std.testing.expect(tabMouseAction(.{ .row = 0, .col = 4, .button = .left, .mods = .{}, .type = .release }) == null);

    // Clicking the already-active tab is a complete no-op and must not begin
    // transcript selection even when no connection object is available.
    handleMouse(&app, .{ .row = 0, .col = 4, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.view.sel_anchor == null);
    handleMouse(&app, .{ .row = 0, .col = 4, .button = .wheel_up, .mods = .{}, .type = .press });
    try std.testing.expectEqual(@as(usize, 3), app.view.scroll_up);

    app.view.last_total_lines = 45;
    app.view.last_first_visible = 40;
    app.view.last_view_h = 5;
    handleMouse(&app, .{ .row = 1, .col = 7, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expectEqual(@as(usize, 40), app.view.sel_anchor.?.line); // row 0 is the tab strip
}

test "mouse scroll changes composer mode and G returns to insert at the live tail" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    try std.testing.expectEqual(Mode.insert, app.mode);
    handleMouse(&app, .{ .row = 2, .col = 2, .button = .wheel_up, .mods = .{}, .type = .press });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expectEqual(@as(usize, 3), app.view.scroll_up);

    handleMouse(&app, .{ .row = 2, .col = 2, .button = .wheel_down, .mods = .{}, .type = .press });
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expectEqual(Mode.insert, app.mode);

    app.mode = .normal;
    app.view.scroll_up = 12;
    try handleKey(&app, .{ .codepoint = 'G', .mods = .{ .shift = true } });
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expectEqual(Mode.insert, app.mode);
}

test "page keys scroll from insert mode and page down to the tail resumes typing" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.editor.insertSlice("draft");

    try handleKey(&app, .{ .codepoint = vaxis.Key.page_up });
    try std.testing.expectEqual(Mode.normal, app.mode);
    try std.testing.expectEqual(@as(usize, 20), app.view.scroll_up);
    try std.testing.expectEqualStrings("draft", app.view.editor.text.items);

    try handleKey(&app, .{ .codepoint = vaxis.Key.page_up });
    try std.testing.expectEqual(@as(usize, 40), app.view.scroll_up);
    try handleKey(&app, .{ .codepoint = vaxis.Key.page_down });
    try std.testing.expectEqual(@as(usize, 20), app.view.scroll_up);
    try std.testing.expectEqual(Mode.normal, app.mode);
    try handleKey(&app, .{ .codepoint = vaxis.Key.page_down });
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expectEqual(Mode.insert, app.mode);

    // Ctrl-D is a vim motion; reaching the tail with it stays in normal.
    app.mode = .normal;
    app.view.scroll_up = 20;
    try handleKey(&app, .{ .codepoint = 'd', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expectEqual(Mode.normal, app.mode);
}

test "a running tab keeps its original prompt after the live window trims it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 18, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.state = .running;
    app.applyBlock(.{ .id = 1, .session_id = 1, .seq = 1, .turn_id = 7, .ts = 1, .body = .{ .user_msg = .{ .text = "keep this request" } } });
    for (2..history_window_blocks + 2) |seq| {
        app.applyBlock(.{ .id = seq, .session_id = 1, .seq = seq, .turn_id = 7, .ts = 2, .body = .{ .system_note = .{ .text = "progress" } } });
    }
    try std.testing.expectEqual(@as(u64, 2), app.view.oldest_seq);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 4), app.view.last_pinned_rows);
    const row = try paintedRow(frame.allocator(), vx.window(), @intCast(app.tabBarRows() + 1));
    try std.testing.expect(std.mem.indexOf(u8, row, "# keep this request") != null);
    try std.testing.expect(app.visibleLineAtRow(1) == null);

    app.view.scroll_up = 1;
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
    app.view.scroll_up = 0;
    app.view.state = .idle;
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
}

test "active prompt scrolls normally before sticking at the top" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 18, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.state = .running;
    try app.view.blocks.append(gpa, .{ .kind = .user_msg, .turn_id = 1, .text = try gpa.dupe(u8, "old prompt"), .label = try gpa.dupe(u8, "") });
    try app.view.blocks.append(gpa, .{ .kind = .assistant_msg, .turn_id = 1, .text = try gpa.dupe(u8, "old answer"), .label = try gpa.dupe(u8, "") });
    try app.view.blocks.append(gpa, .{ .kind = .user_msg, .turn_id = 2, .text = try gpa.dupe(u8, "the active request"), .label = try gpa.dupe(u8, "") });

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
    try std.testing.expectEqual(app.view.last_first_visible, app.visibleLineAtRow(0).?);

    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try app.view.blocks.append(gpa, .{
            .kind = .reasoning,
            .turn_id = 2,
            .text = try std.fmt.allocPrint(gpa, "progress line {d}", .{i}),
            .label = try gpa.dupe(u8, ""),
            .commentary = true,
        });
    }
    app.view.layout_epoch +%= 1;
    frame.deinit();
    frame = std.heap.ArenaAllocator.init(gpa);
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 4), app.view.last_pinned_rows);
    try std.testing.expect(app.view.last_body_first > app.view.last_pinned_start + app.view.last_pinned_rows);
    try std.testing.expect(app.visibleLineAtRow(0) == null);
    try std.testing.expect(app.visibleLineAtRow(app.view.last_pinned_rows - 1) == null);
    try std.testing.expectEqual(app.view.last_body_first, app.visibleLineAtRow(app.view.last_pinned_rows).?);
    const pinned_mark = vx.window().readCell(1, @intCast(app.tabBarRows() + 1)).?;
    try std.testing.expectEqualStrings("#", pinned_mark.char.grapheme);
    try std.testing.expect(vaxis.Color.eql(pinned_mark.style.fg, Palette.pinned_prompt_mark.fg));

    app.view.scroll_up = 1;
    frame.deinit();
    frame = std.heap.ArenaAllocator.init(gpa);
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
    try std.testing.expectEqual(app.view.last_first_visible, app.visibleLineAtRow(0).?);
}

test "draw permanently reserves and paints the clickable tab row" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr("/work/marlin");

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try draw(&app, &vx, arena_state.allocator());

    try std.testing.expectEqual(@as(usize, 1), app.tab_hits.items.len);
    try std.testing.expectEqual(@as(u64, 1), app.tab_hits.items[0].sid);
    try std.testing.expectEqual(@as(usize, 6), app.view.last_view_h);
    const tab_cell = vx.window().readCell(0, 0).?;
    try std.testing.expect(vaxis.Color.eql(tab_cell.style.bg, Palette.tab_active.bg));
    const index_cell = vx.window().readCell(1, 0).?;
    try std.testing.expectEqualStrings("1", index_cell.char.grapheme);
    try std.testing.expect(vaxis.Color.eql(index_cell.style.fg, Palette.tab_active_index));
    try std.testing.expect(!index_cell.style.bold);
    const title_cell = vx.window().readCell(3, 0).?;
    try std.testing.expectEqualStrings("m", title_cell.char.grapheme);
    try std.testing.expect(title_cell.style.bold);

    var status_line: std.ArrayList(u8) = .empty;
    defer status_line.deinit(gpa);
    var col: u16 = 0;
    while (col < 80) : (col += 1) {
        const cell = vx.window().readCell(col, 11) orelse continue;
        try status_line.appendSlice(gpa, cell.char.grapheme);
    }
    var handle_buf: session_handle.Full = undefined;
    const handle = session_handle.display(&handle_buf, app.view.sid, &.{});
    try std.testing.expect(std.mem.indexOf(u8, status_line.items, handle) == null);
    try std.testing.expect(std.mem.indexOf(u8, status_line.items, "sandbox") == null);
    try std.testing.expect(std.mem.indexOf(u8, status_line.items, "dnsblock") == null);
    try std.testing.expect(std.mem.indexOf(u8, status_line.items, "⊘ · ⛨") != null);

    // Double-digit tabs, a pending approval and the web tab all keep their
    // click targets as the strip collapses down to activity markers.
    var roots: [13]proto.SessionInfo = undefined;
    for (&roots, 1..) |*root, i| {
        root.* = .{ .sid = i, .title = "prompt", .cwd = "/work/marlin", .model = "m", .status = "idle", .created_at = @intCast(i), .running = false };
    }
    roots[12].state = .awaiting_approval;
    app.replaceSessionSummaries(&roots);
    app.web_available = true;
    for ([_]u16{ 188, 120, 80, 40, 20 }) |width| {
        try vx.resize(gpa, &output.writer, .{ .rows = 12, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        try draw(&app, &vx, arena_state.allocator());
        try std.testing.expectEqual(14, app.tab_hits.items.len);
        try std.testing.expectEqual(@as(?u64, 0), app.tabAtColumn(width - 1));
        for (app.tab_hits.items[1..], 1..) |hit, sid| {
            try std.testing.expectEqual(sid, hit.sid);
            try std.testing.expectEqual(@as(?u64, sid), app.tabAtColumn(hit.start_col));
            try std.testing.expectEqual(@as(?u64, sid), app.tabAtColumn(hit.end_col - 1));
        }
        const painted = try paintedRow(arena_state.allocator(), vx.window(), 0);
        if (width >= 120) {
            try std.testing.expect(std.mem.indexOf(u8, painted, "❯") == null);
            try std.testing.expect(std.mem.indexOf(u8, painted, "·") == null);
            try std.testing.expect(std.mem.indexOf(u8, painted, " !") != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, painted, "!") != null);
        if (width >= 80) try std.testing.expect(std.mem.indexOf(u8, painted, "mar") != null);
    }

    // A move with identical names still changes the first click target.
    roots[12].tab_order = 1;
    app.upsertSessionSummary(roots[12]);
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(?u64, 13), app.tabAtColumn(0));
    try std.testing.expectEqualStrings("!", vx.window().readCell(0, 0).?.char.grapheme);
    app.removeSessionSummary(1);
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(?u64, 13), app.tabAtColumn(0));
    try std.testing.expectEqual(@as(?u64, 2), app.tabAtColumn(1));
}

test "empty session draws the welcome card; content reclaims it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = true;
    conn.network_filtering = true;
    conn.network_configured = true;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("openrouter/example/model");
    const dv = "0.0.0-dev";
    @memcpy(app.welcome_daemon_version[0..dv.len], dv);
    app.welcome_daemon_version_len = dv.len;
    app.welcome_sandbox = true;
    app.welcome_dnsblock_rules = 173_613;
    app.build_mismatch = true;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try draw(&app, &vx, arena_state.allocator());

    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(gpa);
    var row: u16 = 0;
    while (row < 24) : (row += 1) {
        var col: u16 = 0;
        while (col < 80) : (col += 1) {
            const cell = vx.window().readCell(col, row) orelse continue;
            try screen.appendSlice(gpa, cell.char.grapheme);
        }
        try screen.append(gpa, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "marlin") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "daemon v0.0.0-dev · sandbox ✓ · dnsblock 173613 rules") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "⚠ daemon runs a different build — /reboot to sync") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "openrouter/example/model") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "send a prompt") != null);

    // Loading history, a running turn, or any transcript content reclaims
    // the area: the card is empty-state orientation, never chrome.
    app.view.history_loading = true;
    var frame2 = std.heap.ArenaAllocator.init(gpa);
    defer frame2.deinit();
    try draw(&app, &vx, frame2.allocator());
    var found = false;
    row = 0;
    scan: while (row < 24) : (row += 1) {
        var col: u16 = 0;
        var line_buf: [512]u8 = undefined;
        var line_len: usize = 0;
        while (col < 80) : (col += 1) {
            const cell = vx.window().readCell(col, row) orelse continue;
            const g = cell.char.grapheme;
            if (line_len + g.len <= line_buf.len) {
                @memcpy(line_buf[line_len..][0..g.len], g);
                line_len += g.len;
            }
        }
        if (std.mem.indexOf(u8, line_buf[0..line_len], "send a prompt") != null) {
            found = true;
            break :scan;
        }
    }
    try std.testing.expect(!found);
}

test "in-session bootstrap auto-picks a detected guest and lists guests on the welcome card" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Auto-selection prefers guests over unconfigured default OpenRouter.
    const with_guests = tui.SetupReadiness{
        .claude_code_available = true,
        .codex_available = true,
        .agy_available = true,
    };
    const picked = with_guests.resolveInitialModel("openrouter/anthropic/claude-sonnet-4.5");
    try std.testing.expectEqualStrings("claudecode/default", picked.model);
    try std.testing.expect(picked.auto_selected);
    try std.testing.expect(picked.ready);
    try std.testing.expectEqualStrings("Claude Code · Codex · Antigravity", try with_guests.detectedGuestsLine(arena));

    // Falls through Claude -> Codex -> Muse -> Antigravity -> API key -> unready.
    const muse_only = tui.SetupReadiness{ .muse_available = true };
    try std.testing.expectEqualStrings("muse/default", muse_only.resolveInitialModel("openrouter/x").model);
    try std.testing.expect(muse_only.modelReady("muse/default"));

    const agy_only = tui.SetupReadiness{ .agy_available = true };
    try std.testing.expectEqualStrings("agy/default", agy_only.resolveInitialModel("openrouter/x").model);

    const api_only = tui.SetupReadiness{ .anthropic_ready = true };
    const picked_api = api_only.resolveInitialModel("openrouter/x");
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-5", picked_api.model);
    try std.testing.expect(picked_api.auto_selected);
    try std.testing.expect(picked_api.ready);

    const blank = tui.SetupReadiness{};
    const unresolved = blank.resolveInitialModel("openrouter/x");
    try std.testing.expectEqualStrings("openrouter/x", unresolved.model);
    try std.testing.expect(!unresolved.auto_selected);
    try std.testing.expect(!unresolved.ready);
    try std.testing.expectEqualStrings("", try blank.detectedGuestsLine(arena));

    // Explicit /setup completion always wins over auto-selection.
    const completed = tui.SetupReadiness{ .completed = true, .claude_code_available = true };
    const kept = completed.resolveInitialModel("openrouter/custom");
    try std.testing.expectEqualStrings("openrouter/custom", kept.model);
    try std.testing.expect(!kept.auto_selected);
    try std.testing.expect(kept.ready);

    // Draw the welcome card with detected guests + auto-selected model.
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("claudecode/default");
    app.setup.readiness = with_guests;
    app.setup.readiness_known = true;
    app.setup.auto_selected = true;

    try draw(&app, &vx, arena);
    var screen: std.ArrayList(u8) = .empty;
    defer screen.deinit(gpa);
    var row: u16 = 0;
    while (row < 24) : (row += 1) {
        var col: u16 = 0;
        while (col < 80) : (col += 1) {
            const cell = vx.window().readCell(col, row) orelse continue;
            try screen.appendSlice(gpa, cell.char.grapheme);
        }
        try screen.append(gpa, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "claudecode/default · auto-selected (/model to switch)") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "Claude Code · Codex · Antigravity") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "live shell in this tab") != null);

    // Blank box shows setup needed + none detected without trapping in a modal.
    app.setModelStr("openrouter/x");
    app.setup.readiness = blank;
    app.setup.auto_selected = false;
    try draw(&app, &vx, arena);
    screen.clearRetainingCapacity();
    row = 0;
    while (row < 24) : (row += 1) {
        var col: u16 = 0;
        while (col < 80) : (col += 1) {
            const cell = vx.window().readCell(col, row) orelse continue;
            try screen.appendSlice(gpa, cell.char.grapheme);
        }
        try screen.append(gpa, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "openrouter/x · setup needed (/setup)") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.items, "none detected · /setup for an API key") != null);
}

test "tool results retain full blob refs and inline !co stages clipboard text" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.applyBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 4,
        .seq = 7,
        .ts = 0,
        .body = .{ .tool_result = .{
            .call_id = "call",
            .status = .ok,
            .inline_body = "capped",
            .full_body_ref = "abc123",
        } },
    });
    try std.testing.expectEqualStrings("abc123", app.view.blocks.items[0].full_body_ref.?);
    app.view.blocks.items[0].deinit(gpa);
    app.view.blocks.clearRetainingCapacity();

    app.pushBlock(.tool_result, "complete output", "", .ok);
    app.runCommand("!co");
    try std.testing.expectEqualStrings("complete output", app.clipboard_pending.items);
    // No paired call in view → generic source label.
    try std.testing.expectEqualStrings("tool", app.clipboard_desc.items);
}

test "!co names the folded source it copies (positional batch pairing)" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined, // inline results only; !c never touches the socket
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    // One parallel batch: three calls then three results, same turn. The
    // last result pairs with the last call even though the transcript
    // folds all of them into a "Ran 3 commands" summary.
    const calls = [_]struct { id: []const u8, name: []const u8, args: []const u8 }{
        .{ .id = "c1", .name = "grep", .args = "{\"pattern\":\"foo\"}" },
        .{ .id = "c2", .name = "bash", .args = "{\"command\":\"ls\"}" },
        .{ .id = "c3", .name = "read_file", .args = "{\"path\":\"docs/PERMISSIONS.md\"}" },
    };
    var seq: u64 = 1;
    for (calls) |c| {
        app.applyBlock(.{
            .id = seq,
            .session_id = 1,
            .turn_id = 9,
            .seq = seq,
            .ts = 0,
            .body = .{ .tool_call = .{ .call_id = c.id, .name = c.name, .args_json = c.args } },
        });
        seq += 1;
    }
    for (calls) |c| {
        app.applyBlock(.{
            .id = seq,
            .session_id = 1,
            .turn_id = 9,
            .seq = seq,
            .ts = 0,
            .body = .{ .tool_result = .{
                .call_id = c.id,
                .status = .ok,
                .inline_body = "259|## Implementation slices",
                .full_body_ref = null,
            } },
        });
        seq += 1;
    }

    app.runCommand("!co");
    try std.testing.expectEqualStrings("259|## Implementation slices", app.clipboard_pending.items);
    try std.testing.expectEqualStrings("Read docs/PERMISSIONS.md", app.clipboard_desc.items);
}

test "!c after a shell ends copies the shell's output; a later reply wins again" {
    // Case: Jesper left a `!!` shell and expected !c to copy what it printed.
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    const Body = @FieldType(block.Block, "body");
    const bodies = [_]Body{
        .{ .assistant_msg = .{ .text = "An earlier answer." } },
        .{ .shell_transcript = .{ .text = "$ ls\na.zig  b.zig\n$ \n\n", .exit_code = 0 } },
    };
    for (bodies, 1..) |body, seq| app.applyBlock(.{ .id = seq, .session_id = 1, .turn_id = seq, .seq = seq, .ts = 0, .body = body });

    app.runCommand("!c");
    try std.testing.expect(!app.reply_copy_pending);
    try std.testing.expectEqualStrings("$ ls\na.zig  b.zig\n$", app.clipboard_pending.items);
    try std.testing.expectEqualStrings("shell", app.clipboard_desc.items);

    app.clipboard_pending.clearRetainingCapacity();
    app.applyBlock(.{ .id = 3, .session_id = 1, .turn_id = 3, .seq = 3, .ts = 0, .body = .{ .assistant_msg = .{ .text = "A newer answer." } } });
    app.runCommand("!c");
    try std.testing.expect(app.reply_copy_pending);
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_pending.items.len);
}

test "!c copies the last reply's rendered prose, not its tool calls" {
    // Case: !c copied the last tool result; Jesper expected exactly what a
    // mouse drag over the answer yields.
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.runCommand("!c");
    try std.testing.expect(!app.reply_copy_pending);

    const Body = @FieldType(block.Block, "body");
    const bodies = [_]struct { turn: u64, body: Body }{
        .{ .turn = 1, .body = .{ .assistant_msg = .{ .text = "Earlier turn." } } },
        .{ .turn = 2, .body = .{ .assistant_msg = .{ .text = "Checking **both** files:" } } },
        .{ .turn = 2, .body = .{ .tool_call = .{ .call_id = "c1", .name = "bash", .args_json = "{\"command\":\"ls\"}" } } },
        .{ .turn = 2, .body = .{ .tool_result = .{ .call_id = "c1", .status = .ok, .inline_body = "a.zig\nb.zig", .full_body_ref = null } } },
        .{ .turn = 2, .body = .{ .assistant_msg = .{ .text = "Found:\n\n- `a.zig`\n- b.zig" } } },
    };
    for (bodies, 1..) |b, seq| app.applyBlock(.{
        .id = seq,
        .session_id = 1,
        .turn_id = b.turn,
        .seq = seq,
        .ts = 0,
        .body = b.body,
    });

    app.runCommand("!c");
    try std.testing.expect(app.reply_copy_pending);

    var screen = try vaxis.Screen.init(gpa, .{ .rows = 4, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 4, .screen = &screen };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const text = try app.lastReplyText(arena_state.allocator(), win, 80);
    try std.testing.expectEqualStrings("Checking both files:\n\nFound:\n\n• a.zig\n• b.zig", text);
}

test "local commands enter editor history" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined, // /help is entirely client-local
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.submitInput("/help");
    try std.testing.expectEqual(@as(usize, 1), app.view.editor.history.items.len);
    app.view.editor.histUp();
    try std.testing.expectEqualStrings("/help", app.view.editor.text.items);
}

test "layout cache: incremental result equals fresh one-shot layout" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    const Fixture = struct {
        fn fill(app: *App, a: std.mem.Allocator, turns: usize) !void {
            var t: usize = 0;
            var seq: u64 = 1;
            while (t < turns) : (t += 1) {
                const turn_id = t + 10;
                try app.view.blocks.append(a, .{ .kind = .user_msg, .seq = seq, .turn_id = turn_id, .text = try a.dupe(u8, "do the thing"), .label = try a.dupe(u8, "") });
                seq += 1;
                try app.view.blocks.append(a, .{ .kind = .tool_call, .seq = seq, .turn_id = turn_id, .text = try a.dupe(u8, "{\"command\":\"zig build test\"}"), .label = try a.dupe(u8, "bash") });
                seq += 1;
                try app.view.blocks.append(a, .{ .kind = .tool_result, .seq = seq, .turn_id = turn_id, .status = if (t % 3 == 0) .err else .ok, .text = try a.dupe(u8, "line one\nline two\nline three"), .label = try a.dupe(u8, "") });
                seq += 1;
                try app.view.blocks.append(a, .{ .kind = .assistant_msg, .seq = seq, .turn_id = turn_id, .text = try a.dupe(u8, "done: **ok**"), .label = try a.dupe(u8, "") });
                seq += 1;
            }
        }
        fn rendered(a: std.mem.Allocator, app: *App) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            const lines = try layoutLines(a, app, 120);
            for (lines.items) |line| {
                try out.appendSlice(a, try lineText(a, line));
                try out.append(a, '\n');
            }
            return out.items;
        }
    };

    // Incremental: layout after 3 turns (warms cache), add 2 more, layout again.
    var warm = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer warm.deinit();
    try Fixture.fill(&warm, gpa, 3);
    var arena1 = std.heap.ArenaAllocator.init(gpa);
    defer arena1.deinit();
    _ = try Fixture.rendered(arena1.allocator(), &warm);
    try std.testing.expect(warm.view.layout_cache.covered > 0);
    for (warm.view.blocks.items) |*rb| rb.deinit(gpa);
    warm.view.blocks.clearRetainingCapacity();
    try Fixture.fill(&warm, gpa, 5);
    warm.view.layout_epoch +%= 1; // list rebuilt wholesale, as a session switch would
    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();
    _ = try Fixture.rendered(arena2.allocator(), &warm);
    try std.testing.expect(warm.view.layout_cache.covered > 0);
    // Now truly incremental: append one more turn on the warmed cache.
    try Fixture.fill(&warm, gpa, 1);
    var arena3 = std.heap.ArenaAllocator.init(gpa);
    defer arena3.deinit();
    const incremental = try Fixture.rendered(arena3.allocator(), &warm);

    // Fresh app, identical blocks, single cold layout.
    var fresh = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer fresh.deinit();
    try Fixture.fill(&fresh, gpa, 5);
    try Fixture.fill(&fresh, gpa, 1);
    var arena4 = std.heap.ArenaAllocator.init(gpa);
    defer arena4.deinit();
    const cold = try Fixture.rendered(arena4.allocator(), &fresh);

    try std.testing.expectEqualStrings(cold, incremental);
}

test "layout remains bounded around a dangling call between turns" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    const Entry = struct { block.BlockKind, u64, []const u8, []const u8 };
    const entries = [_]Entry{
        .{ .tool_call, 7, "{\"pattern\":\"one\"}", "grep" },
        .{ .tool_result, 7, "ok", "" },
        .{ .tool_call, 7, "{\"path\":\"one\"}", "read_file" },
        .{ .tool_result, 7, "ok", "" },
        .{ .tool_call, 7, "{\"path\":\"two\"}", "read_file" },
        .{ .tool_result, 7, "ok", "" },
        .{ .reasoning, 7, "editing", "" },
        // Historical interrupted turns can end with an unmatched call.
        .{ .tool_call, 7, "{\"path\":\"x\"}", "edit" },
        .{ .user_msg, 8, "next turn", "" },
        .{ .system_note, 8, "interrupted", "" },
    };
    for (entries, 0..) |entry, i| try app.view.blocks.append(gpa, .{
        .kind = entry[0],
        .seq = i + 1,
        .turn_id = entry[1],
        .text = try gpa.dupe(u8, entry[2]),
        .label = try gpa.dupe(u8, entry[3]),
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, &app, 120);
    try std.testing.expect(lines.items.len < 100);
    var saw_summary = false;
    var saw_dangling = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Ran 3 commands") != null) saw_summary = true;
        if (std.mem.indexOf(u8, text, "⚙ Edit") != null) saw_dangling = true;
    }
    try std.testing.expect(saw_summary);
    try std.testing.expect(saw_dangling);
}

test "raw provider reasoning folds; commentary narration stays visible" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // The grok shape: raw reasoning (with a drafted reply inside) followed
    // by the model's deliberate one-line narration, both kind=reasoning.
    try app.view.blocks.append(gpa, .{
        .kind = .reasoning,
        .seq = 1,
        .turn_id = 7,
        .text = try gpa.dupe(u8, "The user wants a review. Thanks for the update, solid work!"),
        .label = try gpa.dupe(u8, ""),
    });
    try app.view.blocks.append(gpa, .{
        .kind = .reasoning,
        .seq = 2,
        .turn_id = 7,
        .text = try gpa.dupe(u8, "Re-reading the tree against the last review."),
        .label = try gpa.dupe(u8, ""),
        .commentary = true,
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const collapsed = try layoutLines(arena, &app, 120);
    var saw_raw = false;
    var saw_narration = false;
    for (collapsed.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Thanks for the update") != null) saw_raw = true;
        if (std.mem.indexOf(u8, text, "Re-reading the tree") != null) saw_narration = true;
    }
    try std.testing.expect(!saw_raw);
    try std.testing.expect(saw_narration);

    // ctrl+t (transcript view) reveals the raw reasoning again.
    app.view.show_tool_transcript = true;
    app.view.layout_epoch +%= 1;
    const expanded = try layoutLines(arena, &app, 120);
    saw_raw = false;
    for (expanded.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Thanks for the update") != null) saw_raw = true;
    }
    try std.testing.expect(saw_raw);
}

test "parallel guest Edit results retain filenames diffstats and colored rows live and on replay" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const args = "{\"changes\":[{\"path\":\"/w/src/a.zig\"}]}";
    const diff = "@@ -1 +1 @@\n-old\n+new";
    const bodies = [_]block.Body{
        .{ .tool_call = .{ .call_id = "edit-1", .name = "Edit", .args_json = args } },
        .{ .tool_call = .{ .call_id = "bash-1", .name = "Bash", .args_json = "{\"command\":\"true\"}" } },
        .{ .tool_result = .{ .call_id = "bash-1", .status = .ok, .inline_body = "shell output", .full_body_ref = null } },
        .{ .tool_result = .{ .call_id = "edit-1", .status = .ok, .inline_body = diff, .full_body_ref = null } },
    };
    for ([_]bool{ false, true }) |replay| {
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
        defer app.deinit();
        try app.view.model.appendSlice(gpa, "codex/default");
        try app.view.cwd.appendSlice(gpa, "/w");
        for (bodies, 1..) |body, seq| {
            const b = block.Block{ .id = seq, .session_id = 1, .turn_id = 1, .seq = seq, .ts = 0, .body = body };
            if (replay) {
                try app.view.blocks.append(gpa, (try allocDurableRenderBlock(gpa, b)).?);
            } else switch (body) {
                .tool_call => |call| app.pushDurableBlock(b, .tool_call, call.args_json, call.name, .ok),
                .tool_result => |result| app.pushDurableToolResult(b, result.inline_body, result.status, null, ""),
                else => unreachable,
            }
        }
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const lines = try layoutLines(arena_state.allocator(), &app, 80);
        var saw_edit = false;
        var added: usize = 0;
        var removed: usize = 0;
        for (lines.items) |line| {
            if (std.mem.indexOf(u8, line.text, "⚙ Edit") != null) {
                saw_edit = true;
                try std.testing.expectEqualStrings("src/a.zig", line.text2);
                try std.testing.expectEqualStrings(" · +1 -1", line.text3);
            }
            if (std.mem.eql(u8, line.text2, "new")) {
                added += 1;
                try std.testing.expectEqual(Palette.diff_add_code, line.fill_style.?);
            }
            if (std.mem.eql(u8, line.text2, "old")) {
                removed += 1;
                try std.testing.expectEqual(Palette.diff_del_code, line.fill_style.?);
            }
        }
        try std.testing.expect(saw_edit);
        try std.testing.expectEqual(@as(usize, 1), added);
        try std.testing.expectEqual(@as(usize, 1), removed);
    }
}

test "a failing sibling expands alone; healthy batch members stay folded" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // Calls-first batch of three; the second result fails.
    const entries = [_]struct { block.BlockKind, []const u8, []const u8, block.ToolStatus }{
        .{ .tool_call, "{\"command\":\"zig version\"}", "bash", .ok },
        .{ .tool_call, "{\"command\":\"jq .lib_dir\"}", "bash", .ok },
        .{ .tool_call, "{\"pattern\":\"curl_easy\"}", "grep", .ok },
        .{ .tool_result, "0.16.0", "", .ok },
        .{ .tool_result, "jq: parse error", "", .err },
        .{ .tool_result, "141: curl_easy_setopt", "", .ok },
    };
    var seq: u64 = 1;
    for (entries) |entry| {
        try app.view.blocks.append(gpa, .{
            .kind = entry[0],
            .seq = seq,
            .turn_id = 7,
            .status = entry[3],
            .text = try gpa.dupe(u8, entry[1]),
            .label = try gpa.dupe(u8, entry[2]),
        });
        seq += 1;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, &app, 120);

    var gear_lines: usize = 0;
    var saw_summary = false;
    var saw_failure = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "⚙") != null) gear_lines += 1;
        if (std.mem.indexOf(u8, text, "Ran 2 commands") != null) saw_summary = true;
        if (std.mem.indexOf(u8, text, "jq: parse error") != null) saw_failure = true;
    }
    // Exactly one expanded call (the failure); the two healthy pairs fold.
    try std.testing.expectEqual(@as(usize, 1), gear_lines);
    try std.testing.expect(saw_summary);
    try std.testing.expect(saw_failure);
}

test "tool summaries merge across commentary into one line" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // Three rounds: commentary + one successful pair each. Previously this
    // rendered three separate "Ran 1 command" lines.
    var seq: u64 = 1;
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        try app.view.blocks.append(gpa, .{ .kind = .reasoning, .seq = seq, .turn_id = 7, .text = try gpa.dupe(u8, "checking things"), .label = try gpa.dupe(u8, "") });
        seq += 1;
        try app.view.blocks.append(gpa, .{ .kind = .tool_call, .seq = seq, .turn_id = 7, .text = try gpa.dupe(u8, "{\"command\":\"true\"}"), .label = try gpa.dupe(u8, "bash") });
        seq += 1;
        try app.view.blocks.append(gpa, .{ .kind = .tool_result, .seq = seq, .turn_id = 7, .text = try gpa.dupe(u8, "ok"), .label = try gpa.dupe(u8, "") });
        seq += 1;
    }
    try app.view.blocks.append(gpa, .{ .kind = .assistant_msg, .seq = seq, .turn_id = 7, .text = try gpa.dupe(u8, "done"), .label = try gpa.dupe(u8, "") });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try layoutLines(arena, &app, 120);

    var summaries: usize = 0;
    var merged = false;
    for (lines.items) |line| {
        const text = try lineText(arena, line);
        if (std.mem.indexOf(u8, text, "Ran ") != null) summaries += 1;
        if (std.mem.indexOf(u8, text, "Ran 3 commands") != null) merged = true;
    }
    try std.testing.expectEqual(@as(usize, 1), summaries);
    try std.testing.expect(merged);
}

test "copy mode: enter, select, yank fills selection and requests copy" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;
    app.view.last_total_lines = 50;
    app.view.last_view_h = 10;
    app.view.last_first_visible = 40;

    try handleKey(&app, .{ .codepoint = 'v' });
    try std.testing.expect(app.copy_cursor != null);
    try std.testing.expectEqual(@as(usize, 49), app.copy_cursor.?.line);

    try handleKey(&app, .{ .codepoint = 'k' });
    try handleKey(&app, .{ .codepoint = 'k' });
    try std.testing.expectEqual(@as(usize, 47), app.copy_cursor.?.line);

    // Anchor char-wise, extend down one line, yank.
    try handleKey(&app, .{ .codepoint = 'v' });
    try std.testing.expect(app.view.sel_anchor != null);
    try handleKey(&app, .{ .codepoint = 'j' });
    try std.testing.expectEqual(@as(usize, 48), app.view.sel_head.line);
    try handleKey(&app, .{ .codepoint = 'y' });
    try std.testing.expect(app.view.copy_pending);
    try std.testing.expect(app.copy_cursor == null); // yank exits copy mode

    // Line-wise: V spans full lines in the selection endpoints.
    try handleKey(&app, .{ .codepoint = 'v' });
    try handleKey(&app, .{ .codepoint = 'V', .mods = .{ .shift = true } });
    try handleKey(&app, .{ .codepoint = 'k' });
    try handleKey(&app, .{ .codepoint = 'y' });
    try std.testing.expectEqual(@as(usize, 0), app.view.sel_anchor.?.col);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), app.view.sel_head.col);
}

test "normal mode: p pastes the yank register into the composer" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;
    try app.yank_register.appendSlice(gpa, "zig build test");
    try handleKey(&app, .{ .codepoint = 'p' });
    try std.testing.expectEqualStrings("zig build test", app.view.editor.text.items);

    // Motions operate on the composer: 0 then w lands after the first word.
    try handleKey(&app, .{ .codepoint = '0' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try handleKey(&app, .{ .codepoint = 'D' });
    // True-vim w: next word START, so D leaves the separator behind.
    try std.testing.expectEqualStrings("zig ", app.view.editor.text.items);

    // ^ is first non-blank, both as a motion and as an operator target.
    app.view.editor.clear();
    app.view.editor.insertSlice("   zig build test");
    app.view.editor.moveLineEnd();
    try handleKey(&app, .{ .codepoint = '^' });
    try std.testing.expectEqual(@as(usize, 3), app.view.editor.cursor);
    try handleKey(&app, .{ .codepoint = '0' });
    try handleKey(&app, .{ .codepoint = '^' });
    try std.testing.expectEqual(@as(usize, 3), app.view.editor.cursor); // forward from the indentation too
    app.view.editor.moveLineEnd();
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = '^' });
    try std.testing.expectEqualStrings("   ", app.view.editor.text.items);
}

test "composer operators: dw ci\" yy dd" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;

    // dw from the start eats the first word and its trailing space.
    app.view.editor.insertSlice("zig build test");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try std.testing.expectEqualStrings("build test", app.view.editor.text.items);
    try std.testing.expectEqualStrings("zig ", app.yank_register.items);

    // ci" clears the quoted span and enters insert mode.
    app.view.editor.clear();
    app.view.editor.insertSlice("run \"the old thing\" now");
    app.view.editor.cursor = 8;
    try handleKey(&app, .{ .codepoint = 'c' });
    try handleKey(&app, .{ .codepoint = 'i' });
    try handleKey(&app, .{ .codepoint = '"' });
    try std.testing.expectEqualStrings("run \"\" now", app.view.editor.text.items);
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expectEqual(@as(usize, 5), app.view.editor.cursor);

    // yy fills the register without touching the text.
    app.mode = .normal;
    app.view.editor.clear();
    app.view.editor.insertSlice("keep me");
    try handleKey(&app, .{ .codepoint = 'y' });
    try handleKey(&app, .{ .codepoint = 'y' });
    try std.testing.expectEqualStrings("keep me", app.view.editor.text.items);
    try std.testing.expectEqualStrings("keep me", app.yank_register.items);

    // dd removes the cursor's line including its newline.
    app.view.editor.clear();
    app.view.editor.insertSlice("one\ntwo\nthree");
    app.view.editor.cursor = 5;
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'd' });
    try std.testing.expectEqualStrings("one\nthree", app.view.editor.text.items);

    // An unknown motion cancels cleanly.
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'z' });
    try std.testing.expectEqualStrings("one\nthree", app.view.editor.text.items);
    try std.testing.expectEqual(@as(u8, 0), app.vim.pending_op);

    // di( around the cursor inside brackets.
    app.view.editor.clear();
    app.view.editor.insertSlice("call(alpha, beta)");
    app.view.editor.cursor = 7;
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 'i' });
    try handleKey(&app, .{ .codepoint = '(' });
    try std.testing.expectEqualStrings("call()", app.view.editor.text.items);
}

test "vim completeness: counts, find, undo, synonyms, linewise paste" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;

    // d2w with a count: two words and their separators.
    app.view.editor.insertSlice("one two three four");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = '2' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try std.testing.expectEqualStrings("three four", app.view.editor.text.items);

    // u undoes it; ctrl+r redoes it.
    try handleKey(&app, .{ .codepoint = 'u' });
    try std.testing.expectEqualStrings("one two three four", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("three four", app.view.editor.text.items);

    // f/t with operator: dt<space> from start eats "three".
    try handleKey(&app, .{ .codepoint = 'd' });
    try handleKey(&app, .{ .codepoint = 't' });
    try handleKey(&app, .{ .codepoint = ' ', .text = " " });
    try std.testing.expectEqualStrings(" four", app.view.editor.text.items);

    // 3w count motion, then x.
    app.view.editor.clear();
    app.view.editor.insertSlice("a bb ccc dddd");
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = '3' });
    try handleKey(&app, .{ .codepoint = 'w' });
    try std.testing.expectEqual(@as(usize, 9), app.view.editor.cursor); // start of dddd
    try handleKey(&app, .{ .codepoint = 'x' });
    try std.testing.expectEqualStrings("a bb ccc ddd", app.view.editor.text.items);

    // r replaces in place; ~ toggles case.
    app.view.editor.moveLineStart();
    try handleKey(&app, .{ .codepoint = 'r' });
    try handleKey(&app, .{ .codepoint = 'A', .text = "A" });
    try std.testing.expectEqualStrings("A bb ccc ddd", app.view.editor.text.items);
    try handleKey(&app, .{ .codepoint = '~' });
    try std.testing.expectEqualStrings("a bb ccc ddd", app.view.editor.text.items);

    // C changes to end of line and enters insert.
    app.view.editor.cursor = 2;
    try handleKey(&app, .{ .codepoint = 'C', .mods = .{ .shift = true } });
    try std.testing.expectEqualStrings("a ", app.view.editor.text.items);
    try std.testing.expectEqual(Mode.insert, app.mode);
    app.mode = .normal;

    // Linewise yank and paste below (Y then p).
    app.view.editor.clear();
    app.view.editor.insertSlice("alpha\nbeta");
    app.view.editor.cursor = 0;
    try handleKey(&app, .{ .codepoint = 'Y', .mods = .{ .shift = true } });
    try std.testing.expect(app.yank_linewise);
    try handleKey(&app, .{ .codepoint = 'p' });
    try std.testing.expectEqualStrings("alpha\nalpha\nbeta", app.view.editor.text.items);

    // o opens a line below and enters insert.
    app.mode = .normal;
    try handleKey(&app, .{ .codepoint = 'o' });
    try std.testing.expectEqual(Mode.insert, app.mode);
    try std.testing.expect(std.mem.startsWith(u8, app.view.editor.text.items, "alpha\nalpha\n\n"));
}

test "J joins lines; gg tops; gt cycles sessions" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.mode = .normal;

    app.view.editor.insertSlice("one\n  two\nthree");
    app.view.editor.cursor = 0;
    try handleKey(&app, .{ .codepoint = 'J', .mods = .{ .shift = true } });
    try std.testing.expectEqualStrings("one two\nthree", app.view.editor.text.items);
    // 3J from the top joins all three lines (two joins).
    try handleKey(&app, .{ .codepoint = 'u' });
    try std.testing.expectEqualStrings("one\n  two\nthree", app.view.editor.text.items);
    app.view.editor.cursor = 0;
    try handleKey(&app, .{ .codepoint = '3' });
    try handleKey(&app, .{ .codepoint = 'J', .mods = .{ .shift = true } });
    try std.testing.expectEqualStrings("one two three", app.view.editor.text.items);

    // gg scrolls to top (clamped in draw); a lone g arms the prefix only.
    app.view.scroll_up = 0;
    try handleKey(&app, .{ .codepoint = 'g' });
    try std.testing.expect(app.vim.pending_g);
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try handleKey(&app, .{ .codepoint = 'g' });
    try std.testing.expect(!app.vim.pending_g);
    try std.testing.expect(app.view.scroll_up > 0);

    // Ngt ordinal math: 1-based, clamps past the end, no-ops on empty.
    try std.testing.expectEqual(@as(?usize, 1), App.recentOrdinalIndex(3, 2));
    try std.testing.expectEqual(@as(?usize, 2), App.recentOrdinalIndex(3, 9));
    try std.testing.expectEqual(@as(?usize, null), App.recentOrdinalIndex(0, 2));
    try std.testing.expectEqual(@as(?usize, null), App.recentOrdinalIndex(3, 0));

    // Yank from copy mode exits it and schedules the highlight clear.
    app.view.last_total_lines = 5;
    app.copy_cursor = .{ .line = 1, .col = 0 };
    try handleKey(&app, .{ .codepoint = 'y' });
    try std.testing.expect(app.copy_cursor == null);
    try std.testing.expect(app.view.copy_pending);
    try std.testing.expect(app.view.sel_clear_after_copy);
}

test "Plan mode keys distinguish toggle and proposal actions" {
    try std.testing.expect(isPlanToggleKey(.{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } }));
    try std.testing.expect(!isPlanToggleKey(.{ .codepoint = vaxis.Key.tab }));
    try std.testing.expectEqual(PlanProposalAction.implement, planProposalAction(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expectEqual(PlanProposalAction.revise, planProposalAction(.{ .codepoint = 'e' }));
    try std.testing.expectEqual(PlanProposalAction.dismiss, planProposalAction(.{ .codepoint = vaxis.Key.escape }));
    try std.testing.expectEqual(PlanProposalAction.dismiss, planProposalAction(.{ .codepoint = 'q' }));
    try std.testing.expectEqual(PlanProposalAction.none, planProposalAction(.{ .codepoint = 'x' }));
}

test "Plan clear result removes only the active session todo" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();
    try app.view.plan.append(gpa, .{ .step = try gpa.dupe(u8, "stale work"), .status = .in_progress });

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .plan_clear_result = .{
        .sid = 8,
        .cleared = true,
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.plan.items.len);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .plan_clear_result = .{
        .sid = 7,
        .cleared = true,
    } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.plan.items.len);
    try std.testing.expectEqualStrings("execution plan cleared", app.notice.items);
}

test "approval state keeps the timer animation active" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .state = .awaiting_approval,
        },
    };
    defer app.deinit();

    try std.testing.expect(app.needsAnimationTick());
}

test "status elapsed metadata survives approval resume and reconnect" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .state = .awaiting_approval,
            .turn_started_ms = 1,
            .turn_phase = .approval,
            .phase_started_ms = 2,
        },
    };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{
        .sid = 7,
        .state = .running,
        .phase = .provider,
        .turn_ms = 73_000,
        .phase_ms = 4_000,
    } }));

    const now_ms = nowWallMs(app.io);
    try std.testing.expect(@abs((now_ms - app.view.turn_started_ms) - 73_000) <= 100);
    try std.testing.expect(@abs((now_ms - app.view.phase_started_ms) - 4_000) <= 100);
    try std.testing.expectEqual(proto.TurnPhase.provider, app.view.turn_phase);
}

test "finalized reasoning clears only its live stream channel across rounds" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    try app.view.reasoning_delta.appendSlice(gpa, "stale raw current raw");
    try app.view.delta.appendSlice(gpa, "stale commentary current commentary");
    try app.view.stream_layout_cache.update(gpa, app.view.delta.items, 80);

    app.applyBlock(.{
        .id = 1,
        .session_id = 7,
        .turn_id = 9,
        .seq = 1,
        .ts = 0,
        .body = .{ .reasoning = .{ .text = "current raw" } },
    });
    try std.testing.expectEqual(@as(usize, 0), app.view.reasoning_delta.items.len);
    try std.testing.expectEqualStrings("stale commentary current commentary", app.view.delta.items);

    try app.view.reasoning_delta.appendSlice(gpa, "next raw");
    app.applyBlock(.{
        .id = 2,
        .session_id = 7,
        .turn_id = 9,
        .seq = 2,
        .ts = 0,
        .body = .{ .reasoning = .{ .text = "current commentary", .commentary = true } },
    });
    try std.testing.expectEqual(@as(usize, 0), app.view.delta.items.len);
    try std.testing.expectEqualStrings("next raw", app.view.reasoning_delta.items);
    try std.testing.expectEqual(@as(usize, 0), app.view.stream_layout_cache.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.view.stream_layout_cache.preview.len);
    try std.testing.expectEqual(@as(usize, 0), app.view.stream_layout_cache.source_len);

    try app.view.delta.appendSlice(gpa, "next commentary");
    try std.testing.expectEqualStrings("next commentary", app.view.delta.items);
}

test "Plan mode proposal becomes actionable only from a live finalized answer" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
            .plan_mode = true,
        },
    };
    defer app.deinit();

    app.view.history_loading = true;
    app.applyBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 1,
        .seq = 1,
        .ts = 0,
        .body = .{ .assistant_msg = .{ .text = "old proposal" } },
    });
    try std.testing.expect(!app.view.plan_proposal_ready);

    app.view.history_loading = false;
    app.applyBlock(.{
        .id = 2,
        .session_id = 1,
        .turn_id = 2,
        .seq = 2,
        .ts = 0,
        .body = .{ .assistant_msg = .{ .text = "new proposal" } },
    });
    try std.testing.expect(app.view.plan_proposal_ready);

    app.applyBlock(.{
        .id = 3,
        .session_id = 1,
        .turn_id = 3,
        .seq = 3,
        .ts = 0,
        .body = .{ .user_msg = .{ .text = "revise it" } },
    });
    try std.testing.expect(!app.view.plan_proposal_ready);
}

test "plan table centers current work and retains completed timings" {
    const items = [_]PlanItemOwned{
        .{ .step = @constCast("one"), .status = .completed },
        .{ .step = @constCast("two"), .status = .completed },
        .{ .step = @constCast("three"), .status = .in_progress },
        .{ .step = @constCast("four"), .status = .pending },
        .{ .step = @constCast("five"), .status = .pending },
        .{ .step = @constCast("six"), .status = .pending },
    };
    const visible = planDisplayRange(&items, 3);
    try std.testing.expectEqual(@as(usize, 1), visible.start);
    try std.testing.expectEqual(@as(usize, 3), visible.len);

    const completed = [_]PlanItemOwned{
        .{ .step = @constCast("one"), .status = .completed },
        .{ .step = @constCast("two"), .status = .completed },
    };
    try std.testing.expectEqual(@as(usize, 2), planDisplayRange(&completed, 5).len);
    try std.testing.expectEqual(@as(usize, 0), planDisplayRange(&items, 0).len);
    try std.testing.expect(hasUnfinishedPlan(&items));
    try std.testing.expect(!hasUnfinishedPlan(&completed));
}

test "live plan reserves a framed blank row above the composer" {
    const items = [_]PlanItemOwned{.{
        .step = @constCast("work"),
        .status = .in_progress,
    }};
    const with_plan = planSurfaceLayout(20, 0, 3, &items);
    try std.testing.expectEqual(@as(u16, 3), with_plan.plan_h);
    try std.testing.expectEqual(@as(u16, 12), with_plan.view_h);

    const without_plan = planSurfaceLayout(20, 0, 3, &.{});
    try std.testing.expectEqual(@as(u16, 0), without_plan.plan_h);
    try std.testing.expectEqual(@as(u16, 15), without_plan.view_h);
}

test "completed plan leaves the live panel and remains durable in transcript" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.applyBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 1,
        .seq = 1,
        .ts = 0,
        .body = .{ .plan = .{ .items = &.{.{ .step = "Inspect", .status = .in_progress }} } },
    });
    try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.view.plan.items.len);

    app.applyBlock(.{
        .id = 2,
        .session_id = 1,
        .turn_id = 1,
        .seq = 2,
        .ts = 0,
        .body = .{ .plan = .{ .items = &.{.{
            .step = "Inspect",
            .status = .completed,
            .duration_ms = 4_200,
        }} } },
    });
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqual(block.BlockKind.plan, app.view.blocks.items[0].kind);
    try std.testing.expectEqual(@as(usize, 0), app.view.plan.items.len);

    app.applyBlock(.{
        .id = 3,
        .session_id = 1,
        .turn_id = 2,
        .seq = 3,
        .ts = 0,
        .body = .{ .user_msg = .{ .text = "what next?" } },
    });
    try std.testing.expectEqual(@as(usize, 0), app.view.plan.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.view.blocks.items.len);
    try std.testing.expectEqual(block.BlockKind.plan, app.view.blocks.items[0].kind);
    try std.testing.expectEqualStrings("Inspect", app.view.blocks.items[0].plan_items[0].step);
}

test "plan table uses semantic markers, stable columns, and concise timing" {
    const pending = planMarker(.pending, .idle, 0);
    const active = planMarker(.in_progress, .running, 3);
    const paused = planMarker(.in_progress, .idle, 3);
    const failed = planMarker(.in_progress, .err, 3);
    const completed = planMarker(.completed, .idle, 0);

    try std.testing.expectEqualStrings("·", pending.glyph);
    try std.testing.expectEqualStrings(spinner_frames[3], active.glyph);
    try std.testing.expectEqualStrings("⏸", paused.glyph);
    try std.testing.expectEqual(@as(usize, 1), displayWidth(paused.glyph));
    try std.testing.expect(vaxis.Color.eql(Palette.plan_pending.fg, paused.glyph_style.fg));
    try std.testing.expect(!paused.text_style.bold);
    try std.testing.expectEqualStrings("×", failed.glyph);
    try std.testing.expectEqual(@as(usize, 1), displayWidth(failed.glyph));
    try std.testing.expect(vaxis.Color.eql(Palette.plan_error.fg, failed.glyph_style.fg));
    try std.testing.expectEqualStrings("✔", completed.glyph);
    try std.testing.expectEqual(@as(usize, 1), displayWidth(completed.glyph));
    try std.testing.expect(vaxis.Color.eql(Palette.plan_done_mark.fg, completed.glyph_style.fg));
    try std.testing.expect(vaxis.Color.eql(Palette.plan_pending.fg, completed.text_style.fg));
    try std.testing.expect(!completed.text_style.dim);
    try std.testing.expect(active.text_style.bold);

    const wide = planTableWidths(80);
    try std.testing.expectEqual(@as(usize, 67), wide.task);
    try std.testing.expectEqual(@as(usize, 10), wide.time);
    const narrow = planTableWidths(20);
    try std.testing.expectEqual(@as(usize, 10), narrow.task);
    try std.testing.expectEqual(@as(usize, 7), narrow.time);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("<1s", try formatPlanDuration(arena, 450));
    try std.testing.expectEqualStrings("18s", try formatPlanDuration(arena, 18_400));
    try std.testing.expectEqualStrings("2m 5s", try formatPlanDuration(arena, 125_000));
    try std.testing.expectEqualStrings("1h 2m", try formatPlanDuration(arena, 3_720_000));
    const task_rule = try planRule(arena, wide.task);
    const time_rule = try planRule(arena, wide.time);
    try std.testing.expectEqual(@as(usize, 67), displayWidth(task_rule));
    try std.testing.expectEqual(@as(usize, 10), displayWidth(time_rule));
    try std.testing.expect(std.mem.indexOf(u8, task_rule, "TODO") == null);
    try std.testing.expect(std.mem.indexOf(u8, time_rule, "TIME") == null);

    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = std.testing.allocator,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(std.testing.allocator),
            .state = .running,
        },
    };
    defer app.deinit();
    const timed_active = PlanItemOwned{
        .step = @constCast("work"),
        .status = .in_progress,
        .started_at_ms = 2_000,
        .duration_ms = 3_000,
    };
    try std.testing.expectEqual(@as(?u64, 6_000), planItemTimeMs(&app, timed_active, 5_000));
    app.view.state = .idle;
    try std.testing.expectEqual(@as(?u64, 3_000), planItemTimeMs(&app, timed_active, 50_000));
}

test "parked approvals are findable per tree; typing never jumps tabs" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 10,
            .editor = Editor.init(gpa),
        },
    };
    defer app.deinit();

    app.replaceSessionSummaries(&.{ .{
        .sid = 10,
        .title = "focused root",
        .model = "m",
        .status = "idle",
        .created_at = 10,
        .running = false,
        .full_access = true,
    }, .{
        .sid = 20,
        .title = "other root",
        .model = "m",
        .status = "idle",
        .created_at = 20,
        .running = false,
    }, .{
        .sid = 21,
        .parent_sid = 20,
        .kind = .task_child,
        .title = "parked child",
        .model = "m",
        .status = "awaiting_approval",
        .state = .awaiting_approval,
        .created_at = 21,
        .running = false,
    } });

    try std.testing.expect(app.view.permissions_full);

    // Activating the flagged tree lands on the parked child, not the root.
    try std.testing.expectEqual(@as(?u64, 21), app.awaitingSessionInTree(20));
    try std.testing.expectEqual(@as(?u64, null), app.awaitingSessionInTree(10));
    // A question or approval parked in another tab never pulls you there:
    // y/n starting a message ("no, …") just type.
    try handleKey(&app, .{ .codepoint = 'n', .text = "n" });
    try std.testing.expectEqual(@as(u64, 10), app.view.sid);
    try std.testing.expectEqualStrings("n", app.view.editor.text.items);
    app.view.editor.clear();

    // FULL ACCESS is per session (server truth), not App state: an upsert
    // for the focused session updates the badge; other sessions never do.
    app.upsertSessionSummary(.{
        .sid = 10,
        .title = "focused root",
        .model = "m",
        .status = "idle",
        .created_at = 10,
        .running = false,
        .full_access = true,
    });
    try std.testing.expect(app.view.permissions_full);
    app.upsertSessionSummary(.{
        .sid = 10,
        .title = "focused root",
        .model = "m",
        .status = "idle",
        .created_at = 10,
        .running = false,
        .full_access = false,
    });
    try std.testing.expect(!app.view.permissions_full);
}

test "project permission commands preserve paths and leave full access unchanged" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const cases = [_]struct { input: []const u8, action: proto.ProjectPermissionAction, path: []const u8 }{
        .{ .input = "allow '/cache with spaces'", .action = .allow, .path = "/cache with spaces" },
        .{ .input = "revoke /a's cache", .action = .revoke, .path = "/a's cache" },
        .{ .input = "list", .action = .show, .path = "" },
        .{ .input = "clear", .action = .clear, .path = "" },
    };
    for (cases) |case| {
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .permissions_full = true, .editor = Editor.init(gpa) } };
        defer app.deinit();
        app.setPermissions(case.input);
        const msg = try proto.decode(proto.ClientMsg, arena.allocator(), std.mem.trimEnd(u8, output.written(), "\n"));
        try std.testing.expectEqual(@as(u64, 42), msg.project_permissions.sid);
        try std.testing.expectEqual(case.action, msg.project_permissions.action);
        try std.testing.expectEqualStrings(case.path, msg.project_permissions.path);
        try std.testing.expect(app.view.permissions_full);
    }
}

test "review prompt expansion names the council, roster, and question" {
    const gpa = std.testing.allocator;
    var council = OwnedCouncil{ .name = try gpa.dupe(u8, "core") };
    defer council.deinit(gpa);
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/x-ai/grok-4.6"));
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/z-ai/glm-5.3"));

    const prompt = try buildReviewPrompt(gpa, &council, "is the cache safe?");
    defer gpa.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "council \"core\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "- openrouter/x-ai/grok-4.6\n- openrouter/z-ai/glm-5.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "task_batch") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "mcp__marlin__task_batch") != null);
    try std.testing.expect(std.mem.endsWith(u8, prompt, "Question for the council: is the cache safe?"));
}

test "review runs on guest sessions with a marlin MCP bridge and rejects Muse" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    var council = OwnedCouncil{ .name = try gpa.dupe(u8, "core") };
    try council.models.append(gpa, try gpa.dupe(u8, "openrouter/x-ai/grok-4.6"));
    try app.councils.append(gpa, council);

    // Muse has no marlin MCP bridge yet, so /review explains why instead of submitting.
    try app.view.model.appendSlice(gpa, "muse/default");
    app.runCommand("/review core check this");
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "Muse") != null);

    // Bridged guest models pass the guard (conn is unused only when submitInput is not reached,
    // so verify via guestBackend that claudecode/codex/agy are not blocked).
    for ([_][]const u8{ "claudecode/sonnet", "codex/gpt-5", "agy/default" }) |model| {
        try std.testing.expect(proto.guestBackend(model) != .muse);
    }
}

test "transcript spacing invariant: every section breathes, nothing doubles" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    // Every block kind, in deliberately hostile adjacency: summaries after
    // cards (the reported bug), commentary between tool stretches, notes and
    // markers back to back.
    const Entry = struct { block.BlockKind, u64, []const u8, []const u8, bool };
    const entries = [_]Entry{
        .{ .user_msg, 7, "start the work", "", false },
        .{ .tool_call, 7, "{\"command\":\"zig build\"}", "bash", false },
        .{ .tool_result, 7, "ok", "", false },
        .{ .tool_call, 7, "{\"pattern\":\"x\"}", "grep", false },
        .{ .tool_result, 7, "ok", "", false },
        .{ .user_msg, 7, "and now?", "", false },
        .{ .tool_call, 7, "{\"path\":\"a\"}", "read_file", false },
        .{ .tool_result, 7, "ok", "", false },
        .{ .reasoning, 7, "checking the gate before answering", "", true },
        .{ .tool_call, 7, "{\"path\":\"b\"}", "read_file", false },
        .{ .tool_result, 7, "ok", "", false },
        .{ .assistant_msg, 7, "all good", "", false },
        .{ .steer, 7, "also check the docs", "", false },
        .{ .compaction, 7, "", "", false },
        .{ .system_note, 7, "context compacted automatically", "", false },
        .{ .user_msg, 8, "next round", "", false },
        .{ .assistant_msg, 8, "done", "", false },
    };
    for (entries, 0..) |entry, i| try app.view.blocks.append(gpa, .{
        .kind = entry[0],
        .seq = i + 1,
        .turn_id = entry[1],
        .text = try gpa.dupe(u8, entry[2]),
        .label = try gpa.dupe(u8, entry[3]),
        .commentary = entry[4],
    });

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Pass = struct { show_transcript: bool, state: proto.SessionState };
    for ([_]Pass{
        .{ .show_transcript = false, .state = .idle },
        .{ .show_transcript = true, .state = .idle },
        // Running splits the active turn into the tail layout range: the
        // freshly submitted prompt is the tail's first section and its air
        // must survive the range seam (the reported flush-card bug).
        .{ .show_transcript = false, .state = .running },
    }) |pass| {
        const show_transcript = pass.show_transcript;
        app.view.show_tool_transcript = show_transcript;
        app.view.state = pass.state;
        app.view.layout_epoch +%= 1;
        const lines = try layoutLines(arena, &app, 100);
        try std.testing.expect(lines.items.len > 0);

        var saw_dense_flush = false;
        for (lines.items, 0..) |line, i| {
            const plain_blank = line.text.len == 0 and line.text2.len == 0 and
                line.text3.len == 0 and line.fill_style == null;
            const prev: ?Line = if (i > 0) lines.items[i - 1] else null;
            const prev_plain_blank = if (prev) |p|
                p.text.len == 0 and p.text2.len == 0 and p.text3.len == 0 and p.fill_style == null
            else
                false;

            // 1. Never two plain blanks in a row; never a leading blank.
            if (plain_blank) try std.testing.expect(i > 0 and !prev_plain_blank);

            // 2. Content never sits flush under a card: a filled padding row
            //    is only ever followed by more card rows or a plain blank.
            if (prev != null and prev.?.fill_style != null and line.fill_style == null) {
                try std.testing.expect(plain_blank);
            }

            // 2b. Nor above one: a card's first filled row always has air —
            //     this is the range-seam case (a freshly submitted prompt
            //     starts the tail range, whose leading blank is a no-op in
            //     its own list and must be restored at concatenation).
            if (line.fill_style != null and prev != null and prev.?.fill_style == null) {
                try std.testing.expect(prev_plain_blank);
            }

            // 3. Section markers always breathe: one blank (or a card row,
            //    for labels attached to cards) directly above.
            const is_marker = std.mem.startsWith(u8, line.text, "  • ") or
                std.mem.startsWith(u8, line.text, "  · ") or
                std.mem.startsWith(u8, line.text, "  ↪ ") or
                std.mem.startsWith(u8, line.text, "  ≋ ");
            if (is_marker) {
                try std.testing.expect(i > 0);
                try std.testing.expect(prev_plain_blank or prev.?.fill_style != null);
            }

            // Dense grouping must survive: in the full transcript view a
            // result row sits flush under its call row.
            if (show_transcript and i > 0) {
                const text = try lineText(arena, line);
                const prev_text = try lineText(arena, prev.?);
                if (std.mem.indexOf(u8, prev_text, "⚙") != null and !plain_blank and
                    std.mem.indexOf(u8, text, "⚙") == null and text.len > 0)
                {
                    saw_dense_flush = true;
                }
            }
        }
        // 4. Nothing trails.
        const last = lines.items[lines.items.len - 1];
        try std.testing.expect(last.text.len > 0 or last.text2.len > 0 or
            last.text3.len > 0 or last.fill_style != null);
        if (show_transcript) try std.testing.expect(saw_dense_flush);
    }
}

test "/screensaver daybreak takes an hour or cycle; other effects refuse the word; a bare start clears it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{
            .sid = 1,
            .editor = Editor.init(gpa),
        },
        .term_cols = 80,
        .term_rows = 24,
    };
    defer app.deinit();

    app.runCommand("/screensaver daybreak cycle");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expect(app.sky_override != null and app.sky_override.? == .cycle);
    _ = app.dismissScreensaver();

    app.runCommand("/screensaver daybreak 18.5");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expectEqual(@as(f32, 18.5), app.sky_override.?.hour);
    _ = app.dismissScreensaver();

    app.runCommand("/screensaver daybreak");
    try std.testing.expect(app.screensaver_active);
    try std.testing.expect(app.sky_override == null);
    _ = app.dismissScreensaver();

    app.runCommand("/screensaver daybreak 25");
    try std.testing.expect(!app.screensaver_active);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "usage: /screensaver daybreak") != null);

    app.runCommand("/screensaver matrix cycle");
    try std.testing.expect(!app.screensaver_active);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "takes no hour") != null);

    app.runCommand("/animate daybreak cycle");
    try std.testing.expect(app.ui_animation != null);
    try std.testing.expect(app.sky_override != null);
}

test "deliberate daemon shutdown exits the TUI before reconnect" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();
    try std.testing.expect(!app.should_quit);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .daemon_stopping = .{} }));
    try std.testing.expect(app.should_quit);
}

test "web status view preserves the session draft and Escape returns to it" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 7, .editor = Editor.init(gpa) }, .saved_web = true };
    defer app.deinit();
    app.view.editor.insertSlice("unfinished draft");
    const line = try proto.encode(gpa, proto.DaemonMsg{ .web_status_result = .{ .enabled = true, .state = "running", .url = "https://phone.example/", .logs = &.{"GET /events"} } });
    app.handleDaemonLine(line);
    try std.testing.expect(app.web_available and app.web_view and !app.saved_web);
    try std.testing.expect(std.mem.indexOf(u8, app.web_text.items, "https://phone.example/") != null);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!app.web_view);
    try std.testing.expectEqualStrings("unfinished draft", app.view.editor.text.items);
}

test "web output links retain their full destination in a narrow terminal" {
    const gpa = std.testing.allocator;
    var screen = try vaxis.Screen.init(gpa, .{ .rows = 2, .cols = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 24, .height = 2, .screen = &screen };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const uri = "https://accordion.tail526a9.ts.net/";
    try tui.drawWebLine(win, arena.allocator(), "tailnet: " ++ uri, 1);
    try std.testing.expectEqualStrings(uri, linkAtMouse(win, .{ .row = 1, .col = 12, .button = .left, .mods = .{ .ctrl = true }, .type = .press }, false).?);
    try std.testing.expectEqualStrings(uri, win.readCell(23, 1).?.link.uri);
    try std.testing.expectEqualStrings("", win.readCell(0, 1).?.link.uri);
}

test "option-arrows switch tabs only while the composer is empty" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
    };
    defer app.deinit();
    const right = vaxis.Key{ .codepoint = vaxis.Key.right, .mods = .{ .alt = true } };

    // Empty composer in insert mode: tabs.
    try std.testing.expectEqual(@as(?i8, 1), optionArrowSwitchesTabs(&app, right));
    // A draft in insert mode: the key is a word motion again.
    app.view.editor.insertSlice("foo bar");
    try std.testing.expectEqual(@as(?i8, null), optionArrowSwitchesTabs(&app, right));
    app.view.editor.cursor = 0;
    try handleKey(&app, right);
    try std.testing.expect(app.view.editor.cursor > 0);
    try std.testing.expectEqualStrings("foo bar", app.view.editor.text.items);
    // Escape parked the draft in normal mode: still a word motion, not a tab.
    app.mode = .normal;
    try std.testing.expectEqual(@as(?i8, null), optionArrowSwitchesTabs(&app, right));
    app.view.editor.cursor = 0;
    try handleKey(&app, right);
    try std.testing.expect(app.view.editor.cursor > 0);
    try std.testing.expectEqualStrings("foo bar", app.view.editor.text.items);
    // Empty composer in normal mode: tabs.
    app.view.editor.clear();
    try std.testing.expectEqual(@as(?i8, 1), optionArrowSwitchesTabs(&app, right));
}

test "/cwd suggests directories under the session cwd, one segment at a time, never submitting" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-suggest");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "projects/marlin");
    try root.createDirPath(io, "notes");

    var app = App{ .gpa = gpa, .io = io, .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    app.view.editor.insertSlice("/cwd ");
    try serveCwdCompletions(&app);
    var suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), suggestions.len);
    try std.testing.expectEqualStrings("/cwd notes/", suggestions[0].label);
    try std.testing.expectEqualStrings("/cwd projects/", suggestions[1].replacement);
    try std.testing.expect(!suggestions[1].submit_on_enter);

    app.view.editor.clear();
    app.view.editor.insertSlice("/cwd projects/m");
    try serveCwdCompletions(&app);
    suggestions = try commandSuggestions(&app, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), suggestions.len);
    try std.testing.expectEqualStrings("/cwd projects/marlin/", suggestions[0].replacement);

    // No HOME means ~ offers nothing.
    app.view.editor.clear();
    app.view.editor.insertSlice("/cwd ~/");
    try std.testing.expectEqual(@as(usize, 0), (try commandSuggestions(&app, arena_state.allocator())).len);
}

test "a typed provider/model that matches nothing is offered as-is, but only well-formed and only in the model picker" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) }, .picker_kind = .model, .picker = 0 };
    defer app.deinit();
    try app.picker_filter.appendSlice(gpa, "codex/gpt-6-astra");
    try std.testing.expectEqualStrings("codex/gpt-6-astra", app.typedModelFallback(0).?);
    try std.testing.expect(app.typedModelFallback(3) == null); // something matched: pick from the list
    app.picker_kind = .council;
    try std.testing.expect(app.typedModelFallback(0) == null);
    app.picker_kind = .model;
    for ([_][]const u8{ "astra", "codex/", "/gpt-6", "codex/gpt 6", "" }) |bad| {
        app.picker_filter.clearRetainingCapacity();
        try app.picker_filter.appendSlice(gpa, bad);
        try std.testing.expect(app.typedModelFallback(0) == null);
    }
}

test "cwd Tab completes but Enter submits the typed directory instead of its children" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-enter");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "projects/marlin/src");
    try root.createDirPath(io, "projects/other");
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cwd proj");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd projects/", app.view.editor.text.items);
    // No explicit menu selection: Enter keeps the directory just completed.
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"projects/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "marlin") == null);
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.text.items.len);
}

test "cwd Enter encodings submit the typed path despite a highlighted child" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-enter-keys");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "parent/first");
    try root.createDirPath(io, "parent/second");
    const enter_keys = [_]vaxis.Key{
        .{ .codepoint = vaxis.Key.enter },
        .{ .codepoint = vaxis.Key.kp_enter },
        .{ .codepoint = '\n' },
        .{ .codepoint = 0, .text = "\r" },
    };
    for (enter_keys) |key| {
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        var app = App{ .gpa = gpa, .io = io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) }, .command_selection = 1 };
        defer app.deinit();
        app.setCwdStr(tmp.path);
        app.view.editor.insertSlice("/cwd parent/");
        try serveCwdCompletions(&app);
        try handleKey(&app, key);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"parent/\"") != null);
        try std.testing.expectEqual(@as(usize, 0), app.view.editor.text.items.len);
    }
}

test "scrollback stays fixed through live activity shrinking, output and viewport changes" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 32, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa), .state = .running } };
    defer app.deinit();
    for (0..60) |i| {
        const text = try std.fmt.allocPrint(gpa, "Saved transcript line {d}", .{i});
        defer gpa.free(text);
        app.pushBlock(.system_note, text, "", .ok);
    }
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    const Snapshot = struct {
        fn text(alloc: std.mem.Allocator, win: vaxis.Window, top: usize) ![]const u8 {
            var result: std.ArrayList(u8) = .empty;
            for (top..top + 8) |row| {
                for (0..80) |col| {
                    const cell = win.readCell(@intCast(col), @intCast(row)).?;
                    try result.appendSlice(alloc, cell.char.grapheme);
                }
                try result.append(alloc, '\n');
            }
            return result.items;
        }
    };
    try draw(&app, &vx, arena);
    app.view.scroll_up = 20;
    try draw(&app, &vx, arena);
    const first = app.view.last_first_visible;
    const reading = try Snapshot.text(arena, vx.window(), app.tabBarRows());
    for (0..3) |_| {
        for (0..10) |step| {
            switch (step) {
                0 => app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{ .sid = 42, .items = &.{
                    .{ .id = "scout", .kind = .agent, .name = "Scout", .detail = "Inspecting files" },
                    .{ .id = "test", .kind = .process, .name = "Tests", .detail = "Running checks" },
                } } })),
                1 => app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{ .sid = 42, .items = &.{} } })),
                2 => app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .delta = .{ .sid = 42, .turn_id = 1, .text = repeat("New output\n\n", 10) } })),
                3 => app.applyBlock(.{ .id = 1, .session_id = 42, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .assistant_msg = .{ .text = "Completed output" } } }),
                4 => app.view.editor.insertSlice(repeat("draft line\n", 4)),
                5 => app.view.editor.clear(),
                6 => app.setPlan(&.{.{ .step = "Checking the implementation", .status = .in_progress }}),
                7 => app.setPlan(&.{}),
                8 => app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 42, .state = .idle } })),
                9 => app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 42, .state = .running } })),
                else => unreachable,
            }
            try draw(&app, &vx, arena);
            try std.testing.expectEqual(first, app.view.last_first_visible);
            try std.testing.expectEqualStrings(reading, try Snapshot.text(arena, vx.window(), app.tabBarRows()));
        }
    }
    // Explicit navigation still works, and returning to the bottom resumes following.
    app.view.scroll_up += 3;
    try draw(&app, &vx, arena);
    try std.testing.expectEqual(first - 3, app.view.last_first_visible);
    app.view.scroll_up = 0;
    try app.view.delta.appendSlice(gpa, repeat("Follow the new output\n\n", 10));
    try draw(&app, &vx, arena);
    try std.testing.expectEqual(@as(usize, 0), app.view.scroll_up);
    try std.testing.expectEqual(app.view.last_total_lines - app.view.last_view_h, app.view.last_first_visible);
}

test "long pinned prompts cap at ten rows and retain full scrollback" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 40, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.view.state = .running;
    const prompt = repeat("a long request with details\n", 80);
    try app.view.blocks.append(gpa, .{ .kind = .user_msg, .turn_id = 1, .text = try gpa.dupe(u8, prompt), .label = try gpa.dupe(u8, "") });
    try app.view.blocks.append(gpa, .{ .kind = .assistant_msg, .turn_id = 1, .text = try gpa.dupe(u8, "visible answer"), .label = try gpa.dupe(u8, "") });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 10), app.view.last_pinned_rows);
    try std.testing.expect(app.view.last_body_rows > 0);
    try std.testing.expectEqualStrings(prompt, app.view.blocks.items[0].text);
    try std.testing.expect(app.visibleLineAtRow(8) == null);
    const marker = vx.window().readCell(1, @intCast(app.tabBarRows() + 8)).?;
    try std.testing.expectEqualStrings("…", marker.char.grapheme);
    // Resizing the same terminal recalculates the budget. Tiny terminals
    // omit the pin instead of letting its minimum chrome exceed one quarter.
    for ([_]struct { height: u16, pinned: usize }{
        .{ .height = 24, .pinned = 6 },
        .{ .height = 12, .pinned = 0 },
        .{ .height = 48, .pinned = 10 },
    }) |size| {
        try vx.resize(gpa, &output.writer, .{ .rows = size.height, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        frame.deinit();
        frame = std.heap.ArenaAllocator.init(gpa);
        try draw(&app, &vx, frame.allocator());
        try std.testing.expectEqual(size.pinned, app.view.last_pinned_rows);
        try std.testing.expect(app.view.last_pinned_rows <= size.height / 4);
    }
    app.view.scroll_up = 1;
    frame.deinit();
    frame = std.heap.ArenaAllocator.init(gpa);
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
    try std.testing.expect(app.visibleLineAtRow(0) != null);
}

test "git status polling is throttled, capability gated and rejects stale cwd replies" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr("/repo");
    app.maybeRequestGitStatus(1000);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    app.git_supported = true;
    app.maybeRequestGitStatus(1000);
    const request_len = output.written().len;
    try std.testing.expect(request_len > 0);
    app.maybeRequestGitStatus(5999);
    try std.testing.expectEqual(request_len, output.written().len);
    app.maybeRequestGitStatus(6000);
    try std.testing.expectEqual(request_len * 2, output.written().len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_git_status = .{ .sid = 42, .cwd = "/repo", .branch = "main", .counts = .{ .ahead = 2, .behind = 3 } } }));
    try std.testing.expect(!app.refresh_requested);
    try std.testing.expectEqualStrings("main", app.git_label.items);
    app.setCwdStr("/elsewhere");
    app.maybeRequestGitStatus(6001);
    try std.testing.expectEqualStrings("", app.git_label.items);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_git_status = .{ .sid = 42, .cwd = "/repo", .branch = "stale" } }));
    try std.testing.expectEqualStrings("", app.git_label.items);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_git_status = .{ .sid = 43, .cwd = "/elsewhere", .branch = "wrong-session" } }));
    try std.testing.expectEqualStrings("", app.git_label.items);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_git_status = .{ .sid = 42, .cwd = "/elsewhere", .branch = "topic" } }));
    try std.testing.expectEqualStrings("topic", app.git_label.items);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_git_status = .{ .sid = 42, .cwd = "/elsewhere" } }));
    try std.testing.expectEqualStrings("", app.git_label.items);
}

test "guest activity snapshots are owned and clear when the turn settles" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 42, .editor = Editor.init(gpa), .state = .running } };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{
        .sid = 42,
        .items = &.{.{
            .id = "agent-1",
            .kind = .agent,
            .name = "Scout",
            .detail = "inspect tests",
        }},
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.guest_activity.len);
    try std.testing.expectEqual(@as(usize, 1), app.guestActivity(42).len);
    try std.testing.expectEqualStrings("Scout", app.view.guest_activity[0].name);
    try std.testing.expectEqualStrings("inspect tests", app.view.guest_activity[0].detail);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .status = .{ .sid = 42, .state = .idle } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.guest_activity.len);
    // The adapter's terminal empty snapshot owns catalog cleanup. Status may
    // race ahead of it, so the unified work tree remains accurate meanwhile.
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{ .sid = 42, .items = &.{} } }));
    try std.testing.expectEqual(@as(usize, 0), app.guestActivity(42).len);
}

test "background guest activity is retained without a transcript subscription" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{
        .sid = 99,
        .items = &.{
            .{ .id = "agent", .kind = .agent, .name = "Scout", .detail = "inspect" },
            .{ .id = "shell", .parent_id = "agent", .kind = .process, .name = "Bash", .detail = "sleep 20" },
        },
    } }));
    try std.testing.expectEqual(@as(usize, 2), app.guestActivity(99).len);
    try std.testing.expectEqualStrings("sleep 20", app.guestActivity(99)[1].detail);
    // Background snapshots must not leak into the focused transcript.
    try std.testing.expectEqual(@as(usize, 0), app.view.guest_activity.len);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_activity = .{ .sid = 99, .items = &.{} } }));
    try std.testing.expectEqual(@as(usize, 0), app.guestActivity(99).len);
}

test "cwd Tab and arrows accept directory selections and descend without submitting" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-menu");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "projects/marlin/src");
    try root.createDirPath(io, "projects/other/deep");
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cwd proj");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd projects/", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expect(app.cwdMenuSelected());
    try std.testing.expectEqual(@as(usize, 0), app.command_selection);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(@as(usize, 1), app.command_selection);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 0), app.command_selection);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    try std.testing.expectEqual(@as(usize, 1), app.command_selection);
    try std.testing.expect(!app.view.plan_mode);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd projects/other/", app.view.editor.text.items);
    try std.testing.expect(!app.cwdMenuSelected());
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd projects/other/deep/", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"projects/other/deep/\"") != null);
}

test "cwd selection handles spaces and Enter accepts an explicitly chosen directory" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-spaces");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "team alpha");
    try root.createDirPath(io, "team beta/src dir");
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cwd team ");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 1), app.command_selection);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd team beta/", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.kp_enter });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"team beta/src dir/\"") != null);
}

test "cwd editing and Escape cancel menu selection while history retains arrow keys" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-edit-menu");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "alpha");
    try root.createDirPath(io, "beta");
    var app = App{ .gpa = gpa, .io = io, .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cwd ");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(app.cwdMenuSelected());
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!app.cwdMenuSelected());
    try std.testing.expectEqual(tui.Mode.insert, app.mode);
    try std.testing.expectEqualStrings("/cwd ", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.left });
    try std.testing.expect(!app.cwdMenuSelected());
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.right });
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = 'b', .text = "b" });
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd beta/", app.view.editor.text.items);
    app.view.editor.clear();
    app.view.editor.pushHistory("older");
    app.view.editor.pushHistory("/cwd ");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("/cwd ", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqualStrings("older", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expect(!app.view.editor.isWalkingHistory());
    try std.testing.expect(app.cwdMenuSelected());
}

test "cwd menu scrolls to and visibly highlights matches beyond the first twelve" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cwd-menu-scroll");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..15) |i| try root.createDirPath(io, try std.fmt.allocPrint(arena, "dir{d:0>2}", .{i}));
    var app = App{ .gpa = gpa, .io = io, .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cwd ");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 14), app.command_selection);
    var screen = try vaxis.Screen.init(gpa, .{ .rows = 8, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 8, .screen = &screen };
    try tui.drawCommandMenu(&app, win, arena, 7, 80);
    try std.testing.expectEqualStrings("/", win.readCell(2, 5).?.char.grapheme);
    try std.testing.expectEqualDeep(Palette.command_selected_name, win.readCell(2, 5).?.style);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd dir14/", app.view.editor.text.items);
}

test "cd aliases cwd through command completion, directory selection and submission" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try temp_dir.Dir.initFromProcess(gpa, io, "cd-alias");
    defer tmp.deinit();
    var root = try Io.Dir.cwd().openDir(io, tmp.path, .{});
    defer root.close(io);
    try root.createDirPath(io, "project one/nested");
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr(tmp.path);
    app.view.editor.insertSlice("/cd");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cd ", app.view.editor.text.items);
    app.view.editor.insertSlice("pro");
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cd project one/", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } });
    try std.testing.expect(app.cwdMenuSelected());
    try std.testing.expect(!app.view.plan_mode);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cd project one/nested/", app.view.editor.text.items);
    try serveCwdCompletions(&app);
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"project one/nested/\"") != null);
    app.runCommand("/cd");
    try std.testing.expectEqualStrings("usage: /cd <path>", app.notice.items);
    app.runCommand("/cd\t..");
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"cwd\":\"..\"") != null);
}

test "skill invocation preserves namespaced names and arguments without capturing paths or builtins" {
    const invocation = commands.skillInvocation("/plugin:some-skill\tfirst line\nsecond line").?;
    try std.testing.expectEqualStrings("plugin:some-skill", invocation.name);
    try std.testing.expectEqualStrings("first line\nsecond line", invocation.arguments);
    for ([_][]const u8{ "/", "/tmp/file", "/../private", "/$variable", "/q", "/cd x", "/cwd x", "/help", "/plugin install demo@fixture-market", " /some-skill" }) |text| {
        try std.testing.expect(commands.skillInvocation(text) == null);
    }
}

test "slash skills send structured invocations as input or steering and the verbatim escape remains" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_]proto.SessionState{ .idle, .running }) |state| {
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .state = state, .editor = Editor.init(gpa) } };
        defer app.deinit();
        app.view.editor.insertSlice("/some-skill check this change");
        try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const sent = try proto.decode(proto.ClientMsg, arena.allocator(), output.written());
        try std.testing.expectEqualStrings("/some-skill check this change", sent.input.text);
        try std.testing.expectEqualStrings("some-skill", sent.input.skill.?.name);
        try std.testing.expectEqualStrings("check this change", sent.input.skill.?.arguments);
        try std.testing.expectEqual(@as(u64, 42), sent.input.sid);
        if (state == .running) {
            try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);
            try std.testing.expectEqualStrings("/some-skill check this change", app.view.queued.items[0].text);
        } else {
            try std.testing.expectEqual(block.BlockKind.user_msg, app.view.blocks.items[0].kind);
        }
        try std.testing.expectEqualStrings("/some-skill check this change", app.view.editor.history.items[0]);
        const expanded = "Skill: some-skill\nSource: /skills/some-skill/SKILL.md\n\nReal instructions";
        const durable = block.Block{
            .id = 3,
            .session_id = 42,
            .turn_id = 7,
            .seq = 1,
            .ts = 0,
            .body = if (state == .running)
                .{ .steer = .{ .text = expanded, .display_text = sent.input.text } }
            else
                .{ .user_msg = .{ .text = expanded, .display_text = sent.input.text } },
        };
        app.applyBlock(durable);
        var replayed = (try allocDurableRenderBlock(gpa, durable)).?;
        defer replayed.deinit(gpa);
        try std.testing.expectEqualStrings(sent.input.text, replayed.text);
        try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
        try std.testing.expectEqualStrings(sent.input.text, app.view.blocks.items[0].text);
        try std.testing.expect(!app.view.blocks.items[0].pending_echo);
        const before_escape = output.written().len;
        app.submitInput(" /some-skill leave this literal");
        const escaped = try proto.decode(proto.ClientMsg, arena.allocator(), output.written()[before_escape..]);
        try std.testing.expectEqualStrings("/some-skill leave this literal", escaped.input.text);
        try std.testing.expect(escaped.input.skill == null);
        const before_builtin = output.written().len;
        app.submitInput("/help");
        try std.testing.expect(app.shortcut_help);
        try std.testing.expectEqual(before_builtin, output.written().len);
    }
}

test "plugin slash commands go to the installer rather than the model" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const cases = .{
        .{ "/plugin marketplace add miradorlabs/agent-plugins", @import("../core/plugin_command.zig").Action.marketplace_add, "miradorlabs/agent-plugins" },
        .{ "/plugin install mirador@miradorlabs", @import("../core/plugin_command.zig").Action.install, "mirador@miradorlabs" },
    };
    inline for (cases) |case| {
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
        defer app.deinit();
        app.view.editor.insertSlice(case[0]);
        try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const sent = try proto.decode(proto.ClientMsg, arena.allocator(), output.written());
        try std.testing.expect(sent == .plugin);
        try std.testing.expectEqual(case[1], sent.plugin.command.action);
        try std.testing.expectEqualStrings(case[2], sent.plugin.command.argument);
        try std.testing.expectEqual(@as(?u64, 42), sent.plugin.sid);
        try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
    }
}

test "plugin skill completion owns catalog data, navigates names and preserves arguments" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setCwdStr("/remote/repo");
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_skills = .{
        .sid = 42,
        .cwd = "/remote/repo",
        .skills = &.{
            .{ .name = "help", .description = "Must not shadow builtins" },
            .{ .name = "q", .description = "Must not shadow aliases" },
            .{ .name = "mirador:council", .description = "Consult\nthe council" },
            .{ .name = "mirador:submit-pr", .description = "Submit a PR" },
        },
    } }));
    try std.testing.expect(!app.refresh_requested);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    app.view.editor.insertSlice("/mi");
    const matches = try commandSuggestions(&app, arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("Consult the council", matches[0].description);
    try handleKey(&app, .{ .codepoint = vaxis.Key.down });
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/mirador:submit-pr ", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    app.view.editor.insertSlice("fix the parser");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    const sent = try proto.decode(proto.ClientMsg, arena.allocator(), output.written());
    try std.testing.expectEqualStrings("mirador:submit-pr", sent.input.skill.?.name);
    try std.testing.expectEqualStrings("fix the parser", sent.input.skill.?.arguments);

    app.view.editor.insertSlice("/mirador:cou");
    const before = output.written().len;
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("/mirador:council ", app.view.editor.text.items);
    try std.testing.expectEqual(before, output.written().len);
    app.view.editor.clear();
    app.view.editor.insertSlice("/he");
    const help = try commandSuggestions(&app, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), help.len);
    try std.testing.expectEqualStrings("/help", help[0].label);

    app.view.editor.clear();
    app.view.editor.insertSlice("/mirador:");
    app.setCwdStr("/other");
    try std.testing.expectEqual(@as(usize, 0), (try commandSuggestions(&app, arena.allocator())).len);
    app.setCwdStr("/remote/repo");
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_skills = .{ .sid = 99, .cwd = "/remote/repo", .skills = &.{} } }));
    try std.testing.expectEqual(@as(usize, 2), (try commandSuggestions(&app, arena.allocator())).len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_skills = .{ .sid = 42, .cwd = "/remote/repo", .skills = &.{} } }));
    try std.testing.expectEqual(@as(usize, 0), (try commandSuggestions(&app, arena.allocator())).len);
}

test "runtime command is local control even while a guest is running" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .state = .running, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "12h", "off", "default", "" }) |value| {
        const start = output.written().len;
        const command = try std.fmt.allocPrint(arena.allocator(), "/runtime {s}", .{value});
        app.submitInput(command);
        const sent = try proto.decode(proto.ClientMsg, arena.allocator(), output.written()[start..]);
        try std.testing.expectEqual(@as(u64, 42), sent.session_runtime.sid);
        if (value.len == 0) try std.testing.expect(sent.session_runtime.value == null) else try std.testing.expectEqualStrings(value, sent.session_runtime.value.?);
    }
    const before = output.written().len;
    app.submitInput("/runtime -5h");
    try std.testing.expectEqual(before, output.written().len);
    try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
    app.view.editor.insertSlice("/runtime o");
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/runtime off", app.view.editor.text.items);
}

test "hover timestamps overlay the right of the composer for all transcript output" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &env, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var conn: attach.Conn = undefined;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const timestamp: i64 = 1792744496000;
    const message: block.Block = .{
        .id = 1,
        .session_id = 1,
        .turn_id = 1,
        .seq = 1,
        .ts = timestamp,
        .body = .{ .assistant_msg = .{ .text = "This saved message wraps onto several rows so hovering its continuation should show the same timestamp as hovering its first line. Here is some more text." } },
    };
    app.applyBlock(message);
    var replayed = (try allocDurableRenderBlock(gpa, message)).?;
    defer replayed.deinit(gpa);
    try std.testing.expectEqual(@as(?i64, timestamp), replayed.timestamp_ms);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var verdicts = TransportVerdicts{};
    var timestamp_buf: [80]u8 = undefined;
    const expected = @import("daybreak.zig").formatLocalTimestamp(&timestamp_buf, timestamp).?;
    // Repeated draws exercise the cached layout as well as initial layout.
    for ([_]i16{ 1, 2, 3 }) |row| {
        try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = .{
            .row = row,
            .col = 10,
            .button = .none,
            .mods = .{},
            .type = .motion,
        } }, &verdicts);
        try draw(&app, &vx, frame.allocator());
        try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);
        try std.testing.expect(timestampColumn(vx.window(), @intCast(row), expected) == null);
    }
    for ([_]tui.Event{
        .{ .mouse = .{ .row = 23, .col = 10, .button = .none, .mods = .{}, .type = .motion } },
        .mouse_leave,
        .focus_out,
    }) |event| {
        try dispatchEvent(&app, &vx, undefined, gpa, event, &verdicts);
        try draw(&app, &vx, frame.allocator());
        try std.testing.expect(timestampColumn(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected) == null);
        const gap: u16 = @intCast(app.tabBarRows() + app.view.last_view_h);
        for (0..80) |col| {
            const cell = vx.window().readCell(@intCast(col), gap).?;
            try std.testing.expect(cell.char.grapheme.len == 0 or std.mem.eql(u8, cell.char.grapheme, " "));
        }
    }
    app.view.show_tool_transcript = true;
    for ([_]block.BlockKind{ .user_msg, .reasoning, .tool_call, .tool_result, .system_note, .steer, .compaction }) |kind| {
        for (app.view.blocks.items) |*rb| rb.deinit(gpa);
        app.view.blocks.clearRetainingCapacity();
        app.view.layout_epoch +%= 1;
        app.pushDurableBlock(message, kind, if (kind == .tool_call) "{\"command\":\"echo hello\"}" else "first line\nsecond line", if (kind == .tool_call) "bash" else "", .ok);
        try draw(&app, &vx, frame.allocator());
        const lines = try tui.layoutLines(frame.allocator(), &app, 80);
        var first: ?usize = null;
        for (lines.items, 0..) |line, i| {
            if (line.timestamp_ms == null) continue;
            if (first == null) first = i;
            try std.testing.expectEqual(@as(?i64, timestamp), line.timestamp_ms);
            try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = .{
                .row = @intCast(app.tabBarRows() + i),
                .col = 10,
                .button = .none,
                .mods = .{},
                .type = .motion,
            } }, &verdicts);
            try draw(&app, &vx, frame.allocator());
            try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);
        }
        try std.testing.expect(first != null);
    }
    for (app.view.blocks.items) |*rb| rb.deinit(gpa);
    app.view.blocks.clearRetainingCapacity();
    app.view.layout_epoch +%= 1;
    app.pushDurableBlock(message, .assistant_msg, repeat("output row\n", 40), "", .ok);
    try draw(&app, &vx, frame.allocator());
    app.view.scroll_up = 3;
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = .{
        .row = 3,
        .col = 10,
        .button = .none,
        .mods = .{},
        .type = .motion,
    } }, &verdicts);
    try draw(&app, &vx, frame.allocator());
    try std.testing.expect(app.view.last_first_visible > 0);
    try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);

    for (app.view.blocks.items) |*rb| rb.deinit(gpa);
    app.view.blocks.clearRetainingCapacity();
    app.view.layout_epoch +%= 1;
    app.view.scroll_up = 0;
    app.view.state = .running;
    app.pushDurableBlock(message, .user_msg, "pinned request", "", .ok);
    try app.view.delta.appendSlice(gpa, repeat("live output\n", 40));
    try draw(&app, &vx, frame.allocator());
    try std.testing.expect(app.view.last_pinned_rows > 0);
    try dispatchEvent(&app, &vx, undefined, gpa, .{ .mouse = .{
        .row = 2,
        .col = 10,
        .button = .none,
        .mods = .{},
        .type = .motion,
    } }, &verdicts);
    try draw(&app, &vx, frame.allocator());
    try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);
    try std.testing.expect(timestampColumn(vx.window(), 1, expected) == null);
    app.view.editor.insertSlice("/");
    try draw(&app, &vx, frame.allocator());
    try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);

    // Long tool output gets the full terminal width and never competes with the badge.
    app.view.editor.clear();
    app.view.delta.clearRetainingCapacity();
    app.view.state = .idle;
    for (app.view.blocks.items) |*rb| rb.deinit(gpa);
    app.view.blocks.clearRetainingCapacity();
    app.view.layout_epoch +%= 1;
    app.pushDurableBlock(message, .tool_result, repeat("x", 120), "", .ok);
    app.hover_mouse = .{ .row = 1, .col = 10, .button = .none, .mods = .{}, .type = .motion };
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqualStrings("x", vx.window().readCell(79, 1).?.char.grapheme);
    try expectTimestampBadge(vx.window(), @intCast(app.tabBarRows() + app.view.last_view_h + 2), expected);

    // The overlay stays on the first input row as a long draft grows the composer.
    app.view.editor.insertSlice(repeat("draft text ", 30));
    try draw(&app, &vx, frame.allocator());
    const input_row: u16 = @intCast(app.tabBarRows() + app.view.last_view_h + 2);
    try expectTimestampBadge(vx.window(), input_row, expected);
    try std.testing.expect(input_row < 21);
    try std.testing.expectEqualStrings(repeat("draft text ", 30), app.view.editor.text.items);
    try dispatchEvent(&app, &vx, undefined, gpa, .mouse_leave, &verdicts);
    try draw(&app, &vx, frame.allocator());
    try std.testing.expect(timestampColumn(vx.window(), input_row, expected) == null);
    try std.testing.expectEqualStrings(repeat("draft text ", 30), app.view.editor.text.items);

    // An occupied destination is cleared, including its old hyperlink and padding.
    for ([_]u16{ 20, 80 }) |width| {
        try vx.resize(gpa, &output.writer, .{ .rows = 24, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        vx.window().fill(.{ .char = .{ .grapheme = "X" }, .link = .{ .uri = "https://example.com" }, .style = .{ .reverse = true } });
        try tui.drawTimestampOverlay(vx.window(), frame.allocator(), 19, timestamp);
        const label = if (width == 20) expected[11..] else expected;
        try expectTimestampBadge(vx.window(), 19, label);
        try std.testing.expectEqualStrings("X", vx.window().readCell(width - @as(u16, @intCast(label.len)) - 3, 19).?.char.grapheme);
    }
}

fn expectTimestampBadge(win: vaxis.Window, row: u16, expected: []const u8) !void {
    const width: u16 = @intCast(expected.len + 2);
    try std.testing.expectEqual(@as(?u16, win.width - width + 1), timestampColumn(win, row, expected));
    for (win.width - width..win.width) |col| {
        const cell = win.readCell(@intCast(col), row).?;
        try std.testing.expect(cell.style.dim);
        try std.testing.expectEqual(Palette.timestamp.bg, cell.style.bg);
        try std.testing.expectEqualStrings("", cell.link.uri);
        if (col == win.width - width or col == win.width - 1)
            try std.testing.expectEqualStrings(" ", cell.char.grapheme);
    }
}

fn timestampColumn(win: vaxis.Window, row: u16, timestamp: []const u8) ?u16 {
    outer: for (0..win.width) |col| {
        for (timestamp, 0..) |char, i| {
            if (col + i >= win.width) continue :outer;
            const cell = win.readCell(@intCast(col + i), row) orelse continue :outer;
            if (!std.mem.eql(u8, cell.char.grapheme, &.{char})) continue :outer;
        }
        return @intCast(col);
    }
    return null;
}

test "folded tool summaries retain completion time and live rows use phase start" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const call: block.Block = .{ .id = 1, .session_id = 1, .turn_id = 1, .seq = 1, .ts = 1000, .body = .{ .tool_call = .{ .call_id = "one", .name = "bash", .args_json = "{\"command\":\"echo hello\"}" } } };
    const result: block.Block = .{ .id = 2, .session_id = 1, .turn_id = 1, .seq = 2, .ts = 2000, .body = .{ .tool_result = .{ .call_id = "one", .status = .ok, .inline_body = "hello", .full_body_ref = null } } };
    app.applyBlock(call);
    app.applyBlock(result);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    for (0..2) |_| {
        const lines = try tui.layoutLines(frame.allocator(), &app, 80);
        try std.testing.expectEqual(@as(usize, 1), lines.items.len);
        try std.testing.expectEqualStrings("Ran 1 command", lines.items[0].text2);
        try std.testing.expectEqual(@as(?i64, 2000), lines.items[0].timestamp_ms);
    }
    app.view.state = .running;
    app.view.turn_started_ms = 3000;
    app.view.phase_started_ms = 4000;
    var lines = try tui.layoutLines(frame.allocator(), &app, 80);
    try std.testing.expectEqual(@as(?i64, 4000), lines.items[lines.items.len - 1].timestamp_ms);
    try app.view.delta.appendSlice(gpa, "streaming reply");
    lines = try tui.layoutLines(frame.allocator(), &app, 80);
    try std.testing.expectEqual(@as(?i64, 4000), lines.items[lines.items.len - 1].timestamp_ms);
    app.pushBlock(.system_note, "client status", "", .ok);
    try std.testing.expect(app.view.blocks.items[app.view.blocks.items.len - 1].timestamp_ms != null);
}

// External completion peer for navigation tests; the client sees only protocol replies.
fn serveCwdCompletions(app: *App) !void {
    const typed = commands.cwdArgument(&app.view.editor) orelse return;
    var output: Io.Writer.Allocating = .init(app.gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = app.gpa;
    conn.writer = &output.writer;
    const original = app.conn;
    app.conn = &conn;
    defer app.conn = original;
    app.requestCwdCompletion();
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const candidates = try @import("../core/path_complete.zig").directories(arena.allocator(), app.io, app.view.cwd.items, null, typed);
    const matches = try arena.allocator().alloc([]const u8, candidates.len);
    for (candidates, matches) |candidate, *arg| arg.* = candidate.arg;
    app.handleDaemonLine(try proto.encode(app.gpa, proto.DaemonMsg{ .session_cwd_completions = .{
        .sid = app.view.sid,
        .cwd = app.view.cwd.items,
        .typed = typed,
        .request_id = app.cwd_completion_request,
        .matches = matches,
    } }));
}

test "cwd completion uses daemon replies and rejects stale paths and sessions" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) }, .remote_transport = true };
    defer app.deinit();
    app.setCwdStr("/only-on-daemon");
    app.view.editor.insertSlice("/cwd ~/pro");
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/cwd ~/pro", app.view.editor.text.items);
    try std.testing.expect(app.cwd_completion_waiting_key != null);
    const request_id = app.cwd_completion_request;
    const sent_len = output.written().len;
    app.requestCwdCompletion();
    try std.testing.expectEqual(sent_len, output.written().len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "session_complete_cwd") != null);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_cwd_completions = .{
        .sid = 42,
        .cwd = "/only-on-daemon",
        .typed = "~/pro",
        .request_id = request_id,
        .matches = &.{"~/project-on-server/"},
    } }));
    try std.testing.expectEqualStrings("/cwd ~/project-on-server/", app.view.editor.text.items);
    app.view.editor.clear();
    app.view.editor.insertSlice("/cd /old");
    try handleKey(&app, .{ .codepoint = vaxis.Key.tab });
    const old_id = app.cwd_completion_request;
    try handleKey(&app, .{ .codepoint = 'x', .text = "x" });
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_cwd_completions = .{
        .sid = 42,
        .cwd = "/only-on-daemon",
        .typed = "/old",
        .request_id = old_id,
        .matches = &.{"/old-wrong/"},
    } }));
    try std.testing.expectEqualStrings("/cd /oldx", app.view.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), app.cwdCompletionMatches().len);
    app.requestCwdCompletion();
    for ([_]u64{ 43, 42 }) |sid| {
        app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .session_cwd_completions = .{
            .sid = sid,
            .cwd = if (sid == 42) "/different-cwd" else "/only-on-daemon",
            .typed = "/oldx",
            .request_id = app.cwd_completion_request,
            .matches = &.{"/wrong/"},
        } }));
        try std.testing.expectEqual(@as(usize, 0), app.cwdCompletionMatches().len);
    }
}

test "transcript expansion stays per session after tab cache eviction" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    try handleKey(&app, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    try app.focusSession(2, true);
    try std.testing.expect(!app.view.show_tool_transcript);
    try app.focusSession(1, true);
    try std.testing.expect(app.view.show_tool_transcript);

    for (3..App.max_saved_views + 5) |sid| try app.focusSession(sid, true);
    try std.testing.expect(app.saved_views.get(1) == null);
    try std.testing.expect(app.saved_views.get(2) == null);
    try app.focusSession(1, true);
    try std.testing.expect(app.view.show_tool_transcript);
    try app.focusSession(2, true);
    try std.testing.expect(!app.view.show_tool_transcript);

    try app.focusSession(1, true);
    try handleKey(&app, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
    for (3..App.max_saved_views + 5) |sid| try app.focusSession(sid, true);
    try std.testing.expect(app.saved_views.get(1) == null);
    try app.focusSession(1, true);
    try std.testing.expect(!app.view.show_tool_transcript);
    try std.testing.expect(!app.expanded_transcripts.contains(1));
}

test "remote reconnects survive prolonged outages with bounded backoff" {
    var remote = tui.ReconnectSchedule{ .remote = true };
    try std.testing.expectEqual(@as(?u32, 0), remote.nextDelayMs());
    for (0..1000) |_| {
        const delay = remote.nextDelayMs() orelse return error.StoppedRetrying;
        try std.testing.expect(delay > 0 and delay <= 10_000);
    }
    remote.attempts = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(?u32, 10_000), remote.nextDelayMs());
    try std.testing.expectEqual(@as(?u32, 10_000), remote.nextDelayMs());
    var local = tui.ReconnectSchedule{ .remote = false };
    for (0..3) |_| try std.testing.expect(local.nextDelayMs() != null);
    try std.testing.expectEqual(@as(?u32, null), local.nextDelayMs());
}

test "offline Enter preserves the draft and quit still works" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .reconnecting = true, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    for ([_][]const u8{ "a draft to send later", "/runtime 0", "/some-skill work" }) |draft| {
        app.view.editor.clear();
        app.view.editor.insertSlice(draft);
        try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expectEqualStrings(draft, app.view.editor.text.items);
        try std.testing.expectEqual(@as(usize, 0), output.written().len);
        try std.testing.expect(!app.should_quit);
    }
    app.view.editor.clear();
    app.view.editor.insertSlice("/quit");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.should_quit);
}

test "queued steering cards survive replay and reconcile each repeated delivery once" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .running,
        .last_seq = 10,
    } };
    defer app.deinit();
    app.pushQueuedEcho("also check the docs", "", 0, 1, false);
    app.pushQueuedEcho("also check the docs", "", 0, 2, false);
    app.acknowledgeInput(1);
    app.acknowledgeInput(2);

    // A tab switch/reconnect snapshot can contain an older identical message.
    // It must neither consume the new queue entries nor discard them.
    const old = block.Block{
        .id = 5,
        .session_id = 7,
        .turn_id = 1,
        .seq = 5,
        .ts = 100,
        .body = .{ .steer = .{ .text = "also check the docs" } },
    };
    try app.view.history_backfill.append(gpa, (try allocDurableRenderBlock(gpa, old)).?);
    app.finishReplacementHistoryPage(5, 10, false, false, 0);
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expect(!app.view.blocks.items[0].pending_echo);
    try std.testing.expectEqual(@as(usize, 2), app.view.queued.items.len);

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    for ([_]bool{ false, true }) |guest| {
        // Exercise both guest and native layouts, folded and expanded.
        app.setModelStr(if (guest) "codex/gpt-5" else "openrouter/test/model");
        for ([_]bool{ false, true }) |expanded| {
            app.view.show_tool_transcript = expanded;
            app.view.layout_epoch +%= 1;
            const lines = try layoutLines(frame.allocator(), &app, 80);
            var cards: usize = 0;
            for (lines.items) |line| {
                if (std.mem.eql(u8, line.text, " ↪ ")) {
                    cards += 1;
                    try std.testing.expect(line.fill_style != null);
                    try std.testing.expectEqualStrings("also check the docs", line.text2);
                }
            }
            // The older delivery plus the two live queued inputs.
            try std.testing.expectEqual(@as(usize, 3), cards);
            const queued_lines = try layout_mod.layoutQueuedLines(frame.allocator(), app.view.queued.items, 80, 6);
            try std.testing.expectEqualStrings("   2 queued", queued_lines.items[0].text);
        }
    }

    // One delivery was persisted while the view was away: one queued copy
    // remains. Historical repeats are still not mistaken for new delivery.
    try app.view.history_backfill.append(gpa, (try allocDurableRenderBlock(gpa, old)).?);
    var delivered = old;
    delivered.id = 11;
    delivered.seq = 11;
    delivered.turn_id = 2;
    try app.view.history_backfill.append(gpa, (try allocDurableRenderBlock(gpa, delivered)).?);
    app.finishReplacementHistoryPage(5, 11, false, false, 0);
    try std.testing.expectEqual(@as(usize, 2), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);

    // Intervening output must precede the second delivered input, as on replay.
    app.applyBlock(.{ .id = 12, .session_id = 7, .turn_id = 2, .seq = 12, .ts = 200, .body = .{ .reasoning = .{ .text = "Checking the docs now.", .commentary = true } } });
    delivered.id = 13;
    delivered.seq = 13;
    app.applyBlock(delivered);
    try std.testing.expectEqual(@as(usize, 0), app.view.queued.items.len);
    try std.testing.expectEqual(@as(usize, 4), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 12), app.view.blocks.items[2].seq);
    try std.testing.expectEqual(@as(u64, 13), app.view.blocks.items[3].seq);
    for (app.view.blocks.items) |entry| try std.testing.expect(!entry.pending_echo);
    const lines = try layoutLines(frame.allocator(), &app, 80);
    var cards: usize = 0;
    for (lines.items) |line| {
        if (std.mem.eql(u8, line.text, " ↪ ")) cards += 1;
        try std.testing.expect(!std.mem.eql(u8, line.text, "   Queued"));
    }
    try std.testing.expectEqual(@as(usize, 3), cards);
}

test "pending input does not freeze active tool layout and survives history trimming" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .running,
    } };
    defer app.deinit();
    app.applyBlock(.{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 0, .body = .{ .tool_call = .{ .call_id = "call", .name = "bash", .args_json = "{}" } } });
    app.pushInputEcho(.steer, "remember this", 1, null);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    _ = try layoutLines(frame.allocator(), &app, 80);
    try std.testing.expectEqual(@as(usize, 0), app.view.layout_cache.covered);
    for (2..history_window_blocks + 10) |seq| {
        app.applyBlock(.{ .id = seq, .session_id = 7, .turn_id = 1, .seq = seq, .ts = 0, .body = .{ .system_note = .{ .text = "progress" } } });
    }
    var pending: usize = 0;
    for (app.view.blocks.items) |entry| {
        if (entry.pending_echo) {
            pending += 1;
            try std.testing.expectEqualStrings("remember this", entry.text);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), pending);
}

fn lastSubRequest(arena: std.mem.Allocator, written: []const u8) !?@FieldType(proto.ClientMsg, "sub") {
    var found: ?@FieldType(proto.ClientMsg, "sub") = null;
    var requests = std.mem.splitScalar(u8, written, '\n');
    while (requests.next()) |line| {
        if (line.len == 0) continue;
        const request = try proto.decode(proto.ClientMsg, arena, line);
        if (request == .sub) found = request.sub;
    }
    return found;
}

fn cachedTabApp(gpa: std.mem.Allocator, io: Io, conn: *attach.Conn) !App {
    var app = App{ .gpa = gpa, .io = io, .conn = conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "first", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 2, .title = "second", .model = "m", .status = "idle", .created_at = 2, .running = false },
    });
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{ .id = 1, .session_id = 1, .seq = 1, .turn_id = 1, .ts = 1, .body = .{ .user_msg = .{ .text = "fix the parser" } } } } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{ .id = 2, .session_id = 1, .seq = 2, .turn_id = 1, .ts = 2, .body = .{ .assistant_msg = .{ .text = "Fixed." } } } } }));
    try app.view.appendRecap(gpa, 2, "You fixed the parser.", true);
    return app;
}

test "an editor-only render leaves the same grid and cursor as a full frame" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &env, .{});
    defer vx.deinit(gpa, &output.writer);
    try vx.enterAltScreen(&output.writer);
    try vx.resize(gpa, &output.writer, .{ .rows = 12, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = try cachedTabApp(gpa, threaded.io(), &conn);
    defer app.deinit();
    const drawing = @import("draw.zig");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "", "first\nsecond" }) |draft| {
        app.view.editor.clear();
        app.view.editor.insertSlice(draft);
        try draw(&app, &vx, arena.allocator());
        try vx.render(&output.writer);
        const rows = drawing.editRows(&app, &vx);
        try std.testing.expect(rows != 0);
        _ = arena.reset(.free_all);
        for ([_][]const u8{ "é", "界", "?", "" }) |edit| {
            if (edit.len == 0) app.view.editor.deleteBefore() else app.view.editor.insertSlice(edit);
            output.clearRetainingCapacity();
            try std.testing.expect(try drawing.renderEdit(&app, &vx, &output.writer, rows));
            try std.testing.expect(output.written().len > 0);
            output.clearRetainingCapacity();
            try draw(&app, &vx, arena.allocator());
            try vx.render(&output.writer);
            try std.testing.expectEqualStrings("", output.written());
        }
        app.view.editor.insertNewline();
        try std.testing.expect(!try drawing.renderEdit(&app, &vx, &output.writer, rows));
    }
    app.view.editor.clear();
    app.view.editor.insertSlice("/mo");
    try std.testing.expectEqual(0, drawing.editRows(&app, &vx));
    app.view.editor.clear();
    app.otel_header_prompt = true;
    try std.testing.expectEqual(0, drawing.editRows(&app, &vx));
    app.otel_header_prompt = false;
    vx.queueRefresh();
    try std.testing.expectEqual(0, drawing.editRows(&app, &vx));
}

fn recapBlocks(app: *const App) usize {
    var count: usize = 0;
    for (app.view.blocks.items) |rb| {
        if (rb.kind == .system_note and std.mem.eql(u8, rb.label, "Recap")) count += 1;
    }
    return count;
}

test "/move places the tab before the one at pos, after it with l, or last with -1" {
    // Jesper's spec: on B in A B C D E, /move 4 gives A C B D E (D shifts
    // right), /move 4 l gives A C D B E (D stays left of B).
    const order = [_]u64{ 'A', 'B', 'C', 'D', 'E' };
    try std.testing.expectEqual(@as(?u64, 'D'), try tui.tabMoveBefore(&order, 'B', 4, .right));
    try std.testing.expectEqual(@as(usize, 3), tui.tabPositionAfterMove(&order, 'B', 'D'));
    try std.testing.expectEqual(@as(?u64, 'E'), try tui.tabMoveBefore(&order, 'B', 4, .left));
    try std.testing.expectEqual(@as(usize, 4), tui.tabPositionAfterMove(&order, 'B', 'E'));
    try std.testing.expectEqual(@as(?u64, null), try tui.tabMoveBefore(&order, 'B', 5, .left));
    try std.testing.expectEqual(@as(?u64, null), try tui.tabMoveBefore(&order, 'B', -1, .right));
    try std.testing.expectEqual(@as(?u64, null), try tui.tabMoveBefore(&order, 'B', -1, .left));
    try std.testing.expectEqual(@as(usize, 5), tui.tabPositionAfterMove(&order, 'B', null));
    // Leftwards: on D, /move 2 → A D B C E.
    try std.testing.expectEqual(@as(?u64, 'B'), try tui.tabMoveBefore(&order, 'D', 2, .right));
    try std.testing.expectEqual(@as(usize, 2), tui.tabPositionAfterMove(&order, 'D', 'B'));
    // Onto itself: stays put.
    try std.testing.expectEqual(@as(?u64, 'C'), try tui.tabMoveBefore(&order, 'B', 2, .right));
    try std.testing.expectEqual(@as(?u64, null), try tui.tabMoveBefore(&order, 'E', 5, .right));
    try std.testing.expectEqual(@as(usize, 2), tui.tabPositionAfterMove(&order, 'B', 'C'));
    try std.testing.expectError(error.NoTab, tui.tabMoveBefore(&order, 'B', 0, .right));
    try std.testing.expectError(error.NoTab, tui.tabMoveBefore(&order, 'B', 6, .right));
    try std.testing.expectError(error.NoTab, tui.tabMoveBefore(&order, 'B', -2, .right));
}

test "the tab strip, Alt+N and /move follow tab_order, with unmoved tabs last by age" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.replaceSessionSummaries(&.{
        .{ .sid = 1, .title = "one", .model = "m", .status = "idle", .created_at = 10, .tab_order = 2, .running = false },
        .{ .sid = 2, .title = "two", .model = "m", .status = "idle", .created_at = 20, .tab_order = 1, .running = false },
        .{ .sid = 3, .title = "three", .model = "m", .status = "idle", .created_at = 5, .running = false },
        .{ .sid = 4, .title = "four", .model = "m", .status = "idle", .created_at = 1, .running = false },
    });
    const order = try tui.rootTabOrder(gpa, app.sessions.items);
    defer gpa.free(order);
    try std.testing.expectEqualSlices(u64, &.{ 2, 1, 4, 3 }, order);
    try std.testing.expectEqual(@as(?u64, 4), tui.rootTabSidAtIndex(&app, app.root_tabs.items, 3));
    try std.testing.expectEqual(@as(?u64, 4), tui.nextRootTabSid(&app, 1, 1));

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const bar = try layoutTabBar(frame.allocator(), &app, 200);
    try std.testing.expectEqual(@as(u64, 2), bar.items[0].sid);
    try std.testing.expectEqual(@as(u64, 3), bar.items[3].sid);

    app.runCommand("/move 4");
    var requests = std.mem.splitScalar(u8, output.written(), '\n');
    var moved = false;
    while (requests.next()) |line| {
        if (line.len == 0) continue;
        const request = try proto.decode(proto.ClientMsg, frame.allocator(), line);
        if (request != .session_move) continue;
        try std.testing.expectEqual(@as(u64, 1), request.session_move.sid);
        try std.testing.expectEqual(@as(?u64, 3), request.session_move.before_sid);
        moved = true;
    }
    try std.testing.expect(moved);
    try std.testing.expectEqualStrings("moved to tab 3", app.notice.items);

    output.clearRetainingCapacity();
    app.runCommand("/move 9");
    try std.testing.expectEqualStrings("no tab 9", app.notice.items);
    app.runCommand("/move 2 x");
    try std.testing.expectEqualStrings("usage: /move <pos|-1> [r|l]", app.notice.items);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);

    app.runCommand("/group");
    const group = try proto.decode(proto.ClientMsg, frame.allocator(), std.mem.trimEnd(u8, output.written(), "\n"));
    try std.testing.expect(group == .session_group);
    try std.testing.expectEqualStrings("tabs grouped by project", app.notice.items);
}

test "returning to an idle cached tab keeps its layout and appends only what it missed" {
    // Case: Jesper flipped between tabs and saw the recap, and possibly the
    // whole window, drawn again each time: parking dropped the layout and
    // the return reloaded the newest window over identical blocks.
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = try cachedTabApp(gpa, threaded.io(), &conn);
    defer app.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    _ = try layoutLines(frame.allocator(), &app, 80);
    const covered = app.view.layout_cache.covered;
    const epoch = app.view.layout_epoch;
    try std.testing.expect(covered > 0);

    try app.switchSession(2, false);
    // A late session-scoped reply seeds the parked editor.
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .input_history_result = .{
        .sid = 1,
        .entries = &.{.{ .sid = 1, .seq = 1, .ts = 1, .text = "fix the parser" }},
    } }));
    const before = output.written().len;
    try app.switchSession(1, false);
    try std.testing.expectEqual(covered, app.view.layout_cache.covered);
    try std.testing.expectEqual(epoch, app.view.layout_epoch);
    const sub = (try lastSubRequest(frame.allocator(), output.written()[before..])).?;
    try std.testing.expectEqual(@as(u64, 3), sub.from_seq);
    try std.testing.expectEqual(@as(u32, 0), sub.tail_limit);
    try std.testing.expectEqual(0, sub.prompt_history_limit);
    try std.testing.expectEqual(tui.initial_replay_blocks, sub.replay_limit);

    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{ .id = 3, .session_id = 1, .seq = 3, .turn_id = 2, .ts = 3, .body = .{ .user_msg = .{ .text = "now the lexer" } } } } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{ .sid = 1, .oldest_seq = 3, .newest_seq = 3, .has_older = false, .has_newer = false, .forward = true } }));
    try std.testing.expect(!app.view.history_loading);
    try std.testing.expect(!app.view.history_catch_up);
    try std.testing.expectEqual(epoch, app.view.layout_epoch);
    try std.testing.expectEqual(@as(u64, 3), app.view.last_seq);
    try std.testing.expectEqual(@as(usize, 1), recapBlocks(&app));
    try std.testing.expectEqualStrings("now the lexer", app.view.blocks.items[app.view.blocks.items.len - 1].text);
    _ = try layoutLines(frame.allocator(), &app, 80);
    try std.testing.expect(app.view.layout_cache.covered >= covered);
    app.view.editor.histUp();
    try std.testing.expectEqualStrings("now the lexer", app.view.editor.text.items);
    app.view.editor.histUp();
    try std.testing.expectEqualStrings("fix the parser", app.view.editor.text.items);
}

test "a cached tab that missed more than a page reloads the newest window" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = try cachedTabApp(gpa, threaded.io(), &conn);
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try app.switchSession(2, false);
    try app.switchSession(1, false);
    // Local transcript entries alone do not prove history was loaded.
    const catch_up = (try lastSubRequest(arena.allocator(), output.written())).?;
    try std.testing.expectEqual(Editor.max_history_entries, catch_up.prompt_history_limit);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .input_history_result = .{ .sid = 1, .entries = &.{} } }));
    const before = output.written().len;
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{ .sid = 1, .oldest_seq = 3, .newest_seq = 98, .has_older = false, .has_newer = true, .forward = true } }));
    try std.testing.expect(app.view.history_tail_reload);
    try std.testing.expect(app.view.history_loading);
    try std.testing.expect(!app.view.history_catch_up);
    const sub = (try lastSubRequest(arena.allocator(), output.written()[before..])).?;
    try std.testing.expectEqual(Editor.max_history_entries, sub.prompt_history_limit);
    try std.testing.expectEqual(tui.initial_replay_blocks, sub.tail_limit);
    try std.testing.expectEqual(@as(u32, 0), sub.replay_limit);

    app.view.state = .running;
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{
        .id = 150,
        .session_id = 1,
        .turn_id = 2,
        .seq = 150,
        .ts = 150,
        .body = .{ .steer = .{ .text = "a later follow-up" } },
    } } }));
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .replay_done = .{
        .sid = 1,
        .oldest_seq = 150,
        .newest_seq = 150,
        .has_older = true,
        .turn_prompt = .{ .id = 3, .session_id = 1, .turn_id = 2, .seq = 3, .ts = 3, .body = .{ .user_msg = .{ .text = "expanded", .display_text = "original request" } } },
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expectEqual(@as(u64, 150), app.view.oldest_seq);
    const rows = try app.view.outsidePromptLines(gpa, 80);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("original request", rows[1].text2);
    try std.testing.expectEqual(@as(?i64, 3), rows[1].timestamp_ms);

    app.applyBlock(.{ .id = 151, .session_id = 1, .turn_id = 3, .seq = 151, .ts = 151, .body = .{ .system_note = .{ .text = "new turn" } } });
    try std.testing.expectEqual(@as(usize, 0), (try app.view.outsidePromptLines(gpa, 80)).len);
}

test "an image delivered while a tab is parked re-lays out that tab" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = try cachedTabApp(gpa, threaded.io(), &conn);
    defer app.deinit();
    app.kitty_graphics = true;
    const pasted = [_]block.MediaRef{.{ .hash = "img1", .mime = "image/png", .name = "clipboard.png", .byte_len = 100 }};
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{ .id = 3, .session_id = 1, .seq = 3, .turn_id = 2, .ts = 3, .body = .{ .user_msg = .{ .text = "look", .attachments = &pasted } } } } }));
    try std.testing.expectEqual(@as(usize, 1), app.blob_requests.items.len);
    try app.switchSession(2, false);
    const parked = app.saved_views.get(1).?.layout_epoch;
    app.blobArrived("img1", @embedFile("png_sample_rgba"));
    try std.testing.expect(app.saved_views.get(1).?.layout_epoch != parked);
}

test "remote reconnect snapshots only the focused tab and preserves pending inputs" {
    const gpa = std.testing.allocator;
    var conn: attach.Conn = undefined;
    var app = App{ .gpa = gpa, .io = std.testing.io, .conn = &conn, .view = .{
        .sid = 17,
        .editor = Editor.init(gpa),
    } };
    defer app.deinit();
    const first = tui.reconnectSubscription(&app.view);
    try std.testing.expectEqual(1, first.from_seq);
    try std.testing.expectEqual(tui.initial_replay_blocks, first.tail_limit);
    app.view.last_seq = 10;
    const warm = tui.reconnectSubscription(&app.view);
    try std.testing.expectEqual(0, warm.from_seq);
    try std.testing.expectEqual(tui.initial_replay_blocks, warm.tail_limit);
    app.view.scroll_up = 20;
    const reading = tui.reconnectSubscription(&app.view);
    try std.testing.expectEqual(11, reading.from_seq);
    try std.testing.expectEqual(0, reading.tail_limit);
    try std.testing.expectEqual(tui.initial_replay_blocks, reading.replay_limit);
    app.view.scroll_up = 0;
    app.pushInputEcho(.steer, "keep this pending", 1, null);
    const pending = tui.reconnectSubscription(&app.view);
    try std.testing.expectEqual(17, pending.sid);
    try std.testing.expectEqual(11, pending.from_seq);
    try std.testing.expectEqual(0, pending.tail_limit);
    try std.testing.expectEqual(tui.initial_replay_blocks, pending.replay_limit);
    app.view.sid = 18;
    try std.testing.expect(!std.meta.eql(pending, tui.reconnectSubscription(&app.view)));
}

test "returning to a tab with pending input replays missed deliveries and retains its cache" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 1,
        .editor = Editor.init(gpa),
        .state = .running,
        .last_seq = 10,
    } };
    defer app.deinit();
    app.pushInputEcho(.steer, "check the docs", 1, null);
    for (2..App.max_saved_views + 5) |sid| try app.focusSession(sid, true);
    try std.testing.expect(app.saved_views.contains(1));
    const before = output.written().len;
    try app.switchSession(1, true);
    var requests = std.mem.splitScalar(u8, output.written()[before..], '\n');
    var saw_replay = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (requests.next()) |line| {
        if (line.len == 0) continue;
        const request = try proto.decode(proto.ClientMsg, arena.allocator(), line);
        if (request == .sub) {
            try std.testing.expectEqual(@as(u64, 11), request.sub.from_seq);
            try std.testing.expectEqual(@as(u32, 0), request.sub.tail_limit);
            try std.testing.expectEqual(tui.initial_replay_blocks, request.sub.replay_limit);
            saw_replay = true;
        }
    }
    try std.testing.expect(saw_replay);
    try std.testing.expect(app.view.blocks.items[0].pending_echo);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 1, .b = .{
        .id = 11,
        .session_id = 1,
        .seq = 11,
        .turn_id = 2,
        .ts = 1,
        .body = .{ .steer = .{ .text = "check the docs" } },
    } } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expect(!app.view.blocks.items[0].pending_echo);
}

// Case: Jesper queued a message on his phone, switched tabs and came back: it
// was gone until the turn took it. The daemon's queue is what shows; Up in an
// empty composer takes the newest entry back to edit or drop.
test "the daemon's queue shows as Queued cards, and Up takes the newest back" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    const Queue = struct {
        fn set(a: *App, items: []const proto.QueuedInput) !void {
            a.handleDaemonLine(try proto.encode(a.gpa, proto.DaemonMsg{ .queued = .{ .sid = 7, .items = items } }));
        }
        fn ids(a: *App, buf: []u64) []u64 {
            var n: usize = 0;
            for (a.view.queued.items) |entry| {
                buf[n] = entry.id;
                n += 1;
            }
            return buf[0..n];
        }
    };
    var buf: [8]u64 = undefined;

    // Seed editor history so we verify Up never falls through to recall a duplicate.
    app.view.editor.pushHistory("earlier prompt");

    // Our own send, acknowledged; then the queue listing it and the phone's.
    app.pushQueuedEcho("also check the docs", "", 0, 55, false);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .ok = .{ .request_id = 55 } }));
    try Queue.set(&app, &.{
        .{ .id = 900, .input = .{ .text = "also check the docs" } },
        .{ .id = 901, .input = .{ .text = "from the phone" } },
    });
    // Queued entries stay out of the durable log while showing inline.
    try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
    try std.testing.expectEqualSlices(u64, &.{ 900, 901 }, Queue.ids(&app, &buf));
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const queue_lines = try layout_mod.layoutQueuedLines(frame.allocator(), app.view.queued.items, 80, 6);
    try std.testing.expect(queue_lines.items.len >= 3);
    try std.testing.expectEqualStrings("   2 queued", queue_lines.items[0].text);

    // Up in the empty composer asks for the newest back; its ok fills the
    // composer and immediately removes the queued entry.
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"unqueue\":{\"sid\":7,\"id\":901") != null);
    const request_id = app.unqueue_pending.request_id;
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .ok = .{ .request_id = request_id } }));
    try std.testing.expectEqualStrings("from the phone", app.view.editor.text.items);
    try std.testing.expectEqualSlices(u64, &.{900}, Queue.ids(&app, &buf));
    try Queue.set(&app, &.{.{ .id = 900, .input = .{ .text = "also check the docs" } }});
    try std.testing.expectEqualSlices(u64, &.{900}, Queue.ids(&app, &buf));
    // With text in the composer, Up is the composer's again.
    output.clearRetainingCapacity();
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    app.view.editor.clear();

    // Too late: the turn took it first.
    try std.testing.expect(app.takeBackQueued());
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .err = .{ .code = "not_queued", .msg = "already sent", .request_id = app.unqueue_pending.request_id } }));
    try std.testing.expectEqualStrings("already sent", app.notice.items);
    try std.testing.expectEqualStrings("", app.view.editor.text.items);

    // Taken by the agent but not read yet: Up does NOT send unqueue and MUST
    // NOT fall through to editor history (which would cause a duplicate send).
    try Queue.set(&app, &.{.{ .id = 900, .input = .{ .text = "also check the docs" }, .sent = true }});
    output.clearRetainingCapacity();
    try handleKey(&app, .{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
    try std.testing.expectEqualStrings("", app.view.editor.text.items);
    try std.testing.expect(std.mem.indexOf(u8, app.notice.items, "already sent") != null);
    try std.testing.expectEqualSlices(u64, &.{900}, Queue.ids(&app, &buf));

    // Delivered: the durable steer lands in scrollback, the temporary card
    // disappears immediately, and Up walks history again.
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .blk = .{ .sid = 7, .b = .{
        .id = 1,
        .session_id = 7,
        .turn_id = 1,
        .seq = 1,
        .ts = 100,
        .body = .{ .steer = .{ .text = "also check the docs" } },
    } } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.queued.items.len);
    try Queue.set(&app, &.{});
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
    try std.testing.expect(!app.view.blocks.items[0].pending_echo);
    // Nothing queued: Up walks history as before.
    try std.testing.expect(!app.takeBackQueued());
}

test "queue anchors survive streaming, duplicate acknowledgements and cancellation" {
    const gpa = std.testing.allocator;
    var app = App{ .gpa = gpa, .io = std.testing.io, .conn = undefined, .stream_pacing = false, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .running,
        .last_seq = 1,
    } };
    defer app.deinit();
    try app.view.blocks.append(gpa, .{ .kind = .user_msg, .turn_id = 1, .seq = 1, .text = try gpa.dupe(u8, "prompt"), .label = try gpa.dupe(u8, "") });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    try app.view.delta.appendSlice(gpa, "earlier output\n\n");
    _ = try layoutLines(arena, &app, 80);
    app.pushQueuedEcho("repeat", "", 0, 1, false);
    try app.view.delta.appendSlice(gpa, "later output\n\n");
    const items = [_]proto.QueuedInput{
        .{ .id = 10, .input = .{ .text = "repeat" } },
        .{ .id = 11, .input = .{ .text = "repeat" } },
    };
    _ = try layoutLines(arena, &app, 80);
    app.applyQueued(7, items[0..1]);
    app.pushQueuedEcho("repeat", "", 0, 2, false);
    app.applyQueued(7, &items);
    const lines = try tui.layoutView(arena, &app, 80);
    try std.testing.expectEqual(@as(usize, 2), lines.cards.len);
    const flat = try lines.toArrayList(arena);
    var found = false;
    for (flat.items, 0..) |line, index| {
        if (std.mem.indexOf(u8, line.text2, "later output") != null or std.mem.indexOf(u8, line.text, "later output") != null) {
            try std.testing.expect(index > lines.cards[0].header and index < lines.cards[1].header);
            found = true;
        }
    }
    try std.testing.expect(found);
    app.applyQueued(7, items[1..]);
    try std.testing.expectEqual(@as(usize, 1), (try tui.layoutView(arena, &app, 80)).cards.len);
    app.applyQueued(7, &.{});
    try std.testing.expectEqual(@as(usize, 0), (try tui.layoutView(arena, &app, 80)).cards.len);
}

test "queued messages scroll inline before pinning, dissipate on delivery, clear on tab switch, cancel with Ctrl+X, and send now with Ctrl+Enter" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var tty_out: Io.Writer.Allocating = .init(gpa);
    defer tty_out.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &tty_out.writer);
    try vx.resize(gpa, &tty_out.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .term_cols = 80,
        .view = .{ .sid = 1, .editor = Editor.init(gpa), .state = .running, .last_seq = 2 },
    };
    defer app.deinit();
    try app.view.blocks.append(gpa, .{ .kind = .user_msg, .turn_id = 1, .seq = 1, .text = try gpa.dupe(u8, "original prompt"), .label = try gpa.dupe(u8, "") });
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        try app.view.blocks.append(gpa, .{
            .kind = .reasoning,
            .turn_id = 1,
            .seq = i + 2,
            .text = try std.fmt.allocPrint(gpa, "working step {d}", .{i}),
            .label = try gpa.dupe(u8, ""),
            .commentary = true,
        });
    }
    app.view.last_seq = 17;

    // Submit while busy. Only the original prompt has reached the top.
    const blocks_before = app.view.blocks.items.len;
    app.submitInput("queued follow up");
    try std.testing.expectEqual(blocks_before, app.view.blocks.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .queued = .{
        .sid = 1,
        .items = &.{.{ .id = 501, .input = .{ .text = "queued follow up" } }},
    } }));

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    try draw(&app, &vx, frame.allocator());
    const Check = struct {
        fn queueRow(v: *vaxis.Vaxis, a: *App, alloc: std.mem.Allocator) !usize {
            const win = v.window();
            var found: ?usize = null;
            for (0..a.view.last_view_h) |row| {
                const text = try paintedRow(alloc, win, @intCast(a.tabBarRows() + row));
                if (std.mem.indexOf(u8, text, "queued follow up") != null) {
                    try std.testing.expect(found == null);
                    found = row;
                }
            }
            return found orelse error.MissingQueuedMessage;
        }
    };
    const first = try Check.queueRow(&vx, &app, frame.allocator());
    try std.testing.expectEqual(@as(usize, 4), app.view.last_pinned_rows);
    try std.testing.expect(first > app.view.last_pinned_rows);
    try std.testing.expect(app.visibleLineAtRow(first) != null);

    // New output moves the queued card upwards. A fresh queue snapshot
    // must not move it to the end of the turn again.
    for (18..30) |seq| {
        try app.view.blocks.append(gpa, .{
            .kind = .assistant_msg,
            .turn_id = 1,
            .seq = seq,
            .text = try std.fmt.allocPrint(gpa, "new output {d}", .{seq}),
            .label = try gpa.dupe(u8, ""),
        });
        app.view.last_seq = seq;
        app.applyQueued(1, &.{.{ .id = 501, .input = .{ .text = "queued follow up" } }});
        if (seq == 18) {
            try draw(&app, &vx, frame.allocator());
            const next = try Check.queueRow(&vx, &app, frame.allocator());
            try std.testing.expect(next < first and next > app.view.last_pinned_rows);
        }
    }
    try draw(&app, &vx, frame.allocator());
    try std.testing.expect(app.view.last_pinned_rows >= 7);
    try std.testing.expect((try Check.queueRow(&vx, &app, frame.allocator())) < app.view.last_pinned_rows);
    try std.testing.expectEqualStrings("#", vx.window().readCell(1, @intCast(app.tabBarRows() + 1)).?.char.grapheme);

    // Scroll up to the original, selectable row.
    app.view.scroll_up = 18;
    try draw(&app, &vx, frame.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.view.last_pinned_rows);
    _ = try Check.queueRow(&vx, &app, frame.allocator());
    app.view.scroll_up = 0;

    // The pinned area may only fit the queue after shrinking the viewport.
    for ([_]u16{ 15, 16, 17, 18, 24 }) |height| {
        try vx.resize(gpa, &tty_out.writer, .{ .rows = height, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
        try draw(&app, &vx, frame.allocator());
        try std.testing.expect(app.view.last_pinned_rows <= app.view.last_view_h / 2);
        if (app.view.last_view_h >= 8) {
            try std.testing.expect((try Check.queueRow(&vx, &app, frame.allocator())) < app.view.last_pinned_rows);
        }
    }

    // Ctrl+X cancels the newest queued message without copying it to composer.
    output.clearRetainingCapacity();
    try handleKey(&app, .{ .codepoint = 'x', .mods = .{ .ctrl = true } });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"unqueue\":{\"sid\":1,\"id\":501") != null);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .ok = .{ .request_id = app.unqueue_pending.request_id } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.queued.items.len);
    try std.testing.expectEqualStrings("", app.view.editor.text.items);
    try std.testing.expectEqualStrings("cancelled queued message", app.notice.items);

    // Switching away to another tab and back clears stale queued entries
    //    when the daemon sends no .queued snapshot (empty queue).
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .queued = .{
        .sid = 1,
        .items = &.{.{ .id = 502, .input = .{ .text = "will finish while away" } }},
    } }));
    try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);
    try app.switchSession(2, true);
    try app.switchSession(1, true);
    try std.testing.expectEqual(@as(usize, 0), app.view.queued.items.len);

    // Ctrl+Enter with text in composer sends immediate=true.
    output.clearRetainingCapacity();
    app.view.editor.insertSlice("stop and fix this now");
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter, .mods = .{ .ctrl = true } });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"immediate\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"text\":\"stop and fix this now\"") != null);
    try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);
    try std.testing.expect(app.view.queued.items[0].immediate);

    // Ctrl+Enter with empty composer flushes an already-queued message immediately.
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .queued = .{
        .sid = 1,
        .items = &.{.{ .id = 503, .input = .{ .text = "waiting message" } }},
    } }));
    output.clearRetainingCapacity();
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter, .mods = .{ .ctrl = true } });
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"immediate\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"text\":\"\"") != null);
    try std.testing.expect(app.view.queued.items[0].immediate);
}

test "steering cards keep a uniform background and italic text across wrapped lines" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .running,
    } };
    defer app.deinit();
    app.pushQueuedEcho("how is it looking here? Please check the next campaign too.", "", 0, 1, false);
    app.pushInputEcho(.steer, "how is it looking here? Please check the next campaign too.", 2, null);
    app.view.blocks.items[0].pending_echo = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var screen = try vaxis.Screen.init(gpa, .{ .rows = 1, .cols = 32, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    const win = vaxis.Window{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 32,
        .height = 1,
        .screen = &screen,
    };

    // Compare the queued card with the delivered steer alone.
    const queued_lines = try layout_mod.layoutQueuedLines(arena.allocator(), app.view.queued.items, 32, 8);
    var transcript = tui.transcriptView(&app);
    transcript.queued = &.{};
    const block_lines = try layout_mod.layoutLines(arena.allocator(), gpa, &transcript, 32);
    for ([_]struct { lines: []const render.Line, expect_queued: bool }{
        .{ .lines = queued_lines.items, .expect_queued = true },
        .{ .lines = block_lines.items, .expect_queued = false },
    }) |case| {
        var text_rows: usize = 0;
        var saw_queued = false;
        for (case.lines) |line| {
            const fill = line.fill_style orelse continue;
            win.fill(.{ .style = fill });
            _ = win.print(&.{
                .{ .text = line.text, .style = line.style },
                .{ .text = line.text2, .style = line.style2 },
            }, .{ .wrap = .none });
            for (0..32) |col| {
                try std.testing.expect(vaxis.Color.eql(win.readCell(@intCast(col), 0).?.style.bg, Palette.prompt_bg));
            }
            if (line.text2.len > 0) {
                text_rows += 1;
                const cell = win.readCell(3, 0).?;
                try std.testing.expect(cell.style.italic);
                try std.testing.expect(!cell.style.bold);
                if (text_rows == 1) {
                    try std.testing.expectEqualStrings(" ↪ ", line.text);
                    try std.testing.expect(vaxis.Color.eql(win.readCell(1, 0).?.style.fg, Palette.steer.fg));
                }
            }
            if (std.mem.eql(u8, line.text, "   Queued")) saw_queued = true;
        }
        try std.testing.expect(text_rows > 1);
        try std.testing.expectEqual(case.expect_queued, saw_queued);
    }
}

test "sending a screenshot during a turn frees the composer for more steering" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_]proto.SessionState{ .running, .awaiting_approval }) |state| {
        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        var conn: attach.Conn = undefined;
        conn.gpa = gpa;
        conn.writer = &output.writer;
        var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
            .sid = 7,
            .editor = Editor.init(gpa),
            .state = state,
        } };
        defer app.deinit();
        app.view.editor.insertSlice("look here");
        app.addAttachment(.{ .name = try gpa.dupe(u8, "shot.png"), .mime = try gpa.dupe(u8, "image/png"), .data_base64 = try gpa.dupe(u8, "iVBORw0KGgo=") });
        try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(app.view.editor.isEmpty());
        try std.testing.expectEqual(@as(usize, 0), app.view.attachments.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.view.blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.view.queued.items.len);
        try std.testing.expect(std.mem.indexOf(u8, app.view.queued.items[0].label, "shot.png") != null);
        app.view.editor.insertSlice("also check the logs");
        try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var requests = std.mem.splitScalar(u8, output.written(), '\n');
        const first = try proto.decode(proto.ClientMsg, arena.allocator(), requests.next().?);
        const second = try proto.decode(proto.ClientMsg, arena.allocator(), requests.next().?);
        try std.testing.expectEqual(@as(usize, 1), first.input.attachments.len);
        try std.testing.expectEqualStrings("look here", first.input.text);
        try std.testing.expectEqualStrings("also check the logs", second.input.text);
        try std.testing.expectEqual(@as(usize, 0), second.input.attachments.len);
        try std.testing.expectEqual(@as(usize, 2), app.view.queued.items.len);
    }
}

test "queued messages with pasted images include [image #N] before and after daemon sync" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .running,
    } };
    defer app.deinit();

    // 1. Optimistic queued echo with text + pasted image shows "[image #1]" in the queued line.
    app.view.editor.insertSlice("look here");
    app.addAttachment(.{ .name = try gpa.dupe(u8, "shot.png"), .mime = try gpa.dupe(u8, "image/png"), .data_base64 = try gpa.dupe(u8, "iVBORw0KGgo=") });
    try handleKey(&app, .{ .codepoint = vaxis.Key.enter });
    {
        var frame = std.heap.ArenaAllocator.init(gpa);
        defer frame.deinit();
        const lines = try layout_mod.layoutQueuedLines(frame.allocator(), app.view.queued.items, 80, 6);
        try std.testing.expect(lines.items.len >= 2);
        try std.testing.expectEqualStrings("look here [image #1]", lines.items[1].text2);
    }

    // 2. Daemon .queued snapshot preserves image count and label across 1-image, 2-image, and image-only entries.
    const one_ref = [_]block.MediaRef{.{ .hash = "abc", .mime = "image/png", .name = "shot.png", .byte_len = 8 }};
    const two_refs = [_]block.MediaRef{
        .{ .hash = "abc", .mime = "image/png", .name = "a.png", .byte_len = 8 },
        .{ .hash = "def", .mime = "image/png", .name = "b.png", .byte_len = 16 },
    };
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .queued = .{
        .sid = 7,
        .items = &.{
            .{ .id = 10, .input = .{ .text = "look here", .attachments = &one_ref } },
            .{ .id = 11, .input = .{ .text = "compare", .attachments = &two_refs } },
            .{ .id = 12, .input = .{ .text = "", .attachments = &one_ref } },
        },
    } }));
    try std.testing.expectEqual(@as(usize, 3), app.view.queued.items.len);
    try std.testing.expect(std.mem.indexOf(u8, app.view.queued.items[0].label, "shot.png") != null);
    {
        var frame = std.heap.ArenaAllocator.init(gpa);
        defer frame.deinit();
        const lines = try layout_mod.layoutQueuedLines(frame.allocator(), app.view.queued.items, 80, 8);
        try std.testing.expect(lines.items.len >= 4);
        try std.testing.expectEqualStrings("look here [image #1]", lines.items[1].text2);
        try std.testing.expectEqualStrings("compare [image #1] [image #2]", lines.items[2].text2);
        try std.testing.expectEqualStrings("[image #1]", lines.items[3].text2);
    }
}

test "composer history survives transcript eviction and routes late replies to their own tab" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var entries: [200]proto.InputHistoryEntry = undefined;
    for (&entries, 0..) |*entry, index| entry.* = .{
        .sid = 7,
        .seq = 200 - index,
        .ts = @intCast(200 - index),
        .text = try std.fmt.allocPrint(arena.allocator(), "prompt {d}", .{200 - index}),
    };
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .input_history_result = .{ .sid = 7, .entries = &entries } }));
    app.view.editor.histUp();
    try std.testing.expectEqualStrings("prompt 200", app.view.editor.text.items);
    app.view.editor.histDown();
    for (1..history_window_blocks + 10) |seq| app.applyBlock(.{ .id = seq, .session_id = 7, .turn_id = 1, .seq = seq, .ts = 0, .body = .{ .system_note = .{ .text = "tool activity" } } });
    try std.testing.expectEqual(@as(usize, 200), app.view.editor.history.items.len);
    try app.switchSession(8, true);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"prompt_history_limit\":200") != null);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .input_history_result = .{ .entries = &.{.{ .sid = 7, .seq = 901, .ts = 901, .text = "other session" }} } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.history.items.len);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .input_history_result = .{ .sid = 7, .entries = &.{.{ .sid = 7, .seq = 900, .ts = 900, .text = "late prompt" }} } }));
    try std.testing.expectEqual(@as(usize, 0), app.view.editor.history.items.len);
    try app.switchSession(7, true);
    app.view.editor.histUp();
    try std.testing.expectEqualStrings("late prompt", app.view.editor.text.items);
}

test "a model is ready when its backend is, and unknown prefixes are trusted" {
    const ready: setup_mod.SetupReadiness = .{ .claude_code_available = true, .openrouter_ready = false };
    try std.testing.expect(ready.modelReady("claudecode/fable"));
    try std.testing.expect(!ready.modelReady("openrouter/anthropic/claude-sonnet-4.5"));
    try std.testing.expect(!ready.modelReady("codex/default"));
    try std.testing.expect(!ready.modelReady("agy/default"));
    try std.testing.expect(ready.modelReady("someday/model"));
}

test "a custom provider cannot take a guest's name" {
    for ([_][]const u8{ "codex", "claudecode", "muse", "agy" }) |name| try std.testing.expect(!setup_mod.validSetupProviderName(name));
    try std.testing.expect(setup_mod.validSetupProviderName("acme"));
}

test "a bracketed paste arrives as one paste, not as keystrokes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var verdicts = TransportVerdicts{};
    const pasteKeys = struct {
        /// The keys vaxis reports for `text` inside a bracketed paste.
        fn send(a: *App, v: *TransportVerdicts, text: []const u8) !void {
            try dispatchEvent(a, undefined, undefined, std.testing.allocator, .paste_start, v);
            for (text, 0..) |byte, i| {
                const key: vaxis.Key = switch (byte) {
                    '\r' => .{ .codepoint = vaxis.Key.enter },
                    '\n' => .{ .codepoint = 'j', .mods = .{ .ctrl = true } },
                    '\t' => .{ .codepoint = vaxis.Key.tab },
                    else => .{ .codepoint = byte, .text = text[i .. i + 1] },
                };
                try dispatchEvent(a, undefined, undefined, std.testing.allocator, .{ .key_press = key }, v);
            }
            try dispatchEvent(a, undefined, undefined, std.testing.allocator, .paste_end, v);
        }
    }.send;

    // Pasted newlines are text, not Enter: nothing is submitted. CRLF and
    // a terminal's CR-for-newline both become "\n".
    try pasteKeys(&app, &verdicts, "a\r\nb\tc\rd");
    try std.testing.expectEqualStrings("a\nb\tc\nd", app.view.editor.text.items);
    try std.testing.expect(app.paste_collect == null);

    // A long paste becomes a chip that expands to the whole text on submit.
    app.view.editor.clear();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    for (0..400) |i| try long.print(gpa, "line {d:0>4} alpha beta gamma\r", .{i});
    try pasteKeys(&app, &verdicts, long.items);
    try std.testing.expectEqualStrings("[paste #1: 401 lines]", app.view.editor.text.items);
    const expanded = try app.view.editor.takeExpandedWithImages(0);
    defer gpa.free(expanded);
    try std.testing.expect(std.mem.startsWith(u8, expanded, "line 0000 alpha beta gamma\nline 0001"));
    try std.testing.expect(std.mem.endsWith(u8, expanded, "line 0399 alpha beta gamma\n"));

    // Keys after the paste behave as keys again.
    try dispatchEvent(&app, undefined, undefined, gpa, .{ .key_press = .{ .codepoint = 'x', .text = "x" } }, &verdicts);
    try std.testing.expectEqualStrings("x", app.view.editor.text.items);
}

test "a Muse session shows its muse serve process while it runs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("muse serve 4242", (try statusGuestProcess(arena, "muse/default", 4242)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try statusGuestProcess(arena, "muse/default", 0));
    try std.testing.expectEqual(@as(?[]const u8, null), try statusGuestProcess(arena, "codex/default", 4242));
}

test "web tab pins the pairing code beside the address and lists paired phones" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const devices = [_]proto.WebDevice{.{ .id = 2, .name = "iPhone", .paired_ms = 1_794_441_600_000 }};
    try tui.writeWebStatus(&out, gpa, .{
        .enabled = true,
        .state = "running",
        .url = "https://marlin.example.com/",
        .logs = &.{"paired iPhone #2 from 100.101.1.2"},
        .pair_code = "482913",
        .pair_expires_ms = 300_000,
        .devices = &devices,
    }, 1_000);
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    try std.testing.expectEqualStrings("Web companion · running", lines.next().?);
    try std.testing.expectEqualStrings("https://marlin.example.com/ · pairing code 482 913 · 5m left", lines.next().?);
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "p: pair a phone") != null);
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expectEqualStrings("Paired: #2 iPhone 2026-11-12 · /web unpair <n> removes one", lines.next().?);

    // An expired code disappears; seconds show under a minute.
    out.clearRetainingCapacity();
    try tui.writeWebStatus(&out, gpa, .{ .state = "running", .url = "u", .pair_code = "482913", .pair_expires_ms = 300_000 }, 300_000);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "pairing code") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Run /web enable") != null);
    out.clearRetainingCapacity();
    try tui.writeWebStatus(&out, gpa, .{ .enabled = true, .state = "running", .url = "u", .pair_code = "482913", .pair_expires_ms = 45_000 }, 1_000);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "· 44s left") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Run /web enable") == null);
}

// Case: arrow-up history offered messages other sessions had sent, and
// they rendered as the user's own prompt cards.
test "messages from other agents fold and stay out of composer history" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .idle,
    } };
    defer app.deinit();
    app.applyBlock(.{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .user_msg = .{ .text = "fix the parser" } } });
    app.applyBlock(.{ .id = 2, .session_id = 7, .turn_id = 2, .seq = 2, .ts = 2, .body = .{ .user_msg = .{ .text = "[Message from another Marlin session: \"phone/voice\" (claudecode/opus), handle 2e96c9d3. Answer with message_session to that handle if it needs an answer.]\n\nOld-style message" } } });
    app.applyBlock(.{ .id = 3, .session_id = 7, .turn_id = 3, .seq = 3, .ts = 3, .body = .{ .steer = .{ .text = "[Message…]", .display_text = "New-style message", .from = "phone/voice · 2e96c9d3" } } });

    try std.testing.expectEqual(@as(usize, 3), app.view.blocks.items.len);
    const old = app.view.blocks.items[1];
    try std.testing.expect(old.from_agent);
    try std.testing.expectEqualStrings("phone/voice · 2e96c9d3", old.label);
    try std.testing.expectEqualStrings("Old-style message", old.text);
    try std.testing.expect(app.view.blocks.items[2].from_agent);
    // Only what the user typed is recalled.
    try std.testing.expectEqual(@as(usize, 1), app.view.editor.history.items.len);
    try std.testing.expectEqualStrings("fix the parser", app.view.editor.history.items[0]);
}

// An image a tool returned (or the user attached) is fetched once and drawn
// inline under its label, sized to the cells; a missing one stays a label.
// Case: Jesper pasted a screenshot and the agent read it: the same image
// showed twice, under his message and under the read. Once is enough.
test "an image already shown is not drawn again when the agent reads it" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .idle,
        .last_view_h = 30,
    }, .kitty_graphics = true, .cell_px_w = 8, .cell_px_h = 16 };
    defer app.deinit();
    app.setModelStr("claudecode/fable");
    const pasted = [_]block.MediaRef{.{ .hash = "img1", .mime = "image/png", .name = "clipboard.png", .byte_len = 100 }};
    app.applyBlock(.{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .user_msg = .{ .text = "you don't see this?", .attachments = &pasted } } });
    app.applyBlock(.{ .id = 2, .session_id = 7, .turn_id = 1, .seq = 2, .ts = 2, .body = .{ .tool_call = .{ .call_id = "c1", .name = "Read", .args_json = "{\"file_path\":\"img1.png\"}" } } });
    app.applyBlock(.{ .id = 3, .session_id = 7, .turn_id = 1, .seq = 3, .ts = 3, .body = .{ .tool_result = .{ .call_id = "c1", .status = .ok, .inline_body = "", .full_body_ref = null, .attachments = &pasted } } });
    app.blobArrived("img1", @embedFile("png_sample_rgba"));

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var rows: usize = 0;
    for ((try layoutLines(frame.allocator(), &app, 80)).items) |line| if (line.image != null) {
        rows += 1;
    };
    // The 16x16 sample is one row tall: drawn under the message only.
    try std.testing.expectEqual(@as(usize, 1), rows);
}

test "inline images are fetched once and reserve rows in the transcript" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .idle,
        .last_view_h = 30,
    }, .kitty_graphics = true, .cell_px_w = 8, .cell_px_h = 16 };
    defer app.deinit();
    const attachment = [_]block.MediaRef{.{ .hash = "img1", .mime = "image/png", .name = "chart.png", .byte_len = 100 }};
    app.applyBlock(.{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .tool_call = .{ .call_id = "c1", .name = "show_image", .args_json = "{\"path\":\"chart.png\"}" } } });
    app.applyBlock(.{ .id = 2, .session_id = 7, .turn_id = 1, .seq = 2, .ts = 2, .body = .{ .tool_result = .{ .call_id = "c1", .status = .ok, .inline_body = "chart.png", .full_body_ref = null, .attachments = &attachment } } });
    // Requested once, even if the block is seen again.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"blob_get\":{\"hash\":\"img1\"}") != null);
    output.clearRetainingCapacity();
    app.requestImages(app.view.blocks.items[1].images);
    try std.testing.expectEqual(@as(usize, 0), output.written().len);

    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var before: usize = 0;
    for ((try layoutLines(frame.allocator(), &app, 80)).items) |line| if (line.image != null) {
        before += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), before);

    // The 16×16 PNG arrives: 2×1 cells of 8×16 px.
    const png = @embedFile("png_sample_rgba");
    const epoch = app.view.layout_epoch;
    app.blobArrived("img1", png);
    try std.testing.expect(app.view.layout_epoch != epoch);
    var rows: usize = 0;
    for ((try layoutLines(frame.allocator(), &app, 80)).items) |line| if (line.image) |image| {
        rows += 1;
        try std.testing.expectEqualStrings("img1", image.hash);
        try std.testing.expectEqual(@as(u16, 2), image.cols);
    };
    try std.testing.expectEqual(@as(usize, 1), rows);
    // A blank row on each side: it touches neither its label nor what follows.
    const laid = (try layoutLines(frame.allocator(), &app, 80)).items;
    for (laid, 0..) |line, i| if (line.image != null) {
        try std.testing.expect(laid[i - 1].image == null and laid[i - 1].text.len == 0);
        try std.testing.expect(laid[i + 1].image == null and laid[i + 1].text.len == 0);
    };
    // "Show it again" should reuse the blob but get a second placement.
    const args = try std.json.Stringify.valueAlloc(frame.allocator(), .{ .path = "chart.png" }, .{});
    app.applyBlock(.{ .id = 3, .session_id = 7, .turn_id = 1, .seq = 3, .ts = 3, .body = .{ .tool_call = .{ .call_id = "c2", .name = "MCP marlin/show_image", .args_json = args } } });
    app.applyBlock(.{ .id = 4, .session_id = 7, .turn_id = 1, .seq = 4, .ts = 4, .body = .{ .tool_result = .{ .call_id = "c2", .status = .ok, .inline_body = "shown", .full_body_ref = null, .attachments = &attachment } } });
    var repeated: usize = 0;
    for ((try layoutLines(frame.allocator(), &app, 80)).items) |line| {
        if (line.image != null) repeated += 1;
    }
    try std.testing.expectEqual(2, repeated);
    try std.testing.expectEqual(0, output.written().len);
    // A copy of tool output still goes to the clipboard, not the cache.
    try std.testing.expectEqual(@as(usize, 0), app.blob_requests.items.len);

    // A missing image answers with a blob error: no notice, just the label.
    const gone = [_]block.MediaRef{.{ .hash = "img2", .mime = "image/jpeg", .name = "gone.jpg", .byte_len = 100 }};
    app.applyBlock(.{ .id = 5, .session_id = 7, .turn_id = 2, .seq = 5, .ts = 5, .body = .{ .user_msg = .{ .text = "look", .attachments = &gone } } });
    app.notice.clearRetainingCapacity();
    app.handleDaemonLine(try gpa.dupe(u8, "{\"err\":{\"code\":\"blob\",\"msg\":\"full tool output expired or missing\"}}"));
    try std.testing.expect(app.images.get("img2").?.state == .failed);
    try std.testing.expectEqual(@as(usize, 0), app.notice.items.len);
}

test "a recap survives the window reload of a tab switch or reconnect" {
    // Case: recaps blipped in and out. The recap lives only in the client,
    // and the tail reload on refocus swapped it out of the view for good.
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{
        .sid = 7,
        .editor = Editor.init(gpa),
        .state = .idle,
    } };
    defer app.deinit();
    const blocks = [_]block.Block{
        .{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 100, .body = .{ .user_msg = .{ .text = "fix the parser" } } },
        .{ .id = 2, .session_id = 7, .turn_id = 1, .seq = 2, .ts = 110, .body = .{ .assistant_msg = .{ .text = "Fixed it." } } },
    };
    for (blocks) |b| app.applyBlock(b);
    app.view.last_seq = 2;
    try app.view.appendRecap(gpa, 2, "You fixed the parser.", true);
    try std.testing.expectEqual(@as(usize, 3), app.view.blocks.items.len);

    // Refocus: the daemon's newest window replaces the blocks.
    for (blocks) |b| try app.view.history_backfill.append(gpa, (try allocDurableRenderBlock(gpa, b)).?);
    app.finishReplacementHistoryPage(1, 2, false, false, 0);
    try std.testing.expectEqual(@as(usize, 3), app.view.blocks.items.len);
    const recap = app.view.blocks.items[2];
    try std.testing.expectEqualStrings("Recap", recap.label);
    try std.testing.expectEqualStrings("You fixed the parser.", recap.text);

    // Restoring is idempotent, and a window without the summarized block
    // has no place for it.
    try app.view.restoreRecap(gpa);
    try std.testing.expectEqual(@as(usize, 3), app.view.blocks.items.len);
    try app.view.history_backfill.append(gpa, (try allocDurableRenderBlock(gpa, blocks[0])).?);
    app.finishReplacementHistoryPage(1, 1, false, true, 0);
    try std.testing.expectEqual(@as(usize, 1), app.view.blocks.items.len);
}

test "a 3022 by 74 screenshot keeps its aspect and scrolls by physical rows" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = undefined,
        .view = .{ .sid = 1, .editor = Editor.init(gpa) },
        .cell_px_w = 16,
        .cell_px_h = 34,
        .kitty_graphics = true,
    };
    defer app.deinit();
    try std.testing.expect(app.images.want(gpa, "strip"));
    const entry = app.images.map.getPtr("strip").?;
    entry.* = .{ .state = .ready, .image = .{ .format = .png, .width = 3022, .height = 74, .data = &.{} } };
    const cells = @import("transcript_images.zig").fit(3022, 74, 16, 34, 183, 24);
    try std.testing.expectEqual(3, cells.rows);
    for (0..cells.rows) |row| try app.image_rows.append(gpa, .{
        .image = .{ .hash = "strip", .row = @intCast(row), .rows = cells.rows, .cols = cells.cols, .col = 4 },
        .screen_row = @intCast(row),
    });
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    var wants: std.ArrayList(@import("shell_images.zig").Want) = .empty;
    try app.collectTranscriptImages(frame.allocator(), &wants);
    try std.testing.expectEqual(183, wants.items[0].cols);
    try std.testing.expectEqual(0, wants.items[0].rows);
    try std.testing.expectEqual(74, wants.items[0].source.height);
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try app.showTranscriptImages(&output.writer, frame.allocator());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), ",c=183,x=0,y=0,w=3022,h=74,") != null);
    _ = app.image_rows.orderedRemove(0);
    wants.clearRetainingCapacity();
    try app.collectTranscriptImages(frame.allocator(), &wants);
    try std.testing.expectEqual(35, wants.items[0].source.y);
    try std.testing.expectEqual(39, wants.items[0].source.height);
}

test "clicking a transcript image opens it full size; any click or key closes it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = undefined, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    // An image drawn on screen rows 5-6, columns 4-13.
    for (0..2) |row| try app.image_rows.append(gpa, .{
        .image = .{ .hash = "abc123", .row = @intCast(row), .rows = 2, .cols = 10, .col = 4 },
        .screen_row = @intCast(5 + row),
    });
    // Beside it: an ordinary click, nothing opens.
    handleMouse(&app, .{ .row = 5, .col = 14, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.viewedImage() == null);
    handleMouse(&app, .{ .row = 6, .col = 4, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expectEqualStrings("abc123", app.viewedImage().?);
    // Scrolling does not close it; a click anywhere does.
    handleMouse(&app, .{ .row = 0, .col = 0, .button = .wheel_up, .mods = .{}, .type = .press });
    try std.testing.expect(app.viewedImage() != null);
    handleMouse(&app, .{ .row = 0, .col = 0, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.viewedImage() == null);
    // Esc closes it and does nothing else: the composer stays in insert.
    handleMouse(&app, .{ .row = 5, .col = 8, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.viewedImage() != null);
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.viewedImage() == null);
    try std.testing.expectEqual(Mode.insert, app.mode);
}

test "slash-command menu and full-screen overlays clip or hide inline transcript images" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var vx_out: std.Io.Writer.Allocating = .init(gpa);
    defer vx_out.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &vx_out.writer);
    try vx.resize(gpa, &vx_out.writer, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var wire_out: std.Io.Writer.Allocating = .init(gpa);
    defer wire_out.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &wire_out.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;

    var app = App{
        .gpa = gpa,
        .io = threaded.io(),
        .conn = &conn,
        .view = .{ .sid = 7, .editor = Editor.init(gpa) },
        .kitty_graphics = true,
        .cell_px_w = 8,
        .cell_px_h = 16,
    };
    defer app.deinit();
    app.setModelStr("claudecode/fable");
    const pasted = [_]block.MediaRef{.{ .hash = "img1", .mime = "image/png", .name = "clipboard.png", .byte_len = 100 }};
    app.applyBlock(.{ .id = 1, .session_id = 7, .turn_id = 1, .seq = 1, .ts = 1, .body = .{ .user_msg = .{ .text = "check this", .attachments = &pasted } } });
    app.blobArrived("img1", @embedFile("png_sample_rgba"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var kitty_out: std.Io.Writer.Allocating = .init(gpa);
    defer kitty_out.deinit();

    // Without the slash-command menu, the inline image is placed.
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), app.image_rows.items.len);
    const img_row = app.image_rows.items[0].screen_row;
    const img_col = app.image_rows.items[0].image.col;
    try app.showTranscriptImages(&kitty_out.writer, arena_state.allocator());
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.written(), "a=p") != null);

    // Typing "/" opens the slash-command menu over the transcript: the covered
    // image row is clipped out, the Kitty placement is deleted, and mouse hits ignore it.
    kitty_out.clearRetainingCapacity();
    app.view.editor.insertSlice("/");
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 0), app.image_rows.items.len);
    try std.testing.expect(app.imageAtMouse(.{ .row = @intCast(img_row), .col = @intCast(img_col), .button = .left, .mods = .{}, .type = .press }) == null);
    try app.showTranscriptImages(&kitty_out.writer, arena_state.allocator());
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.written(), "a=d") != null);
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.written(), "a=p") == null);

    // Clearing "/" restores the image; full-screen overlays (screensaver, council detail) hide it too.
    app.view.editor.clear();
    kitty_out.clearRetainingCapacity();
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), app.image_rows.items.len);
    try app.showTranscriptImages(&kitty_out.writer, arena_state.allocator());
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.written(), "a=p") != null);

    kitty_out.clearRetainingCapacity();
    app.screensaver_active = true;
    try app.showTranscriptImages(&kitty_out.writer, arena_state.allocator());
    try std.testing.expect(std.mem.indexOf(u8, kitty_out.written(), "a=d") != null);
    try std.testing.expect(app.imageAtMouse(.{ .row = @intCast(img_row), .col = @intCast(img_col), .button = .left, .mods = .{}, .type = .press }) == null);
    app.screensaver_active = false;
}

test "buildMismatch: versions settle it; mtimes only for a local daemon" {
    try std.testing.expectEqual(tui.BuildMismatch.none, tui.buildMismatch("0.0.0-dev+b919e56", "0.0.0-dev+b919e56", 0, null));
    try std.testing.expectEqual(tui.BuildMismatch.version, tui.buildMismatch("0.0.0-dev+b919e56", "0.0.0-dev+655dbf8", 0, null));
    try std.testing.expectEqual(tui.BuildMismatch.binary, tui.buildMismatch("0.0.0-dev+b919e56-dirty", "0.0.0-dev+b919e56-dirty", 100, 200));
    try std.testing.expectEqual(tui.BuildMismatch.none, tui.buildMismatch("0.0.0-dev+b919e56-dirty", "0.0.0-dev+b919e56-dirty", 0, 200));
    // Over --remote the daemon's mtime is another machine's file.
    try std.testing.expectEqual(tui.BuildMismatch.none, tui.buildMismatch("0.0.0-dev+b919e56", "0.0.0-dev+b919e56", 100, null));
}

test "a --remote client names the host running another build, and a matching reconnect clears it" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var conn: attach.Conn = undefined;
    conn.daemon_exe_mtime_ms = 0;
    const host = "victory";
    @memcpy(conn.hostname_buf[0..host.len], host);
    conn.hostname_len = host.len;
    const old = "0.0.0-dev+5ca9d4e";
    @memcpy(conn.daemon_version_buf[0..old.len], old);
    conn.daemon_version_len = old.len;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .remote_transport = true, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();

    app.checkDaemonBuild(null);
    try std.testing.expect(app.build_mismatch);
    const want = try std.fmt.allocPrint(gpa, "victory runs marlin 0.0.0-dev+5ca9d4e but this client is {s}", .{build_options.version});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, app.notice.items);

    @memcpy(conn.daemon_version_buf[0..build_options.version.len], build_options.version);
    conn.daemon_version_len = build_options.version.len;
    app.checkDaemonBuild(null);
    try std.testing.expect(!app.build_mismatch);
}

fn paintedRow(arena: std.mem.Allocator, win: vaxis.Window, row: u16) ![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    for (0..win.width) |col| try line.appendSlice(arena, win.readCell(@intCast(col), row).?.char.grapheme);
    return line.items;
}

test "guest status separates gauges from live actions, hides expired and clipped windows" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var vx_out: std.Io.Writer.Allocating = .init(gpa);
    defer vx_out.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &vx_out.writer);
    try vx.resize(gpa, &vx_out.writer, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var wire_out: std.Io.Writer.Allocating = .init(gpa);
    defer wire_out.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &wire_out.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;

    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    app.setModelStr("codex/default");
    app.daemon_hostname = "b.example.com";
    app.view.context_limit = 100;
    app.view.context_used = 42;
    app.replaceSessionSummaries(&.{
        .{ .sid = 7, .title = "active", .cwd = "/Work/marlin", .model = "codex/default", .status = "idle", .state = .idle, .created_at = 1, .running = false },
        .{ .sid = 8, .title = "run", .model = "m", .status = "running", .state = .running, .created_at = 2, .running = true },
        .{ .sid = 9, .title = "ask", .model = "m", .status = "awaiting_approval", .state = .awaiting_approval, .created_at = 3, .running = true },
    });
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .guest_quota = .{
        .backend = .codex,
        .windows = .{
            .{ .minutes = 300, .used_percent = 0 },
            .{ .minutes = 10080, .used_percent = 83, .resets_at = 4102444800 },
        },
    } }));
    try draw(&app, &vx, arena);
    const line = try paintedRow(arena, vx.window(), 11);
    for ([_][]const u8{ "◇ codex/default", "ctx 42%", "b:/W/marlin", "!1", "5h ┄┄┄┄┄┄", "7d ━━━━━┄" }) |label|
        try std.testing.expect(std.mem.indexOf(u8, line, label) != null);
    for ([_][]const u8{ "⊘", "⛨", "83%", "running", "approval", "●1" }) |label|
        try std.testing.expect(std.mem.indexOf(u8, line, label) == null);
    app.hover_mouse = .{ .type = .motion, .button = .none, .mods = .{}, .row = 11, .col = 78 };
    try draw(&app, &vx, arena);
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, vx.window(), 10), "83% used · resets") != null);
    app.hover_mouse = null;
    app.view.guest_activity = &.{.{ .id = "shell", .kind = .process, .name = "Bash" }};
    try draw(&app, &vx, arena);
    const busy = try paintedRow(arena, vx.window(), 11);
    try std.testing.expect(std.mem.indexOf(u8, busy, "1 proc") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy, "●1") == null);
    try std.testing.expect(std.mem.indexOf(u8, busy, "!1") != null);
    app.view.guest_activity = &.{};
    app.quotas.set(.codex, .{ .backend = .codex, .windows = .{ null, .{ .minutes = 10080, .used_percent = 83, .resets_at = 1 } } });
    try draw(&app, &vx, arena);
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, vx.window(), 11), "7d") == null);
    app.setModelStr("claudecode/fable");
    app.quotas.set(.claude_code, .{ .backend = .claude_code, .windows = .{ null, .{ .minutes = 10080, .used_percent = 80 } } });
    app.view.permissions_full = true;
    try vx.resize(gpa, &vx_out.writer, .{ .rows = 12, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    try draw(&app, &vx, arena);
    const narrow = try paintedRow(arena, vx.window(), 11);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "FULL ACCESS") != null);
    try std.testing.expect(std.mem.indexOf(u8, narrow, "7d") == null);
    try std.testing.expect(app.ctx_hit == null);
    const ask = app.approval_hit.?;
    handleMouse(&app, .{ .type = .press, .button = .left, .mods = .{}, .row = 11, .col = @intCast(ask.start_col) });
    try std.testing.expectEqual(9, app.view.sid);
}

test "clicking status bar ctx % arms compact? and a second click sends session_compact" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var vx_out: std.Io.Writer.Allocating = .init(gpa);
    defer vx_out.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &vx_out.writer);
    try vx.resize(gpa, &vx_out.writer, .{ .rows = 12, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var wire_out: std.Io.Writer.Allocating = .init(gpa);
    defer wire_out.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &wire_out.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;

    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 7, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("openrouter/anthropic/claude-sonnet-4");
    app.setCwdStr("/work/marlin");
    app.view.context_used = 42_000;
    app.view.context_limit = 100_000;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try draw(&app, &vx, arena_state.allocator());

    const hit = app.ctx_hit orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 11), hit.row);
    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(gpa);
    for (hit.start_col..hit.end_col) |c| {
        try drawn.appendSlice(gpa, vx.window().readCell(@intCast(c), @intCast(hit.row)).?.char.grapheme);
    }
    try std.testing.expectEqualStrings("ctx 42%", drawn.items);

    // First click arms compact? without sending yet; redraw shows yellow underlined "compact?".
    handleMouse(&app, .{ .row = @intCast(hit.row), .col = @intCast(hit.start_col), .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.isCompactArmed());
    try std.testing.expectEqual(@as(usize, 0), wire_out.written().len);

    _ = arena_state.reset(.retain_capacity);
    try draw(&app, &vx, arena_state.allocator());
    const armed_hit = app.ctx_hit orelse return error.TestExpectedEqual;
    drawn.clearRetainingCapacity();
    for (armed_hit.start_col..armed_hit.end_col) |c| {
        const cell = vx.window().readCell(@intCast(c), @intCast(armed_hit.row)).?;
        try std.testing.expectEqual(vaxis.Cell.Style.Underline.single, cell.style.ul_style);
        try drawn.appendSlice(gpa, cell.char.grapheme);
    }
    try std.testing.expectEqualStrings("compact?", drawn.items);

    // Clicking outside disarms without sending.
    handleMouse(&app, .{ .row = 3, .col = 2, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(!app.isCompactArmed());
    try std.testing.expectEqual(@as(usize, 0), wire_out.written().len);

    // Arm again and click a second time -> sends session_compact and sets notice.
    handleMouse(&app, .{ .row = @intCast(hit.row), .col = @intCast(hit.start_col), .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.isCompactArmed());
    handleMouse(&app, .{ .row = @intCast(hit.row), .col = @intCast(hit.start_col), .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(!app.isCompactArmed());
    try std.testing.expect(std.mem.indexOf(u8, wire_out.written(), "\"session_compact\"") != null);
    try std.testing.expectEqualStrings("compacting…", app.notice.items);

    // Mid-turn click refuses to arm and shows notice.
    app.view.state = .running;
    handleMouse(&app, .{ .row = @intCast(hit.row), .col = @intCast(hit.start_col), .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(!app.isCompactArmed());
    try std.testing.expectEqualStrings("cannot compact mid-turn", app.notice.items);

    // Expiry disarms cleanly once deadline passes.
    app.view.state = .idle;
    handleMouse(&app, .{ .row = @intCast(hit.row), .col = @intCast(hit.start_col), .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.isCompactArmed());
    app.compact_armed_deadline_ms.store(1, .release);
    app.expireCompactArm();
    try std.testing.expect(!app.isCompactArmed());

    // Guest "ctx n/a" (context_limit == 0) is not clickable.
    app.setModelStr("agy/default");
    app.view.context_used = 0;
    app.view.context_limit = 0;
    _ = arena_state.reset(.retain_capacity);
    try draw(&app, &vx, arena_state.allocator());
    try std.testing.expectEqual(@as(?tui.CtxHit, null), app.ctx_hit);
}

test "model picker wheel and clicks follow the painted filtered rows without touching the transcript" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var probe = try RenderProbe.init(threaded.io(), &env);
    defer probe.deinit();
    try probe.resize(80, 10);
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &probe.output.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    conn.otel_enabled = false;
    conn.otel_content = false;
    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.cfg.model_favorites = &.{ "other/model", "test/a", "test/b", "test/c", "test/d" };
    app.openPicker(.model);
    try app.picker_filter.appendSlice(gpa, "test");
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();
    const arena = frame.allocator();
    try draw(&app, &probe.vx, arena);
    const click = vaxis.Mouse{ .row = 3, .col = 30, .button = .left, .mods = .{}, .type = .press };
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, probe.vx.window(), 3), "test/a") != null);
    var verdicts = TransportVerdicts{};
    var wheel = click;
    wheel.button = .wheel_up;
    try dispatchEvent(&app, &probe.vx, undefined, gpa, .{ .mouse = wheel }, &verdicts);
    try std.testing.expectEqual(0, app.view.scroll_up);
    wheel.button = .wheel_down;
    try dispatchEvent(&app, &probe.vx, undefined, gpa, .{ .mouse = wheel }, &verdicts);
    try draw(&app, &probe.vx, arena);
    try std.testing.expect(std.mem.indexOf(u8, try paintedRow(arena, probe.vx.window(), 3), "test/b") != null);
    handleMouse(&app, .{ .row = 2, .col = 30, .button = .left, .mods = .{}, .type = .press });
    handleMouse(&app, .{ .row = 3, .col = 0, .button = .left, .mods = .{}, .type = .press });
    try std.testing.expect(app.picker != null and app.view.sel_anchor == null);
    // A refreshed catalog invalidates the old rows until the next paint.
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .model_list_result = .{ .models = &.{ "test/a", "test/b", "test/c", "test/d" } } }));
    try dispatchEvent(&app, &probe.vx, undefined, gpa, .{ .mouse = click }, &verdicts);
    try std.testing.expect(app.picker != null);
    try draw(&app, &probe.vx, arena);
    try dispatchEvent(&app, &probe.vx, undefined, gpa, .{ .mouse = click }, &verdicts);
    try std.testing.expect(app.picker == null);
    try std.testing.expectEqualStrings("test/b", app.view.model.items);
    try std.testing.expect(std.mem.indexOf(u8, probe.output.written(), "session_set_model") != null);
}

test "model picker shows an animated unclipped loading indicator while catalog loads and refreshes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    var vx_out: std.Io.Writer.Allocating = .init(gpa);
    defer vx_out.deinit();
    var vx = try vaxis.init(threaded.io(), gpa, &environ, .{});
    defer vx.deinit(gpa, &vx_out.writer);
    try vx.resize(gpa, &vx_out.writer, .{ .rows = 20, .cols = 80, .x_pixel = 0, .y_pixel = 0 });

    var wire_out: std.Io.Writer.Allocating = .init(gpa);
    defer wire_out.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &wire_out.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;

    var app = App{ .gpa = gpa, .io = threaded.io(), .conn = &conn, .view = .{ .sid = 1, .editor = Editor.init(gpa) } };
    defer app.deinit();
    // Short favorites previously shrank the box so narrow that the loading note clipped.
    app.cfg.model_favorites = &.{ "codex/default", "agy/default" };
    app.setModelStr("codex/default");

    const screenText = struct {
        fn collect(alloc: std.mem.Allocator, v: *vaxis.Vaxis) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            const win = v.window();
            for (0..win.height) |y| {
                for (0..win.width) |x| {
                    if (win.readCell(@intCast(x), @intCast(y))) |cell| {
                        try out.appendSlice(alloc, cell.char.grapheme);
                    }
                }
                try out.append(alloc, '\n');
            }
            return out.toOwnedSlice(alloc);
        }
    }.collect;

    app.runCommand("/model");
    try std.testing.expect(app.catalog_loading);
    try std.testing.expect(app.needsAnimationTick());
    try std.testing.expect(app.animation_active.load(.acquire));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    app.view.spinner_frame = 2;
    try draw(&app, &vx, arena_state.allocator());
    const cold_frame = try screenText(gpa, &vx);
    defer gpa.free(cold_frame);
    try std.testing.expect(std.mem.indexOf(u8, cold_frame, spinner_frames[2] ++ " loading models…") != null);
    try std.testing.expect(std.mem.indexOf(u8, cold_frame, "2/2 favorites") != null);

    // Typing into the filter must not push the spinner off the right edge.
    try app.picker_filter.appendSlice(gpa, "codex");
    app.view.spinner_frame = 3;
    _ = arena_state.reset(.retain_capacity);
    try draw(&app, &vx, arena_state.allocator());
    const filtered_frame = try screenText(gpa, &vx);
    defer gpa.free(filtered_frame);
    try std.testing.expect(std.mem.indexOf(u8, filtered_frame, spinner_frames[3] ++ " loading models…") != null);
    try std.testing.expect(std.mem.indexOf(u8, filtered_frame, "filter: codex") != null);

    // Arrival of the catalog clears loading and removes the spinner.
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"model_list_result":{"models":["agy/default","codex/default","openrouter/example/model"]}}
    ));
    try std.testing.expect(!app.catalog_loading);
    try std.testing.expect(!app.needsAnimationTick());
    try std.testing.expect(!app.animation_active.load(.acquire));

    app.picker_filter.clearRetainingCapacity();
    _ = arena_state.reset(.retain_capacity);
    try draw(&app, &vx, arena_state.allocator());
    const loaded_frame = try screenText(gpa, &vx);
    defer gpa.free(loaded_frame);
    try std.testing.expect(std.mem.indexOf(u8, loaded_frame, "loading models…") == null);
    try std.testing.expect(std.mem.indexOf(u8, loaded_frame, "refreshing…") == null);
    try std.testing.expect(std.mem.indexOf(u8, loaded_frame, "3/3 · type=filter") != null);

    // Closing and reopening /model with an existing catalog shows the refresh indicator.
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.picker == null);

    app.runCommand("/model");
    try std.testing.expect(app.catalog_loading);
    try std.testing.expect(app.needsAnimationTick());
    app.view.spinner_frame = 4;
    _ = arena_state.reset(.retain_capacity);
    try draw(&app, &vx, arena_state.allocator());
    const refresh_frame = try screenText(gpa, &vx);
    defer gpa.free(refresh_frame);
    try std.testing.expect(std.mem.indexOf(u8, refresh_frame, spinner_frames[4] ++ " refreshing…") != null);

    // Dismissing with Esc while still loading stops the background animation ticker.
    try handleKey(&app, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.picker == null);
    try std.testing.expect(!app.needsAnimationTick());
    try std.testing.expect(!app.animation_active.load(.acquire));

    // A catalog error clears catalog_loading so the indicator never gets stuck.
    app.handleDaemonLine(try gpa.dupe(u8,
        \\{"err":{"code":"catalog","msg":"model catalog fetch failed"}}
    ));
    try std.testing.expect(!app.catalog_loading);
}

test "profile model opens a separate searchable model picker without changing the session" {
    const gpa = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &output.writer;
    var app = App{ .gpa = gpa, .io = std.testing.io, .conn = &conn, .view = .{ .sid = 42, .editor = Editor.init(gpa) } };
    defer app.deinit();
    app.setModelStr("local/testing");
    app.runCommand("/profile model");
    try std.testing.expect(app.picker != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "model_list") != null);
    try std.testing.expectEqual(PickerKind.meditation_model, app.picker_kind);
    app.handleDaemonLine(try proto.encode(gpa, proto.DaemonMsg{ .model_list_result = .{ .models = &.{ "local/testing", "codex/fast" }, .meditation_model = "codex/fast" } }));
    try std.testing.expectEqualStrings("codex/fast", app.pickerCurrent());
    try std.testing.expectEqual(@as(?usize, 1), app.picker);
    try app.picker_filter.appendSlice(gpa, "codex/new");
    try std.testing.expectEqualStrings("codex/new", app.typedModelFallback(0).?);
    app.applyPickerItem("codex/fast");
    try std.testing.expectEqualStrings("local/testing", app.view.model.items);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "model codex/fast") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "session_set_model") == null);
}

test "snapshot labels disambiguate hidden IDs in a different order and survive the temporary arena" {
    const gpa = std.testing.allocator;
    var app = App{ .gpa = gpa, .io = std.testing.io, .conn = undefined, .view = .{ .sid = 3, .editor = Editor.init(gpa) } };
    defer app.deinit();
    try app.known_session_ids.appendSlice(gpa, &.{ 64_176, 3, 62_757 });
    app.replaceSessionSummaries(&.{
        .{ .sid = 62_757, .title = "live", .model = "m", .status = "idle", .created_at = 1, .running = false },
        .{ .sid = 3, .title = "other", .model = "m", .status = "idle", .created_at = 2, .running = false },
    });
    try std.testing.expectEqual(2, app.session_labels.items.len);
    for (app.sessions.items, app.session_labels.items) |summary, label| {
        var buf: session_handle.Full = undefined;
        const expected = app.displaySessionHandle(&buf, summary.sid);
        try std.testing.expectEqualStrings(expected, std.mem.sliceTo(label, ' '));
    }
}
// Feed actual escape sequences into independent terminals. A clean render
// cannot inherit stale cells, attributes or cursor state from the fast path.
const RenderProbe = struct {
    const Emulator = @import("shell_term.zig").Emulator;
    vx: vaxis.Vaxis,
    output: Io.Writer.Allocating,
    term: *Emulator,

    fn init(io: Io, env: *std.process.Environ.Map) !RenderProbe {
        const gpa = std.testing.allocator;
        return .{
            .vx = try vaxis.init(io, gpa, env, .{}),
            .output = .init(gpa),
            .term = try Emulator.create(gpa, io, 40, 12),
        };
    }

    fn deinit(self: *RenderProbe) void {
        self.term.destroy();
        self.vx.deinit(std.testing.allocator, &self.output.writer);
        self.output.deinit();
    }

    fn resize(self: *RenderProbe, cols: u16, rows: u16) !void {
        try self.term.resize(cols, rows);
        try self.vx.resize(std.testing.allocator, &self.output.writer, .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
    }

    fn snapshot(self: *RenderProbe, arena: std.mem.Allocator) !vaxis.Screen {
        self.term.feed(self.output.written());
        self.output.clearRetainingCapacity();
        var win = self.vx.window();
        var screen = try vaxis.Screen.init(arena, .{ .cols = win.width, .rows = win.height, .x_pixel = 0, .y_pixel = 0 });
        win.screen = &screen;
        try self.term.draw(arena, win);
        return screen;
    }
};

test "random edits and resizes match a forced redraw in independent terminals" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var fast = try RenderProbe.init(threaded.io(), &env);
    defer fast.deinit();
    var full = try RenderProbe.init(threaded.io(), &env);
    defer full.deinit();
    for ([_]*RenderProbe{ &fast, &full }) |probe| {
        try probe.vx.enterAltScreen(&probe.output.writer);
        try probe.resize(40, 12);
    }
    var conn: attach.Conn = undefined;
    conn.gpa = gpa;
    conn.writer = &fast.output.writer;
    conn.sandbox_available = false;
    conn.network_filtering = false;
    conn.network_configured = false;
    var app = try cachedTabApp(gpa, threaded.io(), &conn);
    defer app.deinit();
    var frame = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer frame.deinit();
    const drawing = @import("draw.zig");
    const seed = 0xdecaf;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var edits: usize = 0;
    for (0..512) |step| {
        defer _ = frame.reset(.retain_capacity);
        const arena = frame.allocator();
        const before = drawing.editRows(&app, &fast.vx);
        app.composer_edited = false;
        const op = random.uintLessThan(u8, 24);
        errdefer std.debug.print("seed {d}, step {d}, op {d}, draft {s}\n", .{ seed, step, op, app.view.editor.text.items });
        switch (op) {
            0 => {
                const cols = random.intRangeAtMost(u16, 22, 74);
                const rows = random.intRangeAtMost(u16, 10, 22);
                try fast.resize(cols, rows);
                try full.resize(cols, rows);
            },
            1 => app.view.editor.clear(),
            2 => try handleKey(&app, .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }),
            3...9 => {
                const codes = [_]u21{ vaxis.Key.left, vaxis.Key.right, vaxis.Key.home, vaxis.Key.end, vaxis.Key.delete, vaxis.Key.backspace, vaxis.Key.backspace };
                try handleKey(&app, .{ .codepoint = codes[op - 3] });
            },
            else => {
                const samples = [_][]const u8{ "é", "界", "🐟", "é", " ", "a", "/", "m", "o", "abcdefghij" };
                const text = samples[random.uintLessThan(usize, samples.len)];
                try handleKey(&app, .{ .codepoint = try std.unicode.utf8Decode(text[0..try std.unicode.utf8ByteSequenceLength(text[0])]), .text = text });
            },
        }
        if (app.composer_edited and try drawing.renderEdit(&app, &fast.vx, &fast.output.writer, before)) {
            edits += 1;
        } else {
            try draw(&app, &fast.vx, arena);
            try fast.vx.render(&fast.output.writer);
        }
        full.vx.queueRefresh();
        try draw(&app, &full.vx, arena);
        try full.vx.render(&full.output.writer);
        const actual = try fast.snapshot(arena);
        const expected = try full.snapshot(arena);
        try std.testing.expectEqual(expected.cursor_vis, actual.cursor_vis);
        try std.testing.expectEqual(expected.cursor, actual.cursor);
        try std.testing.expectEqual(expected.cursor_shape, actual.cursor_shape);
        for (expected.buf, actual.buf, 0..) |want, got, i| {
            errdefer std.debug.print("cell ({d},{d})\n", .{ i % expected.width, i / expected.width });
            try std.testing.expectEqualStrings(want.char.grapheme, got.char.grapheme);
            try std.testing.expectEqual(want.char.width, got.char.width);
            try std.testing.expect(want.style.eql(got.style));
        }
    }
    try std.testing.expect(edits > 200 and edits < 500);
}
