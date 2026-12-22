//! TUI client: libvaxis. Modal editor with durable session multiplexing.
//! See docs/ARCHITECTURE.md §8 for the target layout; splits/session picker
//! land in M4. This client is a pure protocol consumer: attach.Conn in,
//! blocks out. Deltas are ephemeral; finalized blocks replace them.
//!
//! Layout:
//!   ┌─ permanent clickable root-session tab strip ─┐
//!   ├─ session view: blocks, streaming region ─────┤
//!   ├─ prompt panel (3-10 lines, grows with content) ┤
//!   └─ status: state · model · tokens · ctx ───────┤
//!
//! Keys:
//!   insert:  type → input; Enter send; Shift+Enter/Alt+Enter/Ctrl+J newline;
//!            Up/Down move lines or walk history at the edges;
//!            Ctrl+R fuzzy-searches authored input history;
//!            readline/macOS movement and deletion chords are supported;
//!            Esc → normal (draft survives); Ctrl+C interrupts active work
//!   normal:  ? shortcuts; Esc/i insert; j/k scroll; g/G top/bottom; gs screensaver
//!            (Ctrl+Backspace: the orb, from any mode);
//!            / searches this transcript; </> or Left/Right switch tabs; q quit
//!   global:  Ctrl+N creates a session; Ctrl+D archives at an empty prompt;
//!            Ctrl+W starts a pane command there or in normal mode;
//!            Alt+S copies a screenshot of the window to the clipboard (macOS);
//!            Ctrl+L clears/redraws and returns to bottom;
//!            Ctrl+T toggles the expanded tool transcript;
//!            Alt/Option+Left/Right cycles tabs (moves by word while a draft is
//!            being edited); Alt/Option+1..9 jumps to a tab
//!   approval pending: y approve, n deny (both modes, input empty)
//!   commands: /model <m>, /effort <level>, /cwd <path>, /search <query>, /animate <effect>,
//!             /screensaver [effect], /new, /reset, /compact, /archive, /reboot [--build], /help,
//!             /quit (aliases /exit, /detach — sessions keep running in the daemon),
//!             /shutdown [--force] (quit and stop the daemon)
//!   shortcuts: ! <command> (local shell command), bare ! (interactive shell),
//!              !c (copy last reply), !co (copy last full tool output), !rb [client|both] / !rbc (scoped rebuild),
//!              !s [effect] (screensaver)
//!   paste:   bracketed paste; large pastes become [paste #N: X lines]
//!            chips, expanded into the message on send.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const build_options = @import("build_options");
const vaxis = @import("vaxis");

const proto = @import("../core/proto.zig");
const guest_auth = @import("../core/guest.zig");
const block = @import("../core/block.zig");
const config = @import("../core/config.zig");
const session_handle = @import("../core/session_handle.zig");
const attach = @import("attach.zig");
const session_file = @import("session_file.zig");
const initial_session = @import("initial_session.zig");
const voice = @import("../core/voice.zig");
const mic = @import("mic.zig");
const agent_message = @import("../core/agent_message.zig");
const transcript_images = @import("transcript_images.zig");
const Editor = @import("editor.zig");
const effects = @import("effects.zig");
const daybreak = @import("daybreak.zig");
const daemon_dispatch = @import("daemon_dispatch.zig");
const voice_ui = @import("voice_ui.zig");

/// `/screensaver daybreak cycle` or `… <hour>`: preview the sky instead of
/// following the real sun.
pub const SkyOverride = union(enum) { cycle, hour: f32 };
const media = @import("media.zig");
const render = @import("render.zig");
const top_view = @import("top.zig");
const pane_ui = @import("pane_ui.zig");
const shell_tab = @import("shell_tab.zig");
const workspace_file = @import("workspace.zig");
const local_shell = @import("local_shell.zig");
const daemon_lines = @import("daemon_lines.zig");
const DaemonLines = daemon_lines.DaemonLines;
const screenshot = @import("screenshot.zig");
const log_gate = @import("../core/log_gate.zig");
const shell_images = @import("shell_images.zig");
const markdown = @import("markdown.zig");
const layout_mod = @import("layout.zig");
const commands = @import("commands.zig");
const keys = @import("keys.zig");
const drawing = @import("draw.zig");
const setup_mod = @import("setup.zig");
const search_mod = @import("search.zig");
const session_view = @import("session_view.zig");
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
const terminal_osc = @import("terminal_osc.zig");

/// SQLite remains the scrollback owner. The TUI holds only a bounded window,
/// paging in either direction as the viewport reaches an edge.
pub const initial_replay_blocks: u32 = 96;
const tui_attach: proto.TuiAttach = .{
    .tail_limit = initial_replay_blocks,
    .prompt_history_limit = Editor.max_history_entries,
};
pub const history_window_blocks: usize = 384;
// Keep the divergence plumbing available while showing only the branch.
pub const show_git_divergence = false;

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    mouse_leave,
    focus_in,
    focus_out,
    color_report: vaxis.Color.Report,
    winsize: vaxis.Winsize,
    /// Animation clock; posted only while a turn is running.
    tick,
    /// Pasted text, gpa-owned (handler frees): an OSC 52 clipboard reply,
    /// or a bracketed paste collected between paste_start and paste_end.
    paste: []const u8,
    /// Bracketed paste markers. vaxis reports the pasted text in between as
    /// ordinary key presses; they are collected into one `paste`.
    paste_start,
    paste_end,
    /// The daemon sent lines (or its reader stopped): they wait in
    /// DaemonLines, which the main loop pumps with keys first.
    daemon_ready,
    /// Reconnect worker verdict: a fresh handshaked Conn to adopt, or null
    /// when every attempt failed and the TUI should quit like before.
    reconnected: struct { app: *App, conn: ?*attach.Conn },
    /// Kitty-protocol key release (report_events); only the voice
    /// push-to-talk key acts on releases, everything else ignores them.
    key_release: vaxis.Key,
    /// Voice worker verdicts (transcription and model-download threads).
    voice: VoiceEvent,
    /// A frame of streamed-text pacing (every 16 ms while rows wait).
    stream_frame,
    /// A screenshot thread's verdict.
    screenshot: screenshot.Outcome,
};

pub const VoiceEvent = union(enum) {
    /// Cleaned transcript (gpa-owned; handler frees) for the composer.
    transcript: []u8,
    /// Static human-readable failure.
    stt_failed: []const u8,
    /// A recording for the daemon's machine to transcribe (`--remote`);
    /// gpa-owned audio, handler frees.
    clip: []u8,
    /// The microphone delivered its first audio: speech is captured now.
    listening,
    download_done,
    download_failed: []const u8,
};

pub const Mode = enum { insert, normal };

pub const transient_animation_frames: usize = 180;
pub const fast_transient_animation_frames: usize = transient_animation_frames * 2;

const TopView = struct {
    selected_sid: ?u64 = null,
    /// Null selects the session row; otherwise selects this position in the
    /// session's parent-before-child live activity order.
    selected_activity: ?usize = null,
    selected_fallback: usize = 0,
    scroll_top: usize = 0,
    inspecting_activity: bool = false,
    /// Number of output lines scrolled back from the live bottom.
    activity_output_scroll: usize = 0,
    confirm_kill: ?u64 = null,
};

const ActivitySnapshot = struct {
    arena: std.heap.ArenaAllocator,
    items: []const proto.GuestActivity,

    fn deinit(self: *ActivitySnapshot) void {
        self.arena.deinit();
    }
};

pub const RebuildScope = enum { none, attached, client, both };

pub const RebootRequest = struct {
    requested: bool = false,
    rebuild: RebuildScope = .none,
    force: bool = false,
};

const ComposerCommand = commands.ComposerCommand;

const composer_commands = commands.composer_commands;

const CommandSuggestion = commands.CommandSuggestion;

pub const PickerKind = enum {
    navigator,
    model,
    meditation_model,
    effort,
    session,
    search_prompt,
    search,
    council,
    council_list,
    voice_engine,
    voice_mode,
    setup_provider,

    pub fn isModel(kind: PickerKind) bool {
        return kind == .model or kind == .meditation_model;
    }

    pub fn usesCatalog(kind: PickerKind) bool {
        return kind.isModel() or kind == .council or kind == .effort;
    }
};

const SetupProvider = setup_mod.SetupProvider;
pub const SetupPrompt = setup_mod.SetupPrompt;

pub const setup_provider_items = setup_mod.setup_provider_items;

pub const SetupReadiness = setup_mod.SetupReadiness;

const OtelCommand = commands.OtelCommand;

pub const council_done_item = "Done";

/// Baked display lines for blocks of completed turns. Line contents point
/// into `arena_state` (derived strings) or App-owned block text; both stay
/// valid until reset. Keyed by width/transcript-toggle plus an epoch the
/// App bumps whenever existing blocks mutate or the session switches.
pub fn reconcilePendingEcho(
    blocks: []RenderBlock,
    kind: block.BlockKind,
    text: []const u8,
    seq: u64,
    turn_id: u64,
    timestamp_ms: i64,
) bool {
    for (blocks, 0..) |*rendered, index| {
        if (rendered.pending_echo and (rendered.kind == .user_msg or rendered.kind == .steer) and
            (kind == .user_msg or kind == .steer) and seq > rendered.pending_after_seq and
            std.mem.eql(u8, rendered.text, text))
        {
            rendered.pending_echo = false;
            rendered.kind = kind;
            rendered.pending_request_id = 0;
            rendered.pending_prior_state = null;
            rendered.seq = seq;
            rendered.turn_id = turn_id;
            rendered.timestamp_ms = timestamp_ms;
            // Delivery can follow intervening tool output. Keep durable
            // order identical to replay, rather than freezing submit order.
            const delivered = rendered.*;
            std.mem.copyForwards(RenderBlock, blocks[index .. blocks.len - 1], blocks[index + 1 ..]);
            blocks[blocks.len - 1] = delivered;
            return true;
        }
    }
    return false;
}

/// The daemon's queue, whole: its entries replace the ones shown before, and
/// stand in for this client's own optimistic sends they list. Optimistic sends
/// not listed yet (still in flight) stay until acknowledged or rejected.
pub fn replaceQueuedEntries(
    gpa: std.mem.Allocator,
    entries: *std.ArrayList(layout_mod.QueuedEntry),
    items: []const proto.QueuedInput,
    last_seq: u64,
    stream_rows: usize,
    now_ms: i64,
) void {
    // Match by daemon id first. Only the remaining slots can acknowledge
    // optimistic echoes, including repeated messages with identical text.
    const Position = struct {
        anchor: layout_mod.QueuedEntry.Anchor,
        timestamp_ms: i64,
        immediate: bool,
    };
    const positions = gpa.alloc(?Position, items.len) catch return;
    defer gpa.free(positions);
    @memset(positions, null);
    for ([_]bool{ false, true }) |optimistic| {
        var i: usize = 0;
        while (i < entries.items.len) {
            const entry = &entries.items[i];
            if ((entry.id == 0) != optimistic) {
                i += 1;
                continue;
            }
            for (items, positions) |item, *pos| {
                if (pos.* != null) continue;
                if (optimistic) {
                    if (entry.image_count != item.input.attachments.len or
                        !std.mem.eql(u8, entry.text, queuedText(item.input))) continue;
                } else if (item.id != entry.id) continue;
                pos.* = .{ .anchor = entry.anchor, .timestamp_ms = entry.timestamp_ms, .immediate = entry.immediate };
                break;
            } else if (optimistic) {
                i += 1;
                continue;
            }
            entry.deinit(gpa);
            _ = entries.orderedRemove(i);
        }
    }
    for (items, positions) |item, position| {
        const pos = position orelse Position{
            .anchor = .{ .seq = last_seq, .stream_rows = stream_rows },
            .timestamp_ms = now_ms,
            .immediate = false,
        };
        const text = gpa.dupe(u8, queuedText(item.input)) catch return;
        const label = if (item.input.from) |from|
            gpa.dupe(u8, from) catch {
                gpa.free(text);
                return;
            }
        else if (item.input.attachments.len > 0)
            layout_mod.mediaLabel(gpa, item.input.attachments) catch {
                gpa.free(text);
                return;
            }
        else
            gpa.dupe(u8, "") catch {
                gpa.free(text);
                return;
            };
        entries.append(gpa, .{
            .id = item.id,
            .text = text,
            .label = label,
            .image_count = item.input.attachments.len,
            .from_agent = item.input.from != null,
            .sent = item.sent,
            .immediate = pos.immediate,
            .anchor = pos.anchor,
            .after_seq = last_seq,
            .timestamp_ms = pos.timestamp_ms,
        }) catch {
            gpa.free(text);
            gpa.free(label);
            return;
        };
    }
}

/// What a queued input shows: what was typed (or the sender's words).
fn queuedText(input: block.Input) []const u8 {
    return input.display_text orelse input.text;
}

fn queueHas(items: []const proto.QueuedInput, id: u64) bool {
    for (items) |item| if (item.id == id) return true;
    return false;
}

/// The newest queued entry that can still be edited or cancelled. One the
/// agent already took (`sent`) or that has no daemon id yet cannot be unqueued.
pub fn newestCancellableQueued(entries: []const layout_mod.QueuedEntry) ?*const layout_mod.QueuedEntry {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        if (entries[i].id != 0 and !entries[i].sent) return &entries[i];
    }
    return null;
}

fn hasOptimisticQueued(entries: []const layout_mod.QueuedEntry) bool {
    for (entries) |entry| if (entry.id == 0) return true;
    return false;
}

/// Drop at most one queued entry matching a newly delivered durable steer or
/// user message so the pinned card dissipates immediately even before the
/// follow-up `.queued` snapshot arrives. Only matches blocks newer than the
/// entry's `after_seq` frontier so older replays cannot consume fresh input.
fn consumeQueuedEntry(
    gpa: std.mem.Allocator,
    entries: *std.ArrayList(layout_mod.QueuedEntry),
    text: []const u8,
    seq: u64,
) void {
    // Prefer a sent entry, then an optimistic echo, then any matching entry.
    for (entries.items, 0..) |*entry, i| {
        if (entry.sent and seq > entry.after_seq and std.mem.eql(u8, entry.text, text)) {
            entry.deinit(gpa);
            _ = entries.orderedRemove(i);
            return;
        }
    }
    for (entries.items, 0..) |*entry, i| {
        if (entry.id == 0 and seq > entry.after_seq and std.mem.eql(u8, entry.text, text)) {
            entry.deinit(gpa);
            _ = entries.orderedRemove(i);
            return;
        }
    }
    for (entries.items, 0..) |*entry, i| {
        if (seq > entry.after_seq and std.mem.eql(u8, entry.text, text)) {
            entry.deinit(gpa);
            _ = entries.orderedRemove(i);
            return;
        }
    }
}

fn acknowledgeInputInQueued(entries: []layout_mod.QueuedEntry, request_id: u64) bool {
    for (entries) |*entry| {
        if (entry.request_id != request_id) continue;
        entry.request_id = 0;
        return true;
    }
    return false;
}

fn rejectInputInQueued(
    gpa: std.mem.Allocator,
    entries: *std.ArrayList(layout_mod.QueuedEntry),
    request_id: u64,
) ?RejectedInput {
    for (entries.items, 0..) |*entry, i| {
        if (entry.request_id != request_id) continue;
        const rejected = RejectedInput{
            .prior_state = null,
            .text = gpa.dupe(u8, entry.text) catch return null,
        };
        entry.deinit(gpa);
        _ = entries.orderedRemove(i);
        return rejected;
    }
    return null;
}

fn acknowledgeInputInBlocks(blocks: []RenderBlock, request_id: u64) bool {
    for (blocks) |*rendered| {
        if (rendered.pending_request_id != request_id) continue;
        rendered.pending_request_id = 0;
        rendered.pending_prior_state = null;
        return true;
    }
    return false;
}

pub fn hasPendingInput(blocks: []const RenderBlock) bool {
    for (blocks) |rendered| if (rendered.pending_echo) return true;
    return false;
}

const RejectedInput = struct {
    prior_state: ?proto.SessionState,
    text: []u8,
};

fn rejectInputInBlocks(
    gpa: std.mem.Allocator,
    blocks: *std.ArrayList(RenderBlock),
    request_id: u64,
) ?RejectedInput {
    for (blocks.items, 0..) |*rendered, i| {
        if (rendered.pending_request_id != request_id) continue;
        const rejected = RejectedInput{
            .prior_state = rendered.pending_prior_state,
            .text = gpa.dupe(u8, rendered.text) catch return null,
        };
        rendered.deinit(gpa);
        _ = blocks.orderedRemove(i);
        return rejected;
    }
    return null;
}

const PendingApproval = session_view.PendingApproval;

pub const SessionSummary = struct {
    sid: u64,
    parent_sid: ?u64,
    kind: proto.SessionKind,
    title: []u8,
    title_locked: bool = false,
    cwd: []u8,
    model: []u8,
    effort: proto.ReasoningEffort,
    state: proto.SessionState,
    pause: proto.PauseState = .none,
    created_at: i64,
    /// Place in the tab strip; 0 = never moved (see rootTabPrecedes).
    tab_order: i64 = 0,
    label: []u8,
    /// Effective shell-sandbox state (session toggle AND verified backend).
    sandboxed: bool,
    /// Whether managed tools enforce the loaded hostname policy.
    network_filtering: bool,
    /// Approval mode is "auto" (/permissions full) for this session.
    full_access: bool,
    plan_mode: bool,
    usage_credits: bool,
    /// The guest server process serving the session (`muse serve`); 0 when none.
    guest_pid: u32 = 0,
    /// Non-zero while the session is a shell (`!!`).
    shell_id: u64 = 0,
    shell_running: ?bool = null,
    /// "$ name" tab label of a shell session; empty otherwise.
    shell_label: []u8 = &.{},
    /// Where a shell session's shell is now; empty otherwise.
    shell_cwd: []u8 = &.{},

    fn deinit(self: *SessionSummary, gpa: std.mem.Allocator) void {
        gpa.free(self.title);
        gpa.free(self.cwd);
        gpa.free(self.model);
        gpa.free(self.label);
        gpa.free(self.shell_label);
        gpa.free(self.shell_cwd);
    }
};

pub const OwnedCouncil = struct {
    name: []u8,
    models: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *OwnedCouncil, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        for (self.models.items) |model| gpa.free(model);
        self.models.deinit(gpa);
    }
};

pub const tab_bar_height: usize = 1;
pub const tab_label_max_cells: usize = 24;

pub const TabActivity = enum {
    idle,
    paused,
    done,
    running,
    err,
    approval,
};

const TabHit = struct {
    host: ?*Host = null,
    local_id: ?u64 = null,
    start_col: usize,
    end_col: usize,
    sid: u64,

    fn contains(self: TabHit, col: usize) bool {
        return col >= self.start_col and col < self.end_col;
    }
};

/// Mouse intent is separate from tab geometry so a context menu can be added
/// later without changing hit testing or the renderer's layout contract.
pub const TabMouseAction = enum { activate, context_menu };

/// Click target for the status bar's `ctx %` gauge (first click arms
/// `compact?`, second click compacts — matching the web companion).
pub const CtxHit = struct {
    row: usize,
    start_col: usize,
    end_col: usize,

    pub fn contains(self: CtxHit, row: usize, col: usize) bool {
        return row == self.row and col >= self.start_col and col < self.end_col;
    }
};

pub const TabLayoutItem = struct {
    mark: []const u8 = "",
    host: ?*Host = null,
    local_id: ?u64 = null,
    sid: u64,
    index: usize,
    label: []const u8,
    activity: TabActivity,
    active: bool,
    shell: bool = false,
    x: usize,
    width: usize,
};

pub const TabLayout = struct {
    pub const Density = enum { regular, compact, tight, activity };
    density: Density = .regular,
    items: []const TabLayoutItem,
    hidden_left: bool = false,
    hidden_right: bool = false,
};

pub const PlanItemOwned = session_view.PlanItemOwned;
pub const hasUnfinishedPlan = session_view.hasUnfinishedPlan;
pub const deinitPlan = session_view.deinitPlan;
const SessionView = session_view.SessionView;
const SearchHitOwned = search_mod.SearchHitOwned;

/// Operator-pending state for the composer's vim layer. One value per App:
/// a half-typed `d2w` belongs to the keyboard, not to any session.
pub const VimState = struct {
    /// 'd'/'c'/'y' awaiting a motion or text object; pending_obj holds
    /// 'i'/'a' awaiting the object key.
    pending_op: u8 = 0,
    pending_obj: u8 = 0,
    /// Numeric prefix under construction (3w, d2w, 2dd). 0 = none.
    pending_count: usize = 0,
    /// 'f'/'t'/'F'/'T' awaiting its target character.
    pending_find: u8 = 0,
    /// vim r awaiting the replacement character.
    pending_replace: bool = false,
    /// g pressed, awaiting g/t/T (gg top, gt/gT session cycling).
    pending_g: bool = false,
    /// Last f/t/F/T for ; and , repeats.
    last_find_kind: u8 = 0,
    last_find_ch: u8 = 0,
};

/// Provider onboarding is a client-side draft backed by daemon-owned
/// persistence. Only the credential field is masked, and it is scrubbed
/// immediately after setup_apply is encoded. One value per App.
pub const SetupState = struct {
    readiness: SetupReadiness = .{},
    readiness_known: bool = false,
    auto_selected: bool = false,
    provider: ?SetupProvider = null,
    prompt: SetupPrompt = .none,
    required: bool = false,
    replace_empty_session: bool = false,
    status_pending: bool = false,
    apply_pending: bool = false,
    provider_name: std.ArrayList(u8) = .empty,
    base_url: std.ArrayList(u8) = .empty,
    api_key_env: std.ArrayList(u8) = .empty,
    credential: std.ArrayList(u8) = .empty,
};

/// Inline readline-style reverse history search. The editor shows the current candidate while these buffers preserve the original draft and collect the query independently of the candidate text.
pub const HistorySearchState = struct {
    /// Inline readline-style reverse history search. The editor shows the
    /// current candidate while these buffers preserve the original draft and
    /// collect the query independently of the candidate text.
    active: bool = false,
    query: std.ArrayList(u8) = .empty,
    draft: std.ArrayList(u8) = .empty,
    draft_cursor: usize = 0,
    match: ?usize = null,
};

/// Durable transcript-search results and the viewport positioning a selected hit still needs.
pub const SearchState = struct {
    /// Durable transcript-search results. Labels are separate so the generic
    /// picker can filter them without knowing search metadata.
    hits: std.ArrayList(SearchHitOwned) = .empty,
    labels: std.ArrayList([]const u8) = .empty,
    scope_sid: u64 = 0,
    pending: bool = false,
    all_hosts: bool = false,
    waiting: usize = 0,
    cursor: usize = 0,
    /// Non-zero while a centered search replay still needs viewport
    /// positioning after its durable pages arrive.
    target_seq: u64 = 0,
    highlight_line: ?usize = null,
    /// A shell session searches its own transcript rows (the live terminal
    /// is not durable yet): matching absolute line indices, oldest first.
    line_hits: std.ArrayList(usize) = .empty,
};

