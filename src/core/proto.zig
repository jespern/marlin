//! Wire protocol between clients and the daemon.
//!
//! Transport: NDJSON over a unix socket. One JSON object per line, encoded
//! as std.json's native tagged-union form: {"<type>":{...payload...}}.
//! See docs/PROTOCOL.md.
//!
//! Disciplines:
//!   - Deltas are ephemeral; blocks are truth. Clients render deltas for
//!     liveness, then replace them with the finalized block.
//!   - sub.from_seq: 0 = live-only (no replay); N >= 1 replays stored blocks
//!     with seq >= N. Bounded pages go live only at the durable frontier.
//!   - Unknown fields are ignored on read; unknown message types are an err.

const std = @import("std");
const cost = @import("cost.zig");
const block = @import("block.zig");
const guest = @import("guest.zig");
pub const ReasoningEffort = @import("effort.zig").Effort;
pub const GuestBackend = guest.Backend;

pub const proto_version: u32 = 6;
/// Maximum complete NDJSON record, including its trailing newline. Large
/// blob replies can JSON-escape to several times their raw size, so this is
/// deliberately larger than any supported tool capture while still bounding
/// memory per connection.
pub const max_line_bytes: usize = 32 * 1024 * 1024;

pub const PauseState = enum { none, pausing, paused };

/// Last reported account usage for a guest on this daemon. Null means unreported.
pub const QuotaWindow = struct {
    minutes: ?u32 = null,
    used_percent: u8,
    resets_at: ?i64 = null,
};

pub const GuestQuota = struct {
    backend: GuestBackend,
    measured_at: i64 = 0,
    windows: [2]?QuotaWindow = .{ null, null },
};

pub const QuotaCache = std.EnumArray(GuestBackend, ?GuestQuota);

pub const SessionState = enum { idle, running, awaiting_approval, err, done };

/// Coarse, lock-free turn phase used for cancellation diagnostics. This is
/// deliberately operational rather than provider-specific: clients can say
/// what is being cancelled without coupling themselves to loop internals.
/// `background`: a guest finished replying but stays alive waiting on its own
/// background jobs (Claude Code run_in_background); nothing is being asked
/// of the model until one completes.
pub const TurnPhase = enum { idle, starting, context, provider, approval, tool, child, compaction, finishing, background };

/// An input waiting in a session's queue; `id` names it to `unqueue`.
/// `sent`: the agent has taken it but not yet read it (Claude Code holds it
/// until its next step), so it can no longer be taken back.
pub const QueuedInput = struct { id: u64, input: block.Input, sent: bool = false };

/// Live operational work owned by a turn. Guest ids/parents come from the
/// harness stream; native ids are tool call ids. These are not durable child
/// sessions and disappear when the work finishes.
pub const GuestActivityKind = enum { agent, tool, process };

pub const GuestActivity = struct {
    id: []const u8,
    parent_id: []const u8 = "",
    kind: GuestActivityKind,
    name: []const u8,
    detail: []const u8 = "",
    /// Model a guest subagent runs on, when the harness reports it.
    model: []const u8 = "",
    /// Bounded, best-effort live output exposed by the guest harness.
    output: []const u8 = "",
    started_at_ms: i64 = 0,
};

pub const InterruptResult = struct {
    sid: u64,
    active: bool,
    already_requested: bool = false,
    request_count: u32 = 0,
    pending_ms: u64 = 0,
    phase_ms: u64 = 0,
    phase: TurnPhase = .idle,
};

/// Durable role in the session hierarchy. M6 initially permits one level of
/// task children; review_child is reserved for the council layer that reuses
/// the same storage/protocol shape.
pub const SessionKind = enum { root, task_child, review_child };

/// Guest sessions use a delegated agent namespace. Native sessions are every
/// other registry prefix. The regime is inferred from this prefix until a
/// durable agent field exists (ARCHITECTURE.md, Native vs guest).
pub fn isGuestModel(model: []const u8) bool {
    return guest.isGuest(model);
}

pub fn guestBackend(model: []const u8) ?GuestBackend {
    return guest.backend(model);
}

pub fn guestModelName(model: []const u8) ?[]const u8 {
    return guest.modelName(model);
}

/// Provider-advertised levels in picker order. Auto is a client choice.
pub const ModelEfforts = struct {
    model: []const u8,
    levels: []const ReasoningEffort,
};

/// Optional catalog pricing attached to a model id. Rates are normalized to
/// USD per million tokens so clients never have to know a provider catalog's
/// native units. Null means the provider did not publish that rate.
pub const ModelPricing = struct {
    model: []const u8,
    input_per_million: ?f64 = null,
    output_per_million: ?f64 = null,
    /// True when the advertised rates are only the base tier and may change
    /// with context length.
    tiered: bool = false,
};

/// A named review council: an ordered roster of registry-form model ids.
/// Durable in config.toml ([[council]] tables); clients expand /review
/// invocations from this.
pub const CouncilInfo = struct {
    name: []const u8,
    models: []const []const u8,
};

pub const InputHistoryEntry = struct {
    sid: u64,
    seq: u64,
    ts: i64,
    text: []const u8,
};

pub const SearchHit = struct {
    sid: u64,
    block_id: u64,
    seq: u64,
    ts: i64,
    kind: block.BlockKind,
    title: []const u8,
    cwd: []const u8,
    snippet: []const u8,
};

pub const McpServerInfo = struct {
    name: []const u8,
    ready: bool,
    tool_count: u32,
    error_message: ?[]const u8 = null,
};

/// Daemon-host readiness for first-run setup. A remote client must never
/// infer these facts from its own environment or installed binaries.
pub const SetupStatus = struct {
    home: []const u8 = "",
    completed: bool = false,
    default_model: []const u8,
    default_effort: ReasoningEffort = .auto,
    codex_available: bool = false,
    codex_authenticated: bool = false,
    claude_code_available: bool = false,
    claude_code_authenticated: bool = false,
    muse_available: bool = false,
    muse_authenticated: bool = false,
    /// agy reports no sign-in state: installed is as far as Marlin knows.
    agy_available: bool = false,
    openrouter_ready: bool = false,
    vercel_ready: bool = false,
    anthropic_ready: bool = false,
    litellm_ready: bool = false,
    local_ready: bool = false,
};

