//! Owned client state for a session view. App routes events and focus;
//! this module owns buffers and their lifetime. Layout and selection belong
//! to a view, so future panes must not share this value by pointer.

const std = @import("std");
const proto = @import("../core/proto.zig");
const block = @import("../core/block.zig");
const Editor = @import("editor.zig");
const media = @import("media.zig");
const layout = @import("layout.zig");
const ShellState = @import("shell_state.zig").ShellState;
const RenderBlock = layout.RenderBlock;
const LayoutCache = layout.LayoutCache;
const TailLayoutCache = layout.TailLayoutCache;
const StreamLayoutCache = layout.StreamLayoutCache;
const render = @import("render.zig");
const SelectionPoint = render.SelectionPoint;

pub const PendingApproval = struct {
    id_buf: [32]u8 = undefined,
    id_len: usize = 0,
    tool_buf: [64]u8 = undefined,
    tool_len: usize = 0,
    arg_buf: [1024]u8 = undefined,
    arg_len: usize = 0,
    reason_buf: [1024]u8 = undefined,
    reason_len: usize = 0,

    pub fn id(self: *const PendingApproval) []const u8 {
        return self.id_buf[0..self.id_len];
    }
    pub fn tool(self: *const PendingApproval) []const u8 {
        return self.tool_buf[0..self.tool_len];
    }
    pub fn view(self: *const PendingApproval) layout.ApprovalView {
        return .{ .tool = self.tool(), .arg = self.arg_buf[0..self.arg_len], .reason = self.reason_buf[0..self.reason_len] };
    }

    // Decode before clipping. Guest metadata alone can exceed the preview budget.
    pub fn setPreview(self: *PendingApproval, arena: std.mem.Allocator, json: []const u8, cwd: []const u8) void {
        // MCP arguments are tool-defined. Show the actual request even when
        // none of its keys match the standard shell or file previews.
        if (std.mem.startsWith(u8, self.tool(), "MCP ")) {
            self.arg_len = if (std.mem.eql(u8, json, "{}")) 0 else copyPreview(&self.arg_buf, json);
            self.reason_len = 0;
            return;
        }
        const Fields = struct {
            reason: ?[]const u8 = null,
            description: ?[]const u8 = null,
            command: ?[]const u8 = null,
            input: ?struct { toolSummary: ?[]const u8 = null } = null,
        };
        const fields = std.json.parseFromSliceLeaky(Fields, arena, json, .{ .ignore_unknown_fields = true }) catch Fields{};
        const bash = std.ascii.eqlIgnoreCase(self.tool(), "bash");
        const arg = if (bash and fields.command != null)
            render.shellDisplayCommand(fields.command.?)
        else
            (layout.toolDisplayArgDecoded(arena, self.tool(), json, cwd) catch null) orelse "";
        self.arg_len = copyPreview(&self.arg_buf, arg);
        var reason = std.mem.trim(u8, fields.reason orelse "", " \t\r\n");
        if (reason.len == 0 and bash) reason = std.mem.trim(u8, fields.description orelse "", " \t\r\n");
        if (reason.len == 0) {
            if (fields.input) |input| reason = std.mem.trim(u8, input.toolSummary orelse "", " \t\r\n");
        }
        self.reason_len = if (std.mem.eql(u8, reason, arg)) 0 else copyPreview(&self.reason_buf, reason);
    }

    fn copyPreview(buf: []u8, text: []const u8) usize {
        const suffix: []const u8 = if (text.len > buf.len) "…" else "";
        const end = render.utf8Floor(text, buf.len - suffix.len);
        @memcpy(buf[0..end], text[0..end]);
        @memcpy(buf[end..][0..suffix.len], suffix);
        return end + suffix.len;
    }
};