pub const App = struct {
    hover_mouse: ?vaxis.Mouse = null,
    gpa: std.mem.Allocator,
    io: Io,
    conn: *attach.Conn,
    environ: ?*const std.process.Environ.Map = null,
    /// Event loop handle for worker threads spawned from App methods
    /// (voice transcription/download); set once in run().
    loop: ?*vaxis.Loop(Event) = null,
    /// Mouse protocols carry Ctrl but not Command/Super. Kitty keyboard events
    /// let us bridge that modifier to the following mouse press.
    link_super_held: bool = false,
    pressed_file_link: std.ArrayList(u8) = .empty,
    file_copy_pending: bool = false,
    voice_rt: VoiceRt = .{},
    /// The focused session's complete client-side view. Everything that is
    /// per-session lives there so a switch (or, later, a second pane) moves
    /// one value instead of a field list.
    pane_rect: ?@import("panes.zig").Rect = null,
    pane_images: ?struct { transcript: []const shell_images.Want, shell: []const shell_images.Want } = null,
    catalog_ready: bool = false,
    pane_prefix: bool = false,
    pane_request: ?pane_ui.Pending = null,
    view: SessionView,

    mode: Mode = .insert,
    /// Terminal size (updated on every winsize event); columns drive editor
    /// movement and rows size viewport-relative client animations.
    term_cols: usize = 80,
    term_rows: u16 = 24,
    /// Used only to render cwd with a compact ~/ prefix.
    home: std.ArrayList(u8) = .empty,
    /// Borrowed from the active connection; refreshed on reconnect.
    daemon_hostname: []const u8 = "",
    git_cwd: std.ArrayList(u8) = .empty,
    git_label: std.ArrayList(u8) = .empty,
    git_supported: bool = false,
    pause_supported: bool = false,
    git_sid: u64 = 0,
    git_next_poll_ms: i64 = 0,
    /// Selector overlay: null = closed; value = highlighted index into the
    /// filtered model or effort list (see pickerItems).
    picker: ?usize = null,
    model_rows: ?struct { bounds: @import("panes.zig").Rect, first: usize, total: usize } = null,
    model_scroll: usize = 0,
    navigator: @import("navigator.zig").Navigator = .{},
    picker_kind: PickerKind = .model,
    /// Full-screen live session overview and switcher.
    top_view: ?TopView = null,
    /// Compact normal-mode shortcut reference opened with `?`.
    shortcut_help: bool = false,
    /// Council detail overlay. The name is owned so daemon cache refreshes do
    /// not invalidate an open detail view.
    council_detail_name: std.ArrayList(u8) = .empty,
    /// Only plain editor operations can redraw without the transcript.
    composer_edited: bool = false,
    /// Highlighted row in the command/shortcut autocomplete menu. The menu
    /// itself is derived from editor text and therefore needs no open flag.
    command_selection: usize = 0,
    /// Explicit directory selection, tied to this exact draft/session/cursor.
    cwd_menu_selection: ?u64 = null,
    cwd_completion_key: ?u64 = null,
    cwd_completion_request: u64 = 0,
    cwd_completion_ready: bool = false,
    cwd_completion_arena: ?std.heap.ArenaAllocator = null,
    cwd_completion_matches: []const []const u8 = &.{},
    cwd_completion_waiting_key: ?vaxis.Key = null,
    /// Type-to-filter query while the picker is open.
    picker_filter: std.ArrayList(u8) = .empty,
    /// Provider onboarding draft; see setup.zig.
    setup: SetupState = .{},
    /// Process-local OTLP setup. The endpoint survives only until the masked
    /// header entry is submitted or cancelled; neither value enters history.
    otel_endpoint: std.ArrayList(u8) = .empty,
    otel_header_prompt: bool = false,
    /// Ctrl+R reverse history search over authored prompts; see search.zig.
    history_search: HistorySearchState = .{},
    /// Durable transcript search state; see search.zig.
    search: SearchState = .{},
    /// Council editor state. The draft survives filter changes and is sent
    /// atomically only when the Done row is chosen; Esc discards it.
    council_edit_name: std.ArrayList(u8) = .empty,
    council_edit_models: std.ArrayList([]u8) = .empty,
    /// Full model catalog from the daemon (owned copies). Empty until
    /// model_list_result arrives; picker falls back to cfg.model_favorites.
    catalog: std.ArrayList([]u8) = .empty,
    effort_arena: std.heap.ArenaAllocator.State = .init,
    catalog_efforts: []const EffortChoices = &.{},
    pending_effort: ?struct { sid: u64, model_hash: u64, value: proto.ReasoningEffort } = null,
    /// True while a model_list request is in flight for the picker.
    catalog_loading: bool = false,
    /// Optional provider-published pricing keyed by model id. Model strings
    /// are separately owned so legacy model-list replies remain valid.
    catalog_pricing: std.ArrayList(proto.ModelPricing) = .empty,
    meditation_model: std.ArrayList(u8) = .empty,
    /// Client/daemon build mismatch detected at attach: shown in the startup
    /// notice AND kept on the welcome card, which cannot be clobbered by the
    /// next transient notice.
    build_mismatch: bool = false,
    /// Handshake facts cached for the welcome card — the draw path must
    /// never dereference conn (tests render with conn = undefined).
    welcome_daemon_version: [64]u8 = undefined,
    welcome_daemon_version_len: usize = 0,
    welcome_sandbox: bool = false,
    welcome_dnsblock_rules: u64 = 0, // 0 = filtering off
    /// Live lightweight session catalog from session_watch. Labels back the
    /// existing fuzzy picker; full view state lives in saved_views.
    sessions: std.ArrayList(SessionSummary) = .empty,
    session_labels: std.ArrayList([]const u8) = .empty,
    /// Titles by id, so a session tool's row names its target. Rebuilt
    /// with the catalog; `session_names` hashes them so a rename or a new
    /// session re-lays out the transcript and a state change does not.
    session_refs: std.ArrayList(layout_mod.SessionRef) = .empty,
    session_names: u64 = 0,
    /// Catalog indices in strip order. Focus and activity stay live.
    root_tabs: std.ArrayList(usize) = .empty,
    /// Monotonic catalog of active and archived ids, seeded before entering
    /// the TUI. It lets visible handles remain globally unambiguous even
    /// though session_watch intentionally omits archived rows.
    known_session_ids: std.ArrayList(u64) = .empty,
    /// Inactive sessions keep their complete view without remaining
    /// subscribed to their block streams. Moving a view in and out of App is
    /// allocation-free after the first visit.
    saved_views: std.AutoHashMapUnmanaged(u64, *SessionView) = .empty,
    /// Small per-session preference survives eviction of the transcript cache.
    expanded_transcripts: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Catalog-level guest work. Unlike cached transcripts, this contains
    /// every watched session so Ctrl+S can inspect background activity.
    guest_activities: std.AutoHashMapUnmanaged(u64, ActivitySnapshot) = .empty,
    saved_view_clock: u64 = 0,
    background_approvals: std.AutoHashMapUnmanaged(u64, PendingApproval) = .empty,
    /// Root tabs whose most recent turn completed while they were not
    /// focused. The green check is an unread affordance, not durable state.
    unread_completions: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Council cache from the daemon (durable config); refreshed by every
    /// council_list_result. Names and models are gpa-owned.
    councils: std.ArrayList(OwnedCouncil) = .empty,
    /// The next council_list_result follows a mutating command: summarize it.
    council_notice_pending: bool = false,
    /// Open the council picker when the requested list refresh arrives.
    council_list_pending: bool = false,
    recent_sessions: std.ArrayList(u64) = .empty,
    recent_cursor: usize = 0,
    /// Click targets from the most recently rendered tab strip. The entries
    /// contain no behavior, leaving room for button-specific actions later.
    tab_hits: std.ArrayList(TabHit) = .empty,
    /// Click target for the status bar's `ctx %` segment from the latest frame.
    ctx_hit: ?CtxHit = null,
    quotas: proto.QuotaCache = .initFill(null),
    approval_hit: ?CtxHit = null,
    approval_sid: u64 = 0,
    /// Session currently armed for click-to-compact (`compact?` in the status
    /// bar) and the wall-clock ms when the arm expires (0 = disarmed).
    compact_armed_sid: u64 = 0,
    compact_armed_deadline_ms: std.atomic.Value(i64) = .init(0),
    /// Last OSC 2 title sent, avoiding redundant terminal writes between
    /// state changes and animation frames.
    terminal_title: std.ArrayList(u8) = .empty,
    /// Terminal-level state follows the focused view. These caches prevent
    /// frame-rate OSC traffic and make future pane focus the only owner swap.
    terminal_cwd: std.ArrayList(u8) = .empty,
    terminal_restore_cwd: std.ArrayList(u8) = .empty,
    terminal_progress: ?terminal_osc.Progress = null,
    terminal_progress_percent: u8 = 0,
    /// Progress shell programs report (OSC 9;4), by session.
    shell_progress: std.AutoHashMapUnmanaged(u64, ShellProgress) = .empty,
    terminal_focused: bool = true,
    presence_last_sent_ms: i64 = 0,
    presence_last_activity_ms: i64 = 0,
    recaps_supported: bool = false,
    meditating: bool = false,
    presence_reported_active: bool = false,
    web_view: bool = false,
    web_available: bool = false,
    web_text: std.ArrayList(u8) = .empty,
    web_scroll: usize = 0,
    web_poll_ms: i64 = 0,
    terminal_theme: terminal_osc.Theme = .{},
    notification_sid: u64 = 0,
    notification_title: std.ArrayList(u8) = .empty,
    notification_body: std.ArrayList(u8) = .empty,
    /// Text ready for the event loop to send through OSC52. Blob responses
    /// arrive in the daemon reader path, where the terminal writer is not
    /// available, so `!c` stages the bytes here for the next frame.
    clipboard_pending: std.ArrayList(u8) = .empty,
    /// What `!c` is copying ("read_file docs/FOO.md"); folded transcripts
    /// hide the source block, so the notice must identify it.
    clipboard_desc: std.ArrayList(u8) = .empty,
    /// `!c` asked for the last reply; the frame loop renders and copies it.
    reply_copy_pending: bool = false,
    /// Top tab strip ([ui] tab_bar; /config tabbar toggles + persists).
    /// Hiding the bar only removes CHROME: alt+N, alt+arrows, gt/gT, </> keep working.
    show_tab_bar: bool = true,
    /// [ui] bell: ring the terminal when a NON-focused session parks on an
    /// approval. The one out-of-band signal; everything else stays quiet.
    bell_enabled: bool = true,
    bell_pending: bool = false,
    /// [ui] stream_pacing: reveal a streaming reply row by row at 60 fps.
    /// Off, every finished line shows the moment it arrives.
    stream_pacing: bool = false,
    /// [ui] brief_agent_replies: a turn another session starts ends with one
    /// short line for the user. The daemon words the message; this mirrors it.
    brief_replies: bool = true,
    /// Scroll offset of the `?` help panel (rows are static + generated).
    help_scroll: usize = 0,
    /// Wall-clock ms after which the status notice clears itself. Read by
    /// the animation thread so an idle TUI still gets the tick that clears
    /// it; 0 = nothing pending.
    notice_deadline_ms: std.atomic.Value(i64) = .init(0),
    /// Ctrl+L asks the event loop to invalidate libvaxis's previous-screen
    /// cache so the next render repaints every terminal cell.
    refresh_requested: bool = false,
    ui_animation: ?effects.Kind = null,
    ui_animation_frame: usize = 0,
    effect_engine: ?effects.Engine = null,
    /// A screenshot being painted; joined when it reports.
    screenshot_thread: ?std.Thread = null,
    /// Alt+S or /screenshot: capture the next rendered frame.
    screenshot_request: ?screenshot.Mode = null,
    /// The orb uses the 60 Hz presentation tier, not the 30 Hz effect tier.
    fast_effect_active: std.atomic.Value(bool) = .init(false),
    /// Terminal capability from queryTerminal; pixel effects need it and
    /// otherwise start as their cell fallback.
    kitty_graphics: bool = false,
    /// Precedes Marlin commands in a shell session ([ui] shell_prefix).
    shell_prefix: shell_tab.Prefix = .default,
    /// The prefix was pressed; the next key is a command.
    shell_prefix_pending: bool = false,
    /// Kitty images of shell sessions currently on the host terminal.
    shell_images: shell_images.Display = .{},
    /// Inline transcript images: fetched once, placed every frame.
    images: transcript_images.Cache = .{},
    image_display: shell_images.Display = .withBase(shell_images.transcript_first_id),
    /// Image rows this frame's draw put on screen.
    image_rows: std.ArrayList(ImageRow) = .empty,
    /// Lowest screen row covered by a bottom overlay (command menu / shell
    /// composer) during this frame's draw; Kitty image placements clip above it.
    image_clip_row: u16 = std.math.maxInt(u16),
    /// The transcript image opened full size by a click (its blob hash);
    /// empty when none is. Any click or key closes it.
    image_view: [128]u8 = undefined,
    image_view_len: usize = 0,
    /// blob_get requests in flight, in order: an image hash, or null for
    /// a clipboard copy. A "blob" error answers the oldest.
    blob_requests: std.ArrayList(?[]const u8) = .empty,
    /// Cell size in pixels from the winsize report (0 = unknown).
    cell_px_w: u32 = 0,
    cell_px_h: u32 = 0,
    /// Where the machine is, for daybreak's sun; resolved on first use.
    sky_observer: ?daybreak.Observer = null,
    /// `/screensaver daybreak cycle` or `… 18.5`: preview the sky instead of
    /// following the real sun. Cleared by a start without the argument.
    sky_override: ?SkyOverride = null,
    screensaver_active: bool = false,
    screensaver_kind: effects.Kind = .matrix,
    screensaver_timeout_ms: u64 = 0,
    screensaver_deadline_ms: std.atomic.Value(i64) = .init(0),
    ui_animation_active: std.atomic.Value(bool) = .init(false),
    animation_active: std.atomic.Value(bool) = .init(false),
    /// Streamed rows are waiting to be revealed: frames at 60 fps.
    stream_pacing_active: std.atomic.Value(bool) = .init(false),
    cfg: config.Config = .{},
    /// Copy-mode (vim-style keyboard selection over the transcript):
    /// non-null = active. Coordinates are absolute layout lines, like the
    /// mouse selection.
    copy_cursor: ?SelectionPoint = null,
    /// Whether the pending selection is line-wise (V / bare y).
    copy_linewise: bool = false,
    /// Rendered width and text of the cursor's line, captured by draw() so
    /// $/w/b know the line without recomputing layout in the key handler.
    copy_cursor_line_width: usize = 0,
    copy_cursor_line_text: std.ArrayList(u8) = .empty,
    /// Last yanked text; p in the composer pastes it.
    yank_register: std.ArrayList(u8) = .empty,
    /// Composer vim state: operator-pending keys, counts, and find repeats.
    vim: VimState = .{},
    /// The yank register holds whole lines (dd/yy/cc/V); p pastes below.
    yank_linewise: bool = false,
    /// Transient one-line notice shown in the status bar.
    notice: std.ArrayList(u8) = .empty,
    should_quit: bool = false,
    /// Set between paste_start and paste_end: the keys of a bracketed paste
    /// are its text, not commands (a pasted newline must not submit).
    paste_collect: ?std.ArrayList(u8) = null,
    /// The last pasted key was CR, so a following LF is the same newline.
    paste_after_cr: bool = false,
    /// `/shutdown`: once the TUI is down, stop the daemon too.
    stop_daemon: bool = false,
    awaiting_new_session: bool = false,
    reset_after_new_session: bool = false,
    pending_new_session_request_id: u64 = 0,
    pending_new_cwd: std.ArrayList(u8) = .empty,
    /// Set by /reboot or !rb: after clean TUI teardown, run() returns this
    /// to cli.zig, which coordinates scoped builds and reattachment.
    reboot_request: RebootRequest = .{},
    saved_shell: ?workspace_file.Shell = null,
    saved_web: bool = false,
    restore_positions: std.AutoHashMapUnmanaged(u64, workspace_file.Position) = .empty,
    /// Host owns this App and all of its connections for the TUI lifetime.
    host: ?*Host = null,
    local: local_shell.Tabs = .{},
    remote_transport: bool = false,
    reconnecting: bool = false,
    /// The daemon is handing over (daemon_handover): the token to present
    /// to its successor once reconnected. Empty otherwise.
    handover_token: [64]u8 = undefined,
    handover_token_len: usize = 0,
    next_input_request_id: u64 = 1,
    /// Up or Ctrl+X asked the daemon to remove this queue entry; when
    /// `restore_to_editor` is true its `.ok` fills the composer for editing.
    unqueue_pending: struct { request_id: u64 = 0, sid: u64 = 0, queue_id: u64 = 0, restore_to_editor: bool = true } = .{},

    pub fn restorePosition(self: *App) void {
        if (self.view.history_loading) return;
        const saved = self.restore_positions.fetchRemove(self.view.sid) orelse return;
        self.view.scroll_up = saved.value.rows;
        self.view.last_total_lines = 0;
    }

    // A delayed shell catalog or web status must not take focus after input.
    fn cancelTabRestore(self: *App) void {
        self.saved_shell = null;
        self.saved_web = false;
    }

    pub fn restoreShell(self: *App) void {
        const want = self.saved_shell orelse return;
        for (self.local.catalog) |info| {
            if (info.shell_id == want.id and info.created_at_ms == want.created_at_ms) {
                self.saved_shell = null;
                self.local.select(self, info.shell_id);
                return;
            }
        }
    }

    pub fn deinit(self: *App) void {
        self.cancelPaneRequest();
        self.restore_positions.deinit(self.gpa);
        self.shell_images.deinit(self.gpa);
        self.image_display.deinit(self.gpa);
        self.images.deinit(self.gpa);
        self.image_rows.deinit(self.gpa);
        self.blob_requests.deinit(self.gpa);
        if (self.cwd_completion_arena) |*arena| arena.deinit();
        self.copy_cursor_line_text.deinit(self.gpa);
        self.yank_register.deinit(self.gpa);
        self.picker_filter.deinit(self.gpa);
        self.navigator.clear();
        self.clearSetupDraft();
        self.setup.provider_name.deinit(self.gpa);
        self.setup.base_url.deinit(self.gpa);
        self.setup.api_key_env.deinit(self.gpa);
        self.setup.credential.deinit(self.gpa);
        self.otel_endpoint.deinit(self.gpa);
        self.history_search.query.deinit(self.gpa);
        self.history_search.draft.deinit(self.gpa);
        self.clearSearchHits();
        self.search.hits.deinit(self.gpa);
        self.search.labels.deinit(self.gpa);
        self.search.line_hits.deinit(self.gpa);
        self.council_detail_name.deinit(self.gpa);
        self.clearCouncilEdit();
        self.council_edit_name.deinit(self.gpa);
        self.council_edit_models.deinit(self.gpa);
        for (self.catalog.items) |m| self.gpa.free(m);
        self.catalog.deinit(self.gpa);
        self.meditation_model.deinit(self.gpa);
        for (self.catalog_pricing.items) |pricing| self.gpa.free(pricing.model);
        self.catalog_pricing.deinit(self.gpa);
        self.effort_arena.promote(self.gpa).deinit();
        for (self.sessions.items) |*session| session.deinit(self.gpa);
        self.sessions.deinit(self.gpa);
        self.session_labels.deinit(self.gpa);
        self.session_refs.deinit(self.gpa);
        self.root_tabs.deinit(self.gpa);
        self.known_session_ids.deinit(self.gpa);
        var saved_it = self.saved_views.valueIterator();
        while (saved_it.next()) |saved| {
            saved.*.deinit(self.gpa);
            self.gpa.destroy(saved.*);
        }
        self.saved_views.deinit(self.gpa);
        self.expanded_transcripts.deinit(self.gpa);
        var activity_it = self.guest_activities.valueIterator();
        while (activity_it.next()) |snapshot| snapshot.deinit();
        self.guest_activities.deinit(self.gpa);
        self.background_approvals.deinit(self.gpa);
        self.shell_progress.deinit(self.gpa);
        self.unread_completions.deinit(self.gpa);
        self.clearCouncils();
        self.councils.deinit(self.gpa);
        self.voice_rt.deinit(self.gpa);
        if (self.effect_engine) |*engine| engine.deinit();
        if (self.screenshot_thread) |t| t.join();
        self.recent_sessions.deinit(self.gpa);
        if (self.paste_collect) |*collected| collected.deinit(self.gpa);
        self.tab_hits.deinit(self.gpa);
        self.web_text.deinit(self.gpa);
        self.terminal_title.deinit(self.gpa);
        self.terminal_cwd.deinit(self.gpa);
        self.terminal_restore_cwd.deinit(self.gpa);
        self.notification_title.deinit(self.gpa);
        self.notification_body.deinit(self.gpa);
        self.pending_new_cwd.deinit(self.gpa);
        self.local.deinit(self.gpa);
        self.pressed_file_link.deinit(self.gpa);
        self.clipboard_pending.deinit(self.gpa);
        self.clipboard_desc.deinit(self.gpa);
        self.home.deinit(self.gpa);
        self.git_cwd.deinit(self.gpa);
        self.git_label.deinit(self.gpa);
        self.notice.deinit(self.gpa);
        if (self.otel_header_prompt) self.view.editor.clearSensitive();
        self.view.deinit(self.gpa);
    }

    pub fn clearAttachments(self: *App) void {
        for (self.view.attachments.items) |*attachment| attachment.deinit(self.gpa);
        self.view.attachments.clearRetainingCapacity();
        self.view.next_attachment_id = 1;
        self.view.editor.clearImageIds();
    }

    pub fn activeAttachmentCount(self: *const App) usize {
        var count: usize = 0;
        for (self.view.attachments.items) |attachment| {
            if (attachment.id == 0 or Editor.containsImagePlaceholder(self.view.editor.text.items, attachment.id)) {
                count += 1;
            }
        }
        return count;
    }

    pub fn pruneUnreachableAttachments(self: *App) void {
        if (self.view.attachments.items.len == 0) return;
        var i: usize = 0;
        while (i < self.view.attachments.items.len) {
            const id = self.view.attachments.items[i].id;
            if (id != 0 and !self.view.editor.referencesImageId(id)) {
                var removed = self.view.attachments.orderedRemove(i);
                removed.deinit(self.gpa);
                self.view.editor.removeImageId(id);
                continue;
            }
            i += 1;
        }
        if (self.view.attachments.items.len == 0) {
            self.view.next_attachment_id = 1;
        }
    }

    pub fn addAttachment(self: *App, pending_value: media.Pending) void {
        var pending = pending_value;
        self.pruneUnreachableAttachments();
        if (self.activeAttachmentCount() >= 4) {
            pending.deinit(self.gpa);
            self.setNotice("at most four images may be attached to one message", .{});
            return;
        }
        pending.id = self.view.next_attachment_id;
        self.view.next_attachment_id += 1;
        self.view.attachments.append(self.gpa, pending) catch {
            pending.deinit(self.gpa);
            self.setNotice("could not stage image", .{});
            return;
        };
        self.view.editor.insertImagePlaceholder(pending.id);
        self.setNotice("attached {s} · {d}/4 · Ctrl+V or /attach adds another", .{
            self.view.attachments.items[self.view.attachments.items.len - 1].name,
            self.activeAttachmentCount(),
        });
    }

    pub fn attachPath(self: *App, path: []const u8) void {
        const pending = media.fromPath(self.gpa, self.io, self.view.cwd.items, path) catch |err| {
            self.setNotice("could not attach image: {s}", .{mediaErrorMessage(err)});
            return;
        };
        self.addAttachment(pending);
    }

    pub fn attachClipboard(self: *App) void {
        const pending = media.fromClipboard(self.gpa, self.io, self.environ) catch |err| {
            self.setNotice("image paste failed: {s}", .{mediaErrorMessage(err)});
            return;
        };
        self.addAttachment(pending);
    }

    /// Notices are transient by construction: they self-clear after a few
    /// seconds instead of squatting on the status bar until something else
    /// overwrites them.
    pub const notice_ttl_ms: i64 = 8_000;

    pub fn setNotice(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.notice.clearRetainingCapacity();
        self.notice.print(self.gpa, fmt, args) catch {};
        self.armNoticeExpiry(notice_ttl_ms);
    }

    pub fn armNoticeExpiry(self: *App, ttl_ms: i64) void {
        self.notice_deadline_ms.store(nowWallMs(self.io) + ttl_ms, .release);
    }

    /// Called on every tick; clears an expired notice.
    pub fn expireNotice(self: *App) void {
        const deadline = self.notice_deadline_ms.load(.acquire);
        if (deadline == 0 or nowWallMs(self.io) < deadline) return;
        self.notice_deadline_ms.store(0, .release);
        self.notice.clearRetainingCapacity();
    }

    /// How long a first click on `ctx %` stays armed as `compact?` (matches webui).
    pub const compact_arm_ttl_ms: i64 = 4_000;

    pub fn isCompactArmed(self: *const App) bool {
        return self.compact_armed_sid != 0 and
            self.compact_armed_sid == self.view.sid and
            self.compact_armed_deadline_ms.load(.acquire) != 0 and
            self.view.state != .running and
            self.view.state != .awaiting_approval;
    }

    pub fn disarmCompact(self: *App) void {
        self.compact_armed_sid = 0;
        self.compact_armed_deadline_ms.store(0, .release);
    }

    pub fn expireCompactArm(self: *App) void {
        const deadline = self.compact_armed_deadline_ms.load(.acquire);
        if (deadline == 0 or nowWallMs(self.io) < deadline) return;
        self.disarmCompact();
    }

    pub fn ctxHitAtMouse(self: *const App, m: vaxis.Mouse) bool {
        return self.statusHitAtMouse(self.ctx_hit, m);
    }

    pub fn statusHitAtMouse(self: *const App, target: ?CtxHit, m: vaxis.Mouse) bool {
        if (self.image_view_len > 0 or self.top_view != null or self.web_view) return false;
        if (m.row < 0 or m.col < 0) return false;
        const hit = target orelse return false;
        return hit.contains(@intCast(m.row), @intCast(m.col));
    }

    /// Handles a left-click on the status bar's `ctx %` gauge: first click
    /// arms `compact?` for 4s, second click sends `session_compact`.
    pub fn clickContextCompact(self: *App) void {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.disarmCompact();
            self.setNotice("cannot compact mid-turn", .{});
            return;
        }
        if (self.isCompactArmed()) {
            self.disarmCompact();
            self.conn.send(.{ .session_compact = .{ .sid = self.view.sid, .instructions = "" } }) catch return;
            self.setNotice("compacting…", .{});
            return;
        }
        self.compact_armed_sid = self.view.sid;
        self.compact_armed_deadline_ms.store(nowWallMs(self.io) + compact_arm_ttl_ms, .release);
    }

    pub fn clearHistoryBackfill(self: *App) void {
        for (self.view.history_backfill.items) |*rendered| rendered.deinit(self.gpa);
        self.view.history_backfill.clearRetainingCapacity();
    }

    fn resetWindowLayout(self: *App) void {
        // Every window change ends here; the client-only recap rejoins it,
        // and images in the new window are fetched.
        self.view.restoreRecap(self.gpa) catch {};
        self.requestWindowImages();
        self.copy_cursor = null;
        self.view.sel_anchor = null;
        self.view.sel_dragging = false;
        self.view.layout_epoch +%= 1;
        self.view.layout_cache.reset(self.gpa);
        self.view.tail_layout_cache.reset(self.gpa);
        self.view.stream_layout_cache.reset(self.gpa);
        self.view.last_total_lines = 0;
    }

    fn firstWindowSeq(self: *const App) u64 {
        for (self.view.blocks.items) |rendered| if (rendered.seq > 0) return rendered.seq;
        return 0;
    }

    fn lastWindowSeq(self: *const App) u64 {
        var i = self.view.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.view.blocks.items[i].seq > 0) return self.view.blocks.items[i].seq;
        }
        return 0;
    }

    fn dropWindowPrefix(self: *App, count: usize) void {
        const n = @min(count, self.view.blocks.items.len);
        var retained: usize = 0;
        for (self.view.blocks.items[0..n]) |*rendered| {
            if (rendered.pending_echo) {
                self.view.blocks.items[retained] = rendered.*;
                retained += 1;
            } else if (rendered.kind == .user_msg and !rendered.from_agent and
                rendered.turn_id == self.view.latestTurn())
            {
                self.view.setOutsidePrompt(self.gpa, rendered.*);
            } else rendered.deinit(self.gpa);
        }
        std.mem.copyForwards(
            RenderBlock,
            self.view.blocks.items[retained .. retained + self.view.blocks.items.len - n],
            self.view.blocks.items[n..],
        );
        self.view.blocks.items.len -= n - retained;
        self.view.history_complete = false;
    }

    fn dropWindowSuffix(self: *App, count: usize) void {
        const n = @min(count, self.view.blocks.items.len);
        const start = self.view.blocks.items.len - n;
        for (self.view.blocks.items[start..]) |*rendered| rendered.deinit(self.gpa);
        self.view.blocks.items.len = start;
        self.view.history_has_newer = true;
    }

    pub fn trimHistoryWindow(self: *App, keep_newest: bool) void {
        const excess = self.view.blocks.items.len -| history_window_blocks;
        if (excess == 0) return;
        if (keep_newest) self.dropWindowPrefix(excess) else self.dropWindowSuffix(excess);
        self.view.oldest_seq = self.firstWindowSeq();
        self.resetWindowLayout();
    }

    pub fn releaseStreamingBuffers(self: *App) void {
        self.view.releaseStreamingBuffers(self.gpa);
    }

    pub fn cacheWelcomeFacts(self: *App) void {
        self.welcome_daemon_version_len = @min(self.conn.daemon_version_len, self.welcome_daemon_version.len);
        @memcpy(
            self.welcome_daemon_version[0..self.welcome_daemon_version_len],
            self.conn.daemonVersion()[0..self.welcome_daemon_version_len],
        );
        self.welcome_sandbox = self.conn.sandbox_available;
        self.welcome_dnsblock_rules = if (self.conn.network_filtering) self.conn.network_rule_count else 0;
    }

    /// Sets build_mismatch, and names the mismatch in the notice, from the
    /// daemon's hello against this client. Runs on attach and on every
    /// reconnect, so a daemon restarted onto this build clears the warning.
    pub fn checkDaemonBuild(self: *App, own_exe_mtime_ms: ?i64) void {
        const daemon_version = self.conn.daemonVersion();
        const mismatch = buildMismatch(daemon_version, build_options.version, self.conn.daemon_exe_mtime_ms, own_exe_mtime_ms);
        self.build_mismatch = mismatch != .none;
        switch (mismatch) {
            .none => {},
            .version => if (self.remote_transport) {
                const host = self.conn.hostname();
                self.setNotice("{s} runs marlin {s} but this client is {s}", .{ if (host.len > 0) host else "the remote", daemon_version, build_options.version });
            } else {
                self.setNotice("daemon is {s} but this client is {s} — /reboot to sync", .{ daemon_version, build_options.version });
            },
            .binary => self.setNotice("daemon runs a different build than this client — /reboot to sync", .{}),
        }
    }

    pub fn setModelStr(self: *App, m: []const u8) void {
        self.view.model.clearRetainingCapacity();
        self.view.model.appendSlice(self.gpa, m) catch {};
    }

    pub fn cwdMenuKey(self: *const App) u64 {
        const seed = std.hash.Wyhash.hash(self.view.sid ^ @as(u64, @intCast(self.view.editor.cursor)), self.view.cwd.items);
        return std.hash.Wyhash.hash(seed, self.view.editor.text.items);
    }

    pub fn cwdCompletionMatches(self: *const App) []const []const u8 {
        if (!self.cwd_completion_ready or self.cwd_completion_key != self.cwdMenuKey()) return &.{};
        return self.cwd_completion_matches;
    }

    pub fn requestCwdCompletion(self: *App) void {
        const typed = commands.cwdArgument(&self.view.editor) orelse {
            self.cwd_completion_key = null;
            self.cwd_completion_waiting_key = null;
            return;
        };
        const key = self.cwdMenuKey();
        if (self.cwd_completion_key == key) return;
        self.cwd_completion_key = key;
        self.cwd_completion_ready = false;
        self.cwd_completion_waiting_key = null;
        self.cwd_menu_selection = null;
        self.command_selection = 0;
        self.cwd_completion_request +%= 1;
        self.conn.send(.{ .session_complete_cwd = .{
            .sid = self.view.sid,
            .typed = typed,
            .request_id = self.cwd_completion_request,
        } }) catch {
            self.cwd_completion_key = null;
        };
    }

    pub fn cwdMenuSelected(self: *const App) bool {
        return self.cwd_menu_selection == self.cwdMenuKey();
    }

    pub fn setCwdStr(self: *App, cwd: []const u8) void {
        self.view.setCwd(self.gpa, cwd);
    }

    /// A shell's program asked for the user: its bell rings this terminal's
    /// (when bells are on), its notification is Marlin's, and its progress
    /// shows in this terminal's while no agent work is pending.
    pub fn shellSignal(self: *App, signal: proto.ShellSignal) void {
        switch (signal.kind) {
            .bell => if (self.bell_enabled) {
                self.bell_pending = true;
            },
            .notification => {
                var buf: [512]u8 = undefined;
                const text = if (signal.title.len > 0 and signal.body.len > 0)
                    std.fmt.bufPrint(&buf, "{s}: {s}", .{ signal.title, signal.body }) catch signal.body
                else if (signal.body.len > 0) signal.body else signal.title;
                if (text.len > 0) self.queueTerminalNotification(signal.sid, text);
            },
            .progress => {
                if (signal.progress == .remove) {
                    _ = self.shell_progress.remove(signal.sid);
                } else self.shell_progress.put(self.gpa, signal.sid, .{
                    .state = switch (signal.progress) {
                        .remove => unreachable,
                        .set => .normal,
                        .@"error" => .error_state,
                        .indeterminate => .indeterminate,
                        .pause => .warning,
                    },
                    .percent = signal.percent orelse 0,
                }) catch {};
                self.refresh_requested = true;
            },
        }
    }

    pub fn queueTerminalNotification(self: *App, sid: u64, body: []const u8) void {
        const summary = self.sessionSummary(sid);
        const identity = if (summary) |session|
            if (session.shell_label.len > 0) session.shell_label else if (session.title.len > 0) session.title else std.fs.path.basename(session.cwd)
        else
            "session";
        self.notification_title.clearRetainingCapacity();
        self.notification_title.print(self.gpa, "Marlin · {s}", .{if (identity.len > 0) identity else "session"}) catch return;
        self.notification_body.clearRetainingCapacity();
        self.notification_body.appendSlice(self.gpa, body) catch {
            self.notification_title.clearRetainingCapacity();
            return;
        };
        self.notification_sid = sid;
    }

    pub fn setPlan(self: *App, source: []const block.PlanItem) void {
        var replacement: std.ArrayList(PlanItemOwned) = .empty;
        for (source) |item| {
            const step = self.gpa.dupe(u8, item.step) catch {
                deinitPlan(self.gpa, &replacement);
                return;
            };
            replacement.append(self.gpa, .{
                .step = step,
                .status = item.status,
                .started_at_ms = item.started_at_ms,
                .duration_ms = item.duration_ms,
            }) catch {
                self.gpa.free(step);
                deinitPlan(self.gpa, &replacement);
                return;
            };
        }
        deinitPlan(self.gpa, &self.view.plan);
        self.view.plan = replacement;
    }

    pub fn clearCompletedPlan(self: *App) void {
        if (self.view.plan.items.len > 0 and !hasUnfinishedPlan(self.view.plan.items)) {
            deinitPlan(self.gpa, &self.view.plan);
            self.view.layout_epoch +%= 1;
        }
    }

    pub fn restoreLatestUnfinishedPlan(self: *App) void {
        if (self.view.plan.items.len > 0) return;
        var i = self.view.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const rendered = self.view.blocks.items[i];
            if (rendered.kind != .plan) continue;
            if (hasUnfinishedPlan(rendered.plan_items)) self.setPlan(rendered.plan_items);
            return;
        }
    }

    pub fn setHomeStr(self: *App, home: []const u8) void {
        self.home.clearRetainingCapacity();
        self.home.appendSlice(self.gpa, home) catch {};
    }

    pub fn sessionSummary(self: *const App, sid: u64) ?*const SessionSummary {
        for (self.sessions.items) |*session| {
            if (session.sid == sid) return session;
        }
        return null;
    }

    pub fn updateSessionSummaryState(self: *App, sid: u64, state: proto.SessionState) void {
        for (self.sessions.items) |*session| {
            if (session.sid == sid) {
                session.state = state;
                return;
            }
        }
    }

    pub fn rootSessionId(self: *const App, sid: u64) u64 {
        var cursor = sid;
        var remaining = self.sessions.items.len + 1;
        while (remaining > 0) : (remaining -= 1) {
            const summary = self.sessionSummary(cursor) orelse return cursor;
            cursor = summary.parent_sid orelse return cursor;
        }
        return sid; // malformed cycle: retain a safe, deterministic focus
    }

    pub const TabState = struct { activity: TabActivity, active: bool };

    /// One entry per catalog row, valid for this frame only.
    pub fn tabStates(self: *const App, arena: std.mem.Allocator) ![]TabState {
        const sessions = self.sessions.items;
        const states = try arena.alloc(TabState, sessions.len);
        var has_children = false;
        for (sessions, states) |*session, *state| {
            const own = if (session.shell_id != 0)
                (if (session.shell_running == true) TabActivity.running else TabActivity.idle)
            else if (session.pause == .paused) TabActivity.paused else tabActivityForState(session.state);
            const unread = session.parent_sid == null and self.unread_completions.contains(session.sid);
            state.* = .{
                .activity = if (unread and tabActivityRank(own) <= tabActivityRank(.done)) .done else own,
                .active = session.sid == self.view.sid,
            };
            if (self.local.forSession(session.sid)) |command| {
                if (!command.finished and tabActivityRank(state.activity) < tabActivityRank(.running)) state.activity = .running;
            }
            has_children = has_children or session.parent_sid != null;
        }
        if (!has_children) return states;

        var index: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer index.deinit(arena);
        try index.ensureTotalCapacity(arena, @intCast(sessions.len));
        for (sessions, 0..) |*session, i| index.putAssumeCapacity(session.sid, i);

        // Only propagate improvements. Each row gains focus at most once
        // and can rise only a few ranks, even for unordered or cyclic input.
        for (sessions, states) |*session, state| {
            var parent = session.parent_sid;
            while (parent) |sid| {
                const i = index.get(sid) orelse break;
                const target = &states[i];
                const higher = tabActivityRank(state.activity) > tabActivityRank(target.activity);
                if (!higher and (!state.active or target.active)) break;
                if (higher) target.activity = state.activity;
                if (state.active) target.active = true;
                parent = sessions[i].parent_sid;
            }
        }
        return states;
    }

    pub fn updateCompletionUnread(self: *App, sid: u64, prior: ?proto.SessionState, next: proto.SessionState) void {
        const root_sid = self.rootSessionId(sid);
        if (next == .running) {
            _ = self.unread_completions.remove(root_sid);
            return;
        }
        if ((prior == .running or prior == .awaiting_approval) and
            (next == .idle or next == .done) and
            (self.local.state != null or root_sid != self.rootSessionId(self.view.sid) or !self.terminal_focused))
        {
            self.unread_completions.put(self.gpa, root_sid, {}) catch {};
        }
    }

    /// Rows the tab strip occupies at the top of the screen; every layout
    /// and mouse computation offsets by this so hiding the bar reflows
    /// everything else for free.
    pub fn tabBarRows(self: *const App) usize {
        return if (self.show_tab_bar) tab_bar_height else 0;
    }

    pub fn pairPhone(self: *App) void {
        if (!self.web_view) self.openWeb();
        self.conn.send(.{ .web_pair = .{} }) catch self.setNotice("cannot reach the daemon for a pairing code", .{});
    }

    pub fn openWeb(self: *App) void {
        self.local.switchAway(self);
        self.web_view = true;
        self.top_view = null;
        self.web_scroll = 0;
        self.web_poll_ms = 0;
        self.conn.send(.{ .web_status = .{} }) catch self.setNotice("cannot read companion status", .{});
    }

    pub fn tabAtColumn(self: *const App, col: usize) ?u64 {
        return (self.tabHit(col) orelse return null).sid;
    }

    pub fn tabHit(self: *const App, col: usize) ?TabHit {
        for (self.tab_hits.items) |hit| {
            if (hit.contains(col)) return hit;
        }
        return null;
    }

    /// The session parked on an approval inside this tab's tree, if any —
    /// the ! indicator aggregates over the tree, so activating the tab must
    /// land where the approval can actually be answered.
    pub fn awaitingSessionInTree(self: *const App, root_sid: u64) ?u64 {
        for (self.sessions.items) |session| {
            if (session.state != .awaiting_approval) continue;
            if (self.sessionBelongsToTree(session.sid, root_sid)) return session.sid;
        }
        return null;
    }

    /// First non-focused session parked on an approval, anywhere.
    pub fn rememberSession(self: *App, sid: u64) void {
        for (self.known_session_ids.items) |known| if (known == sid) return;
        self.known_session_ids.append(self.gpa, sid) catch {};
    }

    pub fn displaySessionHandle(self: *const App, buf: *session_handle.Full, sid: u64) []const u8 {
        return session_handle.display(buf, sid, self.known_session_ids.items);
    }

    pub fn sessionIdForLabel(self: *const App, label: []const u8) ?u64 {
        for (self.sessions.items) |session| {
            if (std.mem.eql(u8, session.label, label)) return session.sid;
        }
        return null;
    }

    /// App-level chrome that addresses the focused view (search, copy mode)
    /// is meaningless once that view has moved.
    pub fn resetChromeAfterMove(self: *App) void {
        self.history_search.active = false;
        self.history_search.query.clearRetainingCapacity();
        self.history_search.draft.clearRetainingCapacity();
        self.history_search.match = null;
        self.copy_cursor = null;
        self.search.highlight_line = null;
    }

    /// Hand the daemon `view`'s composer draft if it changed since the last
    /// sync, so the draft outlives this client: parked tabs (which can be
    /// evicted), detach, reboot, and `!` all end with one. A failed send
    /// (offline) leaves it to the next sync.
    pub fn syncDraft(self: *App, view: *SessionView) void {
        // While walking input history the editor shows an old prompt; the
        // draft is what history stashed.
        const draft = view.editor.draft orelse view.editor.text.items;
        // A partly typed local shell command can contain local credentials.
        const text = if (self.remote_transport and commands.isLocalShellInput(draft)) "" else draft;
        if (std.mem.eql(u8, text, view.draft_synced.items)) return;
        self.conn.send(.{ .session_draft = .{ .sid = view.sid, .text = text } }) catch return;
        view.cleared_draft_hash = if (text.len == 0) std.hash.Wyhash.hash(0, view.draft_synced.items) else null;
        view.draft_synced.clearRetainingCapacity();
        view.draft_synced.appendSlice(self.gpa, text) catch {};
    }

    /// Every open tab's draft, before this client goes away.
    pub fn syncAllDrafts(self: *App) void {
        self.syncDraft(&self.view);
        var it = self.saved_views.valueIterator();
        while (it.next()) |saved| self.syncDraft(saved.*);
    }

    /// A draft the daemon kept for `sid` fills its composer, unless the user
    /// already typed something there.
    pub fn restoreDraft(self: *App, sid: u64, text: []const u8) void {
        if (self.remote_transport and commands.isLocalShellInput(text)) return;
        const view = if (sid == self.view.sid) &self.view else self.saved_views.get(sid) orelse return;
        if (view.editor.text.items.len > 0 or view.editor.draft != null) return;
        // Returning to a cached tab can display its draft before the
        // subscription reply. An empty editor now means the user cleared it.
        // Leave the synced copy intact so the next sync sends the deletion.
        if (std.mem.eql(u8, view.draft_synced.items, text)) return;
        if (view.cleared_draft_hash) |hash| if (hash == std.hash.Wyhash.hash(0, text)) return;
        view.cleared_draft_hash = null;
        view.editor.insertSlice(text);
        view.draft_synced.clearRetainingCapacity();
        view.draft_synced.appendSlice(self.gpa, text) catch {};
    }

    /// Park the focused view in the MRU cache and leave a fresh, empty view
    /// (same sid until the caller reassigns it) in its place.
    pub fn saveActiveView(self: *App) !void {
        self.syncDraft(&self.view);
        if (self.view.show_tool_transcript)
            try self.expanded_transcripts.put(self.gpa, self.view.sid, {})
        else
            _ = self.expanded_transcripts.remove(self.view.sid);
        const saved = try self.gpa.create(SessionView);
        errdefer self.gpa.destroy(saved);
        self.saved_view_clock +%= 1;
        // A half-buffered page is stale once parked. The baked layout stays:
        // reopening the tab shows it as it was instead of laying the whole
        // window out again. The window trim bounds what each cached tab holds.
        self.view.pane_live = pane_ui.visible(self, self.view.sid);
        if (!self.view.pane_live) {
            self.clearHistoryBackfill();
            self.trimHistoryWindow(!self.view.history_has_newer);
            // A background tab hears no live text, and none is replayed: what
            // streamed so far would come back stale, shown below the block it
            // became, or with new text glued on after a gap.
            self.view.releaseStreamingBuffers(self.gpa);
        }
        saved.* = self.view;
        saved.last_used = self.saved_view_clock;
        try self.saved_views.put(self.gpa, saved.sid, saved);
        self.view = .{ .sid = saved.sid, .editor = Editor.init(self.gpa) };
        self.resetChromeAfterMove();
        self.trimSavedViews();
    }

    pub const max_saved_views = 8;

    /// Inactive views are a cache, not durable state. Keep a small MRU set;
    /// an evicted session replays from seq 1 when reopened. This bounds the
    /// number of full transcripts retained by a long-lived TUI.
    pub fn trimSavedViews(self: *App) void {
        while (self.saved_views.count() > max_saved_views) {
            var oldest_sid: ?u64 = null;
            var oldest_tick: u64 = std.math.maxInt(u64);
            var it = self.saved_views.iterator();
            while (it.next()) |entry| {
                if (pane_ui.visible(self, entry.key_ptr.*) or hasPendingInput(entry.value_ptr.*.blocks.items)) continue;
                if (entry.value_ptr.*.last_used < oldest_tick) {
                    oldest_tick = entry.value_ptr.*.last_used;
                    oldest_sid = entry.key_ptr.*;
                }
            }
            const sid = oldest_sid orelse return;
            const saved = self.saved_views.get(sid) orelse return;
            if (saved.pending) |pending|
                self.background_approvals.put(self.gpa, sid, pending) catch {};
            _ = self.saved_views.remove(sid);
            saved.deinit(self.gpa);
            self.gpa.destroy(saved);
        }
    }

    /// Make a cached view focused again. The caller has already parked the
    /// previous view and owns (and frees) the `saved` allocation.
    pub fn restoreSavedView(self: *App, saved: *SessionView) void {
        self.copy_cursor = null;
        self.view.deinit(self.gpa);
        self.view = saved.*;
        // Any page that was in flight when the view was parked is stale.
        self.view.history_loading = false;
        self.view.history_before_seq = 0;
        self.view.history_after_seq = 0;
        self.view.history_tail_reload = false;
        self.view.history_catch_up = false;
        self.view.history_page_failed = false;
        self.view.sel_clear_after_copy = false;
        self.view.last_used = 0;
        // Cached queued items may have been consumed while this tab was
        // unsubscribed; `.sub` only sends `.queued` when the queue is still
        // non-empty, so clear stale entries up front.
        self.view.clearConfirmedQueued(self.gpa);
    }

    pub fn touchRecentSession(self: *App, sid: u64) void {
        for (self.recent_sessions.items, 0..) |recent, i| {
            if (recent == sid) {
                _ = self.recent_sessions.orderedRemove(i);
                break;
            }
        }
        self.recent_sessions.insert(self.gpa, 0, sid) catch return;
        self.recent_cursor = 0;
    }

    /// Park the focused view and make `sid` the focused session: restore
    /// its cached view or seed a fresh one from the session summary, claim
    /// any approval that parked while it was in the background, and take the
    /// permission badge from server truth. Subscribing is left to the caller,
    /// which knows what replay shape it wants. Every focus change goes
    /// through here; two hand-rolled copies once drifted apart.
    pub fn focusSession(self: *App, sid: u64, touch_recent: bool) !void {
        self.hover_mouse = null;
        self.cwd_completion_key = null;
        self.cwd_completion_waiting_key = null;
        const focused_root_sid = self.rootSessionId(sid);
        const old_sid = self.view.sid;
        try self.saveActiveView();
        if (!pane_ui.visible(self, old_sid)) self.conn.send(.{ .unsub = .{ .sid = old_sid } }) catch {};
        self.view.sid = sid;

        if (self.saved_views.get(sid)) |saved| {
            _ = self.saved_views.remove(sid);
            self.restoreSavedView(saved);
            self.gpa.destroy(saved);
        } else if (self.sessionSummary(sid)) |summary| {
            try self.view.model.appendSlice(self.gpa, summary.model);
            try self.view.cwd.appendSlice(self.gpa, summary.cwd);
            self.view.effort = summary.effort;
            self.view.state = summary.state;
            self.view.plan_mode = summary.plan_mode;
            self.view.usage_credits = summary.usage_credits;
            self.view.guest_pid = summary.guest_pid;
        }
        self.view.show_tool_transcript = self.expanded_transcripts.contains(sid);
        if (self.background_approvals.get(sid)) |pending| {
            self.view.pending = pending;
            _ = self.background_approvals.remove(sid);
        }
        // Server truth, per session — the FULL ACCESS badge must never
        // follow the App across tabs (a full A, default B switch used to
        // keep the badge lit).
        self.view.permissions_full = if (self.sessionSummary(sid)) |summary| summary.full_access else false;
        _ = self.unread_completions.remove(focused_root_sid);

        if (touch_recent) self.touchRecentSession(sid);
        self.syncAnimationTicker();
    }

    pub fn switchSession(self: *App, sid: u64, touch_recent: bool) !void {
        if (sid == self.view.sid) return;
        self.disarmCompact();
        if (pane_ui.visible(self, sid)) {
            if (self.saved_views.get(sid)) |v| if (v.pane_live) {
                self.view.pane_live = pane_ui.visible(self, self.view.sid);
                self.syncDraft(&self.view);
                _ = self.saved_views.remove(sid);
                std.mem.swap(SessionView, &self.view, v);
                self.saved_views.putAssumeCapacity(v.sid, v);
                self.resetChromeAfterMove();
                self.hover_mouse = null;
                self.vim = .{};
                self.git_label.clearRetainingCapacity();
                self.git_next_poll_ms = 0;
                if (touch_recent) self.touchRecentSession(sid);
                _ = self.unread_completions.remove(self.rootSessionId(sid));
                self.rememberSession(sid);
                self.syncAnimationTicker();
                return;
            };
        }
        try self.focusSession(sid, touch_recent);
        defer self.restorePosition();
        if (self.view.last_seq == 0) {
            self.view.history_complete = false;
            self.view.history_loading = true;
            self.view.history_before_seq = 0;
            self.conn.send(.{ .sub = .{
                .skill_catalog = true,
                .prompt_history_limit = Editor.max_history_entries,
                .sid = sid,
                .from_seq = 1,
                .tail_limit = initial_replay_blocks,
            } }) catch {};
        } else if (hasPendingInput(self.view.blocks.items)) {
            // Read every missed delivery, even if it has fallen outside
            // the latest snapshot while this tab was in the background.
            self.view.history_loading = true;
            self.conn.send(.{ .sub = .{
                .skill_catalog = true,
                .prompt_history_limit = Editor.max_history_entries,
                .sid = sid,
                .from_seq = self.view.last_seq +| 1,
                .replay_limit = initial_replay_blocks,
            } }) catch {
                self.view.history_loading = false;
            };
        } else if (!self.view.history_has_newer) {
            // The cached window is the live edge: append what was missed
            // so its layout and recap stay as they were. A gap of more than
            // one page falls back to a tail reload at replay_done.
            self.view.history_loading = true;
            self.view.history_catch_up = true;
            self.conn.send(.{
                .sub = .{
                    .skill_catalog = true,
                    // applyBlock records missed prompts. A gap falls back to a
                    // tail reload, which fetches the complete history again.
                    .prompt_history_limit = if (self.view.prompt_history_loaded) 0 else Editor.max_history_entries,
                    .sid = sid,
                    .from_seq = self.view.last_seq +| 1,
                    .replay_limit = initial_replay_blocks,
                },
            }) catch {
                self.view.history_loading = false;
                self.view.history_catch_up = false;
            };
        } else {
            self.requestTailReload();
        }
        self.rememberSession(sid);
    }

    pub fn cycleSession(self: *App, direction: i8) void {
        if (self.recent_sessions.items.len < 2) return;
        const len = self.recent_sessions.items.len;
        var cursor = self.recent_cursor;
        for (1..len) |_| {
            cursor = adjacentIndex(cursor, len, direction);
            const sid = self.recent_sessions.items[cursor];
            if (pane_ui.visible(self, sid)) continue;
            self.recent_cursor = cursor;
            self.switchSession(sid, false) catch self.setNotice("could not switch session", .{});
            return;
        }
    }

    fn adjacentIndex(index: usize, len: usize, direction: i8) usize {
        return if (direction > 0) (index + 1) % len else (index + len - 1) % len;
    }

    /// Strip clicks and numbered jumps replace only the focused pane.
    pub fn selectTab(self: *App, h: ?*Host, sid: u64, local_id: ?u64) void {
        if (h orelse self.host) |owner| {
            if (pane_ui.occupied(owner, sid, local_id)) return self.setNotice("tab already in another pane", .{});
        }
        self.chooseTab(h, sid, local_id);
    }

    pub fn chooseTab(self: *App, h: ?*Host, sid: u64, local_id: ?u64) void {
        if (local_id) |id| return self.local.select(self, id);
        const target = if (h) |host| &host.app else self;
        if (target.host) |owner| {
            if (owner.workspace.panes.find(.{ .host = owner, .sid = sid })) |i| return pane_ui.focus(self, i);
        }
        if (target != self and target.local.state != null and target.host.?.workspace.panes.find(@import("panes.zig").Target.current(target.host.?)) != null) {
            target.local.park(target) catch return;
        } else target.local.switchAway(target);
        target.web_view = false;
        target.switchSession(sid, true) catch return self.setNotice("could not switch tab", .{});
        if (self.host) |owner| owner.workspace.requested = null;
        if (h) |host| host.workspace.focus = host;
    }

    pub fn rootIndices(self: *const App, arena: std.mem.Allocator) ![]const usize {
        if (self.root_tabs.capacity >= self.sessions.items.len) return self.root_tabs.items;
        // Retry in temporary storage if the catalog couldn't allocate its index.
        var roots: std.ArrayList(usize) = .empty;
        try orderRootTabs(arena, self.sessions.items, &roots);
        return roots.items;
    }

    fn cycleWorkspaceTab(self: *App, direction: i8) bool {
        const h = self.host orelse return false;
        const inline_command = self.local.state != null and !self.local.standalone();
        if (h.workspace.hosts.items.len < 2 and !h.workspace.panes.active() and !inline_command) return false;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const tabs = drawing.tabCandidates(arena.allocator(), self) catch return true;
        if (tabs.len == 0) return true;
        var current = for (tabs, 0..) |tab, n| {
            if (tab.active) break n;
        } else if (direction > 0) tabs.len - 1 else 0;
        for (0..tabs.len) |_| {
            current = adjacentIndex(current, tabs.len, direction);
            const tab = tabs[current];
            if (tab.active) break;
            if (pane_ui.occupied(tab.host orelse h, tab.sid, tab.local_id)) continue;
            self.chooseTab(tab.host, tab.sid, tab.local_id);
            break;
        }
        return true;
    }

    pub fn cycleTab(self: *App, direction: i8) void {
        if (self.cycleWorkspaceTab(direction)) return;
        if (self.local.cycle(self, direction)) return;
        const active_root = self.rootSessionId(self.view.sid);
        const sid = nextRootTabSid(self, active_root, direction) orelse return;
        self.switchSession(sid, true) catch self.setNotice("could not switch tab", .{});
    }

    /// Option/Alt+N: jump straight to the Nth tab in the strip's
    /// order (1-based), from any mode. From a focused child
    /// this also jumps to its own root (the highlighted tab).
    pub fn jumpToTab(self: *App, index: usize) void {
        if (index == 0) return self.setNotice("no tab {d}", .{index});
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var number = index;
        const hosts = if (self.host) |h| h.workspace.hosts.items else &.{};
        if (hosts.len > 1) {
            for (hosts) |host| {
                const roots = host.app.rootIndices(arena.allocator()) catch return;
                // The strip reserves one placeholder for a host without a catalog.
                if (number <= @max(roots.len, 1)) {
                    const sid = rootTabSidAtIndex(&host.app, roots, number) orelse host.app.view.sid;
                    return self.selectTab(host, sid, null);
                }
                number -= @max(roots.len, 1);
            }
        } else {
            const roots = self.rootIndices(arena.allocator()) catch return;
            if (rootTabSidAtIndex(self, roots, number)) |sid| {
                return self.selectTab(null, sid, null);
            }
            if (roots.len == 0 and number == 1 and self.local.catalog.len != 0) return self.selectTab(null, self.view.sid, null);
            number -|= @max(roots.len, 1);
        }
        if (number > 0 and number <= self.local.catalog.len)
            return self.selectTab(null, 0, self.local.catalog[number - 1].shell_id);
        self.setNotice("no tab {d}", .{index});
    }

    /// Ngt: jump to the Nth most-recent session (1 = current top of the
    /// recency list). Counts past the end clamp to the oldest, like vim.
    pub fn jumpToSession(self: *App, ordinal: usize) void {
        const idx = recentOrdinalIndex(self.recent_sessions.items.len, ordinal) orelse return;
        const sid = self.recent_sessions.items[idx];
        if (sid != self.view.sid and pane_ui.visible(self, sid)) return self.setNotice("tab already in another pane", .{});
        self.recent_cursor = idx;
        self.switchSession(sid, false) catch self.setNotice("could not switch session", .{});
    }

    pub fn recentOrdinalIndex(len: usize, ordinal: usize) ?usize {
        if (len == 0 or ordinal == 0) return null;
        return @min(ordinal - 1, len - 1);
    }

    /// Rebuild session_refs from the catalog; when a title or the set of
    /// sessions changed, re-lay out every view (cached rows name sessions).
    fn syncSessionRefs(self: *App) void {
        // A move can change tab order without changing any names.
        orderRootTabs(self.gpa, self.sessions.items, &self.root_tabs) catch {};
        self.session_refs.clearRetainingCapacity();
        var hash = std.hash.Wyhash.init(0);
        for (self.sessions.items) |s| {
            self.session_refs.append(self.gpa, .{ .sid = s.sid, .title = s.title }) catch {};
            hash.update(std.mem.asBytes(&s.sid));
            hash.update(s.title);
            hash.update("\x00");
        }
        const names = hash.final();
        if (names == self.session_names) return;
        self.session_names = names;
        self.view.layout_epoch +%= 1;
        var it = self.saved_views.valueIterator();
        while (it.next()) |saved| saved.*.layout_epoch +%= 1;
    }

    pub fn replaceSessionSummaries(self: *App, incoming: []const proto.SessionInfo) void {
        defer self.syncSessionRefs();
        for (incoming) |info| self.rememberSession(info.sid);
        // A catalog refresh can race the direct status event. Observe its
        // transitions before replacing the old summaries so completion
        // unread state cannot depend on message ordering.
        for (incoming) |info| {
            const prior = if (self.sessionSummary(info.sid)) |summary| summary.state else null;
            self.updateCompletionUnread(info.sid, prior, info.state);
        }
        for (self.sessions.items) |*session| session.deinit(self.gpa);
        self.sessions.clearRetainingCapacity();
        self.session_labels.clearRetainingCapacity();

        // Include archived IDs when disambiguating labels. Build prefixes
        // once per snapshot instead of rehashing the whole catalog per row.
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const handles = top_view.CatalogHandles.init(arena.allocator(), self.known_session_ids.items) catch null;
        for (incoming) |info| {
            var summary = self.allocSessionSummary(info, handles) orelse continue;
            self.sessions.append(self.gpa, summary) catch {
                summary.deinit(self.gpa);
                continue;
            };
            self.session_labels.append(self.gpa, summary.label) catch {
                var removed = self.sessions.pop().?;
                removed.deinit(self.gpa);
                continue;
            };

            var known_recent = false;
            for (self.recent_sessions.items) |recent| {
                if (recent == info.sid) known_recent = true;
            }
            if (!known_recent) self.recent_sessions.append(self.gpa, info.sid) catch {};

            if (info.sid == self.view.sid) {
                self.view.state = info.state;
                self.view.pause = info.pause;
                self.view.permissions_full = info.full_access;
                self.setCwdStr(info.cwd);
                self.view.plan_mode = info.plan_mode;
                self.view.usage_credits = info.usage_credits;
                self.view.guest_pid = info.guest_pid;
                if (!info.plan_mode) self.view.plan_proposal_ready = false;
            } else if (self.saved_views.get(info.sid)) |saved| {
                saved.state = info.state;
                saved.pause = info.pause;
                saved.permissions_full = info.full_access;
                saved.setCwd(self.gpa, info.cwd);
                saved.plan_mode = info.plan_mode;
                saved.usage_credits = info.usage_credits;
                saved.guest_pid = info.guest_pid;
                if (!info.plan_mode) saved.plan_proposal_ready = false;
            }
            if (info.state != .awaiting_approval) _ = self.background_approvals.remove(info.sid);
        }

        // Default snapshots omit archived sessions. Keep MRU cycling aligned
        // with exactly what the picker can reach.
        var recent_i: usize = 0;
        while (recent_i < self.recent_sessions.items.len) {
            if (self.sessionSummary(self.recent_sessions.items[recent_i]) == null) {
                const removed = self.recent_sessions.orderedRemove(recent_i);
                if (self.local.forSession(removed)) |s| self.local.discard(self, s.request_id);
            } else {
                recent_i += 1;
            }
        }
        self.recent_cursor = 0;

        // session_watch omits archived sessions. Any inactive view absent
        // from the authoritative snapshot is unreachable UI state, so release
        // its transcript/editor allocations instead of retaining it forever.
        var stale: std.ArrayList(u64) = .empty;
        defer stale.deinit(self.gpa);
        var saved_it = self.saved_views.iterator();
        while (saved_it.next()) |entry| {
            var present = false;
            for (incoming) |info| {
                if (info.sid == entry.key_ptr.*) {
                    present = true;
                    break;
                }
            }
            if (!present) stale.append(self.gpa, entry.key_ptr.*) catch {};
        }
        for (stale.items) |sid| {
            const saved = self.saved_views.get(sid) orelse continue;
            _ = self.saved_views.remove(sid);
            saved.deinit(self.gpa);
            self.gpa.destroy(saved);
            _ = self.background_approvals.remove(sid);
        }
        self.normalizeTopSelection();
    }

    fn allocSessionSummary(self: *App, info: proto.SessionInfo, handles: ?top_view.CatalogHandles) ?SessionSummary {
        const title = self.gpa.dupe(u8, info.title) catch return null;
        const cwd = self.gpa.dupe(u8, info.cwd) catch {
            self.gpa.free(title);
            return null;
        };
        const model = self.gpa.dupe(u8, info.model) catch {
            self.gpa.free(title);
            self.gpa.free(cwd);
            return null;
        };
        const shell_dir = std.fs.path.basename(if (info.shell_cwd.len > 0) info.shell_cwd else info.cwd);
        const identity = if (info.title.len > 0) info.title else info.model;
        const hierarchy = if (info.parent_sid != null) @as([]const u8, "  ↳ ") else "";
        var handle_buf: session_handle.Full = undefined;
        const label = std.fmt.allocPrint(self.gpa, "{s}{s}  {s} · {s} · {s}", .{
            hierarchy,
            if (handles) |catalog| catalog.get(info.sid, &handle_buf) else self.displaySessionHandle(&handle_buf, info.sid),
            identity,
            if (info.pause != .none) @tagName(info.pause) else @tagName(info.state),
            info.cwd,
        }) catch {
            self.gpa.free(title);
            self.gpa.free(cwd);
            self.gpa.free(model);
            return null;
        };
        return .{
            .sid = info.sid,
            .parent_sid = info.parent_sid,
            .kind = info.kind,
            .title = title,
            .title_locked = info.title_locked,
            .cwd = cwd,
            .model = model,
            .effort = info.effort,
            .state = info.state,
            .pause = info.pause,
            .created_at = info.created_at,
            .tab_order = info.tab_order,
            .label = label,
            .sandboxed = info.sandboxed,
            .network_filtering = info.network_filtering,
            .full_access = info.full_access,
            .plan_mode = info.plan_mode,
            .usage_credits = info.usage_credits,
            .guest_pid = info.guest_pid,
            .shell_id = info.shell_id,
            .shell_running = info.shell_running,
            .shell_label = if (info.shell_id != 0)
                self.gpa.dupe(u8, if (info.shell_title.len > 0) info.shell_title else if (shell_dir.len > 0) shell_dir else "shell") catch &.{}
            else
                &.{},
            .shell_cwd = if (info.shell_id != 0) self.gpa.dupe(u8, info.shell_cwd) catch &.{} else &.{},
        };
    }

    pub fn upsertSessionSummary(self: *App, info: proto.SessionInfo) void {
        defer self.syncSessionRefs();
        self.rememberSession(info.sid);
        var summary = self.allocSessionSummary(info, null) orelse return;

        for (self.sessions.items, 0..) |*existing, i| {
            if (existing.sid != info.sid) continue;
            existing.deinit(self.gpa);
            existing.* = summary;
            self.session_labels.items[i] = summary.label;
            if (info.sid == self.view.sid) {
                self.view.state = info.state;
                self.view.pause = info.pause;
                self.view.permissions_full = info.full_access;
                self.setModelStr(info.model);
                self.setCwdStr(info.cwd);
                self.view.plan_mode = info.plan_mode;
                self.view.usage_credits = info.usage_credits;
                self.view.guest_pid = info.guest_pid;
                if (!info.plan_mode) self.view.plan_proposal_ready = false;
            }
            if (self.saved_views.get(info.sid)) |saved| {
                saved.state = info.state;
                saved.pause = info.pause;
                saved.permissions_full = info.full_access;
                saved.setCwd(self.gpa, info.cwd);
                saved.plan_mode = info.plan_mode;
                saved.usage_credits = info.usage_credits;
                saved.guest_pid = info.guest_pid;
                if (!info.plan_mode) saved.plan_proposal_ready = false;
            }
            if (info.state != .awaiting_approval) _ = self.background_approvals.remove(info.sid);
            return;
        }

        var insert_at: usize = self.sessions.items.len;
        if (info.parent_sid) |parent_sid| {
            for (self.sessions.items, 0..) |existing, i| {
                if (existing.sid != parent_sid) continue;
                insert_at = i + 1;
                while (insert_at < self.sessions.items.len and self.sessions.items[insert_at].parent_sid != null) {
                    const sibling = self.sessions.items[insert_at];
                    if (info.created_at < sibling.created_at or
                        (info.created_at == sibling.created_at and info.sid < sibling.sid)) break;
                    insert_at += 1;
                }
                break;
            }
        } else {
            for (self.sessions.items, 0..) |existing, i| {
                if (existing.parent_sid != null) continue;
                if (info.created_at > existing.created_at or
                    (info.created_at == existing.created_at and info.sid > existing.sid))
                {
                    insert_at = i;
                    break;
                }
            }
        }
        self.sessions.insert(self.gpa, insert_at, summary) catch {
            summary.deinit(self.gpa);
            return;
        };
        self.session_labels.insert(self.gpa, insert_at, summary.label) catch {
            var removed = self.sessions.orderedRemove(insert_at);
            removed.deinit(self.gpa);
            return;
        };
        var known_recent = false;
        for (self.recent_sessions.items) |recent| if (recent == info.sid) {
            known_recent = true;
            break;
        };
        if (!known_recent) self.recent_sessions.append(self.gpa, info.sid) catch {};
        if (info.sid == self.view.sid) {
            self.view.state = info.state;
            self.view.pause = info.pause;
            self.view.permissions_full = info.full_access;
            self.setCwdStr(info.cwd);
            self.view.plan_mode = info.plan_mode;
            self.view.usage_credits = info.usage_credits;
            self.view.guest_pid = info.guest_pid;
            if (!info.plan_mode) self.view.plan_proposal_ready = false;
        } else if (self.saved_views.get(info.sid)) |saved| {
            saved.state = info.state;
            saved.pause = info.pause;
            saved.permissions_full = info.full_access;
            saved.setCwd(self.gpa, info.cwd);
            saved.plan_mode = info.plan_mode;
            saved.usage_credits = info.usage_credits;
            saved.guest_pid = info.guest_pid;
            if (!info.plan_mode) saved.plan_proposal_ready = false;
        }
        self.normalizeTopSelection();
    }

    pub fn removeSessionSummary(self: *App, sid: u64) void {
        defer self.syncSessionRefs();
        if (self.local.forSession(sid)) |s| self.local.discard(self, s.request_id);
        // The overlay's fallback is a DISPLAY position (tree order), not the
        // storage index: keep the cursor where the removed row was so the
        // next sibling slides under it and archives can cascade with `a`.
        const display_index = self.topDisplayIndex(sid);
        for (self.sessions.items, 0..) |*summary, i| {
            if (summary.sid != sid) continue;
            summary.deinit(self.gpa);
            _ = self.sessions.orderedRemove(i);
            _ = self.session_labels.orderedRemove(i);
            if (self.top_view) |*view| {
                if (view.selected_sid == sid) {
                    view.selected_sid = null;
                    if (display_index) |at| view.selected_fallback = at;
                }
            }
            break;
        }
        self.normalizeTopSelection();
        var recent_i: usize = 0;
        while (recent_i < self.recent_sessions.items.len) {
            if (self.recent_sessions.items[recent_i] == sid)
                _ = self.recent_sessions.orderedRemove(recent_i)
            else
                recent_i += 1;
        }
        self.recent_cursor = 0;
        if (self.saved_views.get(sid)) |saved| {
            _ = self.saved_views.remove(sid);
            saved.deinit(self.gpa);
            self.gpa.destroy(saved);
        }
        _ = self.background_approvals.remove(sid);
        _ = self.expanded_transcripts.remove(sid);
    }

    pub fn currentInflightCall(self: *const App) ?InflightCall {
        return layout_mod.currentInflightCall(self.view.blocks.items);
    }

    pub fn pushBlock(self: *App, kind: block.BlockKind, text: []const u8, label: []const u8, status: block.ToolStatus) void {
        self.pushBlockPending(kind, text, label, status, false);
    }

    pub fn pushDurableBlock(
        self: *App,
        b: block.Block,
        kind: block.BlockKind,
        text: []const u8,
        label: []const u8,
        status: block.ToolStatus,
    ) void {
        const before = self.view.blocks.items.len;
        self.pushBlock(kind, text, label, status);
        if (self.view.blocks.items.len > before) {
            const rendered = &self.view.blocks.items[self.view.blocks.items.len - 1];
            rendered.seq = b.seq;
            rendered.turn_id = b.turn_id;
            rendered.timestamp_ms = b.ts;
            const call_id = switch (b.body) {
                .tool_call => |call| call.call_id,
                .tool_result => |result| result.call_id,
                else => "",
            };
            if (call_id.len > 0) rendered.call_id = self.gpa.dupe(u8, call_id) catch &.{};
            self.attachImages(rendered, b.body);
        }
    }

    /// A reconciled echo became durable `b`: it may carry images now.
    fn attachImagesBySeq(self: *App, b: block.Block) void {
        for (self.view.blocks.items) |*rendered| if (rendered.seq == b.seq) {
            self.attachImages(rendered, b.body);
            return;
        };
    }

    fn attachImages(self: *App, rendered: *RenderBlock, body: block.Body) void {
        if (rendered.images.len > 0) return;
        rendered.images = layout_mod.blockImageRefs(self.gpa, body) catch &.{};
        self.requestImages(rendered.images);
    }

    /// Fetch images not yet held; each arrives as a blob_result.
    pub fn requestImages(self: *App, refs: []const layout_mod.ImageRef) void {
        if (!self.kitty_graphics) return;
        for (refs) |ref| {
            if (!self.images.want(self.gpa, ref.hash)) continue;
            const key = self.images.map.getKey(ref.hash).?;
            self.blob_requests.append(self.gpa, key) catch {
                self.images.fail(ref.hash);
                continue;
            };
            self.conn.send(.{ .blob_get = .{ .hash = ref.hash } }) catch {
                _ = self.blob_requests.pop();
                self.images.fail(ref.hash);
            };
        }
    }

    /// Fetch for every image in the window (after a history page).
    fn requestWindowImages(self: *App) void {
        for (self.view.blocks.items) |rendered| if (rendered.images.len > 0) self.requestImages(rendered.images);
    }

    /// A blob arrived: an image goes to the cache and the view re-lays out
    /// to make room for it; anything else is a clipboard copy.
    pub fn blobArrived(self: *App, hash: []const u8, bytes: []const u8) void {
        for (self.blob_requests.items, 0..) |request, i| {
            const awaited = request orelse continue;
            if (!std.mem.eql(u8, awaited, hash)) continue;
            _ = self.blob_requests.orderedRemove(i);
            if (self.images.deliver(self.gpa, hash, bytes)) {
                // Parked tabs keep their layout, so they re-lay out too.
                self.view.layout_epoch +%= 1;
                var it = self.saved_views.valueIterator();
                while (it.next()) |saved| saved.*.layout_epoch +%= 1;
                self.refresh_requested = true;
            }
            return;
        }
        for (self.blob_requests.items, 0..) |request, i| if (request == null) {
            _ = self.blob_requests.orderedRemove(i);
            break;
        };
        self.stageClipboard(bytes);
    }

    /// True when a modal or full-screen overlay covers the transcript/shell,
    /// so Kitty graphics placements must be hidden and ignored for mouse clicks.
    pub fn imagesCovered(self: *const App) bool {
        if (self.picker != null or self.top_view != null or self.shortcut_help or
            self.council_detail_name.items.len > 0 or self.screensaver_active or self.web_view)
            return true;
        if (self.ui_animation != null) {
            if (self.effect_engine) |engine| if (engine.kind().fullScreenOnly()) return true;
        }
        return false;
    }

    /// Hide any inline image rows at or below `start_row` (covered by an
    /// overlay such as the slash-command menu or shell command composer).
    pub fn clipImageRowsFrom(self: *App, start_row: u16) void {
        self.image_clip_row = @min(self.image_clip_row, start_row);
        var i: usize = 0;
        while (i < self.image_rows.items.len) {
            if (self.image_rows.items[i].screen_row >= start_row) {
                _ = self.image_rows.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// The transcript image under a mouse position, from this frame's rows.
    pub fn imageAtMouse(self: *const App, m: vaxis.Mouse) ?[]const u8 {
        if (self.imagesCovered()) return null;
        if (m.row < 0 or m.col < 0) return null;
        const row: usize = @intCast(m.row);
        const col: usize = @intCast(m.col);
        for (self.image_rows.items) |r| {
            if (r.screen_row == row and col >= r.image.col and col < @as(usize, r.image.col) + r.image.cols) return r.image.hash;
        }
        return null;
    }

    pub fn openImageView(self: *App, hash: []const u8) void {
        if (hash.len == 0 or hash.len > self.image_view.len) return;
        @memcpy(self.image_view[0..hash.len], hash);
        self.image_view_len = hash.len;
    }

    pub fn closeImageView(self: *App) void {
        self.image_view_len = 0;
    }

    pub fn viewedImage(self: *const App) ?[]const u8 {
        return if (self.image_view_len > 0) self.image_view[0..self.image_view_len] else null;
    }

    /// Place the opened image alone, centred, at its own size or as much
    /// of it as the terminal holds above the hint row.
    fn showViewedImage(self: *App, writer: *std.Io.Writer, hash: []const u8) !void {
        const entry = self.images.get(hash) orelse return self.image_display.update(self.gpa, writer, &.{});
        if (entry.state != .ready) return self.image_display.update(self.gpa, writer, &.{});
        const cols: u16 = @intCast(@min(self.term_cols, std.math.maxInt(u16)));
        const rows: u16 = self.term_rows -| 1;
        const cells = transcript_images.fit(entry.image.width, entry.image.height, self.cell_px_w, self.cell_px_h, cols, rows);
        if (cells.rows == 0) return self.image_display.update(self.gpa, writer, &.{});
        const want: shell_images.Want = .{
            .image = .{ .encoded = &entry.image },
            .key = .{ .owner = @intFromPtr(&self.images), .image_id = 0, .data = @intFromPtr(entry.image.data.ptr), .len = entry.image.data.len },
            .placement = 1,
            .col = (cols - cells.cols) / 2,
            .row = (rows - cells.rows) / 2,
            .cols = cells.cols,
            .rows = cells.rows,
            .source = .{ .x = 0, .y = 0, .width = entry.image.width, .height = entry.image.height },
        };
        try self.image_display.update(self.gpa, writer, &.{want});
    }

    /// Place this frame's visible image rows (after draw), one placement
    /// per contiguous run of an image's rows, cropped to what is on screen.
    pub fn showTranscriptImages(self: *App, writer: *std.Io.Writer, arena: std.mem.Allocator) !void {
        if (self.viewedImage()) |hash| return self.showViewedImage(writer, hash);
        if (self.pane_images) |batch| return self.image_display.update(self.gpa, writer, batch.transcript);
        var wants: std.ArrayList(shell_images.Want) = .empty;
        try self.collectTranscriptImages(arena, &wants);
        try self.image_display.update(self.gpa, writer, wants.items);
    }
    pub fn collectTranscriptImages(self: *App, arena: std.mem.Allocator, wants: *std.ArrayList(shell_images.Want)) !void {
        const covered = self.imagesCovered();
        const rows = self.image_rows.items;
        var i: usize = 0;
        while (!covered and i < rows.len) {
            const first = rows[i];
            var j = i;
            while (j + 1 < rows.len and std.mem.eql(u8, rows[j + 1].image.hash, first.image.hash) and
                rows[j + 1].image.row == rows[j].image.row + 1 and rows[j + 1].screen_row == rows[j].screen_row + 1) j += 1;
            const shown: u32 = @intCast(j - i + 1);
            i = j + 1;
            const entry = self.images.get(first.image.hash) orelse continue;
            if (entry.state != .ready) continue;
            const height = entry.image.height;
            const total: u32 = first.image.rows;
            const top: u32 = first.image.row;
            const src_y = top * height / total;
            const src_end = if (top + shown >= total) height else (top + shown) * height / total;
            if (src_end <= src_y) continue;
            try wants.append(arena, .{
                .image = .{ .encoded = &entry.image },
                .key = .{ .owner = @intFromPtr(&self.images), .image_id = 0, .data = @intFromPtr(entry.image.data.ptr), .len = entry.image.data.len },
                .placement = @intCast(wants.items.len + 1),
                .col = first.image.col,
                .row = first.screen_row,
                .cols = first.image.cols,
                .rows = @intCast(shown),
                .source = .{ .x = 0, .y = src_y, .width = entry.image.width, .height = src_end - src_y },
            });
        }
    }

    const AgentInput = struct {
        from: []const u8,
        body: []const u8,
        owned_from: ?[]const u8 = null,

        fn deinit(self: AgentInput, gpa: std.mem.Allocator) void {
            if (self.owned_from) |from| gpa.free(from);
        }
    };

    /// Input another agent sent: marked with `from`, or (stored before
    /// that field) recognized by its delivery header.
    fn agentInput(gpa: std.mem.Allocator, from: ?[]const u8, display_text: ?[]const u8, text: []const u8) ?AgentInput {
        if (from) |sender| return .{ .from = sender, .body = display_text orelse text };
        if (display_text != null) return null;
        const legacy = (agent_message.parseLegacy(gpa, text) catch null) orelse return null;
        return .{ .from = legacy.from, .body = legacy.body, .owned_from = legacy.from };
    }

    fn markAgentMessage(self: *App, seq: u64) void {
        const last = if (self.view.blocks.items.len > 0) &self.view.blocks.items[self.view.blocks.items.len - 1] else return;
        if (last.seq == seq) last.from_agent = true;
    }

    pub fn pushDurableToolResult(
        self: *App,
        b: block.Block,
        text: []const u8,
        status: block.ToolStatus,
        full_body_ref: ?[]const u8,
        label: []const u8,
    ) void {
        const before = self.view.blocks.items.len;
        self.pushDurableBlock(b, .tool_result, text, label, status);
        if (self.view.blocks.items.len == before) return;
        if (full_body_ref) |ref| {
            self.view.blocks.items[self.view.blocks.items.len - 1].full_body_ref = self.gpa.dupe(u8, ref) catch null;
        }
    }

    pub fn pushBlockPending(
        self: *App,
        kind: block.BlockKind,
        text: []const u8,
        label: []const u8,
        status: block.ToolStatus,
        pending_echo: bool,
    ) void {
        const t = self.gpa.dupe(u8, text) catch return;
        const l = self.gpa.dupe(u8, label) catch {
            self.gpa.free(t);
            return;
        };
        self.view.blocks.append(self.gpa, .{
            .kind = kind,
            .text = t,
            .label = l,
            .status = status,
            .pending_echo = pending_echo,
            .timestamp_ms = nowWallMs(self.io),
        }) catch {
            self.gpa.free(t);
            self.gpa.free(l);
        };
    }

    pub fn pushInputEcho(
        self: *App,
        kind: block.BlockKind,
        text: []const u8,
        request_id: u64,
        prior_state: ?proto.SessionState,
    ) void {
        self.pushInputEchoLabel(kind, text, "", request_id, prior_state);
    }

    pub fn pushInputEchoLabel(
        self: *App,
        kind: block.BlockKind,
        text: []const u8,
        label: []const u8,
        request_id: u64,
        prior_state: ?proto.SessionState,
    ) void {
        const before = self.view.blocks.items.len;
        self.pushBlockPending(kind, text, label, .ok, true);
        if (self.view.blocks.items.len == before) return;
        const rendered = &self.view.blocks.items[self.view.blocks.items.len - 1];
        rendered.pending_request_id = request_id;
        rendered.pending_after_seq = self.view.last_seq;
        rendered.pending_prior_state = prior_state;
    }

    pub fn pushQueuedEcho(
        self: *App,
        text: []const u8,
        label: []const u8,
        image_count: usize,
        request_id: u64,
        immediate: bool,
    ) void {
        const owned_text = self.gpa.dupe(u8, text) catch return;
        const owned_label = self.gpa.dupe(u8, label) catch {
            self.gpa.free(owned_text);
            return;
        };
        const entry = layout_mod.QueuedEntry{
            .id = 0,
            .request_id = request_id,
            .text = owned_text,
            .label = owned_label,
            .image_count = image_count,
            .immediate = immediate,
            .after_seq = self.view.last_seq,
            .anchor = .{ .seq = self.view.last_seq, .stream_rows = self.view.stream_layout_cache.shown_rows },
            .timestamp_ms = nowWallMs(self.io),
        };
        const res = if (immediate)
            self.view.queued.insert(self.gpa, 0, entry)
        else
            self.view.queued.append(self.gpa, entry);
        res catch {
            self.gpa.free(owned_text);
            self.gpa.free(owned_label);
        };
    }

    pub fn applyQueued(self: *App, sid: u64, items: []const proto.QueuedInput) void {
        const view = if (sid == self.view.sid) &self.view else self.saved_views.get(sid) orelse return;
        replaceQueuedEntries(self.gpa, &view.queued, items, view.last_seq, view.stream_layout_cache.shown_rows, nowWallMs(self.io));
        // Its answer was lost (a reconnect) and the entry is gone: Up is free.
        if (self.unqueue_pending.sid == sid and !queueHas(items, self.unqueue_pending.queue_id))
            self.unqueue_pending = .{};
    }

    fn requestUnqueue(self: *App, restore_to_editor: bool) bool {
        if (self.view.queued.items.len == 0) return false;
        // One at a time: a second press before the answer would ask again.
        if (self.unqueue_pending.request_id != 0) return true;
        const queued = newestCancellableQueued(self.view.queued.items) orelse {
            if (hasOptimisticQueued(self.view.queued.items)) {
                self.setNotice("waiting for daemon to confirm queued message…", .{});
            } else if (restore_to_editor) {
                self.setNotice("already sent to the agent (cannot edit)", .{});
            } else {
                self.setNotice("already sent to the agent (cannot cancel)", .{});
            }
            return true;
        };
        const request_id = self.next_input_request_id;
        self.next_input_request_id +%= 1;
        if (self.next_input_request_id == 0) self.next_input_request_id = 1;
        self.conn.send(.{ .unqueue = .{ .sid = self.view.sid, .id = queued.id, .request_id = request_id } }) catch {
            self.setNotice("could not reach the daemon", .{});
            return true;
        };
        self.unqueue_pending = .{
            .request_id = request_id,
            .sid = self.view.sid,
            .queue_id = queued.id,
            .restore_to_editor = restore_to_editor,
        };
        return true;
    }

    /// Up in an empty composer: pull the newest cancellable queued message
    /// back into the composer for editing. Returns true whenever the queue
    /// has entries (so Up never falls through to editor history and causes
    /// accidental duplicates); false only when nothing is queued.
    pub fn takeBackQueued(self: *App) bool {
        return self.requestUnqueue(true);
    }

    /// Ctrl+X: cancel the newest cancellable queued message without copying it
    /// into the composer.
    pub fn cancelQueued(self: *App) bool {
        return self.requestUnqueue(false);
    }

    /// The daemon removed the queued entry. Restore it to the composer on Up
    /// (stripping any matching duplicate at the top of editor history) or drop
    /// it quietly on Ctrl+X, and remove the pinned entry immediately.
    pub fn tookBackQueued(self: *App) void {
        const pending = self.unqueue_pending;
        self.unqueue_pending = .{};
        const view = if (pending.sid == self.view.sid) &self.view else self.saved_views.get(pending.sid) orelse return;
        for (view.queued.items, 0..) |*entry, i| if (entry.id == pending.queue_id) {
            if (pending.restore_to_editor) {
                view.editor.insertSlice(entry.text);
                view.editor.removeLastMatchingHistory(entry.text);
            } else {
                self.setNotice("cancelled queued message", .{});
            }
            entry.deinit(self.gpa);
            _ = view.queued.orderedRemove(i);
            break;
        };
    }

    pub fn acknowledgeInput(self: *App, request_id: u64) void {
        if (request_id == 0) return;
        if (acknowledgeInputInQueued(self.view.queued.items, request_id)) return;
        if (acknowledgeInputInBlocks(self.view.blocks.items, request_id)) return;
        var it = self.saved_views.valueIterator();
        while (it.next()) |saved| {
            if (acknowledgeInputInQueued(saved.*.queued.items, request_id)) return;
            if (acknowledgeInputInBlocks(saved.*.blocks.items, request_id)) return;
        }
    }

    pub fn rejectInput(self: *App, request_id: u64) void {
        if (request_id == 0) return;
        if (rejectInputInQueued(self.gpa, &self.view.queued, request_id)) |rejected| {
            defer self.gpa.free(rejected.text);
            self.view.editor.pushHistory(rejected.text);
            if (self.view.editor.isEmpty()) self.view.editor.insertSlice(rejected.text);
            return;
        }
        if (rejectInputInBlocks(self.gpa, &self.view.blocks, request_id)) |rejected| {
            defer self.gpa.free(rejected.text);
            self.view.editor.pushHistory(rejected.text);
            if (self.view.editor.isEmpty()) self.view.editor.insertSlice(rejected.text);
            if (rejected.prior_state) |state| {
                self.view.state = state;
                self.releaseStreamingBuffers();
                self.view.stream_status_at_ms = 0;
                self.view.turn_started_ms = 0;
                self.view.turn_phase = .idle;
                self.view.phase_started_ms = 0;
                self.syncAnimationTicker();
            }
            self.restoreLatestUnfinishedPlan();
            self.view.layout_epoch +%= 1;
            return;
        }
        var it = self.saved_views.valueIterator();
        while (it.next()) |saved| {
            if (rejectInputInQueued(self.gpa, &saved.*.queued, request_id)) |rejected| {
                defer self.gpa.free(rejected.text);
                saved.*.editor.pushHistory(rejected.text);
                return;
            }
            if (rejectInputInBlocks(self.gpa, &saved.*.blocks, request_id)) |rejected| {
                defer self.gpa.free(rejected.text);
                self.view.editor.pushHistory(rejected.text);
                if (rejected.prior_state) |state| saved.*.state = state;
                return;
            }
        }
    }

    // ------------------------------------------------------ daemon input --

    /// The dispatch scope has already selected the receiving pane for
    /// session traffic. Only the view inside this scope is live here.
    pub fn liveView(self: *App, sid: u64) ?*SessionView {
        return if (sid == self.view.sid) &self.view else null;
    }

    pub fn guestActivity(self: *const App, sid: u64) []const proto.GuestActivity {
        return if (self.guest_activities.get(sid)) |snapshot| snapshot.items else &.{};
    }

    pub fn replaceCatalogGuestActivity(self: *App, sid: u64, items: []const proto.GuestActivity) !void {
        if (items.len == 0) {
            if (self.guest_activities.fetchRemove(sid)) |removed| {
                var snapshot = removed.value;
                snapshot.deinit();
            }
            if (self.top_view) |*top| {
                if (top.selected_sid == sid) {
                    top.selected_activity = null;
                    top.inspecting_activity = false;
                }
            }
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned = try a.alloc(proto.GuestActivity, items.len);
        for (items, owned) |item, *copy| copy.* = .{
            .id = try a.dupe(u8, item.id),
            .parent_id = try a.dupe(u8, item.parent_id),
            .kind = item.kind,
            .name = try a.dupe(u8, item.name),
            .detail = try a.dupe(u8, item.detail),
            .model = try a.dupe(u8, item.model),
            .output = try a.dupe(u8, item.output),
            .started_at_ms = item.started_at_ms,
        };
        const previous = try self.guest_activities.fetchPut(self.gpa, sid, .{
            .arena = arena,
            .items = owned,
        });
        if (previous) |old| {
            var snapshot = old.value;
            snapshot.deinit();
        }
        if (self.top_view) |*top| if (top.selected_sid == sid) if (top.selected_activity) |position| {
            top.selected_activity = @min(position, owned.len - 1);
        };
    }

    pub const handleDaemonLine = daemon_dispatch.handle;

    fn appendStoredBlock(self: *App, b: block.Block) void {
        var rendered = (allocDurableRenderBlock(self.gpa, b) catch return) orelse return;
        self.view.blocks.append(self.gpa, rendered) catch rendered.deinit(self.gpa);
    }

    pub fn applyBlock(self: *App, b: block.Block) void {
        switch (b.body) {
            .user_msg => |u| {
                if (!u.synthetic and !isLegacyRehydration(u.text)) {
                    self.clearCompletedPlan();
                    self.view.plan_proposal_ready = false;
                }
                if (u.synthetic or isLegacyRehydration(u.text)) {
                    const label = rehydrationLabel(self.gpa, u.text) catch return;
                    defer self.gpa.free(label);
                    self.pushDurableBlock(b, .system_note, label, "", .ok);
                } else if (agentInput(self.gpa, u.from, u.display_text, u.text)) |agent| {
                    // Another agent's message: folded, and not the user's
                    // history to recall.
                    defer agent.deinit(self.gpa);
                    self.pushDurableBlock(b, .user_msg, agent.body, agent.from, .ok);
                    self.markAgentMessage(b.seq);
                } else {
                    const label = if (u.attachments.len > 0)
                        layout_mod.mediaLabel(self.gpa, u.attachments) catch null
                    else
                        null;
                    defer if (label) |owned| self.gpa.free(owned);
                    const display_text = u.display_text orelse u.text;
                    consumeQueuedEntry(self.gpa, &self.view.queued, display_text, b.seq);
                    const reconciled = reconcilePendingEcho(self.view.blocks.items, .user_msg, display_text, b.seq, b.turn_id, b.ts);
                    if (reconciled) self.view.layout_epoch +%= 1;
                    if (reconciled) self.attachImagesBySeq(b);
                    if (!reconciled) {
                        self.pushDurableBlock(b, .user_msg, u.display_text orelse u.text, label orelse "", .ok);
                    } else if (label) |owned| {
                        for (self.view.blocks.items) |*rendered| {
                            if (rendered.seq != b.seq) continue;
                            const replacement = self.gpa.dupe(u8, owned) catch return;
                            self.gpa.free(rendered.label);
                            rendered.label = replacement;
                            break;
                        }
                    }
                    // Seed input history from the log (replay covers pre-reboot
                    // messages; live blocks cover this session's submits).
                    self.view.editor.pushHistory(u.display_text orelse u.text);
                }
            },
            .steer => |s| {
                if (agentInput(self.gpa, s.from, s.display_text, s.text)) |agent| {
                    defer agent.deinit(self.gpa);
                    self.pushDurableBlock(b, .steer, agent.body, agent.from, .ok);
                    self.markAgentMessage(b.seq);
                    return;
                }
                const label = if (s.attachments.len > 0) layout_mod.mediaLabel(self.gpa, s.attachments) catch null else null;
                defer if (label) |owned| self.gpa.free(owned);
                const display_text = s.display_text orelse s.text;
                consumeQueuedEntry(self.gpa, &self.view.queued, display_text, b.seq);
                const reconciled = reconcilePendingEcho(self.view.blocks.items, .steer, display_text, b.seq, b.turn_id, b.ts);
                if (reconciled) self.view.layout_epoch +%= 1;
                if (reconciled) self.attachImagesBySeq(b);
                if (!reconciled)
                    self.pushDurableBlock(b, .steer, s.display_text orelse s.text, label orelse "", .ok);
                self.view.editor.pushHistory(s.display_text orelse s.text);
            },
            .assistant_msg => |a| {
                // Finalized text replaces the streaming delta.
                self.releaseStreamingBuffers();
                self.pushDurableBlock(b, .assistant_msg, a.text, "", .ok);
                if (self.view.plan_mode and !self.view.history_loading) self.view.plan_proposal_ready = true;
            },
            .reasoning => |r| {
                // Raw reasoning streams on reasoning_delta; tool-round
                // commentary streams on delta. Finalization ends that channel's
                // current provider round regardless of prior-round residue.
                if (r.commentary) {
                    self.view.delta.clearRetainingCapacity();
                    self.view.stream_layout_cache.reset(self.gpa);
                } else {
                    self.view.reasoning_delta.clearRetainingCapacity();
                }
                self.appendStoredBlock(b);
            },
            .tool_call => |tc| {
                self.pushDurableBlock(b, .tool_call, tc.args_json, tc.name, .ok);
                // A call with nothing queued ahead of it starts immediately.
                if (self.currentInflightCall()) |cur| {
                    if (cur.queued == 0) self.view.call_started_ms = nowWallMs(self.io);
                }
            },
            .tool_result => |tr| {
                const label = if (tr.attachments.len > 0)
                    layout_mod.mediaLabel(self.gpa, tr.attachments) catch null
                else
                    null;
                defer if (label) |owned| self.gpa.free(owned);
                self.pushDurableToolResult(b, tr.inline_body, tr.status, tr.full_body_ref, label orelse "");
                self.view.call_started_ms = if (self.currentInflightCall() != null)
                    nowWallMs(self.io)
                else
                    0;
            },
            .approval => |ap| {
                const txt = if (ap.decision) |d| @tagName(d) else "pending";
                self.pushDurableBlock(b, .approval, txt, "", .ok);
            },
            .plan => |plan| {
                self.setPlan(plan.items);
                self.appendStoredBlock(b);
                self.clearCompletedPlan();
            },
            .system_note => |sn| {
                if (guest_auth.loginRequiredBackend(sn.text) != null) self.view.login_required = true;
                if (!isCompactionStatusNote(sn.text))
                    self.pushDurableBlock(b, .system_note, sn.text, "", .ok);
            },
            .compaction => self.pushDurableBlock(b, .compaction, "context compacted", "", .ok),
            .shell_transcript => |st| {
                const label = layout_mod.shellExitLabel(self.gpa, st) catch return;
                defer self.gpa.free(label);
                self.pushDurableBlock(b, .shell_transcript, st.text, label, .ok);
                if (st.ran) |ran| if (ran.len > 0) {
                    const rendered = &self.view.blocks.items[self.view.blocks.items.len - 1];
                    if (rendered.seq == b.seq and rendered.shell_ran.len == 0)
                        rendered.shell_ran = self.gpa.dupe(u8, ran) catch &.{};
                };
                if (st.styled) |styled| if (styled.len > 0) {
                    const rendered = &self.view.blocks.items[self.view.blocks.items.len - 1];
                    if (rendered.seq == b.seq and rendered.styled.len == 0)
                        rendered.styled = self.gpa.dupe(u8, styled) catch &.{};
                };
            },
        }
        if (!self.view.history_loading and !self.view.history_has_newer)
            self.trimHistoryWindow(true);
    }

    pub fn bufferOlderBlock(self: *App, b: block.Block) void {
        if (self.view.history_page_failed) return;
        if (self.view.history_backfill.items.len > 0 and
            self.view.history_backfill.items[self.view.history_backfill.items.len - 1].seq >= b.seq) return;
        const rendered = allocDurableRenderBlock(self.gpa, b) catch {
            self.view.history_page_failed = true;
            self.clearHistoryBackfill();
            return;
        } orelse return;
        self.view.history_backfill.append(self.gpa, rendered) catch {
            var owned = rendered;
            owned.deinit(self.gpa);
            self.view.history_page_failed = true;
            self.clearHistoryBackfill();
        };
    }

    pub fn finishOlderHistoryPage(self: *App, oldest_seq: u64, has_older: bool) void {
        const anchor = self.view.history_before_seq;
        defer {
            self.view.history_loading = false;
            self.view.history_before_seq = 0;
            self.view.history_after_seq = 0;
            self.view.history_page_failed = false;
        }
        if (self.view.history_page_failed) {
            self.clearHistoryBackfill();
            self.setNotice("could not load older history", .{});
            return;
        }

        const loaded = self.view.history_backfill.items.len;
        self.view.blocks.insertSlice(self.gpa, 0, self.view.history_backfill.items) catch {
            self.clearHistoryBackfill();
            self.setNotice("could not load older history", .{});
            return;
        };
        // Ownership moved into blocks; retain only the scratch allocation.
        self.view.history_backfill.items.len = 0;
        if (oldest_seq > 0) self.view.oldest_seq = oldest_seq;
        self.view.history_complete = !has_older;

        self.trimHistoryWindow(false);
        self.view.history_target_seq = anchor;
        self.resetWindowLayout();
        self.setNotice("loaded {d} older blocks", .{loaded});
    }

    pub fn finishNewerHistoryPage(
        self: *App,
        oldest_seq: u64,
        newest_seq: u64,
        has_newer: bool,
        anchor: u64,
    ) void {
        defer {
            self.view.history_loading = false;
            self.view.history_after_seq = 0;
            self.view.history_page_failed = false;
        }
        if (self.view.history_page_failed) {
            self.clearHistoryBackfill();
            self.setNotice("could not load newer history", .{});
            return;
        }
        const loaded = self.view.history_backfill.items.len;
        self.view.blocks.appendSlice(self.gpa, self.view.history_backfill.items) catch {
            self.clearHistoryBackfill();
            self.setNotice("could not load newer history", .{});
            return;
        };
        self.view.history_backfill.items.len = 0;
        _ = oldest_seq;
        if (newest_seq > self.view.last_seq) self.view.last_seq = newest_seq;
        self.view.history_has_newer = has_newer;
        self.trimHistoryWindow(true);
        self.view.oldest_seq = self.firstWindowSeq();
        self.view.history_target_seq = anchor;
        self.resetWindowLayout();
        self.setNotice("loaded {d} newer blocks", .{loaded});
    }

    pub fn finishReplacementHistoryPage(
        self: *App,
        oldest_seq: u64,
        newest_seq: u64,
        has_older: bool,
        has_newer: bool,
        anchor: u64,
    ) void {
        defer {
            self.view.history_loading = false;
            self.view.history_tail_reload = false;
            self.view.history_page_failed = false;
        }
        if (self.view.history_page_failed) {
            self.clearHistoryBackfill();
            self.setNotice("could not load transcript window", .{});
            return;
        }
        // A snapshot contains delivered messages, but not the daemon's
        // pending steer queue. Reconcile deliveries and carry the rest over.
        self.view.history_backfill.ensureUnusedCapacity(self.gpa, self.view.blocks.items.len) catch {
            self.clearHistoryBackfill();
            self.setNotice("could not load transcript window", .{});
            return;
        };
        for (self.view.history_backfill.items) |incoming| {
            if (incoming.kind == .user_msg or incoming.kind == .steer) {
                consumeQueuedEntry(self.gpa, &self.view.queued, incoming.text, incoming.seq);
                _ = reconcilePendingEcho(self.view.blocks.items, incoming.kind, incoming.text, incoming.seq, incoming.turn_id, incoming.timestamp_ms orelse 0);
            }
        }
        var i: usize = 0;
        while (i < self.view.blocks.items.len) {
            if (self.view.blocks.items[i].pending_echo) {
                self.view.history_backfill.appendAssumeCapacity(self.view.blocks.orderedRemove(i));
            } else {
                i += 1;
            }
        }
        std.mem.swap(std.ArrayList(RenderBlock), &self.view.blocks, &self.view.history_backfill);
        self.clearHistoryBackfill();
        self.view.oldest_seq = oldest_seq;
        if (newest_seq > self.view.last_seq) self.view.last_seq = newest_seq;
        self.view.history_complete = !has_older;
        self.view.history_has_newer = has_newer;
        self.view.history_target_seq = anchor;
        self.resetWindowLayout();
    }

    // -------------------------------------------------------- user input --

    pub fn inputBlockedDuringReconnect(self: *App, text: []const u8) bool {
        if (!self.reconnecting) return false;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (commands.isQuitCommand(trimmed) or commands.isLocalShellInput(text)) return false;
        if (isCommandInput(text)) {
            const head = trimmed[0 .. std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len];
            if (std.mem.eql(u8, head, "/host") or std.mem.eql(u8, head, "/go")) return false;
        }
        self.setNotice("offline — reconnecting; draft kept, submit when connected", .{});
        return true;
    }

    pub fn submitInput(self: *App, text: []const u8) void {
        self.submitInputWithOptions(text, false);
    }

    pub fn submitInputImmediate(self: *App, text: []const u8) void {
        self.submitInputWithOptions(text, true);
    }

    /// Take the composer's draft, keep only staged images whose `[image #N]`
    /// placeholder is still present in the draft text, strip those intact
    /// placeholders, and submit.
    pub fn submitComposer(self: *App, immediate: bool) !void {
        if (self.inputBlockedDuringReconnect(self.view.editor.text.items)) return;
        var active_ids_buf: [4]usize = undefined;
        var active_len: usize = 0;
        var i: usize = 0;
        while (i < self.view.attachments.items.len) {
            const id = self.view.attachments.items[i].id;
            if (id == 0 or Editor.containsImagePlaceholder(self.view.editor.text.items, id)) {
                if (id != 0 and active_len < active_ids_buf.len) {
                    active_ids_buf[active_len] = id;
                    active_len += 1;
                }
                i += 1;
            } else {
                var removed = self.view.attachments.orderedRemove(i);
                removed.deinit(self.gpa);
            }
        }
        if (self.view.attachments.items.len == 0) self.view.next_attachment_id = 1;
        const text = try self.view.editor.takeExpandedWithImageIds(active_ids_buf[0..active_len]);
        defer self.gpa.free(text);
        self.submitInputWithOptions(text, immediate);
    }

    /// Ctrl+Enter with an empty composer while messages are queued: interrupt
    /// the active turn and immediately run the queued message.
    pub fn sendQueuedNow(self: *App) void {
        if (self.inputBlockedDuringReconnect("")) return;
        if (self.view.queued.items.len == 0) return;
        if (self.view.pause != .none) {
            self.setNotice("session is {s}; use /resume before sending input", .{@tagName(self.view.pause)});
            return;
        }
        const request_id = self.next_input_request_id;
        self.next_input_request_id +%= 1;
        if (self.next_input_request_id == 0) self.next_input_request_id = 1;
        self.conn.send(.{ .input = .{
            .sid = self.view.sid,
            .text = "",
            .request_id = request_id,
            .immediate = true,
        } }) catch |err| {
            self.setNotice("send failed — daemon gone? ({t})", .{err});
            return;
        };
        for (self.view.queued.items) |*entry| entry.immediate = true;
        self.setNotice("interrupting turn to send queued message now…", .{});
    }

    fn submitInputWithOptions(self: *App, text: []const u8, immediate: bool) void {
        if (self.inputBlockedDuringReconnect(text)) return;
        // Sent (or run): the composer is empty now, and so is the kept draft.
        // Refused input stays in the composer and keeps its draft as is.
        defer if (self.view.editor.text.items.len == 0) self.syncDraft(&self.view);
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0 and self.view.attachments.items.len == 0) return;
        const is_command = isCommandInput(text);
        // Commands that need no provider work before setup is done.
        const head = trimmed[0 .. std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len];
        const allowed_during_setup = commands.isQuitCommand(trimmed) or
            std.mem.eql(u8, head, "/host") or std.mem.eql(u8, head, "/go") or
            std.mem.eql(u8, head, "/workspace") or std.mem.eql(u8, head, "/search") or
            std.mem.eql(u8, head, "/shutdown") or
            std.mem.eql(u8, head, "/screenshot") or
            (is_command and trimmed[0] == '!');
        if (self.setup.required and !allowed_during_setup) {
            self.beginSetup(true);
            self.setNotice("choose a backend before sending the first prompt", .{});
            return;
        }
        const invocation = if (is_command) commands.skillInvocation(trimmed) else null;
        if (is_command and invocation == null) {
            // Commands are client actions rather than durable user_msg
            // blocks, but they still belong in the local editor history so
            // Up then Enter can repeat them during this client lifetime.
            self.view.editor.pushHistory(trimmed);
            self.runCommand(trimmed);
            return;
        }
        if (self.view.pause != .none) {
            self.setNotice("session is {s}; use /resume before sending input", .{@tagName(self.view.pause)});
            return;
        }
        // A parked question owns the composer: the turn cannot take input
        // until it is answered, so typed text IS the answer (in the user's
        // own words instead of a numbered pick).
        if (self.view.question != null and invocation != null) {
            self.setNotice("answer the pending question before invoking a skill", .{});
            return;
        }
        if (self.view.question != null and trimmed.len > 0) {
            self.view.editor.pushHistory(trimmed);
            // Send before clearing: `trimmed` may alias the editor's buffer.
            self.answerQuestion(trimmed);
            self.view.editor.clear();
            return;
        }
        const was_busy = self.view.state == .running or self.view.state == .awaiting_approval;
        var uploads_buf: [4]proto.AttachmentUpload = undefined;
        const upload_count = @min(self.view.attachments.items.len, uploads_buf.len);
        for (self.view.attachments.items[0..upload_count], 0..) |attachment, i| uploads_buf[i] = .{
            .name = attachment.name,
            .mime = attachment.mime,
            .data_base64 = attachment.data_base64,
        };
        const uploads = uploads_buf[0..upload_count];
        const attachment_label = pendingMediaLabel(self.gpa, self.view.attachments.items[0..upload_count]) catch null;
        defer if (attachment_label) |label| self.gpa.free(label);
        const request_id = self.next_input_request_id;
        self.next_input_request_id +%= 1;
        if (self.next_input_request_id == 0) self.next_input_request_id = 1;
        self.conn.send(.{ .input = .{
            .sid = self.view.sid,
            .text = trimmed,
            .skill = if (invocation) |skill| .{ .name = skill.name, .arguments = skill.arguments } else null,
            .request_id = request_id,
            .attachments = uploads,
            .immediate = immediate and was_busy,
        } }) catch |err| {
            if (err == error.ProtocolLineTooLong)
                self.setNotice("message exceeds the {d} MiB protocol limit", .{proto.max_line_bytes / (1024 * 1024)})
            else
                self.setNotice("send failed — daemon gone? ({t})", .{err});
            return;
        };
        self.clearAttachments();
        if (invocation != null) self.view.editor.pushHistory(trimmed);
        if (was_busy) {
            self.pushQueuedEcho(trimmed, attachment_label orelse "", upload_count, request_id, immediate);
            if (immediate)
                self.setNotice("interrupting turn to send now…", .{})
            else
                self.setNotice("queued for active turn", .{});
        } else {
            // The composer becomes a scrollback card immediately. The turn
            // thread's persisted user_msg will reconcile this local echo.
            self.clearCompletedPlan();
            self.pushInputEchoLabel(.user_msg, trimmed, attachment_label orelse "", request_id, self.view.state);
            self.view.state = .running;
            self.view.spinner_frame = 0;
            self.view.turn_started_ms = nowWallMs(self.io);
            self.view.turn_phase = .starting;
            self.view.phase_started_ms = self.view.turn_started_ms;
            self.syncAnimationTicker();
        }
        self.view.scroll_up = 0;
    }

    pub fn needsAnimationTick(self: *const App) bool {
        return self.meditating or self.view.state == .running or
            self.view.state == .awaiting_approval or
            self.top_view != null or
            self.voice_rt.download != null or
            self.voice_rt.phase != .idle or
            self.ui_animation_active.load(.acquire) or
            (self.catalog_loading and self.picker != null and self.picker_kind.usesCatalog());
    }

    pub fn syncAnimationTicker(self: *App) void {
        self.animation_active.store(self.needsAnimationTick(), .release);
    }

    pub fn recordCellPixels(self: *App, ws: vaxis.Winsize) void {
        if (ws.cols > 0 and ws.rows > 0 and ws.x_pixel > 0 and ws.y_pixel > 0) {
            self.cell_px_w = @as(u32, ws.x_pixel) / ws.cols;
            self.cell_px_h = @as(u32, ws.y_pixel) / ws.rows;
        }
    }

    const ResolvedEffect = struct { kind: effects.Kind, backend: effects.Backend };

    /// Pixel effects need Kitty graphics; without it the request runs on
    /// cells — the same kind when it has a cell renderer (Tetris/Pac-Man),
    /// else a cell sibling — and says so once.
    pub fn resolveEffect(self: *App, requested: effects.Kind) ResolvedEffect {
        if (requested.backend() == .pixel and !self.kitty_graphics) {
            const fallback = requested.fallback();
            if (fallback == requested)
                self.setNotice("{s} on cells — this terminal has no Kitty graphics", .{requested.name()})
            else
                self.setNotice("{s} needs Kitty graphics — this terminal has none; using {s}", .{ requested.name(), fallback.name() });
            return .{ .kind = fallback, .backend = .cell };
        }
        return .{ .kind = requested, .backend = requested.backend() };
    }

    /// Pixel effects ship a frame before every draw. Runs in the main loop
    /// with the tty writer in hand; cell effects are untouched. A terminal
    /// that refuses mid-flight degrades to the cell fallback.
    pub fn pumpPixelEffect(self: *App, vx: *vaxis.Vaxis, tty: *std.Io.Writer) void {
        const engine = if (self.effect_engine) |*e| e else return;
        if (!engine.isPixel()) return;
        if (self.screensaver_active or self.ui_animation != null) {
            engine.setSky(self.effectSky());
            engine.transmit(vx, tty) catch |err| {
                const requested = engine.kind();
                self.kitty_graphics = false;
                _ = self.resetEffectEngine(requested);
                self.setNotice("Kitty graphics failed ({t}); {s} on cells", .{ err, requested.fallback().name() });
            };
        } else if (engine.hasImage()) {
            engine.release(vx, tty);
        }
    }

    fn skyObserver(self: *App) daybreak.Observer {
        if (self.sky_observer) |observer| return observer;
        const observer = daybreak.observerFromSystem(self.gpa, self.io, self.environ);
        self.sky_observer = observer;
        return observer;
    }

    /// The optional last word of `/screensaver daybreak …`: an hour (0-24)
    /// pins today's sky at that hour, `cycle` sweeps a day every two minutes,
    /// nothing follows the real sun. Other effects take no such word.
    pub fn applySkyArg(self: *App, kind: effects.Kind, arg: ?[]const u8) bool {
        self.sky_override = null;
        const value = arg orelse return true;
        if (kind != .daybreak) {
            self.setNotice("{s} takes no hour; only daybreak follows the sun", .{kind.name()});
            return false;
        }
        if (std.mem.eql(u8, value, "cycle")) {
            self.sky_override = .cycle;
            return true;
        }
        if (std.fmt.parseFloat(f32, value)) |hour| {
            if (hour >= 0 and hour <= 24) {
                self.sky_override = .{ .hour = hour };
                return true;
            }
        } else |_| {}
        self.setNotice("usage: /screensaver daybreak [<hour 0-24>|cycle]", .{});
        return false;
    }

    /// The sky sun-following effects see: the real sun over the machine's
    /// place, now — unless a `/screensaver` argument or
    /// `MARLIN_DAYBREAK_HOUR` (a number, or `cycle`) picks today's hour.
    fn effectSky(self: *App) daybreak.Sky {
        const observer = self.skyObserver();
        const clock = daybreak.localClock(self.io);
        const cycling_hour: f32 = @as(f32, @floatFromInt(@mod(clock.unix_ms, 120_000))) / 120_000.0 * 24.0;
        var hour: ?f32 = null;
        if (self.sky_override) |override| {
            hour = switch (override) {
                .cycle => cycling_hour,
                .hour => |h| h,
            };
        } else if (self.environ) |env| {
            if (env.get("MARLIN_DAYBREAK_HOUR")) |value| {
                hour = if (std.mem.eql(u8, value, "cycle")) cycling_hour else std.fmt.parseFloat(f32, value) catch null;
            }
        }
        var at: f64 = @floatFromInt(clock.unix);
        if (hour) |h| {
            const midnight = @as(f64, @floatFromInt(clock.unix)) - @as(f64, @floatFromInt(clock.seconds_of_day));
            at = midnight + @as(f64, @mod(h, 24.0)) * 3600.0;
        }
        return daybreak.skyFor(at, observer);
    }

    pub fn resetEffectEngine(self: *App, requested: effects.Kind) bool {
        const resolved = self.resolveEffect(requested);
        const kind = resolved.kind;
        var seed_bytes: [8]u8 = undefined;
        self.io.random(&seed_bytes);
        if (self.effect_engine) |*engine| engine.deinit();
        self.effect_engine = effects.Engine.init(self.gpa, kind, 1, resolved.backend);
        if (kind == .daybreak and resolved.backend == .pixel) {
            // Say where the sun is being computed for, once, so a wrong guess is visible.
            const observer = self.skyObserver();
            const zone = observer.zone();
            const preview: []const u8 = if (self.sky_override) |override| switch (override) {
                .cycle => " · a day every two minutes",
                .hour => " · pinned to today's hour",
            } else "";
            self.setNotice("daybreak follows the sun over {s}{s}{d:.1}°, {d:.1}° ({t}){s}", .{
                zone,
                if (zone.len > 0) " at " else "",
                observer.lat,
                observer.lon,
                observer.source,
                preview,
            });
        }
        self.effect_engine.?.setCellPixels(self.cell_px_w, self.cell_px_h);
        self.effect_engine.?.setGraphics(self.kitty_graphics);
        self.effect_engine.?.setOrbColors(self.terminal_theme.foreground, self.terminal_theme.background);
        self.effect_engine.?.reset(
            @intCast(@min(self.term_cols, std.math.maxInt(u16))),
            self.term_rows,
            std.mem.readInt(u64, &seed_bytes, .little),
        ) catch {
            self.effect_engine.?.deinit();
            self.effect_engine = null;
            self.setNotice("could not start {s} effect", .{kind.name()});
            return false;
        };
        return true;
    }

    pub fn startUiAnimation(self: *App, kind: effects.Kind) void {
        if (!self.resetEffectEngine(kind)) return;
        self.screensaver_active = false;
        self.ui_animation = kind;
        self.ui_animation_frame = 0;
        self.ui_animation_active.store(true, .release);
        self.fast_effect_active.store(self.effect_engine.?.kind() == .orb, .release);
        self.syncAnimationTicker();
    }

    pub fn startScreensaver(self: *App, kind: effects.Kind) void {
        if (!self.resetEffectEngine(kind)) return;
        self.ui_animation = null;
        self.ui_animation_frame = 0;
        self.screensaver_active = true;
        self.ui_animation_active.store(true, .release);
        self.fast_effect_active.store(self.effect_engine.?.kind() == .orb, .release);
        self.clearPending();
        self.syncAnimationTicker();
    }

    pub fn dismissScreensaver(self: *App) bool {
        if (!self.screensaver_active) return false;
        self.screensaver_active = false;
        self.ui_animation_active.store(false, .release);
        self.fast_effect_active.store(false, .release);
        self.recordUserActivity();
        self.refresh_requested = true;
        self.syncAnimationTicker();
        return true;
    }

    /// Turn the paced reveal on or off. Turning it on mid-reply starts from
    /// what is already on screen instead of hiding it again.
    pub fn setStreamPacing(self: *App, enabled: bool) void {
        if (enabled and !self.stream_pacing) self.view.stream_pacer.revealed = self.view.stream_layout_cache.committedRows();
        self.stream_pacing = enabled;
    }

    /// One frame of streamed-text pacing for the visible session.
    pub fn paceStream(self: *App) void {
        if (!self.stream_pacing or self.view.delta.items.len == 0) {
            self.view.stream_pacer.reset();
            self.stream_pacing_active.store(false, .release);
            return;
        }
        const behind = self.view.stream_pacer.tick(self.view.stream_layout_cache.committedRows(), nowWallMs(self.io));
        self.stream_pacing_active.store(behind, .release);
    }

    pub fn recordUserActivity(self: *App) void {
        const now = nowWallMs(self.io);
        self.view.recap.last_activity_ms = now;
        self.presence_last_activity_ms = now;
        const deadline = if (self.screensaver_timeout_ms == 0)
            0
        else
            now +| @as(i64, @intCast(self.screensaver_timeout_ms));
        self.screensaver_deadline_ms.store(deadline, .release);
    }

    pub fn maybeRequestRecap(self: *App, now: i64) void {
        if (!self.recaps_supported or self.view.history_loading or !self.view.editor.isEmpty()) return;
        if (self.sessionSummary(self.view.sid)) |summary| if (summary.parent_sid != null) return;
        if (!self.view.recap.due(self.view.state, self.view.last_seq, now)) return;
        self.conn.send(.{ .session_recap = .{ .sid = self.view.sid, .seq = self.view.last_seq } }) catch return;
        self.view.recap.pending_seq = self.view.last_seq;
        self.view.recap.attempted_seq = self.view.last_seq;
    }

    fn sendPresence(self: *App, force: bool) void {
        const now = nowWallMs(self.io);
        const active = self.terminal_focused and now - self.presence_last_activity_ms < 120_000;
        if (!force and active == self.presence_reported_active and now - self.presence_last_sent_ms < 10_000) return;
        self.conn.send(.{ .presence = .{
            .kind = .terminal,
            .active = active,
        } }) catch return;
        self.presence_last_sent_ms = now;
        self.presence_reported_active = active;
    }

    pub fn maybeStartScreensaver(self: *App) void {
        if (self.screensaver_active or self.screensaver_timeout_ms == 0) return;
        // A long build in the shell tab is not idleness.
        if (self.local.state != null or shell_tab.active(self)) return;
        const deadline = self.screensaver_deadline_ms.load(.acquire);
        if (deadline != 0 and nowWallMs(self.io) >= deadline) self.startScreensaver(self.screensaver_kind);
    }

    pub fn maybeRequestGitStatus(self: *App, now: i64) void {
        if (!self.git_supported) return;
        const changed = self.git_sid != self.view.sid or !std.mem.eql(u8, self.git_cwd.items, self.view.cwd.items);
        if (changed) {
            self.git_label.clearRetainingCapacity();
            self.git_cwd.clearRetainingCapacity();
            self.git_cwd.appendSlice(self.gpa, self.view.cwd.items) catch return;
            self.git_sid = self.view.sid;
        }
        if (!changed and now < self.git_next_poll_ms) return;
        self.git_next_poll_ms = now + 5_000;
        self.conn.send(.{ .session_git_status = .{ .sid = self.view.sid } }) catch {};
    }

    pub fn tickUiAnimation(self: *App) void {
        self.maybeStartScreensaver();
        if (self.ui_animation == null and !self.screensaver_active) return;
        if (self.effect_engine) |*engine| engine.tick();
        if (self.screensaver_active) return;
        self.ui_animation_frame += 1;
        const frame_limit = if (self.effect_engine != null and self.effect_engine.?.kind() == .rocket) @import("rocket.zig").loop_frames else if (self.fast_effect_active.load(.acquire)) fast_transient_animation_frames else transient_animation_frames;
        if (self.ui_animation_frame >= frame_limit) {
            self.ui_animation = null;
            self.ui_animation_frame = 0;
            self.ui_animation_active.store(false, .release);
            self.fast_effect_active.store(false, .release);
            self.refresh_requested = true;
            self.syncAnimationTicker();
        }
    }

    pub fn clearCouncilEdit(self: *App) void {
        self.council_edit_name.clearRetainingCapacity();
        for (self.council_edit_models.items) |model| self.gpa.free(model);
        self.council_edit_models.clearRetainingCapacity();
    }

    pub fn clearCouncils(self: *App) void {
        for (self.councils.items) |*council| council.deinit(self.gpa);
        self.councils.clearRetainingCapacity();
    }

    pub fn applyCouncils(self: *App, councils: []const proto.CouncilInfo) void {
        self.clearCouncils();
        for (councils) |info| {
            var owned = OwnedCouncil{ .name = self.gpa.dupe(u8, info.name) catch return };
            for (info.models) |model| {
                const copy = self.gpa.dupe(u8, model) catch break;
                owned.models.append(self.gpa, copy) catch {
                    self.gpa.free(copy);
                    break;
                };
            }
            self.councils.append(self.gpa, owned) catch {
                owned.deinit(self.gpa);
                return;
            };
        }
        if (self.council_list_pending) {
            self.council_list_pending = false;
            self.openCouncilList();
        } else if (self.picker_kind == .council_list and self.picker != null and self.councils.items.len == 0) {
            self.picker = null;
            self.picker_filter.clearRetainingCapacity();
            self.setNotice("no councils configured — /council new <name>", .{});
        }
        if (self.council_detail_name.items.len > 0 and self.councilByName(self.council_detail_name.items) == null) {
            self.closeCouncilDetail();
            self.setNotice("that council no longer exists", .{});
        }
        if (!self.council_notice_pending) return;
        self.council_notice_pending = false;
        self.notice.clearRetainingCapacity();
        if (self.councils.items.len == 0) {
            self.notice.appendSlice(self.gpa, "councils · none — /council new <name>") catch {};
            return;
        }
        self.notice.appendSlice(self.gpa, "councils · ") catch return;
        for (self.councils.items, 0..) |council, i| {
            if (i > 0) self.notice.appendSlice(self.gpa, " · ") catch return;
            self.notice.print(self.gpa, "{s} ({d} models)", .{ council.name, council.models.items.len }) catch return;
        }
    }

    pub fn councilByName(self: *const App, name: []const u8) ?*const OwnedCouncil {
        for (self.councils.items) |*council| {
            if (std.mem.eql(u8, council.name, name)) return council;
        }
        return null;
    }

    // ------------------------------------------------------------ voice --
    pub const initVoiceFromConfig = voice_ui.initVoiceFromConfig;
    pub const voiceOnDaemon = voice_ui.voiceOnDaemon;
    pub const voiceStatusNotice = voice_ui.voiceStatusNotice;
    pub const startVoiceSetup = voice_ui.startVoiceSetup;
    pub const remoteVoiceHost = voice_ui.remoteVoiceHost;
    pub const requestRemoteVoice = voice_ui.requestRemoteVoice;
    pub const applyRemoteVoiceStatus = voice_ui.applyRemoteVoiceStatus;
    pub const remoteVoiceProgress = voice_ui.remoteVoiceProgress;
    pub const remoteVoiceSetupDone = voice_ui.remoteVoiceSetupDone;
    pub const remoteVoiceTranscript = voice_ui.remoteVoiceTranscript;
    pub const insertVoiceTranscript = voice_ui.insertVoiceTranscript;
    pub const voiceWizardEngineChosen = voice_ui.voiceWizardEngineChosen;
    pub const voiceWizardModeChosen = voice_ui.voiceWizardModeChosen;
    pub const finishVoiceSetup = voice_ui.finishVoiceSetup;
    pub const voiceTick = voice_ui.voiceTick;
    pub const voiceDownloadFinished = voice_ui.voiceDownloadFinished;
    pub const voiceCancelDownload = voice_ui.voiceCancelDownload;
    pub const startVoiceRecording = voice_ui.startVoiceRecording;
    pub const prewarmVoiceModel = voice_ui.prewarmVoiceModel;
    pub const stopVoiceRecording = voice_ui.stopVoiceRecording;
    pub const abortVoiceRecording = voice_ui.abortVoiceRecording;
    pub const handleVoiceEvent = voice_ui.handleVoiceEvent;
    pub const handleVoiceKey = voice_ui.handleVoiceKey;

    pub fn flushFileCopy(self: *App, vx: *vaxis.Vaxis, writer: *std.Io.Writer, arena: std.mem.Allocator) !void {
        if (!self.file_copy_pending) return;
        self.file_copy_pending = false;
        defer self.pressed_file_link.clearRetainingCapacity();
        const path = try markdown.fileLinkPath(arena, self.pressed_file_link.items) orelse {
            self.setNotice("cannot copy this file path", .{});
            return;
        };
        vx.copyToSystemClipboard(writer, path, arena) catch {
            self.setNotice("clipboard copy failed", .{});
            return;
        };
        self.setNotice("copied file path", .{});
    }

    pub fn stageClipboard(self: *App, text: []const u8) void {
        if (text.len == 0) {
            self.setNotice("last tool output is empty", .{});
            return;
        }
        self.clipboard_pending.clearRetainingCapacity();
        self.clipboard_pending.appendSlice(self.gpa, text) catch {
            self.setNotice("could not stage clipboard output", .{});
        };
    }

    const ToolResultSource = struct { name: []const u8, arg: ?[]const u8 };

    /// Which call produced the tool_result at `idx`. Results persist in
    /// call order within a turn, so the k-th result pairs with the turn's
    /// k-th call (the same positional invariant scanToolBatch folds by).
    pub fn toolResultSource(self: *const App, idx: usize) ToolResultSource {
        const turn_id = self.view.blocks.items[idx].turn_id;
        var start = idx;
        while (start > 0 and self.view.blocks.items[start - 1].turn_id == turn_id) start -= 1;
        var result_ord: usize = 0;
        for (self.view.blocks.items[start..idx]) |rb| {
            if (rb.kind == .tool_result) result_ord += 1;
        }
        var seen: usize = 0;
        for (self.view.blocks.items[start..]) |rb| {
            if (rb.kind != .tool_call) continue;
            if (seen == result_ord) return .{
                .name = toolDisplayName(rb.label),
                .arg = toolDisplayArg(rb.label, rb.text, self.view.cwd.items),
            };
            seen += 1;
        }
        return .{ .name = "tool", .arg = null };
    }

    /// Stage the human-readable copy source for the frame-loop notice.
    pub fn setClipboardDesc(self: *App, src: ToolResultSource) void {
        const max_arg = 48;
        self.clipboard_desc.clearRetainingCapacity();
        self.clipboard_desc.appendSlice(self.gpa, src.name) catch return;
        const arg = src.arg orelse return;
        if (arg.len == 0) return;
        self.clipboard_desc.append(self.gpa, ' ') catch return;
        self.clipboard_desc.appendSlice(self.gpa, arg[0..@min(arg.len, max_arg)]) catch return;
        if (arg.len > max_arg) self.clipboard_desc.appendSlice(self.gpa, "…") catch return;
    }

    pub fn copyLastToolOutput(self: *App) void {
        var i = self.view.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const rendered = self.view.blocks.items[i];
            if (rendered.kind != .tool_result) continue;
            // The result may be folded out of view ("Ran N commands"), so
            // name its source; a silent copy of invisible bytes reads as
            // clipboard corruption.
            self.setClipboardDesc(self.toolResultSource(i));
            if (rendered.full_body_ref) |ref| {
                self.blob_requests.append(self.gpa, null) catch {};
                self.conn.send(.{ .blob_get = .{ .hash = ref } }) catch {
                    _ = self.blob_requests.pop();
                    self.setNotice("could not request full tool output", .{});
                    return;
                };
                self.setNotice("fetching full output of {s}…", .{self.clipboard_desc.items});
            } else {
                self.stageClipboard(rendered.text);
            }
            return;
        }
        self.setNotice("no tool output to copy", .{});
    }

    /// `!c`: copy the last reply the way dragging over it would — the
    /// rendered prose only, no tool calls, results, or reasoning. Wrapping
    /// needs the terminal's grapheme widths, so the frame loop resolves it.
    /// A shell that ended after the last reply is what was just read, so its
    /// output (plain text, as the shell printed it) is copied instead.
    pub fn copyLastReply(self: *App) void {
        var i = self.view.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = self.view.blocks.items[i];
            if (b.kind == .assistant_msg and b.text.len > 0) break;
            if (b.kind != .shell_transcript) continue;
            const text = std.mem.trim(u8, b.text, " \t\r\n");
            if (text.len == 0) {
                self.setNotice("the shell printed nothing to copy", .{});
                return;
            }
            self.yank_register.clearRetainingCapacity();
            self.yank_register.appendSlice(self.gpa, text) catch {};
            self.setClipboardDesc(.{ .name = "shell", .arg = null });
            self.stageClipboard(text);
            return;
        }
        if (self.lastReplyTurn() == null) {
            self.setNotice("no reply to copy", .{});
            return;
        }
        self.reply_copy_pending = true;
    }

    fn lastReplyTurn(self: *const App) ?u64 {
        var i = self.view.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = self.view.blocks.items[i];
            if (b.kind == .assistant_msg and b.text.len > 0) return b.turn_id;
        }
        return null;
    }

    /// Every assistant message of the last replying turn, rendered and
    /// copied through the same path as a mouse selection, one blank line
    /// between messages that tool calls separated.
    pub fn lastReplyText(self: *const App, arena: std.mem.Allocator, win: vaxis.Window, width: usize) ![]const u8 {
        const turn = self.lastReplyTurn() orelse return "";
        var out: std.ArrayList(u8) = .empty;
        for (self.view.blocks.items) |b| {
            if (b.kind != .assistant_msg or b.turn_id != turn) continue;
            var lines: std.ArrayList(Line) = .empty;
            try markdown.wrapMarkdownIn(arena, self.view.cwd.items, &lines, b.text, width);
            if (lines.items.len == 0) continue;
            const all = Selection.init(.{ .line = 0, .col = 0 }, .{ .line = lines.items.len - 1, .col = std.math.maxInt(usize) });
            const text = std.mem.trim(u8, try selectedText(arena, win, lines.items, all), " \n");
            if (text.len == 0) continue;
            if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
            try out.appendSlice(arena, text);
        }
        return out.items;
    }

    /// Never interpret a remote session path on this machine.
    pub fn localShellCwd(self: *const App) []const u8 {
        if (!self.remote_transport and self.view.cwd.items.len != 0) return self.view.cwd.items;
        if (self.terminal_restore_cwd.items.len > 0) return self.terminal_restore_cwd.items;
        return ".";
    }

    pub fn shellEscape(self: *App, command: []const u8) void {
        self.local.run(self, std.mem.trim(u8, command, " \t"), false);
    }

    pub fn copyCommand(self: *App, output: ?[]const u8) void {
        const text = output orelse return self.setNotice("shell output unavailable", .{});
        if (text.len == 0) return self.setNotice("the shell printed nothing to copy", .{});
        self.setClipboardDesc(.{ .name = "shell", .arg = null });
        self.stageClipboard(text);
    }

    /// Sticky prompt rows and their separator are decorative duplicates of
    /// durable transcript lines. Mouse/copy coordinates map only the
    /// contiguous body below them; the original prompt remains selectable
    /// through ordinary scrollback.
    pub fn visibleLineAtRow(self: *const App, row: usize) ?usize {
        if (row >= self.view.last_view_h) return null;
        if (self.view.last_pinned_rows == 0 and self.view.last_body_rows == 0) {
            const line = self.view.last_first_visible + row;
            return if (line < self.view.last_total_lines) line else null;
        }
        if (row < self.view.last_pinned_rows) return null;
        const body_row = row - self.view.last_pinned_rows;
        if (body_row < self.view.last_body_rows)
            return self.view.last_body_first + body_row;
        return null;
    }

    pub fn lineVisible(self: *const App, line: usize) bool {
        if (self.view.last_pinned_rows == 0 and self.view.last_body_rows == 0)
            return line < self.view.last_total_lines and
                line >= self.view.last_first_visible and line < self.view.last_first_visible + self.view.last_view_h;
        return line >= self.view.last_body_first and line < self.view.last_body_first + self.view.last_body_rows;
    }

    /// A left press on a code panel's header row copies the block's raw
    /// text: stage it for the OSC52 path the way !c does. Returns true when
    /// the click was consumed. Layout is cache-backed, so re-deriving it for
    /// one click costs no more than a frame does.
    pub fn stageCodeBlockCopy(self: *App, line_index: usize) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const lines = layoutView(arena_state.allocator(), self, @intCast(@min(self.term_cols, std.math.maxInt(u16)))) catch return false;
        if (line_index >= lines.len()) return false;
        const payload = lines.at(line_index).copy_payload orelse return false;
        if (payload.len == 0) return false;
        self.clipboard_pending.clearRetainingCapacity();
        self.clipboard_pending.appendSlice(self.gpa, payload) catch return false;
        self.clipboard_desc.clearRetainingCapacity();
        self.clipboard_desc.appendSlice(self.gpa, "code block") catch {};
        return true;
    }

    /// Enter transcript copy mode with the cursor on the bottom visible line.
    pub fn enterCopyMode(self: *App) void {
        if (self.view.last_total_lines == 0) return;
        var row = self.view.last_view_h;
        while (row > 0) {
            row -= 1;
            if (self.visibleLineAtRow(row)) |line| {
                self.copy_cursor = .{ .line = line, .col = 0 };
                self.copy_linewise = false;
                self.setNotice("copy mode · hjkl move · v/V select · y yank · Esc exit", .{});
                return;
            }
        }
    }

    /// Keep the copy cursor inside the visible window by adjusting scroll_up
    /// (geometry from the previous frame; draw clamps the rest).
    pub fn followCopyCursor(self: *App) void {
        const cursor = self.copy_cursor orelse return;
        if (self.lineVisible(cursor.line)) return;
        const total = self.view.last_total_lines;
        const view = @max(self.view.last_view_h, 1);
        if (total <= view) {
            self.view.scroll_up = 0;
            return;
        }
        const max_scroll = total - view;
        var first = total - view - @min(self.view.scroll_up, max_scroll);
        if (cursor.line < first) first = cursor.line;
        if (cursor.line >= first + view) first = cursor.line + 1 - view;
        self.view.scroll_up = max_scroll - @min(first, max_scroll);
    }

    /// Clamp the cursor into the (possibly non-contiguous) visible view.
    pub fn clampCopyCursorToView(self: *App) void {
        var cursor = self.copy_cursor orelse return;
        if (self.lineVisible(cursor.line)) return;
        if (self.view.last_view_h == 0) return;
        const first = self.visibleLineAtRow(0) orelse return;
        const last = self.visibleLineAtRow(self.view.last_view_h - 1) orelse first;
        cursor.line = if (cursor.line < first) first else last;
        self.copy_cursor = cursor;
        if (self.view.sel_anchor != null) self.updateCopySelection(cursor);
    }

    pub fn updateCopySelection(self: *App, cursor: SelectionPoint) void {
        const a = self.view.sel_anchor orelse return;
        if (self.copy_linewise) {
            const lo = @min(a.line, cursor.line);
            const hi = @max(a.line, cursor.line);
            self.view.sel_anchor = .{ .line = lo, .col = 0 };
            self.view.sel_head = .{ .line = hi, .col = std.math.maxInt(usize) };
        } else {
            self.view.sel_head = cursor;
        }
    }

    pub fn yankSelection(self: *App, cursor: SelectionPoint) void {
        if (self.view.sel_anchor == null) {
            // Bare y yanks the whole cursor line, vim's yy in spirit.
            self.copy_linewise = true;
            self.view.sel_anchor = cursor;
        }
        self.updateCopySelection(cursor);
        if (!self.copy_linewise) self.view.sel_head = cursor;
        self.view.copy_pending = true;
        self.view.sel_clear_after_copy = true;
        self.copy_cursor = null; // yank ends copy mode
    }

    pub fn selection(self: *const App) ?Selection {
        const a = self.view.sel_anchor orelse return null;
        return Selection.init(a, self.view.sel_head);
    }

    pub fn openPicker(self: *App, kind: PickerKind) void {
        self.picker_kind = kind;
        self.model_rows = null;
        self.model_scroll = 0;
        self.picker = 0;
        self.picker_filter.clearRetainingCapacity();
        defer self.syncAnimationTicker();
        if (kind == .council) return;
        const current = self.pickerCurrent();
        for (self.pickerSource(), 0..) |item, i| {
            const selected = if (kind == .session)
                (self.sessionIdForLabel(item) orelse 0) == self.view.sid
            else
                std.mem.eql(u8, item, current);
            if (selected) {
                self.picker = i;
                break;
            }
        }
    }

    pub fn closePicker(self: *App) void {
        self.picker = null;
        self.navigator.clear();
        self.picker_filter.clearRetainingCapacity();
        self.syncAnimationTicker();
    }

    pub fn requestModelCatalog(self: *App) void {
        self.sendModelList(false);
    }

    /// Ctrl+R in the model picker: ask the daemon to bypass its catalog
    /// cache and fetch every provider's list again.
    pub fn refreshModelCatalog(self: *App) void {
        self.sendModelList(true);
    }

    fn sendModelList(self: *App, refresh: bool) void {
        self.conn.send(.{ .model_list = .{ .refresh = refresh } }) catch {
            self.catalog_loading = false;
            self.syncAnimationTicker();
            return;
        };
        self.catalog_loading = true;
        self.syncAnimationTicker();
    }

    pub fn openTop(self: *App) void {
        self.notice.clearRetainingCapacity();
        self.top_view = .{ .selected_sid = self.view.sid };
        self.syncAnimationTicker();
    }

    pub fn closeTop(self: *App) void {
        self.top_view = null;
        self.syncAnimationTicker();
    }

    pub fn topRows(self: *const App, arena: std.mem.Allocator) ![]const top_view.RowView {
        const rows = try arena.alloc(top_view.RowView, self.sessions.items.len);
        for (self.sessions.items, 0..) |session, i| {
            const activity = self.guestActivity(session.sid);
            var agents: usize = 0;
            var processes: usize = 0;
            for (activity) |item| switch (item.kind) {
                .agent => agents += 1,
                .process => processes += 1,
                .tool => {},
            };
            rows[i] = .{
                .sid = session.sid,
                .parent_sid = session.parent_sid,
                .kind = session.kind,
                .state = session.state,
                .pause = session.pause,
                .created_at = session.created_at,
                .title = session.title,
                .cwd = session.cwd,
                .model = session.model,
                .activity_count = activity.len,
                .agent_count = agents,
                .process_count = processes,
            };
        }
        return rows;
    }

    pub fn topActivityGroups(self: *const App, arena: std.mem.Allocator) ![]const top_view.ActivityGroup {
        const groups = try arena.alloc(top_view.ActivityGroup, self.sessions.items.len);
        for (self.sessions.items, 0..) |session, i| groups[i] = .{ .sid = session.sid, .items = self.guestActivity(session.sid) };
        return groups;
    }

    fn topWorkRows(self: *const App, arena: std.mem.Allocator) ![]const top_view.WorkRow {
        return top_view.workRows(arena, try self.topRows(arena), try self.topActivityGroups(arena));
    }

    fn selectTopWorkRow(self: *App, row: top_view.WorkRow, fallback: usize) void {
        const view = if (self.top_view) |*top| top else return;
        view.selected_fallback = fallback;
        switch (row) {
            .session => |session| {
                view.selected_sid = session.sid;
                view.selected_activity = null;
            },
            .activity => |activity| {
                view.selected_sid = activity.sid;
                view.selected_activity = activity.position;
            },
        }
        view.confirm_kill = null;
    }

    pub fn topSelectedIndex(self: *const App) ?usize {
        const view = self.top_view orelse return null;
        if (self.sessions.items.len == 0) return null;
        if (view.selected_sid) |sid| for (self.sessions.items, 0..) |session, i| {
            if (session.sid == sid) return i;
        };
        return @min(view.selected_fallback, self.sessions.items.len - 1);
    }

    fn topDisplayIndex(self: *const App, sid: u64) ?usize {
        if (self.top_view == null) return null;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const rows = self.topWorkRows(arena_state.allocator()) catch return null;
        for (rows, 0..) |row, i| switch (row) {
            .session => |session| if (session.sid == sid) return i,
            .activity => {},
        };
        return null;
    }

    pub fn normalizeTopSelection(self: *App) void {
        if (self.top_view == null) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const rows = self.topWorkRows(arena_state.allocator()) catch return;
        if (rows.len == 0) {
            self.top_view.?.selected_sid = null;
            self.top_view.?.selected_activity = null;
            return;
        }
        if (top_view.selectedWorkIndex(rows, self.top_view.?.selected_sid, self.top_view.?.selected_activity)) |i| {
            self.top_view.?.selected_fallback = i;
            return;
        }
        const i = @min(self.top_view.?.selected_fallback, rows.len - 1);
        self.selectTopWorkRow(rows[i], i);
    }

    pub fn moveTopSelection(self: *App, delta: isize) void {
        if (self.top_view == null) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const rows = self.topWorkRows(arena_state.allocator()) catch return;
        if (rows.len == 0) return;
        const current = top_view.selectedWorkIndex(rows, self.top_view.?.selected_sid, self.top_view.?.selected_activity) orelse @min(self.top_view.?.selected_fallback, rows.len - 1);
        const next: usize = if (delta < 0)
            current -| @as(usize, @intCast(-delta))
        else
            @min(current + @as(usize, @intCast(delta)), rows.len - 1);
        self.selectTopWorkRow(rows[next], next);
    }

    pub fn setTopEdgeSelection(self: *App, last: bool) void {
        if (self.top_view == null) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const rows = self.topWorkRows(arena_state.allocator()) catch return;
        if (rows.len == 0) return;
        const i = if (last) rows.len - 1 else 0;
        self.selectTopWorkRow(rows[i], i);
    }

    pub fn archiveTopSession(self: *App, sid: u64) void {
        for (self.sessions.items) |session| {
            if (!self.sessionBelongsToTree(session.sid, sid)) continue;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.setNotice("cannot archive a running session tree", .{});
                return;
            }
        }
        if (sid == self.view.sid) {
            self.closeTop();
            self.archiveCurrentSession();
            return;
        }
        self.conn.send(.{ .session_archive = .{ .sid = sid } }) catch {
            self.setNotice("could not archive session", .{});
            return;
        };
        var handle_buf: session_handle.Full = undefined;
        self.setNotice("archiving session {s}", .{self.displaySessionHandle(&handle_buf, sid)});
    }

    pub fn killTopSession(self: *App, sid: u64) void {
        var fallback: ?u64 = null;
        if (sid == self.view.sid) {
            if (self.sessionSummary(sid)) |current| {
                if (current.parent_sid) |parent_sid| {
                    if (self.sessionSummary(parent_sid) != null) fallback = parent_sid;
                }
            }
            if (fallback == null) {
                for (self.recent_sessions.items) |candidate_sid| {
                    if (!self.sessionBelongsToTree(candidate_sid, sid) and self.sessionSummary(candidate_sid) != null) {
                        fallback = candidate_sid;
                        break;
                    }
                }
            }
        }
        self.conn.send(.{ .session_kill = .{ .sid = sid } }) catch {
            self.setNotice("could not kill session", .{});
            return;
        };
        if (sid == self.view.sid) {
            self.closeTop();
            if (fallback) |fallback_sid| {
                self.switchSession(fallback_sid, true) catch self.setNotice("session killed, but could not switch sessions", .{});
            } else {
                self.newSession() catch self.setNotice("session killed; use /new to continue", .{});
            }
        } else {
            var handle_buf: session_handle.Full = undefined;
            self.setNotice("killing session {s}", .{self.displaySessionHandle(&handle_buf, sid)});
        }
    }

    const EffortChoices = struct { model: []const u8, names: []const []const u8 };

    pub fn replaceEfforts(self: *App, entries: []const proto.ModelEfforts) !void {
        var arena = self.effort_arena.promote(self.gpa);
        defer self.effort_arena = arena.state;
        _ = arena.reset(.free_all);
        self.catalog_efforts = &.{};
        const alloc = arena.allocator();
        var choices: std.ArrayList(EffortChoices) = .empty;
        for (entries) |entry| {
            if (entry.levels.len == 0) continue;
            const names = try alloc.alloc([]const u8, entry.levels.len + 1);
            names[0] = "auto";
            for (entry.levels, names[1..]) |*level, *name| name.* = try alloc.dupe(u8, level.name());
            try choices.append(alloc, .{ .model = try alloc.dupe(u8, entry.model), .names = names });
        }
        self.catalog_efforts = choices.items;
    }

    pub fn effortChoices(self: *const App) []const []const u8 {
        for (self.catalog_efforts) |entry| {
            if (std.mem.eql(u8, self.view.model.items, entry.model)) return entry.names;
        }
        return &proto.ReasoningEffort.choices;
    }

    /// A typed /effort can be the first command after attaching. Validate
    /// model-specific names when the catalog arrives, only on the same tab/model.
    pub fn requestEffort(self: *App, value: []const u8) void {
        self.pending_effort = null;
        if (self.view.state == .running or self.view.state == .awaiting_approval)
            return self.setNotice("cannot switch effort mid-turn", .{});
        if (self.catalog.items.len == 0 and proto.guestBackend(self.view.model.items) == .codex and
            !std.ascii.eqlIgnoreCase(value, "auto"))
        {
            const level = proto.ReasoningEffort.fromName(value) orelse return self.selectEffort(value);
            if (!self.catalog_loading) self.requestModelCatalog();
            if (!self.catalog_loading) return self.setNotice("could not load effort levels", .{});
            self.pending_effort = .{ .sid = self.view.sid, .model_hash = std.hash.Wyhash.hash(0, self.view.model.items), .value = level };
            return self.setNotice("checking effort {s}…", .{value});
        }
        self.selectEffort(value);
    }

    pub fn finishEffortRequest(self: *App) void {
        const pending = self.pending_effort orelse return;
        self.pending_effort = null;
        if (self.view.sid == pending.sid and std.hash.Wyhash.hash(0, self.view.model.items) == pending.model_hash)
            self.selectEffort(pending.value.name());
    }

    fn selectEffort(self: *App, value: []const u8) void {
        self.pending_effort = null;
        for (self.effortChoices()) |choice| {
            if (std.ascii.eqlIgnoreCase(choice, value)) {
                self.applyEffort(proto.ReasoningEffort.fromName(choice) orelse return);
                return;
            }
        }
        self.setNotice("unknown effort {s} for {s} — /effort lists available levels", .{ value, self.view.model.items });
    }

    pub fn pickerSource(self: *const App) []const []const u8 {
        return switch (self.picker_kind) {
            .model, .meditation_model, .council => if (self.catalog.items.len > 0) @ptrCast(self.catalog.items) else self.cfg.model_favorites,
            .effort => self.effortChoices(),
            .navigator => self.navigator.labels,
            .session => self.session_labels.items,
            .search => self.search.labels.items,
            .search_prompt => &.{},
            .council_list => &.{},
            .voice_engine => &voice_engine_items,
            .voice_mode => &voice_mode_items,
            .setup_provider => &setup_provider_items,
        };
    }

    /// A model id typed into the picker that matches nothing listed: Enter
    /// applies it as-is, so a guest can run a model newer than any list
    /// (a `provider/model` shape is required; no spaces).
    pub fn typedModelFallback(self: *const App, matches: usize) ?[]const u8 {
        if (!self.picker_kind.isModel() or matches != 0) return null;
        const q = self.picker_filter.items;
        if (std.mem.indexOfScalar(u8, q, ' ') != null) return null;
        const slash = std.mem.indexOfScalar(u8, q, '/') orelse return null;
        if (slash == 0 or slash + 1 == q.len) return null;
        return q;
    }

    /// Filtered picker items (arena-allocated indices into pickerSource).
    /// Filter: case-insensitive substring; multiple space-separated words
    /// must ALL match ("son 4.5" → claude-sonnet-4.5).
    pub fn pickerItems(self: *const App, arena: std.mem.Allocator) ![]const []const u8 {
        const source = self.pickerSource();
        const q = self.picker_filter.items;
        if (self.picker_kind == .search_prompt) return &.{};
        if (self.picker_kind == .council_list) {
            var councils: std.ArrayList([]const u8) = .empty;
            outer: for (self.councils.items) |council| {
                var words = std.mem.tokenizeScalar(u8, q, ' ');
                while (words.next()) |word| {
                    if (containsIgnoreCase(council.name, word) == null) continue :outer;
                }
                try councils.append(arena, council.name);
            }
            return councils.items;
        }
        if (q.len == 0 and self.picker_kind != .council) return source;
        var out: std.ArrayList([]const u8) = .empty;
        if (self.picker_kind == .council) try out.append(arena, council_done_item);
        outer: for (source) |m| {
            var words = std.mem.tokenizeScalar(u8, q, ' ');
            while (words.next()) |word| {
                if (containsIgnoreCase(m, word) == null) continue :outer;
            }
            try out.append(arena, m);
        }
        if (self.picker_kind == .council) selected: for (self.council_edit_models.items) |selected| {
            for (source) |m| {
                if (std.mem.eql(u8, selected, m)) continue :selected;
            }
            var words = std.mem.tokenizeScalar(u8, q, ' ');
            while (words.next()) |word| {
                if (containsIgnoreCase(selected, word) == null) continue :selected;
            }
            try out.append(arena, selected);
        };
        return out.items;
    }

    pub fn pickerSourceCount(self: *const App) usize {
        if (self.picker_kind == .council_list) return self.councils.items.len;
        const source = self.pickerSource();
        if (self.picker_kind != .council) return source.len;
        var total = source.len;
        selected: for (self.council_edit_models.items) |selected| {
            for (source) |m| {
                if (std.mem.eql(u8, selected, m)) continue :selected;
            }
            total += 1;
        }
        return total;
    }

    pub fn pricingForModel(self: *const App, model: []const u8) ?proto.ModelPricing {
        for (self.catalog_pricing.items) |pricing| {
            if (std.mem.eql(u8, pricing.model, model)) return pricing;
        }
        return null;
    }

    pub fn applyCwd(self: *App, cwd: []const u8) void {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot change working directory mid-turn", .{});
            return;
        }
        self.conn.send(.{ .session_set_cwd = .{ .sid = self.view.sid, .cwd = cwd } }) catch {
            self.setNotice("could not change working directory", .{});
            return;
        };
        self.setNotice("working directory → {s}", .{cwd});
    }

    pub fn applyModel(self: *App, m: []const u8) void {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot switch model mid-turn", .{});
            return;
        }
        const current_guest = proto.guestBackend(self.view.model.items);
        const requested_guest = proto.guestBackend(m);
        // Native → guest, and guest → another guest (the daemon has a
        // native model write the briefing first), both hand over.
        const starts_handover = requested_guest != null and (current_guest == null or current_guest.? != requested_guest.?);
        self.conn.send(.{ .session_set_model = .{ .sid = self.view.sid, .model = m } }) catch return;
        self.setup.auto_selected = false;
        self.setModelStr(m);
        if (starts_handover) {
            const guest_name = if (std.mem.startsWith(u8, m, "claudecode/")) m["claudecode/".len..] else m;
            self.setNotice("switching to {s} — generating handover summary…", .{guest_name});
        } else {
            self.setNotice("model → {s}", .{m});
        }
    }

    pub fn applyEffort(self: *App, selected: proto.ReasoningEffort) void {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot switch effort mid-turn", .{});
            return;
        }
        self.conn.send(.{ .session_set_effort = .{ .sid = self.view.sid, .effort = selected } }) catch return;
        self.view.effort = selected;
        self.setNotice("effort → {s}", .{selected.name()});
    }

    /// Effective sandbox state of the active session, from the last watch
    /// snapshot. Before a snapshot arrives, assume the daemon default (the
    /// snapshot follows within the same connect exchange).
    pub fn currentSandboxed(self: *const App) bool {
        if (self.sessionSummary(self.view.sid)) |summary| return summary.sandboxed;
        return self.conn.sandbox_available;
    }

    pub fn setPlanMode(self: *App, enabled: bool) bool {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot change Plan mode mid-turn", .{});
            return false;
        }
        self.conn.send(.{ .session_set_plan_mode = .{ .sid = self.view.sid, .enabled = enabled } }) catch {
            self.setNotice("could not change Plan mode", .{});
            return false;
        };
        self.view.plan_mode = enabled;
        self.view.plan_proposal_ready = false;
        if (enabled)
            self.setNotice("Plan mode on · read-only investigation · Shift+Tab exits", .{})
        else
            self.setNotice("Plan mode off", .{});
        return true;
    }

    pub fn togglePlanMode(self: *App) void {
        _ = self.setPlanMode(!self.view.plan_mode);
    }

    pub fn acceptPlanProposal(self: *App) void {
        if (!self.view.plan_mode or !self.view.plan_proposal_ready or self.view.state != .idle) return;
        self.conn.send(.{ .plan_accept = .{ .sid = self.view.sid } }) catch {
            self.setNotice("could not start implementation", .{});
            return;
        };
        self.view.plan_proposal_ready = false;
        self.setNotice("plan accepted · starting implementation…", .{});
    }

    pub fn currentNetworkFiltering(self: *const App) bool {
        if (self.sessionSummary(self.view.sid)) |summary| return summary.network_filtering;
        return self.conn.network_filtering;
    }

    pub fn councilModelSelected(self: *const App, model: []const u8) bool {
        for (self.council_edit_models.items) |selected| {
            if (std.mem.eql(u8, selected, model)) return true;
        }
        return false;
    }

    pub fn openCouncilPicker(self: *App, name: []const u8) void {
        if (!validCouncilName(name)) {
            self.setNotice("council names are letters, digits, - and _", .{});
            return;
        }
        self.clearCouncilEdit();
        self.council_edit_name.appendSlice(self.gpa, name) catch {
            self.setNotice("could not open council editor", .{});
            return;
        };
        if (self.councilByName(name)) |council| {
            for (council.models.items) |model| {
                const copy = self.gpa.dupe(u8, model) catch {
                    self.clearCouncilEdit();
                    self.setNotice("could not open council editor", .{});
                    return;
                };
                self.council_edit_models.append(self.gpa, copy) catch {
                    self.gpa.free(copy);
                    self.clearCouncilEdit();
                    self.setNotice("could not open council editor", .{});
                    return;
                };
            }
        }
        self.openPicker(.council);
        self.requestModelCatalog();
    }

    pub fn toggleCouncilModel(self: *App, model: []const u8) void {
        for (self.council_edit_models.items, 0..) |selected, i| {
            if (!std.mem.eql(u8, selected, model)) continue;
            self.gpa.free(selected);
            _ = self.council_edit_models.orderedRemove(i);
            return;
        }
        const copy = self.gpa.dupe(u8, model) catch {
            self.setNotice("could not update council", .{});
            return;
        };
        self.council_edit_models.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            self.setNotice("could not update council", .{});
        };
    }

    pub fn saveCouncilEdit(self: *App) void {
        if (self.council_edit_models.items.len == 0) {
            self.setNotice("choose at least one model before Done", .{});
            return;
        }
        const name = self.council_edit_name.items;
        var models: std.ArrayList([]const u8) = .empty;
        defer models.deinit(self.gpa);
        for (self.council_edit_models.items) |model| models.append(self.gpa, model) catch {
            self.setNotice("could not save council", .{});
            return;
        };
        self.council_notice_pending = true;
        self.conn.send(.{ .council_set = .{ .name = name, .models = models.items } }) catch {
            self.setNotice("could not save council", .{});
            return;
        };
        self.closePicker();
        self.setNotice("saving council {s} ({d} models)…", .{ name, models.items.len });
        self.clearCouncilEdit();
    }

    pub fn cancelCouncilEdit(self: *App) void {
        const had_draft = self.council_edit_name.items.len > 0;
        self.clearCouncilEdit();
        self.closePicker();
        if (had_draft) self.setNotice("council edit cancelled", .{});
    }

    pub fn openCouncilList(self: *App) void {
        if (self.councils.items.len == 0) {
            self.setNotice("no councils configured — /council new <name>", .{});
            return;
        }
        self.openPicker(.council_list);
    }

    pub fn showCouncilDetail(self: *App, name: []const u8) void {
        if (self.councilByName(name) == null) {
            self.setNotice("unknown council '{s}' — /council lists them", .{name});
            return;
        }
        self.council_detail_name.clearRetainingCapacity();
        self.council_detail_name.appendSlice(self.gpa, name) catch {
            self.council_detail_name.clearRetainingCapacity();
            self.setNotice("could not show council", .{});
        };
    }

    pub fn closeCouncilDetail(self: *App) void {
        self.council_detail_name.clearRetainingCapacity();
    }

    pub fn applyPickerItem(self: *App, item: []const u8) void {
        switch (self.picker_kind) {
            .navigator => self.navigator.apply(self, item),
            .model => self.applyModel(item),
            .meditation_model => {
                const args = std.mem.concat(self.gpa, u8, &.{ "model ", item }) catch return;
                defer self.gpa.free(args);
                self.conn.send(.{ .driver_profile = .{ .sid = self.view.sid, .args = args } }) catch self.setNotice("could not set meditation model", .{});
            },
            .effort => self.selectEffort(item),
            .session => self.switchSession(self.sessionIdForLabel(item) orelse return, true) catch
                self.setNotice("could not switch session", .{}),
            .search => {
                const hit = self.selectSearchHit(item) orelse return;
                search_mod.visit(self, hit);
            },
            .search_prompt => {},
            .council => self.toggleCouncilModel(item),
            .council_list => self.showCouncilDetail(item),
            .voice_engine => self.voiceWizardEngineChosen(item),
            .voice_mode => self.voiceWizardModeChosen(item),
            .setup_provider => self.setupProviderChosen(item),
        }
    }

    pub fn archivePickerSession(self: *App, item: []const u8) void {
        const sid = self.sessionIdForLabel(item) orelse return;
        for (self.sessions.items) |session| {
            if (!self.sessionBelongsToTree(session.sid, sid)) continue;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.setNotice("cannot archive a running session tree", .{});
                return;
            }
        }
        if (sid == self.view.sid) {
            self.picker = null;
            self.picker_filter.clearRetainingCapacity();
            self.archiveCurrentSession();
            return;
        }
        self.conn.send(.{ .session_archive = .{ .sid = sid } }) catch {
            self.setNotice("could not archive session", .{});
            return;
        };
        var handle_buf: session_handle.Full = undefined;
        self.setNotice("archiving session {s}", .{self.displaySessionHandle(&handle_buf, sid)});
    }

    pub fn pickerCurrent(self: *const App) []const u8 {
        return switch (self.picker_kind) {
            .model => self.view.model.items,
            .meditation_model => self.meditation_model.items,
            .effort => self.view.effort.name(),
            .navigator, .session, .search_prompt, .search, .council, .council_list, .voice_engine, .voice_mode, .setup_provider => "",
        };
    }

    pub fn newSession(self: *App) !void {
        if (self.setup.required) {
            self.beginSetup(true);
            self.setNotice("finish provider setup before creating another session", .{});
            return;
        }
        if (self.awaiting_new_session) {
            self.setNotice("new session already being created", .{});
            return;
        }
        // Inherit the current tab's directory so Ctrl+n from a project keeps
        // working in it; the client's own cwd is only a fallback (and is
        // meaningless for a --remote client anyway).
        var cwd_buf: [4096]u8 = undefined;
        const cwd: []const u8 = if (self.view.cwd.items.len > 0)
            self.view.cwd.items
        else if (self.remote_transport) return error.NoRemoteDirectory else cwd_buf[0..try std.process.currentPath(self.io, &cwd_buf)];
        const request_id = self.next_input_request_id;
        self.next_input_request_id +%= 1;
        if (self.next_input_request_id == 0) self.next_input_request_id = 1;
        // From a shell, where the shell is now: the daemon asks the OS on
        // the shell's host. `cwd` stands if the shell has gone.
        const in_shell = self.view.shell != null or
            (if (self.sessionSummary(self.view.sid)) |summary| summary.shell_id != 0 else false);
        try self.conn.send(.{ .session_create = .{
            .cwd = cwd,
            .model = self.view.model.items,
            .effort = self.view.effort,
            .request_id = request_id,
            .cwd_from_sid = if (in_shell) self.view.sid else 0,
        } });
        self.pending_new_cwd.clearRetainingCapacity();
        try self.pending_new_cwd.appendSlice(self.gpa, cwd);
        // The reply is routed through the reader thread; we can't recv here.
        // Optimistic switch happens when session_created arrives — but that
        // message has no sub; simplest correct M2 flow: remember we asked.
        // Handled in handleDaemonLineCreated below via the pending flag.
        self.awaiting_new_session = true;
        self.pending_new_session_request_id = request_id;
    }

    pub fn resetSessions(self: *App) void {
        // Never turn an unrelated, already-pending /new into a reset.
        if (self.awaiting_new_session or self.setup.required) {
            self.newSession() catch {};
            return;
        }
        self.newSession() catch {
            self.setNotice("could not create session; existing sessions kept", .{});
            return;
        };
        self.reset_after_new_session = true;
    }

    fn resetCanArchiveTree(self: *const App, sid: u64) bool {
        if (self.sessionBelongsToTree(self.view.sid, sid)) return false;
        for (self.sessions.items) |session| {
            if ((session.state == .running or session.state == .awaiting_approval) and
                self.sessionBelongsToTree(session.sid, sid)) return false;
        }
        return true;
    }

    fn finishSessionReset(self: *App) void {
        // Archive whole idle branches once, including finished children of
        // active parents. Keep ancestors of active work. The daemon checks
        // tree activity again before archiving, covering stale client state.
        for (self.sessions.items) |session| {
            if (!self.resetCanArchiveTree(session.sid)) continue;
            if (session.parent_sid) |parent| {
                if (self.sessionSummary(parent) != null and self.resetCanArchiveTree(parent)) continue;
            }
            self.conn.send(.{ .session_archive = .{ .sid = session.sid } }) catch {
                self.setNotice("fresh session opened; could not finish archiving idle sessions", .{});
                return;
            };
        }
        self.picker = null;
        self.picker_filter.clearRetainingCapacity();
        self.closeTop();
        self.closeCouncilDetail();
        self.clearAttachments();
        self.mode = .insert;
        self.setNotice("fresh session · archiving idle sessions; active work stays open", .{});
    }

    pub fn sessionBelongsToTree(self: *const App, candidate_sid: u64, root_sid: u64) bool {
        var cursor: ?u64 = candidate_sid;
        while (cursor) |sid| {
            if (sid == root_sid) return true;
            const summary = self.sessionSummary(sid) orelse return false;
            cursor = summary.parent_sid;
        }
        return false;
    }

    /// /move pos [r|l]: move the focused session's tab (its root's, from
    /// a child). The daemon stores the order and every client re-sorts
    /// on the session_upserts that follow.
    pub fn moveTab(self: *App, pos_arg: ?[]const u8, side_arg: ?[]const u8, extra: bool) void {
        const usage = "usage: /move <pos|-1> [r|l]";
        const pos_text = pos_arg orelse return self.setNotice(usage, .{});
        if (extra) return self.setNotice(usage, .{});
        const pos = std.fmt.parseInt(i64, pos_text, 10) catch return self.setNotice(usage, .{});
        const side: TabMoveSide = if (side_arg) |text|
            if (std.mem.eql(u8, text, "r") or std.mem.eql(u8, text, "right"))
                .right
            else if (std.mem.eql(u8, text, "l") or std.mem.eql(u8, text, "left"))
                .left
            else
                return self.setNotice(usage, .{})
        else
            .right;
        const order = rootTabOrder(self.gpa, self.sessions.items) catch return self.setNotice("could not move tab", .{});
        defer self.gpa.free(order);
        const sid = self.rootSessionId(self.view.sid);
        if (std.mem.indexOfScalar(u64, order, sid) == null) return self.setNotice("this session has no tab", .{});
        const before = tabMoveBefore(order, sid, pos, side) catch return self.setNotice("no tab {d}", .{pos});
        self.conn.send(.{ .session_move = .{ .sid = sid, .before_sid = before } }) catch
            return self.setNotice("could not move tab", .{});
        self.setNotice("moved to tab {d}", .{tabPositionAfterMove(order, sid, before)});
    }

    pub fn archiveCurrentSession(self: *App) void {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot archive a running session — interrupt it first", .{});
            return;
        }

        const archived_sid = self.view.sid;
        var fallback: ?u64 = null;
        if (self.sessionSummary(archived_sid)) |current| {
            if (current.parent_sid) |parent_sid| {
                if (self.sessionSummary(parent_sid) != null) fallback = parent_sid;
            }
        }
        if (fallback == null) {
            for (self.recent_sessions.items) |candidate_sid| {
                if (!self.sessionBelongsToTree(candidate_sid, archived_sid) and
                    self.sessionSummary(candidate_sid) != null)
                {
                    fallback = candidate_sid;
                    break;
                }
            }
        }

        self.conn.send(.{ .session_archive = .{ .sid = archived_sid } }) catch {
            self.setNotice("could not archive session", .{});
            return;
        };
        if (fallback) |sid| {
            self.switchSession(sid, true) catch {
                self.setNotice("session archived, but could not switch sessions", .{});
                return;
            };
            var handle_buf: session_handle.Full = undefined;
            self.setNotice("archived session {s}", .{self.displaySessionHandle(&handle_buf, archived_sid)});
        } else {
            self.newSession() catch {
                self.setNotice("session archived; use /new to continue", .{});
            };
        }
    }

    /// Archive every finished (idle/err/done) child of the focused session
    /// in one sweep — the one-command answer to a status bar stuck on
    /// "N children · N errors" after task children have been dealt with.
    /// Running or approval-parked children are deliberately left alone.
    pub fn archiveFinishedChildren(self: *App) void {
        var archived: usize = 0;
        var skipped_active: usize = 0;
        for (self.sessions.items) |session| {
            if (session.parent_sid != self.view.sid) continue;
            if (session.state == .running or session.state == .awaiting_approval) {
                skipped_active += 1;
                continue;
            }
            self.conn.send(.{ .session_archive = .{ .sid = session.sid } }) catch continue;
            archived += 1;
        }
        if (archived == 0 and skipped_active == 0) {
            self.setNotice("no children to archive", .{});
        } else if (skipped_active > 0) {
            self.setNotice("archived {d}, left {d} still active", .{ archived, skipped_active });
        } else {
            self.setNotice("archived {d} finished child{s}", .{ archived, if (archived == 1) "" else "ren" });
        }
    }

    pub fn cancelPaneRequest(self: *App) void {
        if (self.pane_request) |p| p.deinit(self.gpa);
        self.pane_request = null;
    }
    pub fn handleSessionCreated(self: *App, sid: u64, request_id: u64) void {
        if (!self.awaiting_new_session) return;
        if (request_id != 0 and request_id != self.pending_new_session_request_id) return;
        self.awaiting_new_session = false;
        self.pending_new_session_request_id = 0;
        if (self.pane_request) |p| {
            defer self.cancelPaneRequest();
            defer self.pending_new_cwd.clearRetainingCapacity();
            self.rememberSession(sid);
            pane_ui.created(self, sid, p) catch |e| self.setNotice("split failed ({t})", .{e});
            return;
        }
        const reset = self.reset_after_new_session;
        self.reset_after_new_session = false;
        self.rememberSession(sid);
        const model = self.gpa.dupe(u8, self.view.model.items) catch return;
        defer self.gpa.free(model);
        const effort = self.view.effort;
        self.switchSession(sid, true) catch {
            self.setNotice("could not switch to new session", .{});
            return;
        };
        if (self.view.model.items.len == 0) self.setModelStr(model);
        self.view.effort = effort;
        if (self.view.cwd.items.len == 0) self.setCwdStr(self.pending_new_cwd.items);
        self.pending_new_cwd.clearRetainingCapacity();
        self.shortcut_help = false;
        var handle_buf: session_handle.Full = undefined;
        self.setNotice("new session {s}", .{self.displaySessionHandle(&handle_buf, sid)});
        if (reset) self.finishSessionReset();
    }

    pub fn approveReply(self: *App, granted: bool) void {
        const p = self.view.pending orelse return;
        self.conn.send(.{ .approve = .{
            .sid = self.view.sid,
            .approval_id = p.id(),
            .decision = if (granted) .granted else .denied,
        } }) catch return;
        self.view.pending = null;
    }

    pub fn interrupt(self: *App) void {
        self.conn.send(.{ .interrupt = .{ .sid = self.view.sid, .report = true } }) catch {
            self.setNotice("could not send interrupt", .{});
            return;
        };
        self.setNotice("interrupt requested", .{});
    }

    /// Answer the parked ask_user question — a picked option's text or the
    /// user's own words. First answer wins daemon-side; the card clears
    /// optimistically and would be replayed if the send were lost.
    pub fn answerQuestion(self: *App, answer: []const u8) void {
        const q = self.view.question orelse return;
        self.conn.send(.{ .question_answer = .{
            .sid = self.view.sid,
            .question_id = q.id(),
            .answer = answer,
        } }) catch {
            self.setNotice("could not send the answer", .{});
            return;
        };
        self.view.question = null;
        self.refresh_requested = true;
    }

    pub fn clearView(self: *App) void {
        self.view.scroll_up = 0;
        self.view.sel_anchor = null;
        self.view.sel_dragging = false;
        self.view.copy_pending = false;
        self.view.sel_clear_after_copy = false;
        self.notice.clearRetainingCapacity();
        self.refresh_requested = true;
    }

    pub fn requestOlderHistory(self: *App) void {
        if (self.view.history_complete or self.view.history_loading) return;
        if (self.view.oldest_seq <= 1) {
            self.view.history_complete = true;
            return;
        }
        self.copy_cursor = null;
        self.view.sel_anchor = null;
        self.view.sel_dragging = false;
        self.clearHistoryBackfill();
        self.view.history_loading = true;
        self.view.history_before_seq = self.view.oldest_seq;
        self.view.history_after_seq = 0;
        self.view.history_page_failed = false;
        self.conn.send(.{ .sub = .{
            .skill_catalog = true,
            .prompt_history_limit = Editor.max_history_entries,
            .sid = self.view.sid,
            .tail_limit = initial_replay_blocks,
            .before_seq = self.view.history_before_seq,
        } }) catch {
            self.view.history_loading = false;
            self.view.history_before_seq = 0;
            self.setNotice("could not load older history", .{});
            return;
        };
        self.setNotice("loading older history…", .{});
    }

    pub fn maybeRequestHistoryAtTop(self: *App) void {
        if (self.view.history_complete or self.view.history_loading) return;
        const max_scroll = self.view.last_total_lines -| self.view.last_view_h;
        if (self.view.scroll_up >= max_scroll) self.requestOlderHistory();
    }

    pub fn requestNewerHistory(self: *App) void {
        if (!self.view.history_has_newer or self.view.history_loading) return;
        const newest = self.lastWindowSeq();
        if (newest == 0) return;
        self.copy_cursor = null;
        self.view.sel_anchor = null;
        self.view.sel_dragging = false;
        self.clearHistoryBackfill();
        self.view.history_loading = true;
        self.view.history_before_seq = 0;
        self.view.history_after_seq = newest +| 1;
        self.view.history_page_failed = false;
        self.conn.send(.{ .sub = .{
            .skill_catalog = true,
            .prompt_history_limit = Editor.max_history_entries,
            .sid = self.view.sid,
            .from_seq = self.view.history_after_seq,
            .replay_limit = initial_replay_blocks,
        } }) catch {
            self.view.history_loading = false;
            self.view.history_after_seq = 0;
            self.setNotice("could not load newer history", .{});
            return;
        };
        self.setNotice("loading newer history…", .{});
    }

    pub fn requestLiveTail(self: *App) void {
        if (!self.view.history_has_newer or self.view.history_loading) return;
        self.requestTailReload();
    }

    /// Replace the focused window with the newest page and resubscribe live.
    pub fn requestTailReload(self: *App) void {
        self.clearHistoryBackfill();
        self.view.history_loading = true;
        self.view.history_before_seq = 0;
        self.view.history_after_seq = 0;
        self.view.history_tail_reload = true;
        self.view.history_page_failed = false;
        self.conn.send(.{ .sub = .{
            .skill_catalog = true,
            .prompt_history_limit = Editor.max_history_entries,
            .sid = self.view.sid,
            .tail_limit = initial_replay_blocks,
        } }) catch {
            self.view.history_loading = false;
            self.view.history_tail_reload = false;
            self.setNotice("could not load latest history", .{});
        };
    }

    pub fn maybeRequestHistoryAtBottom(self: *App) void {
        if (self.view.scroll_up == 0) self.requestNewerHistory();
    }

    // Implemented in commands.zig; exposed here so call sites keep method syntax.
    pub const runCommand = commands.runCommand;
    pub const configCommand = commands.configCommand;
    pub const showMcpStatus = commands.showMcpStatus;
    pub const showMcpTokenCreated = commands.showMcpTokenCreated;
    pub const showMcpTokens = commands.showMcpTokens;
    pub const mcpTokenCommand = commands.mcpTokenCommand;
    pub const otelCommand = commands.otelCommand;
    pub const submitOtelHeaders = commands.submitOtelHeaders;
    pub const cancelOtelSetup = commands.cancelOtelSetup;
    pub const networkCommand = commands.networkCommand;
    pub const setPermissions = commands.setPermissions;
    pub const toggleSandbox = commands.toggleSandbox;

    // Implemented in keys.zig; exposed here so call sites keep method syntax.
    pub const takeCount = keys.takeCount;
    pub const hasPending = keys.hasPending;
    pub const clearPending = keys.clearPending;
    pub const repeatForwardRange = keys.repeatForwardRange;
    pub const repeatBackwardRange = keys.repeatBackwardRange;
    pub const resolveFind = keys.resolveFind;
    pub const applyOperator = keys.applyOperator;
    pub const operatorKey = keys.operatorKey;
    pub const copyModeKey = keys.copyModeKey;

    // Implemented in setup.zig (setup_mod); exposed here so call sites keep method syntax.
    pub const clearSetupDraft = setup_mod.clearSetupDraft;
    pub const requestSetup = setup_mod.requestSetup;
    pub const beginSetup = setup_mod.beginSetup;
    pub const applySetupStatus = setup_mod.applySetupStatus;
    pub const setupProviderFromItem = setup_mod.setupProviderFromItem;
    pub const setupProviderReady = setup_mod.setupProviderReady;
    pub const setupProviderNote = setup_mod.setupProviderNote;
    pub const setSetupBuffer = setup_mod.setSetupBuffer;
    pub const startSetupPrompt = setup_mod.startSetupPrompt;
    pub const setupProviderChosen = setup_mod.setupProviderChosen;
    pub const setupCredentialRequired = setup_mod.setupCredentialRequired;
    pub const setupModelSuggestion = setup_mod.setupModelSuggestion;
    pub const submitSetupPrompt = setup_mod.submitSetupPrompt;
    pub const finishSetup = setup_mod.finishSetup;
    pub const applySetupResult = setup_mod.applySetupResult;

    // Implemented in search_mod.zig; exposed here so call sites keep method syntax.
    pub const clearTranscriptForSearch = search_mod.clearTranscriptForSearch;
    pub const jumpToSearchHit = search_mod.jumpToSearchHit;
    pub const beginHistorySearch = search_mod.beginHistorySearch;
    pub const refreshHistorySearch = search_mod.refreshHistorySearch;
    pub const cycleHistorySearch = search_mod.cycleHistorySearch;
    pub const cancelHistorySearch = search_mod.cancelHistorySearch;
    pub const acceptHistorySearch = search_mod.acceptHistorySearch;
    pub const finishHistorySearch = search_mod.finishHistorySearch;
    pub const clearSearchHits = search_mod.clearSearchHits;
    pub const openSearchPrompt = search_mod.openSearchPrompt;
    pub const submitSearch = search_mod.submitSearch;
    pub const replaceSearchHits = search_mod.replaceSearchHits;
    pub const selectSearchHit = search_mod.selectSearchHit;
    pub const nextSearchHit = search_mod.nextSearchHit;
};