pub const DiagnosticRound = struct {
    round: u32,
    duration_ms: u64,
    ttft_ms: u64,
    /// Turn start to first provider request. Populated for round zero only;
    /// older telemetry can still reconstruct this coarse local gap.
    pre_provider_ms: u64 = 0,
    context_load_ms: u64 = 0,
    store_wait_ms: u64 = 0,
    context_rows: u64 = 0,
    context_bytes: u64 = 0,
    context_vm_steps: u64 = 0,
    setup_ms: u64 = 0,
    assemble_ms: u64 = 0,
    body_ms: u64 = 0,
    bytes: u64,
    status: []const u8,
    provider: []const u8 = "",
    generation_id: []const u8 = "",
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
};

pub const DiagnosticTool = struct {
    name: []const u8,
    status: []const u8,
    duration_ms: u64,
};

/// Bounded, deterministic local evidence for one session. Prompt and tool
/// contents are deliberately absent: this is operational telemetry, not a
/// second transcript.
pub const Diagnostics = struct {
    sid: u64,
    sample_turns: u32,
    successful_turns: u32,
    failed_turns: u32,
    interrupted_turns: u32,
    abandoned_turns: u32,
    checkpoint_turns: u32,
    provider_requests: u32,
    tool_calls: u32,
    provider_p50_ms: u64,
    provider_p95_ms: u64,
    ttft_p50_ms: u64,
    ttft_p95_ms: u64,
    /// Exact measured local preparation for telemetry written by schema v13+.
    local_prep_p50_ms: u64 = 0,
    local_prep_p95_ms: u64 = 0,
    /// Coarse turn-start → first-provider gap, available for legacy rows too.
    pre_provider_p50_ms: u64 = 0,
    pre_provider_p95_ms: u64 = 0,
    pre_provider_max_ms: u64 = 0,
    pre_provider_slow_turns: u32 = 0,
    last_turn_id: u64 = 0,
    last_trace_id: []const u8 = "",
    last_outcome: []const u8 = "none",
    last_error: []const u8 = "",
    last_duration_ms: u64 = 0,
    last_rounds: []const DiagnosticRound = &.{},
    last_tools: []const DiagnosticTool = &.{},
    otlp_enabled: bool = false,
    otlp_pending: u32 = 0,
    otlp_last_error: []const u8 = "",
};

/// Client-owned media submitted with one user message. Base64 keeps NDJSON
/// valid for arbitrary binary data and lets a local client upload directly
/// to a remote daemon without sharing a filesystem.
pub const AttachmentUpload = struct {
    name: []const u8,
    mime: []const u8,
    data_base64: []const u8,
};

/// Client → daemon.
pub const WebDevice = struct { id: u32, name: []const u8, paired_ms: i64 };
pub const WebStatus = struct {
    enabled: bool = false,
    state: []const u8 = "disabled",
    url: []const u8 = "",
    logs: []const []const u8 = &.{},
    /// The outstanding pairing code ("" when none) and when it lapses.
    pair_code: []const u8 = "",
    pair_expires_ms: i64 = 0,
    devices: []const WebDevice = &.{},
};
pub const SkillInfo = struct { name: []const u8, description: []const u8 };

pub const ProjectPermissionAction = enum { show, allow, revoke, clear };

pub const ProfileRequest = struct {
    sid: u64,
    args: []const u8 = "",
    ticket: ?[32]u8 = null,
};

pub const ProfileResult = struct {
    changed: bool = false,
    sid: u64,
    text: []const u8,
    ticket: ?[32]u8 = null,
};

/// A TUI may request a bounded replay followed by its usual session
/// watch as part of a lookup. Keep the two paths identical.
/// The daemon supplies the resolved SID only for a unique live match.
pub const TuiAttach = struct {
    tail_limit: u32,
    prompt_history_limit: u32,

    pub const watch: @FieldType(ClientMsg, "session_watch") = .{ .incremental = true, .guest_quota = true };

    pub fn subscription(self: TuiAttach, sid: u64) @FieldType(ClientMsg, "sub") {
        return .{
            .sid = sid,
            .from_seq = 1,
            .tail_limit = self.tail_limit,
            .skill_catalog = true,
            .prompt_history_limit = self.prompt_history_limit,
        };
    }
};