/// A parked ask_user question: fixed buffers like PendingApproval, so view
/// switches copy it by value with no ownership to manage. Sized to the
/// daemon's caps (question 4096, option 1024 bytes) so nothing is clipped:
/// the ANSWER sent back is the picked option's text, which the daemon relays
/// verbatim to the model — a clipped option would hand it a truncated answer.
pub const PendingQuestion = struct {
    id_buf: [32]u8 = undefined,
    id_len: usize = 0,
    question_buf: [4096]u8 = undefined,
    question_len: usize = 0,
    options_buf: [9][1024]u8 = undefined,
    option_lens: [9]usize = @splat(0),
    options_count: usize = 0,

    pub fn id(self: *const PendingQuestion) []const u8 {
        return self.id_buf[0..self.id_len];
    }
    pub fn question(self: *const PendingQuestion) []const u8 {
        return self.question_buf[0..self.question_len];
    }
    pub fn option(self: *const PendingQuestion, i: usize) []const u8 {
        return self.options_buf[i][0..self.option_lens[i]];
    }
};

pub const PlanItemOwned = struct {
    step: []u8,
    status: block.PlanStatus,
    started_at_ms: i64 = 0,
    duration_ms: u64 = 0,
};

/// A queued mid-turn steering input shown inline until it reaches the top.
pub const QueuedEntry = layout.QueuedEntry;

pub fn hasUnfinishedPlan(items: anytype) bool {
    for (items) |item| if (item.status != .completed) return true;
    return false;
}

pub fn deinitPlan(gpa: std.mem.Allocator, items: *std.ArrayList(PlanItemOwned)) void {
    for (items.items) |item| gpa.free(item.step);
    items.deinit(gpa);
    items.* = .empty;
}