// ------------------------------------------------------------- rendering --

pub fn statusModel(arena: std.mem.Allocator, model: []const u8) ![]const u8 {
    if (proto.isGuestModel(model)) {
        const name = if (std.mem.startsWith(u8, model, "claudecode/"))
            model["claudecode/".len..]
        else
            model;
        return std.fmt.allocPrint(arena, "◇ {s}", .{name});
    }
    const gateway = "openrouter/";
    return if (std.mem.startsWith(u8, model, gateway)) model[gateway.len..] else model;
}

/// Guest sessions do not run Marlin's assembler, so ctx% is always a lie
/// (used stays 0; the limit lookup even matches `claudecode` as `claude`).
/// The status bar's context gauge. Guests report their own window once a
/// model call has run; until then they have none to show.
/// The guest server process behind the session while it runs: Muse Code's
/// `muse serve`, which lives for the whole of a turn and its background work.
pub fn statusGuestProcess(arena: std.mem.Allocator, model: []const u8, pid: u32) !?[]const u8 {
    if (pid == 0 or proto.guestBackend(model) != .muse) return null;
    return try std.fmt.allocPrint(arena, "muse serve {d}", .{pid});
}

pub fn statusContext(arena: std.mem.Allocator, guest: bool, usage_credits: bool, used: u64, limit: u64) ![]const u8 {
    if (guest and limit == 0) return if (usage_credits) "(using api credits)" else "ctx n/a";
    if (limit == 0) return "";
    const percent = @min(used * 100 / limit, 100);
    if (guest and usage_credits) return std.fmt.allocPrint(arena, "ctx {d}% (using api credits)", .{percent});
    return std.fmt.allocPrint(arena, "ctx {d}%", .{percent});
}