pub const ClientMsg = union(enum) {
    driver_profile: ProfileRequest,
    web_status: struct {},
    /// /web enable|disable: start or stop the companion now. Durability is
    /// the client's job (it writes `[web] enabled` to config.toml itself).
    web_control: struct { enabled: bool },
    /// Issue a phone pairing code (replacing any outstanding one); answered
    /// with web_status_result carrying it.
    web_pair: struct {},
    /// Forget a paired phone and close its open streams; answered with
    /// web_status_result.
    web_unpair: struct { id: u32 },
    /// Tokens for Marlin's MCP server (mobile/mcp_tokens.zig). Make one,
    /// with scopes "read", "act" or "read,act": answered with
    /// mcp_token_created, the only time the token itself is sent.
    mcp_token_create: struct { name: []const u8, scopes: []const u8 = "read" },
    /// Answered with mcp_token_list_result.
    mcp_token_list: struct {},
    /// Revoke a token by id or name and close its open streams; answered
    /// with mcp_token_list_result.
    mcp_token_revoke: struct { which: []const u8 },
    /// Terminal leases belong to this connection. Phone leases use a per-page id
    /// because HTTP requests use fresh daemon connections. No transcript data.
    presence: struct { kind: enum { terminal, phone }, active: bool, sid: u64 = 0, page_id: u64 = 0 },
    hello: struct {
        proto_version: u32,
        client_kind: []const u8 = "generic",
        lifecycle_events: bool = false,
        auth_token: ?[]const u8 = null,
        bridge_token: ?[]const u8 = null,
    },
    session_create: struct {
        cwd: []const u8,
        model: []const u8,
        effort: ReasoningEffort = .auto,
        title: []const u8 = "",
        /// Correlates interactive creation with its terminal reply. Zero is
        /// the legacy/untracked value used by synchronous clients.
        request_id: u64 = 0,
        /// "default" = mutating tools ask; "auto" = everything auto-approved
        /// (headless one-shots and --yolo).
        approvals: []const u8 = "default",
        /// A session whose live shell's current directory replaces `cwd`
        /// (Ctrl+N from a shell). The shell runs on the daemon host, so the
        /// daemon resolves it; 0, or no live shell, keeps `cwd`.
        cwd_from_sid: u64 = 0,
    },
    session_list: struct {
        include_archived: bool = false,
        lookup: ?[]const u8 = null,
        brief: bool = false,
        tui_attach: ?TuiAttach = null,
    },
    /// Recent authored messages for client-side fuzzy Ctrl+R recall. Results
    /// are newest-first within sid; sid=0 explicitly searches across sessions.
    input_history: struct { sid: u64 = 0, limit: u32 = 256 },
    /// Durable transcript search. sid=0 searches every session.
    search: struct { request_id: u64 = 0, query: []const u8, sid: u64 = 0, limit: u32 = 100 },
    /// Operational timings/outcomes for one session. `turn_limit` bounds the
    /// percentile sample; the latest turn's waterfall is always included.
    diagnostics: struct { sid: u64, turn_limit: u32 = 50 },
    /// What guest agents cost over the last `since_days`, from their own
    /// request logs on the daemon host (cost.zig).
    cost_report: struct { since_days: u32 = 7 },
    session_recap: struct { sid: u64, seq: u64 },
    session_git_status: struct { sid: u64 },
    /// Replace or disable the daemon's process-local OTLP exporter without a
    /// restart. Credentials travel only over the local socket or SSH pipe and
    /// are never persisted. Empty endpoint fields select disabled state.
    otel_configure: struct {
        endpoint: []const u8 = "",
        traces_endpoint: []const u8 = "",
        headers: []const u8 = "",
    },
    otel_status: struct {},
    /// /otel on: resume export from the saved endpoint/headers after an
    /// /otel off pause (clears the persisted OTEL_SDK_DISABLED).
    otel_enable: struct {},
    /// Toggle opt-in GenAI content capture (prompts, replies, tool
    /// args/results on exported spans). Requires an active exporter; the
    /// flag applies to everything still in the durable outbox.
    otel_content: struct { enabled: bool },
    /// Subscribe this client to refreshed session_list_result snapshots when
    /// any session enters an actionable state or its membership changes.
    /// The daemon replies with an immediate snapshot, then sends updates until
    /// the client disconnects. This is independent of per-session block subs.
    session_watch: struct {
        /// Opt into additive session_upsert/session_remove events after the
        /// initial authoritative snapshot. Legacy watchers keep receiving
        /// complete snapshots on structural changes.
        incremental: bool = false,
        /// This client displays guest account gauges.
        guest_quota: bool = false,
    },
    session_kill: struct { sid: u64 },
    /// Hide/restore a durable session hierarchy without deleting its log.
    session_archive: struct { sid: u64, archived: bool = true },
    /// Set a session's display title. The daemon normalizes it like
    /// auto-generated titles (first line, trimmed, length-capped).
    session_rename: struct { sid: u64, title: []const u8 },
    /// Move root tab `sid` just before root `before_sid` in the tab strip,
    /// or last when null. Answered with ok; every open root's new
    /// tab_order goes out as session_upsert.
    session_move: struct { sid: u64, before_sid: ?u64 = null },
    /// Put root tabs of the same project side by side: one group per git
    /// repository (all its worktrees), else per working directory. Each
    /// group takes the place of its leftmost tab; tabs keep their order
    /// within it. Answered like session_move.
    session_group: struct {},
    /// Change the working directory used by subsequent turns. Relative paths
    /// resolve against the session's current working directory.
    session_set_cwd: struct { sid: u64, cwd: []const u8 },
    session_complete_cwd: struct { sid: u64, typed: []const u8, request_id: u64 },
    session_set_model: struct { sid: u64, model: []const u8 },
    session_set_effort: struct { sid: u64, effort: ReasoningEffort },
    /// Persist the session collaboration mode. Plan mode is daemon-enforced
    /// read-only and survives client reconnects and daemon restarts.
    session_runtime: struct { sid: u64, value: ?[]const u8 = null },
    /// Show (value null) or set a Claude Code guest's autocompact threshold:
    /// "300k", "off", or "default".
    session_autocompact: struct { sid: u64, value: ?[]const u8 = null },
    session_set_plan_mode: struct { sid: u64, enabled: bool },
    /// Toggle the kernel shell sandbox (and its prompt-free shell execution)
    /// for one session. Enabling requires the daemon's verified backend
    /// (hello_ok.sandbox_available); the daemon rejects it otherwise.
    session_set_sandbox: struct { sid: u64, enabled: bool },
    /// Switch a session's approval mode: "default" = boundary-crossing tools
    /// ask; "auto" = full access, nothing asks (/permissions full).
    session_set_approvals: struct { sid: u64, approvals: []const u8 },
    /// Owner-only command surface; never exposed as an agent tool. Saved
    /// roots apply to subsequent turns in this canonical checkout.
    project_permissions: struct {
        sid: u64,
        action: ProjectPermissionAction = .show,
        path: []const u8 = "",
    },
    /// Voice for a client on another machine (`--remote`): the daemon's
    /// machine holds the engine, model, and [voice] config, and transcribes;
    /// the client only records. Each gets a voice_status_result.
    voice_status: struct {},
    /// Set up dictation on the daemon's machine: check the engine, download
    /// its model (voice_setup_progress), write [voice]; voice_setup_result.
    voice_setup: struct { engine: []const u8, mode: []const u8 },
    voice_setup_cancel: struct {},
    /// Turn voice on/off or change the mode, keeping the setup.
    voice_set: struct { enabled: ?bool = null, mode: ?[]const u8 = null },
    /// One recorded clip (any format ffmpeg reads) → voice_transcript.
    voice_transcribe: struct { request_id: u64, audio_base64: []const u8 },
    /// What the user has typed but not sent in this session's composer, so
    /// it outlives the client (detach, reboot); "" once sent or erased. No
    /// reply. A later `sub` returns it as `draft`.
    session_draft: struct { sid: u64, text: []const u8 },
    /// Toggle managed-tool hostname filtering for one session. Enabling
    /// requires a loaded policy (hello_ok.network_filtering).
    session_set_network_filtering: struct { sid: u64, enabled: bool },
    /// Fetch an uncapped tool result by its content-addressed blob hash.
    /// Used by `!c`; the inline block body may be intentionally truncated.
    blob_get: struct { hash: []const u8 },
    /// `tail_limit>0` requests the newest N blocks (ascending) instead of an
    /// unbounded replay from `from_seq`. `before_seq>0` bounds that window to
    /// older blocks, enabling fixed-size backwards pagination. `replay_limit`
    /// bounds forward catch-up. `replay_done` opts into the terminal marker
    /// for a legacy from-seq replay; old clients therefore never receive a
    /// union tag they cannot decode. These fields are additive for older peers.
    sub: struct {
        sid: u64,
        /// Opt into session_skills snapshots on attach and catalog changes.
        skill_catalog: bool = false,
        /// Restore composer history independently of the transcript page.
        prompt_history_limit: u32 = 0,
        from_seq: u64 = 0,
        tail_limit: u32 = 0,
        before_seq: u64 = 0,
        /// Center a bounded replay window on this durable sequence. This is
        /// used when selecting a transcript-search result.
        around_seq: u64 = 0,
        /// Bound forward replay. The daemon delays the live subscription
        /// until paging reaches the durable frontier, so blocks cannot arrive
        /// out of order between pages.
        replay_limit: u32 = 0,
        replay_done: bool = false,
    },
    unsub: struct { sid: u64 },
    /// Take a queued input back before its turn takes it: answered `ok`,
    /// or `err` when it is already gone (delivered, or taken back elsewhere).
    unqueue: struct { sid: u64, id: u64, request_id: u64 = 0 },
    /// `request_id` correlates the optimistic client echo with the one
    /// terminal ok/err reply. Zero is the legacy/untracked value.
    input: struct {
        sid: u64,
        text: []const u8,
        /// Explicit slash invocation. The daemon resolves and renders the
        /// installed skill before accepting input; text remains the command.
        skill: ?struct { name: []const u8, arguments: []const u8 = "" } = null,
        request_id: u64 = 0,
        attachments: []const AttachmentUpload = &.{},
        /// Interrupt an active turn and immediately start a new turn with this
        /// input (or with already-queued input when `text` and `attachments`
        /// are empty).
        immediate: bool = false,
    },
    approve: struct { sid: u64, approval_id: []const u8, decision: ApprovalAnswer },
    /// Answer to a parked question_request: the chosen option's text, or the
    /// user's own words. First answer wins; stale answers are ignored.
    question_answer: struct { sid: u64, question_id: []const u8, answer: []const u8 },
    /// The `mcp__marlin__ask_user` tool of a delegated Claude Code session,
    /// forwarded by the bridge. The daemon replies cc_question_result after a
    /// human answers the parked question_request (arbitrarily delayed).
    cc_question: struct { sid: u64, question: []const u8, options_json: []const u8 },
    /// One of the tools for other sessions (sessions, read_session,
    /// message_session, wait_for_session), called by session `sid`'s agent
    /// through the `marlin cc_approve` bridge. Replies agent_tool_result,
    /// for wait_for_session once the other session's turn ends. With sid 0
    /// the caller is an assistant outside Marlin named `caller` (the MCP
    /// server, client/mcp_server.zig), which also gets the attention log and
    /// can answer approvals and questions (daemon/attention.zig).
    agent_tool: struct { request_id: u64 = 0, sid: u64, caller: []const u8 = "", name: []const u8, args_json: []const u8 },
    /// Wake this connection with `attention` each time a session needs its
    /// user (daemon/attention.zig). Read the moments with the `attention` tool.
    attention_watch: struct {},
    /// One Claude Code permission prompt forwarded by the `marlin cc_approve`
    /// bridge subprocess of a delegated session. The daemon replies
    /// cc_approval_result — immediately when policy auto-allows the call,
    /// otherwise only after a human answers the parked approval_request
    /// (the reply may be arbitrarily delayed; the bridge waits).
    cc_approval: struct { sid: u64, tool: []const u8, args_json: []const u8 },
    /// Manual L2 compaction (/compact). Rejected while a turn is running.
    /// Compact a session's context. A guest compacts its own (Claude
    /// Code's /compact, Codex's thread/compact/start); `instructions`
    /// steers what Claude Code keeps.
    session_compact: struct { sid: u64, instructions: []const u8 = "" },
    /// Full model catalog for the /model picker: daemon fetches the
    /// provider's model list (cached ~1h) and replies model_list_result.
    /// `refresh` skips the cache (Ctrl+R in the picker) so newly released
    /// models show up without waiting out the hour.
    model_list: struct { refresh: bool = false },
    /// Query and apply provider onboarding on the daemon host. Credential
    /// material is never echoed and clients send setup_apply with the
    /// transport's sensitive-buffer path.
    setup_status: struct {
        /// Guest login probes spawn vendor CLIs and are intentionally opt-in.
        /// Callers that only need durable defaults keep this false and return
        /// immediately; the interactive picker asks for the full result.
        probe_guests: bool = true,
    },
    setup_apply: struct {
        sid: u64,
        model: []const u8,
        provider_name: []const u8 = "",
        base_url: []const u8 = "",
        api_key_env: []const u8 = "",
        credential: []const u8 = "",
        /// Fresh setup creates a placeholder session before entering the TUI.
        /// It may be rewritten directly only while its transcript is empty.
        replace_empty_session: bool = false,
    },
    /// MCP is daemon-owned. Listing and lifecycle actions therefore work from
    /// any thin client without assuming a shared process or filesystem.
    plugin: struct { sid: ?u64 = null, cwd: []const u8 = ".", command: @import("plugin_command.zig").Command },
    mcp_list: struct {},
    mcp_restart: struct { name: []const u8 },
    /// Persist a stdio server in config.toml, then rebuild the live registry.
    mcp_add: struct { name: []const u8, cmd: []const []const u8 },
    mcp_remove: struct { name: []const u8 },
    /// Start OAuth for a remote server, or finish it with the callback URL
    /// the user pasted from their browser.
    mcp_login: struct { name: []const u8, callback: ?[]const u8 = null },
    /// Forget a remote server's stored credentials.
    mcp_logout: struct { name: []const u8 },
    /// Persist one client UI preference through the daemon-owned config path.
    ui_set_tab_bar: struct { enabled: bool },
    /// Persist `[ui] bell` (terminal BEL on a background approval).
    ui_set_bell: struct { enabled: bool },
    /// Persist `[ui] stream_pacing` (paced row-by-row reveal of a reply).
    ui_set_stream_pacing: struct { enabled: bool },
    /// Persist `[ui] brief_agent_replies` (a turn another session starts
    /// ends with one short line for the user).
    ui_set_brief_replies: struct { enabled: bool },
    /// Persist the client-local inactivity delay and selected effect.
    ui_set_screensaver: struct { after_ms: u64, effect: []const u8 = "matrix" },
    /// Re-read config and atomically replace extensions while no turn is live.
    mcp_reload: struct {},
    session_pause: struct { sid: u64 = 0, all: bool = false, force: bool = false },
    session_resume: struct { sid: u64 = 0, all: bool = false },
    interrupt: struct {
        sid: u64,
        /// Opt into interrupt_result instead of the legacy ok reply.
        report: bool = false,
    },
    /// Define or replace a named review council (durable in config.toml,
    /// daemon-owned like MCP servers). Replies council_list_result.
    council_set: struct { name: []const u8, models: []const []const u8 },
    /// Remove a named council. Replies council_list_result.
    council_remove: struct { name: []const u8 },
    /// List configured councils. Replies council_list_result.
    council_list: struct {},
    /// Complete the latest unfinished durable execution plan without starting
    /// a turn. Used by `/plan clear` as an explicit recovery path.
    plan_clear: struct { sid: u64, request_id: u64 = 0 },
    /// Accept the latest Plan-mode proposal: leave Plan mode, seed a durable
    /// execution todo, and start implementation in one dispatcher operation.
    plan_accept: struct { sid: u64, request_id: u64 = 0 },
    /// Blob-store maintenance (`marlin gc`): sweep orphan blobs, and demote
    /// full bodies older than expire_before_ms when non-zero. Runs in the
    /// daemon so the store keeps its single-connection discipline; replies
    /// gc_result.
    gc: struct { expire_before_ms: i64 = 0 },
    /// Coordinated shutdown for /reboot: quiesce (wait for running turns to
    /// hit a block boundary — or interrupt them when force=true), persist,
    /// release the socket, exit 0. Reply `ok` is sent RIGHT BEFORE exit; the
    /// requesting client execs the new binary when it sees it. Autostart
    /// then brings up the new daemon (one restart mechanism, not two).
    reboot: struct {
        force: bool = false,
        suspend_sessions: bool = false,
        /// Graceful handover (hello_ok.handover): this daemon starts its
        /// own executable as the successor, passes it the listening sockets
        /// and running shells, moves every handover watcher across, and exits
        /// only once the successor confirms each one arrived. Replies `ok` as
        /// soon as the request is accepted; progress and failure reach
        /// watchers as daemon_notice. Implies suspend_sessions.
        handover: bool = false,
        /// With handover: rebuild this daemon's source checkout first and
        /// start the result (a phone has no build of its own to run).
        build: bool = false,
    },
    /// This connection follows a graceful handover (reboot.handover): it is
    /// sent daemon_handover{token} and daemon_notice, then closed, and should
    /// reconnect and present the token with handover_arrived.
    handover_watch: struct {},
    /// Sent to the successor daemon once this client has resubscribed after
    /// a handover; the predecessor exits when every token has arrived.
    handover_arrived: struct { token: []const u8 },
    shutdown: struct {},
    /// Experimental shell tabs (`!!`): login shells on PTYs on the daemon's
    /// host. A shell belongs to the daemon, not a connection: it runs until
    /// it exits or is closed, and any client may attach to view and drive
    /// it. Gated on hello_ok.remote_shell.
    ///
    /// Turn session `sid` into a shell, started in its cwd, and attach to
    /// it; when the session already is one, just attach. Replies
    /// shell_opened then shell_snapshot, or err with the same request_id.
    /// When the shell ends, its transcript is appended to the session and
    /// the session is an ordinary one again. Cell sizes (pixels) are zero
    /// when unknown. With `command` (`!! <command>`), the shell runs just
    /// that and ends with it; ignored when the session already is a shell.
    /// `follow_size`: see shell_attach. A standalone shell uses sid 0,
    /// an explicit local cwd, and a standalone shell_list connection.
    /// It never belongs to an agent or produces a transcript block.
    shell_open: struct { capture: bool = false, request_id: u64 = 0, sid: u64 = 0, cwd: ?[]const u8 = null, cols: u16, rows: u16, cell_width: u16 = 0, cell_height: u16 = 0, theme: ?ShellTheme = null, command: ?[]const u8 = null, follow_size: bool = false },
    /// View and drive a running shell, resizing it to this client. Replies
    /// shell_opened then shell_snapshot; shell_output follows.
    ///
    /// A shell has one size; the viewer that last typed (or resized) sets
    /// it, as tmux's `window-size latest`. With `follow_size` the viewer
    /// draws at the shell's size instead: attaching leaves it alone, and
    /// shell_resized reports each change. Its cols and rows still count as
    /// its size once it types.
    shell_attach: struct { request_id: u64 = 0, shell_id: u64, cols: u16, rows: u16, cell_width: u16 = 0, cell_height: u16 = 0, theme: ?ShellTheme = null, follow_size: bool = false },
    /// The viewer's terminal colors changed (they arrive after startup).
    shell_theme: struct { shell_id: u64, theme: ShellTheme },
    /// Stop viewing; the shell keeps running.
    shell_detach: struct { shell_id: u64 },
    /// Replies shell_list_result now and whenever the set of shells or a
    /// title changes.
    shell_list: struct { standalone: bool = false },
    /// Keystrokes and pastes bound for the PTY (attached clients only).
    shell_input: struct { shell_id: u64, data_base64: []const u8 },
    shell_resize: struct { shell_id: u64, cols: u16, rows: u16, cell_width: u16 = 0, cell_height: u16 = 0 },
    /// Output bytes the client has consumed. A client too far behind stops
    /// receiving live output and gets a fresh snapshot once it catches up.
    shell_ack: struct { shell_id: u64, bytes: u64 },
    /// Hang up the shell for everyone.
    shell_close: struct { shell_id: u64 },
};