/// Everything the client knows about one session: its transcript, composer
/// draft, viewport, selection, approval, turn timers, and layout caches. The
/// App owns exactly one focused view today; a pane layout would own several.
/// Anything that is per-session belongs here, never on App, so that a switch
/// moves one value and a new field cannot leak across sessions by omission.
pub const SessionView = struct {
    profile_ticket: ?[32]u8 = null,
    sid: u64,
    pane_live: bool = false,
    editor: Editor,
    /// Images staged for this session's draft. They belong to the draft, not
    /// the client: switching tabs must not carry them into another session.
    attachments: std.ArrayList(media.Pending) = .empty,
    /// Next 1-based placeholder id for newly staged images in this draft.
    next_attachment_id: usize = 1,
    /// The draft text the daemon holds for this session, as last sent or
    /// received, so a sync sends only a change (App.syncDraft).
    draft_synced: std.ArrayList(u8) = .empty,
    /// Suppress a delayed subscription echo even after syncing a deletion.
    /// Keep no copy of the deleted text. A different draft replaces it.
    cleared_draft_hash: ?u64 = null,
    blocks: std.ArrayList(RenderBlock) = .empty,
    /// The opening message can precede the loaded window. Keep it out of
    /// scrollback so pagination, selection and copy retain their coordinates.
    outside_prompt: ?RenderBlock = null,
    prompt_layout: LayoutCache = .{},
    /// Live queued inputs, separate from the durable transcript until delivered.
    queued: std.ArrayList(QueuedEntry) = .empty,
    delta: std.ArrayList(u8) = .empty,
    reasoning_delta: std.ArrayList(u8) = .empty,
    /// Latest unfinished durable plan revision while it is pinned above the
    /// composer. Its terminal completed revision lives only in transcript.
    plan: std.ArrayList(PlanItemOwned) = .empty,
    state: proto.SessionState = .idle,
    pause: proto.PauseState = .none,
    login_required: bool = false,
    recap: @import("recap.zig").State = .{},
    model: std.ArrayList(u8) = .empty,
    effort: proto.ReasoningEffort = .auto,
    /// Session working directory from daemon metadata, not necessarily the
    /// attach process's current directory.
    cwd: std.ArrayList(u8) = .empty,
    skills: []const proto.SkillInfo = &.{},
    skills_cwd: []const u8 = "",
    skills_arena: ?std.heap.ArenaAllocator = null,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    context_used: u64 = 0,
    context_limit: u64 = 0,
    usage_credits: bool = false,
    /// The guest server process serving this session (`muse serve`); 0 when none.
    guest_pid: u32 = 0,
    guest_activity: []const proto.GuestActivity = &.{},
    guest_activity_arena: ?std.heap.ArenaAllocator = null,
    /// Persistent daemon-owned collaboration mode for the session.
    plan_mode: bool = false,
    /// An idle final answer from a Plan-mode turn can be implemented or
    /// revised without retyping the proposal.
    plan_proposal_ready: bool = false,
    /// /permissions full is active for this session (client-side mirror of
    /// the daemon's durable per-session approval mode).
    permissions_full: bool = false,
    /// A session-scoped reply has seeded the editor independently of the
    /// transcript window. Forward replay adds subsequent prompts in order.
    prompt_history_loaded: bool = false,
    /// Highest durable block incorporated for the session.
    last_seq: u64 = 0,
    /// Initial attach is a bounded tail. `history_complete=false` means a
    /// trip to the loaded top should request another bounded older page.
    oldest_seq: u64 = 0,
    history_complete: bool = true,
    history_loading: bool = false,
    /// Zero identifies the initial tail replay; non-zero is the exclusive
    /// upper bound of an older page currently being buffered.
    history_before_seq: u64 = 0,
    /// Inclusive start of a newer page currently being buffered. Non-zero
    /// means the visible window is behind the durable tail.
    history_after_seq: u64 = 0,
    /// A tail reload replaces an old scrollback window atomically.
    history_tail_reload: bool = false,
    /// A reopened cached view is reading what it missed in the background
    /// from last_seq on. If that is more than one page, the newest window
    /// is reloaded instead of paging through the gap.
    history_catch_up: bool = false,
    /// The loaded window has durable blocks below it.
    history_has_newer: bool = false,
    /// Reposition this durable block after a sliding-window page swap.
    history_target_seq: u64 = 0,
    history_backfill: std.ArrayList(RenderBlock) = .empty,
    history_page_failed: bool = false,
    /// 0 = pinned to bottom; N = scrolled up N lines.
    scroll_up: usize = 0,
    /// Together with last_view_h, preserves the reading position when live
    /// output grows/shrinks or the composer/plan changes viewport height.
    last_total_lines: usize = 0,
    /// View geometry of the last frame. Once a running turn's prompt reaches
    /// the top, the viewport may become non-contiguous to keep it there.
    last_first_visible: usize = 0,
    last_view_h: usize = 0,
    last_pinned_start: usize = 0,
    last_pinned_rows: usize = 0,
    last_body_first: usize = 0,
    last_body_rows: usize = 0,
    pending: ?PendingApproval = null,
    /// A parked ask_user question (rendered as a numbered picker card).
    question: ?PendingQuestion = null,
    /// Character-precise mouse selection over the session view. Lines are
    /// absolute layout indices; columns are terminal cells within the line.
    sel_anchor: ?SelectionPoint = null,
    sel_head: SelectionPoint = .{ .line = 0, .col = 0 },
    sel_dragging: bool = false,
    /// Set when a selection was completed (mouse released): next frame
    /// copies the selected cells via OSC52 and clears the flag.
    copy_pending: bool = false,
    /// Keyboard yanks clear the selection highlight once copied (vim visual-
    /// mode y); mouse selections keep theirs.
    sel_clear_after_copy: bool = false,
    /// Successful non-diff tool runs are rolled up by default. Errors and
    /// diffs remain visible even when the rest of the transcript is hidden.
    show_tool_transcript: bool = false,
    spinner_frame: usize = 0,
    /// Wall-clock ms when the session's current turn entered .running;
    /// drives the elapsed counter on the Working line.
    turn_started_ms: i64 = 0,
    turn_phase: proto.TurnPhase = .idle,
    phase_started_ms: i64 = 0,
    /// Wall ms when the tool call now executing began (0 = none). Stamped
    /// as call/result blocks stream in; drives the per-call timer on the
    /// Working line.
    call_started_ms: i64 = 0,
    /// Provider stream telemetry (ephemeral, ~1/s while receiving):
    /// cumulative bytes this round, ms since the last visible delta, and
    /// when the last report arrived (0 = none; stale reports are hidden).
    stream_bytes: u64 = 0,
    stream_quiet_ms: u64 = 0,
    stream_status_at_ms: i64 = 0,
    /// Baked layout of completed turns; see LayoutCache.
    layout_cache: LayoutCache = .{},
    /// Baked durable portion of the active turn; see TailLayoutCache.
    tail_layout_cache: TailLayoutCache = .{},
    /// Incremental provisional assistant text; finalized blocks use the full
    /// Markdown layout caches above.
    stream_layout_cache: StreamLayoutCache = .{},
    /// How much of the live stream is revealed (paced like Codex).
    stream_pacer: layout.StreamPacer = .{},
    /// Bumped whenever existing blocks mutate in place or the block list is
    /// replaced (session switch) — invalidates layout_cache.
    layout_epoch: u64 = 0,
    /// MRU tick while the view sits in App.saved_views; unused when focused.
    /// Inactive views are a cache, not durable state: an evicted session
    /// replays from seq 1 when reopened.
    last_used: u64 = 0,
    /// Set while this session is a shell (`!!`): its transcript area shows
    /// the terminal and input goes to it.
    shell: ?*ShellState = null,

    pub fn setCwd(self: *SessionView, gpa: std.mem.Allocator, cwd: []const u8) void {
        if (std.mem.eql(u8, self.cwd.items, cwd)) return;
        self.cwd.ensureTotalCapacity(gpa, cwd.len) catch return;
        self.cwd.clearRetainingCapacity();
        self.cwd.appendSliceAssumeCapacity(cwd);
        // Cached links and shortened tool paths depend on the session cwd.
        self.layout_epoch +%= 1;
        self.stream_layout_cache.reset(gpa);
    }

    pub fn deinit(self: *SessionView, gpa: std.mem.Allocator) void {
        if (self.shell) |shell| shell.destroy();
        self.shell = null;
        self.editor.deinit();
        self.draft_synced.deinit(gpa);
        for (self.attachments.items) |*attachment| attachment.deinit(gpa);
        self.attachments.deinit(gpa);
        for (self.blocks.items) |*rb| rb.deinit(gpa);
        self.blocks.deinit(gpa);
        self.setOutsidePrompt(gpa, null);
        for (self.queued.items) |*item| item.deinit(gpa);
        self.queued.deinit(gpa);
        for (self.history_backfill.items) |*rb| rb.deinit(gpa);
        self.history_backfill.deinit(gpa);
        self.delta.deinit(gpa);
        self.reasoning_delta.deinit(gpa);
        deinitPlan(gpa, &self.plan);
        self.recap.text.deinit(gpa);
        self.model.deinit(gpa);
        self.cwd.deinit(gpa);
        if (self.skills_arena) |*arena| arena.deinit();
        if (self.guest_activity_arena) |*arena| arena.deinit();
        self.layout_cache.reset(gpa);
        self.tail_layout_cache.reset(gpa);
        self.stream_layout_cache.reset(gpa);
    }

    pub fn latestTurn(self: *const SessionView) ?u64 {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.blocks.items[i].seq != 0) return self.blocks.items[i].turn_id;
        }
        return null;
    }

    pub fn setOutsidePrompt(self: *SessionView, gpa: std.mem.Allocator, owned: ?RenderBlock) void {
        self.prompt_layout.reset(gpa);
        if (self.outside_prompt) |*old| old.deinit(gpa);
        self.outside_prompt = owned;
    }

    pub fn outsidePromptLines(self: *SessionView, gpa: std.mem.Allocator, width: usize) ![]const render.Line {
        const prompt = self.outside_prompt orelse return &.{};
        if (self.history_has_newer or (self.state != .running and self.state != .awaiting_approval) or
            prompt.kind != .user_msg or prompt.from_agent or prompt.seq >= self.oldest_seq) return &.{};
        if (self.latestTurn() != prompt.turn_id) return &.{};

        const cache = &self.prompt_layout;
        if (cache.width != width) {
            cache.reset(gpa);
            const arena = try cache.allocator(gpa);
            try layout.wrapPromptCard(arena, &cache.lines, prompt.text, width);
            try render.resolveLineLinks(arena, cache.lines.items);
            for (cache.lines.items) |*line| line.timestamp_ms = prompt.timestamp_ms;
            cache.width = width;
        }
        return cache.lines.items;
    }

    /// Drop queued entries that are not awaiting a local `.ok`/`.err` reply.
    /// Used when returning to a cached tab (before `.sub` sends fresh truth)
    /// and when an unpaused session becomes idle.
    pub fn clearConfirmedQueued(self: *SessionView, gpa: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < self.queued.items.len) {
            if (self.queued.items[i].request_id != 0) {
                i += 1;
                continue;
            }
            self.queued.items[i].deinit(gpa);
            _ = self.queued.orderedRemove(i);
        }
    }

    pub fn replaceSkills(self: *SessionView, gpa: std.mem.Allocator, cwd: []const u8, skills: []const proto.SkillInfo) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_cwd = try a.dupe(u8, cwd);
        const owned = try a.alloc(proto.SkillInfo, skills.len);
        for (skills, owned) |skill, *item| {
            item.* = .{ .name = try a.dupe(u8, skill.name), .description = try a.dupe(u8, skill.description) };
        }
        if (self.skills_arena) |*old| old.deinit();
        self.skills_arena = arena;
        self.skills_cwd = owned_cwd;
        self.skills = owned;
    }

    pub fn replaceGuestActivity(self: *SessionView, gpa: std.mem.Allocator, items: []const proto.GuestActivity) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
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
        if (self.guest_activity_arena) |*old| old.deinit();
        self.guest_activity_arena = arena;
        self.guest_activity = owned;
    }

    pub fn appendRecap(self: *SessionView, gpa: std.mem.Allocator, seq: u64, text: []const u8, generated: bool) !void {
        if (text.len == 0 or self.recap.shown_seq == seq) return;
        const limits = @import("../core/recap.zig");
        self.recap.text.clearRetainingCapacity();
        try self.recap.text.appendSlice(gpa, limits.clipped(text, limits.max_text_bytes));
        self.recap.generated = generated;
        self.recap.shown_seq = seq;
        try self.insertRecap(gpa, self.blocks.items.len);
    }

    /// Put the shown recap back after a window reload replaced the blocks:
    /// right after the block it summarized, when that block is in the
    /// window and the recap is not already there.
    pub fn restoreRecap(self: *SessionView, gpa: std.mem.Allocator) !void {
        if (self.recap.shown_seq == 0 or self.recap.text.items.len == 0) return;
        for (self.blocks.items) |rb| if (isRecapBlock(rb)) return;
        const anchor = for (self.blocks.items, 0..) |rb, i| {
            if (rb.seq == self.recap.shown_seq) break i;
        } else return;
        try self.insertRecap(gpa, anchor + 1);
    }

    fn insertRecap(self: *SessionView, gpa: std.mem.Allocator, at: usize) !void {
        const owned_text = try gpa.dupe(u8, self.recap.text.items);
        errdefer gpa.free(owned_text);
        const label = try gpa.dupe(u8, if (self.recap.generated) "Recap" else "Last exchange");
        errdefer gpa.free(label);
        try self.blocks.insert(gpa, at, .{
            .kind = .system_note,
            .text = owned_text,
            .label = label,
            .turn_id = if (at > 0) self.blocks.items[at - 1].turn_id else 0,
        });
    }

    fn isRecapBlock(rb: RenderBlock) bool {
        return rb.kind == .system_note and rb.seq == 0 and
            (std.mem.eql(u8, rb.label, "Recap") or std.mem.eql(u8, rb.label, "Last exchange"));
    }

    /// Drop provisional streaming text once a turn settles so an idle view,
    /// focused or cached, holds only its durable transcript.
    pub fn releaseStreamingBuffers(self: *SessionView, gpa: std.mem.Allocator) void {
        self.delta.deinit(gpa);
        self.delta = .empty;
        self.reasoning_delta.deinit(gpa);
        self.reasoning_delta = .empty;
        self.stream_layout_cache.reset(gpa);
    }
};