pub fn statusCwd(arena: std.mem.Allocator, cwd: []const u8, home: []const u8) ![]const u8 {
    if (cwd.len == 0) return "cwd ?";
    if (home.len > 0 and
        std.mem.startsWith(u8, cwd, home) and
        (cwd.len == home.len or cwd[home.len] == '/'))
    {
        return std.fmt.allocPrint(arena, "~{s}", .{cwd[home.len..]});
    }
    return cwd;
}

pub fn statusLocation(arena: std.mem.Allocator, hostname: []const u8, cwd: []const u8, home: []const u8) ![]const u8 {
    const path = try statusCwd(arena, cwd, home);
    const host = hostname[0 .. std.mem.indexOfScalar(u8, hostname, '.') orelse hostname.len];
    var out: std.ArrayList(u8) = .empty;
    if (host.len > 0) try out.print(arena, "{s}:", .{host});
    var rest = path;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        if (slash + 1 == rest.len) break;
        const part = rest[0..slash];
        const start: usize = if (std.mem.startsWith(u8, part, ".")) 1 else 0;
        try out.appendSlice(arena, part[0..hardCellBreak(part, start, 1)]);
        try out.append(arena, '/');
        rest = rest[slash + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn validCouncilName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    return true;
}

pub const parseOtelCommand = commands.parseOtelCommand;

pub const commandQuery = commands.commandQuery;

pub const commandSuggestions = commands.commandSuggestions;

pub const completeSuggestion = commands.completeSuggestion;

/// One on-screen row of an inline image, recorded by draw.
pub const ImageRow = struct { image: render.LineImage, screen_row: u16 };

pub fn transcriptView(app: *App) Transcript {
    return .{
        .io = app.io,
        .blocks = app.view.blocks.items,
        .queued = if (shell_tab.active(app) or app.view.history_has_newer) &.{} else app.view.queued.items,
        .show_tool_transcript = app.view.show_tool_transcript,
        .state = app.view.state,
        .layout_epoch = app.view.layout_epoch,
        .delta = app.view.delta.items,
        .reasoning_delta = app.view.reasoning_delta.items,
        .spinner_frame = app.view.spinner_frame,
        .shimmer_shades = &app.terminal_theme.shimmer,
        .turn_started_ms = app.view.turn_started_ms,
        .turn_phase = app.view.turn_phase,
        .phase_started_ms = app.view.phase_started_ms,
        .call_started_ms = app.view.call_started_ms,
        .stream_bytes = app.view.stream_bytes,
        .stream_quiet_ms = app.view.stream_quiet_ms,
        .stream_status_at_ms = app.view.stream_status_at_ms,
        .show_working_ticker = !hasUnfinishedPlan(app.view.plan.items),
        .cwd = app.view.cwd.items,
        .sessions = app.session_refs.items,
        .guest = proto.isGuestModel(app.view.model.items),
        .guest_activity = app.view.guest_activity,
        .approval = if (app.view.pending) |*pending| pending.view() else null,
        .question = if (app.view.question) |*question| blk: {
            var qv = layout_mod.QuestionView{ .question = question.question() };
            qv.count = question.options_count;
            for (0..question.options_count) |i| qv.options[i] = question.option(i);
            break :blk qv;
        } else null,
        .layout_cache = &app.view.layout_cache,
        .tail_layout_cache = &app.view.tail_layout_cache,
        .stream_layout_cache = &app.view.stream_layout_cache,
        .images = if (app.kitty_graphics) .{
            .cache = &app.images,
            .cell_w = app.cell_px_w,
            .cell_h = app.cell_px_h,
            // At most two thirds of the transcript, and never past 24 rows.
            .max_rows = @intCast(@min(24, @max(4, app.view.last_view_h * 2 / 3))),
        } else null,
        .stream_reveal_rows = if (!app.stream_pacing or app.view.delta.items.len == 0) std.math.maxInt(usize) else app.view.stream_pacer.revealed,
    };
}

pub fn layoutView(arena: std.mem.Allocator, app: *App, width: u16) !layout_mod.LineView {
    var transcript = transcriptView(app);
    if (shell_tab.live(app)) |shell| if (!shell_tab.showingFullScreen(app)) {
        transcript.extra_lines = try shell_tab.transcriptLines(shell, width);
    };
    return layout_mod.layoutView(arena, app.gpa, &transcript, width);
}

pub fn layoutLines(arena: std.mem.Allocator, app: *App, width: u16) !std.ArrayList(Line) {
    const view = try layoutView(arena, app, width);
    return view.toArrayList(arena);
}

pub fn formatDiagnostics(gpa: std.mem.Allocator, report: proto.Diagnostics) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.print(gpa, "**Session** `{x}`\n", .{report.sid});
    try out.print(gpa, "**Sample** {d} turns · {d} ok · {d} failed · {d} interrupted · {d} abandoned · {d} checkpoints\n", .{
        report.sample_turns,
        report.successful_turns,
        report.failed_turns,
        report.interrupted_turns,
        report.abandoned_turns,
        report.checkpoint_turns,
    });
    try out.print(gpa, "**Provider** {d} requests · p50 {d:.2}s · p95 {d:.2}s · TTFT p50 {d:.2}s · p95 {d:.2}s\n", .{
        report.provider_requests,
        diagnosticsSeconds(report.provider_p50_ms),
        diagnosticsSeconds(report.provider_p95_ms),
        diagnosticsSeconds(report.ttft_p50_ms),
        diagnosticsSeconds(report.ttft_p95_ms),
    });
    try out.print(gpa, "**Local prep** measured p50 {d:.2}s · p95 {d:.2}s\n", .{
        diagnosticsSeconds(report.local_prep_p50_ms),
        diagnosticsSeconds(report.local_prep_p95_ms),
    });
    try out.print(gpa, "**Legacy pre-provider** p50 {d:.2}s · p95 {d:.2}s · max {d:.2}s · {d} at least 1s\n", .{
        diagnosticsSeconds(report.pre_provider_p50_ms),
        diagnosticsSeconds(report.pre_provider_p95_ms),
        diagnosticsSeconds(report.pre_provider_max_ms),
        report.pre_provider_slow_turns,
    });
    try out.print(gpa, "**Tools** {d} calls\n", .{report.tool_calls});

    if (report.last_turn_id == 0) {
        try out.appendSlice(gpa, "**Last** no telemetry yet (run a new turn after this build)\n");
    } else {
        try out.print(gpa, "**Last** {s} · {d:.2}s · trace `{s}`\n", .{
            report.last_outcome,
            diagnosticsSeconds(report.last_duration_ms),
            report.last_trace_id,
        });
        if (report.last_error.len > 0) try out.print(gpa, "**Error** {s}\n", .{report.last_error});
        for (report.last_rounds) |round| {
            try out.print(gpa, "- Provider #{d}: {s} · {d:.2}s · TTFT {d:.2}s · {d} bytes · {d} in/{d} out", .{
                round.round + 1,
                round.status,
                diagnosticsSeconds(round.duration_ms),
                diagnosticsSeconds(round.ttft_ms),
                round.bytes,
                round.tokens_in,
                round.tokens_out,
            });
            if (round.round == 0) try out.print(gpa, " · pre-provider {d:.2}s", .{diagnosticsSeconds(round.pre_provider_ms)});
            const local_ms = round.context_load_ms +| round.setup_ms +| round.assemble_ms +| round.body_ms;
            if (local_ms > 0) try out.print(gpa, " · local {d:.2}s [setup {d:.2}s, db {d:.2}s ({d}ms wait, {d} rows/{d} bytes/{d} steps), assemble {d:.2}s, body {d:.2}s]", .{
                diagnosticsSeconds(local_ms),
                diagnosticsSeconds(round.setup_ms),
                diagnosticsSeconds(round.context_load_ms),
                round.store_wait_ms,
                round.context_rows,
                round.context_bytes,
                round.context_vm_steps,
                diagnosticsSeconds(round.assemble_ms),
                diagnosticsSeconds(round.body_ms),
            });
            if (round.provider.len > 0) try out.print(gpa, " · {s}", .{round.provider});
            if (round.generation_id.len > 0) try out.print(gpa, " · `{s}`", .{round.generation_id});
            try out.append(gpa, '\n');
        }
        for (report.last_tools) |tool| try out.print(gpa, "- Tool `{s}`: {s} · {d:.2}s\n", .{
            tool.name,
            tool.status,
            diagnosticsSeconds(tool.duration_ms),
        });
    }

    try out.print(gpa, "**OTLP** {s}", .{if (report.otlp_enabled) "enabled" else "disabled"});
    if (report.otlp_enabled) try out.print(gpa, " · {d} pending", .{report.otlp_pending});
    if (report.otlp_last_error.len > 0) try out.print(gpa, " · last error: {s}", .{report.otlp_last_error});
    return out.toOwnedSlice(gpa);
}