/// A viewer's terminal colors: a shell's defaults, so programs asking
/// (OSC 4/10/11) hear what the user sees. Unknown entries stay null.
pub const ShellTheme = struct {
    foreground: ?[3]u8 = null,
    background: ?[3]u8 = null,
    palette: [16]?[3]u8 = @splat(null),
};

/// Something a shell's program signalled for the user (BEL; OSC 9/777
/// notifications; OSC 9;4 progress).
pub const ShellSignal = struct {
    sid: u64,
    shell_id: u64,
    kind: Kind,
    title: []const u8 = "",
    body: []const u8 = "",
    progress: Progress = .remove,
    /// 0-100 for `set`, `error`, and `pause`, when the program gave one.
    percent: ?u8 = null,

    pub const Kind = enum { bell, notification, progress };
    pub const Progress = enum { remove, set, @"error", indeterminate, pause };
};

pub const ShellInfo = struct {
    shell_id: u64,
    /// Foreground command activity. Null if unavailable.
    shell_running: ?bool = null,
    /// Program-set title (OSC 0/2); empty when none.
    title: []const u8 = "",
    cwd: []const u8 = "",
    created_at_ms: i64 = 0,
    viewers: u32 = 0,
};

/// Dictation on the daemon's machine: what is set up and what could be.
pub const VoiceStatus = struct {
    /// Set up and on: clients can send voice_transcribe.
    enabled: bool = false,
    /// The configured engine ("" when never set up) and its mode.
    engine: []const u8 = "",
    mode: []const u8 = "ptt",
    /// The daemon's machine, for messages ("install it on victory").
    host: []const u8 = "",
    /// ffmpeg is on the daemon's PATH (it converts every clip).
    ffmpeg: bool = false,
    engines: []const VoiceEngine = &.{},
};

pub const VoiceEngine = struct {
    name: []const u8,
    /// Its binary is on the daemon's PATH.
    available: bool,
    install_hint: []const u8,
};

pub const ApprovalAnswer = enum { granted, denied };

pub const McpTokenInfo = struct { id: u32, name: []const u8, scopes: []const u8, created_ms: i64 };

/// Daemon → client.
pub const DaemonMsg = union(enum) {
    // Ephemeral display request. Only an interested TUI may act on it.
    show_pane: struct { sid: u64, target_sid: u64 },
    driver_profile_result: ProfileResult,
    meditation_status: struct { running: bool, updated: bool = false, failed: bool = false },
    web_status_result: WebStatus,
    /// A phone was unpaired. Sent to session watchers so the web bridge's
    /// open event streams re-check their device and close if it is gone.
    web_devices_changed: struct {},
    /// Opt-in via hello.lifecycle_events; deliberate shutdown must not autostart.
    daemon_stopping: struct {},
    /// To handover watchers: this daemon is being replaced. The connection
    /// closes next; reconnect, resubscribe, then send handover_arrived with
    /// this token.
    daemon_handover: struct { token: []const u8 },
    /// To handover watchers: progress or failure of a restart, for the
    /// status line.
    daemon_notice: struct { text: []const u8, err: bool = false },
    hello_ok: struct {
        proto_version: u32,
        daemon_version: []const u8,
        /// Host running the daemon; empty for older daemons or lookup failure.
        hostname: []const u8 = "",
        pause_resume: bool = false,
        /// The daemon's kernel shell sandbox passed its startup canary;
        /// sessions may enable prompt-free sandboxed shell execution.
        sandbox_available: bool = false,
        session_recaps: bool = false,
        meditating: bool = false,
        git_status: bool = false,
        /// A DNS blocklist / explicit-deny network policy is loaded for
        /// Marlin-owned network tools and may be enabled per session.
        network_filtering: bool = false,
        /// A blocklist or explicit-deny policy was requested in configuration.
        /// False distinguishes opt-out from a configured policy that failed.
        network_configured: bool = false,
        /// OTLP exporter live (status-bar indicator); content = conversation
        /// content capture is also on, which the indicator colors louder.
        otel_enabled: bool = false,
        otel_content: bool = false,
        network_feed_count: u64 = 0,
        network_rule_count: u64 = 0,
        /// Modification time (ms) of the daemon's own executable, captured at
        /// startup; 0 when unknown. Lets a client spot a stale daemon even in
        /// dev, where every build shares one version string.
        daemon_exe_mtime_ms: i64 = 0,
        /// Process identity is reported by the connected daemon, never inferred
        /// from the client executable or a pidfile. Zero/empty means unknown.
        daemon_pid: u64 = 0,
        daemon_exe: []const u8 = "",
        daemon_started_at_ms: i64 = 0,
        /// Experimental: the daemon serves shell_open (the `!!` shell tab).
        remote_shell: bool = false,
        standalone_shells: bool = false,
        shell_capture: bool = false,
        /// The daemon serves voice_* (dictation set up and transcribed on its
        /// machine, for clients attached from another one).
        voice: bool = false,
        /// The daemon serves reboot.handover and handover_watch.
        handover: bool = false,
    },
    session_runtime_result: struct { sid: u64, max_runtime_ms: u64, uses_default: bool },
    project_permissions_result: struct { sid: u64, project: []const u8, write_roots: []const []const u8 },
    /// tokens 0: the guest compacts on its own schedule.
    session_autocompact_result: struct { sid: u64, tokens: u64, uses_default: bool },
    session_created: struct { sid: u64, request_id: u64 = 0 },
    session_list_result: struct {
        sessions: []const SessionInfo,
        known_ids: ?[]const u64 = null,
        brief: ?[]const BriefSession = null,
        /// Replay and session watch follow. Older daemons omit the field.
        subscribed_sid: ?u64 = null,
    },
    input_history_result: struct { entries: []const InputHistoryEntry, sid: u64 = 0 },
    voice_status_result: VoiceStatus,
    voice_setup_progress: struct { done: u64, total: u64 },
    /// `msg` says what to do when `ok` is false (install a binary, …).
    voice_setup_result: struct { ok: bool, msg: []const u8 = "" },
    /// `text` is empty when nothing was heard; `err` set on failure.
    voice_transcript: struct { request_id: u64, text: []const u8 = "", err: []const u8 = "" },
    /// The session's stored composer draft, after `sub`'s status; only sent
    /// when there is one.
    draft: struct { sid: u64, text: []const u8 },
    /// Every input queued for the session, oldest first: sent mid-turn and
    /// not yet taken, or held by a pause until /resume. Whole after each
    /// change (empty clears it), and after `sub`'s status when non-empty, so
    /// every client and device shows the same queue.
    queued: struct { sid: u64, items: []const QueuedInput },
    search_result: struct { request_id: u64 = 0, query: []const u8, sid: u64 = 0, hits: []const SearchHit },
    diagnostics_result: Diagnostics,
    cost_report_result: cost.Report,
    otel_status_result: struct { enabled: bool, content: bool = false },
    /// Sent only to session watchers that explicitly opted in: older tagged
    /// union decoders reject message types they do not know.
    session_upsert: struct { session: SessionInfo },
    session_git_status: struct { sid: u64, cwd: []const u8, branch: []const u8 = "", counts: ?struct { ahead: u64, behind: u64 } = null },
    session_cwd_completions: struct { sid: u64, cwd: []const u8, typed: []const u8, request_id: u64, matches: []const []const u8 },
    session_skills: struct { sid: u64, cwd: []const u8, skills: []const SkillInfo },
    session_recap: struct { sid: u64, seq: u64, text: []const u8 = "", generated: bool = false, retry: bool = false },
    session_remove: struct { sid: u64 },
    blk: struct { sid: u64, b: block.Block },
    /// Live text, appended to what streamed before. With `replace` it is
    /// everything streamed so far, sent to a client that subscribed mid-way:
    /// replace what is held, so the text starts at its start.
    delta: struct { sid: u64, turn_id: u64, text: []const u8, replace: bool = false },
    reasoning_delta: struct { sid: u64, turn_id: u64, text: []const u8, replace: bool = false },
    /// Ephemeral stream telemetry while a turn is receiving from the
    /// provider: cumulative body bytes this round and ms since the last
    /// visible (text/reasoning) delta. Emitted at most ~1/s.
    stream_status: struct { sid: u64, bytes: u64, quiet_ms: u64 },
    /// Complete ephemeral work snapshot for one running turn. An empty list
    /// clears the tree. Subscribers and session watchers receive it, so the
    /// focused transcript, Ctrl+S, and `marlin top` share one process model.
    guest_activity: struct { sid: u64, items: []const GuestActivity },
    /// Only sent to session watchers that requested account gauges.
    guest_quota: GuestQuota,
    replay_done: struct {
        sid: u64,
        oldest_seq: u64 = 0,
        newest_seq: u64 = 0,
        has_older: bool = false,
        has_newer: bool = false,
        forward: bool = false,
        /// Opening user message when the live tail starts mid-turn. This
        /// display copy does not advance either transcript cursor.
        turn_prompt: ?block.Block = null,
        /// Latest plan state, independent of the bounded transcript window.
        /// This message is already explicitly opted into by current clients;
        /// older decoders safely ignore the additive field.
        plan_items: []const block.PlanItem = &.{},
        /// False for completed plans, which render in transcript instead.
        /// Old daemons omit this and preserve the historical pinned behavior.
        plan_pinned: bool = true,
    },
    /// err_text carries the reason whenever state is .err — an error state
    /// must never reach a client without its explanation (older daemons omit
    /// it; older clients ignore it).
    status: struct {
        sid: u64,
        state: SessionState,
        pause: PauseState = .none,
        err_text: ?[]const u8 = null,
        /// Ephemeral operational detail for running turns. Optional so old
        /// daemons decode as unknown phase and old clients ignore the field.
        phase: ?TurnPhase = null,
        /// Elapsed wall time for the active turn and its current phase.
        /// Defaults preserve older daemon/client compatibility.
        turn_ms: ?u64 = null,
        phase_ms: ?u64 = null,
        /// Claude guest billing state when this status carries an update.
        usage_credits: ?bool = null,
        /// The guest server process serving this session (Muse Code's
        /// `muse serve`) when this status carries an update; 0 when none runs.
        guest_pid: ?u32 = null,
    },
    approval_request: struct {
        sid: u64,
        approval_id: []const u8,
        call_id: []const u8,
        tool: []const u8,
        /// Raw JSON args — clients render their own preview.
        args_json: []const u8,
    },
    /// The agent asked the user to choose: clients render the options as an
    /// interactive picker and reply question_answer. Parked exactly like an
    /// approval (state awaiting_approval, replayed to reconnecting clients).
    question_request: struct {
        sid: u64,
        question_id: []const u8,
        question: []const u8,
        options: []const []const u8,
    },
    session_meta: struct {
        sid: u64,
        tokens_in: u64,
        tokens_out: u64,
        /// Estimated tokens in the assembled context (0 = not yet measured)
        /// and the model's window, for the status bar's context gauge. For a
        /// guest, the prompt size of its latest model call and the window it
        /// reports; limit 0 until it has (no gauge).
        context_used: u64 = 0,
        context_limit: u64 = 0,
    },
    /// Reply to model_list: full registry-form model ids
    /// ("openrouter/vendor/model"), sorted. Empty on fetch failure — the
    /// client falls back to its curated favorites. Pricing and efforts are optional for
    /// compatibility with older daemons and clients.
    model_list_result: struct {
        models: []const []const u8,
        meditation_model: []const u8 = "",
        pricing: []const ModelPricing = &.{},
        efforts: []const ModelEfforts = &.{},
    },
    setup_status_result: SetupStatus,
    setup_result: struct { model: []const u8, session_updated: bool = false },
    plugin_result: struct { ok: bool, message: []const u8 },
    mcp_list_result: struct { servers: []const McpServerInfo },
    /// Progress and outcome of an MCP login, for the transcript.
    mcp_note: struct { ok: bool, message: []const u8, done: bool = true },
    /// Terminal reply after a UI preference is durable.
    ui_config_result: struct {
        tab_bar: bool,
        bell: bool = true,
        stream_pacing: bool = false,
        brief_replies: bool = true,
        screensaver_after_ms: u64 = 0,
        screensaver_effect: []const u8 = "matrix",
    },
    /// Reply to blob_get. Bytes are JSON-escaped on the NDJSON wire and may
    /// contain arbitrary command output (including NULs).
    blob_result: struct { hash: []const u8, bytes: []const u8 },
    /// Terminal reply to cc_approval. `message` (additive; older bridges
    /// ignore it) becomes the deny text Claude Code shows its model, so a
    /// policy denial reads as policy, not as a human saying no.
    cc_approval_result: struct { sid: u64, decision: ApprovalAnswer, message: ?[]const u8 = null },
    /// Reply to cc_question: the user's answer, or null when dismissed.
    cc_question_result: struct { sid: u64, answer: ?[]const u8 = null },
    agent_tool_result: struct { request_id: u64 = 0, output: []const u8, status: block.ToolStatus = .ok },
    /// A new moment in the attention log, for attention_watch connections.
    attention: struct { seq: u64 },
    mcp_token_created: struct { id: u32, name: []const u8, scopes: []const u8, token: []const u8 },
    mcp_token_list_result: struct { tokens: []const McpTokenInfo },
    /// An MCP token was revoked: attention_watch connections (the web
    /// companion's listen streams) re-check theirs.
    mcp_tokens_changed: struct {},
    /// Terminal reply to gc.
    gc_result: struct {
        bytes_reclaimed: u64,
        orphan_blobs: u64,
        expired_blobs: u64,
        pruned_telemetry_turns: u64 = 0,
    },
    /// Reply to council_set/council_remove/council_list: the full current
    /// council roster set, so clients replace their cache in one message.
    council_list_result: struct { councils: []const CouncilInfo },
    /// Terminal reply to plan_clear. `cleared=false` means no unfinished plan
    /// existed; either result is successful and idempotent.
    plan_clear_result: struct { sid: u64, cleared: bool, request_id: u64 = 0 },
    interrupt_result: InterruptResult,
    /// `request_id` is non-zero only when replying to a correlated request
    /// (currently input). Defaults preserve compatibility in both directions.
    ok: struct { request_id: u64 = 0 },
    err: struct { code: []const u8, msg: []const u8, request_id: u64 = 0 },
    shell_opened: struct { shell_id: u64, request_id: u64 = 0, command: ?[]const u8 = null },
    /// The shell's whole terminal state (libghostty-vt snapshot format):
    /// replaces anything the client held. Live shell_output follows it.
    shell_snapshot: struct { shell_id: u64, data_base64: []const u8 },
    /// Raw PTY output; acknowledge it with shell_ack once consumed.
    shell_output: struct { shell_id: u64, data_base64: []const u8 },
    /// A program in any shell signalled (to every session watcher, so a
    /// shell in another tab can still reach the user).
    shell_signal: ShellSignal,
    /// The shell exited (`code`) or was killed by a signal (`signal`).
    shell_exited: struct { output: ?[]const u8 = null, shell_id: u64, code: ?i32 = null, signal: ?i32 = null },
    /// The shell's size changed; only to viewers that attached with
    /// `follow_size`.
    shell_resized: struct { shell_id: u64, cols: u16, rows: u16 },
    shell_list_result: struct { shells: []const ShellInfo },
};