fn diagnosticsSeconds(ms: u64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000.0;
}

pub fn validCatalogRate(rate: ?f64) ?f64 {
    const value = rate orelse return null;
    return if (std.math.isFinite(value) and value >= 0) value else null;
}

fn formatCatalogRate(arena: std.mem.Allocator, rate: ?f64) ![]const u8 {
    const value = validCatalogRate(rate) orelse return "—";
    if (value > 0 and value < 0.000001) return "<$0.000001";
    const rendered = try std.fmt.allocPrint(arena, "${d:.6}", .{value});
    var end = rendered.len;
    while (end > 0 and rendered[end - 1] == '0') end -= 1;
    if (end > 0 and rendered[end - 1] == '.') end -= 1;
    return rendered[0..end];
}

pub fn formatModelPricing(arena: std.mem.Allocator, pricing: proto.ModelPricing) ![]const u8 {
    const input = validCatalogRate(pricing.input_per_million);
    const output = validCatalogRate(pricing.output_per_million);
    if (input == null and output == null) return "price n/a";
    if (input == 0 and output == 0) return if (pricing.tiered) "free · tiered" else "free";
    return std.fmt.allocPrint(arena, "{s} → {s} / 1M{s}", .{
        try formatCatalogRate(arena, input),
        try formatCatalogRate(arena, output),
        if (pricing.tiered) " · tiered" else "",
    });
}

pub fn pickerModelLine(
    arena: std.mem.Allocator,
    model: []const u8,
    pricing: ?proto.ModelPricing,
    marker: []const u8,
    content_width: usize,
) ![]const u8 {
    const guest_prefix: []const u8 = if (proto.isGuestModel(model)) "(guest) " else "";
    const price = if (pricing) |value| try formatModelPricing(arena, value) else "";
    const price_width = displayWidth(price);
    const price_gap: usize = if (price.len > 0) 2 else 0;
    const marker_width = displayWidth(marker);
    const model_capacity = content_width -| (displayWidth(guest_prefix) + price_width + price_gap + marker_width);
    const model_end = hardCellBreak(model, 0, model_capacity);
    const model_text = model[0..model_end];
    const used = displayWidth(guest_prefix) + displayWidth(model_text) + price_width + marker_width;
    const gap = if (price.len > 0)
        try spaces(arena, content_width -| used)
    else
        "";
    return std.fmt.allocPrint(arena, " {s}{s}{s}{s}{s}", .{ guest_prefix, model_text, gap, price, marker });
}

pub fn pickerTextPreview(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const cap = utf8Floor(text, @min(text.len, 240));
    var out: std.ArrayList(u8) = .empty;
    var previous_space = false;
    for (text[0..cap]) |byte| {
        const space = byte == '\n' or byte == '\r' or byte == '\t';
        if (space) {
            if (!previous_space) try out.append(arena, ' ');
        } else {
            try out.append(arena, byte);
        }
        previous_space = space;
    }
    if (cap < text.len) try out.appendSlice(arena, "…");
    return out.items;
}

pub const buildReviewPrompt = commands.buildReviewPrompt;

pub fn tabActivityForState(state: proto.SessionState) TabActivity {
    return switch (state) {
        .idle => .idle,
        // Completion is rendered only from App.unread_completions. A durable
        // done state must not leave every old tab permanently checked.
        .done => .idle,
        .running => .running,
        .err => .err,
        .awaiting_approval => .approval,
    };
}

fn tabActivityRank(activity: TabActivity) u8 {
    return switch (activity) {
        .idle => 0,
        .paused => 1,
        .done => 1,
        .running => 2,
        .err => 3,
        .approval => 4,
    };
}

pub fn tabActivityText(activity: TabActivity) []const u8 {
    return switch (activity) {
        .idle => "·",
        .paused => "‖",
        .done => "✓",
        .running => "●",
        .err => "×",
        .approval => "!",
    };
}

pub const TabCandidate = struct {
    mark: []const u8 = "",
    host: ?*Host = null,
    local_id: ?u64 = null,
    sid: u64,
    index: usize = 0,
    label: []const u8,
    activity: TabActivity,
    active: bool,
    shell: bool = false,

    pub fn indexWidth(self: TabCandidate) usize {
        return displayWidth(self.mark) + decimalDigits(self.index);
    }
};

fn decimalDigits(value: usize) usize {
    var digits: usize = 1;
    var remaining = value;
    while (remaining >= 10) : (remaining /= 10) digits += 1;
    return digits;
}

/// Tab strip order: tabs placed with /move by their tab_order, then the
/// never-moved ones (0) by age, so a new tab opens at the end.
fn rootTabPrecedes(a: *const SessionSummary, b: *const SessionSummary) bool {
    if ((a.tab_order != 0) != (b.tab_order != 0)) return a.tab_order != 0;
    if (a.tab_order != b.tab_order) return a.tab_order < b.tab_order;
    return a.created_at < b.created_at or (a.created_at == b.created_at and a.sid < b.sid);
}

/// Return the adjacent root in the tab strip's order, wrapping
/// at either edge. Child sessions never become standalone keyboard targets.
pub fn nextRootTabSid(app: *const App, active_sid: u64, direction: i8) ?u64 {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const roots = app.rootIndices(arena.allocator()) catch return null;
    if (roots.len == 0) return null;
    for (roots, 0..) |i, n| {
        if (app.sessions.items[i].sid != active_sid) continue;
        const next = if (direction < 0) (n + roots.len - 1) % roots.len else (n + 1) % roots.len;
        return app.sessions.items[roots[next]].sid;
    }
    return app.sessions.items[if (direction < 0) roots[roots.len - 1] else roots[0]].sid;
}

fn orderRootTabs(gpa: std.mem.Allocator, sessions: []const SessionSummary, roots: *std.ArrayList(usize)) !void {
    roots.clearRetainingCapacity();
    try roots.ensureTotalCapacity(gpa, sessions.len);
    for (sessions, 0..) |*session, i| {
        if (session.parent_sid == null and session.kind == .root) roots.appendAssumeCapacity(i);
    }
    std.mem.sortUnstable(usize, roots.items, sessions, struct {
        fn lessThan(rows: []const SessionSummary, a: usize, b: usize) bool {
            return rootTabPrecedes(&rows[a], &rows[b]);
        }
    }.lessThan);
}

/// Root tabs in strip order. Caller frees.
pub fn rootTabOrder(gpa: std.mem.Allocator, sessions: []const SessionSummary) ![]u64 {
    var roots: std.ArrayList(usize) = .empty;
    defer roots.deinit(gpa);
    try orderRootTabs(gpa, sessions, &roots);
    const order = try gpa.alloc(u64, roots.items.len);
    for (roots.items, order) |i, *sid| sid.* = sessions[i].sid;
    return order;
}

pub const TabMoveSide = enum { right, left };