pub const BriefSession = struct {
    sid: u64,
    title: []const u8,
    model: []const u8,
    child: bool,
    archived: bool,
    running: bool,
};

pub const SessionInfo = struct {
    sid: u64,
    /// Null for roots. Defaults preserve compatibility with pre-M6 daemons.
    parent_sid: ?u64 = null,
    kind: SessionKind = .root,
    /// The parent's tool_call block that created this child.
    parent_block_id: ?u64 = null,
    /// Durable round budget for child sessions; 0 means the root default.
    max_rounds: u32 = 0,
    title: []const u8,
    /// Only explicit /rename titles replace the directory on a tab.
    title_locked: bool = false,
    /// Working directory for subsequent turns. Default keeps decoding
    /// compatible with daemons that predate this field.
    cwd: []const u8 = "",
    model: []const u8,
    effort: ReasoningEffort = .auto,
    status: []const u8,
    /// Typed live state. Defaults to idle when decoding pre-M4 daemons; the
    /// legacy status/running fields remain on the wire for compatibility.
    state: SessionState = .idle,
    pause: PauseState = .none,
    created_at: i64,
    /// Place in the tab strip, set by session_move: roots sort by it,
    /// and 0 (never moved, or an older daemon) sorts after every placed
    /// root, by created_at.
    tab_order: i64 = 0,
    running: bool,
    /// Effective shell-sandbox state: the session's toggle AND a verified
    /// backend. Defaults false when decoding older daemons.
    sandboxed: bool = false,
    /// Approval mode is "auto" (/permissions full): nothing asks. Server
    /// truth so clients never mirror this per-App instead of per-session.
    full_access: bool = false,
    /// Whether Marlin-owned network tools enforce the loaded hostname policy
    /// for this session. Defaults false when decoding older daemons.
    network_filtering: bool = false,
    /// Persistent collaboration mode. Defaults false for older daemons.
    plan_mode: bool = false,
    /// Claude guest is currently consuming paid API usage credits.
    usage_credits: bool = false,
    /// The guest server process serving this session right now (Muse Code's
    /// `muse serve`); 0 when none runs.
    guest_pid: u32 = 0,
    /// Archived sessions appear only in explicitly inclusive list requests.
    archived: bool = false,
    /// Non-zero while the session is an interactive shell (`!!`): its
    /// transcript area shows that shell, which input goes to.
    shell_id: u64 = 0,
    /// The title the shell's program set (OSC 0/2); empty when none.
    shell_title: []const u8 = "",
    /// Where the shell is now (OSC 7, as its integration reports each
    /// prompt); its start directory until it reports one. Empty when no shell.
    shell_cwd: []const u8 = "",
    /// Independent of the underlying agent's state.
    shell_running: ?bool = null,
    /// The full session handle (session_handle.full, 64 hex): web clients
    /// match an agent's handle prefix against it to name the session.
    handle: []const u8 = "",
};