/// Where `/move pos dir` puts tab `sid`, as the tab to land just before
/// (null = last). The tab now at `pos` (1-based) shifts right of it by
/// default, or stays left of it with `.left`; pos -1 is the end. Moving
/// onto itself keeps the tab where it is.
pub fn tabMoveBefore(order: []const u64, sid: u64, pos: i64, side: TabMoveSide) error{NoTab}!?u64 {
    if (pos == -1) return null;
    if (pos < 1 or pos > order.len) return error.NoTab;
    const at: usize = @intCast(pos - 1);
    const before = switch (side) {
        .right => order[at],
        .left => if (at + 1 < order.len) order[at + 1] else return null,
    };
    if (before != sid) return before;
    const self_at = std.mem.indexOfScalar(u64, order, sid) orelse return error.NoTab;
    return if (self_at + 1 < order.len) order[self_at + 1] else null;
}

/// 1-based place of `sid` once it is moved before `before` (null = last).
pub fn tabPositionAfterMove(order: []const u64, sid: u64, before: ?u64) usize {
    var position: usize = 1;
    for (order) |other| {
        if (other == sid) continue;
        if (before) |target| if (other == target) break;
        position += 1;
    }
    return position;
}

/// One-based position in this host's tab strip.
pub fn rootTabSidAtIndex(app: *const App, roots: []const usize, index: usize) ?u64 {
    if (index == 0 or index > roots.len) return null;
    return app.sessions.items[roots[index - 1]].sid;
}

pub fn terminalTitle(buf: []u8, cwd: []const u8, state: proto.SessionState, spinner_frame: usize) []const u8 {
    const project = std.fs.path.basename(cwd);
    const name = if (project.len > 0) project else "marlin";
    var len: usize = 0;
    if (state == .running) {
        const spinner = spinner_frames[spinner_frame % spinner_frames.len];
        const prefix_len = @min(spinner.len, buf.len);
        @memcpy(buf[0..prefix_len], spinner[0..prefix_len]);
        len = prefix_len;
        if (len < buf.len) {
            buf[len] = ' ';
            len += 1;
        }
    }
    for (name) |byte| {
        if (len == buf.len) break;
        if (byte < 0x20 or byte == 0x7f) continue;
        buf[len] = byte;
        len += 1;
    }
    return buf[0..len];
}

pub fn updateTerminalTitle(app: *App, vx: *vaxis.Vaxis, writer: *std.Io.Writer) !void {
    var buf: [512]u8 = undefined;
    const title = if (app.local.standalone()) "local shell" else terminalTitle(&buf, app.view.cwd.items, app.view.state, app.view.spinner_frame);
    if (std.mem.eql(u8, title, app.terminal_title.items)) return;
    try vx.setTitle(writer, title);
    app.terminal_title.clearRetainingCapacity();
    try app.terminal_title.appendSlice(app.gpa, title);
}

pub fn updateTerminalWorkingDirectory(app: *App, writer: *std.Io.Writer) !void {
    if (app.local.state != null or app.remote_transport or app.view.cwd.items.len == 0 or
        std.mem.eql(u8, app.view.cwd.items, app.terminal_cwd.items)) return;
    try terminal_osc.writeWorkingDirectory(
        writer,
        if (app.environ) |env_map| env_map.get("HOSTNAME") orelse "localhost" else "localhost",
        app.view.cwd.items,
    );
    app.terminal_cwd.clearRetainingCapacity();
    try app.terminal_cwd.appendSlice(app.gpa, app.view.cwd.items);
}

pub fn terminalProgress(app: *const App) terminal_osc.Progress {
    var running = app.view.state == .running;
    if (app.view.state == .awaiting_approval) return .warning;
    for (app.sessions.items) |session| switch (session.state) {
        .awaiting_approval => return .warning,
        .running => running = true,
        else => {},
    };
    return if (running) .indeterminate else .hidden;
}

pub const ShellProgress = struct { state: terminal_osc.Progress, percent: u8 = 0 };

/// A live shell's progress: the focused session's first, else any.
pub fn shellProgress(app: *const App) ?ShellProgress {
    if (app.shell_progress.get(app.view.sid)) |own| if (isLiveShell(app, app.view.sid)) return own;
    var it = app.shell_progress.iterator();
    while (it.next()) |entry| if (isLiveShell(app, entry.key_ptr.*)) return entry.value_ptr.*;
    return null;
}

fn isLiveShell(app: *const App, sid: u64) bool {
    const summary = app.sessionSummary(sid) orelse return false;
    return summary.shell_id != 0;
}

pub fn updateTerminalProgress(app: *App, writer: *std.Io.Writer) !void {
    // Agent work speaks first; a shell's progress fills the quiet.
    var progress: ShellProgress = .{ .state = terminalProgress(app) };
    if (progress.state == .hidden) if (shellProgress(app)) |shell| {
        progress = shell;
    };
    if (app.terminal_progress == progress.state and app.terminal_progress_percent == progress.percent) return;
    try terminal_osc.writeProgress(writer, progress.state, progress.percent);
    app.terminal_progress = progress.state;
    app.terminal_progress_percent = progress.percent;
}

fn flushTerminalNotification(app: *App, writer: *std.Io.Writer, arena: std.mem.Allocator) !void {
    if (app.notification_body.items.len == 0) return;
    try terminal_osc.writeNotification(
        writer,
        arena,
        app.notification_sid,
        app.notification_title.items,
        app.notification_body.items,
    );
    app.notification_title.clearRetainingCapacity();
    app.notification_body.clearRetainingCapacity();
    app.notification_sid = 0;
}

pub const layoutTabBar = drawing.layoutTabBar;
pub const inputPanelHeight = drawing.inputPanelHeight;
pub const drawCommandMenu = drawing.drawCommandMenu;
pub const shortcut_help_rows = drawing.shortcut_help_rows;
pub const planDisplayRange = drawing.planDisplayRange;
pub const planSurfaceLayout = drawing.planSurfaceLayout;
pub const planMarker = drawing.planMarker;
pub const formatPlanDuration = drawing.formatPlanDuration;
pub const planTableWidths = drawing.planTableWidths;
pub const planRule = drawing.planRule;
pub const planItemTimeMs = drawing.planItemTimeMs;
pub const drawWebLine = drawing.drawWebLine;
pub const draw = drawing.draw;
pub const drawTimestampOverlay = drawing.drawTimestampOverlay;
pub const drawUiAnimation = drawing.drawUiAnimation;

/// Reader thread: daemon socket lines → DaemonLines, waking the main loop.
pub fn readerThread(gpa: std.mem.Allocator, conn: *attach.Conn, loop: *vaxis.Loop(Event), lines: *DaemonLines, local: bool) void {
    var disconnect_reason: []const u8 = "reader stopped";
    while (true) {
        const owned = conn.readLine() catch |err| {
            disconnect_reason = @errorName(err);
            break;
        };
        const wake = lines.push(conn.io, if (local) .{ .local_line = owned } else .{ .line = owned }) catch {
            gpa.free(owned);
            return;
        };
        if (wake) loop.postEvent(.daemon_ready) catch return;
    }
    const wake = lines.push(conn.io, if (local) .local_gone else .{ .gone = disconnect_reason }) catch return;
    if (wake) loop.postEvent(.daemon_ready) catch {};
}

/// Transport death is recoverable, not fatal: the daemon resyncs STATE on
/// resubscribe (from_seq replay), so a dropped local socket (daemon restart)
/// or ssh child (laptop sleep, network hop) just needs a new transport under
/// the same view — the mosh-like behavior, with state instead of pixels.
pub const ReconnectSchedule = struct {
    remote: bool,
    attempts: u32 = 0,

    pub fn nextDelayMs(self: *ReconnectSchedule) ?u32 {
        if (!self.remote and self.attempts >= 3) return null;
        const delays = [_]u32{ 0, 1_500, 3_000, 6_000, 10_000 };
        const delay = delays[@min(self.attempts, delays.len - 1)];
        self.attempts +|= 1;
        return delay;
    }
};

/// A reader needs the same window and line anchor. A pending echo needs
/// ordered delivery. At the live edge we can still take a bounded snapshot.
pub fn reconnectSubscription(view: *const SessionView) attach.Subscription {
    var sub = tui_attach.subscription(view.sid);
    if (view.last_seq == 0) return sub;
    if (view.scroll_up > 0 or hasPendingInput(view.blocks.items)) {
        sub.from_seq = view.last_seq +| 1;
        sub.replay_limit = initial_replay_blocks;
        sub.tail_limit = 0;
    } else sub.from_seq = 0;
    return sub;
}