/// Encode one message as an NDJSON line (incl. trailing \n). Caller frees.
pub fn encode(gpa: std.mem.Allocator, msg: anytype) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(gpa, msg, .{});
    defer gpa.free(json);
    try ensureLineLength(json.len + 1, max_line_bytes);
    const line = try gpa.alloc(u8, json.len + 1);
    @memcpy(line[0..json.len], json);
    line[json.len] = '\n';
    return line;
}

pub fn ensureLineLength(line_len: usize, limit: usize) !void {
    if (line_len > limit) return error.ProtocolLineTooLong;
}

/// Read one NDJSON record into owned memory. Unlike takeDelimiterInclusive,
/// the Reader's scratch-buffer size is not the protocol limit. Oversized
/// records are drained through their newline so a peer can receive a visible
/// error and continue on the same connection.
pub fn readLineAlloc(gpa: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    return readLineAllocLimit(gpa, reader, max_line_bytes);
}

pub fn readLineAllocLimit(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    limit: usize,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    _ = reader.streamDelimiterLimit(&output.writer, '\n', .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => {
            _ = reader.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                error.EndOfStream => {},
                else => |e| return e,
            };
            return error.ProtocolLineTooLong;
        },
        // Allocating is the only writer and WriteFailed means its growth
        // failed; preserve the useful cause at this abstraction boundary.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const delimiter = try reader.takeByte();
    if (delimiter != '\n') return error.InvalidProtocolDelimiter;
    return output.toOwnedSlice();
}