const ReconnectJob = struct {
    replay: ?attach.Subscription,
    app: *App,
    loop: *vaxis.Loop(Event),
    self_exe: []const u8,
    cancel: attach.ConnectCancel = .{},

    fn stop(self: *ReconnectJob) void {
        self.cancel.cancel();
    }

    fn waitBetweenAttempts(self: *ReconnectJob, delay_ms: u32) bool {
        var elapsed_ms: u32 = 0;
        while (elapsed_ms < delay_ms) : (elapsed_ms += 50) {
            if (self.cancel.isCancelled()) return false;
            self.app.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return !self.cancel.isCancelled();
    }

    /// Remote outages have no retry limit. Both the handshake and backoff
    /// remain cancellable so quitting never waits for the network to return.
    fn run(job: *ReconnectJob) void {
        var schedule = ReconnectSchedule{ .remote = job.app.remote_transport };
        while (schedule.nextDelayMs()) |delay_ms| {
            if (!job.waitBetweenAttempts(delay_ms)) return;
            const environ = job.app.environ orelse break;
            const conn = attach.reconnectCancelable(job.app.gpa, job.app.io, environ, job.self_exe, &job.cancel, job.replay) catch |err| {
                if (err == error.ConnectCanceled) return;
                if (schedule.remote and !attach.isRetryableReconnectError(err)) break;
                continue;
            };
            if (job.cancel.isCancelled()) {
                conn.deinit();
                return;
            }
            job.loop.postEvent(.{ .reconnected = .{ .app = job.app, .conn = conn } }) catch conn.deinit();
            return;
        }
        if (!job.cancel.isCancelled()) job.loop.postEvent(.{ .reconnected = .{ .app = job.app, .conn = null } }) catch {};
    }
};

/// Swap the dead transport for the fresh one and restore the exact client
/// state: catalog watch, council cache, and the focused session resumed from
/// the last applied block — the same continuation a tab switch uses, so the
/// transcript and scroll position survive untouched. Returns false when the
/// TUI cannot be made whole (caller quits with the old semantics).
fn adoptReconnectedConn(app: *App, loop: *vaxis.Loop(Event), lines: *DaemonLines, rt: *std.Thread, new_conn: *attach.Conn) bool {
    // Restore subscriptions before publishing the transport to App. A failed
    // replay request then leaves the dead connection as the sole owner and the
    // fresh connection can be destroyed without a reader thread racing it.
    new_conn.watchSessions() catch {
        new_conn.deinit();
        return false;
    };
    new_conn.send(.{ .council_list = .{} }) catch {};
    if (new_conn.handover) new_conn.send(.{ .handover_watch = .{} }) catch {};
    const sub = reconnectSubscription(&app.view);
    // Remote reconnects already sent this snapshot alongside hello.
    if (!app.remote_transport) new_conn.send(.{ .sub = sub }) catch {
        new_conn.deinit();
        return false;
    };
    var cached = app.saved_views.valueIterator();
    while (cached.next()) |slot| {
        if (!pane_ui.visible(app, slot.*.sid)) continue;
        const replay = reconnectSubscription(slot.*);
        new_conn.send(.{ .sub = replay }) catch {
            new_conn.deinit();
            return false;
        };
        const scope = pane_ui.Scope.enter(app, slot.*.sid) orelse continue;
        defer scope.leave();
        app.clearHistoryBackfill();
        app.view.history_loading = true;
        app.view.history_tail_reload = app.view.last_seq != 0 and replay.tail_limit != 0;
    }
    if (app.view.last_seq != 0) {
        // An interrupted page belongs to the old subscription. Its buffered
        // blocks must never be merged into this replay.
        app.clearHistoryBackfill();
        app.view.history_loading = true;
        app.view.history_tail_reload = sub.tail_limit != 0;
        app.view.history_before_seq = 0;
        app.view.history_after_seq = 0;
        app.view.history_catch_up = false;
        app.view.history_page_failed = false;
    }

    // Start the replacement reader against its explicit Conn before swapping
    // App ownership. If spawn fails, the deferred exit join still owns the old
    // thread handle; otherwise its end (queued after its last line) means this join is immediate.
    const new_rt = std.Thread.spawn(.{}, readerThread, .{ app.gpa, new_conn, loop, lines, false }) catch {
        new_conn.deinit();
        return false;
    };
    rt.join();
    const old = app.conn;
    app.conn = new_conn;
    app.daemon_hostname = new_conn.hostname();
    app.quotas = .initFill(null);
    app.reconnecting = false;
    if (app.remote_transport) app.refresh_requested = true;
    app.git_supported = new_conn.git_status;
    app.pause_supported = new_conn.pause_resume;
    app.git_next_poll_ms = 0;
    app.git_label.clearRetainingCapacity();
    app.recaps_supported = new_conn.session_recaps;
    app.meditating = new_conn.meditating;
    app.syncAnimationTicker();
    // A rebooted daemon may now hold dictation (or no longer): ask again.
    // Mid-recording, keep what is running.
    if (app.voice_rt.phase == .idle) {
        if (app.voiceOnDaemon()) {
            app.requestRemoteVoice(.silent);
        } else if (app.remote_transport and app.voice_rt.setup != null and app.voice_rt.setup.?.stt_bin.len == 0) {
            // The daemon's setup is gone with its support: back to ours.
            app.voice_rt.freeSetup(app.gpa);
            app.voice_rt.enabled = false;
            app.initVoiceFromConfig();
        }
    }
    app.view.recap.pending_seq = 0;
    app.view.recap.attempted_seq = 0;
    rt.* = new_rt;
    old.deinit();
    app.cacheWelcomeFacts();
    shell_tab.connected(app);
    if (app.awaiting_new_session) {
        const command: []const u8 = if (app.reset_after_new_session) "/reset" else "/new";
        app.cancelPaneRequest();
        app.awaiting_new_session = false;
        app.reset_after_new_session = false;
        app.pending_new_session_request_id = 0;
        app.pending_new_cwd.clearRetainingCapacity();
        app.setNotice("reconnected · retry {s} if it did not finish", .{command});
    } else {
        app.setNotice("reconnected", .{});
    }
    if (app.handover_token_len > 0) {
        // Resubscribed: tell the new daemon this client made it across.
        new_conn.send(.{ .handover_arrived = .{ .token = app.handover_token[0..app.handover_token_len] } }) catch {};
        app.handover_token_len = 0;
        app.setNotice("Marlin restarted · v{s}", .{new_conn.daemonVersion()});
    }
    app.checkDaemonBuild(if (new_conn.transport == .socket) selfExeMtimeMs(app.gpa, app.io) else null);
    return true;
}

pub const BuildMismatch = enum { none, version, binary };

/// Does the daemon run another build than this client? A version names its
/// commit (build_options.version), which settles it across machines. Equal
/// versions can still be different builds of uncommitted edits, so a local
/// client also compares binary mtimes; pass null for own_exe_mtime_ms over
/// --remote, where the daemon's binary is another machine's file.
pub fn buildMismatch(daemon_version: []const u8, client_version: []const u8, daemon_exe_mtime_ms: i64, own_exe_mtime_ms: ?i64) BuildMismatch {
    if (!std.mem.eql(u8, daemon_version, client_version)) return .version;
    const own = own_exe_mtime_ms orelse return .none;
    return if (daemon_exe_mtime_ms != 0 and own != daemon_exe_mtime_ms) .binary else .none;
}

/// mtime (ms) of this client's own binary, for stale-daemon detection
/// against hello_ok's daemon_exe_mtime_ms. null when unresolvable.
fn selfExeMtimeMs(gpa: std.mem.Allocator, io: Io) ?i64 {
    const path = std.process.executablePathAlloc(io, gpa) catch return null;
    defer gpa.free(path);
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
}

/// Transport verdicts are collected per frame and acted on once, below the
/// event switch: the reader's end can surface in the drain loop too, and
/// starting/adopting a reconnect must happen exactly once per frame.
pub const TransportVerdicts = struct {
    conn_lost: ?[]const u8 = null,
    reconnect: ??*attach.Conn = null,
};

/// Mouse tracking prevents some terminals from handling OSC 8 activation
/// themselves. Ctrl/Command+left-click is therefore handled by Marlin using
/// the link metadata already painted into the current Vaxis screen.
pub fn linkUriAtMouse(win: anytype, mouse: vaxis.Mouse) ?[]const u8 {
    if (mouse.col < 0 or mouse.row < 0) return null;
    const col: u16 = @intCast(mouse.col);
    const row: u16 = @intCast(mouse.row);
    if (col >= win.width or row >= win.height) return null;
    // During draw, use the live window. Between frames only screen_last owns
    // its strings. Index in usize since InternalScreen.readCell uses u16.
    const uri = if (@TypeOf(win) == vaxis.Window)
        (win.readCell(col, row) orelse return null).link.uri
    else
        win.buf[@as(usize, row) * win.width + col].uri.items;
    if (!std.mem.startsWith(u8, uri, "https://") and
        !std.mem.startsWith(u8, uri, "http://") and
        !std.mem.startsWith(u8, uri, "file://")) return null;
    return uri;
}

pub fn linkAtMouse(win: anytype, mouse: vaxis.Mouse, super_held: bool) ?[]const u8 {
    if (mouse.type != .press or mouse.button != .left or (!mouse.mods.ctrl and !super_held)) return null;
    return linkUriAtMouse(win, mouse);
}

fn openExternalLink(app: *App, uri: []const u8) void {
    const opener = switch (builtin.os.tag) {
        .macos => "/usr/bin/open",
        .linux => "xdg-open",
        else => {
            app.setNotice("opening links is unsupported on this platform", .{});
            return;
        },
    };
    const result = std.process.run(app.gpa, app.io, .{
        .argv = &.{ opener, uri },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch {
        app.setNotice("could not open link", .{});
        return;
    };
    defer app.gpa.free(result.stdout);
    defer app.gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0)
        app.setNotice("could not open link", .{});
}

/// The one place every Event variant is handled. The main loop calls it for
/// the event it woke on and for each event drained behind a daemon line, so
/// a new variant is added here once and the compiler enforces coverage.
/// Largest bracketed paste kept; the rest is dropped.
const max_paste_bytes: usize = 16 * 1024 * 1024;

/// One key of a bracketed paste, as the text it stands for. Terminals send
/// a pasted newline as CR (Enter), some as CRLF or LF (Ctrl+J); each is one
/// "\n". Other control keys carry no text and are dropped.
fn collectPastedKey(app: *App, gpa: std.mem.Allocator, key: vaxis.Key) void {
    const collected = &app.paste_collect.?;
    const after_cr = app.paste_after_cr;
    app.paste_after_cr = false;
    if (collected.items.len >= max_paste_bytes) return;
    if (key.matches(vaxis.Key.enter, .{})) {
        collected.append(gpa, '\n') catch {};
        app.paste_after_cr = true;
    } else if (key.matches('j', .{ .ctrl = true })) {
        if (!after_cr) collected.append(gpa, '\n') catch {};
    } else if (key.matches(vaxis.Key.tab, .{})) {
        collected.append(gpa, '\t') catch {};
    } else if (key.text) |text| {
        collected.appendSlice(gpa, text) catch {};
    }
}

/// Pasted text, to a live shell (as a paste the program can tell apart
/// from typing) or the composer; takes ownership of `text` (gpa).
fn pasteText(app: *App, gpa: std.mem.Allocator, text: []const u8) void {
    app.cancelTabRestore();
    defer gpa.free(@constCast(text));
    app.hover_mouse = null;
    if (app.local.state != null) {
        app.recordUserActivity();
        return app.local.paste(app, @constCast(text));
    }
    if (shell_tab.paste(app, @constCast(text))) return app.recordUserActivity();
    if (app.dismissScreensaver()) return;
    app.recordUserActivity();
    app.view.editor.paste(text);
    if (app.otel_header_prompt or app.setup.prompt == .credential) @memset(@constCast(text), 0);
}

pub fn dispatchEvent(
    app: *App,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    gpa: std.mem.Allocator,
    event: Event,
    _: *TransportVerdicts,
) !void {
    defer pane_ui.reconcile(app);
    switch (event) {
        .key_press => |key| {
            if (app.host) |h| h.workspace.requested = null;
            if (app.paste_collect != null) return collectPastedKey(app, gpa, key);
            // A lone modifier press is not intent: cmd-tab away from the
            // terminal reports the cmd press itself (kitty protocol), and
            // that must not dismiss the screensaver or count as activity.
            if (key.codepoint == vaxis.Key.left_super or key.codepoint == vaxis.Key.right_super)
                app.link_super_held = true;
            if (key.isModifier()) return;
            app.cancelTabRestore();
            if (app.host) |h| if (h.workspace.saved.restore_pending) {
                h.workspace.saved.restore_pending = false;
                h.workspace.saved.incomplete = true;
            };
            app.hover_mouse = null;
            app.recordUserActivity();
            if (screenshot.isKey(key)) return screenshot.request(app, .full);
            if (app.pane_prefix) return pane_ui.key(app, key);
            if (app.shell_prefix_pending and key.matches('w', .{})) {
                app.shell_prefix_pending = false;
                app.pane_prefix = true;
                return;
            }
            if (app.local.state != null) return app.local.key(app, key);
            if (shell_tab.key(app, key)) return;
            if (app.dismissScreensaver()) return;
            try handleKey(app, key);
        },
        .key_release => |key| {
            if (key.codepoint == vaxis.Key.left_super or key.codepoint == vaxis.Key.right_super)
                app.link_super_held = false;
            if (isVoiceKey(key) and app.voice_rt.phase == .recording and
                app.voice_rt.setup != null and app.voice_rt.setup.?.mode == .ptt)
                app.stopVoiceRecording();
        },
        .voice => |vev| app.handleVoiceEvent(vev),
        .stream_frame => app.paceStream(),
        .screenshot => |outcome| screenshot.done(app, outcome),
        .mouse => |raw| {
            app.presence_last_activity_ms = nowWallMs(app.io);
            if (app.screensaver_active) return;
            if (raw.type == .press) app.cancelTabRestore();
            if (raw.type == .press or raw.type == .drag) app.pressed_file_link.clearRetainingCapacity();
            // The model picker is terminal-wide, even above split panes and links.
            if (app.picker != null and app.picker_kind.isModel()) {
                const over_row = if (app.model_rows) |rows| rows.bounds.contains(raw.col, raw.row) else false;
                vx.setMouseShape(if (over_row) .pointer else .default);
                return handleMouse(app, raw);
            }
            if (raw.row < app.tabBarRows() and raw.button == .left) return handleMouse(app, raw);
            const m = pane_ui.mouse(app, raw) orelse return;
            const bar = app.show_tab_bar;
            if (app.pane_rect != null) app.show_tab_bar = false;
            defer app.show_tab_bar = bar;
            if (app.local.state != null) return app.local.mouse(app, m);
            if (shell_tab.mouse(app, m)) return;
            app.hover_mouse = if (m.type == .motion and m.button == .none) m else null;
            const link = linkUriAtMouse(&vx.screen_last, raw);
            vx.setMouseShape(if (link != null or (app.image_view_len == 0 and app.imageAtMouse(m) != null) or app.ctxHitAtMouse(m) or app.statusHitAtMouse(app.approval_hit, m)) .pointer else .default);
            if (linkAtMouse(&vx.screen_last, raw, app.link_super_held)) |uri| {
                openExternalLink(app, uri);
                return;
            }
            const selecting = app.view.sel_dragging;
            handleMouse(app, m);
            // A plain click is a selection that ended on its starting cell.
            // Compare the URI too, since streamed output can move under it.
            if (m.type == .press and m.button == .left and !m.mods.shift and !m.mods.alt and app.view.sel_dragging) {
                const uri = link orelse return;
                if (std.mem.startsWith(u8, uri, "file://")) try app.pressed_file_link.appendSlice(gpa, uri);
            } else if (m.type == .release and selecting and app.view.sel_anchor == null and app.pressed_file_link.items.len > 0) {
                app.file_copy_pending = std.mem.eql(u8, app.pressed_file_link.items, link orelse "");
            }
        },
        .mouse_leave => {
            app.pressed_file_link.clearRetainingCapacity();
            app.hover_mouse = null;
            vx.setMouseShape(.default);
        },
        .focus_in => {
            app.terminal_focused = true;
            if (app.local.state == null) _ = app.unread_completions.remove(app.rootSessionId(app.view.sid));
            app.presence_last_activity_ms = nowWallMs(app.io);
        },
        .focus_out => {
            app.pressed_file_link.clearRetainingCapacity();
            app.hover_mouse = null;
            app.terminal_focused = false;
        },
        .color_report => |report| {
            app.terminal_theme.applyReport(report);
            shell_tab.themeChanged(app);
            if (app.local.state) |state| if (state.shell_id) |id| if (shell_tab.theme(app)) |theme| {
                if (app.local.conn) |c| c.send(.{ .shell_theme = .{ .shell_id = id, .theme = theme } }) catch {};
            };
        },
        .tick => {
            app.maybeRequestGitStatus(nowWallMs(app.io));
            app.maybeRequestRecap(nowWallMs(app.io));
            pane_ui.tickSpinners(app);
            app.voiceTick();
            app.tickUiAnimation();
            app.expireNotice();
            app.expireCompactArm();
        },
        .winsize => |ws| {
            app.model_rows = null;
            app.hover_mouse = null;
            app.term_cols = ws.cols;
            app.term_rows = ws.rows;
            app.recordCellPixels(ws);
            if (app.effect_engine) |*engine| {
                engine.setCellPixels(app.cell_px_w, app.cell_px_h);
                try engine.resize(@intCast(@min(ws.cols, std.math.maxInt(u16))), ws.rows);
            }
            try vx.resize(gpa, tty.writer(), ws);
        },
        .paste => |text| pasteText(app, gpa, text),
        .paste_start => {
            app.cancelTabRestore();
            if (app.paste_collect == null) app.paste_collect = .empty;
            app.paste_after_cr = false;
        },
        .paste_end => {
            var collected = app.paste_collect orelse return;
            app.paste_collect = null;
            const text = collected.toOwnedSlice(gpa) catch {
                collected.deinit(gpa);
                return;
            };
            pasteText(app, gpa, text);
        },
        // The main loop pumps DaemonLines itself (pumpDaemonLines).
        .daemon_ready => {},
        .reconnected => |maybe| {
            const owner = maybe.app;
            shell_tab.connectionLost(owner);
            // A clip or setup on the old connection will never be answered.
            if (owner.remote_transport) {
                if (owner.voice_rt.phase == .transcribing) owner.voice_rt.phase = .idle;
                owner.voice_rt.remote_setup_running = false;
            }
            owner.cwd_completion_key = null;
            owner.cwd_completion_waiting_key = null;
            owner.catalog_loading = false;
            owner.pending_effort = null;
            owner.syncAnimationTicker();
            owner.host.?.verdicts.reconnect = maybe.conn;
        },
    }
}

/// One thing the daemon reader queued.
fn handleDaemonItem(app: *App, item: daemon_lines.Item, verdicts: *TransportVerdicts) void {
    switch (item) {
        .line => |line| app.handleDaemonLine(line),
        .local_line => |line| app.local.handle(app, line),
        .local_connected => |result| app.local.connected(app, result),
        .local_gone => app.local.disconnected(app),
        .gone => |reason| {
            shell_tab.connectionLost(app);
            verdicts.conn_lost = reason;
        },
    }
}

/// How long the main loop handles daemon lines before drawing a frame:
/// a burst (a replay) still costs one frame, and a flood still draws ten a
/// second.
const daemon_pump_budget_ns: i96 = 100 * std.time.ns_per_ms;

/// Handle what the daemon sent, and before each line every other event
/// waiting (keys first): Ctrl+C must not queue behind a flood of output.
fn pumpDaemonLines(
    owner: *App,
    app: *App,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    gpa: std.mem.Allocator,
    loop: *vaxis.Loop(Event),
    lines: *DaemonLines,
    verdicts: *TransportVerdicts,
) !void {
    const Ctx = struct {
        owner: *App,
        app: *App,
        vx: *vaxis.Vaxis,
        tty: *vaxis.Tty,
        gpa: std.mem.Allocator,
        loop: *vaxis.Loop(Event),
        verdicts: *TransportVerdicts,

        wake_again: bool = false,

        pub fn others(ctx: *@This()) !void {
            while (try ctx.loop.tryEvent()) |queued| {
                if (queued == .daemon_ready) {
                    ctx.wake_again = true;
                    continue;
                }
                try dispatchEvent(ctx.app, ctx.vx, ctx.tty, ctx.gpa, queued, ctx.verdicts);
                if (ctx.app.host.?.workspace.focus != null) break;
            }
        }

        pub fn stop(ctx: *@This()) bool {
            return ctx.app.should_quit or ctx.app.host.?.workspace.focus != null;
        }

        pub fn item(ctx: *@This(), it: daemon_lines.Item) !void {
            handleDaemonItem(ctx.owner, it, ctx.verdicts);
        }
    };
    var ctx: Ctx = .{ .owner = owner, .app = app, .vx = vx, .tty = tty, .gpa = gpa, .loop = loop, .verdicts = verdicts };
    const deadline: Io.Timestamp = .{ .nanoseconds = Io.Timestamp.now(app.io, .awake).nanoseconds + daemon_pump_budget_ns };
    if (try daemon_lines.pump(lines, app.io, &ctx, deadline) or ctx.wake_again) try loop.postEvent(.daemon_ready);
}

fn animationThread(ws: *Workspace, loop: *vaxis.Loop(Event)) void {
    var next_presence_tick: i64 = 0;
    var last_tick_ms: i64 = 0;
    while (ws.ticker.load(.acquire)) |app| {
        // Streamed text waiting to be revealed gets 60 fps frames of its
        // own; the regular tick keeps its cadence meanwhile.
        if (app.stream_pacing_active.load(.acquire)) {
            loop.postEvent(.stream_frame) catch return;
            const now = nowWallMs(app.io);
            if (now - last_tick_ms >= 90) {
                loop.postEvent(.tick) catch return;
                last_tick_ms = now;
            }
            app.io.sleep(.fromMilliseconds(16), .awake) catch {};
            continue;
        }
        last_tick_ms = nowWallMs(app.io);
        if (app.fast_effect_active.load(.acquire)) {
            // High-motion effects use the 60 fps presentation tier.
            loop.postEvent(.tick) catch return;
            app.io.sleep(.fromMilliseconds(16), .awake) catch {};
        } else if (app.ui_animation_active.load(.acquire)) {
            loop.postEvent(.tick) catch return;
            app.io.sleep(.fromMilliseconds(33), .awake) catch {};
        } else if (app.animation_active.load(.acquire)) {
            loop.postEvent(.tick) catch return;
            // In slices, so newly streamed rows start pacing promptly.
            for (0..6) |_| {
                if (app.stream_pacing_active.load(.acquire)) break;
                app.io.sleep(.fromMilliseconds(15), .awake) catch {};
            }
        } else {
            app.io.sleep(.fromMilliseconds(200), .awake) catch {};
            const now = nowWallMs(app.io);
            if (now >= next_presence_tick) {
                loop.postEvent(.tick) catch return;
                next_presence_tick = now + 1000;
            }
            // Pending deadlines need one.
            const notice_deadline = app.notice_deadline_ms.load(.acquire);
            const compact_deadline = app.compact_armed_deadline_ms.load(.acquire);
            const saver_deadline = app.screensaver_deadline_ms.load(.acquire);
            if ((notice_deadline != 0 and now >= notice_deadline) or
                (compact_deadline != 0 and now >= compact_deadline) or
                (saver_deadline != 0 and now >= saver_deadline))
                loop.postEvent(.tick) catch return;
        }
    }
}

pub const RebootPlan = struct {
    request: RebootRequest = .{},
    sid: u64 = 0,
};

/// One independent session client per host. Only the foreground client
/// draws or receives keys. Socket readers never share a queue across hosts.
pub const Host = struct {
    workspace: *Workspace,
    mark_buf: [32]u8 = undefined,
    tab_mark: []const u8 = "",
    preferred_sid: ?u64 = null,
    last_focus: ?workspace_file.Focus = null,
    search_target: ?*App = null,
    search_id: u64 = 0,
    setup_lock: Io.Mutex = .init,
    setup_conn: ?*attach.Conn = null,
    env: std.process.Environ.Map,
    app: App = undefined,
    initialized: bool = false,
    lines: DaemonLines = .{},
    rt: ?std.Thread = null,
    reconnect_job: ReconnectJob = undefined,
    reconnect_thread: ?std.Thread = null,
    verdicts: TransportVerdicts = .{},
    loading: ?std.Thread = null,
    loaded: std.atomic.Value(bool) = .init(false),
    cancel: attach.ConnectCancel = .{},
    failure: ?anyerror = null,

    pub fn name(h: *const Host) []const u8 {
        const remote = h.env.get(attach.remote_env) orelse return "local";
        return if (std.mem.eql(u8, remote, "local")) "ssh:local" else remote;
    }

    // Called after painting the foreground tab. Only a change of focus
    // writes to disk, so a background client cannot keep reclaiming focus.
    fn rememberFocus(h: *Host) void {
        const app = &h.app;
        if (!app.terminal_focused) {
            h.last_focus = null;
            return;
        }
        if (app.saved_shell != null or app.saved_web) return;
        const now = workspace_file.Focus.current(app);
        if (h.last_focus) |last| if (std.meta.eql(last, now)) return;
        h.last_focus = now;
        now.save(app.gpa, app.io, &h.env, h.name()) catch |err| {
            app.setNotice("could not save tab focus ({t})", .{err});
        };
    }

    fn create(ws: *Workspace, destination: []const u8) !*Host {
        const h = try ws.gpa.create(Host);
        errdefer ws.gpa.destroy(h);
        h.* = .{ .workspace = ws, .env = try ws.env.clone(ws.gpa) };
        errdefer h.env.deinit();
        h.tab_mark = ws.tabMark(destination, &h.mark_buf);
        if (std.mem.eql(u8, destination, "local")) {
            _ = h.env.swapRemove(attach.remote_env);
        } else try h.env.put(attach.remote_env, if (std.mem.eql(u8, destination, "ssh:local")) "local" else destination);
        return h;
    }

    fn load(h: *Host) void {
        const ws = h.workspace;
        const loop = ws.loop.?;
        h.prepare(null, null, true) catch |err| {
            h.failure = err;
        };
        h.loaded.store(true, .release);
        loop.postEvent(.daemon_ready) catch {};
    }

    fn begin(h: *Host, loop: *vaxis.Loop(Event)) !void {
        const app = &h.app;
        app.loop = loop;
        if (app.voiceOnDaemon()) app.requestRemoteVoice(.silent) else app.initVoiceFromConfig();
        const conn = app.conn;
        try conn.watchSessions();
        if (conn.handover) conn.send(.{ .handover_watch = .{} }) catch {};
        conn.send(.{ .council_list = .{} }) catch {};
        h.rt = try std.Thread.spawn(.{}, readerThread, .{ app.gpa, conn, loop, &h.lines, false });
        app.local.start(app, &h.lines, h.workspace.exe);
        app.sendPresence(true);
        shell_tab.connected(app);
        conn.send(.{ .web_status = .{} }) catch {};
    }

    fn destroy(h: *Host) void {
        const ws = h.workspace;
        h.cancel.cancel();
        if (h.loading) |t| {
            h.setup_lock.lockUncancelable(ws.io);
            if (h.setup_conn) |c| c.shutdown();
            h.setup_lock.unlock(ws.io);
            t.join();
        }
        if (h.initialized) {
            const app = &h.app;
            if (h.reconnect_thread) |t| {
                h.reconnect_job.stop();
                t.join();
            }
            if (h.verdicts.reconnect) |maybe| if (maybe) |c| c.deinit();
            h.lines.close(ws.io);
            app.conn.shutdown();
            app.local.stop();
            if (h.rt) |t| t.join();
            while (h.lines.pop(ws.io)) |item| switch (item) {
                .line, .local_line => |line| ws.gpa.free(line),
                .local_connected => |result| if (result) |c| c.deinit() else |_| {},
                else => {},
            };
            app.conn.deinit();
            app.deinit();
        }
        h.env.deinit();
        ws.gpa.destroy(h);
    }

    fn reconnect(h: *Host) !void {
        h.reconnect_job = .{
            .app = &h.app,
            .loop = h.workspace.loop.?,
            .self_exe = h.workspace.exe,
            .replay = if (h.app.remote_transport) reconnectSubscription(&h.app.view) else null,
        };
        h.reconnect_thread = try std.Thread.spawn(.{}, ReconnectJob.run, .{&h.reconnect_job});
    }

    fn processTransport(h: *Host) !void {
        const app = &h.app;
        const verdicts = h.verdicts;
        h.verdicts = .{};
        if (verdicts.conn_lost != null and !app.should_quit and h.reconnect_thread == null) {
            app.reconnecting = true;
            // OpenSSH inherits stderr for authentication prompts. Diagnostics
            // can scroll the real terminal behind the diff renderer's back.
            if (app.remote_transport) app.refresh_requested = true;
            search_mod.lost(h);
            if (app.handover_token_len == 0) app.setNotice("connection lost — reconnecting…", .{});
            try h.reconnect();
        }
        if (verdicts.reconnect) |maybe| {
            if (h.reconnect_thread) |t| t.join();
            h.reconnect_thread = null;
            if (maybe) |c| {
                // Never feed buffered blocks to a different view if the
                // user switched tabs or the replay cursor changed offline.
                if (h.reconnect_job.replay) |sent| {
                    if (!std.meta.eql(sent, reconnectSubscription(&app.view))) {
                        c.deinit();
                        return h.reconnect();
                    }
                }
                if (!adoptReconnectedConn(app, h.workspace.loop.?, &h.lines, &h.rt.?, c)) {
                    if (app.remote_transport and !app.should_quit) return h.reconnect();
                    return error.RestoreFailed;
                }
            } else return error.ReconnectFailed;
        }
        if (!app.reconnecting and !app.should_quit) {
            app.sendPresence(verdicts.reconnect != null);
            const now = nowWallMs(app.io);
            if ((app.web_view and now - app.web_poll_ms >= 1000) or verdicts.reconnect != null) {
                app.conn.send(.{ .web_status = .{} }) catch {};
                app.web_poll_ms = now;
            }
        }
    }

    fn prepare(h: *Host, sid_arg: ?[]const u8, session_file_path: ?[]const u8, allow_create: bool) !void {
        const ws = h.workspace;
        const gpa = ws.gpa;
        const io = ws.io;
        const cfg = ws.cfg;
        const environ = &h.env;
        const saved_focus = if (sid_arg == null and h.preferred_sid == null) blk: {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            break :blk workspace_file.Focus.load(arena.allocator(), io, environ, h.name());
        } else null;
        const preferred = h.preferred_sid orelse if (saved_focus) |focus| focus.sid else null;
        var id_buf: [21]u8 = undefined;
        const lookup = sid_arg orelse if (preferred) |id| try std.fmt.bufPrint(&id_buf, "@{d}", .{id}) else null;
        // SSH must not read an authentication prompt from the live TUI.
        const conn = try attach.connectTui(gpa, io, environ, ws.exe, &h.cancel, ws.loop != null, lookup, tui_attach);
        errdefer conn.deinit();
        // Cancel reads between the handshake and reader thread startup.
        // Unpublish before any error path can free the connection.
        h.setup_lock.lockUncancelable(io);
        h.setup_conn = conn;
        h.setup_lock.unlock(io);
        defer {
            h.setup_lock.lockUncancelable(io);
            h.setup_conn = null;
            h.setup_lock.unlock(io);
        }
        if (h.cancel.isCancelled()) return error.Canceled;
        var model_at_start: []const u8 = cfg.model_default;
        var effort_at_start: proto.ReasoningEffort = cfg.effort_default;
        var model_buf: [256]u8 = undefined;
        var cwd_at_start: []const u8 = "";
        var cwd_buf: [4096]u8 = undefined;
        var initial_known_ids: std.ArrayList(u64) = .empty;
        var setup_at_start: ?SetupReadiness = null;
        var auto_selected_at_start = false;
        var initial_ids_transferred = false;
        defer if (!initial_ids_transferred) initial_known_ids.deinit(gpa);

        var sid: u64 = 0;
        var restore: ?workspace_file.Focus = null;
        {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            // Fetch metadata even for an explicit attach: the session may have
            // been created from another directory (or another client process).
            var list = try conn.recvUntil(arena, .session_list_result);
            var here_buf: [4096]u8 = undefined;
            const remote = environ.get(attach.remote_env) != null;
            const here: ?[]const u8 = if (sid_arg == null and allow_create and !remote)
                here_buf[0..try std.process.currentPath(io, &here_buf)]
            else
                null;
            const scope = if (h.preferred_sid != null) null else here;
            // A saved ID is only a hint. An archived or out-of-project match
            // needs the complete list for normal fallback selection. Older
            // daemons already returned that list and omit known_ids.
            if (sid_arg == null and preferred != null and list.known_ids != null and
                initial_session.remembered(list.sessions, preferred.?, scope) == null)
            {
                try conn.send(.{ .session_list = .{ .include_archived = true } });
                list = try conn.recvUntil(arena, .session_list_result);
            }
            if (list.known_ids) |ids| {
                try initial_known_ids.appendSlice(gpa, ids);
            } else for (list.sessions) |session| try initial_known_ids.append(gpa, session.sid);
            var selected: ?usize = null;
            if (sid_arg) |query| {
                const requested = session_handle.resolve(query, initial_known_ids.items) catch |err| {
                    switch (err) {
                        error.PrefixTooShort => std.log.err("session handle '{s}' is too short (use at least {d} characters)", .{ query, session_handle.min_prefix_len }),
                        error.InvalidHandle => std.log.err("invalid session handle '{s}'", .{query}),
                        error.NotFound => std.log.err("no session matches '{s}'", .{query}),
                        error.Ambiguous => std.log.err("session handle '{s}' is ambiguous; use more characters from `marlin ls --all`", .{query}),
                    }
                    return error.InvalidSession;
                };
                sid = requested;
                for (list.sessions, 0..) |session, i| {
                    if (session.sid == requested) {
                        selected = i;
                        break;
                    }
                }
            } else {
                if (preferred) |id| {
                    selected = initial_session.remembered(list.sessions, id, scope);
                    if (selected != null and ws.loop == null) restore = saved_focus;
                }
                if (selected == null) selected = if (allow_create)
                    initial_session.pick(list.sessions, here orelse "", remote)
                else
                    initial_session.pickAttach(list.sessions);
                if (selected) |i| sid = list.sessions[i].sid;
            }

            if (selected) |i| {
                const m = list.sessions[i].model;
                const model_len = @min(m.len, model_buf.len);
                @memcpy(model_buf[0..model_len], m[0..model_len]);
                model_at_start = model_buf[0..model_len];
                effort_at_start = list.sessions[i].effort;

                const session_cwd = list.sessions[i].cwd;
                const cwd_len = @min(session_cwd.len, cwd_buf.len);
                @memcpy(cwd_buf[0..cwd_len], session_cwd[0..cwd_len]);
                cwd_at_start = cwd_buf[0..cwd_len];
            } else if (sid_arg == null) {
                if (!allow_create) {
                    var err_buf: [256]u8 = undefined;
                    var err_w: Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
                    err_w.interface.print("marlin attach: no active sessions (run `marlin` to start one)\n", .{}) catch {};
                    err_w.interface.flush() catch {};
                    return error.InvalidSession;
                }
                // Backend facts come from the daemon host. This matters over SSH:
                // the client machine's config, keys, and installed guest binaries
                // say nothing about what will execute the turn.
                try conn.send(.{ .setup_status = .{ .probe_guests = false } });
                const setup = try conn.recvUntil(arena, .setup_status_result);
                setup_at_start = .fromWire(setup);
                // In-session bootstrap: pick a ready detected guest or API key
                // automatically instead of blocking first run with a setup modal.
                const resolved = setup_at_start.?.resolveInitialModel(setup.default_model);
                auto_selected_at_start = resolved.auto_selected;
                effort_at_start = setup.default_effort;
                const configured_model_len = @min(resolved.model.len, model_buf.len);
                @memcpy(model_buf[0..configured_model_len], resolved.model[0..configured_model_len]);
                model_at_start = model_buf[0..configured_model_len];
                if (conn.transport == .child) {
                    if (!std.fs.path.isAbsolute(setup.home) or setup.home.len > cwd_buf.len) {
                        try eprint(io, "marlin: remote home unavailable, update the remote daemon or attach to a session\n", .{});
                        return error.StartupFailed;
                    }
                    @memcpy(cwd_buf[0..setup.home.len], setup.home);
                    cwd_at_start = cwd_buf[0..setup.home.len];
                } else cwd_at_start = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
                try conn.send(.{ .session_create = .{
                    .cwd = cwd_at_start,
                    .model = model_at_start,
                    .effort = effort_at_start,
                } });
                const created = try conn.recvUntil(arena, .session_created);
                sid = created.sid;
                try initial_known_ids.append(gpa, sid);
            }
            if (session_file_path) |path| {
                session_file.write(io, path, sid) catch |err| {
                    std.log.err("cannot write session file '{s}': {t}", .{ path, err });
                    return error.StartupFailed;
                };
            }
            // Only a matching acknowledgement replaces the normal request.
            // A legacy daemon or fallback selection still needs a subscription.
            if (list.subscribed_sid) |subscribed| {
                if (subscribed != sid) return error.UnexpectedSubscription;
                conn.watching_sessions = true;
            } else try conn.send(.{ .sub = tui_attach.subscription(sid) });
        }

        const app = &h.app;
        app.* = .{
            .host = h,
            .saved_shell = if (restore) |saved| saved.shell else null,
            .saved_web = if (restore) |saved| saved.web else false,
            .gpa = gpa,
            .io = io,
            .conn = conn,
            .git_supported = conn.git_status,
            .pause_supported = conn.pause_resume,
            .daemon_hostname = conn.hostname(),
            .recaps_supported = conn.session_recaps,
            .meditating = conn.meditating,
            .view = .{
                .sid = sid,
                .editor = Editor.init(gpa),
                .history_complete = false,
                .history_loading = true,
            },
            .environ = environ,
            .remote_transport = conn.transport == .child,
            .known_session_ids = initial_known_ids,
            .cfg = cfg,
        };
        initial_ids_transferred = true;
        errdefer app.deinit();
        var terminal_restore_buf: [4096]u8 = undefined;
        if (std.process.currentPath(io, &terminal_restore_buf)) |len| {
            try app.terminal_restore_cwd.appendSlice(gpa, terminal_restore_buf[0..len]);
        } else |_| {}
        app.setModelStr(model_at_start);
        if (setup_at_start) |readiness| {
            app.setup.readiness = readiness;
            app.setup.readiness_known = true;
            app.setup.auto_selected = auto_selected_at_start;
        }
        app.show_tab_bar = cfg.ui_tab_bar;
        app.bell_enabled = cfg.ui_bell;
        app.stream_pacing = cfg.ui_stream_pacing;
        app.brief_replies = cfg.ui_brief_agent_replies;
        app.screensaver_timeout_ms = cfg.ui_screensaver_after_ms;
        app.screensaver_kind = effects.Kind.parse(cfg.ui_screensaver_effect) orelse .matrix;
        app.shell_prefix = shell_tab.Prefix.parse(cfg.ui_shell_prefix) orelse prefix: {
            app.setNotice("[ui] shell_prefix \"{s}\" is not a ctrl+key; using ctrl+b", .{cfg.ui_shell_prefix});
            break :prefix .default;
        };
        app.recordUserActivity();
        app.view.recap.last_activity_ms = 0;
        app.syncAnimationTicker();
        app.view.effort = effort_at_start;
        app.setCwdStr(cwd_at_start);
        if (environ.get("HOME")) |home| app.setHomeStr(home);
        app.touchRecentSession(sid);
        // Healthy filtering is visible in the status-bar segment already; only
        // a misconfiguration (configured but failed to load) warrants a notice.
        if (!conn.network_filtering and conn.network_configured) {
            app.setNotice("dnsblock configured but unavailable — feed load failed; networking is fail-open", .{});
        }
        // Stale-daemon warning, ordered after the network notice so it wins the
        // single notice slot.
        app.cacheWelcomeFacts();
        app.checkDaemonBuild(if (conn.transport == .socket) selfExeMtimeMs(gpa, io) else null);

        h.initialized = true;
    }
};

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    cfg: config.Config,
    exe: []const u8,
    loop: ?*vaxis.Loop(Event) = null,
    panes: @import("panes.zig").Tree = .{},
    hosts: std.ArrayList(*Host) = .empty,
    saved: workspace_file.Saved = .{},
    connecting: std.ArrayList(*Host) = .empty,
    focus: ?*Host = null,
    requested: ?*Host = null,
    ticker: std.atomic.Value(?*App) = .init(null),

    fn deinit(ws: *Workspace) void {
        ws.panes.deinit(ws.gpa);
        for (ws.connecting.items) |h| h.destroy();
        for (ws.hosts.items) |h| h.destroy();
        ws.hosts.deinit(ws.gpa);
        ws.connecting.deinit(ws.gpa);
        ws.saved.deinit(ws.gpa);
    }

    pub const local_mark = "⌂";

    fn markTaken(ws: *const Workspace, mark: []const u8) bool {
        for (ws.hosts.items) |h| if (std.mem.eql(u8, mark, h.tab_mark)) return true;
        for (ws.connecting.items) |h| if (std.mem.eql(u8, mark, h.tab_mark)) return true;
        return false;
    }

    /// Assign once, so adding a host or sorting a workspace never renames
    /// existing tabs. Keep digits separate from the Alt+number shortcut.
    pub fn tabMark(ws: *const Workspace, destination: []const u8, buf: *[32]u8) []const u8 {
        if (std.mem.eql(u8, destination, "local")) return local_mark;
        const remote = if (std.mem.eql(u8, destination, "ssh:local")) "local" else destination;
        const alias = if (std.mem.lastIndexOfScalar(u8, remote, '@')) |at| remote[at + 1 ..] else remote;
        for (alias[0..@min(3, alias.len)], 0..) |c, i| {
            if (!std.ascii.isAlphabetic(c)) break;
            buf[i] = std.ascii.toLower(c);
            const prefix = buf[0 .. i + 1];
            if (!ws.markTaken(prefix)) return prefix;
        }
        // Numeric targets and aliases with the same first three letters.
        var n: usize = 1;
        while (true) : (n += 1) {
            const mark = std.fmt.bufPrint(buf, "@{d}·", .{n}) catch unreachable;
            if (!ws.markTaken(mark)) return mark;
        }
    }

    pub fn find(ws: *Workspace, destination: []const u8) ?*Host {
        for (ws.hosts.items) |h| if (std.mem.eql(u8, h.name(), destination)) return h;
        return null;
    }

    pub fn add(ws: *Workspace, app: *App, destination: []const u8, focus: bool) !void {
        if (destination.len == 0 or destination[0] == '-' or std.mem.indexOfAny(u8, destination, " \t\r\n") != null) return error.InvalidHost;
        for (destination) |c| if (std.ascii.isControl(c)) return error.InvalidHost;
        if (ws.find(destination)) |h| {
            if (focus) {
                if (h.app.reconnecting and h.reconnect_thread == null) try h.reconnect();
                ws.focus = h;
            }
            return;
        }
        for (ws.connecting.items) |h| if (std.mem.eql(u8, h.name(), destination)) {
            if (focus) ws.requested = h;
            return;
        };
        try ws.connecting.ensureUnusedCapacity(ws.gpa, 1);
        try ws.hosts.ensureUnusedCapacity(ws.gpa, ws.connecting.items.len + 1);
        const h = try Host.create(ws, destination);
        errdefer h.destroy();
        if (ws.saved.selection(destination)) |entry| h.preferred_sid = entry.sid;
        h.loading = try std.Thread.spawn(.{}, Host.load, .{h});
        ws.connecting.appendAssumeCapacity(h);
        if (focus) ws.requested = h;
        app.setNotice("connecting to {s}…", .{destination});
    }

    fn ready(ws: *Workspace, app: *App) void {
        var i: usize = 0;
        while (i < ws.connecting.items.len) {
            const h = ws.connecting.items[i];
            if (!h.loaded.load(.acquire)) {
                i += 1;
                continue;
            }
            _ = ws.connecting.orderedRemove(i);
            h.loading.?.join();
            h.loading = null;
            const requested = ws.requested == h;
            if (requested) ws.requested = null;
            if (h.failure == null) {
                h.app.terminal_focused = false;
                h.app.kitty_graphics = app.kitty_graphics;
                h.app.terminal_theme = app.terminal_theme;
                h.app.voice_rt.kitty_release = app.voice_rt.kitty_release;
                h.app.term_rows = app.term_rows;
                h.app.term_cols = app.term_cols;
                h.app.cell_px_w = app.cell_px_w;
                h.app.cell_px_h = app.cell_px_h;
                h.begin(ws.loop.?) catch |err| {
                    h.failure = err;
                };
            }
            if (h.failure) |err| {
                if (h.preferred_sid != null) ws.saved.incomplete = true;
                app.setNotice("could not open {s} ({t})", .{ h.name(), err });
                h.destroy();
                continue;
            }
            ws.hosts.appendAssumeCapacity(h);
            ws.saved.sort(ws);
            ws.saved.restore(h, requested);
            if (requested) ws.focus = h;
        }
    }

    fn activate(ws: *Workspace, previous: *App) *App {
        const h = ws.focus orelse return previous;
        ws.focus = null;
        const next = &h.app;
        if (next == previous) return previous;
        if (previous.voice_rt.phase != .idle or previous.voice_rt.remote_setup_running or previous.paste_collect != null) {
            previous.setNotice("finish input before switching hosts", .{});
            return previous;
        }
        // The terminal retains the previous host's title, directory and
        // progress until the next render explicitly changes them.
        std.mem.swap(std.ArrayList(u8), &previous.terminal_title, &next.terminal_title);
        std.mem.swap(std.ArrayList(u8), &previous.terminal_cwd, &next.terminal_cwd);
        next.terminal_progress = null;
        // Kitty image IDs and placements belong to the physical terminal.
        // Transfer its cache so the next render retires old placements
        // and keeps image IDs unique across hosts.
        std.mem.swap(shell_images.Display, &previous.shell_images, &next.shell_images);
        std.mem.swap(shell_images.Display, &previous.image_display, &next.image_display);
        next.terminal_theme = previous.terminal_theme;
        next.terminal_focused = previous.terminal_focused;
        h.last_focus = null;
        previous.terminal_focused = false;
        previous.sendPresence(true);
        if (ws.panes.find(@import("panes.zig").Target.current(previous.host.?)) == null) previous.local.switchAway(previous);
        next.term_rows = previous.term_rows;
        next.term_cols = previous.term_cols;
        next.cell_px_w = previous.cell_px_w;
        next.cell_px_h = previous.cell_px_h;
        next.refresh_requested = true;
        next.recordUserActivity();
        next.sendPresence(true);
        if (next.terminal_focused) _ = next.unread_completions.remove(next.rootSessionId(next.view.sid));
        ws.ticker.store(next, .release);
        return next;
    }
};

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    self_exe: []const u8,
    sid_arg: ?[]const u8,
    session_file_path: ?[]const u8,
    allow_create: bool,
    reboot_out: ?*RebootPlan,
) !u8 {
    var loaded_config = try config.load(gpa, io, environ);
    defer loaded_config.deinit();
    var loop: vaxis.Loop(Event) = undefined;
    var ws = Workspace{ .gpa = gpa, .io = io, .env = environ, .cfg = loaded_config.value, .exe = self_exe };
    defer ws.deinit();
    try ws.hosts.ensureUnusedCapacity(gpa, 1);
    const initial_host = environ.get(attach.remote_env);
    const first = try Host.create(&ws, if (initial_host) |remote| (if (std.mem.eql(u8, remote, "local")) "ssh:local" else remote) else "local");
    ws.hosts.appendAssumeCapacity(first);
    first.prepare(sid_arg, session_file_path, allow_create) catch |err| switch (err) {
        error.InvalidSession => return 2,
        error.StartupFailed => return 1,
        else => {
            std.log.err("cannot reach daemon: {t}", .{err});
            return 1;
        },
    };
    var app = &first.app;
    ws.ticker.store(app, .release);
    var daemon_disconnect_reason: ?[]const u8 = null;
    {
        // -- vaxis init --
        var tty_buf: [4096]u8 = undefined;
        var tty = try vaxis.Tty.init(io, &tty_buf);
        defer tty.deinit();
        const writer = tty.writer();

        var vx = try vaxis.init(io, gpa, environ, .{
            // Doubles as the bracketed-paste allocator: Loop passes it when
            // parsing paste bodies into .paste events.
            .system_clipboard_allocator = gpa,
            // Key releases (voice push-to-talk) on kitty-protocol terminals.
            .kitty_keyboard_flags = .{ .report_events = true },
        });
        defer vx.deinit(gpa, tty.writer());

        loop = .init(io, &tty, &vx);
        app.loop = &loop;
        try loop.installResizeHandler();
        try loop.start();
        defer {
            loop.stop();
            for (ws.hosts.items) |h| {
                if (h.reconnect_thread) |t| {
                    h.reconnect_job.stop();
                    t.join();
                    h.reconnect_thread = null;
                }
            }
            while (loop.tryEvent() catch null) |ev| switch (ev) {
                .reconnected => |result| if (result.conn) |c| c.deinit(),
                .paste => |t| gpa.free(@constCast(t)),
                else => {},
            };
        }
        ws.loop = &loop;

        try vx.enterAltScreen(writer);
        log_gate.tui_active.store(true, .release);
        defer log_gate.tui_active.store(false, .release);
        defer {
            vx.setTitle(writer, "") catch {};
            terminal_osc.writeProgress(writer, .hidden, 0) catch {};
            if (app.terminal_restore_cwd.items.len > 0)
                terminal_osc.writeWorkingDirectory(
                    writer,
                    if (app.environ) |env_map| env_map.get("HOSTNAME") orelse "localhost" else "localhost",
                    app.terminal_restore_cwd.items,
                ) catch {};
            writer.flush() catch {};
        }
        try writer.flush();
        try vx.queryTerminal(tty.writer(), .fromSeconds(1));
        var color_index: u8 = 0;
        while (color_index < 16) : (color_index += 1)
            try vx.queryColor(writer, .{ .index = color_index });
        try vx.queryColor(writer, .fg);
        try vx.queryColor(writer, .bg);
        app.voice_rt.kitty_release = vx.caps.kitty_keyboard;
        app.kitty_graphics = vx.caps.kitty_graphics;
        // Pixel effects place their own images (one a=T per frame); vaxis must
        // not delete and re-place them on every redraw, so it is told there
        // are no graphics at all.
        vx.caps.kitty_graphics = false;
        if (app.environ) |env| {
            if (env.get("MARLIN_WIRE_BUDGET")) |value| {
                if (std.fmt.parseUnsigned(usize, value, 10)) |budget| effects.setWireBudget(budget) else |_| {}
            }
        }
        try vx.setBracketedPaste(writer, true);
        // Mouse: wheel scrolls the session view; native cell-precise selection
        // copies through OSC52. Shift+drag remains the terminal's escape hatch.
        try vx.setMouseMode(writer, true);
        try writer.flush();

        // Initial size: not all paths deliver a winsize event up-front (and a
        // PTY may report late); fetch it directly so the first frame renders.
        {
            var win_size = tty.getWinsize() catch vaxis.Winsize{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
            if (win_size.rows == 0 or win_size.cols == 0) win_size = .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
            app.term_cols = win_size.cols;
            app.term_rows = win_size.rows;
            app.recordCellPixels(win_size);
            try vx.resize(gpa, tty.writer(), win_size);
        }

        try first.begin(&loop);
        workspace_file.resumeLayout(app);
        const animation_thread = try std.Thread.spawn(.{}, animationThread, .{ &ws, &loop });
        defer {
            ws.ticker.store(null, .release);
            loop.stop();
            animation_thread.join();
        }

        // First frame before any event arrives.
        {
            var frame_arena = std.heap.ArenaAllocator.init(gpa);
            defer frame_arena.deinit();
            app.pumpPixelEffect(&vx, writer);
            try updateTerminalTitle(app, &vx, writer);
            try updateTerminalWorkingDirectory(app, writer);
            try updateTerminalProgress(app, writer);
            try flushTerminalNotification(app, writer, frame_arena.allocator());
            try draw(app, &vx, frame_arena.allocator());
            try vx.render(writer);
            if (app.bell_pending) {
                app.bell_pending = false;
                try writer.writeAll("\x07");
            }
            try writer.flush();
            first.rememberFocus();
        }

        // -- main event loop --
        while (!app.should_quit) {
            const event = try loop.nextEvent();
            app.composer_edited = false;
            var edit_rows = if (event == .key_press and app.paste_collect == null and ws.connecting.items.len == 0 and !ws.panes.active())
                drawing.editRows(app, &vx)
            else
                0;
            const current = app.host.?;
            try dispatchEvent(app, &vx, &tty, gpa, event, &current.verdicts);
            while (app.paste_collect != null) {
                const queued = (try loop.tryEvent()) orelse break;
                try dispatchEvent(app, &vx, &tty, gpa, queued, &current.verdicts);
            }
            ws.ready(app);
            // A wakeup is shared. Each host drains only its own queue and
            // applies transport changes to its own pinned App.
            for (ws.hosts.items) |h| {
                if (h.lines.woken.load(.acquire) and ws.focus == null) {
                    edit_rows = 0;
                    try pumpDaemonLines(&h.app, app, &vx, &tty, gpa, &loop, &h.lines, &h.verdicts);
                }
                h.processTransport() catch |err| {
                    if (ws.hosts.items.len == 1) {
                        daemon_disconnect_reason = @errorName(err);
                        app.should_quit = true;
                    } else app.setNotice("{s} offline · /host {s} to retry", .{ h.name(), h.name() });
                };
            }
            ws.saved.finish(app);
            if (ws.focus != null) {
                edit_rows = 0;
                app = ws.activate(app);
                try loop.postEvent(.daemon_ready);
            }

            pane_ui.reconcile(app);
            if (app.refresh_requested) {
                app.refresh_requested = false;
                vx.queueRefresh();
            }

            var frame_arena = std.heap.ArenaAllocator.init(gpa);
            defer frame_arena.deinit();

            // Completed mouse selection → OSC52 copy (before draw so the
            // notice shows this frame; selection stays highlighted).
            if (app.view.copy_pending) {
                app.view.copy_pending = false;
                if (app.selection()) |selection| {
                    const farena = frame_arena.allocator();
                    const sel_lines = try layoutView(farena, app, @intCast(app.term_cols));
                    const text = blk: {
                        if (selection.lo.line >= sel_lines.len()) break :blk "";
                        const last = @min(selection.hi.line, sel_lines.len() - 1);
                        const slice = try sel_lines.copyRange(farena, selection.lo.line, last + 1);
                        var adjusted = selection;
                        adjusted.lo.line = 0;
                        adjusted.hi.line = last - selection.lo.line;
                        break :blk try selectedText(farena, vx.window(), slice, adjusted);
                    };
                    if (text.len > 0) {
                        app.yank_register.clearRetainingCapacity();
                        app.yank_register.appendSlice(app.gpa, text) catch {};
                        var copied = true;
                        vx.copyToSystemClipboard(writer, text, farena) catch {
                            copied = false;
                        };
                        if (copied)
                            app.setNotice("copied selection", .{})
                        else
                            app.setNotice("clipboard copy failed", .{});
                    }
                }
                if (app.view.sel_clear_after_copy) {
                    app.view.sel_clear_after_copy = false;
                    app.view.sel_anchor = null;
                }
            }

            if (app.reply_copy_pending) {
                app.reply_copy_pending = false;
                const farena = frame_arena.allocator();
                const text = try app.lastReplyText(farena, vx.window(), @intCast(app.term_cols));
                if (text.len == 0) {
                    app.setNotice("no reply to copy", .{});
                } else if (vx.copyToSystemClipboard(writer, text, farena)) |_| {
                    app.yank_register.clearRetainingCapacity();
                    app.yank_register.appendSlice(app.gpa, text) catch {};
                    app.setNotice("copied last reply · {Bi:.1}", .{@as(u64, text.len)});
                } else |_| {
                    app.setNotice("clipboard copy failed", .{});
                }
            }

            // The clipboard belongs to this terminal, even when the command
            // that requested it has finished on a background host.
            for (ws.hosts.items) |h| {
                const owner = &h.app;
                try owner.flushFileCopy(&vx, writer, frame_arena.allocator());
                if (owner.clipboard_pending.items.len == 0) continue;
                var copied = true;
                vx.copyToSystemClipboard(
                    writer,
                    owner.clipboard_pending.items,
                    frame_arena.allocator(),
                ) catch {
                    copied = false;
                };
                const staged_bytes: u64 = owner.clipboard_pending.items.len;
                owner.clipboard_pending.clearRetainingCapacity();
                if (!copied) {
                    app.setNotice("clipboard copy failed", .{});
                } else if (owner.clipboard_desc.items.len > 0) {
                    app.setNotice("copied {s} output · {Bi:.1}", .{ owner.clipboard_desc.items, staged_bytes });
                } else {
                    app.setNotice("copied last tool output", .{});
                }
                owner.clipboard_desc.clearRetainingCapacity();
            }

            app.pumpPixelEffect(&vx, writer);
            try updateTerminalTitle(app, &vx, writer);
            try updateTerminalWorkingDirectory(app, writer);
            try updateTerminalProgress(app, writer);
            try flushTerminalNotification(app, writer, frame_arena.allocator());
            if (ws.panes.active() or !app.composer_edited or !try drawing.renderEdit(app, &vx, writer, edit_rows)) {
                try draw(app, &vx, frame_arena.allocator());
                try vx.render(writer);
                screenshot.takePending(app, &vx.screen);
                if (app.kitty_graphics) shell_tab.showImages(app, writer, frame_arena.allocator()) catch {};
                if (app.kitty_graphics) app.showTranscriptImages(writer, frame_arena.allocator()) catch {};
                app.pane_images = null;
            }
            if (app.bell_pending) {
                app.bell_pending = false;
                try writer.writeAll("\x07");
            }
            try writer.flush();
            app.host.?.rememberFocus();
        }

        for (ws.hosts.items) |h| if (!h.app.reconnecting) h.app.syncAllDrafts();
        if (app.reboot_request.requested) {
            if (app.host.?.env.get(attach.remote_env)) |host| try environ.put(attach.remote_env, host) else _ = environ.swapRemove(attach.remote_env);
        }
    }
    workspace_file.saveLayout(app);
    ws.saved.save(app) catch |err| try eprint(io, "marlin: workspace not saved ({t})\n", .{err});
    if (reboot_out) |ro| {
        ro.* = .{ .request = app.reboot_request, .sid = app.view.sid };
    }
    if (daemon_disconnect_reason) |reason| {
        try eprint(
            io,
            "marlin: daemon connection lost ({s}); session is durable — reattach to continue\n",
            .{reason},
        );
        return 1;
    }
    if (app.stop_daemon) {
        const stop_conn = attach.connect(gpa, io, &app.host.?.env, self_exe) catch return 1;
        defer stop_conn.deinit();
        attach.requestStop(stop_conn, .{ .shutdown = .{} }, 30_000) catch |err| {
            try eprint(io, "marlin: daemon shutdown not confirmed ({t}); it may still be stopping\n", .{err});
            return 1;
        };
        try eprint(io, "marlin: daemon stopped\n", .{});
    }
    return 0;
}

fn eprint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var writer: Io.File.Writer = .initStreaming(.stderr(), io, &buf);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

pub fn onOff(enabled: bool) []const u8 {
    return if (enabled) "on" else "off";
}

pub const tabMouseAction = keys.tabMouseAction;

pub const handleMouse = keys.handleMouse;

const containsIgnoreCase = search_mod.containsIgnoreCase;

const fuzzyHistoryScore = search_mod.fuzzyHistoryScore;

pub fn popLastCodepoint(bytes: *std.ArrayList(u8)) void {
    if (bytes.items.len == 0) return;
    var new_len = bytes.items.len - 1;
    while (new_len > 0 and bytes.items[new_len] & 0xc0 == 0x80) new_len -= 1;
    bytes.shrinkRetainingCapacity(new_len);
}

pub const isEnterKey = keys.isEnterKey;

pub const isNewlineKey = keys.isNewlineKey;

pub const EditCommand = keys.EditCommand;

pub const editCommand = keys.editCommand;

pub const isCommandInput = commands.isCommandInput;

pub const isPreviousInputRowKey = keys.isPreviousInputRowKey;

pub const isNextInputRowKey = keys.isNextInputRowKey;

pub const isNewSessionKey = keys.isNewSessionKey;

pub const isArchiveCurrentKey = keys.isArchiveCurrentKey;

pub const isArchivePickerKey = keys.isArchivePickerKey;

const applyEditCommand = keys.applyEditCommand;

pub const isPlanToggleKey = keys.isPlanToggleKey;

pub const PlanProposalAction = keys.PlanProposalAction;

const voice_engine_items = voice_ui.voice_engine_items;
const voice_mode_items = voice_ui.voice_mode_items;
const isVoiceKey = keys.isVoiceKey;
const VoiceRt = voice_ui.VoiceRt;

pub const planProposalAction = keys.planProposalAction;

pub const optionTabNavigationDirection = keys.optionTabNavigationDirection;
pub const optionArrowSwitchesTabs = keys.optionArrowSwitchesTabs;

pub const tabNavigationDirection = keys.tabNavigationDirection;

fn pendingMediaLabel(gpa: std.mem.Allocator, attachments: []const media.Pending) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (attachments, 0..) |attachment, i| {
        if (i > 0) try out.append(gpa, '\n');
        const byte_len = std.base64.standard.Decoder.calcSizeForSlice(attachment.data_base64) catch 0;
        try out.print(gpa, "▣ {s} · {s} · {Bi:.1}", .{ attachment.name, attachment.mime, byte_len });
    }
    return out.toOwnedSlice(gpa);
}

fn mediaErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.NoImageOnClipboard => "clipboard contains no image",
        error.ClipboardImageUnsupported => "clipboard image capture is unavailable on this platform; use /attach",
        error.ClipboardReadFailed => "could not read the system clipboard",
        error.ImageTooLarge, error.StreamTooLong => "image exceeds the 10 MiB limit",
        error.UnsupportedImage => "supported formats are PNG, JPEG, GIF, and WebP",
        error.FileNotFound => "file not found",
        error.AccessDenied => "file is not readable",
        error.EmptyPath => "usage: /attach <image-path>",
        else => @errorName(err),
    };
}

const validSetupProviderName = setup_mod.validSetupProviderName;

pub const handleKey = keys.handleKey;

/// The Web tab's text: three pinned rows (state, address + pairing code,
/// keys), then paired devices, then the companion log.
pub fn writeWebStatus(out: *std.ArrayList(u8), gpa: std.mem.Allocator, status: proto.WebStatus, now_ms: i64) !void {
    try out.print(gpa, "Web companion · {s}\n{s}", .{ status.state, status.url });
    if (status.pair_code.len == 6 and status.pair_expires_ms > now_ms) {
        const left_s = @divTrunc(status.pair_expires_ms - now_ms + 999, 1000);
        try out.print(gpa, " · pairing code {s} {s} · ", .{ status.pair_code[0..3], status.pair_code[3..] });
        if (left_s >= 60) try out.print(gpa, "{d}m left", .{@divTrunc(left_s + 59, 60)}) else try out.print(gpa, "{d}s left", .{left_s});
    }
    try out.appendSlice(gpa, "\nEsc: return · ↑↓: scroll · r: refresh · p: pair a phone · Ctrl/Cmd-click: open link\n\n");
    if (!status.enabled) try out.appendSlice(gpa, "Run /web enable to turn it on (saves [web] enabled = true to config.toml).\n");
    if (status.devices.len > 0) {
        try out.appendSlice(gpa, "Paired:");
        for (status.devices) |device| {
            const day = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(@divTrunc(device.paired_ms, 1000), 0)) };
            const year_day = day.getEpochDay().calculateYearDay();
            const month_day = year_day.calculateMonthDay();
            try out.print(gpa, " #{d} {s} {d}-{d:0>2}-{d:0>2} ·", .{ device.id, device.name, year_day.year, month_day.month.numeric(), month_day.day_index + 1 });
        }
        try out.appendSlice(gpa, " /web unpair <n> removes one\n\n");
    }
    for (status.logs) |entry| try out.print(gpa, "{s}\n", .{entry});
}