/// Decode one NDJSON line (with or without trailing newline) into T.
/// The result references `arena` allocations only.
pub fn decode(comptime T: type, arena: std.mem.Allocator, line: []const u8) !T {
    const trimmed = std.mem.trim(u8, line, " \r\n");
    return std.json.parseFromSliceLeaky(T, arena, trimmed, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// Resolve the daemon socket path. Precedence:
///   $MARLIN_SOCKET > $XDG_RUNTIME_DIR/marlin/daemon.sock
///                  > $HOME/.local/state/marlin/daemon.sock
/// Caller frees.
pub fn socketPath(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    if (environ.get("MARLIN_SOCKET")) |p| {
        if (p.len > 0) return gpa.dupe(u8, p);
    }
    if (environ.get("XDG_RUNTIME_DIR")) |rt| {
        if (rt.len > 0) return std.fs.path.join(gpa, &.{ rt, "marlin", "daemon.sock" });
    }
    const home = environ.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(gpa, &.{ home, ".local", "state", "marlin", "daemon.sock" });
}

/// Companion `0600` authentication token file beside `daemon.sock`.
/// Sandboxed shells and guest harnesses are denied read access to this file
/// so connecting to `daemon.sock` cannot escape the sandbox.
pub fn tokenPath(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
    const sock = try socketPath(gpa, environ);
    defer gpa.free(sock);
    return std.fmt.allocPrint(gpa, "{s}.token", .{sock});
}

// ---------------------------------------------------------------- tests --
