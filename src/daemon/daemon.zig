//! marlind: the daemon. Owns all state — sessions, agent loops, the store,
//! provider connections. See docs/ARCHITECTURE.md §1.
//!
//! Thread model (M1):
//!   main thread        accept() loop on the unix socket; spawns client threads
//!   client reader ×N   reads bounded NDJSON records into dispatcher commands
//!   client writer ×N   drains one bounded outbox into that client's socket
//!   dispatcher thread  single consumer of the central MPSC queue; owns
//!                      session lifecycle; fans events out to
//!                      subscribed clients' outboxes
//!   turn thread ×M     one per running agent turn; produces events into the
//!                      central queue via loop.zig callbacks
//!
//! Ownership rules (the REAL protocol — mid-turn /permissions, steering,
//! and status all require the turn thread to share parts of the Session):
//!   - Store: shared across dispatcher and turn threads. The single sqlite
//!     connection is opened FULLMUTEX (serialized mode); turn threads append
//!     blocks while the dispatcher answers queries. See store.zig.
//!   - Session identity and configuration (id, kind, parent_*, cwd, model,
//!     effort, initial approval_mode, sandbox/network toggles, archived) are
//!     dispatcher-owned. startTurn snapshots every turn-visible value into
//!     TurnJob before setting state=running and spawning; every protocol
//!     mutation of these fields is rejected with err{busy} while a turn runs.
//!   - Fields a RUNNING turn may touch, each with its own discipline:
//!       cancel, pause_requested, approval_mode_live, guest_max_runtime_live, context_used
//!                                                  atomics
//!       gate                                       internally synchronized
//!       steer_queue                                under steer_mutex
//!       prune_frontier                             turn-thread exclusive
//!                                                  while running; dispatcher
//!                                                  only between turns
//!     Adding a turn-visible field means adding it to THIS list with a
//!     stated discipline — TurnJob.session is a live pointer, not a copy.
//!   - Phase updates are queued for the dispatcher, which preserves parked
//!     approvals/questions against concurrent guest progress callbacks.
//!   - Client outboxes are Mpsc(owned OutboundLine); the client thread writes
//!     them to the socket, publishes the last flushed sequence, and frees.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;

const proto = @import("../core/proto.zig");
const web_service_mod = @import("web_service.zig");
const handover = @import("handover.zig");
const self_build = @import("../client/self_build.zig");
const pairing = @import("../mobile/pairing.zig");
const discovery = @import("../core/discovery.zig");
const mobile_push = @import("../mobile/push.zig");
const mobile_presence = @import("../mobile/presence.zig");
const block = @import("../core/block.zig");
const ids = @import("../core/ids.zig");
const config = @import("../core/config.zig");
const voice = @import("../core/voice.zig");
const voice_host = @import("voice_host.zig");
const credentials = @import("../core/credentials.zig");
const queue = @import("../core/queue.zig");
const store_mod = @import("store.zig");
const power = @import("power.zig");
const loop = @import("loop.zig");
const context = @import("context.zig");
const recap = @import("recap.zig");
const recap_limits = @import("../core/recap.zig");
const approval = @import("approval.zig");
const permissions = @import("permissions.zig");
const project_permissions = @import("project_permissions.zig");
const shell_pty = @import("shell_pty.zig");
const shell_host = @import("shell_host.zig");
const shell_env = @import("shell_env.zig");
const sandbox = @import("sandbox.zig");
const network_policy = @import("network_policy.zig");
const otel = @import("otel.zig");
const extensions = @import("extensions.zig");
const mcp_login = @import("mcp_login.zig");
const mcp_oauth = @import("tools/mcp_oauth.zig");
const registry = @import("provider/registry.zig");
const claude_code = @import("provider/claude_code.zig");
const cost_report = @import("cost_report.zig");
const codex = @import("provider/codex.zig");
const muse = @import("provider/muse.zig");
const agy = @import("provider/agy.zig");
const guest_models = @import("guest_models.zig");
const http = @import("provider/http.zig");
const process_io = @import("process_io.zig");
const plugins = @import("plugins.zig");
const task_tool = @import("tools/task.zig");
const sessions_tool = @import("tools/sessions.zig");
const attention = @import("attention.zig");
const mcp = @import("tools/mcp.zig");
const mcp_tokens = @import("../mobile/mcp_tokens.zig");
const session_handle = @import("../core/session_handle.zig");
const tools_registry = @import("tools/registry.zig");

const daemon_version = build_options.version;
extern "c" fn gethostname(name: [*]u8, len: usize) c_int;

const plan_accept_prompt =
    \\Implement the plan you just proposed. First create a concise durable execution plan with plan_update, then carry it through completion. Do not re-plan unless implementation evidence requires a change.
;

const resume_prompt = "Resume the task suspended by Marlin. Continue from the saved conversation and inspect the current state before repeating interrupted operations. Pending questions or approvals were not answered: ask again when needed. Inspect saved child-session results before restarting delegated work.";

const round_checkpoint_prompt =
    \\Continue the current task from the durable transcript. An internal worker-round checkpoint was reached; this is not a user-requested stop. Resume the existing plan and work through completion, then give the user the final answer.
;

fn envReady(environ: *const std.process.Environ.Map, name: []const u8) bool {
    const value = environ.get(name) orelse return false;
    return value.len > 0;
}

fn configuredProvider(cfg: config.Config, name: []const u8) bool {
    for (cfg.providers) |provider| {
        if (std.mem.eql(u8, provider.name, name)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |index| {
        if (std.ascii.eqlIgnoreCase(haystack[index..][0..needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- events --

const ChildStart = struct {
    parent_sid: u64,
    parent_block_id: ?u64,
    prompt: []u8,
    model: ?[]u8,
    effort: ?proto.ReasoningEffort,
    max_rounds: u32,
    future: *TaskFuture,
};

pub const CatalogModel = struct {
    id: []u8,
    input_per_million: ?f64 = null,
    output_per_million: ?f64 = null,
    tiered: bool = false,
};

const git_status = @import("git_status.zig");
const GitResult = struct { client_id: u64, sid: u64, cwd: []u8, snapshot: git_status.Snapshot, at_ms: i64 };

const PluginJob = struct {
    daemon: *Daemon,
    client_id: u64,
    command: plugins.Command,
    cwd: []u8,
    result: plugins.Result = undefined,

    fn deinit(self: *PluginJob) void {
        const gpa = self.daemon.gpa;
        gpa.free(self.command.argument);
        gpa.free(self.cwd);
        self.result.deinit(gpa);
        gpa.destroy(self);
    }
};

const RecapResult = struct { client_id: u64, sid: u64, seq: u64, text: []u8, generated: bool };

/// Which live text a delta extends, or a block finishes (the client rule:
/// a reply ends both, commentary the text, thinking the reasoning).
const LiveStream = enum { none, text, reasoning, both };

fn blockEndsLiveStream(b: block.Block) LiveStream {
    return switch (b.body) {
        .assistant_msg => .both,
        .reasoning => |r| if (r.commentary) .text else .reasoning,
        else => .none,
    };
}

/// Forget live text a block finished; at a turn's end, its memory too.
fn endLiveStream(gpa: std.mem.Allocator, session: *Session, ends: LiveStream) void {
    switch (ends) {
        .none => {},
        .text => session.live_text.clearRetainingCapacity(),
        .reasoning => session.live_reasoning.clearRetainingCapacity(),
        .both => {
            session.live_text.clearAndFree(gpa);
            session.live_reasoning.clearAndFree(gpa);
        },
    }
}

/// Everything that flows into the dispatcher.
const Event = union(enum) {
    client_msg: struct { client_id: u64, msg_line: []u8 }, // raw NDJSON from client
    client_gone: struct { client_id: u64 },
    // From turn threads (loop.zig callbacks). All payloads gpa-owned.
    /// `steer`: the turn took a queued input, so the queue changed.
    turn_block: struct { sid: u64, line: []u8, ends: LiveStream = .none, steer: bool = false }, // pre-encoded proto.DaemonMsg.blk
    /// A turn took a queued input it has not shown yet: subscribers see it as sent.
    queue_changed: u64,
    /// A native agent's call of a tool for other sessions; name and args
    /// gpa-owned. The turn is parked on `future`.
    agent_tool: struct { sid: u64, name: []u8, args_json: []u8, future: *TaskFuture },
    /// `text` (owned, may be empty) is what `stream` gained, for late
    /// subscribers; stream_status lines carry none.
    turn_delta: struct { sid: u64, line: []u8, stream: LiveStream = .none, text: []u8 = &.{} },
    /// Live work trees are useful outside the focused transcript: session
    /// watchers (Ctrl+S / `marlin top`) receive them for every live session.
    turn_activity: struct { sid: u64, line: []u8 },
    turn_usage_credits: struct { sid: u64, active: bool },
    turn_guest_pid: struct { sid: u64, pid: u32 },
    turn_phase: struct { sid: u64, phase: proto.TurnPhase, started_at_ms: i64 },
    /// A tool call needs a client decision; fan out approval_request and
    /// flip session status to awaiting_approval. Line pre-encoded.
    turn_awaiting: struct { sid: u64, line: []u8 },
    /// The gate resolved; session status back to running.
    turn_resumed: struct { sid: u64 },
    /// Model catalog fetched by a worker thread (registry-form ids plus
    /// normalized pricing; id allocations are dispatcher-owned on receipt).
    catalog_ready: struct { models: []CatalogModel, err: ?anyerror = null },
    /// An MCP server said its tools changed (mcp.ChangeHook, any thread).
    mcp_tools_changed: struct { name: []u8 },
    recap_ready: RecapResult,
    git_ready: *GitResult,
    plugin_ready: *PluginJob,
    /// An MCP login reached its sign-in URL, or ended. The job stays owned
    /// by `mcp_logins` until its `mcp_login_done` is handled.
    mcp_login_url: *mcp_login.Job,
    mcp_login_done: *mcp_login.Job,
    /// Turn thread → dispatcher completion. final_text and err_text are
    /// separately owned because child task results serialize both fields.
    turn_done: struct { sid: u64, interrupted: bool, round_budget_reached: bool, err_text: ?[]u8, final_text: ?[]u8, tokens_in: u64, tokens_out: u64 },
    /// A kept guest turn stopped being followed: it runs on for the next
    /// daemon, which replays its journal (handover).
    turn_detached: struct { sid: u64 },
    /// A cost report for this client, encoded (or an error line).
    cost_report_done: struct { client_id: u64, line: []u8 },
    /// Parent turn thread → dispatcher. All strings are gpa-owned; `future`
    /// points into the parked parent turn's stack until resolve().
    child_start: ChildStart,
    /// A worker's message for one client, encoded (gpa-owned), such as a
    /// voice model download's progress.
    client_line: struct { client_id: u64, line: []u8 },
    /// A voice worker finished: its thread is joined and `line` (gpa-owned,
    /// encoded) goes to the client that asked.
    voice_done: struct { client_id: u64, line: []u8, setup: bool },
    /// Shell reader thread → dispatcher. `bytes` gpa-owned.
    shell_output: struct { shell_id: u64, bytes: []u8 },
    shell_exited: struct { shell_id: u64, status: shell_pty.Status },
    /// The shell's output went quiet: time to save its state.
    shell_settled: struct { shell_id: u64 },
    /// Graceful handover (handover.zig), outgoing side. The daemon-side
    /// build finished; `err` (gpa-owned) says why it failed.
    handover_built: struct { failed: bool, msg: ?[]u8 = null },
    /// Shell readers stopped; every earlier shell_output is mirrored.
    handover_snapshot,
    /// The successor reported; `text` (gpa-owned) is the token or message.
    handover_report: struct { kind: enum { ready, arrived, failed }, text: []u8 },
    /// The successor's control channel closed.
    handover_closed,
    /// Moved clients had their time to arrive.
    handover_deadline,
    /// Incoming side: the predecessor freed the web port, or is gone.
    handover_command: enum { web_released, done },
    shutdown,
};

/// A graceful handover this daemon is making to a successor; dispatcher-owned
/// apart from the control reader's atomics.
const Outgoing = struct {
    phase: enum { building, quiescing, snapshotting, starting, moving, finishing },
    requester: u64,
    force: bool,
    build_thread: ?std.Thread = null,
    control_fd: std.posix.fd_t = -1,
    child: ?std.process.Child = null,
    reader: ?std.Thread = null,
    /// When moved clients stop being waited for (ms, awake clock); 0 = no
    /// deadline yet. Read by the control reader thread.
    deadline_ms: std.atomic.Value(i64) = .init(0),
    /// Wakes the control reader to notice a new deadline.
    wake: [2]std.posix.fd_t = .{ -1, -1 },
    pending: handover.Pending = .{},

    /// Past quiescing: the successor owns (or is taking) the store.
    fn frozen(self: *const Outgoing) bool {
        return switch (self.phase) {
            .building, .quiescing => false,
            else => true,
        };
    }
};

/// A voice setup on the daemon's machine for a `--remote` client; owned by
/// Daemon.voice_setup_job until its voice_done is handled.
const VoiceSetupJob = struct {
    daemon: *Daemon,
    client_id: u64,
    engine: voice.Engine,
    mode: voice.Mode,
    progress: voice.DownloadProgress,
    /// Last whole percent (or MiB, size unknown) reported.
    reported: u64 = std.math.maxInt(u64),

    fn run(job: *VoiceSetupJob) void {
        const d = job.daemon;
        var host_buf: [256]u8 = undefined;
        const failure: ?[]u8 = voice_host.setup(d.gpa, d.io, d.environ, Daemon.hostName(&host_buf), job.engine, job.mode, &job.progress) catch |err| blk: {
            break :blk std.fmt.allocPrint(d.gpa, "voice setup failed on the daemon's machine: {t}", .{err}) catch null;
        };
        defer if (failure) |msg| d.gpa.free(msg);
        const line = proto.encode(d.gpa, .{ .voice_setup_result = .{ .ok = failure == null, .msg = failure orelse "" } }) catch return;
        d.events.push(d.io, .{ .voice_done = .{ .client_id = job.client_id, .line = line, .setup = true } }) catch d.gpa.free(line);
    }

    /// Download progress as it lands, one message per percent.
    fn onChunk(progress: *voice.DownloadProgress) void {
        const job: *VoiceSetupJob = @fieldParentPtr("progress", progress);
        const d = job.daemon;
        const done = progress.done.load(.acquire);
        const total = progress.total.load(.acquire);
        const step = if (total > 0) done * 100 / total else done >> 20;
        if (step == job.reported) return;
        job.reported = step;
        const line = proto.encode(d.gpa, .{ .voice_setup_progress = .{ .done = done, .total = total } }) catch return;
        d.events.push(d.io, .{ .client_line = .{ .client_id = job.client_id, .line = line } }) catch d.gpa.free(line);
    }
};

/// One `--remote` client's clip being transcribed on the daemon's machine.
const VoiceTranscribeJob = struct {
    daemon: *Daemon,
    client_id: u64,
    request_id: u64,
    audio: []u8,

    fn run(job: *VoiceTranscribeJob) void {
        const d = job.daemon;
        defer d.gpa.destroy(job);
        defer d.gpa.free(job.audio);
        const result = voice_host.transcribe(d.gpa, d.io, d.environ, job.audio);
        defer if (result == .text) d.gpa.free(result.text);
        const msg: proto.DaemonMsg = .{ .voice_transcript = .{
            .request_id = job.request_id,
            .text = if (result == .text) result.text else "",
            .err = if (result == .err) result.err else "",
        } };
        const line = proto.encode(d.gpa, msg) catch return;
        d.events.push(d.io, .{ .voice_done = .{ .client_id = job.client_id, .line = line, .setup = false } }) catch d.gpa.free(line);
    }
};

const OutboundLine = struct {
    bytes: []u8,
    seq: u64,
};

pub const Client = struct {
    id: u64,
    stream: Io.net.Stream,
    outbox: queue.Mpsc(OutboundLine),
    writer_thread: ?std.Thread = null,
    reader_thread: ?std.Thread = null,
    queued_outbox_bytes: std.atomic.Value(usize) = .init(0),
    next_outbox_seq: std.atomic.Value(u64) = .init(0),
    flushed_outbox_seq: std.atomic.Value(u64) = .init(0),
    subs: std.ArrayList(u64) = .empty, // subscribed session ids
    said_hello: bool = false,
    lifecycle_events: bool = false,
    skill_catalog: bool = false,
    /// Receives refreshed session-list snapshots without subscribing to every
    /// session's block stream (M4 multiplexer/background activity contract).
    watches_sessions: bool = false,
    /// Woken with `attention` for each new attention-log moment.
    watches_attention: bool = false,
    /// Additive catalog events are opt-in for protocol-v1 compatibility.
    watches_session_deltas: bool = false,
    /// Sent shell_list: receives shell_list_result on every change.
    watches_shells: bool = false,
    /// Sent handover_watch: moved across a graceful handover with a token.
    watches_handover: bool = false,

    fn subscribed(self: *const Client, sid: u64) bool {
        for (self.subs.items) |s| {
            if (s == sid) return true;
        }
        return false;
    }
};

/// Enough room for two maximum-sized records. A client that stops reading is
/// disconnected and replays durable blocks on reconnect instead of growing
/// daemon memory without bound.
const max_client_outbox_bytes: usize = 2 * proto.max_line_bytes;
/// Replay is bounded by bytes as well as rows. One exceptional record may
/// exceed this budget (up to the protocol line limit), but the page then ends
/// immediately so a few large pastes cannot overflow a healthy client outbox.
const max_replay_page_bytes: usize = 4 * 1024 * 1024;
/// A persisted user/steer block has more JSON envelope than its input
/// command. Keep a fixed wrapper margin so every accepted input is guaranteed
/// to remain replayable under the same protocol record limit.
const max_replayable_input_line_bytes: usize = proto.max_line_bytes - 4096;

const TaskFuture = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    done: bool = false,
    output: ?[]const u8 = null,
    output_owned: bool = true,
    status: block.ToolStatus = .err,

    fn wait(self: *TaskFuture, io: Io) tools_registry.ExecOut {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.done) self.cond.waitUncancelable(io, &self.mutex);
        return .{ .output = self.output.?, .output_owned = self.output_owned, .status = self.status };
    }

    /// Result ownership transfers to the waiting turn on success.
    fn resolve(self: *TaskFuture, io: Io, output: []const u8, owned: bool, status: block.ToolStatus) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.done) return false;
        self.output = output;
        self.output_owned = owned;
        self.status = status;
        self.done = true;
        self.cond.signal(io);
        return true;
    }
};

/// Where an agent tool's answer goes: a native turn parked on its future, or
/// the bridge connection a guest's call came in on.
const AgentReply = union(enum) {
    future: *TaskFuture,
    client: struct { client_id: u64, request_id: u64 },
};
/// wait_for_session: `caller` waits for `target`'s turn to end.
const AgentWait = struct { caller: u64, target: u64, reply: AgentReply };
const AgentResult = struct { text: []const u8, status: block.ToolStatus = .ok, parked: bool = false };

const BridgeTaskSlot = struct {
    done: bool = false,
    output: ?[]const u8 = null,
    output_owned: bool = true,
    status: block.ToolStatus = .ok,
};

/// One parked `task` or `task_batch` call from a guest session's MCP bridge.
/// Dispatcher-owned: created in runBridgeTask, filled as children complete,
/// replied and freed when `remaining` reaches zero (or dropped on disconnect).
const BridgeTaskBatch = struct {
    caller_sid: u64,
    reply: AgentReply,
    is_batch: bool,
    slots: []BridgeTaskSlot,
    remaining: usize,

    pub fn deinit(self: *BridgeTaskBatch, gpa: std.mem.Allocator) void {
        for (self.slots) |slot| if (slot.output) |output| if (slot.output_owned) gpa.free(output);
        gpa.free(self.slots);
        gpa.destroy(self);
    }
};

const TaskWaiter = union(enum) {
    future: *TaskFuture,
    bridge: struct { batch: *BridgeTaskBatch, index: usize },
};

/// A Claude Code permission prompt parked on the approval bar, keyed by the
/// same approval_id namespace the native gate uses so `approve` answers both.
const CcPending = struct { approval_id: u64, client_id: u64 };

fn shouldAutoArchiveChild(kind: proto.SessionKind, interrupted: bool, err_text: ?[]const u8) bool {
    return kind != .root and !interrupted and err_text == null;
}

fn shouldAutoContinueRoundBudget(
    kind: proto.SessionKind,
    round_budget_reached: bool,
    interrupted: bool,
    err_text: ?[]const u8,
    reboot_pending: bool,
) bool {
    return kind == .root and round_budget_reached and !interrupted and err_text == null and !reboot_pending;
}

pub const Session = struct {
    id: u64,
    parent_sid: ?u64 = null,
    kind: proto.SessionKind = .root,
    parent_block_id: ?u64 = null,
    max_rounds: u32 = 128,
    archived: bool = false,
    title_state: TitleState = .none,
    model: []u8, // gpa-owned
    effort: proto.ReasoningEffort = .auto,
    cwd: []u8, // gpa-owned
    plan_mode: bool = false,
    state: proto.SessionState = .idle,
    turn_thread: ?std.Thread = null,
    cancel: std.atomic.Value(bool) = .init(false),
    pause_requested: std.atomic.Value(bool) = .init(false),
    /// The kept guest of the running turn, if any: a handover detaches it.
    kept_slot: loop.kept.Slot = .{},
    /// Handing over: this session's kept turn is being detached, not paused.
    detaching: bool = false,
    /// Its kept turn detached: the guest runs on for the successor.
    handed_over: bool = false,
    /// Dispatcher-owned phase, including cancellation diagnostics.
    phase: std.atomic.Value(u8) = .init(@backingInt(proto.TurnPhase.idle)),
    turn_started_at_ms: std.atomic.Value(i64) = .init(0),
    phase_started_at_ms: std.atomic.Value(i64) = .init(0),
    cancel_requested_at_ms: i64 = 0,
    cancel_requests: u32 = 0,
    /// Approval mode: set at creation (headless "auto" vs interactive),
    /// switchable per session via /permissions (session_set_approvals).
    approval_mode: approval.Mode = .default,
    /// Atomic mirror of approval_mode for the RUNNING turn thread; updated
    /// together with it so /permissions applies mid-turn.
    approval_mode_live: std.atomic.Value(u8) = .init(@backingInt(approval.Mode.default)),
    /// maxInt inherits the turn’s configured default; zero disables its deadline.
    guest_max_runtime_live: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    /// Claude Code guest autocompact threshold in tokens; maxInt uses the
    /// configured default, 0 leaves it to the guest. Read per invocation.
    guest_autocompact_live: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    /// Agent-to-agent hops behind the current turn: 0 when a human started
    /// or steered it, else the hop count of the message that started it. A
    /// message this session's agent sends is one hop more (sessions.max_hops),
    /// or one more than agent_hops_from when it goes back to a sender.
    agent_hops: u8 = 0,
    /// Dispatcher-only. Per session that messaged this one during the
    /// current turn, the highest hop it sent: a message back to it goes on
    /// that chain, while messages to anyone else stay on this turn's own.
    agent_hops_from: std.AutoHashMapUnmanaged(u64, u8) = .empty,
    /// What has streamed of the text and the thinking being written now,
    /// sent whole to a client that subscribes mid-stream (dispatcher-only).
    live_text: std.ArrayList(u8) = .empty,
    live_reasoning: std.ArrayList(u8) = .empty,
    /// Kernel shell sandbox + prompt-free shell execution (/sandbox).
    /// Seeded from cfg.permissions_enabled; effective only with a verified
    /// backend. In-memory: a daemon restart returns the
    /// session to the configured default.
    sandbox_enabled: bool = false,
    /// Per-session gate for the daemon-global managed-tool hostname policy.
    /// A restart restores the default: enabled when blocking rules loaded.
    network_filtering_enabled: bool = false,
    /// Claude Code's latest structured overage signal. Ephemeral: the guest
    /// reports it again when rate-limit state changes.
    usage_credits: std.atomic.Value(bool) = .init(false),
    /// The guest server process serving the running turn (`muse serve`);
    /// 0 when none runs.
    guest_pid: std.atomic.Value(u32) = .init(0),
    /// Latest complete delegated-guest activity snapshot. The turn thread
    /// replaces it under the mutex; subscribers read it for reconnects.
    guest_activity_mutex: Io.Mutex = .init,
    guest_activity_arena: ?std.heap.ArenaAllocator = null,
    guest_activity: []const proto.GuestActivity = &.{},
    /// Gate the turn thread parks on for `ask` decisions.
    gate: approval.Gate = .{},
    /// Gate the turn thread parks on for ask_user questions.
    question_gate: approval.QuestionGate = .{},
    /// One parked bridge ask_user question (cc_question), mirroring cc_pending.
    cc_question_pending: ?CcPending = null,
    /// Complete encoded approval_request retained while the gate is armed.
    /// Dispatcher-owned; reconnecting subscribers/watchers receive this exact
    /// actionable state instead of only an unexplained awaiting status.
    pending_approval_line: ?[]u8 = null,
    /// One parked Claude Code bridge prompt (cc_approval): the bridge client
    /// waiting for its cc_approval_result. Dispatcher-owned. The bridge
    /// serializes prompts, so one slot per session is an invariant, not a
    /// queue that can overflow.
    cc_pending: ?CcPending = null,
    /// Time parked on the user (bridge prompts here, native guest approvals
    /// in loop.resolveGuestApproval); guest run ceilings exclude it.
    park_clock: approval.ParkClock = .{},
    /// L1 prune frontier (context.zig): tool_results with seq < this are
    /// stubbed at assembly. Advanced by the turn thread, read by it only —
    /// but stored here so it survives across turns. In-memory only: after a
    /// daemon restart pruning re-derives from scratch (worst case: one
    /// slightly-fatter first request).
    prune_frontier: u64 = 0,
    /// Last estimated assembled context size (tokens), for status display;
    /// for a guest, the prompt size of its latest model call.
    context_used: std.atomic.Value(u64) = .init(0),
    /// A guest's context window as it reports it; 0 until it has.
    guest_context_limit: std.atomic.Value(u64) = .init(0),
    /// Queued mid-turn steer texts (gpa-owned), drained by poll_steer.
    steer_queue: std.ArrayList(proto.QueuedInput) = .empty,
    /// Guarded by steer_mutex. Inputs a turn took from steer_queue whose
    /// steer block has not appeared yet, oldest first (`sent` set). Claude
    /// Code reads its stdin only between steps, so this can last minutes.
    steer_sent: std.ArrayList(proto.QueuedInput) = .empty,
    /// Guarded by steer_mutex. A turn closes this atomically with observing
    /// an empty queue, so dispatcher input can never be acknowledged into the
    /// final-poll/turn-done gap. Compact and handover operations leave it off.
    steer_accepting: bool = false,
    steer_mutex: Io.Mutex = .init,
    /// Non-null only while a task child is running for a parked parent call.
    task_waiter: ?TaskWaiter = null,
    /// session_kill releases the in-memory object after its active turn has
    /// acknowledged cancellation. Durable state remains reloadable.
    evict_when_idle: bool = false,
    /// Native→guest `/model` while a handover summary is being written.
    /// Applied on turn_done (success, fail, or interrupt) so the next turn
    /// is guest. Dispatcher-owned.
    pending_guest_model: ?[]u8 = null,

    /// After a model switch a guest's reported window no longer applies; with
    /// none, broadcastMeta shows no guest gauge until the new model reports.
    /// A native model re-estimates context_used on its next round.
    pub fn forgetContext(self: *Session) void {
        self.guest_context_limit.store(0, .release);
    }

    /// The gauge as persisted: unknown (null) where nothing was measured.
    fn storedContext(self: *const Session) store_mod.Store.SessionContext {
        const used = self.context_used.load(.acquire);
        const limit = self.guest_context_limit.load(.acquire);
        return .{ .used = if (used > 0) used else null, .guest_limit = if (limit > 0) limit else null };
    }

    /// A human or a message starts the turn's chain at `hops`; what earlier
    /// senders were owed belonged to the chain before.
    pub fn startAgentChain(self: *Session, hops: u8) void {
        self.agent_hops = hops;
        self.agent_hops_from.clearRetainingCapacity();
    }
};

// ---------------------------------------------------------------- daemon --

pub const Daemon = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    store: store_mod.Store,
    cfg: config.Config,
    phone_push: ?*mobile_push.Worker = null,
    web_service: ?*web_service_mod.Service = null,
    /// LAN discovery (Bonjour); set while advertising so session-count changes update the record.
    advertiser: ?*discovery.Advertiser = null,
    presence: mobile_presence.Shared = .{},
    extensions: *extensions.Runtime,
    /// A successful `/mcp reload` owns the newly read config here because the
    /// replacement extension registry references its strings. The startup
    /// config remains owned by serve's outer scope.
    extension_config: ?config.Loaded = null,
    network: network_policy.Policy,
    /// Shared std.http connection pool. Requests are turn-thread-owned while
    /// idle HTTP/TLS connections remain warm across turns.
    http_pool: http.Pool,
    /// Optional OTLP worker. It drains durable telemetry with a separate
    /// persistent HTTP pool and is stopped before the store closes.
    otel_exporter: ?*otel.Exporter = null,
    /// Last /otel set (or startup env) endpoint/headers, gpa-owned: what
    /// /otel on resumes from after an /otel off pause in the same daemon
    /// lifetime. The credentials file is the durable copy; this mirror
    /// exists because self.environ must not be mutated while turn threads
    /// read it for spawns.
    otel_saved: struct {
        endpoint: []u8 = &.{},
        traces_endpoint: []u8 = &.{},
        headers: []u8 = &.{},
    } = .{},
    sandbox_backend: sandbox.Backend = .unavailable,
    /// Non-null exactly when sandbox_backend is .seatbelt: the profile's
    /// protected-read denials are parameterized on these roots.
    protected_roots: ?sandbox.ProtectedRoots = null,
    events: queue.Mpsc(Event),
    /// MCP servers whose tools changed, re-listed once no turn runs.
    mcp_stale: std.ArrayList([]u8) = .empty,
    clients: std.AutoHashMapUnmanaged(u64, *Client) = .empty,
    /// Client registry lock: both the accept path (add) and dispatcher
    /// (lookup/remove) touch the registry. Values are only *mutated* by
    /// their owning threads per the rules above.
    clients_mutex: Io.Mutex = .init,
    /// Protected by clients_mutex. Prevents an accept already in flight from
    /// registering after shutdown has begun draining the registry.
    accepting_clients: bool = true,
    sessions: std.AutoHashMapUnmanaged(u64, *Session) = .empty,
    /// Experimental `!!` shell tabs; they outlive the clients viewing them.
    /// Dispatcher-owned.
    shells: std.AutoHashMapUnmanaged(u64, *shell_host.Host) = .empty,
    next_shell_id: u64 = 1,
    /// Agents waiting on another session's turn (wait_for_session).
    /// Dispatcher-owned.
    agent_waits: std.ArrayList(AgentWait) = .empty,
    /// Guest MCP bridge `task` / `task_batch` calls waiting on child turns.
    /// Dispatcher-owned.
    bridge_tasks: std.ArrayList(*BridgeTaskBatch) = .empty,
    /// Held while any session is running a turn (macOS: prevents idle system
    /// sleep; elsewhere a no-op). Dispatcher-owned, synced after every event.
    sleep_assertion: power.SleepAssertion = .{},
    next_client_id: u64 = 1,
    running: std.atomic.Value(bool) = .init(true),
    /// Write end of the accept loop's wake pipe (-1 without one). Shutdown
    /// wakes accept through it rather than only by connecting to the socket
    /// path, which may be gone or belong to another daemon by then.
    accept_wake_write: std.atomic.Value(i32) = .init(-1),
    /// /reboot in flight: client id awaiting the coordinated shutdown.
    /// The daemon quiesces (waits for turns to reach done) then acks + exits.
    pending_reboot: ?u64 = null,
    reboot_suspend: bool = false,
    /// A graceful handover to a successor in progress (handover.zig).
    outgoing: ?*Outgoing = null,
    /// The accept loop leaves the listening socket alone: the successor
    /// accepts on it now (or is about to).
    handing_over: std.atomic.Value(bool) = .init(false),
    /// The successor took over. Cleanup leaves the socket, the lock, the
    /// shells and the store to it.
    handed_over: bool = false,
    /// The listening socket's descriptor, for a handover to pass on.
    listen_fd: std.posix.fd_t = -1,
    /// Incoming side: the predecessor's control channel, open until it says
    /// done. Arrivals are reported on it.
    predecessor_fd: std.posix.fd_t = -1,
    predecessor_reader: ?std.Thread = null,
    /// Incoming side: the web companion starts once the predecessor's has
    /// released the port.
    web_deferred: bool = false,
    /// Set when reboot cleanup retires the listener before closing clients.
    /// The final cleanup tail must not unlink a replacement daemon's socket.
    socket_retired: bool = false,
    /// Coordinated reboot delays opening the replacement gate until workers
    /// and shared resources are gone. Client EOF is emitted only afterward.
    rebooting: bool = false,
    /// Advisory lock held for the public socket's lifetime. A crash releases
    /// it in the kernel; coordinated reboot releases it after worker teardown
    /// and immediately before client EOF permits replacement autostart.
    instance_lock: ?Io.File = null,
    /// Absolute path to this marlin binary (gpa-owned), handed to delegated
    /// Claude Code sessions so their permission bridge can call back here.
    marlin_exe: ?[:0]u8 = null,
    /// Where kept guest turns journal (guest/keeper.zig): `<state>/g`, beside
    /// the store. Null runs guests as this daemon's children.
    keeper_root: ?[]u8 = null,
    /// mtime (ms) of that binary CAPTURED AT STARTUP — after an on-disk
    /// rebuild it still describes the running build, which is exactly what
    /// lets clients detect a stale daemon. 0 when unknown.
    exe_mtime_ms: i64 = 0,
    started_at_ms: i64 = 0,
    /// Secret values this process holds (slice gpa-owned; values reference
    /// the daemon environ), redacted from tool output at capture time.
    secrets: []const permissions.Secret = &.{},
    /// Model catalog cache (registry-form ids and normalized pricing,
    /// gpa-owned). Refreshed at most once per catalog_ttl_ms; fetch runs on a
    /// worker thread.
    catalog: std.ArrayList(CatalogModel) = .empty,
    catalog_fetched_at: i64 = 0,
    catalog_fetching: bool = false,
    catalog_waiters: std.ArrayList(u64) = .empty,
    catalog_cancel: std.atomic.Value(bool) = .init(false),
    catalog_thread: ?std.Thread = null,
    /// The running `diagnostics --cost` scan; one at a time.
    cost_thread: ?std.Thread = null,
    plugin_thread: ?std.Thread = null,
    mcp_logins: std.ArrayList(*mcp_login.Job) = .empty,
    plugin_cancel: std.atomic.Value(bool) = .init(false),
    git_thread: ?std.Thread = null,
    git_cancel: std.atomic.Value(bool) = .init(false),
    git_cache: std.ArrayList(GitResult) = .empty,
    recap_thread: ?std.Thread = null,
    /// Dictation for `--remote` clients (voice_host.zig): one setup and one
    /// transcription at a time, each on its own worker.
    voice_setup_job: ?*VoiceSetupJob = null,
    voice_setup_thread: ?std.Thread = null,
    voice_transcribe_thread: ?std.Thread = null,
    recap_cancel: std.atomic.Value(bool) = .init(false),
    recap_cache: std.ArrayList(RecapResult) = .empty,

    const catalog_ttl_ms: i64 = 60 * 60 * 1000; // 1h

    // ------------------------------------------------------------- serve --

    pub fn serve(
        gpa: std.mem.Allocator,
        io: Io,
        environ: *std.process.Environ.Map,
        ready_pipe: ?Io.File,
        /// Started by a running daemon as its successor (handover.zig): the
        /// control channel, with the state to adopt as its first line.
        handover_fd: ?std.posix.fd_t,
    ) !void {
        // The daemon must survive its spawning terminal: autostart puts us in
        // our own process group, and we ignore SIGHUP for the case where the
        // user runs `marlin daemon` in a terminal that later goes away.
        ignoreSighup();
        const startup_began_ms = nowMs(io);

        // A successor adopts its predecessor's listener, lock and shells
        // instead of making its own. Until it reports ready, any failure is
        // reported back and the predecessor carries on.
        var incoming_reader: ?handover.LineReader = if (handover_fd) |fd| .{ .fd = fd } else null;
        var incoming_reader_moved = false;
        defer if (incoming_reader) |*reader| if (!incoming_reader_moved) reader.deinit(gpa);
        var incoming: ?std.json.Parsed(handover.State) = null;
        defer if (incoming) |*parsed| parsed.deinit();
        var ready_reported = false;
        // The error itself reaches the log on the way out of main.
        errdefer if (handover_fd) |fd| if (!ready_reported)
            handover.send(gpa, fd, handover.Report{ .failed = .{ .msg = "startup failed; see the daemon log" } }) catch {};
        if (handover_fd) |fd| {
            setCloseOnExec(fd) catch {};
            incoming = try handover.readState(gpa, &incoming_reader.?);
            // e2e: a successor that fails before it is ready.
            if (environ.get("MARLIN_TEST_HANDOVER_FAIL") != null) return error.HandoverTestFailure;
            // Inherited across exec; they must not cross the next one.
            setCloseOnExec(incoming.?.value.listen_fd) catch {};
            setCloseOnExec(incoming.?.value.lock_fd) catch {};
        }

        // Serialize startup before touching the database or stale socket.
        // The lock file may remain on disk; ownership is the kernel lock, so
        // crashes cannot strand it and a loser can never unlink a live socket.
        const sock_path = try proto.socketPath(gpa, environ);
        defer gpa.free(sock_path);
        if (std.fs.path.dirname(sock_path)) |dir| {
            Io.Dir.cwd().createDirPath(io, dir) catch {};
        }
        const lock_path = try std.fmt.allocPrint(gpa, "{s}.lock", .{sock_path});
        defer gpa.free(lock_path);
        // A successor holds its predecessor's lock: the same open file, so
        // the lock never lapses between them.
        var instance_lock = if (incoming) |state| handover.file(state.value.lock_fd) else try acquireInstanceLock(io, lock_path);
        var lock_moved = false;
        defer if (!lock_moved) instance_lock.close(io);

        const db_path = try store_mod.defaultDbPath(gpa, io, environ);
        defer gpa.free(db_path);
        var opened_store = try store_mod.Store.open(gpa, db_path);
        var store_moved = false;
        errdefer if (!store_moved) opened_store.close();
        // Provider streams are not resumable across daemon death. Keep their
        // durable session hierarchy and mark the abandoned lifecycle honestly.
        try opened_store.recoverInterruptedSessions();
        try opened_store.recoverInterruptedTelemetry(nowMs(io));

        var loaded_config = try config.load(gpa, io, environ);
        defer loaded_config.deinit();
        const cfg = loaded_config.value;
        const extensions_began_ms = nowMs(io);
        const extension_runtime = try extensions.Runtime.init(gpa, io, cfg, environ);
        const extensions_ms = nowMs(io) - extensions_began_ms;
        var extension_transferred = false;
        defer if (!extension_transferred) extension_runtime.deinit();
        const network = network_policy.Policy.init(gpa, io, environ, .{
            .blocklists = cfg.network_blocklists,
            .allow = cfg.network_allow,
            .deny = cfg.network_deny,
        });
        // Needed before the sandbox probe: the Landlock wrapper and the
        // Claude Code permission bridge both spawn this binary by path.
        const marlin_exe: ?[:0]u8 = std.process.executablePathAlloc(io, gpa) catch null;
        const exe_mtime_ms: i64 = blk: {
            const exe = marlin_exe orelse break :blk 0;
            const st = Io.Dir.cwd().statFile(io, exe, .{}) catch break :blk 0;
            break :blk @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
        };

        var probe_environ: ?std.process.Environ.Map = null;
        defer if (probe_environ) |*env| env.deinit();
        // Probe unconditionally: the canary is cheap, and a verified backend
        // is what lets /sandbox enable enforcement later without re-probing.
        // cfg.permissions_enabled only seeds each session's default.
        var sandbox_backend: sandbox.Backend = blk: {
            probe_environ = permissions.toolEnvironment(gpa, environ) catch break :blk .unavailable;
            break :blk sandbox.verify(gpa, io, &probe_environ.?, marlin_exe);
        };

        // A verified backend without resolvable protected roots cannot honor
        // the protected-path contract, so it must not claim enforcement.
        var protected_roots: ?sandbox.ProtectedRoots = null;
        defer if (protected_roots) |*roots| roots.deinit(gpa);
        protected_roots = sandbox.resolveProtectedRoots(gpa, io, environ) catch null;
        if (protected_roots == null) sandbox_backend = .unavailable;
        std.log.info("shell sandbox {s}; new sessions {s}", .{
            switch (sandbox_backend) {
                .seatbelt => @as([]const u8, "verified (seatbelt)"),
                .landlock => "verified (landlock)",
                .unavailable => "unavailable",
            },
            if (cfg.permissions_enabled and sandbox_backend != .unavailable)
                @as([]const u8, "run workspace shell without prompts")
            else
                "keep per-call shell approvals",
        });
        std.log.info("network filtering {s}: {d} rules from {d} feeds (managed tools only)", .{
            if (network.isActive()) @as([]const u8, "active") else "inactive",
            network.ruleCount(),
            network.feedCount(),
        });

        var self = Daemon{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .store = opened_store,
            .cfg = cfg,
            .extensions = extension_runtime,
            .network = network,
            .http_pool = try http.Pool.init(gpa, io, environ),
            .sandbox_backend = sandbox_backend,
            .protected_roots = protected_roots,
            .events = queue.Mpsc(Event).init(gpa),
            .instance_lock = instance_lock,
            // Delegated Claude Code sessions spawn `<marlin> cc_approve` as
            // their permission bridge; an unresolvable path just means the
            // bridge stays unwired (headless prompts auto-deny as before).
            .marlin_exe = marlin_exe,
            .keeper_root = if (marlin_exe != null) keeperRoot(gpa, db_path) else null,
            .exe_mtime_ms = exe_mtime_ms,
            .started_at_ms = startup_began_ms,
            // Secret values this process holds, for capture-time redaction
            // of tool output before it reaches the append-only store.
            .secrets = permissions.collectSecrets(gpa, environ) catch &.{},
        };
        extension_transferred = true;
        defer {
            self.extensions.deinit();
            if (self.extension_config) |*loaded| loaded.deinit();
        }
        lock_moved = true;
        defer self.releaseInstanceLock();
        store_moved = true;
        defer self.store.close();
        defer self.events.deinit();
        defer if (self.marlin_exe) |exe| gpa.free(exe);
        defer if (self.keeper_root) |root| gpa.free(root);
        defer if (self.secrets.len > 0) gpa.free(self.secrets);
        defer self.network.deinit();

        // A successor accepts on its predecessor's socket: connections never
        // find nobody listening. Otherwise the instance lock makes any socket
        // file provably stale.
        var server: Io.net.Server = if (incoming) |state| .{
            .socket = .{ .handle = state.value.listen_fd, .address = .{ .ip4 = .loopback(0) } },
            .options = if (Io.net.Server.AcceptOptions != void) .{ .mode = .stream, .protocol = null },
        } else listen: {
            Io.Dir.cwd().deleteFile(io, sock_path) catch {};
            const ua = try Io.net.UnixAddress.init(sock_path);
            const listening = try ua.listen(io, .{});
            // Belt-and-braces: unix sockets are also protected by the parent dir.
            posixChmod600(sock_path);
            break :listen listening;
        };
        defer server.deinit(io);
        self.listen_fd = server.socket.handle;

        // Startup is measured, not asserted: extensions (skills + MCP
        // discovery) are the dominant term and the one that grows with config.
        std.log.info("marlind listening on {s} (startup {d} ms, extensions {d} ms)", .{
            sock_path,
            nowMs(io) - startup_began_ms,
            extensions_ms,
        });
        // Signal readiness (autostart handshake): write one byte. When the
        // pipe is our own stdout (`--ready-stdout`) it stays open — closing
        // fd 1 would let a later open() reuse it for something stdout-ish.
        if (ready_pipe) |p| {
            var wb: [1]u8 = .{'R'};
            var w = p.writer(io, &.{});
            _ = w.interface.writeAll(&wb) catch {};
            w.interface.flush() catch {};
            if (p.handle != Io.File.stdout().handle) p.close(io);
        }

        self.otel_exporter = otel.Exporter.start(gpa, io, &self.store, environ) catch |err| blk: {
            std.log.warn("OTLP exporter disabled: {t}", .{err});
            break :blk null;
        };
        self.saveOtelConfig(
            environ.get("OTEL_EXPORTER_OTLP_ENDPOINT") orelse "",
            environ.get("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") orelse "",
            environ.get("OTEL_EXPORTER_OTLP_HEADERS") orelse "",
        );
        errdefer if (self.otel_exporter) |exporter| {
            exporter.deinit();
            self.otel_exporter = null;
        };
        if (self.otel_exporter) |exporter| {
            exporter.activate();
            std.log.info("OTLP trace export enabled", .{});
        }

        var phone_push = mobile_push.Worker.init(gpa, io, environ, self.marlin_exe orelse "");
        defer phone_push.deinit();
        if (cfg.web_push) {
            phone_push.presence = &self.presence;
            try phone_push.start();
            self.phone_push = &phone_push;
        }

        // LAN discovery: advertise `_marlin._tcp` through the system responder
        // so `marlin discover` elsewhere lists this daemon. Visibility only —
        // attaching is still ssh. e2e daemons run with MARLIN_DISCOVERY=0.
        var advertiser = discovery.Advertiser{};
        defer advertiser.stop();
        if (cfg.discovery_enabled and discovery.supported) {
            const user = environ.get("USER") orelse "";
            if (advertiser.start(io, build_options.version, user, self.advertisedSessionCount())) {
                self.advertiser = &advertiser;
            } else |err| std.log.warn("discovery: not advertising: {t}", .{err});
        }

        var companion = web_service_mod.Service{ .gpa = gpa, .io = io, .environ = environ, .exe = self.marlin_exe orelse "", .port = cfg.web_port, .hosts = cfg.web_hosts };
        defer companion.stop();
        // Registered even while disabled so /web enable can start it later.
        if (self.marlin_exe != null) self.web_service = &companion;
        if (cfg.web_enabled and self.marlin_exe != null) {
            // A successor's companion waits for the predecessor's to free the port.
            if (incoming != null) self.web_deferred = true else companion.start() catch |err| {
                std.log.warn("cannot start companion: {t}", .{err});
            };
        }

        var accept_wake_fds: [2]std.posix.fd_t = undefined;
        const accept_wake: ?[2]std.posix.fd_t = wake: {
            if (builtin.os.tag == .windows or std.c.pipe(&accept_wake_fds) != 0) break :wake null;
            setCloseOnExec(accept_wake_fds[0]) catch {};
            setCloseOnExec(accept_wake_fds[1]) catch {};
            break :wake accept_wake_fds;
        };
        defer if (accept_wake) |fds| {
            self.accept_wake_write.store(-1, .release);
            _ = std.c.close(fds[1]);
            _ = std.c.close(fds[0]);
        };
        if (accept_wake) |fds| self.accept_wake_write.store(@intCast(fds[1]), .release);

        if (incoming) |state| self.adoptShells(state.value.shells, state.value.next_shell_id);

        // Dispatcher thread: consumes events, owns all state.
        const dispatcher = try std.Thread.spawn(.{}, dispatchLoop, .{&self});

        // SIGTERM/SIGINT shut down gracefully (socket removed, store closed)
        // instead of dying mid-write. Watcher exits when the pipe closes.
        var pipe_fds: [2]std.posix.fd_t = undefined;
        const shutdown_pipe: ?[2]std.posix.fd_t = pipe: {
            if (builtin.os.tag == .windows or std.c.pipe(&pipe_fds) != 0) break :pipe null;
            errdefer {
                _ = std.c.close(pipe_fds[0]);
                _ = std.c.close(pipe_fds[1]);
            }
            // Extensions may spawn at any later point (/mcp reload). Neither
            // end of the signal pipe may cross exec: an inherited write end
            // prevents EOF and deadlocks serve() while joining its watcher.
            try setCloseOnExec(pipe_fds[0]);
            try setCloseOnExec(pipe_fds[1]);
            break :pipe pipe_fds;
        };
        var watcher: ?std.Thread = null;
        // Teardown order is load-bearing (defers run LIFO): close the WRITE
        // end first — that EOFs a watcher that never got a signal byte — THEN
        // join it, THEN close the read end. Joining before the write-end
        // close deadlocks serve() forever on protocol shutdown/reboot (the
        // watcher sits in read(2)), leaving a zombie daemon after every !rb;
        // and closing the read end does not wake a blocked read(2) on macOS.
        defer if (shutdown_pipe) |fds| {
            _ = std.c.close(fds[0]);
        };
        defer if (watcher) |w| w.join();
        defer if (shutdown_pipe) |fds| {
            shutdown_pipe_write.store(-1, .release);
            _ = std.c.close(fds[1]); // EOF wakes the watcher so it can exit
        };
        if (shutdown_pipe) |fds| {
            installShutdownSignals(fds[1]);
            watcher = std.Thread.spawn(.{}, ShutdownWatcher.run, .{ShutdownWatcher{
                .daemon = &self,
                .read_fd = fds[0],
            }}) catch null;
        }

        if (handover_fd) |fd| {
            handover.send(gpa, fd, handover.Report{ .ready = .{} }) catch |err|
                std.log.warn("handover: could not report ready: {t}", .{err});
            ready_reported = true;
            std.log.info("took over from pid {d}", .{incoming.?.value.predecessor_pid});
            self.predecessor_fd = fd;
            if (std.Thread.spawn(.{}, readPredecessor, .{ &self, incoming_reader.? })) |thread| {
                self.predecessor_reader = thread;
                incoming_reader_moved = true;
            } else |_| self.events.push(io, .{ .handover_command = .done }) catch {};
        }

        // Accept loop (main thread). Exits when shutdown writes the wake
        // pipe (or, without one, when its nudge connection arrives).
        while (true) {
            if (accept_wake) |fds| {
                // Mid-handover the successor accepts: leave the socket alone
                // (a negative fd is ignored by poll).
                const listening = !self.handing_over.load(.acquire);
                var ready = [_]std.c.pollfd{
                    .{ .fd = if (listening) server.socket.handle else -1, .events = std.c.POLL.IN, .revents = 0 },
                    .{ .fd = fds[0], .events = std.c.POLL.IN, .revents = 0 },
                };
                if (std.c.poll(&ready, ready.len, -1) < 0) continue; // EINTR
                if (!self.running.load(.acquire)) break;
                if (ready[1].revents != 0) {
                    // A nudge: look again at running and handing_over.
                    var drained: [64]u8 = undefined;
                    _ = std.c.read(fds[0], &drained, drained.len);
                    continue;
                }
                if (ready[0].revents == 0 or !listening) continue;
            }
            const stream = server.accept(io) catch break;
            if (!self.running.load(.acquire)) {
                stream.close(io);
                break;
            }
            self.spawnClient(stream) catch |e| {
                std.log.warn("client setup failed: {t}", .{e});
                stream.close(io);
            };
        }

        self.events.close(io);
        dispatcher.join();
    }

    fn spawnClient(self: *Daemon, stream: Io.net.Stream) !void {
        const client = try self.gpa.create(Client);
        client.* = .{
            .id = self.next_client_id,
            .stream = stream,
            .outbox = queue.Mpsc(OutboundLine).init(self.gpa),
        };
        self.next_client_id += 1;
        client.writer_thread = std.Thread.spawn(.{}, clientWriter, .{ self, client }) catch |err| {
            client.outbox.deinit();
            self.gpa.destroy(client);
            return err;
        };

        // Publish only once the writer exists, and start the reader while the
        // registry lock prevents shutdown from freeing this client. A fast
        // hello may queue immediately; lookup waits for this lock to release.
        self.clients_mutex.lockUncancelable(self.io);
        if (!self.accepting_clients) {
            self.clients_mutex.unlock(self.io);
            self.cleanupFailedClientSetup(client);
            return error.DaemonShuttingDown;
        }
        self.clients.put(self.gpa, client.id, client) catch |err| {
            self.clients_mutex.unlock(self.io);
            self.cleanupFailedClientSetup(client);
            return err;
        };
        client.reader_thread = std.Thread.spawn(.{}, clientReader, .{ self, client }) catch |err| {
            _ = self.clients.remove(client.id);
            self.clients_mutex.unlock(self.io);
            self.cleanupFailedClientSetup(client);
            return err;
        };
        self.clients_mutex.unlock(self.io);
    }

    /// Turn session `sid` into a shell (`!!`): a login shell on a PTY in the
    /// session's cwd, with `client` attached. A session that already is a
    /// shell is attached to instead. Failures reply err with the request id.
    fn openShell(self: *Daemon, client: *Client, request_id: u64, sid: u64, geometry: shell_host.Geometry, command: ?[]const u8, follow_size: bool) !void {
        const session = (try self.getOrLoadSession(sid)) orelse {
            self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session", .request_id = request_id } });
            return;
        };
        if (self.sessionShell(sid)) |host|
            return self.attachShell(client, host, request_id, geometry, follow_size);
        if (session.state == .running or session.state == .awaiting_approval) {
            self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "the session is working; wait for its turn to finish", .request_id = request_id } });
            return;
        }
        const cwd = session.cwd;
        const path = self.environ.get("SHELL") orelse "/bin/sh";
        // A leading '-' in argv[0] asks for a login shell, as terminals do.
        const argv0 = try std.fmt.allocPrint(self.gpa, "-{s}", .{std.fs.path.basename(path)});
        defer self.gpa.free(argv0);
        var environ = try self.environ.clone(self.gpa);
        defer environ.deinit();
        try shell_env.prepare(self.gpa, &environ, shell_env.fileExists, @constCast(&self.io));
        const integration = try shell_env.integrate(self.gpa, &environ, path, shell_env.fileExists, @constCast(&self.io));

        const id = self.next_shell_id;
        self.next_shell_id += 1;
        const host = try shell_host.Host.create(self.gpa, self.io, id, sid, cwd, nowMs(self.io), geometry);
        // `!! <command>`: the same login shell, interactive so the user's
        // aliases and functions resolve, running just that; it ends with it.
        const run = if (command) |text| std.mem.trim(u8, text, " \t\r\n") else "";
        if (run.len > 0) host.ran = self.gpa.dupe(u8, run) catch |err| {
            host.destroy();
            return err;
        };
        const interactive_argv: []const []const u8 = if (integration.bash_posix) &.{ argv0, "--posix" } else &.{argv0};
        const command_argv: []const []const u8 = if (integration.bash_posix) &.{ argv0, "--posix", "-i", "-c", run } else &.{ argv0, "-i", "-c", run };
        host.start(self.io, .{
            .path = path,
            .argv = if (run.len > 0) command_argv else interactive_argv,
            .cwd = cwd,
            .environ = &environ,
            .size = shellWinsize(geometry),
        }, .{ .ctx = self, .output = onShellOutput, .exited = onShellExited, .settled = onShellSettled }) catch |err| {
            host.destroy();
            const msg = try std.fmt.allocPrint(self.gpa, "could not start a shell: {t}", .{err});
            defer self.gpa.free(msg);
            self.sendTo(client, .{ .err = .{ .code = "shell", .msg = msg, .request_id = request_id } });
            return;
        };
        self.shells.put(self.gpa, id, host) catch |err| {
            host.destroy();
            return err;
        };
        self.saveShellState(host);
        self.broadcastSessionUpsert(sid);
        // Started at the opener's size: attaching changes nothing.
        try self.attachShell(client, host, request_id, geometry, true);
        if (host.viewer(client.id)) |v| v.follow_size = follow_size;
    }

    /// The shell is over (exited, or killed): tell its viewers, record its
    /// transcript in the session, and make the session ordinary again.
    fn endShell(self: *Daemon, host: *shell_host.Host, status: shell_pty.Status) void {
        _ = self.shells.remove(host.id);
        for (host.viewers.items) |viewer| if (self.lookupClient(viewer.client_id)) |client|
            self.sendTo(client, .{ .shell_exited = .{ .shell_id = host.id, .code = status.code, .signal = status.signal } });
        const sid = host.sid;
        self.store.clearLiveShell(sid) catch |err| std.log.warn("could not clear saved shell state: {t}", .{err});
        const text = host.transcript(self.gpa, shell_transcript_max_bytes) catch null;
        const styled = host.styledTranscript(self.gpa, shell_transcript_max_bytes) catch null;
        defer if (styled) |owned| self.gpa.free(owned);
        // The block is written before the host (which owns the commands) goes.
        defer host.destroy();
        if (text) |owned| {
            defer self.gpa.free(owned);
            self.appendSessionBlock(sid, .{ .shell_transcript = .{ .text = owned, .styled = styled, .exit_code = status.code, .signal = status.signal, .ran = host.ran, .commands = host.commands.items } });
        }
        self.broadcastShellList();
        self.broadcastSessionUpsert(sid);
    }

    /// Keep the store's copy of a running shell current, so that when the
    /// daemon goes down with it (a crash, a reboot, /shutdown) the next start
    /// can show what was there and say what was running.
    fn saveShellState(self: *Daemon, host: *shell_host.Host) void {
        var command_buf: [shell_command_max_bytes]u8 = undefined;
        const command = if (host.pty) |pty| pty.foregroundCommand(&command_buf) orelse "" else "";
        const text = host.transcript(self.gpa, live_shell_max_bytes) catch return;
        defer self.gpa.free(text);
        const styled = host.styledTranscript(self.gpa, live_shell_max_bytes) catch return;
        defer self.gpa.free(styled);
        self.store.saveLiveShell(host.sid, command, text, styled) catch |err|
            std.log.warn("could not save shell state: {t}", .{err});
    }

    /// Shells the store still lists as running died with the last daemon:
    /// record each in its session the way an exit would, saying so.
    fn recoverLostShells(self: *Daemon) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const lost = self.store.liveShells(arena_state.allocator()) catch |err| {
            std.log.warn("could not read saved shell state: {t}", .{err});
            return;
        };
        for (lost) |shell| {
            // Taken over from a predecessor: still running.
            if (self.sessionShell(shell.sid) != null) continue;
            if (shell.session_exists) self.appendSessionBlock(shell.sid, .{ .shell_transcript = .{
                .text = shell.text,
                .styled = if (shell.styled.len > 0) shell.styled else null,
                .lost = true,
                .command = if (shell.command.len > 0) shell.command else null,
            } });
            self.store.clearLiveShell(shell.sid) catch |err| std.log.warn("could not clear saved shell state: {t}", .{err});
        }
    }

    /// Make `client` a viewer of `host` (resizing it to the client's
    /// `geometry` when nobody else views it) and bring it up to date with a
    /// snapshot.
    fn attachShell(self: *Daemon, client: *Client, host: *shell_host.Host, request_id: u64, geometry: shell_host.Geometry, follow_size: bool) !void {
        try host.attach(client.id);
        const v = host.viewer(client.id).?;
        v.geometry = geometry;
        v.follow_size = follow_size;
        // Looking does not take a shell from someone using it (a terminal
        // following its session into a shell the phone opened would shrink
        // the phone's screen); typing does, in shell_input.
        if (!follow_size and host.viewers.items.len == 1) self.resizeShell(host, geometry);
        self.sendTo(client, .{ .shell_opened = .{ .shell_id = host.id, .request_id = request_id, .command = host.ran } });
        try self.sendShellSnapshot(client, host);
        self.broadcastShellList();
    }

    fn sendShellSnapshot(self: *Daemon, client: *Client, host: *shell_host.Host) !void {
        const snapshot = try host.snapshot(self.gpa);
        defer self.gpa.free(snapshot);
        const encoder = std.base64.standard.Encoder;
        const encoded = try self.gpa.alloc(u8, encoder.calcSize(snapshot.len));
        defer self.gpa.free(encoded);
        self.sendTo(client, .{ .shell_snapshot = .{ .shell_id = host.id, .data_base64 = encoder.encode(encoded, snapshot) } });
    }

    /// Size the shell, telling the viewers that follow its size.
    fn resizeShell(self: *Daemon, host: *shell_host.Host, geometry: shell_host.Geometry) void {
        const before = host.geometry;
        if (std.meta.eql(before, geometry)) return; // every keystroke asks
        host.resize(geometry);
        if (host.geometry.cols == before.cols and host.geometry.rows == before.rows) return;
        for (host.viewers.items) |v| if (v.follow_size) if (self.lookupClient(v.client_id)) |viewer|
            self.sendTo(viewer, .{ .shell_resized = .{ .shell_id = host.id, .cols = host.geometry.cols, .rows = host.geometry.rows } });
    }

    /// The shell session `sid` is, if any. Shells, not session objects, hold
    /// this: an idle session is unloaded when its last viewer leaves, while
    /// its shell keeps running.
    /// The current directory of session `sid`'s live shell, if it has one.
    fn shellDir(self: *Daemon, sid: u64, buf: *[shell_pty.max_path]u8) ?[]const u8 {
        if (sid == 0) return null;
        const host = self.sessionShell(sid) orelse return null;
        const pty = host.pty orelse return null;
        return pty.currentDir(buf);
    }

    pub fn sessionShell(self: *Daemon, sid: u64) ?*shell_host.Host {
        var it = self.shells.valueIterator();
        while (it.next()) |host| if (host.*.sid == sid) return host.*;
        return null;
    }

    /// The shell, when `client` is attached to it.
    fn viewedShell(self: *Daemon, client: *Client, shell_id: u64) ?*shell_host.Host {
        const host = self.shells.get(shell_id) orelse return null;
        return if (host.viewer(client.id) != null) host else null;
    }

    /// A departing connection stops viewing; its shells keep running.
    pub fn detachClientShells(self: *Daemon, client_id: u64) void {
        var it = self.shells.valueIterator();
        while (it.next()) |host| host.*.detach(client_id);
    }

    /// Hang up a shell for everyone viewing it.
    fn closeShell(self: *Daemon, host: *shell_host.Host) void {
        self.endShell(host, .{ .signal = 1 });
    }

    fn shellListMsg(self: *Daemon, arena: std.mem.Allocator) !proto.DaemonMsg {
        const infos = try arena.alloc(proto.ShellInfo, self.shells.count());
        var it = self.shells.valueIterator();
        var i: usize = 0;
        while (it.next()) |host| : (i += 1) infos[i] = .{
            .shell_id = host.*.id,
            .title = host.*.title(),
            .cwd = host.*.cwd,
            .created_at_ms = host.*.created_at_ms,
            .viewers = @intCast(host.*.viewers.items.len),
        };
        std.sort.insertion(proto.ShellInfo, infos, {}, struct {
            fn lessThan(_: void, a: proto.ShellInfo, b: proto.ShellInfo) bool {
                return a.shell_id < b.shell_id;
            }
        }.lessThan);
        return .{ .shell_list_result = .{ .shells = infos } };
    }

    fn sendShellList(self: *Daemon, client: *Client) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        self.sendTo(client, self.shellListMsg(arena.allocator()) catch return);
    }

    fn broadcastShellList(self: *Daemon) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const line = proto.encode(arena.allocator(), self.shellListMsg(arena.allocator()) catch return) catch return;
        self.forEachClient(ShellListCtx{ .self = self, .line = line }, struct {
            fn send(ctx: ShellListCtx, client: *Client) void {
                if (client.said_hello and client.watches_shells) ctx.self.sendLine(client, ctx.line);
            }
        }.send);
    }

    const ShellListCtx = struct { self: *Daemon, line: []const u8 };

    fn shellWinsize(geometry: shell_host.Geometry) shell_pty.Winsize {
        return .{
            .cols = geometry.cols,
            .rows = geometry.rows,
            .width_px = @as(u32, geometry.cols) * geometry.cell_width,
            .height_px = @as(u32, geometry.rows) * geometry.cell_height,
        };
    }

    fn onShellOutput(ctx: *anyopaque, shell: *shell_pty.Shell, bytes: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const owned = self.gpa.dupe(u8, bytes) catch return;
        self.events.push(self.io, .{ .shell_output = .{ .shell_id = shell.id, .bytes = owned } }) catch self.gpa.free(owned);
    }

    fn onShellExited(ctx: *anyopaque, shell: *shell_pty.Shell, status: shell_pty.Status) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        self.events.push(self.io, .{ .shell_exited = .{ .shell_id = shell.id, .status = status } }) catch {};
    }

    fn onShellSettled(ctx: *anyopaque, shell: *shell_pty.Shell) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        self.events.push(self.io, .{ .shell_settled = .{ .shell_id = shell.id } }) catch {};
    }

    fn lookupClient(self: *Daemon, id: u64) ?*Client {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        return self.clients.get(id);
    }

    fn removeClient(self: *Daemon, id: u64) ?*Client {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        const c = self.clients.get(id) orelse return null;
        _ = self.clients.remove(id);
        return c;
    }

    /// Iterate clients under the registry lock, calling f for each.
    fn forEachClient(self: *Daemon, ctx: anytype, comptime f: fn (@TypeOf(ctx), *Client) void) void {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        var it = self.clients.valueIterator();
        while (it.next()) |cp| f(ctx, cp.*);
    }

    // ---------------------------------------------------------- client IO --

    /// Stop both directions before joining either thread. shutdown(2) is the
    /// cancellation mechanism for a writer blocked in write(2) and a reader
    /// blocked waiting for its next record.
    fn stopClientIo(self: *Daemon, client: *Client) void {
        client.outbox.close(self.io);
        client.stream.shutdown(self.io, .both) catch {};
        if (client.writer_thread) |thread| {
            thread.join();
            client.writer_thread = null;
        }
        if (client.reader_thread) |thread| {
            thread.join();
            client.reader_thread = null;
        }
    }

    fn cleanupFailedClientSetup(self: *Daemon, client: *Client) void {
        self.stopClientIo(client);
        client.subs.deinit(self.gpa);
        client.outbox.deinit();
        self.gpa.destroy(client);
    }

    fn destroyClient(self: *Daemon, client: *Client) void {
        self.stopClientIo(client);
        client.stream.close(self.io);
        client.subs.deinit(self.gpa);
        client.outbox.deinit();
        self.gpa.destroy(client);
    }

    /// Reader thread: one per client. Socket lines → event queue.
    fn clientReader(self: *Daemon, client: *Client) void {
        var rbuf: [64 * 1024]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(client.stream, self.io, &rbuf);
        const r = &reader.interface;
        while (true) {
            const line = proto.readLineAlloc(self.gpa, r) catch |err| switch (err) {
                error.ProtocolLineTooLong => {
                    self.sendTo(client, .{ .err = .{
                        .code = "line_too_long",
                        .msg = "protocol record exceeds 32 MiB",
                    } });
                    continue;
                },
                else => break,
            };
            // Ahead of queued agent and shell output: a keystroke (Ctrl+C
            // under a flood) must not wait for the backlog. Safe to reorder:
            // nothing a client sent can depend on an event not yet handled.
            // Its own messages, and its departure, stay in order.
            self.events.pushPriority(self.io, .{ .client_msg = .{ .client_id = client.id, .msg_line = line } }) catch {
                self.gpa.free(line);
                break;
            };
        }
        self.events.pushPriority(self.io, .{ .client_gone = .{ .client_id = client.id } }) catch {};
    }

    /// Writer thread: one per client. Outbox lines → socket.
    fn clientWriter(self: *Daemon, client: *Client) void {
        var wbuf: [256 * 1024]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(client.stream, self.io, &wbuf);
        const w = &writer.interface;
        writer_loop: while (client.outbox.pop(self.io)) |line| {
            if (!self.writeClientLine(client, w, line)) break;
            var last_written_seq = line.seq;
            // Replay and fan-out bursts share one flush instead of one syscall
            // per block. A lone live delta still flushes immediately.
            while (client.outbox.tryPop(self.io)) |queued| {
                if (!self.writeClientLine(client, w, queued)) break :writer_loop;
                last_written_seq = queued.seq;
            }
            w.flush() catch break;
            client.flushed_outbox_seq.store(last_written_seq, .release);
        }
        // Drain anything left after close without writing.
        while (client.outbox.tryPop(self.io)) |line| {
            _ = client.queued_outbox_bytes.fetchSub(line.bytes.len, .acq_rel);
            self.gpa.free(line.bytes);
        }
    }

    fn writeClientLine(self: *Daemon, client: *Client, writer: *std.Io.Writer, line: OutboundLine) bool {
        defer self.gpa.free(line.bytes);
        _ = client.queued_outbox_bytes.fetchSub(line.bytes.len, .acq_rel);
        writer.writeAll(line.bytes) catch return false;
        return true;
    }

    fn enqueueLine(self: *Daemon, client: *Client, line: []u8) ?u64 {
        const previous = client.queued_outbox_bytes.fetchAdd(line.len, .acq_rel);
        if (line.len > max_client_outbox_bytes or previous > max_client_outbox_bytes - line.len) {
            _ = client.queued_outbox_bytes.fetchSub(line.len, .acq_rel);
            self.gpa.free(line);
            std.log.warn("disconnecting slow client {d}: outbox exceeded {Bi}", .{
                client.id,
                max_client_outbox_bytes,
            });
            client.outbox.close(self.io);
            client.stream.shutdown(self.io, .both) catch {};
            return null;
        }
        const seq = client.next_outbox_seq.fetchAdd(1, .acq_rel) +% 1;
        client.outbox.push(self.io, .{ .bytes = line, .seq = seq }) catch {
            _ = client.queued_outbox_bytes.fetchSub(line.len, .acq_rel);
            self.gpa.free(line);
            return null;
        };
        return seq;
    }

    fn sendTo(self: *Daemon, client: *Client, msg: proto.DaemonMsg) void {
        _ = self.sendToTracked(client, msg);
    }

    fn sendToTracked(self: *Daemon, client: *Client, msg: proto.DaemonMsg) ?u64 {
        const line = proto.encode(self.gpa, msg) catch |err| {
            if (err == error.ProtocolLineTooLong) self.sendResponseTooLarge(client);
            return null;
        };
        return self.enqueueLine(client, line);
    }

    fn sendResponseTooLarge(self: *Daemon, client: *Client) void {
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .err = .{
            .code = "response_too_large",
            .msg = "response exceeds the 32 MiB protocol limit",
        } }) catch return;
        _ = self.enqueueLine(client, line);
    }

    // --------------------------------------------------------- dispatcher --

    fn dispatchLoop(self: *Daemon) void {
        self.recoverLostShells();
        self.attachKeptTurns();
        self.resumePausedSessions(true) catch |err| std.log.err("could not resume suspended sessions: {t}", .{err});
        self.extensions.watchMcp(self.mcpHook());
        while (self.events.pop(self.io)) |ev| {
            self.handleEvent(ev) catch |e| {
                std.log.warn("dispatch error: {t}", .{e});
            };
            // Every state transition happens on this thread, so syncing once
            // per event cannot miss a turn starting or ending.
            self.sleep_assertion.sync(self.anyTurnRunning());
            self.refreshMcpWhenIdle();
            if (!self.running.load(.acquire)) break;
        }
        self.shutdownCleanup();
    }

    fn mcpHook(self: *Daemon) mcp.ChangeHook {
        return .{ .ctx = self, .func = onMcpToolsChanged };
    }

    /// On the MCP server's reader or listener thread: queue it.
    fn onMcpToolsChanged(ctx: *anyopaque, server: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const name = self.gpa.dupe(u8, server) catch return;
        self.events.push(self.io, .{ .mcp_tools_changed = .{ .name = name } }) catch self.gpa.free(name);
    }

    /// Re-list the tools of servers that said they changed, once no turn
    /// runs: turns borrow the tool list, as /mcp restart waits for too.
    pub fn refreshMcpWhenIdle(self: *Daemon) void {
        if (self.mcp_stale.items.len == 0 or self.anySessionBusy()) return;
        for (self.mcp_stale.items) |name| {
            defer self.gpa.free(name);
            const count = self.extensions.refreshMcpTools(name) catch |err| {
                std.log.warn("MCP server '{s}': tools not refreshed: {t}", .{ name, err });
                continue;
            };
            std.log.info("MCP server '{s}' changed its tools: {d} now", .{ name, count });
        }
        self.mcp_stale.clearRetainingCapacity();
    }

    fn anyTurnRunning(self: *Daemon) bool {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            if (sp.*.state == .running) return true;
        }
        return false;
    }

    pub fn handleEvent(self: *Daemon, ev: Event) !void {
        switch (ev) {
            .client_msg => |cm| {
                const sensitive = std.mem.indexOf(u8, cm.msg_line, "\"otel_configure\"") != null or
                    std.mem.indexOf(u8, cm.msg_line, "\"setup_apply\"") != null;
                defer {
                    if (sensitive) @memset(cm.msg_line, 0);
                    self.gpa.free(cm.msg_line);
                }
                const client = self.lookupClient(cm.client_id) orelse return;
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const msg = proto.decode(proto.ClientMsg, arena_state.allocator(), cm.msg_line) catch {
                    self.sendTo(client, .{ .err = .{ .code = "bad_msg", .msg = "could not parse message" } });
                    return;
                };
                switch (msg) {
                    .input => |input| if (cm.msg_line.len > max_replayable_input_line_bytes) {
                        self.sendInputError(
                            client,
                            input.request_id,
                            "input_too_large",
                            "message is too close to the protocol limit to persist and replay safely",
                        );
                        return;
                    },
                    else => {},
                }
                self.handleClientMsg(client, msg) catch |err| {
                    // A protocol request must always terminate visibly. Do not
                    // let allocator/store/thread failures escape only to the
                    // daemon log while the client waits forever for its ack.
                    std.log.warn("{t} request from client {d} failed: {t}", .{
                        std.meta.activeTag(msg),
                        client.id,
                        err,
                    });
                    const request_id: u64 = switch (msg) {
                        .input => |input| input.request_id,
                        .session_create => |create| create.request_id,
                        else => 0,
                    };
                    self.sendTo(client, .{ .err = .{
                        .code = "request_failed",
                        .msg = "daemon could not complete the request; durable state was left consistent",
                        .request_id = request_id,
                    } });
                };
            },
            .client_gone => |cg| {
                _ = self.presence.update(self.io, .terminal, cg.client_id, 0, false, nowMs(self.io));
                self.dropClientAgentWaits(cg.client_id);
                self.dropClientBridgeTasks(cg.client_id);
                // A reboot request belongs to its waiting client. If that
                // client times out or exits before the daemon can acknowledge
                // quiescence, cancel the pending reboot instead of surprising
                // the user with a delayed shutdown minutes later.
                if (self.pending_reboot == cg.client_id) {
                    self.pending_reboot = null;
                    if (self.reboot_suspend) try self.store.disarmRestartPauses();
                    self.reboot_suspend = false;
                }
                self.dropCcPendingForClient(cg.client_id);
                self.detachClientShells(cg.client_id);
                if (self.removeClient(cg.client_id)) |client| {
                    // The registry no longer contains this client, so each
                    // subscription can now be tested against the remaining
                    // live set before its arrays are destroyed.
                    for (client.subs.items) |sid| self.releaseSessionIfUnused(sid);
                    self.destroyClient(client);
                }
            },
            .shell_output => |so| {
                defer self.gpa.free(so.bytes);
                const host = self.shells.get(so.shell_id) orelse return;
                host.feed(so.bytes);
                for (host.takeSignals()) |signal| self.fanOutShellSignal(signal);
                host.freeSignals();
                // Mirrored: the reader may go on, whatever viewers do.
                if (host.pty) |pty| pty.acknowledge(so.bytes.len);
                var encoded: ?[]u8 = null;
                defer if (encoded) |bytes| self.gpa.free(bytes);
                for (host.viewers.items) |*viewer| {
                    if (viewer.stale) continue;
                    if (viewer.unacked + so.bytes.len > shell_host.viewer_window) {
                        // Too far behind: stop sending; a snapshot catches it up.
                        viewer.stale = true;
                        continue;
                    }
                    const client = self.lookupClient(viewer.client_id) orelse continue;
                    if (encoded == null) {
                        const encoder = std.base64.standard.Encoder;
                        const buf = try self.gpa.alloc(u8, encoder.calcSize(so.bytes.len));
                        encoded = @constCast(encoder.encode(buf, so.bytes));
                    }
                    self.sendTo(client, .{ .shell_output = .{ .shell_id = so.shell_id, .data_base64 = encoded.? } });
                    viewer.unacked += so.bytes.len;
                }
                // Both checks run: each records what it announced.
                const title_changed = host.titleChanged();
                if (host.cwdChanged() or title_changed) {
                    self.broadcastShellList();
                    // Tabs label a shell by what its program calls itself;
                    // the status line shows where it is.
                    self.broadcastSessionUpsert(host.sid);
                }
            },
            .shell_exited => |se| {
                const host = self.shells.get(se.shell_id) orelse return;
                self.endShell(host, se.status);
            },
            .shell_settled => |ss| if (self.shells.get(ss.shell_id)) |host| self.saveShellState(host),
            .handover_built, .handover_snapshot, .handover_report, .handover_closed, .handover_deadline, .handover_command => self.handleHandoverEvent(ev),
            .turn_block => |tb| {
                defer self.gpa.free(tb.line);
                const session = self.sessions.get(tb.sid);
                if (session) |ses| endLiveStream(self.gpa, ses, tb.ends);
                self.fanOutLine(tb.sid, tb.line);
                // After the block, so a queued card becomes the message
                // without a frame where neither shows.
                if (tb.steer) if (session) |ses| self.publishQueue(ses);
            },
            .queue_changed => |sid| if (self.sessions.get(sid)) |ses| self.publishQueue(ses),
            .agent_tool => |at| {
                defer self.gpa.free(at.name);
                defer self.gpa.free(at.args_json);
                self.agentTool(at.sid, "", at.name, at.args_json, .{ .future = at.future });
            },
            .turn_delta => |td| {
                defer self.gpa.free(td.line);
                defer self.gpa.free(td.text);
                if (self.sessions.get(td.sid)) |session| switch (td.stream) {
                    .text => session.live_text.appendSlice(self.gpa, td.text) catch {},
                    .reasoning => session.live_reasoning.appendSlice(self.gpa, td.text) catch {},
                    .none, .both => {},
                };
                self.fanOutLine(td.sid, td.line);
            },
            .turn_activity => |activity| {
                defer self.gpa.free(activity.line);
                self.fanOutActivityLine(activity.sid, activity.line);
            },
            .turn_usage_credits => |usage| {
                const session = self.sessions.get(usage.sid) orelse return;
                self.broadcastUsageCredits(usage.sid, session.state, usage.active);
            },
            .turn_guest_pid => |update| {
                const session = self.sessions.get(update.sid) orelse return;
                session.guest_pid.store(update.pid, .release);
                self.broadcastStatus(update.sid, session.state);
            },
            .turn_phase => |update| {
                const session = self.sessions.get(update.sid) orelse return;
                // Progress is not a lifecycle transition. A bridge question
                // can park the session while other guest tools keep running.
                if (session.state != .running or session.pause_requested.load(.acquire)) return;
                session.phase_started_at_ms.store(update.started_at_ms, .release);
                session.phase.store(@backingInt(update.phase), .release);
                const now = nowMs(self.io);
                const line = try encodeTurnPhaseStatus(
                    self.gpa,
                    update.sid,
                    update.phase,
                    elapsedSince(session.turn_started_at_ms.load(.acquire), now),
                    elapsedSince(update.started_at_ms, now),
                    session.usage_credits.load(.acquire),
                );
                defer self.gpa.free(line);
                self.fanOutLine(update.sid, line);
            },
            .turn_awaiting => |ta| {
                if (self.sessions.get(ta.sid)) |session| {
                    if (session.pending_approval_line) |old| self.gpa.free(old);
                    session.pending_approval_line = ta.line;
                    session.state = .awaiting_approval;
                    self.store.setSessionStatus(ta.sid, "awaiting_approval") catch {};
                    // A turn can reach its first approval after a plain reboot
                    // has begun quiescing. Refuse that reboot now rather than
                    // strand an approval whose TUI already exited.
                    if (session.pause_requested.load(.acquire)) {
                        cancelActiveSession(self, session);
                    } else self.refusePendingRebootForApproval();
                    self.fanOutActionableLine(ta.sid, ta.line);
                    self.broadcastStatus(ta.sid, .awaiting_approval);
                    self.needsUser(ta.sid, true, null);
                } else {
                    self.gpa.free(ta.line);
                }
            },
            .turn_resumed => |tr| {
                if (self.sessions.get(tr.sid)) |session| {
                    self.clearPendingApproval(session);
                    session.state = .running;
                    self.store.setSessionStatus(tr.sid, "running") catch {};
                }
                self.broadcastStatus(tr.sid, .running);
            },
            .client_line => |cl| {
                defer self.gpa.free(cl.line);
                if (self.lookupClient(cl.client_id)) |client| self.sendLine(client, cl.line);
            },
            .voice_done => |vd| {
                defer self.gpa.free(vd.line);
                if (vd.setup) {
                    if (self.voice_setup_thread) |thread| thread.join();
                    self.voice_setup_thread = null;
                    if (self.voice_setup_job) |job| self.gpa.destroy(job);
                    self.voice_setup_job = null;
                } else {
                    if (self.voice_transcribe_thread) |thread| thread.join();
                    self.voice_transcribe_thread = null;
                }
                if (self.lookupClient(vd.client_id)) |client| self.sendLine(client, vd.line);
            },
            .mcp_tools_changed => |changed| {
                for (self.mcp_stale.items) |name| if (std.mem.eql(u8, name, changed.name)) {
                    self.gpa.free(changed.name);
                    return;
                };
                self.mcp_stale.append(self.gpa, changed.name) catch self.gpa.free(changed.name);
            },
            .catalog_ready => |cr| {
                if (self.catalog_thread) |thread| thread.join();
                self.catalog_thread = null;
                // Replace the cache (dispatcher owns it now).
                for (self.catalog.items) |m| self.gpa.free(m.id);
                self.catalog.clearRetainingCapacity();
                for (cr.models) |m| self.catalog.append(self.gpa, m) catch self.gpa.free(m.id);
                self.gpa.free(cr.models);
                self.persistAgyModelsFromCatalog();
                self.catalog_fetched_at = nowMs(self.io);
                self.catalog_fetching = false;
                self.flushCatalogWaiters(cr.err);
            },
            .mcp_login_url => |job| {
                if (self.lookupClient(job.client_id)) |client| {
                    const message = try std.fmt.allocPrint(self.gpa,
                        \\Sign in to {s}: {s}
                        \\If your browser cannot reach this machine after you approve, copy the address it was sent to and run /mcp login {s} <that-url>.
                    , .{ job.name, job.authorization_url.?, job.name });
                    defer self.gpa.free(message);
                    self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = message, .done = false } });
                }
            },
            .mcp_login_done => |job| {
                for (self.mcp_logins.items, 0..) |candidate, i| if (candidate == job) {
                    _ = self.mcp_logins.orderedRemove(i);
                    break;
                };
                defer job.deinit();
                const message = job.message orelse "MCP login ended";
                var ok = job.ok;
                var text: []u8 = try self.gpa.dupe(u8, message);
                defer self.gpa.free(text);
                if (ok) {
                    if (self.anySessionBusy()) {
                        self.gpa.free(text);
                        text = try std.fmt.allocPrint(self.gpa, "{s}. Its tools load once running turns finish: /mcp restart {s}", .{ message, job.name });
                    } else if (!(self.extensions.restartMcp(job.name) catch false)) {
                        ok = false;
                        self.gpa.free(text);
                        text = try std.fmt.allocPrint(self.gpa, "{s}, but its tools did not load: see /mcp", .{message});
                    } else {
                        const count = if (self.extensions.mcpServer(job.name)) |server| server.tools.items.len else 0;
                        self.gpa.free(text);
                        text = try std.fmt.allocPrint(self.gpa, "{s} · {d} tools", .{ message, count });
                    }
                }
                const recipients = [_]?u64{ job.client_id, if (job.paste_client_id != job.client_id) job.paste_client_id else null };
                for (recipients) |id| if (id) |client_id| if (self.lookupClient(client_id)) |c| {
                    self.sendTo(c, .{ .mcp_note = .{ .ok = ok, .message = text } });
                };
            },
            .plugin_ready => |job| {
                if (self.plugin_thread) |thread| thread.join();
                self.plugin_thread = null;
                defer job.deinit();
                // Plugins may bring MCP servers: rebuild extensions so they
                // appear (and leave) without a restart. The result goes out
                // first; the refreshed skill catalog follows it.
                const busy = job.result.ok and self.anySessionBusy();
                if (self.lookupClient(job.client_id)) |client| {
                    const message = if (busy) try std.mem.concat(self.gpa, u8, &.{ job.result.message, "\nAny MCP servers it brings load once running turns finish: /mcp reload" }) else try self.gpa.dupe(u8, job.result.message);
                    defer self.gpa.free(message);
                    self.sendTo(client, .{ .plugin_result = .{ .ok = job.result.ok, .message = message } });
                }
                if (job.result.ok) {
                    if (busy) self.refreshSkillCatalogs() else self.reloadExtensions() catch |err| {
                        std.log.warn("extension reload after plugin change failed: {t}", .{err});
                        self.refreshSkillCatalogs();
                        if (self.lookupClient(job.client_id)) |client|
                            self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = "Could not reload extensions after the plugin change; run /mcp reload" } });
                    };
                }
            },
            .git_ready => |result| {
                defer self.gpa.destroy(result);
                if (self.git_thread) |thread| thread.join();
                self.git_thread = null;
                if (self.lookupClient(result.client_id)) |client| self.sendGitStatus(client, result.sid, result.*);
                for (self.git_cache.items, 0..) |cached, i| {
                    if (std.mem.eql(u8, cached.cwd, result.cwd)) {
                        self.gpa.free(self.git_cache.swapRemove(i).cwd);
                        break;
                    }
                }
                if (self.git_cache.items.len >= 32) self.gpa.free(self.git_cache.orderedRemove(0).cwd);
                self.git_cache.append(self.gpa, result.*) catch self.gpa.free(result.cwd);
            },
            .recap_ready => |result| {
                if (self.recap_thread) |thread| thread.join();
                self.recap_thread = null;
                const session = self.sessions.get(result.sid);
                const current = (self.store.lastSeq(result.sid) catch 0) == result.seq and
                    (session == null or (session.?.state != .running and session.?.state != .awaiting_approval and !session.?.archived));
                if (!current) {
                    self.gpa.free(result.text);
                    if (self.lookupClient(result.client_id)) |client| self.sendTo(client, .{ .session_recap = .{ .sid = result.sid, .seq = result.seq } });
                    return;
                }
                if (self.lookupClient(result.client_id)) |client| self.sendTo(client, .{ .session_recap = .{
                    .sid = result.sid,
                    .seq = result.seq,
                    .text = result.text,
                    .generated = result.generated,
                } });
                // Bounded daemon-lifetime cache, keyed by transcript frontier.
                // It is UI metadata and never becomes conversation context.
                var i: usize = 0;
                while (i < self.recap_cache.items.len) {
                    if (self.recap_cache.items[i].sid == result.sid) {
                        self.gpa.free(self.recap_cache.swapRemove(i).text);
                    } else i += 1;
                }
                if (self.recap_cache.items.len >= 64) self.gpa.free(self.recap_cache.orderedRemove(0).text);
                self.recap_cache.append(self.gpa, result) catch self.gpa.free(result.text);
            },
            .cost_report_done => |done| {
                defer self.gpa.free(done.line);
                if (self.cost_thread) |thread| {
                    thread.join();
                    self.cost_thread = null;
                }
                if (self.lookupClient(done.client_id)) |c| self.sendLine(c, done.line);
            },
            .turn_detached => |td| {
                const session = self.sessions.get(td.sid) orelse return;
                if (session.turn_thread) |t| {
                    t.join();
                    session.turn_thread = null;
                }
                // Still running, as far as anyone can tell: its guest is. The
                // steering it has not taken yet goes along with it.
                session.handed_over = true;
                self.handOverQueuedInputs(session);
                if (self.outgoing) |out| if (out.phase == .quiescing and !self.anySessionActive()) self.handoverQuiesced();
            },
            .turn_done => |td| {
                defer if (td.err_text) |t| self.gpa.free(t);
                defer if (td.final_text) |t| self.gpa.free(t);
                const session = self.sessions.get(td.sid) orelse return;
                if (session.turn_thread) |t| {
                    t.join();
                    session.turn_thread = null;
                }
                const pause_requested = session.pause_requested.load(.acquire);
                var checkpoint_failed = false;
                const pending_inputs = if (pause_requested) self.store.hasPausedInputs(td.sid) catch failed: {
                    checkpoint_failed = true;
                    break :failed true;
                } else false;
                var paused = pause_requested and (td.interrupted or td.err_text != null or td.round_budget_reached or pending_inputs);
                if (pause_requested and !paused) {
                    self.store.clearPause(td.sid) catch {
                        checkpoint_failed = true;
                        paused = true;
                    };
                    if (!paused) session.pause_requested.store(false, .release);
                }
                const auto_continue = !paused and shouldAutoContinueRoundBudget(
                    session.kind,
                    td.round_budget_reached,
                    td.interrupted,
                    td.err_text,
                    self.pending_reboot != null,
                );
                self.settleSteeringAfterTurn(session);
                if (session.pending_guest_model) |guest| {
                    session.pending_guest_model = null;
                    self.store.setSessionModel(td.sid, guest) catch {};
                    self.gpa.free(session.model);
                    session.model = guest;
                    session.usage_credits.store(false, .release);
                    session.forgetContext();
                    self.store.setSessionContext(td.sid, session.storedContext()) catch {};
                    self.broadcastSessionUpsert(td.sid);
                }
                // A bridge prompt cannot outlive its turn; deny any stray one
                // so the bridge (if still alive) unblocks instead of hanging.
                if (session.cc_pending) |pending|
                    self.resolveCcPending(session, pending.approval_id, .denied);
                self.clearPendingApproval(session);
                session.cancel.store(false, .release);
                session.cancel_requested_at_ms = 0;
                session.cancel_requests = 0;
                session.turn_started_at_ms.store(0, .release);
                session.phase_started_at_ms.store(nowMs(self.io), .release);
                session.phase.store(@backingInt(proto.TurnPhase.idle), .release);
                session.state = if (!paused and td.err_text != null) .err else .idle;
                if (paused) self.restorePausedInputs(session) catch {
                    checkpoint_failed = true;
                };
                if (checkpoint_failed) {
                    self.refusePendingRebootForCheckpoint();
                    session.state = .err;
                }
                var continuation_error: ?[]u8 = null;
                defer if (continuation_error) |text| self.gpa.free(text);
                var continuation_failed = false;
                var continued = false;
                if (auto_continue) {
                    self.startTurnWithOptions(session, round_checkpoint_prompt, &.{}, true) catch |err| {
                        continuation_failed = true;
                        continuation_error = std.fmt.allocPrint(
                            self.gpa,
                            "automatic continuation failed to start: {t}",
                            .{err},
                        ) catch null;
                        self.appendSessionNote(td.sid, continuation_error orelse "automatic continuation failed to start");
                        session.state = .err;
                        self.store.setSessionStatus(td.sid, "err") catch {};
                        self.broadcastStatusErr(td.sid, .err, continuation_error orelse "automatic continuation failed to start");
                    };
                    continued = !continuation_failed and session.state == .running;
                } else {
                    self.store.setSessionStatus(td.sid, @tagName(session.state)) catch {};
                }
                const terminal_error: ?[]const u8 = if (checkpoint_failed) "could not save the pause checkpoint; session remains paused, retry /resume after fixing storage" else if (paused) null else td.err_text orelse continuation_error orelse
                    if (continuation_failed) "automatic continuation failed to start" else null;
                if (paused) self.appendSessionNote(td.sid, "session paused; use /resume to continue");
                // Meta BEFORE status: clients treat idle/err as end-of-turn
                // and stop reading, so usage must already be on the wire.
                self.broadcastMeta(td.sid, td.tokens_in, td.tokens_out);
                if (!auto_continue) self.broadcastStatusErr(
                    td.sid,
                    session.state,
                    if (session.state == .err) terminal_error else null,
                );
                const payload = std.json.Stringify.valueAlloc(self.gpa, .{
                    .sid = td.sid,
                    .interrupted = td.interrupted,
                    .continued = continued,
                    .ok = terminal_error == null,
                    .error_message = terminal_error,
                    .tokens_in = td.tokens_in,
                    .tokens_out = td.tokens_out,
                }, .{}) catch null;
                if (payload) |json| {
                    defer self.gpa.free(json);
                    self.extensions.fireHook(.on_turn_done, json);
                    if (!continued) self.extensions.fireHook(.on_session_done, json);
                    if (terminal_error != null) self.extensions.fireHook(.on_error, json);
                }
                if (!paused and !continued and !td.interrupted) self.needsUser(td.sid, false, terminal_error);
                // A child is an ordinary durable session plus this one-shot
                // rendezvous back to the parent tool call.
                if (session.task_waiter) |waiter| {
                    session.task_waiter = null;
                    const outcome_status: block.ToolStatus = if (paused or td.interrupted)
                        .interrupted
                    else if (td.err_text != null)
                        .err
                    else
                        .ok;
                    const encoded_result: struct { text: []const u8, owned: bool } = if (std.json.Stringify.valueAlloc(self.gpa, .{
                        .child_sid = td.sid,
                        .status = if (paused or td.interrupted)
                            @as([]const u8, "interrupted")
                        else if (td.err_text != null)
                            "error"
                        else
                            "completed",
                        .final_text = td.final_text orelse "",
                        .error_message = td.err_text,
                    }, .{})) |json|
                        .{ .text = json, .owned = true }
                    else |_|
                        .{ .text = "error: could not encode child result", .owned = false };
                    const result_delivered = switch (waiter) {
                        .future => |future| blk: {
                            const delivered = future.resolve(self.io, encoded_result.text, encoded_result.owned, outcome_status);
                            if (!delivered and encoded_result.owned) self.gpa.free(encoded_result.text);
                            break :blk delivered;
                        },
                        .bridge => |b| blk: {
                            self.resolveBridgeTaskSlot(b.batch, b.index, encoded_result.text, encoded_result.owned, outcome_status);
                            break :blk true;
                        },
                    };
                    if (result_delivered and !paused and shouldAutoArchiveChild(session.kind, td.interrupted, td.err_text)) {
                        if (self.store.setSessionTreeArchived(td.sid, nowMs(self.io))) |_| {
                            session.archived = true;
                            self.broadcastSessionTree(td.sid, true);
                        } else |err| {
                            std.log.warn("could not auto-archive completed child {d}: {t}", .{ td.sid, err });
                        }
                    }
                }
                if (continued) return;
                // A pending /reboot proceeds once the last turn drains.
                self.maybeFinishReboot();
                // Task children are one-shot workers. Their durable transcript
                // remains attachable, but keeping every completed child's
                // mutexes, queues, model and cwd resident makes fan-out grow
                // forever. Rehydrate lazily if somebody opens the child.
                if (session.evict_when_idle or session.kind == .task_child)
                    self.unloadSession(td.sid);
            },
            .child_start => |cs| {
                defer self.gpa.free(cs.prompt);
                defer if (cs.model) |m| self.gpa.free(m);
                self.startChild(cs) catch |e| {
                    if (std.fmt.allocPrint(self.gpa, "error: could not start child session: {t}", .{e})) |output| {
                        if (!cs.future.resolve(self.io, output, true, .err)) self.gpa.free(output);
                    } else |_| {
                        _ = cs.future.resolve(self.io, "error: could not start child session", false, .err);
                    }
                };
            },
            .shutdown => {
                self.notifyShutdownClients();
                // Freeze the producer boundary before leaving the dispatcher.
                // In particular, a task child queued just behind this event
                // owns a future on its parent turn's stack; cleanup must
                // resolve it rather than joining that parent forever.
                self.events.close(self.io);
                // Nudge AFTER the flag flips: the accept loop re-checks
                // running per connection, so a nudge that lands while running
                // is still true is consumed as an ordinary client and the
                // loop re-blocks in accept(2) with nobody left to wake it
                // (the observed SIGTERM hang).
                self.running.store(false, .release);
                self.nudgeAcceptLoop();
            },
        }
    }

    /// A session needs its user: an approval or question is waiting
    /// (`needs_input`, the session's pending line says which), or a turn
    /// ended, failed when `err` is set. Logged for assistants outside Marlin
    /// whoever is looking; the phone is pinged unless someone is.
    fn needsUser(self: *Daemon, sid: u64, needs_input: bool, err: ?[]const u8) void {
        self.logAttention(sid, needs_input, err);
        if (self.presence.suppress(self.io, sid, nowMs(self.io))) return;
        if (self.phone_push) |worker| worker.notify(sid, needs_input, err != null);
    }

    fn logAttention(self: *Daemon, sid: u64, needs_input: bool, err: ?[]const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (needs_input) {
            const session = self.sessions.get(sid) orelse return;
            const line = session.pending_approval_line orelse return;
            const waiting = attention.pending(arena, line) orelse return;
            self.recordAttention(sid, waiting.kind, waiting.detail);
            return;
        }
        var blocks: std.ArrayList(block.Block) = .empty;
        self.store.loadTailInto(arena, &blocks, sid, 50) catch {};
        const detail = attention.finishedDetail(arena, sessions_tool.lastReply(blocks.items), err) catch return;
        self.recordAttention(sid, if (err != null) .failed else .done, detail);
    }

    fn recordAttention(self: *Daemon, sid: u64, kind: attention.Kind, detail: []const u8) void {
        const seq = self.store.addAttention(nowMs(self.io), sid, @tagName(kind), detail) catch |e| {
            std.log.warn("could not log attention for session {d}: {t}", .{ sid, e });
            return;
        };
        const Wake = struct { self: *Daemon, seq: u64 };
        self.forEachClient(Wake{ .self = self, .seq = seq }, struct {
            fn send(ctx: Wake, client: *Client) void {
                if (client.watches_attention) ctx.self.sendTo(client, .{ .attention = .{ .seq = ctx.seq } });
            }
        }.send);
    }

    fn sendMcpTokens(self: *Daemon, client: *Client) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const root = try mcp_tokens.stateRoot(arena, self.environ);
        const state = mcp_tokens.load(arena, self.io, root) catch {
            self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "could not read the tokens" } });
            return;
        };
        const infos = try arena.alloc(proto.McpTokenInfo, state.tokens.len);
        for (state.tokens, infos) |token, *info| info.* = .{ .id = token.id, .name = token.name, .scopes = mcp_tokens.scopesLabel(token.scopes), .created_ms = token.created_ms };
        self.sendTo(client, .{ .mcp_token_list_result = .{ .tokens = infos } });
    }

    /// Companion state, log, and pairing: the live code and paired devices
    /// are read from pairing.json, which the web bridge also writes.
    fn sendWebStatus(self: *Daemon, client: *Client) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var status: proto.WebStatus = if (self.web_service) |service| try service.snapshot(arena) else .{
            .enabled = self.cfg.web_enabled,
            .state = if (self.cfg.web_enabled) "failed" else "disabled",
        };
        if (self.web_service != null) status.enabled = self.cfg.web_enabled;
        if (pairing.stateRoot(arena, self.environ)) |root| {
            if (pairing.load(arena, self.io, root)) |state| {
                if (pairing.activeCode(state, nowMs(self.io))) |code| {
                    status.pair_code = code.digits;
                    status.pair_expires_ms = code.expires_ms;
                }
                const devices = try arena.alloc(proto.WebDevice, state.devices.len);
                for (devices, state.devices) |*out, device| out.* = .{ .id = device.id, .name = device.name, .paired_ms = device.paired_ms };
                status.devices = devices;
            } else |err| std.log.warn("cannot read pairing state: {t}", .{err});
        } else |_| {}
        self.sendTo(client, .{ .web_status_result = status });
    }

    fn handleClientMsg(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
        if (!client.said_hello and msg != .hello) {
            self.sendTo(client, .{ .err = .{ .code = "no_hello", .msg = "hello required first" } });
            return;
        }
        // Mid-handover the successor owns the store: nothing here may change.
        if (self.outgoing) |out| if (out.frozen() and msg != .hello and msg != .handover_watch) {
            self.sendTo(client, .{ .err = .{ .code = "restarting", .msg = "Marlin is restarting; try again in a moment" } });
            return;
        };
        switch (msg) {
            .web_status => try self.sendWebStatus(client),
            .web_pair => {
                const root = pairing.stateRoot(self.gpa, self.environ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "pairing needs HOME or XDG_STATE_HOME on the daemon host" } });
                    return;
                };
                defer self.gpa.free(root);
                _ = pairing.issue(self.gpa, self.io, root, nowMs(self.io)) catch |err| {
                    std.log.warn("cannot issue a pairing code: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not create a pairing code" } });
                    return;
                };
                try self.sendWebStatus(client);
            },
            .mcp_token_create => |t| {
                const scopes = mcp_tokens.parseScopes(t.scopes) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "scopes are read, act, or read,act" } });
                    return;
                };
                const root = mcp_tokens.stateRoot(self.gpa, self.environ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "tokens need HOME or XDG_STATE_HOME on the daemon host" } });
                    return;
                };
                defer self.gpa.free(root);
                const created = mcp_tokens.create(self.gpa, self.io, root, t.name, scopes, nowMs(self.io)) catch |err| {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = switch (err) {
                        error.BadName => "token names are letters, digits, - _ and ., up to 64",
                        error.NameTaken => "a token already has that name; revoke it first",
                        error.TooManyTokens => "too many tokens; revoke one first",
                        else => "could not save the token",
                    } } });
                    return;
                };
                self.sendTo(client, .{ .mcp_token_created = .{ .id = created.id, .name = t.name, .scopes = mcp_tokens.scopesLabel(scopes), .token = &created.token } });
            },
            .mcp_token_list => try self.sendMcpTokens(client),
            .mcp_token_revoke => |t| {
                const root = mcp_tokens.stateRoot(self.gpa, self.environ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "tokens need HOME or XDG_STATE_HOME on the daemon host" } });
                    return;
                };
                defer self.gpa.free(root);
                const revoked = mcp_tokens.revoke(self.gpa, self.io, root, t.which) catch {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "could not update the tokens" } });
                    return;
                };
                if (!revoked) {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "no token has that id or name" } });
                    return;
                }
                // Requests re-check their token, but open listen streams
                // were admitted earlier: each re-checks on this event.
                self.forEachClient(self, struct {
                    fn send(daemon: *Daemon, watcher: *Client) void {
                        if (watcher.watches_attention) daemon.sendTo(watcher, .{ .mcp_tokens_changed = .{} });
                    }
                }.send);
                try self.sendMcpTokens(client);
            },
            .web_unpair => |u| {
                const root = pairing.stateRoot(self.gpa, self.environ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "pairing needs HOME or XDG_STATE_HOME on the daemon host" } });
                    return;
                };
                defer self.gpa.free(root);
                const revoked = pairing.revoke(self.gpa, self.io, root, u.id) catch |err| {
                    std.log.warn("cannot revoke device {d}: {t}", .{ u.id, err });
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not update the paired devices" } });
                    return;
                };
                if (!revoked) {
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "no paired device with that number" } });
                    return;
                }
                // Requests re-check the cookie, but open event streams were
                // admitted earlier: each re-checks its device on this event.
                self.forEachClient(self, struct {
                    fn send(daemon: *Daemon, watcher: *Client) void {
                        if (watcher.said_hello and watcher.watches_sessions) daemon.sendTo(watcher, .{ .web_devices_changed = .{} });
                    }
                }.send);
                try self.sendWebStatus(client);
            },
            .web_control => |wc| {
                // The client has already persisted [web] enabled; this applies
                // it to the running daemon without a restart.
                self.cfg.web_enabled = wc.enabled;
                const service = self.web_service orelse {
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "companion unavailable in this daemon" } });
                    return;
                };
                if (wc.enabled) {
                    service.start() catch |err| {
                        std.log.warn("cannot start companion: {t}", .{err});
                        self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not start the web companion" } });
                        return;
                    };
                } else {
                    service.stop();
                }
                self.sendTo(client, .{ .ok = .{} });
            },
            .presence => |p| {
                const accepted = self.presence.update(
                    self.io,
                    if (p.kind == .terminal) .terminal else .phone,
                    if (p.kind == .terminal) client.id else p.page_id,
                    p.sid,
                    p.active,
                    nowMs(self.io),
                );
                if (accepted) self.sendTo(client, .{ .ok = .{} }) else self.sendTo(client, .{ .err = .{ .code = "presence", .msg = "invalid or full presence lease table" } });
            },
            .hello => |h| {
                if (h.proto_version != proto.proto_version) {
                    self.sendTo(client, .{ .err = .{ .code = "version", .msg = "protocol version mismatch" } });
                    return;
                }
                client.said_hello = true;
                client.lifecycle_events = h.lifecycle_events;
                var host_buf: [256]u8 = @splat(0);
                const hostname = if (gethostname(&host_buf, host_buf.len) == 0) std.mem.sliceTo(&host_buf, 0) else "";
                self.sendTo(client, .{ .hello_ok = .{
                    .proto_version = proto.proto_version,
                    .daemon_version = daemon_version,
                    .hostname = hostname,
                    .pause_resume = true,
                    .sandbox_available = self.sandbox_backend != .unavailable,
                    .session_recaps = true,
                    .git_status = true,
                    .network_filtering = self.network.isActive(),
                    .network_configured = config.networkPolicyConfigured(self.cfg),
                    .otel_enabled = self.otel_exporter != null,
                    .otel_content = if (self.otel_exporter) |exporter| exporter.capturesContent() else false,
                    .network_feed_count = self.network.feedCount(),
                    .network_rule_count = self.network.ruleCount(),
                    .daemon_exe_mtime_ms = self.exe_mtime_ms,
                    .daemon_pid = @intCast(std.c.getpid()),
                    .daemon_exe = self.marlin_exe orelse "",
                    .daemon_started_at_ms = self.started_at_ms,
                    .remote_shell = true,
                    .voice = true,
                    .handover = self.marlin_exe != null,
                } });
            },
            .handover_watch => client.watches_handover = true,
            .handover_arrived => |ha| self.reportArrival(ha.token),
            .shell_open => |so| {
                try self.openShell(client, so.request_id, so.sid, .{
                    .cols = so.cols,
                    .rows = so.rows,
                    .cell_width = so.cell_width,
                    .cell_height = so.cell_height,
                }, so.command, so.follow_size);
                if (so.theme) |theme| if (self.sessionShell(so.sid)) |host| host.setTheme(theme);
            },
            .shell_attach => |sa| {
                const host = self.shells.get(sa.shell_id) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_shell", .msg = "that shell has exited", .request_id = sa.request_id } });
                    return;
                };
                if (sa.theme) |theme| host.setTheme(theme);
                try self.attachShell(client, host, sa.request_id, .{
                    .cols = sa.cols,
                    .rows = sa.rows,
                    .cell_width = sa.cell_width,
                    .cell_height = sa.cell_height,
                }, sa.follow_size);
            },
            .shell_theme => |st| if (self.viewedShell(client, st.shell_id)) |host| host.setTheme(st.theme),
            .shell_detach => |sd| if (self.shells.get(sd.shell_id)) |host| {
                host.detach(client.id);
                self.broadcastShellList();
            },
            .shell_list => {
                client.watches_shells = true;
                self.sendShellList(client);
            },
            .shell_input => |si| if (self.viewedShell(client, si.shell_id)) |host| {
                // Whoever types sets the size (tmux's `window-size latest`).
                if (host.viewer(client.id).?.geometry) |g| self.resizeShell(host, g);
                const decoder = std.base64.standard.Decoder;
                const len = decoder.calcSizeForSlice(si.data_base64) catch return;
                const bytes = try self.gpa.alloc(u8, len);
                defer self.gpa.free(bytes);
                decoder.decode(bytes, si.data_base64) catch return;
                host.write(bytes) catch {};
            },
            .shell_resize => |sr| if (self.viewedShell(client, sr.shell_id)) |host| {
                const g: shell_host.Geometry = .{ .cols = sr.cols, .rows = sr.rows, .cell_width = sr.cell_width, .cell_height = sr.cell_height };
                host.viewer(client.id).?.geometry = g;
                self.resizeShell(host, g);
            },
            .shell_ack => |sa| if (self.viewedShell(client, sa.shell_id)) |host| {
                const viewer = host.viewer(client.id).?;
                viewer.unacked -|= @intCast(@min(sa.bytes, std.math.maxInt(usize)));
                if (viewer.stale and viewer.unacked == 0) {
                    viewer.stale = false;
                    try self.sendShellSnapshot(client, host);
                }
            },
            .shell_close => |sc| if (self.viewedShell(client, sc.shell_id)) |host| self.closeShell(host),
            .session_create => |sc| {
                const sid = ids.next(self.io);
                const session = try self.gpa.create(Session);
                errdefer self.gpa.destroy(session);
                const model = try self.gpa.dupe(u8, sc.model);
                errdefer self.gpa.free(model);
                var shell_dir_buf: [shell_pty.max_path]u8 = undefined;
                const requested_cwd = self.shellDir(sc.cwd_from_sid, &shell_dir_buf) orelse sc.cwd;
                const cwd = try self.gpa.dupe(u8, requested_cwd);
                errdefer self.gpa.free(cwd);
                session.* = .{
                    .id = sid,
                    .model = model,
                    .effort = sc.effort,
                    .cwd = cwd,
                    .approval_mode = approval.Mode.parse(sc.approvals),
                    .sandbox_enabled = self.cfg.permissions_enabled,
                    .network_filtering_enabled = self.network.isActive(),
                };
                session.approval_mode_live.store(@backingInt(session.approval_mode), .release);
                // Reserve every fallible in-memory resource before committing
                // the durable row. After createSession succeeds, publishing to
                // the map cannot fail and no ghost session can be left behind.
                try self.sessions.ensureUnusedCapacity(self.gpa, 1);
                try self.store.createSessionWithApprovals(sid, nowMs(self.io), requested_cwd, sc.model, sc.effort, session.approval_mode);
                self.sessions.putAssumeCapacityNoClobber(sid, session);
                self.sendTo(client, .{ .session_created = .{ .sid = sid, .request_id = sc.request_id } });
                self.broadcastSessionUpsert(sid);
            },
            .session_list => |sl| try self.sendSessionList(client, sl.include_archived),
            .input_history => |request| {
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const entries = if (request.sid != 0)
                    try self.store.recentSessionInputs(arena_state.allocator(), request.sid, @min(request.limit, 200))
                else
                    try self.store.recentInputs(arena_state.allocator(), 0, @min(request.limit, 1024));
                self.sendTo(client, .{ .input_history_result = .{ .entries = entries, .sid = request.sid } });
            },
            .search => |request| {
                if (request.query.len > 4096) {
                    self.sendTo(client, .{ .err = .{ .code = "bad_search", .msg = "search query is too long" } });
                    return;
                }
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const hits = try self.store.search(
                    arena_state.allocator(),
                    request.query,
                    request.sid,
                    @min(request.limit, 200),
                );
                self.sendTo(client, .{ .search_result = .{
                    .query = request.query,
                    .sid = request.sid,
                    .hits = hits,
                } });
            },
            .cost_report => |request| self.startCostReport(client, request.since_days),
            .diagnostics => |request| {
                _ = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const report = try self.store.diagnostics(
                    arena_state.allocator(),
                    request.sid,
                    request.turn_limit,
                    nowMs(self.io),
                    self.otel_exporter != null,
                );
                self.sendTo(client, .{ .diagnostics_result = report });
            },
            .otel_configure => |request| {
                defer if (request.headers.len > 0) @memset(@constCast(request.headers), 0);
                if (request.endpoint.len > 8192 or request.traces_endpoint.len > 8192 or request.headers.len > 64 * 1024) {
                    self.sendTo(client, .{ .err = .{
                        .code = "otel_config",
                        .msg = "OTLP endpoint or headers exceed the configuration limit",
                    } });
                    return;
                }
                const turning_off = request.endpoint.len == 0 and
                    request.traces_endpoint.len == 0 and request.headers.len == 0;
                if (turning_off) {
                    // /otel off is a durable PAUSE: the exporter stops and
                    // OTEL_SDK_DISABLED=true is persisted, but the saved
                    // endpoint and token stay for /otel on to resume from.
                    const previous = self.otel_exporter;
                    self.otel_exporter = null;
                    if (previous) |exporter| exporter.deinit();
                    self.persistCredential("OTEL_SDK_DISABLED", "true");
                    self.sendOtelStatus(client);
                    return;
                }
                const capture_content = if (self.otel_exporter) |exporter| exporter.capturesContent() else false;
                const replacement = otel.Exporter.startConfigured(
                    self.gpa,
                    self.io,
                    &self.store,
                    self.environ,
                    .{
                        .endpoint = request.endpoint,
                        .traces_endpoint = request.traces_endpoint,
                        .headers = request.headers,
                        .capture_content = capture_content,
                    },
                ) catch |err| {
                    std.log.warn("OTLP live configuration rejected: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "otel_config",
                        .msg = "invalid OTLP endpoint or headers; existing exporter was left unchanged",
                    } });
                    return;
                };
                const previous = self.otel_exporter;
                self.otel_exporter = null;
                if (previous) |exporter| exporter.deinit();
                self.otel_exporter = replacement;
                if (replacement) |exporter| exporter.activate();
                // Durable through restarts: the same env keys startup reads
                // go to the 0600 credentials file (the headers are a bearer
                // token; the rest keep them company), and any lingering
                // pause is lifted.
                self.saveOtelConfig(request.endpoint, request.traces_endpoint, request.headers);
                self.persistCredential("OTEL_EXPORTER_OTLP_ENDPOINT", request.endpoint);
                self.persistCredential("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", request.traces_endpoint);
                self.persistCredential("OTEL_EXPORTER_OTLP_HEADERS", request.headers);
                self.persistCredential("OTEL_SDK_DISABLED", "");
                self.sendOtelStatus(client);
            },
            .otel_enable => {
                if (self.otel_exporter != null) {
                    self.persistCredential("OTEL_SDK_DISABLED", "");
                    self.sendOtelStatus(client);
                    return;
                }
                const saved = self.otel_saved;
                if (saved.endpoint.len == 0 and saved.traces_endpoint.len == 0) {
                    self.sendTo(client, .{ .err = .{
                        .code = "otel_config",
                        .msg = "no saved OTLP endpoint — /otel set <endpoint> first",
                    } });
                    return;
                }
                const replacement = otel.Exporter.startConfigured(self.gpa, self.io, &self.store, self.environ, .{
                    .endpoint = saved.endpoint,
                    .traces_endpoint = saved.traces_endpoint,
                    .headers = saved.headers,
                    .capture_content = otel.contentCaptureRequested(
                        self.environ.get("OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT") orelse "",
                    ),
                }) catch |err| {
                    std.log.warn("OTLP resume rejected: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "otel_config", .msg = "saved OTLP configuration no longer works — /otel set again" } });
                    return;
                };
                self.otel_exporter = replacement;
                if (replacement) |exporter| exporter.activate();
                self.persistCredential("OTEL_SDK_DISABLED", "");
                self.sendOtelStatus(client);
            },
            .otel_status => self.sendOtelStatus(client),
            .otel_content => |request| {
                const exporter = self.otel_exporter orelse {
                    self.sendTo(client, .{ .err = .{
                        .code = "otel_config",
                        .msg = "content capture needs an active exporter — run /otel set first",
                    } });
                    return;
                };
                exporter.setCaptureContent(request.enabled);
                // Persisted like the endpoint: whoever owns the collector
                // decided; a restart should not silently flip it back.
                self.persistCredential(
                    "OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT",
                    if (request.enabled) "true" else "",
                );
                self.sendOtelStatus(client);
            },
            .session_complete_cwd => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse return;
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const a = arena.allocator();
                const directories = try @import("../core/path_complete.zig").directories(a, self.io, session.cwd, self.environ.get("HOME"), request.typed);
                const matches = try a.alloc([]const u8, directories.len);
                for (directories, matches) |directory, *arg| arg.* = directory.arg;
                self.sendTo(client, .{ .session_cwd_completions = .{
                    .sid = request.sid,
                    .cwd = session.cwd,
                    .typed = request.typed,
                    .request_id = request.request_id,
                    .matches = matches,
                } });
            },
            .session_git_status => |request| try self.requestGitStatus(client, request.sid),
            .session_recap => |request| try self.requestRecap(client, request.sid, request.seq),
            .session_watch => |sw| {
                client.watches_sessions = true;
                client.watches_session_deltas = sw.incremental;
                try self.sendSessionList(client, false);
                self.sendPendingApprovals(client);
                var sessions = self.sessions.valueIterator();
                while (sessions.next()) |session| {
                    session.*.guest_activity_mutex.lockUncancelable(self.io);
                    if (session.*.guest_activity.len > 0) {
                        self.sendTo(client, .{ .guest_activity = .{
                            .sid = session.*.id,
                            .items = session.*.guest_activity,
                        } });
                    }
                    session.*.guest_activity_mutex.unlock(self.io);
                }
            },
            .session_kill => |sk| {
                // A shell session's shell ends with it (its transcript kept).
                if (self.sessionShell(sk.sid)) |host| self.closeShell(host);
                _ = self.cancelSessionTree(sk.sid);
                self.requestSessionTreeEviction(sk.sid);
                self.sendTo(client, .{ .ok = .{} });
            },
            .session_archive => |sa| {
                _ = (try self.getOrLoadSession(sa.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (sa.archived) if (self.sessionShell(sa.sid)) |host| self.closeShell(host);
                if (sa.archived and self.sessionTreeBusy(sa.sid)) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot archive a running session tree" } });
                    return;
                }
                self.store.setSessionTreeArchived(sa.sid, if (sa.archived) nowMs(self.io) else null) catch {
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update session archive state" } });
                    return;
                };
                self.markLoadedSessionTreeArchived(sa.sid, sa.archived);
                if (sa.archived) self.requestSessionTreeEviction(sa.sid);
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionTree(sa.sid, sa.archived);
            },
            .session_rename => |sr| {
                const session = (try self.getOrLoadSession(sr.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                // Same normalization as auto-generated task titles: first
                // line, trimmed, UTF-8-safe length cap. A title never affects
                // the running turn, so no busy check.
                const title = taskTitle(sr.title);
                if (title.len == 0) {
                    self.sendTo(client, .{ .err = .{ .code = "bad_title", .msg = "title cannot be empty" } });
                    return;
                }
                self.store.renameSession(sr.sid, title) catch {
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update session title" } });
                    return;
                };
                session.title_state = .user;
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sr.sid);
            },
            .session_move => |sm| {
                const order = self.store.moveRootTab(sm.sid, sm.before_sid) catch |err| {
                    self.sendTo(client, if (err == error.NotFound)
                        .{ .err = .{ .code = "no_session", .msg = "only open root sessions have tabs" } }
                    else
                        .{ .err = .{ .code = "store", .msg = "could not move tab" } });
                    return;
                };
                defer self.gpa.free(order);
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastTabOrder(order);
            },
            .session_group => {
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const tabs = self.store.listRootTabs() catch {
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not group tabs" } });
                    return;
                };
                defer self.store.freeRootTabs(tabs);
                const sids = try arena.alloc(u64, tabs.len);
                const keys = try arena.alloc([]const u8, tabs.len);
                for (tabs, sids, keys) |tab, *id, *key| {
                    id.* = tab.id;
                    key.* = git_status.repositoryKey(arena, self.io, tab.cwd) orelse tab.cwd;
                }
                const order = try groupedTabOrder(arena, sids, keys);
                self.store.setRootTabOrder(order) catch {
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not group tabs" } });
                    return;
                };
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastTabOrder(order);
            },
            .session_set_cwd => |sc| {
                const session = (try self.getOrLoadSession(sc.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot change working directory mid-turn" } });
                    return;
                }
                const new_cwd = resolveSessionCwd(self.gpa, self.io, session.cwd, sc.cwd, self.environ.get("HOME")) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        self.sendTo(client, .{ .err = .{ .code = "bad_cwd", .msg = "working directory must be an existing directory" } });
                        return;
                    },
                };
                const changed = !std.mem.eql(u8, session.cwd, new_cwd);
                const cwd_note = if (changed)
                    try std.fmt.allocPrint(self.gpa, "{s}{s} → {s}", .{ block.cwd_switch_prefix, session.cwd, new_cwd })
                else
                    null;
                defer if (cwd_note) |note| self.gpa.free(note);
                self.store.setSessionCwd(sc.sid, new_cwd) catch {
                    self.gpa.free(new_cwd);
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update working directory" } });
                    return;
                };
                self.gpa.free(session.cwd);
                session.cwd = new_cwd;
                if (cwd_note) |note| self.appendSessionNote(sc.sid, note);
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sc.sid);
                self.publishSkillCatalog(sc.sid, null);
            },
            .session_set_model => |sm| {
                const session = (try self.getOrLoadSession(sm.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch model mid-turn" } });
                    return;
                }
                const current_guest = proto.guestBackend(session.model);
                const requested_guest = proto.guestBackend(sm.model);
                const needs_handover = if (requested_guest != null and
                    (current_guest == null or current_guest.? != requested_guest.?))
                    try self.sessionNeedsHandover(sm.sid)
                else
                    false;
                if (needs_handover and current_guest != null and requested_guest != null and current_guest.? != requested_guest.?) {
                    // Guest → guest: a native model authors the handover
                    // briefing from the durable transcript, then turn_done
                    // applies the new guest — the native → guest path, with
                    // the author put in place first. The old guest's own
                    // context never carries over (it can't); the briefing is
                    // what does.
                    const author = self.handoverAuthorModel() orelse {
                        self.sendTo(client, .{ .err = .{
                            .code = "guest_switch",
                            .msg = "no native model is configured to write the handover between guest agents; set [model] default to a native model",
                        } });
                        return;
                    };
                    const author_model = try self.gpa.dupe(u8, author);
                    errdefer self.gpa.free(author_model);
                    try self.store.setSessionModel(sm.sid, author);
                    self.gpa.free(session.model);
                    session.model = author_model;
                }
                const new_model = try self.gpa.dupe(u8, sm.model);
                errdefer self.gpa.free(new_model);
                if (needs_handover and !proto.isGuestModel(session.model) and proto.isGuestModel(sm.model)) {
                    // Keep the native model on the session until the handover
                    // turn finishes; the dispatcher applies pending_guest_model
                    // on turn_done. The native model writes a visible briefing.
                    if (session.pending_guest_model) |old| self.gpa.free(old);
                    session.pending_guest_model = new_model;
                    self.startHandover(session, sm.model) catch |err| {
                        session.pending_guest_model = null;
                        self.gpa.free(new_model);
                        if (err == error.SessionBusy) {
                            self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch model mid-turn" } });
                            return;
                        }
                        self.sendTo(client, .{ .err = .{ .code = "internal", .msg = "could not start handover" } });
                        return;
                    };
                    self.sendTo(client, .{ .ok = .{} });
                    return;
                }
                // A durable scrollback note before the swap: it survives
                // replay, shows on every client, and tells the next model what
                // changed under it. Guest handovers write their own briefing;
                // this is the ordinary same-lane switch.
                if (!std.mem.eql(u8, session.model, sm.model)) {
                    var note_buf: [256]u8 = undefined;
                    const note = std.fmt.bufPrint(&note_buf, "≡ model switched: {s} → {s}", .{
                        modelDisplayName(session.model),
                        modelDisplayName(sm.model),
                    }) catch "≡ model switched";
                    self.appendSessionNote(sm.sid, note);
                }
                try self.store.setSessionModel(sm.sid, sm.model);
                self.gpa.free(session.model);
                session.model = new_model;
                session.usage_credits.store(false, .release);
                session.forgetContext();
                self.store.setSessionContext(sm.sid, session.storedContext()) catch {};
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sm.sid);
            },
            .session_set_effort => |se| {
                const session = (try self.getOrLoadSession(se.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch effort mid-turn" } });
                    return;
                }
                try self.store.setSessionEffort(se.sid, se.effort);
                session.effort = se.effort;
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(se.sid);
            },
            .session_runtime => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (request.value) |value| {
                    if (self.rejectArchivedSession(client, session)) return;
                    const runtime: ?u64 = if (std.mem.eql(u8, value, "default")) null else config.parseDurationMs(value) catch {
                        self.sendTo(client, .{ .err = .{ .code = "runtime", .msg = "usage: /runtime [12h|off|default] (durations use s, m, or h)" } });
                        return;
                    };
                    try self.store.setSessionGuestRuntime(request.sid, runtime);
                    session.guest_max_runtime_live.store(runtime orelse std.math.maxInt(u64), .release);
                }
                const value = session.guest_max_runtime_live.load(.acquire);
                const uses_default = value == std.math.maxInt(u64);
                self.sendTo(client, .{ .session_runtime_result = .{
                    .sid = request.sid,
                    .max_runtime_ms = if (uses_default) self.cfg.guest_max_runtime_ms else value,
                    .uses_default = uses_default,
                } });
            },
            .session_autocompact => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (request.value) |value| {
                    if (self.rejectArchivedSession(client, session)) return;
                    const tokens: ?u64 = if (std.mem.eql(u8, value, "default")) null else config.parseTokenCount(value) catch {
                        self.sendTo(client, .{ .err = .{ .code = "autocompact", .msg = "usage: /autocompact [300k|off|default] (at least 20k tokens)" } });
                        return;
                    };
                    try self.store.setSessionGuestAutocompact(request.sid, tokens);
                    session.guest_autocompact_live.store(tokens orelse std.math.maxInt(u64), .release);
                }
                const value = session.guest_autocompact_live.load(.acquire);
                const uses_default = value == std.math.maxInt(u64);
                self.sendTo(client, .{ .session_autocompact_result = .{
                    .sid = request.sid,
                    .tokens = if (uses_default) self.cfg.guest_autocompact_tokens else value,
                    .uses_default = uses_default,
                } });
            },
            .session_set_plan_mode => |sp| {
                const session = (try self.getOrLoadSession(sp.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot change plan mode mid-turn" } });
                    return;
                }
                try self.store.setSessionPlanMode(sp.sid, sp.enabled);
                session.plan_mode = sp.enabled;
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sp.sid);
            },
            .session_set_sandbox => |ss| {
                const session = (try self.getOrLoadSession(ss.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (proto.isGuestModel(session.model)) {
                    self.sendTo(client, .{ .err = .{
                        .code = "guest",
                        .msg = "sandbox is Marlin's kernel profile; guest agents use their own permissions",
                    } });
                    return;
                }
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot toggle sandbox mid-turn" } });
                    return;
                }
                if (ss.enabled and self.sandbox_backend != .seatbelt) {
                    self.sendTo(client, .{ .err = .{
                        .code = "sandbox_unavailable",
                        .msg = "platform sandbox not verified on this daemon; per-call approvals retained",
                    } });
                    return;
                }
                session.sandbox_enabled = ss.enabled;
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(ss.sid);
            },
            .session_set_approvals => |sa| {
                const session = (try self.getOrLoadSession(sa.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                // Applies to the RUNNING turn too: the loop reads the live
                // mirror per call, and granting full access while a call is
                // parked on the gate resolves that prompt immediately —
                // /permissions full is most wanted exactly then.
                const mode = approval.Mode.parse(sa.approvals);
                try self.store.setSessionApprovals(sa.sid, mode);
                session.approval_mode = mode;
                session.approval_mode_live.store(@backingInt(mode), .release);
                if (mode == .auto) {
                    if (session.gate.isPending(self.io)) |pending| {
                        _ = session.gate.resolve(self.io, pending, .approved);
                    }
                }
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sa.sid);
            },
            .project_permissions => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (session.kind != .root) {
                    self.sendTo(client, .{ .err = .{ .code = "read_only", .msg = "project permissions belong to a root session" } });
                    return;
                }
                var memory = std.heap.ArenaAllocator.init(self.gpa);
                defer memory.deinit();
                const arena = memory.allocator();
                const project = project_permissions.projectRoot(arena, self.io, session.cwd) catch {
                    self.sendTo(client, .{ .err = .{ .code = "cwd_unavailable", .msg = "project directory unavailable" } });
                    return;
                };
                const saved = if (request.action == .show)
                    (project_permissions.read(arena, &self.store, project) catch {
                        self.sendTo(client, .{ .err = .{ .code = "permissions_invalid", .msg = "saved project permissions are invalid; clear them before retrying" } });
                        return;
                    }) orelse project_permissions.Profile{}
                else if (request.action == .clear) blk: {
                    try self.store.setProjectPermissions(project, null);
                    break :blk project_permissions.Profile{};
                } else blk: {
                    const protected = self.protected_roots orelse {
                        self.sendTo(client, .{ .err = .{ .code = "permissions_unavailable", .msg = "protected credential roots could not be resolved" } });
                        return;
                    };
                    const requested = if (std.mem.eql(u8, request.path, "~") or std.mem.startsWith(u8, request.path, "~/"))
                        try std.fmt.allocPrint(arena, "{s}{s}", .{ self.environ.get("HOME") orelse "", request.path[1..] })
                    else
                        request.path;
                    const action: project_permissions.Action = switch (request.action) {
                        .allow => .allow,
                        .revoke => .revoke,
                        .clear => .clear,
                        .show => unreachable,
                    };
                    break :blk project_permissions.update(arena, self.io, &self.store, session.cwd, action, requested, protected) catch |err| {
                        self.sendTo(client, .{ .err = .{ .code = "permission_path_refused", .msg = switch (err) {
                            error.ProtectedPath => "path includes protected credentials; grant a specific project or cache directory",
                            error.FileNotFound, error.NotDir => "grant an existing directory; create the intended location first",
                            error.ProjectPermissionPathChanged => "permission path changed while checking it; retry after inspecting the symlink",
                            else => "project permissions could not be saved; inspect or clear the existing grants",
                        } } });
                        return;
                    };
                };
                self.sendTo(client, .{ .project_permissions_result = .{ .sid = request.sid, .project = project, .write_roots = saved.write_roots } });
            },
            .session_set_network_filtering => |sn| {
                const session = (try self.getOrLoadSession(sn.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (proto.isGuestModel(session.model)) {
                    self.sendTo(client, .{ .err = .{
                        .code = "guest",
                        .msg = "dnsblock is Marlin's; guest-agent network access is not filtered here",
                    } });
                    return;
                }
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot toggle network filtering mid-turn" } });
                    return;
                }
                if (sn.enabled and !self.network.isActive()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "network_filter_unavailable",
                        .msg = if (config.networkPolicyConfigured(self.cfg))
                            "network policy is configured but no blocking rules loaded; reboot after connectivity returns"
                        else
                            "no network blocklist or explicit deny rules configured; update config and reboot",
                    } });
                    return;
                }
                session.network_filtering_enabled = sn.enabled;
                self.sendTo(client, .{ .ok = .{} });
                self.broadcastSessionUpsert(sn.sid);
            },
            .blob_get => |bg| {
                const bytes = self.store.getBlob(bg.hash) catch |err| {
                    self.sendTo(client, .{ .err = .{
                        .code = "blob",
                        .msg = if (err == error.NotFound) "full tool output expired or missing" else "could not read full tool output",
                    } });
                    return;
                };
                defer self.gpa.free(bytes);
                self.sendTo(client, .{ .blob_result = .{ .hash = bg.hash, .bytes = bytes } });
            },
            .sub => |s| {
                if (s.tail_limit > 0 and s.replay_limit > 0) {
                    self.sendTo(client, .{ .err = .{
                        .code = "bad_replay",
                        .msg = "tail_limit and replay_limit are mutually exclusive",
                    } });
                    return;
                }
                if (s.around_seq > 0 and (s.tail_limit == 0 or s.before_seq > 0 or s.from_seq > 0)) {
                    self.sendTo(client, .{ .err = .{
                        .code = "bad_replay",
                        .msg = "around_seq requires tail_limit and cannot be combined with replay bounds",
                    } });
                    return;
                }
                const bounded_forward = s.from_seq > 0 and s.replay_limit > 0;
                const centered = s.around_seq > 0;
                var caught_up = true;
                // Replay either a bounded newest/older window, a bounded
                // forward page, or the compatibility from_seq range.
                if (s.from_seq > 0 or s.tail_limit > 0) {
                    var replay_arena_state = std.heap.ArenaAllocator.init(self.gpa);
                    defer replay_arena_state.deinit();
                    var replay: std.ArrayList(block.Block) = .empty;
                    var send_start: usize = 0;
                    var send_count: usize = 0;
                    var page_has_older = false;
                    var page_has_newer = false;
                    if (s.tail_limit > 0) {
                        if (centered) {
                            const page_limit = @min(s.tail_limit, 512);
                            const older_limit = @max(@as(u32, 1), page_limit / 2);
                            page_has_older = try self.store.loadTailPageInto(
                                replay_arena_state.allocator(),
                                &replay,
                                s.sid,
                                s.around_seq +| 1,
                                older_limit,
                                max_replay_page_bytes / 2,
                            );
                            page_has_newer = try self.store.loadForwardPageInto(
                                replay_arena_state.allocator(),
                                &replay,
                                s.sid,
                                s.around_seq +| 1,
                                page_limit - older_limit,
                                max_replay_page_bytes / 2,
                            );
                        } else {
                            page_has_older = try self.store.loadTailPageInto(
                                replay_arena_state.allocator(),
                                &replay,
                                s.sid,
                                s.before_seq,
                                @min(s.tail_limit, 512),
                                max_replay_page_bytes,
                            );
                        }
                    } else if (bounded_forward) {
                        const page_limit = @min(s.replay_limit, 512);
                        const has_more = try self.store.loadForwardPageInto(
                            replay_arena_state.allocator(),
                            &replay,
                            s.sid,
                            s.from_seq,
                            page_limit,
                            max_replay_page_bytes,
                        );
                        send_count = replay.items.len;
                        caught_up = !has_more;
                    } else {
                        try self.store.loadBlocksInto(replay_arena_state.allocator(), &replay, s.sid, s.from_seq, 1_000_000);
                    }
                    if (centered) {
                        send_count = replay.items.len;
                        caught_up = !page_has_newer;
                    } else if (s.tail_limit > 0) {
                        // Keep a newest suffix when the row window exceeds
                        // the byte budget; backwards pagination can fetch the
                        // omitted prefix later without losing the live edge.
                        var selected_bytes: usize = 0;
                        send_start = replay.items.len;
                        while (send_start > 0) {
                            const candidate = replay.items[send_start - 1];
                            const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = s.sid, .b = candidate } });
                            defer self.gpa.free(line);
                            if (send_count > 0 and line.len > max_replay_page_bytes -| selected_bytes) break;
                            selected_bytes +|= line.len;
                            send_start -= 1;
                            send_count += 1;
                        }
                    } else if (bounded_forward) {
                        var selected_bytes: usize = 0;
                        var byte_count: usize = 0;
                        while (byte_count < send_count) : (byte_count += 1) {
                            const candidate = replay.items[byte_count];
                            const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = s.sid, .b = candidate } });
                            defer self.gpa.free(line);
                            if (byte_count > 0 and line.len > max_replay_page_bytes -| selected_bytes) {
                                send_count = byte_count;
                                caught_up = false;
                                break;
                            }
                            selected_bytes +|= line.len;
                        }
                    } else {
                        // Compatibility clients have no paging marker, so
                        // truncating here would silently create a transcript
                        // gap. Current clients use bounded forward replay.
                        send_count = replay.items.len;
                    }
                    const sent = replay.items[send_start .. send_start + send_count];
                    for (sent) |replayed| {
                        self.sendTo(client, .{ .blk = .{ .sid = s.sid, .b = replayed } });
                    }
                    if (s.tail_limit > 0 or s.replay_done or bounded_forward) {
                        const replay_has_newer = (bounded_forward and !caught_up) or (centered and page_has_newer);
                        const latest_plan = if (!replay_has_newer)
                            try self.store.loadLatestPlan(replay_arena_state.allocator(), s.sid)
                        else
                            null;
                        self.sendTo(client, .{ .replay_done = .{
                            .sid = s.sid,
                            .oldest_seq = if (send_count > 0) sent[0].seq else 0,
                            .newest_seq = if (send_count > 0) sent[send_count - 1].seq else 0,
                            .has_older = s.tail_limit > 0 and
                                (page_has_older or (send_count > 0 and sent[0].seq > 1)),
                            .has_newer = replay_has_newer,
                            .forward = bounded_forward,
                            .plan_items = if (latest_plan) |plan| plan.items else &.{},
                            .plan_pinned = if (latest_plan) |plan| plan.pinned else false,
                        } });
                    }
                }
                if (s.prompt_history_limit > 0) {
                    var history_arena = std.heap.ArenaAllocator.init(self.gpa);
                    defer history_arena.deinit();
                    const entries = try self.store.recentSessionInputs(history_arena.allocator(), s.sid, @min(s.prompt_history_limit, 200));
                    var history_bytes: usize = 0;
                    var history_count: usize = 0;
                    for (entries) |entry| {
                        if (entry.text.len > 2 * 1024 * 1024 -| history_bytes) break;
                        history_bytes += entry.text.len;
                        history_count += 1;
                    }
                    self.sendTo(client, .{ .input_history_result = .{ .entries = entries[0..history_count], .sid = s.sid } });
                }
                if ((bounded_forward and !caught_up) or (centered and !caught_up)) {
                    // Do not fan live blocks into a partially replayed client:
                    // a later seq would advance its de-dup cursor past the
                    // next durable page. The final page atomically transitions
                    // to live because this dispatcher serializes both paths.
                    for (client.subs.items, 0..) |sid, i| {
                        if (sid == s.sid) {
                            _ = client.subs.swapRemove(i);
                            break;
                        }
                    }
                    return;
                }
                const new_subscription = !client.subscribed(s.sid);
                const new_skill_catalog = s.skill_catalog and !client.skill_catalog;
                if (s.skill_catalog) client.skill_catalog = true;
                if (new_subscription) try client.subs.append(self.gpa, s.sid);
                if (client.skill_catalog and (new_subscription or new_skill_catalog)) self.publishSkillCatalog(s.sid, client);
                const session = try self.getOrLoadSession(s.sid);
                const state: proto.SessionState = if (session) |ses| blk: {
                    // A subscriber returned: the release-when-unwatched
                    // eviction reason is gone; do not tear this session down
                    // at turn_done under a watching client. Kill/archive
                    // eviction stays (those sessions are archived).
                    if (!ses.archived) ses.evict_when_idle = false;
                    if (ses.pending_approval_line) |line| self.sendLine(client, line);
                    ses.guest_activity_mutex.lockUncancelable(self.io);
                    if (ses.guest_activity.len > 0) self.sendTo(client, .{ .guest_activity = .{
                        .sid = s.sid,
                        .items = ses.guest_activity,
                    } });
                    ses.guest_activity_mutex.unlock(self.io);
                    break :blk ses.state;
                } else .idle;
                // The gauge before status, as at turn end: a reattached
                // client otherwise shows nothing until the next turn ends.
                if (session != null) self.sendTo(client, self.sessionMeta(s.sid, 0, 0));
                const status_now = nowMs(self.io);
                self.sendTo(client, .{ .status = .{
                    .sid = s.sid,
                    .state = state,
                    .pause = if (session) |ses| sessionPauseState(ses) else .none,
                    .phase = if (session) |ses| if (state == .running or state == .awaiting_approval)
                        @fromBackingInt(@intCast(ses.phase.load(.acquire)))
                    else
                        null else null,
                    .turn_ms = if (session) |ses| if (state == .running or state == .awaiting_approval)
                        elapsedSince(ses.turn_started_at_ms.load(.acquire), status_now)
                    else
                        null else null,
                    .phase_ms = if (session) |ses| if (state == .running or state == .awaiting_approval)
                        elapsedSince(ses.phase_started_at_ms.load(.acquire), status_now)
                    else
                        null else null,
                    .usage_credits = if (session) |ses| ses.usage_credits.load(.acquire) else false,
                    .guest_pid = if (session) |ses| ses.guest_pid.load(.acquire) else 0,
                } });
                // Mid-stream: the text so far, whole, or the client would
                // start it at whatever chunk came next ("est" for "Test").
                if (session) |ses| if (state == .running or state == .awaiting_approval) {
                    if (ses.live_reasoning.items.len > 0)
                        self.sendTo(client, .{ .reasoning_delta = .{ .sid = s.sid, .turn_id = 0, .text = ses.live_reasoning.items, .replace = true } });
                    if (ses.live_text.items.len > 0)
                        self.sendTo(client, .{ .delta = .{ .sid = s.sid, .turn_id = 0, .text = ses.live_text.items, .replace = true } });
                };
                const draft = self.store.getSessionDraft(s.sid) catch "";
                defer if (draft.len > 0) self.gpa.free(draft);
                if (draft.len > 0) self.sendTo(client, .{ .draft = .{ .sid = s.sid, .text = draft } });
                if (session) |ses| if (self.queuedLine(ses, false)) |line| {
                    defer self.gpa.free(line);
                    self.sendLine(client, line);
                };
            },
            .voice_status => self.sendVoiceStatus(client),
            .voice_set => |vs| {
                voice_host.set(self.gpa, self.io, self.environ, vs.enabled, vs.mode) catch |err| {
                    self.sendTo(client, .{ .err = .{ .code = "voice", .msg = if (err == error.NotSetUp) "voice isn't set up on the daemon's machine: /voice setup" else "could not change [voice] on the daemon's machine" } });
                    return;
                };
                self.sendVoiceStatus(client);
            },
            .voice_setup => |vs| self.startVoiceSetup(client, vs.engine, vs.mode),
            .voice_setup_cancel => if (self.voice_setup_job) |job| job.progress.cancel.store(true, .release),
            .voice_transcribe => |vt| self.startVoiceTranscribe(client, vt.request_id, vt.audio_base64),
            .session_draft => |d| self.store.setSessionDraft(d.sid, d.text) catch |err|
                std.log.warn("could not keep the draft of session {d}: {t}", .{ d.sid, err }),
            .unsub => |u| {
                for (client.subs.items, 0..) |sid, i| {
                    if (sid == u.sid) {
                        _ = client.subs.swapRemove(i);
                        break;
                    }
                }
                self.sendTo(client, .{ .ok = .{} });
                self.releaseSessionIfUnused(u.sid);
            },
            .unqueue => |uq| {
                const session = (self.getOrLoadSession(uq.sid) catch null) orelse {
                    self.sendInputError(client, uq.request_id, "no_session", "unknown session");
                    return;
                };
                var taken: ?proto.QueuedInput = null;
                session.steer_mutex.lockUncancelable(self.io);
                for (session.steer_queue.items, 0..) |queued, i| if (queued.id == uq.id) {
                    taken = session.steer_queue.orderedRemove(i);
                    break;
                };
                const sent = for (session.steer_sent.items) |queued| {
                    if (queued.id == uq.id) break true;
                } else false;
                session.steer_mutex.unlock(self.io);
                if (sent) {
                    self.sendInputError(client, uq.request_id, "not_queued", "already sent: the agent reads it at its next step");
                    return;
                }
                if (taken) |queued| queued.input.deinit(self.gpa);
                const removed = taken != null or (self.store.deletePausedInput(uq.sid, uq.id) catch false);
                if (!removed) {
                    self.sendInputError(client, uq.request_id, "not_queued", "already sent");
                    return;
                }
                self.sendTo(client, .{ .ok = .{ .request_id = uq.request_id } });
                self.publishQueue(session);
            },
            .input => |inp| {
                const session = (self.getOrLoadSession(inp.sid) catch {
                    self.sendInputError(client, inp.request_id, "store", "could not load session");
                    return;
                }) orelse {
                    self.sendInputError(client, inp.request_id, "no_session", "unknown session");
                    return;
                };
                if (session.pause_requested.load(.acquire) or self.pending_reboot != null) {
                    self.sendInputError(client, inp.request_id, "paused", "session is pausing or paused; use /resume before sending input");
                    return;
                }
                if (self.sessionShell(inp.sid) != null) {
                    self.sendInputError(client, inp.request_id, "shell", "this session is a shell; exit it (Ctrl+D) to talk to the agent");
                    return;
                }
                if (session.archived) {
                    self.sendInputError(
                        client,
                        inp.request_id,
                        "archived",
                        "unarchive the session before modifying it",
                    );
                    return;
                }
                var invocation_index = if (inp.skill != null)
                    self.extensions.skill_index.forProject(self.io, session.cwd) catch {
                        self.sendInputError(client, inp.request_id, "skill", "could not discover skills for this working directory");
                        return;
                    }
                else
                    null;
                defer if (invocation_index) |*index| index.deinit();
                const expanded = if (inp.skill) |skill|
                    invocation_index.?.renderInvocation(self.gpa, skill.name, skill.arguments) catch |err| {
                        const skill_error = switch (err) {
                            error.UnknownSkill => "unknown skill; install it in .agents/skills or a configured skills directory (reload user skills with /mcp reload)",
                            else => "could not render skill instructions",
                        };
                        self.sendInputError(client, inp.request_id, "skill", skill_error);
                        return;
                    }
                else
                    null;
                defer if (expanded) |text| self.gpa.free(text);
                const input_text = expanded orelse inp.text;
                const display_text: ?[]const u8 = if (expanded != null) inp.text else null;
                if (session.state == .running or session.state == .awaiting_approval) {
                    // Approval is a parked phase of the same turn. Input stays
                    // a steer for that turn; it must never create a competitor.
                    const owned = self.prepareSteerInput(session.model, input_text, display_text, inp.attachments) catch |err| {
                        self.sendInputError(client, inp.request_id, "attachment", attachmentErrorMessage(err));
                        return;
                    };
                    session.steer_mutex.lockUncancelable(self.io);
                    if (!session.steer_accepting) {
                        session.steer_mutex.unlock(self.io);
                        owned.deinit(self.gpa);
                        self.sendInputError(
                            client,
                            inp.request_id,
                            "not_steerable",
                            "the active operation is finishing or cannot be steered; message was not sent",
                        );
                        return;
                    }
                    session.steer_queue.append(self.gpa, .{ .id = ids.next(self.io), .input = owned }) catch {
                        session.steer_mutex.unlock(self.io);
                        owned.deinit(self.gpa);
                        self.sendInputError(client, inp.request_id, "internal", "could not queue input");
                        return;
                    };
                    session.steer_mutex.unlock(self.io);
                    // A human spoke: any agent message chain starts over.
                    session.startAgentChain(0);
                    self.sendTo(client, .{ .ok = .{ .request_id = inp.request_id } });
                    self.publishQueue(session);
                    self.releaseWaitsForInput(session.id, "the user");
                    return;
                }
                session.startAgentChain(0);
                const attachments = self.prepareAttachments(inp.attachments) catch |err| {
                    self.sendInputError(client, inp.request_id, "attachment", attachmentErrorMessage(err));
                    return;
                };
                defer freeMediaRefs(self.gpa, attachments);
                self.startInputTurn(session, input_text, attachments, false, display_text) catch |err| {
                    if (err == error.SessionBusy) {
                        self.sendInputError(client, inp.request_id, "busy", "session already has an active turn");
                        return;
                    }
                    self.sendInputError(client, inp.request_id, "internal", "could not start turn");
                    return;
                };
                // A root tab describes its latest substantive task. Generic
                // follow-ups, steers and /rename titles preserve it; child
                // titles stay fixed to the prompt that created the child.
                if (turnTitle(session.kind, session.title_state, inp.text)) |title| {
                    if (self.store.setSessionTitle(inp.sid, title)) |_| {
                        session.title_state = .auto;
                        self.broadcastSessionUpsert(inp.sid);
                    } else |_| {}
                }
                self.sendTo(client, .{ .ok = .{ .request_id = inp.request_id } });
            },
            .approve => |a| {
                const session = self.sessions.get(a.sid) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                const id = std.fmt.parseInt(u64, a.approval_id, 10) catch {
                    self.sendTo(client, .{ .err = .{ .code = "bad_approval", .msg = "bad approval id" } });
                    return;
                };
                const verdict: approval.Verdict = switch (a.decision) {
                    .granted => .approved,
                    .denied => .denied,
                };
                self.answerApproval(session, id, verdict);
                self.sendTo(client, .{ .ok = .{} });
            },
            .question_answer => |qa| {
                const session = self.sessions.get(qa.sid) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                const id = std.fmt.parseInt(u64, qa.question_id, 10) catch {
                    self.sendTo(client, .{ .err = .{ .code = "bad_question", .msg = "bad question id" } });
                    return;
                };
                const answer = std.mem.trim(u8, qa.answer, " \t\r\n");
                if (answer.len == 0 or answer.len > 8192) {
                    self.sendTo(client, .{ .err = .{ .code = "bad_question", .msg = "answers are 1..8192 bytes" } });
                    return;
                }
                try self.answerQuestion(session, id, answer);
                self.sendTo(client, .{ .ok = .{} });
            },
            .cc_question => |cq| {
                const session = self.sessions.get(cq.sid) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                // Background children have nobody to ask; refuse rather than
                // park a prompt no one will see.
                if (session.kind != .root) {
                    self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                    return;
                }
                if (session.pause_requested.load(.acquire) or session.cancel.load(.acquire) or session.cc_question_pending != null or cq.question.len == 0 or cq.question.len > 4096) {
                    self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                    return;
                }
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const options = parseQuestionOptions(arena_state.allocator(), cq.options_json) orelse {
                    self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                    return;
                };
                const question_id = ids.next(self.io);
                var id_buf: [24]u8 = undefined;
                const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{question_id}) catch unreachable;
                const line = try proto.encode(self.gpa, proto.DaemonMsg{ .question_request = .{
                    .sid = cq.sid,
                    .question_id = id_str,
                    .question = cq.question,
                    .options = options,
                } });
                if (session.cc_question_pending == null) session.park_clock.begin(self.io, nowMs(self.io));
                session.cc_question_pending = .{ .approval_id = question_id, .client_id = client.id };
                if (session.pending_approval_line) |old| self.gpa.free(old);
                session.pending_approval_line = line;
                session.phase_started_at_ms.store(nowMs(self.io), .release);
                session.phase.store(@backingInt(proto.TurnPhase.approval), .release);
                session.state = .awaiting_approval;
                self.store.setSessionStatus(cq.sid, "awaiting_approval") catch {};
                self.refusePendingRebootForApproval();
                self.fanOutActionableLine(cq.sid, line);
                self.broadcastStatus(cq.sid, .awaiting_approval);
                self.needsUser(cq.sid, true, null);
                // No reply yet: cc_question_result is sent when a client
                // answers (or the bridge/turn goes away).
            },
            .cc_approval => |ca| {
                const session = self.sessions.get(ca.sid) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (session.pause_requested.load(.acquire) or session.cancel.load(.acquire)) {
                    self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .denied, .message = "session suspended; request approval again after resume" } });
                    return;
                }
                // Guest CHILDREN (council reviewers) are read-only by bridge
                // enforcement — checked before any mode, so neither yolo nor
                // /permissions can hand a reviewer write access. Mutations
                // are denied outright, never parked: a background child must
                // not raise surprise prompts mid-council.
                if (session.kind != .root) {
                    const allowed = permissions.ccReadOnlyAllow(ca.tool);
                    self.sendTo(client, .{ .cc_approval_result = .{
                        .sid = ca.sid,
                        .decision = if (allowed) .granted else .denied,
                        .message = if (allowed) null else "read-only reviewer: this child session may read and search, never edit or run commands — answer from what you can read",
                    } });
                    return;
                }
                // Policy first: auto sessions and workspace-scoped calls are
                // answered instantly (docs/PERMISSIONS.md auto-inside).
                const mode: approval.Mode = @fromBackingInt(@intCast(session.approval_mode_live.load(.acquire)));
                if (mode == .auto or
                    permissions.ccAutoAllow(self.gpa, self.io, session.cwd, ca.tool, ca.args_json))
                {
                    self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .granted } });
                    return;
                }
                if (std.mem.eql(u8, ca.tool, "Edit") or std.mem.eql(u8, ca.tool, "Write") or std.mem.eql(u8, ca.tool, "MultiEdit") or std.mem.eql(u8, ca.tool, "NotebookEdit")) {
                    var memory = std.heap.ArenaAllocator.init(self.gpa);
                    defer memory.deinit();
                    const arena = memory.allocator();
                    const args = std.json.parseFromSliceLeaky(struct {
                        file_path: ?[]const u8 = null,
                        notebook_path: ?[]const u8 = null,
                        path: ?[]const u8 = null,
                    }, arena, ca.args_json, .{ .ignore_unknown_fields = true }) catch null;
                    const saved = project_permissions.load(arena, self.io, &self.store, session.cwd) catch null;
                    if (args != null and saved != null) {
                        if (args.?.file_path orelse args.?.notebook_path orelse args.?.path) |path| {
                            if (!permissions.isProtectedPath(path) and project_permissions.allowsPath(arena, self.io, saved.?.write_roots, session.cwd, path)) {
                                self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .granted } });
                                return;
                            }
                        }
                    }
                }
                if (session.cc_pending != null) {
                    // The bridge serializes prompts; a second concurrent
                    // asker is a protocol violation, not a queue.
                    self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .denied } });
                    return;
                }
                // Park it on the approval bar exactly like a native ask:
                // same approval_request wire, same awaiting state, answered
                // by the same approve message (see resolveCcPending).
                const approval_id = ids.next(self.io);
                var id_buf: [24]u8 = undefined;
                const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{approval_id}) catch unreachable;
                const line = try proto.encode(self.gpa, proto.DaemonMsg{ .approval_request = .{
                    .sid = ca.sid,
                    .approval_id = id_str,
                    .call_id = "cc",
                    .tool = ca.tool,
                    .args_json = ca.args_json,
                } });
                if (session.cc_pending == null) session.park_clock.begin(self.io, nowMs(self.io));
                session.cc_pending = .{ .approval_id = approval_id, .client_id = client.id };
                if (session.pending_approval_line) |old| self.gpa.free(old);
                session.pending_approval_line = line;
                session.phase_started_at_ms.store(nowMs(self.io), .release);
                session.phase.store(@backingInt(proto.TurnPhase.approval), .release);
                session.state = .awaiting_approval;
                self.store.setSessionStatus(ca.sid, "awaiting_approval") catch {};
                self.refusePendingRebootForApproval();
                self.fanOutActionableLine(ca.sid, line);
                self.broadcastStatus(ca.sid, .awaiting_approval);
                self.needsUser(ca.sid, true, null);
                // Deliberately no reply yet: cc_approval_result is sent when
                // a client answers (or the bridge/turn goes away).
            },
            .session_compact => |sc| {
                const session = (try self.getOrLoadSession(sc.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot compact mid-turn" } });
                    return;
                }
                if (proto.isGuestModel(session.model)) {
                    if (session.turn_thread) |t| {
                        t.join();
                        session.turn_thread = null;
                    }
                    self.startGuestCompact(session, sc.instructions) catch |err| {
                        self.sendTo(client, .{ .err = .{
                            .code = if (err == error.SessionPaused) "paused" else "busy",
                            .msg = if (err == error.SessionPaused) "session is paused; /resume before compacting" else "cannot compact mid-turn",
                        } });
                        return;
                    };
                    self.sendTo(client, .{ .ok = .{} });
                    return;
                }
                if (session.turn_thread) |t| {
                    t.join();
                    session.turn_thread = null;
                }
                if (session.pause_requested.load(.acquire)) return error.SessionPaused;
                const job = try self.gpa.create(TurnJob);
                errdefer self.gpa.destroy(job);
                const cwd = try self.gpa.dupe(u8, session.cwd);
                errdefer self.gpa.free(cwd);
                const model = try self.gpa.dupe(u8, session.model);
                errdefer self.gpa.free(model);
                const text = try self.gpa.dupe(u8, "");
                errdefer self.gpa.free(text);
                job.* = .{
                    .daemon = self,
                    .sid = session.id,
                    .cwd = cwd,
                    .model = model,
                    .effort = session.effort,
                    .text = text,
                    .attachments = &.{},
                    .sandbox_enabled = session.sandbox_enabled,
                    .network_filtering_enabled = session.network_filtering_enabled,
                    .kind = session.kind,
                    .max_rounds = session.max_rounds,
                    .approval_mode = session.approval_mode,
                    .plan_mode = false,
                    .cancel = &session.cancel,
                    .session = session,
                };
                session.steer_mutex.lockUncancelable(self.io);
                session.steer_accepting = false;
                session.steer_mutex.unlock(self.io);
                const started_at = nowMs(self.io);
                job.started_at_ms = started_at;
                session.turn_started_at_ms.store(started_at, .release);
                session.phase_started_at_ms.store(started_at, .release);
                session.phase.store(@backingInt(proto.TurnPhase.starting), .release);
                session.state = .running;
                const thread = std.Thread.spawn(.{}, compactMain, .{job}) catch |err| {
                    session.state = .idle;
                    session.turn_thread = null;
                    session.phase_started_at_ms.store(nowMs(self.io), .release);
                    session.phase.store(@backingInt(proto.TurnPhase.idle), .release);
                    return err;
                };
                session.turn_thread = thread;
                self.store.setSessionStatus(session.id, "running") catch {};
                self.broadcastStatus(session.id, .running);
                self.sendTo(client, .{ .ok = .{} });
            },
            .model_list => {
                // Fresh cache → answer immediately.
                if (self.catalog.items.len > 0 and nowMs(self.io) - self.catalog_fetched_at < catalog_ttl_ms) {
                    self.sendCatalog(client);
                    return;
                }
                // Stale/empty → queue this client for the in-flight or newly
                // started fetch so every waiter receives the full catalog when
                // catalog_ready lands instead of getting a partial reply early.
                if (!self.addCatalogWaiter(client.id)) {
                    self.sendCatalog(client);
                    return;
                }
                if (self.catalog_fetching) return;
                self.catalog_fetching = true;
                self.catalog_cancel.store(false, .release);
                self.catalog_thread = std.Thread.spawn(.{}, catalogFetchMain, .{self}) catch {
                    self.catalog_fetching = false;
                    self.flushCatalogWaiters(null);
                    return;
                };
            },
            .setup_status => |request| self.sendSetupStatus(client, request.probe_guests),
            .setup_apply => |request| {
                if (self.anySessionBusy()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "busy",
                        .msg = "wait for running turns before changing provider setup",
                    } });
                    return;
                }
                if (request.model.len == 0 or request.model.len > 512 or
                    request.provider_name.len > 64 or request.base_url.len > 2048 or
                    request.api_key_env.len > 128 or request.credential.len > 64 * 1024)
                {
                    self.sendTo(client, .{ .err = .{ .code = "setup", .msg = "provider setup contains an invalid field" } });
                    return;
                }
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;

                if (proto.guestBackend(request.model)) |backend| {
                    const available = switch (backend) {
                        .claude_code => self.claudeCodeAuthenticated(),
                        .codex => self.codexAuthenticated(),
                        .muse => self.museAuthenticated(),
                        // agy has no status command and keeps its sign-in in
                        // the keychain; a turn without one says so itself.
                        .agy => self.agyAvailable(),
                    };
                    if (!available) {
                        self.sendTo(client, .{ .err = .{
                            .code = "guest_unavailable",
                            .msg = "that guest agent is not installed or authenticated on the daemon host",
                        } });
                        return;
                    }
                }
                if (request.credential.len > 0) {
                    if (!credentials.allowedKey(request.api_key_env) or request.api_key_env.len == 0) {
                        self.sendTo(client, .{ .err = .{
                            .code = "credential_name",
                            .msg = "credential name is outside Marlin's protected secret policy",
                        } });
                        return;
                    }
                    credentials.store(
                        self.gpa,
                        self.io,
                        self.environ,
                        request.api_key_env,
                        request.credential,
                    ) catch {
                        self.sendTo(client, .{ .err = .{ .code = "credentials", .msg = "could not save credentials on the daemon host" } });
                        return;
                    };
                    // A real process environment value retains precedence.
                    if (self.environ.get(request.api_key_env) == null or self.environ.get(request.api_key_env).?.len == 0) {
                        try self.environ.put(
                            try self.environ.allocator.dupe(u8, request.api_key_env),
                            try self.environ.allocator.dupe(u8, request.credential),
                        );
                    }
                }

                const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                    return;
                };
                defer self.gpa.free(previous);
                config.setProviderSetup(
                    self.gpa,
                    self.io,
                    self.environ,
                    request.model,
                    request.provider_name,
                    request.base_url,
                    request.api_key_env,
                ) catch |err| {
                    std.log.warn("could not persist provider setup: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "config", .msg = "provider setup is invalid or could not be saved" } });
                    return;
                };
                self.reloadExtensions() catch |err| {
                    std.log.warn("config reload after provider setup failed: {t}", .{err});
                    config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                        std.log.err("provider setup config rollback failed: {t}", .{restore_err});
                    };
                    self.sendTo(client, .{ .err = .{ .code = "config", .msg = "provider setup could not be activated; config change was rolled back" } });
                    return;
                };

                // Resolve structurally against the newly loaded config and
                // credential map. Guest binaries and login state were checked
                // above; native network credentials are exercised on first use.
                const probe = registry.resolve(self.gpa, self.environ, self.cfg, request.model) catch |err| {
                    std.log.warn("provider setup resolve failed: {t}", .{err});
                    config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                        std.log.err("provider setup rollback after resolve failure failed: {t}", .{restore_err});
                    };
                    self.reloadExtensions() catch |reload_err| {
                        std.log.err("provider setup runtime rollback failed: {t}", .{reload_err});
                    };
                    self.sendTo(client, .{ .err = .{ .code = "provider", .msg = "the selected model is not usable with this setup" } });
                    return;
                };
                probe.deinit(self.gpa);

                var session_updated = false;
                if (request.replace_empty_session and session.state == .idle and
                    !(self.store.sessionHasBlocks(session.id) catch true))
                {
                    try self.store.setSessionModel(session.id, request.model);
                    const owned = try self.gpa.dupe(u8, request.model);
                    self.gpa.free(session.model);
                    session.model = owned;
                    session.usage_credits.store(false, .release);
                    session_updated = true;
                    self.broadcastSessionUpsert(session.id);
                }
                self.refreshSecrets();
                self.sendTo(client, .{ .setup_result = .{
                    .model = request.model,
                    .session_updated = session_updated,
                } });
            },
            .mcp_list => self.sendMcpStatus(client),
            .council_list => try self.sendCouncilList(client),
            .council_set => |cs| {
                config.setCouncil(self.gpa, self.io, self.environ, cs.name, cs.models) catch |err| {
                    self.sendTo(client, .{ .err = .{ .code = "council", .msg = switch (err) {
                        error.CouncilMissingModels => "a council needs at least one model",
                        error.CouncilBadModel => "models must be registry-form ids (provider/model)",
                        error.InvalidExtensionName => "council names are letters, digits, - and _",
                        else => "could not persist council to config.toml",
                    } } });
                    return;
                };
                try self.sendCouncilList(client);
            },
            .council_remove => |cr| {
                config.removeCouncil(self.gpa, self.io, self.environ, cr.name) catch |err| {
                    self.sendTo(client, .{ .err = .{ .code = "council", .msg = switch (err) {
                        error.UnknownCouncil => "no council by that name",
                        else => "could not update config.toml",
                    } } });
                    return;
                };
                try self.sendCouncilList(client);
            },
            .plan_clear => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session", .request_id = request.request_id } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot clear a plan mid-turn", .request_id = request.request_id } });
                    return;
                }
                self.sendTo(client, .{ .plan_clear_result = .{
                    .sid = request.sid,
                    .cleared = try self.clearLatestPlan(request.sid),
                    .request_id = request.request_id,
                } });
            },
            .plan_accept => |request| {
                const session = (try self.getOrLoadSession(request.sid)) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session", .request_id = request.request_id } });
                    return;
                };
                if (self.rejectArchivedSession(client, session)) return;
                if (!session.plan_mode) {
                    self.sendTo(client, .{ .err = .{ .code = "not_plan_mode", .msg = "session is not in Plan mode", .request_id = request.request_id } });
                    return;
                }
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot accept a plan mid-turn", .request_id = request.request_id } });
                    return;
                }
                try self.store.setSessionPlanMode(request.sid, false);
                session.plan_mode = false;
                self.broadcastSessionUpsert(request.sid);
                self.startTurnWithOptions(session, plan_accept_prompt, &.{}, true) catch |err| {
                    try self.store.setSessionPlanMode(request.sid, true);
                    session.plan_mode = true;
                    self.broadcastSessionUpsert(request.sid);
                    if (err == error.SessionBusy) {
                        self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "session already has an active turn", .request_id = request.request_id } });
                        return;
                    }
                    return err;
                };
                self.sendTo(client, .{ .ok = .{ .request_id = request.request_id } });
            },
            .plugin => |request| {
                if (self.plugin_thread != null) {
                    self.sendTo(client, .{ .plugin_result = .{ .ok = false, .message = "Another plugin command is still running." } });
                    return;
                }
                const cwd = if (request.sid) |sid| blk: {
                    const session = (try self.getOrLoadSession(sid)) orelse {
                        self.sendTo(client, .{ .plugin_result = .{ .ok = false, .message = "Unknown session." } });
                        return;
                    };
                    break :blk session.cwd;
                } else request.cwd;
                const job = try self.gpa.create(PluginJob);
                errdefer self.gpa.destroy(job);
                const argument = try self.gpa.dupe(u8, request.command.argument);
                errdefer self.gpa.free(argument);
                const owned_cwd = try self.gpa.dupe(u8, cwd);
                errdefer self.gpa.free(owned_cwd);
                job.* = .{ .daemon = self, .client_id = client.id, .command = .{ .action = request.command.action, .argument = argument }, .cwd = owned_cwd };
                self.plugin_thread = try std.Thread.spawn(.{}, pluginMain, .{job});
            },
            .mcp_restart => |request| {
                if (self.anySessionBusy()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "busy",
                        .msg = "wait for running turns before restarting an MCP server",
                    } });
                    return;
                }
                _ = self.extensions.restartMcp(request.name) catch |err| {
                    self.sendTo(client, .{ .err = .{
                        .code = if (err == error.UnknownMcpServer) "no_mcp_server" else "mcp_restart",
                        .msg = if (err == error.UnknownMcpServer) "unknown MCP server" else "could not rebuild MCP tools",
                    } });
                    return;
                };
                self.sendMcpStatus(client);
            },
            .mcp_login => |request| {
                if (request.callback) |callback| {
                    const job = self.pendingLogin(request.name) orelse {
                        self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = "No login in progress for that server; run /mcp login <name> first." } });
                        return;
                    };
                    job.deliver(callback) catch {
                        self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = "That does not look like the sign-in redirect URL (it should contain ?code=…&state=…)." } });
                        return;
                    };
                    job.paste_client_id = client.id;
                    if (client.id != job.client_id)
                        self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = "Finishing sign-in…", .done = false } });
                    return;
                }
                const server = self.extensions.mcpServer(request.name) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_mcp_server", .msg = "unknown MCP server" } });
                    return;
                };
                if (!server.isRemote()) {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_login", .msg = "only remote (url) MCP servers sign in" } });
                    return;
                }
                if (self.pendingLogin(request.name)) |previous| previous.cancel();
                const auth_path = try mcp_oauth.storePath(self.gpa, self.environ);
                defer self.gpa.free(auth_path);
                try self.mcp_logins.ensureUnusedCapacity(self.gpa, 1);
                const job = mcp_login.start(self.gpa, self.io, self.environ, client.id, request.name, server.url.?, server.lastChallenge() orelse "", auth_path, .{
                    .ctx = self,
                    .func = mcpLoginNotify,
                }) catch |err| {
                    const text = try std.fmt.allocPrint(self.gpa, "could not start login: {t}", .{err});
                    defer self.gpa.free(text);
                    self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = text } });
                    return;
                };
                self.mcp_logins.appendAssumeCapacity(job);
                self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = "Finding where to sign in…", .done = false } });
            },
            .mcp_logout => |request| {
                const server = self.extensions.mcpServer(request.name) orelse {
                    self.sendTo(client, .{ .err = .{ .code = "no_mcp_server", .msg = "unknown MCP server" } });
                    return;
                };
                if (self.pendingLogin(request.name)) |job| job.cancel();
                const auth_path = try mcp_oauth.storePath(self.gpa, self.environ);
                defer self.gpa.free(auth_path);
                mcp_oauth.save(self.gpa, self.io, auth_path, request.name, null) catch |err| {
                    const text = try std.fmt.allocPrint(self.gpa, "could not remove stored credentials: {t}", .{err});
                    defer self.gpa.free(text);
                    self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = text } });
                    return;
                };
                if (server.isRemote() and !self.anySessionBusy()) _ = self.extensions.restartMcp(request.name) catch false;
                const text = try std.fmt.allocPrint(self.gpa, "Signed out of {s}; its tokens were deleted here (the server may still list the grant until you revoke it there)", .{request.name});
                defer self.gpa.free(text);
                self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = text } });
                self.sendMcpStatus(client);
            },
            .mcp_add => |request| {
                if (self.anySessionBusy()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "busy",
                        .msg = "wait for running turns before adding an MCP server",
                    } });
                    return;
                }
                if (request.cmd.len == 0) {
                    self.sendTo(client, .{ .err = .{ .code = "mcp_command", .msg = "MCP command cannot be empty" } });
                    return;
                }
                const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch |err| {
                    std.log.warn("could not snapshot MCP config: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                    return;
                };
                defer self.gpa.free(previous);
                config.addMcpServer(self.gpa, self.io, self.environ, request.name, request.cmd) catch |err| {
                    self.sendTo(client, .{ .err = .{
                        .code = if (err == error.DuplicateMcpServer) "mcp_exists" else "config",
                        .msg = if (err == error.DuplicateMcpServer) "an MCP server with that name already exists" else "could not add MCP server to config.toml",
                    } });
                    return;
                };
                self.reloadExtensions() catch |err| {
                    std.log.warn("extension reload after MCP add failed: {t}", .{err});
                    config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                        std.log.err("MCP config rollback failed: {t}", .{restore_err});
                    };
                    self.sendTo(client, .{ .err = .{ .code = "extensions", .msg = "could not rebuild extensions; config change was rolled back" } });
                    return;
                };
                self.sendMcpStatus(client);
            },
            .ui_set_tab_bar => |request| {
                config.setUiFlag(self.gpa, self.io, self.environ, "tab_bar", request.enabled) catch |err| {
                    std.log.warn("could not persist tab-bar preference: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "could not save tab-bar preference to config.toml",
                    } });
                    return;
                };
                self.cfg.ui_tab_bar = request.enabled;
                self.sendUiConfig(client);
            },
            .ui_set_bell => |request| {
                config.setUiFlag(self.gpa, self.io, self.environ, "bell", request.enabled) catch |err| {
                    std.log.warn("could not persist bell preference: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "could not save bell preference to config.toml",
                    } });
                    return;
                };
                self.cfg.ui_bell = request.enabled;
                self.sendUiConfig(client);
            },
            .ui_set_stream_pacing => |request| {
                config.setUiFlag(self.gpa, self.io, self.environ, "stream_pacing", request.enabled) catch |err| {
                    std.log.warn("could not persist stream-pacing preference: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "could not save stream-pacing preference to config.toml",
                    } });
                    return;
                };
                self.cfg.ui_stream_pacing = request.enabled;
                self.sendUiConfig(client);
            },
            .ui_set_brief_replies => |request| {
                config.setUiFlag(self.gpa, self.io, self.environ, "brief_agent_replies", request.enabled) catch |err| {
                    std.log.warn("could not persist brief-replies preference: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "could not save brief-replies preference to config.toml",
                    } });
                    return;
                };
                self.cfg.ui_brief_agent_replies = request.enabled;
                self.sendUiConfig(client);
            },
            .ui_set_screensaver => |request| {
                var duration_buf: [32]u8 = undefined;
                const duration = config.formatDuration(&duration_buf, request.after_ms) catch {
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "screensaver timeout must be zero or whole seconds",
                    } });
                    return;
                };
                config.setUiScreensaver(self.gpa, self.io, self.environ, duration, request.effect) catch |err| {
                    std.log.warn("could not persist screensaver preference: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "config",
                        .msg = "could not save screensaver preference to config.toml",
                    } });
                    return;
                };
                self.cfg.ui_screensaver_after_ms = request.after_ms;
                self.cfg.ui_screensaver_effect = config.canonicalScreensaverEffect(request.effect) catch unreachable;
                self.sendUiConfig(client);
            },
            .mcp_remove => |request| {
                if (self.anySessionBusy()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "busy",
                        .msg = "wait for running turns before removing an MCP server",
                    } });
                    return;
                }
                const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch |err| {
                    std.log.warn("could not snapshot MCP config: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                    return;
                };
                defer self.gpa.free(previous);
                config.removeMcpServer(self.gpa, self.io, self.environ, request.name) catch |err| {
                    self.sendTo(client, .{ .err = .{
                        .code = if (err == error.UnknownMcpServer) "no_mcp_server" else "config",
                        .msg = if (err == error.UnknownMcpServer) "unknown MCP server" else "could not remove MCP server from config.toml",
                    } });
                    return;
                };
                self.reloadExtensions() catch |err| {
                    std.log.warn("extension reload after MCP removal failed: {t}", .{err});
                    config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                        std.log.err("MCP config rollback failed: {t}", .{restore_err});
                    };
                    self.sendTo(client, .{ .err = .{ .code = "extensions", .msg = "could not rebuild extensions; config change was rolled back" } });
                    return;
                };
                self.sendMcpStatus(client);
            },
            .mcp_reload => {
                if (self.anySessionBusy()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "busy",
                        .msg = "wait for running turns before reloading extensions",
                    } });
                    return;
                }
                self.reloadExtensions() catch |err| {
                    std.log.warn("extension config reload failed: {t}", .{err});
                    self.sendTo(client, .{ .err = .{
                        .code = "extensions",
                        .msg = "config or extensions are invalid; existing MCP servers were left unchanged",
                    } });
                    return;
                };
                self.sendMcpStatus(client);
            },
            .session_pause => |request| {
                if (request.all) {
                    try self.pauseActiveSessions(false, request.force);
                } else {
                    const session = (try self.getOrLoadSession(request.sid)) orelse return error.NotFound;
                    if (session.kind != .root) {
                        self.sendTo(client, .{ .err = .{ .code = "child_session", .msg = "pause the parent session to suspend its child work" } });
                        return;
                    }
                    try self.pauseSessionTree(session, false, request.force);
                }
                self.sendTo(client, .{ .ok = .{} });
            },
            .session_resume => |request| {
                if (self.pending_reboot != null) {
                    self.sendTo(client, .{ .err = .{ .code = "reboot_pending", .msg = "wait for reboot before resuming" } });
                    return;
                }
                if (request.all) {
                    try self.resumePausedSessions(false);
                } else {
                    const session = (try self.getOrLoadSession(request.sid)) orelse return error.NotFound;
                    if (session.state == .running or session.state == .awaiting_approval) {
                        self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "session is still pausing; wait for paused before resuming" } });
                        return;
                    }
                    try self.resumeSession(session);
                }
                self.sendTo(client, .{ .ok = .{} });
            },
            .agent_tool => |at| self.agentTool(at.sid, at.caller, at.name, at.args_json, .{ .client = .{ .client_id = client.id, .request_id = at.request_id } }),
            .attention_watch => client.watches_attention = true,
            .interrupt => |i| {
                const result = self.cancelSessionTree(i.sid);
                if (i.report)
                    self.sendTo(client, .{ .interrupt_result = result })
                else
                    self.sendTo(client, .{ .ok = .{} });
            },
            .gc => |g| {
                // Store maintenance on the dispatcher: gc is an explicit,
                // rare operator action and the store is dispatcher-owned;
                // briefly pausing fan-out beats a second sqlite connection.
                const report = self.store.gc(if (g.expire_before_ms > 0) g.expire_before_ms else null) catch {
                    self.sendTo(client, .{ .err = .{ .code = "store", .msg = "gc maintenance failed" } });
                    return;
                };
                self.sendTo(client, .{ .gc_result = .{
                    .bytes_reclaimed = report.bytes_reclaimed,
                    .orphan_blobs = report.orphan_blobs,
                    .expired_blobs = report.expired_blobs,
                } });
            },
            .shutdown => {
                self.notifyShutdownClients();
                if (self.sendToTracked(client, .{ .ok = .{} })) |ack_seq| {
                    if (!self.waitForClientFlush(client, ack_seq, 2_000))
                        std.log.warn("shutdown ACK did not flush to client {d}", .{client.id});
                }
                // Same sequence as Event.shutdown (the SIGTERM path): freeze
                // the producer boundary FIRST, so a turn finishing after
                // /quit cannot leak payloads into an open queue whose deinit
                // does not free interiors — then flip running and nudge the
                // accept loop with a dummy same-process connection.
                self.events.close(self.io);
                self.running.store(false, .release);
                self.nudgeAcceptLoop();
            },
            .reboot => |r| {
                if (r.handover) return self.requestHandover(client, r.force, r.build);
                // A reboot is a voluntary, coordinated crash (ARCHITECTURE.md
                // §self-hosting reboot). Quiesce: by default wait for running
                // turns to finish; force interrupts them (blocks are truth,
                // partial deltas are discardable).
                if (self.pending_reboot != null or self.outgoing != null) {
                    self.sendTo(client, .{ .err = .{
                        .code = "reboot_pending",
                        .msg = "another client already requested reboot",
                    } });
                    return;
                }
                if (!r.force and !r.suspend_sessions and self.hasPendingApproval()) {
                    self.sendTo(client, .{ .err = .{
                        .code = "approval_pending",
                        .msg = "cannot reboot while approval is pending; answer it, interrupt it, or use --force",
                    } });
                    return;
                }
                self.pending_reboot = client.id;
                self.reboot_suspend = r.suspend_sessions;
                if (r.suspend_sessions) {
                    self.pauseActiveSessions(true, r.force) catch |err| {
                        self.pending_reboot = null;
                        self.reboot_suspend = false;
                        try self.store.disarmRestartPauses();
                        return err;
                    };
                } else if (r.force) {
                    var sit = self.sessions.valueIterator();
                    while (sit.next()) |sp| {
                        const session = sp.*;
                        if (session.state == .running or session.state == .awaiting_approval) {
                            session.cancel.store(true, .release);
                            session.gate.denyPending(self.io);
                            session.question_gate.dismissPending(self.io);
                            if (session.cc_pending) |pending|
                                self.resolveCcPending(session, pending.approval_id, .denied);
                            if (session.cc_question_pending) |pending|
                                self.resolveCcQuestion(session, pending.approval_id, null);
                        }
                    }
                }
                self.maybeFinishReboot();
            },
        }
    }

    /// Sessions are loaded lazily after daemon restart. Settings and manual
    /// compaction must work before the first new input, not only after the
    /// input path happens to rehydrate the row.
    fn clearLatestPlan(self: *Daemon, sid: u64) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const latest = try self.store.loadLatestPlan(arena, sid) orelse return false;
        if (!latest.pinned) return false;

        const items = try arena.alloc(block.PlanItem, latest.items.len);
        for (latest.items, 0..) |item, i| {
            items[i] = item;
            items[i].status = .completed;
            items[i].started_at_ms = 0;
        }
        const blk = block.Block{
            .id = ids.next(self.io),
            .session_id = sid,
            .turn_id = ids.next(self.io),
            .seq = try self.store.lastSeq(sid) + 1,
            .ts = nowMs(self.io),
            .body = .{ .plan = .{ .items = items } },
        };
        try self.store.appendBlock(blk);
        const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = sid, .b = blk } });
        defer self.gpa.free(line);
        self.fanOutLine(sid, line);
        return true;
    }

    fn getOrLoadSession(self: *Daemon, sid: u64) !?*Session {
        if (self.sessions.get(sid)) |session| return session;
        const row = self.store.getSession(sid) catch |err| switch (err) {
            error.NotFound => return null,
            else => return err,
        };
        defer self.store.freeSession(row);

        const session = try self.gpa.create(Session);
        errdefer self.gpa.destroy(session);
        const model = try self.gpa.dupe(u8, row.model);
        errdefer self.gpa.free(model);
        const cwd = try self.gpa.dupe(u8, row.cwd);
        errdefer self.gpa.free(cwd);
        session.* = .{
            .id = sid,
            .parent_sid = row.parent_sid,
            .kind = row.kind,
            .parent_block_id = row.parent_block_id,
            .max_rounds = if (row.max_rounds > 0) row.max_rounds else 128,
            .archived = row.archived,
            .title_state = if (row.title_locked) .user else if (row.title.len > 0) .auto else .none,
            .model = model,
            .effort = row.effort,
            .cwd = cwd,
            .plan_mode = row.plan_mode,
            .state = std.meta.stringToEnum(proto.SessionState, row.status) orelse .idle,
            .approval_mode = row.approval_mode,
            .sandbox_enabled = self.cfg.permissions_enabled,
            .network_filtering_enabled = self.network.isActive(),
        };
        if (try self.store.getPause(sid)) |paused| {
            defer paused.deinit(self.gpa);
            session.pause_requested.store(true, .release);
        }
        session.guest_max_runtime_live.store((try self.store.getSessionGuestRuntime(sid)) orelse std.math.maxInt(u64), .release);
        session.guest_autocompact_live.store((try self.store.getSessionGuestAutocompact(sid)) orelse std.math.maxInt(u64), .release);
        // The gauge survives a daemon restart: a guest's window is otherwise
        // unknown until its next model call reports it.
        const stored_context = try self.store.getSessionContext(sid);
        session.context_used.store(stored_context.used orelse 0, .release);
        session.guest_context_limit.store(stored_context.guest_limit orelse 0, .release);
        session.approval_mode_live.store(@backingInt(session.approval_mode), .release);
        if (session.pause_requested.load(.acquire)) try self.restorePausedInputs(session);
        try self.sessions.put(self.gpa, sid, session);
        return session;
    }

    fn rejectArchivedSession(self: *Daemon, client: *Client, session: *const Session) bool {
        if (!session.archived) return false;
        self.sendTo(client, .{ .err = .{
            .code = "archived",
            .msg = "unarchive the session before modifying it",
        } });
        return true;
    }

    fn sendInputError(
        self: *Daemon,
        client: *Client,
        request_id: u64,
        code: []const u8,
        msg: []const u8,
    ) void {
        self.sendTo(client, .{ .err = .{
            .code = code,
            .msg = msg,
            .request_id = request_id,
        } });
    }

    pub fn prepareSteerInput(self: *Daemon, model: []const u8, text: []const u8, display_text: ?[]const u8, uploads: []const proto.AttachmentUpload) !block.Input {
        const attachments = try self.prepareAttachments(uploads);
        errdefer freeMediaRefs(self.gpa, attachments);
        const guest_images = proto.isGuestModel(model) and attachments.len > 0;
        const owned_text = if (guest_images)
            try loop.materializeGuestAttachments(self.gpa, self.io, &self.store, self.environ, text, attachments)
        else
            try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        const shown = display_text orelse if (guest_images) text else null;
        return .{
            .text = owned_text,
            .display_text = if (shown) |value| try self.gpa.dupe(u8, value) else null,
            .attachments = attachments,
        };
    }

    fn prepareAttachments(self: *Daemon, uploads: []const proto.AttachmentUpload) ![]block.MediaRef {
        if (uploads.len > max_message_attachments) return error.TooManyAttachments;
        const refs = try self.gpa.alloc(block.MediaRef, uploads.len);
        var initialized: usize = 0;
        errdefer {
            for (refs[0..initialized]) |ref| {
                self.gpa.free(ref.hash);
                self.gpa.free(ref.mime);
                self.gpa.free(ref.name);
            }
            self.gpa.free(refs);
        }

        var total_bytes: usize = 0;
        for (uploads, 0..) |upload, i| {
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(upload.data_base64) catch
                return error.InvalidAttachmentEncoding;
            if (decoded_len == 0) return error.EmptyAttachment;
            if (decoded_len > max_attachment_bytes or total_bytes > max_message_attachment_bytes - decoded_len)
                return error.AttachmentTooLarge;
            total_bytes += decoded_len;

            const bytes = try self.gpa.alloc(u8, decoded_len);
            defer self.gpa.free(bytes);
            std.base64.standard.Decoder.decode(bytes, upload.data_base64) catch
                return error.InvalidAttachmentEncoding;
            const mime = detectImageMime(bytes) orelse return error.UnsupportedAttachment;
            if (upload.mime.len > 0 and !std.mem.eql(u8, upload.mime, mime))
                return error.AttachmentMimeMismatch;

            const raw_name = std.fs.path.basename(upload.name);
            const safe_name = if (raw_name.len == 0) "image" else raw_name[0..@min(raw_name.len, 255)];
            const hash = try self.store.putBlob(bytes, nowMs(self.io));
            errdefer self.gpa.free(hash);
            const owned_mime = try self.gpa.dupe(u8, mime);
            errdefer self.gpa.free(owned_mime);
            const owned_name = try self.gpa.dupe(u8, safe_name);
            refs[i] = .{
                .hash = hash,
                .mime = owned_mime,
                .name = owned_name,
                .byte_len = decoded_len,
            };
            initialized += 1;
        }
        return refs;
    }

    fn sessionPauseState(session: *const Session) proto.PauseState {
        if (!session.pause_requested.load(.acquire)) return .none;
        return if (session.state == .running or session.state == .awaiting_approval) .pausing else .paused;
    }

    fn pauseOne(self: *Daemon, session: *Session, restart: bool, force: bool) !void {
        if (session.archived) return;
        // A kept guest turn is handed over instead (detachKeptTurns).
        if (session.detaching or session.handed_over) return;
        if (!session.pause_requested.load(.acquire)) {
            if (session.state != .running and session.state != .awaiting_approval) return;
            session.steer_mutex.lockUncancelable(self.io);
            defer session.steer_mutex.unlock(self.io);
            const pending = try self.gpa.alloc(store_mod.Store.PausedInput, session.steer_queue.items.len);
            defer self.gpa.free(pending);
            @memcpy(pending, session.steer_queue.items);
            try self.store.checkpointPause(session.id, restart, @tagName(session.approval_mode), pending);
            session.pause_requested.store(true, .release);
            for (session.steer_queue.items) |queued| queued.input.deinit(self.gpa);
            session.steer_queue.clearRetainingCapacity();
            session.steer_accepting = false;
        }
        if (force or proto.isGuestModel(session.model) or session.state == .awaiting_approval)
            cancelActiveSession(self, session);
        self.broadcastStatus(session.id, session.state);
    }

    fn pauseSessionTree(self: *Daemon, root: *Session, restart: bool, force: bool) !void {
        try self.pauseOne(root, restart, force);
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            if (sp.*.parent_sid == root.id) try self.pauseOne(sp.*, false, force);
        }
    }

    const CostJob = struct {
        daemon: *Daemon,
        client_id: u64,
        arena: std.heap.ArenaAllocator,
        marlin: cost_report.Marlin = .{},
        home: []const u8 = "",
        since_ms: i64 = 0,
    };

    /// `diagnostics --cost`: which logged guest sessions are Marlin's is
    /// known here; the scan of the logs runs on a worker.
    fn startCostReport(self: *Daemon, client: *Client, since_days: u32) void {
        if (self.cost_thread != null) {
            self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "a cost report is already being prepared" } });
            return;
        }
        self.prepareCostReport(client.id, since_days) catch |err| {
            const msg = std.fmt.allocPrint(self.gpa, "could not prepare the cost report: {t}", .{err}) catch return;
            defer self.gpa.free(msg);
            self.sendTo(client, .{ .err = .{ .code = "cost_report", .msg = msg } });
        };
    }

    fn prepareCostReport(self: *Daemon, client_id: u64, since_days: u32) !void {
        const job = try self.gpa.create(CostJob);
        job.* = .{ .daemon = self, .client_id = client_id, .arena = .init(self.gpa) };
        errdefer {
            job.arena.deinit();
            self.gpa.destroy(job);
        }
        const a = job.arena.allocator();
        job.home = try a.dupe(u8, self.environ.get("HOME") orelse return error.NoHome);
        job.since_ms = nowMs(self.io) - @as(i64, @max(since_days, 1)) * std.time.ms_per_day;
        const rows = try self.store.listSessions(true);
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        const known = try a.alloc(u64, rows.len);
        for (rows, known) |row, *sid| sid.* = row.id;
        for (rows) |row| {
            var uuid_buf: [36]u8 = undefined;
            try job.marlin.claude.put(a, try a.dupe(u8, claude_code.sessionUuid(&uuid_buf, row.id)), row.id);
            if (try self.store.getCodexThreadId(row.id)) |thread| {
                defer self.gpa.free(thread);
                try job.marlin.codex.put(a, try a.dupe(u8, thread), row.id);
            }
            if (try self.store.getAgySessionId(row.id)) |conversation| {
                defer self.gpa.free(conversation);
                try job.marlin.agy.put(a, try a.dupe(u8, conversation), row.id);
            }
            var handle_buf: session_handle.Full = undefined;
            try job.marlin.names.put(a, row.id, .{
                .handle = try a.dupe(u8, session_handle.display(&handle_buf, row.id, known)),
                .title = try a.dupe(u8, row.title),
            });
        }
        self.cost_thread = try std.Thread.spawn(.{}, costMain, .{job});
    }

    fn costMain(job: *CostJob) void {
        const self = job.daemon;
        defer {
            job.arena.deinit();
            self.gpa.destroy(job);
        }
        const report = cost_report.scan(job.arena.allocator(), self.io, job.home, job.since_ms, &job.marlin);
        const line = if (report) |r|
            proto.encode(self.gpa, proto.DaemonMsg{ .cost_report_result = r })
        else |err| blk: {
            const msg = std.fmt.allocPrint(job.arena.allocator(), "the cost report failed: {t}", .{err}) catch "the cost report failed";
            break :blk proto.encode(self.gpa, proto.DaemonMsg{ .err = .{ .code = "cost_report", .msg = msg } });
        };
        const owned = line catch return;
        self.events.push(self.io, .{ .cost_report_done = .{ .client_id = job.client_id, .line = owned } }) catch self.gpa.free(owned);
    }

    /// Handing over: each running kept guest turn stops being followed at
    /// its next line, its guest left running for the successor.
    fn detachKeptTurns(self: *Daemon) void {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            // A guest parked on a prompt detaches too: its bridge asks the
            // successor again (cc_approve.zig), which shows the prompt anew.
            if (session.state != .running and session.state != .awaiting_approval) continue;
            if (session.kept_slot.detachIfRunning(self.io, session.state == .awaiting_approval)) session.detaching = true;
        }
    }

    fn queuedInputsPath(self: *Daemon, buf: []u8, sid: u64) ?[]const u8 {
        const root = self.keeper_root orelse return null;
        return std.fmt.bufPrint(buf, "{s}/q-{d}.json", .{ root, sid }) catch null;
    }

    /// The steering a detached turn had not taken yet, for the successor.
    fn handOverQueuedInputs(self: *Daemon, session: *Session) void {
        session.steer_mutex.lockUncancelable(self.io);
        defer session.steer_mutex.unlock(self.io);
        session.steer_accepting = false;
        // What the guest took is in its journal; the successor replays it.
        for (session.steer_sent.items) |queued| queued.input.deinit(self.gpa);
        session.steer_sent.clearRetainingCapacity();
        if (session.steer_queue.items.len == 0) return;
        defer {
            for (session.steer_queue.items) |queued| queued.input.deinit(self.gpa);
            session.steer_queue.clearRetainingCapacity();
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.queuedInputsPath(&buf, session.id) orelse return;
        const json = std.json.Stringify.valueAlloc(self.gpa, session.steer_queue.items, .{}) catch return;
        defer self.gpa.free(json);
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = json }) catch |err|
            std.log.err("handover: queued input for session {d} lost: {t}", .{ session.id, err });
    }

    /// Steering handed over with a followed turn, queued again here.
    fn takeHandedOverInputs(self: *Daemon, session: *Session) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.queuedInputsPath(&buf, session.id) orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const json = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(64 * 1024 * 1024)) catch return;
        Io.Dir.cwd().deleteFile(self.io, path) catch {};
        const queued = std.json.parseFromSliceLeaky([]const proto.QueuedInput, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        session.steer_mutex.lockUncancelable(self.io);
        defer session.steer_mutex.unlock(self.io);
        for (queued) |item| {
            const owned = dupeInput(self.gpa, item.input) catch continue;
            session.steer_queue.append(self.gpa, .{ .id = item.id, .input = owned }) catch owned.deinit(self.gpa);
        }
        self.publishQueue(session);
    }

    /// Follow every kept guest turn a previous daemon handed over (or that
    /// this one handed over before its successor failed). A kept guest that
    /// was not handed over lost its daemon to a crash: it is stopped.
    fn attachKeptTurns(self: *Daemon) void {
        const root = self.keeper_root orelse return;
        var dir = Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const path = std.fs.path.join(self.gpa, &.{ root, entry.name }) catch continue;
            defer self.gpa.free(path);
            self.attachKeptTurn(path) catch |err| {
                std.log.warn("kept guest turn {s} not followed ({t}): stopping it", .{ entry.name, err });
                if (loop.kept.Kept.attach(self.gpa, self.io, path)) |k| {
                    _ = k.terminate(0);
                    k.deinit();
                } else |_| {}
                loop.kept.removeDir(self.io, path);
            };
        }
    }

    fn attachKeptTurn(self: *Daemon, path: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const turn_path = try std.fs.path.join(arena, &.{ path, loop.kept.turn_name });
        const detach_path = try std.fs.path.join(arena, &.{ path, loop.kept.detach_name });
        const turn = try std.json.parseFromSliceLeaky(loop.kept.TurnFile, arena, try Io.Dir.cwd().readFileAlloc(self.io, turn_path, arena, .limited(64 * 1024)), opts);
        const detached = try std.json.parseFromSliceLeaky(loop.kept.DetachFile, arena, Io.Dir.cwd().readFileAlloc(self.io, detach_path, arena, .limited(64 * 1024)) catch return error.NotHandedOver, opts);
        const session = (try self.getOrLoadSession(turn.sid)) orelse return error.SessionGone;
        try self.startTurnJobFull(session, "", &.{}, true, null, false, null, .{
            .attach = .{ .dir = path, .replay_until = detached.consumed, .inputs_sent = detached.inputs_sent, .round = turn.round },
            .turn_id = turn.turn_id,
            .started_at_ms = turn.started_at_ms,
        });
        // Followed now: a crash from here leaves it unhanded, so stopped.
        Io.Dir.cwd().deleteFile(self.io, detach_path) catch {};
        self.takeHandedOverInputs(session);
        std.log.info("following session {d}'s guest across the restart", .{turn.sid});
    }

    fn pauseActiveSessions(self: *Daemon, restart: bool, force: bool) !void {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            if (sp.*.kind == .root) try self.pauseSessionTree(sp.*, restart, force);
        }
    }

    fn restorePausedInputs(self: *Daemon, session: *Session) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const pending = try self.store.pausedInputs(arena_state.allocator(), session.id);
        var seq = try self.store.lastSeq(session.id);
        for (pending) |input| {
            seq += 1;
            const b = block.Block{ .id = input.id, .session_id = session.id, .turn_id = input.id, .seq = seq, .ts = nowMs(self.io), .body = .{ .steer = input.input } };
            try self.store.appendBlock(b);
            const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = session.id, .b = b } });
            defer self.gpa.free(line);
            self.fanOutLine(session.id, line);
        }
        if (pending.len > 0) self.publishQueue(session);
    }

    fn resumeSession(self: *Daemon, session: *Session) !void {
        if (session.archived or session.kind != .root) return;
        if (session.state == .running or session.state == .awaiting_approval) return;
        try self.restorePausedInputs(session);
        const paused = (try self.store.getPause(session.id)) orelse return;
        defer paused.deinit(self.gpa);
        // Consume automatic restart intent before spawning: a failed resume
        // remains manually recoverable, never a crash/restart retry loop.
        try self.store.setPause(session.id, false, paused.approval_mode);
        const prompt = try std.fmt.allocPrint(self.gpa, "{s}\n{s}", .{ resume_prompt, if (proto.isGuestModel(session.model)) paused.queued_text else "" });
        defer self.gpa.free(prompt);
        session.pause_requested.store(false, .release);
        session.cancel.store(false, .release);
        self.startTurnWithOptions(session, prompt, &.{}, true) catch |err| {
            session.pause_requested.store(true, .release);
            self.appendSessionNote(session.id, "resume failed to start; session remains paused");
            self.broadcastStatus(session.id, session.state);
            return err;
        };
        try self.store.clearPause(session.id);
    }

    fn resumePausedSessions(self: *Daemon, restart_only: bool) !void {
        const sids = try self.store.pausedSessions(restart_only);
        defer self.gpa.free(sids);
        for (sids) |sid| {
            const session = (try self.getOrLoadSession(sid)) orelse continue;
            self.resumeSession(session) catch |err| {
                std.log.err("session {d} could not resume: {t}", .{ sid, err });
            };
        }
    }

    fn requestUserCancel(self: *Daemon, session: *Session, now: i64) ?proto.InterruptResult {
        if (session.state != .running and session.state != .awaiting_approval) return null;
        const already_requested = session.cancel.load(.acquire);
        if (session.cancel_requested_at_ms == 0) session.cancel_requested_at_ms = now;
        session.cancel_requests +|= 1;
        cancelActiveSession(self, session);
        const started = session.cancel_requested_at_ms;
        const pending_ms: u64 = if (now > started) @intCast(now - started) else 0;
        const phase: proto.TurnPhase = @fromBackingInt(@intCast(session.phase.load(.acquire)));
        const phase_started = session.phase_started_at_ms.load(.acquire);
        const phase_ms: u64 = if (now > phase_started) @intCast(now - phase_started) else 0;
        return .{
            .sid = session.id,
            .active = true,
            .already_requested = already_requested,
            .request_count = session.cancel_requests,
            .pending_ms = pending_ms,
            .phase_ms = phase_ms,
            .phase = phase,
        };
    }

    fn cancelSessionTree(self: *Daemon, sid: u64) proto.InterruptResult {
        // An interrupted agent stops waiting on other sessions.
        self.releaseAgentWaits(sid, "stopped waiting: interrupted", .interrupted);
        const now = nowMs(self.io);
        var result = proto.InterruptResult{
            .sid = sid,
            .active = false,
        };
        if (self.sessions.get(sid)) |session| {
            if (self.requestUserCancel(session, now)) |requested| result = requested;
        }
        // Nesting is deliberately limited to one level in this M6 slice.
        // Keeping the relation scan here makes the cascade explicit and easy
        // to generalize when deeper task trees become a product decision.
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const child = sp.*;
            if (child.parent_sid != sid) continue;
            if (self.requestUserCancel(child, now)) |requested| {
                if (!result.active) result = requested;
            }
        }
        // The reply identifies the session the user addressed even when the
        // active cancellation checkpoint lives in a task child.
        result.sid = sid;
        return result;
    }

    fn loadedSessionBelongsToTree(self: *Daemon, session: *const Session, root_sid: u64) bool {
        var cursor: ?u64 = session.id;
        while (cursor) |candidate_sid| {
            if (candidate_sid == root_sid) return true;
            const candidate = self.sessions.get(candidate_sid) orelse return false;
            cursor = candidate.parent_sid;
        }
        return false;
    }

    fn sessionTreeBusy(self: *Daemon, sid: u64) bool {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            if (!self.loadedSessionBelongsToTree(session, sid)) continue;
            if (session.state == .running or session.state == .awaiting_approval) return true;
        }
        return false;
    }

    fn markLoadedSessionTreeArchived(self: *Daemon, sid: u64, archived: bool) void {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            if (self.loadedSessionBelongsToTree(session, sid)) session.archived = archived;
        }
    }

    /// Mark a loaded tree for eviction, releasing idle members immediately
    /// and deferring active ones until turn_done. Durable rows remain intact
    /// and are reconstructed by getOrLoadSession on the next access.
    fn requestSessionTreeEviction(self: *Daemon, sid: u64) void {
        var idle: std.ArrayList(u64) = .empty;
        defer idle.deinit(self.gpa);
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            if (!self.loadedSessionBelongsToTree(session, sid)) continue;
            session.evict_when_idle = true;
            if (session.state != .running and session.state != .awaiting_approval)
                idle.append(self.gpa, session.id) catch {};
        }
        for (idle.items) |idle_sid| self.unloadSession(idle_sid);
    }

    fn unloadSession(self: *Daemon, sid: u64) void {
        const removed = self.sessions.fetchRemove(sid) orelse return;
        self.destroySession(removed.value);
    }

    fn sessionHasSubscriber(self: *Daemon, sid: u64) bool {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        var it = self.clients.valueIterator();
        while (it.next()) |client| if (client.*.subscribed(sid)) return true;
        return false;
    }

    /// Loaded sessions are a working set, not a second durable catalog. Once
    /// the last focused client leaves, release idle roots immediately and
    /// release active ones after their turn completes. Reopening rehydrates
    /// from SQLite without changing the visible transcript.
    fn releaseSessionIfUnused(self: *Daemon, sid: u64) void {
        if (self.sessionHasSubscriber(sid)) return;
        const session = self.sessions.get(sid) orelse return;
        if (session.state == .running or session.state == .awaiting_approval) {
            session.evict_when_idle = true;
        } else {
            self.unloadSession(sid);
        }
    }

    fn destroySession(self: *Daemon, session: *Session) void {
        if (session.turn_thread) |thread| thread.join();
        self.resolveAgentWaits(session.id);
        self.clearPendingApproval(session);
        // An answer resolved after the turn stopped waiting would leak.
        if (session.question_gate.answer) |answer| self.gpa.free(answer);
        session.question_gate.answer = null;
        session.steer_mutex.lockUncancelable(self.io);
        for (session.steer_queue.items) |steer| steer.input.deinit(self.gpa);
        session.steer_queue.deinit(self.gpa);
        for (session.steer_sent.items) |steer| steer.input.deinit(self.gpa);
        session.steer_sent.deinit(self.gpa);
        session.steer_mutex.unlock(self.io);
        session.guest_activity_mutex.lockUncancelable(self.io);
        if (session.guest_activity_arena) |*arena| arena.deinit();
        session.guest_activity_arena = null;
        session.guest_activity = &.{};
        session.guest_activity_mutex.unlock(self.io);
        session.live_text.deinit(self.gpa);
        session.live_reasoning.deinit(self.gpa);
        session.agent_hops_from.deinit(self.gpa);
        self.gpa.free(session.model);
        self.gpa.free(session.cwd);
        if (session.pending_guest_model) |guest| self.gpa.free(guest);
        self.gpa.destroy(session);
    }

    /// Dispatcher-only child creation. Native turns reach this through
    /// Event.child_start; guest MCP bridges call startChildWithWaiter directly.
    fn startChild(self: *Daemon, cs: ChildStart) !void {
        return self.startChildWithWaiter(
            cs.parent_sid,
            cs.parent_block_id,
            cs.prompt,
            cs.model,
            cs.effort,
            cs.max_rounds,
            .{ .future = cs.future },
        );
    }

    fn startChildWithWaiter(
        self: *Daemon,
        parent_sid: u64,
        parent_block_id: ?u64,
        prompt: []const u8,
        requested_model: ?[]const u8,
        requested_effort: ?proto.ReasoningEffort,
        max_rounds: u32,
        waiter: TaskWaiter,
    ) !void {
        const parent = self.sessions.get(parent_sid) orelse return error.ParentSessionMissing;
        if (parent.kind != .root) return error.NestedTaskDenied;
        if (parent.archived) return error.ParentSessionArchived;
        if (parent.cancel.load(.acquire) or parent.pause_requested.load(.acquire)) return error.Cancelled;

        const sid = ids.next(self.io);
        const model_src = requested_model orelse parent.model;
        const effort = requested_effort orelse parent.effort;
        const title = taskTitle(prompt);

        const session = try self.gpa.create(Session);
        var session_transferred = false;
        errdefer if (!session_transferred) self.gpa.destroy(session);
        const model = try self.gpa.dupe(u8, model_src);
        errdefer if (!session_transferred) self.gpa.free(model);
        const cwd = try self.gpa.dupe(u8, parent.cwd);
        errdefer if (!session_transferred) self.gpa.free(cwd);
        session.* = .{
            .id = sid,
            .parent_sid = parent.id,
            .kind = .task_child,
            .parent_block_id = parent_block_id,
            .max_rounds = max_rounds,
            .model = model,
            .effort = effort,
            .cwd = cwd,
            .approval_mode = .default,
            .sandbox_enabled = parent.sandbox_enabled,
            .network_filtering_enabled = parent.network_filtering_enabled,
            .task_waiter = waiter,
        };

        // As with root creation, reserve the map slot before the durable
        // commit so allocation failure cannot leave an unreachable child row.
        try self.sessions.ensureUnusedCapacity(self.gpa, 1);
        try self.store.createChildSession(
            sid,
            nowMs(self.io),
            parent.id,
            parent_block_id,
            title,
            parent.cwd,
            model_src,
            effort,
            max_rounds,
        );
        self.sessions.putAssumeCapacityNoClobber(sid, session);
        session_transferred = true;
        // Structural catalog change: publish the new child once. Subsequent
        // state changes use the compact status watcher path.
        self.broadcastSessionUpsert(sid);
        self.startTurn(session, prompt, &.{}) catch |e| {
            session.task_waiter = null;
            session.state = .err;
            self.store.setSessionStatus(sid, "err") catch {};
            var err_buf: [128]u8 = undefined;
            self.broadcastStatusErr(sid, .err, std.fmt.bufPrint(&err_buf, "failed to start turn: {t}", .{e}) catch "failed to start turn");
            return e;
        };
    }

    const ResolvedTaskModel = union(enum) {
        ok: []u8,
        err: struct { text: []const u8, owned: bool = true },
    };

    /// Validate a requested child task model BEFORE creating the child: an
    /// unresolvable model would otherwise die pre-loop and leave a blank
    /// err-state session behind. Provider-native ids returned by APIs (for
    /// example openai/gpt-5.2) inherit the parent's gateway when it has one.
    fn resolveTaskModel(self: *Daemon, parent_model: []const u8, requested: []const u8) ResolvedTaskModel {
        if (requested.len == 0)
            return .{ .err = .{ .text = "error: task model must not be empty", .owned = false } };
        if (registry.resolve(self.gpa, self.environ, self.cfg, requested)) |probe| {
            probe.deinit(self.gpa);
            return .{ .ok = self.gpa.dupe(u8, requested) catch return .{ .err = .{ .text = "error: out of memory", .owned = false } } };
        } else |direct_err| {
            const qualified = task_tool.qualifyModel(self.gpa, parent_model, requested) catch |err| switch (err) {
                error.OutOfMemory => return .{ .err = .{ .text = "error: out of memory", .owned = false } },
                error.InvalidModel, error.NoParentGateway => null,
            };
            if (qualified) |candidate| {
                if (registry.resolve(self.gpa, self.environ, self.cfg, candidate)) |probe| {
                    probe.deinit(self.gpa);
                    return .{ .ok = candidate };
                } else |_| {
                    self.gpa.free(candidate);
                }
            }
            const msg = std.fmt.allocPrint(
                self.gpa,
                "error: task model '{s}' is not resolvable ({t}); use a full registry id like 'openrouter/{s}' or omit model to inherit this session's",
                .{ requested, direct_err, requested },
            ) catch return .{ .err = .{ .text = "error: out of memory", .owned = false } };
            return .{ .err = .{ .text = msg, .owned = true } };
        }
    }

    // ------------------------------------------------------------- turns --

    const TurnJob = struct {
        daemon: *Daemon,
        sid: u64,
        turn_id: u64 = 0,
        started_at_ms: i64 = 0,
        cwd: []u8, // job-owned copies
        model: []u8,
        effort: proto.ReasoningEffort,
        text: []u8,
        display_text: ?[]u8 = null,
        /// Sent by another agent (user_msg.from); job-owned.
        from: ?[]u8 = null,
        attachments: []const block.MediaRef,
        sandbox_enabled: bool,
        network_filtering_enabled: bool,
        kind: proto.SessionKind,
        max_rounds: u32,
        approval_mode: approval.Mode,
        plan_mode: bool,
        synthetic_input: bool = false,
        /// A guest compacting its own context: `text` holds the focus
        /// instructions, not a prompt; no user message, no steering.
        guest_compact: bool = false,
        /// OTLP collector snapshot for guest telemetry pass-down. Duped on
        /// the dispatcher thread — exporter replacement happens there too,
        /// so the turn thread never reads exporter-owned strings.
        otel_active: bool = false,
        otel_base: []u8 = &.{},
        otel_traces: []u8 = &.{},
        otel_headers: []u8 = &.{},
        otel_content: bool = false,
        cancel: *std.atomic.Value(bool),
        /// Follow a kept guest a previous daemon started; `attach.dir` is
        /// job-owned.
        attach: ?loop.kept.Attach = null,
        /// Live turn state only; configuration must use the value fields above.
        session: *Session,
    };

    fn startTurn(self: *Daemon, session: *Session, text: []const u8, attachments: []const block.MediaRef) !void {
        return self.startTurnWithOptions(session, text, attachments, false);
    }

    fn startTurnWithOptions(
        self: *Daemon,
        session: *Session,
        text: []const u8,
        attachments: []const block.MediaRef,
        synthetic_input: bool,
    ) !void {
        return self.startInputTurn(session, text, attachments, synthetic_input, null);
    }

    fn startInputTurn(
        self: *Daemon,
        session: *Session,
        text: []const u8,
        attachments: []const block.MediaRef,
        synthetic_input: bool,
        display_text: ?[]const u8,
    ) !void {
        return self.startTurnJob(session, text, attachments, synthetic_input, display_text, false, null);
    }

    /// A guest session's /compact: the guest compacts its own context in a
    /// turn of its own, with `instructions` as Claude Code's focus.
    fn startGuestCompact(self: *Daemon, session: *Session, instructions: []const u8) !void {
        return self.startTurnJob(session, instructions, &.{}, true, null, true, null);
    }

    fn startTurnJob(
        self: *Daemon,
        session: *Session,
        text: []const u8,
        attachments: []const block.MediaRef,
        synthetic_input: bool,
        display_text: ?[]const u8,
        guest_compact: bool,
        from: ?[]const u8,
    ) !void {
        return self.startTurnJobFull(session, text, attachments, synthetic_input, display_text, guest_compact, from, null);
    }

    /// Follow the kept guest turn in `dir` (detached by the daemon before
    /// this one): same turn, its journal replayed, then followed live.
    const AttachStart = struct { attach: loop.kept.Attach, turn_id: u64, started_at_ms: i64 };

    fn startTurnJobFull(
        self: *Daemon,
        session: *Session,
        text: []const u8,
        attachments: []const block.MediaRef,
        synthetic_input: bool,
        display_text: ?[]const u8,
        guest_compact: bool,
        from: ?[]const u8,
        attach: ?AttachStart,
    ) !void {
        if (session.turn_thread != null or session.state == .running or session.state == .awaiting_approval)
            return error.SessionBusy;
        if (session.pause_requested.load(.acquire) or self.pending_reboot != null) return error.SessionPaused;
        const job = try self.gpa.create(TurnJob);
        errdefer self.gpa.destroy(job);
        const attach_dir: ?[]u8 = if (attach) |a| try self.gpa.dupe(u8, a.attach.dir) else null;
        errdefer if (attach_dir) |dir| self.gpa.free(dir);
        const cwd = try self.gpa.dupe(u8, session.cwd);
        errdefer self.gpa.free(cwd);
        const model = try self.gpa.dupe(u8, session.model);
        errdefer self.gpa.free(model);
        const owned_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned_text);
        const owned_display = if (display_text) |value| try self.gpa.dupe(u8, value) else null;
        errdefer if (owned_display) |value| self.gpa.free(value);
        const owned_from = if (from) |value| try self.gpa.dupe(u8, value) else null;
        errdefer if (owned_from) |value| self.gpa.free(value);
        const owned_attachments = try dupeMediaRefs(self.gpa, attachments);
        errdefer freeMediaRefs(self.gpa, owned_attachments);
        const otel_base: []u8 = if (self.otel_exporter) |e| try self.gpa.dupe(u8, e.raw_base_endpoint) else try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(otel_base);
        const otel_traces: []u8 = if (self.otel_exporter) |e| try self.gpa.dupe(u8, e.raw_traces_endpoint) else try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(otel_traces);
        const otel_headers: []u8 = if (self.otel_exporter) |e| try self.gpa.dupe(u8, e.raw_headers) else try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(otel_headers);
        job.* = .{
            .daemon = self,
            .sid = session.id,
            .turn_id = ids.next(self.io),
            .started_at_ms = nowMs(self.io),
            .otel_active = self.otel_exporter != null,
            .otel_base = otel_base,
            .otel_traces = otel_traces,
            .otel_headers = otel_headers,
            .otel_content = if (self.otel_exporter) |e| e.capturesContent() else false,
            .cwd = cwd,
            .model = model,
            .effort = session.effort,
            .text = owned_text,
            .display_text = owned_display,
            .from = owned_from,
            .attachments = owned_attachments,
            .sandbox_enabled = session.sandbox_enabled,
            .network_filtering_enabled = session.network_filtering_enabled,
            .kind = session.kind,
            .max_rounds = session.max_rounds,
            .approval_mode = session.approval_mode,
            .plan_mode = session.plan_mode,
            .synthetic_input = synthetic_input,
            .guest_compact = guest_compact,
            .cancel = &session.cancel,
            .session = session,
        };
        if (attach) |a| {
            job.turn_id = a.turn_id;
            job.started_at_ms = a.started_at_ms;
            job.attach = a.attach;
            job.attach.?.dir = attach_dir.?;
        }
        session.kept_slot = .{};
        session.detaching = false;
        session.handed_over = false;
        session.steer_mutex.lockUncancelable(self.io);
        session.steer_accepting = !guest_compact;
        session.steer_mutex.unlock(self.io);
        session.turn_started_at_ms.store(job.started_at_ms, .release);
        session.phase_started_at_ms.store(job.started_at_ms, .release);
        session.phase.store(@backingInt(proto.TurnPhase.starting), .release);
        session.state = .running;
        const thread = std.Thread.spawn(.{}, turnMain, .{job}) catch |err| {
            session.steer_mutex.lockUncancelable(self.io);
            session.steer_accepting = false;
            session.steer_mutex.unlock(self.io);
            session.state = .idle;
            session.turn_thread = null;
            session.phase_started_at_ms.store(nowMs(self.io), .release);
            session.phase.store(@backingInt(proto.TurnPhase.idle), .release);
            return err;
        };
        session.turn_thread = thread;
        self.store.setSessionStatus(session.id, "running") catch {};
        self.broadcastStatus(session.id, .running);
    }

    fn startHandover(self: *Daemon, session: *Session, guest_model: []const u8) !void {
        if (session.turn_thread != null or session.state == .running or session.state == .awaiting_approval)
            return error.SessionBusy;
        if (session.pause_requested.load(.acquire) or self.pending_reboot != null) return error.SessionPaused;
        const job = try self.gpa.create(TurnJob);
        errdefer self.gpa.destroy(job);
        const cwd = try self.gpa.dupe(u8, session.cwd);
        errdefer self.gpa.free(cwd);
        const model = try self.gpa.dupe(u8, session.model);
        errdefer self.gpa.free(model);
        const text = try self.gpa.dupe(u8, guest_model);
        errdefer self.gpa.free(text);
        job.* = .{
            .daemon = self,
            .sid = session.id,
            .cwd = cwd,
            .model = model,
            .effort = session.effort,
            .text = text,
            .attachments = &.{},
            .sandbox_enabled = session.sandbox_enabled,
            .network_filtering_enabled = session.network_filtering_enabled,
            .kind = session.kind,
            .max_rounds = session.max_rounds,
            .approval_mode = session.approval_mode,
            .plan_mode = session.plan_mode,
            .cancel = &session.cancel,
            .session = session,
        };
        session.steer_mutex.lockUncancelable(self.io);
        session.steer_accepting = false;
        session.steer_mutex.unlock(self.io);
        const started_at = nowMs(self.io);
        job.started_at_ms = started_at;
        session.turn_started_at_ms.store(started_at, .release);
        session.phase_started_at_ms.store(started_at, .release);
        session.phase.store(@backingInt(proto.TurnPhase.provider), .release);
        session.state = .running;
        const thread = std.Thread.spawn(.{}, handoverMain, .{job}) catch |err| {
            session.state = .idle;
            session.turn_thread = null;
            session.phase_started_at_ms.store(nowMs(self.io), .release);
            session.phase.store(@backingInt(proto.TurnPhase.idle), .release);
            return err;
        };
        session.turn_thread = thread;
        self.store.setSessionStatus(session.id, "running") catch {};
        self.broadcastStatus(session.id, .running);
    }

    /// A turn that dies before the loop runs would leave no blocks at all —
    /// the session looks inexplicably blank when inspected (worst for task
    /// children, whose transcript is the only evidence of what happened).
    /// Persist the submitted prompt and a failure note so the log tells the
    /// story; runs on the turn thread like the loop's own block appends.
    fn persistFailedTurn(self: *Daemon, job: *TurnJob, note: []const u8) void {
        const turn_id = if (job.turn_id != 0) job.turn_id else ids.next(self.io);
        var seq = self.store.lastSeq(job.sid) catch return;
        const all = [_]block.Body{
            .{ .user_msg = .{ .text = job.text, .display_text = job.display_text, .attachments = job.attachments, .from = job.from } },
            .{ .system_note = .{ .text = note } },
        };
        // A compaction's text is focus instructions, not something typed.
        const bodies = if (job.guest_compact) all[1..] else all[0..];
        for (bodies) |body| {
            seq += 1;
            const b = block.Block{
                .id = ids.next(self.io),
                .session_id = job.sid,
                .turn_id = turn_id,
                .seq = seq,
                .ts = nowMs(self.io),
                .body = body,
            };
            self.store.appendBlock(b) catch return;
            if (body == .user_msg) {
                for (job.attachments) |attachment| self.store.addBlobRef(attachment.hash, b.id) catch return;
            }
            TurnHooks.onBlock(job, b);
        }
    }

    /// Durable note for a turn that failed AFTER the loop started (its
    /// user_msg is already in the log): the failure reason itself must land
    /// in the transcript, not just flip the session to err.
    fn persistTurnNote(self: *Daemon, job: *TurnJob, note: []const u8) void {
        const b = block.Block{
            .id = ids.next(self.io),
            .session_id = job.sid,
            .turn_id = if (job.turn_id != 0) job.turn_id else ids.next(self.io),
            .seq = (self.store.lastSeq(job.sid) catch return) + 1,
            .ts = nowMs(self.io),
            .body = .{ .system_note = .{ .text = note } },
        };
        self.store.appendBlock(b) catch return;
        TurnHooks.onBlock(job, b);
    }

    /// The human-facing tail of a registry model id for scrollback notes:
    /// "openrouter/anthropic/claude-sonnet-4.5" → "claude-sonnet-4.5",
    /// "claudecode/fable" → "fable". The full id stays the source of truth.
    fn modelDisplayName(model: []const u8) []const u8 {
        const slash = std.mem.lastIndexOfScalar(u8, model, '/') orelse return model;
        return model[slash + 1 ..];
    }

    /// Append and publish a daemon-side lifecycle note when no TurnJob exists
    /// (for example if an automatic continuation thread cannot be spawned).
    fn appendSessionNote(self: *Daemon, sid: u64, text: []const u8) void {
        self.appendSessionBlock(sid, .{ .system_note = .{ .text = text } });
    }

    /// Append a block outside any turn (none may be running: a turn's
    /// appender owns the session's seq while it runs) and fan it out.
    fn appendSessionBlock(self: *Daemon, sid: u64, body: block.Body) void {
        const b = block.Block{
            .id = ids.next(self.io),
            .session_id = sid,
            .turn_id = ids.next(self.io),
            .seq = (self.store.lastSeq(sid) catch return) + 1,
            .ts = nowMs(self.io),
            .body = body,
        };
        self.store.appendBlock(b) catch return;
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = sid, .b = b } }) catch return;
        defer self.gpa.free(line);
        self.fanOutLine(sid, line);
    }

    /// The successful turn path closes steering only after an atomic empty
    /// check, so this is normally a no-op. Errors and interrupts can end from
    /// deeper stack frames; retain any already-acknowledged input as durable
    /// truth instead of leaving an optimistic echo or stale queue behind.
    fn settleSteeringAfterTurn(self: *Daemon, session: *Session) void {
        session.steer_mutex.lockUncancelable(self.io);
        session.steer_accepting = false;
        // Sent but never read (the turn ended first) goes ahead of the rest.
        var pending = session.steer_sent;
        session.steer_sent = .empty;
        pending.appendSlice(self.gpa, session.steer_queue.items) catch
            for (session.steer_queue.items) |queued| queued.input.deinit(self.gpa);
        session.steer_queue.deinit(self.gpa);
        session.steer_queue = .empty;
        session.steer_mutex.unlock(self.io);
        defer pending.deinit(self.gpa);
        if (pending.items.len == 0) return;

        var seq = self.store.lastSeq(session.id) catch {
            for (pending.items) |queued| queued.input.deinit(self.gpa);
            return;
        };
        const turn_id = ids.next(self.io);
        for (pending.items) |queued| {
            const text = queued.input;
            defer text.deinit(self.gpa);
            seq += 1;
            const b = block.Block{
                .id = ids.next(self.io),
                .session_id = session.id,
                .turn_id = turn_id,
                .seq = seq,
                .ts = nowMs(self.io),
                .body = .{ .steer = text },
            };
            self.store.appendBlock(b) catch continue;
            const line = proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = session.id, .b = b } }) catch continue;
            defer self.gpa.free(line);
            self.fanOutLine(session.id, line);
        }
        self.publishQueue(session);

        seq += 1;
        const note = block.Block{
            .id = ids.next(self.io),
            .session_id = session.id,
            .turn_id = turn_id,
            .seq = seq,
            .ts = nowMs(self.io),
            .body = .{ .system_note = .{ .text = "turn ended before queued steering could be processed; it remains in context for the next turn" } },
        };
        self.store.appendBlock(note) catch return;
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = session.id, .b = note } }) catch return;
        defer self.gpa.free(line);
        self.fanOutLine(session.id, line);
    }

    fn turnMain(job: *TurnJob) void {
        const self = job.daemon;
        defer {
            self.gpa.free(job.cwd);
            self.gpa.free(job.model);
            self.gpa.free(job.text);
            if (job.display_text) |value| self.gpa.free(value);
            if (job.from) |value| self.gpa.free(value);
            self.gpa.free(job.otel_base);
            self.gpa.free(job.otel_traces);
            @memset(job.otel_headers, 0);
            self.gpa.free(job.otel_headers);
            freeMediaRefs(self.gpa, job.attachments);
            if (job.attach) |a| self.gpa.free(a.dir);
            self.gpa.destroy(job);
        }

        var err_text: ?[]u8 = null;
        var tokens_in: u64 = 0;
        var tokens_out: u64 = 0;
        var interrupted = false;

        // Thread dispatch is complete. Everything below prepares the first
        // provider request: runtime resolution, history loading, and assembly.
        TurnHooks.onPhase(job, .context);
        // A followed turn's telemetry row was begun by the daemon that started it.
        if (job.attach == null) self.store.telemetryBeginTurn(
            job.sid,
            job.turn_id,
            job.model,
            job.kind,
            job.started_at_ms,
        ) catch |err| std.log.warn("could not begin turn telemetry: {t}", .{err});

        const ep = registry.resolve(self.gpa, self.environ, self.cfg, job.model) catch |e| {
            err_text = std.fmt.allocPrint(self.gpa, "provider resolve failed for model '{s}': {t}", .{ job.model, e }) catch null;
            self.persistFailedTurn(job, err_text orelse "provider resolve failed");
            self.finishTurnTelemetry(job, "error", err_text orelse "provider resolve failed", 0, 0);
            self.finishTurn(job.sid, false, false, err_text, null, 0, 0);
            return;
        };
        defer ep.deinit(self.gpa);

        // Compaction endpoint: model_compaction when configured AND
        // resolvable; otherwise the loop falls back to the main endpoint.
        var cep: ?registry.Endpoint = null;
        if (self.cfg.model_compaction) |cm| {
            cep = registry.resolve(self.gpa, self.environ, self.cfg, cm) catch null;
        }
        defer if (cep) |*c| c.deinit(self.gpa);

        var sandbox_temp: ?[]u8 = null;
        defer if (sandbox_temp) |path| self.gpa.free(path);
        var sandbox_options = sandbox.Options{ .protected = self.protected_roots };
        if (self.sandbox_backend != .unavailable and job.sandbox_enabled) {
            const tmp_root = self.environ.get("TMPDIR") orelse
                (if (@import("builtin").os.tag == .macos) "/private/tmp" else "/tmp");
            sandbox_temp = std.fmt.allocPrint(self.gpa, "{s}{c}marlin-tools{c}{d}", .{
                std.mem.trimEnd(u8, tmp_root, std.fs.path.sep_str),
                std.fs.path.sep,
                std.fs.path.sep,
                job.sid,
            }) catch null;
            if (sandbox_temp) |path| {
                Io.Dir.cwd().createDirPath(self.io, path) catch {
                    self.gpa.free(path);
                    sandbox_temp = null;
                };
            }
            if (sandbox_temp) |path| sandbox_options = .{
                .backend = self.sandbox_backend,
                .marlin_exe = self.marlin_exe,
                .temp_root = path,
                .protected = self.protected_roots,
            };
        }

        const result = loop.runTurn(self.gpa, self.io, &self.store, .{
            .session_id = job.sid,
            .turn_id = job.turn_id,
            .cwd = job.cwd,
            .endpoint = .{ .url = ep.url, .bearer = ep.bearer, .model = ep.model, .provider_name = ep.provider_name, .backend = ep.backend },
            .http_pool = &self.http_pool,
            .otel_correlation = self.otel_exporter != null,
            .otel_guest = if (job.otel_active) .{
                .base_endpoint = job.otel_base,
                .traces_endpoint = job.otel_traces,
                .headers = job.otel_headers,
                .capture_content = job.otel_content,
            } else null,
            .effort = job.effort,
            .cfg = self.cfg,
            .tool_environ = self.environ,
            .marlin_exe = self.marlin_exe,
            .secrets = self.secrets,
            .sandbox_options = sandbox_options,
            .network_policy = if (job.network_filtering_enabled) &self.network else null,
            .extensions = self.extensions,
            .compaction_endpoint = if (cep) |*c| .{ .url = c.url, .bearer = c.bearer, .model = c.model, .provider_name = c.provider_name, .backend = c.backend } else null,
            .prune_frontier = &job.session.prune_frontier,
            .context_used_out = &job.session.context_used,
            .context_limit_out = &job.session.guest_context_limit,
            .initial_setup_ms = @intCast(@max(0, nowMs(self.io) - job.started_at_ms)),
            .approval_mode = job.approval_mode,
            .approval_mode_live = &job.session.approval_mode_live,
            .gate = &job.session.gate,
            .on_approval_needed = TurnHooks.onApprovalNeeded,
            .on_approval_done = TurnHooks.onApprovalDone,
            .question_gate = &job.session.question_gate,
            .on_question = TurnHooks.onQuestionNeeded,
            .on_question_done = TurnHooks.onQuestionDone,
            .on_delta = TurnHooks.onDelta,
            .on_reasoning_delta = TurnHooks.onReasoningDelta,
            .on_stream_status = TurnHooks.onStreamStatus,
            .on_phase = TurnHooks.onPhase,
            .on_guest_activity = TurnHooks.onGuestActivity,
            .usage_credits_live = &job.session.usage_credits,
            .on_usage_credits = TurnHooks.onUsageCredits,
            .on_guest_process = TurnHooks.onGuestProcess,
            .on_delta_ctx = job,
            .on_block = TurnHooks.onBlock,
            .on_task = if (job.kind == .root) TurnHooks.onTask else null,
            .on_agent_tool = TurnHooks.onAgentTool,
            .tool_profile = if (job.kind != .root) .read_only else if (job.plan_mode) .plan else .full,
            .synthetic_input = job.synthetic_input,
            .input_display_text = job.display_text,
            .input_from = job.from,
            .auto_continue_round_budget = job.kind == .root,
            .cancel = job.cancel,
            .pause = &job.session.pause_requested,
            .park_clock = &job.session.park_clock,
            .guest_max_runtime_live = &job.session.guest_max_runtime_live,
            .guest_autocompact_live = &job.session.guest_autocompact_live,
            .poll_steer = if (job.guest_compact) null else TurnHooks.pollSteer,
            .try_close_steer = TurnHooks.tryCloseSteer,
            .max_rounds = job.max_rounds,
            .guest_compact = if (job.guest_compact) job.text else null,
            .keeper_root = self.keeper_root,
            .kept_slot = &job.session.kept_slot,
            .guest_attach = job.attach,
        }, job.text, job.attachments) catch |e| {
            // Handed over: no end of turn here; the successor follows it.
            if (e == error.GuestDetached) {
                self.events.push(self.io, .{ .turn_detached = .{ .sid = job.sid } }) catch {};
                return;
            }
            // Delegated failures carry actionable prose (missing binary,
            // login required, or guest-reported error); prefer that detail.
            const delegate_detail: ?[]const u8 = switch (e) {
                error.DelegateSpawnFailed, error.DelegateFailed, error.DelegateTimeout => loop.lastDelegateErrorNote(),
                else => null,
            };
            err_text = if (delegate_detail) |detail|
                std.fmt.allocPrint(self.gpa, "{s}", .{detail}) catch null
            else if (e == error.ProviderEmptyResponse)
                self.gpa.dupe(u8, "provider returned no user-visible answer or tool call after one recovery attempt") catch null
            else if (e == error.ProviderContentFiltered)
                self.gpa.dupe(u8, "provider blocked the response before producing a user-visible answer") catch null
            else
                http.failureNote(self.gpa, "turn", e) catch null;
            // The reason must survive in the transcript: turn_done frees
            // err_text after status fan-out, so without a durable note the
            // user sees a bare "error" state with no explanation. Provider
            // and delegate paths already persisted their own richer note.
            if (e != error.ProviderError and delegate_detail == null)
                self.persistTurnNote(job, err_text orelse "turn failed");
            self.finishTurnTelemetry(job, "error", err_text orelse @errorName(e), 0, 0);
            self.finishTurn(job.sid, false, false, err_text, null, 0, 0);
            return;
        };
        tokens_in = result.tokens_in;
        tokens_out = result.tokens_out;
        interrupted = result.interrupted;
        self.finishTurnTelemetry(
            job,
            if (interrupted) "interrupted" else if (result.round_budget_reached) "checkpoint" else "ok",
            "",
            tokens_in,
            tokens_out,
        );
        self.finishTurn(job.sid, interrupted, result.round_budget_reached, null, result.text, tokens_in, tokens_out);
    }

    fn finishTurnTelemetry(
        self: *Daemon,
        job: *const TurnJob,
        outcome: []const u8,
        error_text: []const u8,
        tokens_in: u64,
        tokens_out: u64,
    ) void {
        self.store.telemetryFinishTurn(
            job.sid,
            job.turn_id,
            nowMs(self.io),
            outcome,
            error_text,
            tokens_in,
            tokens_out,
        ) catch |err| std.log.warn("could not finish turn telemetry: {t}", .{err});
    }

    /// /compact thread body: like turnMain but runs only the compaction
    /// path. Ends with the normal turn_done bookkeeping (state → idle,
    /// meta broadcast) so clients see a coherent lifecycle.
    fn compactMain(job: *TurnJob) void {
        const self = job.daemon;
        TurnHooks.onPhase(job, .compaction);
        defer {
            self.gpa.free(job.cwd);
            self.gpa.free(job.model);
            self.gpa.free(job.text);
            if (job.display_text) |value| self.gpa.free(value);
            if (job.from) |value| self.gpa.free(value);
            freeMediaRefs(self.gpa, job.attachments);
            self.gpa.destroy(job);
        }

        const ep = registry.resolve(self.gpa, self.environ, self.cfg, job.model) catch |e| {
            const t = std.fmt.allocPrint(self.gpa, "provider resolve failed: {t}", .{e}) catch null;
            self.persistTurnNote(job, t orelse "provider resolve failed");
            self.finishTurn(job.sid, false, false, t, null, 0, 0);
            return;
        };
        defer ep.deinit(self.gpa);
        var cep: ?registry.Endpoint = null;
        if (self.cfg.model_compaction) |cm| {
            cep = registry.resolve(self.gpa, self.environ, self.cfg, cm) catch null;
        }
        defer if (cep) |*c| c.deinit(self.gpa);

        const did = loop.compactSession(self.gpa, self.io, &self.store, .{
            .session_id = job.sid,
            .cwd = job.cwd,
            .endpoint = .{ .url = ep.url, .bearer = ep.bearer, .model = ep.model, .provider_name = ep.provider_name, .backend = ep.backend },
            .http_pool = &self.http_pool,
            .effort = .auto,
            .cfg = self.cfg,
            .extensions = self.extensions,
            .compaction_endpoint = if (cep) |*c| .{ .url = c.url, .bearer = c.bearer, .model = c.model, .provider_name = c.provider_name, .backend = c.backend } else null,
            .approval_mode = .auto, // compaction runs no tools
            .on_block = TurnHooks.onBlock,
            .on_phase = TurnHooks.onPhase,
            .on_delta_ctx = job,
            .cancel = job.cancel,
            .park_clock = &job.session.park_clock,
        }) catch |e| {
            const t = http.failureNote(self.gpa, "compaction", e) catch null;
            self.persistTurnNote(job, t orelse "compaction failed");
            self.finishTurn(job.sid, false, false, t, null, 0, 0);
            return;
        };
        _ = did; // "nothing to compact" already logged as a system_note
        TurnHooks.onPhase(job, .finishing);
        self.finishTurn(job.sid, false, false, null, null, 0, 0);
    }

    fn sendGitStatus(self: *Daemon, client: *Client, sid: u64, result: GitResult) void {
        self.sendTo(client, .{ .session_git_status = .{
            .sid = sid,
            .cwd = result.cwd,
            .branch = result.snapshot.branch(),
            .counts = if (result.snapshot.counts) |c| .{ .ahead = c.ahead, .behind = c.behind } else null,
        } });
    }

    fn pendingLogin(self: *Daemon, name: []const u8) ?*mcp_login.Job {
        var i = self.mcp_logins.items.len;
        while (i > 0) {
            i -= 1;
            const job = self.mcp_logins.items[i];
            if (std.mem.eql(u8, job.name, name)) return job;
        }
        return null;
    }

    fn mcpLoginNotify(ctx: *anyopaque, job: *mcp_login.Job, event: mcp_login.Event) void {
        const self: *Daemon = @ptrCast(@alignCast(ctx));
        const queued: Event = switch (event) {
            .url_ready => .{ .mcp_login_url = job },
            .finished => .{ .mcp_login_done = job },
        };
        self.events.push(self.io, queued) catch std.log.err("MCP login event dropped: {s}", .{@tagName(event)});
    }

    fn pluginMain(job: *PluginJob) void {
        const self = job.daemon;
        job.result = pluginExecute(job) catch |err| blk: {
            const msg = std.fmt.allocPrint(self.gpa, "Plugin command failed: {t}", .{err}) catch
                break :blk .{ .ok = false, .message = "Plugin command failed (out of memory)", .message_owned = false };
            break :blk .{ .ok = false, .message = msg, .message_owned = true };
        };
        self.events.push(self.io, .{ .plugin_ready = job }) catch job.deinit();
    }

    fn pluginExecute(job: *PluginJob) !plugins.Result {
        const self = job.daemon;
        const root = try plugins.rootPath(self.gpa, self.environ);
        defer self.gpa.free(root);
        return plugins.run(self.gpa, self.io, self.environ, root, job.cwd, job.command, &self.plugin_cancel);
    }

    fn requestGitStatus(self: *Daemon, client: *Client, sid: u64) !void {
        const session = (try self.getOrLoadSession(sid)) orelse return;
        var previous: ?git_status.Snapshot = null;
        for (self.git_cache.items) |cached| {
            if (!std.mem.eql(u8, cached.cwd, session.cwd)) continue;
            if (nowMs(self.io) - cached.at_ms < git_status.ttl_ms) {
                self.sendGitStatus(client, sid, cached);
                return;
            }
            previous = cached.snapshot;
        }
        // One bounded worker for all clients; busy callers retry on their next tick.
        if (self.git_thread != null) return;
        const cwd = try self.gpa.dupe(u8, session.cwd);
        errdefer self.gpa.free(cwd);
        const result = try self.gpa.create(GitResult);
        errdefer self.gpa.destroy(result);
        result.* = .{ .client_id = client.id, .sid = sid, .cwd = cwd, .snapshot = .{}, .at_ms = 0 };
        self.git_thread = try std.Thread.spawn(.{}, gitStatusMain, .{ self, result, previous });
    }

    fn gitStatusMain(self: *Daemon, result: *GitResult, previous: ?git_status.Snapshot) void {
        result.snapshot = git_status.probe(self.gpa, self.io, result.cwd, self.environ, &self.git_cancel, previous);
        result.at_ms = nowMs(self.io);
        self.events.push(self.io, .{ .git_ready = result }) catch {
            self.gpa.free(result.cwd);
            self.gpa.destroy(result);
        };
    }

    fn requestRecap(self: *Daemon, client: *Client, sid: u64, seq: u64) !void {
        const session = (try self.getOrLoadSession(sid)) orelse return;
        if (session.archived or session.kind != .root or session.state == .running or
            session.state == .awaiting_approval or seq == 0 or try self.store.lastSeq(sid) != seq)
        {
            self.sendTo(client, .{ .session_recap = .{ .sid = sid, .seq = seq } });
            return;
        }
        for (self.recap_cache.items) |cached| {
            if (cached.sid == sid and cached.seq == seq) {
                self.sendTo(client, .{ .session_recap = .{ .sid = sid, .seq = seq, .text = cached.text, .generated = cached.generated } });
                return;
            }
        }
        if (self.recap_thread != null) {
            self.sendTo(client, .{ .session_recap = .{ .sid = sid, .seq = seq, .retry = true } });
            return;
        }
        // Resolve and own the endpoint before the worker starts; no mutable
        // session or configuration pointer crosses the thread boundary.
        const model = self.cfg.model_compaction orelse
            (if (!proto.isGuestModel(session.model)) session.model else self.handoverAuthorModel() orelse "");
        const endpoint: ?registry.Endpoint = if (model.len > 0 and !proto.isGuestModel(model))
            registry.resolve(self.gpa, self.environ, self.cfg, model) catch null
        else
            null;
        errdefer if (endpoint) |ep| ep.deinit(self.gpa);
        self.recap_cancel.store(false, .release);
        self.recap_thread = try std.Thread.spawn(.{}, recapMain, .{ self, client.id, sid, seq, endpoint });
    }

    fn recapMain(self: *Daemon, client_id: u64, sid: u64, seq: u64, endpoint: ?registry.Endpoint) void {
        defer if (endpoint) |ep| ep.deinit(self.gpa);
        var result = self.generateRecap(sid, endpoint) catch RecapResult{
            .client_id = client_id,
            .sid = sid,
            .seq = seq,
            .text = &.{},
            .generated = false,
        };
        result.client_id = client_id;
        result.sid = sid;
        result.seq = seq;
        self.events.push(self.io, .{ .recap_ready = result }) catch self.gpa.free(result.text);
    }

    fn generateRecap(self: *Daemon, sid: u64, endpoint: ?registry.Endpoint) !RecapResult {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var blocks: std.ArrayList(block.Block) = .empty;
        try self.store.loadTailInto(arena.allocator(), &blocks, sid, 128);
        const snapshot = try recap.snapshot(arena.allocator(), blocks.items);
        var text = snapshot.fallback;
        var generated = false;
        if (endpoint) |ep| {
            var client = try self.http_pool.acquire();
            defer client.deinit();
            const summary = loop.summarizeBounded(self.gpa, arena.allocator(), &client, .{
                .url = ep.url,
                .bearer = ep.bearer,
                .model = ep.model,
                .provider_name = ep.provider_name,
                .backend = ep.backend,
            }, snapshot.transcript, &self.recap_cancel, .{}, recap.prompt, null, 512) catch null;
            if (summary) |value| {
                text = value;
                generated = true;
            }
        }
        return .{ .client_id = 0, .sid = sid, .seq = 0, .text = try recap_limits.plainText(self.gpa, text), .generated = generated };
    }

    /// Native summary model for guest sessions: default, then first native
    /// favorite. Null when everything configured is a guest.
    fn handoverAuthorModel(self: *const Daemon) ?[]const u8 {
        if (!proto.isGuestModel(self.cfg.model_default)) return self.cfg.model_default;
        for (self.cfg.model_favorites) |favorite| if (!proto.isGuestModel(favorite)) return favorite;
        return null;
    }

    /// Cwd markers divide one session's durable log into project epochs.
    /// Only work in the current epoch may justify a guest handover.
    fn sessionNeedsHandover(self: *Daemon, sid: u64) !bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var history: std.ArrayList(block.Block) = .empty;
        try self.store.loadBlocksInto(arena_state.allocator(), &history, sid, 1, 1_000_000);
        return context.handoverSource(history.items).len > 0;
    }

    /// Native model writes a visible handover, then turn_done applies
    /// pending_guest_model. Failures still switch: the briefing is best-effort.
    fn handoverMain(job: *TurnJob) void {
        const self = job.daemon;
        TurnHooks.onPhase(job, .provider);
        defer {
            self.gpa.free(job.cwd);
            self.gpa.free(job.model);
            self.gpa.free(job.text);
            if (job.display_text) |value| self.gpa.free(value);
            if (job.from) |value| self.gpa.free(value);
            freeMediaRefs(self.gpa, job.attachments);
            self.gpa.destroy(job);
        }

        const ep = registry.resolve(self.gpa, self.environ, self.cfg, job.model) catch |e| {
            const t = std.fmt.allocPrint(self.gpa, "handover provider resolve failed: {t}", .{e}) catch null;
            self.persistTurnNote(job, t orelse "handover provider resolve failed");
            self.finishTurn(job.sid, false, false, t, null, 0, 0);
            return;
        };
        defer ep.deinit(self.gpa);

        loop.writeHandover(self.gpa, self.io, &self.store, .{
            .session_id = job.sid,
            .cwd = job.cwd,
            .endpoint = .{ .url = ep.url, .bearer = ep.bearer, .model = ep.model, .provider_name = ep.provider_name, .backend = ep.backend },
            .http_pool = &self.http_pool,
            .effort = job.effort,
            .cfg = self.cfg,
            .approval_mode = .auto,
            .on_block = TurnHooks.onBlock,
            .on_delta = TurnHooks.onDelta,
            .on_reasoning_delta = TurnHooks.onReasoningDelta,
            .on_stream_status = TurnHooks.onStreamStatus,
            .on_phase = TurnHooks.onPhase,
            .on_delta_ctx = job,
            .cancel = job.cancel,
            .park_clock = &job.session.park_clock,
        }, job.text) catch |e| {
            const t = http.failureNote(self.gpa, "handover", e) catch null;
            self.persistTurnNote(job, t orelse "handover failed");
            self.finishTurn(job.sid, false, false, t, null, 0, 0);
            return;
        };
        TurnHooks.onPhase(job, .finishing);
        self.finishTurn(job.sid, false, false, null, null, 0, 0);
    }

    fn finishTurn(
        self: *Daemon,
        sid: u64,
        interrupted: bool,
        round_budget_reached: bool,
        err_text: ?[]u8,
        final_text: ?[]u8,
        tin: u64,
        tout: u64,
    ) void {
        self.events.push(self.io, .{ .turn_done = .{
            .sid = sid,
            .interrupted = interrupted,
            .round_budget_reached = round_budget_reached,
            .err_text = err_text,
            .final_text = final_text,
            .tokens_in = tin,
            .tokens_out = tout,
        } }) catch {
            if (err_text) |t| self.gpa.free(t);
            if (final_text) |t| self.gpa.free(t);
        };
    }

    /// Callbacks invoked ON THE TURN THREAD: encode once, push to the queue.
    /// NOTE: store writes happen on the turn thread (SQLite serialized mode
    /// handles cross-thread use; our store never shares statements).
    const TurnHooks = struct {
        fn onBlock(ctx: ?*anyopaque, b: block.Block) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            if (b.body == .steer) self.retireSentInput(job.session, b.body.steer.text);
            const line = proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = job.sid, .b = b } }) catch return;
            self.events.push(self.io, .{ .turn_block = .{ .sid = job.sid, .line = line, .ends = blockEndsLiveStream(b), .steer = b.body == .steer } }) catch self.gpa.free(line);
        }

        fn onDelta(ctx: ?*anyopaque, text: []const u8) void {
            pushDelta(ctx, text, .text);
        }

        fn onReasoningDelta(ctx: ?*anyopaque, text: []const u8) void {
            pushDelta(ctx, text, .reasoning);
        }

        fn pushDelta(ctx: ?*anyopaque, text: []const u8, stream: LiveStream) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            const msg: proto.DaemonMsg = if (stream == .reasoning)
                .{ .reasoning_delta = .{ .sid = job.sid, .turn_id = 0, .text = text } }
            else
                .{ .delta = .{ .sid = job.sid, .turn_id = 0, .text = text } };
            const line = proto.encode(self.gpa, msg) catch return;
            const copy = self.gpa.dupe(u8, text) catch {
                self.gpa.free(line);
                return;
            };
            self.events.push(self.io, .{ .turn_delta = .{ .sid = job.sid, .line = line, .stream = stream, .text = copy } }) catch {
                self.gpa.free(line);
                self.gpa.free(copy);
            };
        }

        fn onStreamStatus(ctx: ?*anyopaque, bytes: u64, quiet_ms: u64) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            const line = proto.encode(self.gpa, proto.DaemonMsg{ .stream_status = .{ .sid = job.sid, .bytes = bytes, .quiet_ms = quiet_ms } }) catch return;
            self.events.push(self.io, .{ .turn_delta = .{ .sid = job.sid, .line = line } }) catch self.gpa.free(line);
        }

        fn onPhase(ctx: ?*anyopaque, phase: proto.TurnPhase) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            self.events.push(self.io, .{ .turn_phase = .{
                .sid = job.sid,
                .phase = phase,
                .started_at_ms = nowMs(self.io),
            } }) catch {};
        }

        fn onGuestActivity(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            const a = arena.allocator();
            const owned = a.alloc(proto.GuestActivity, items.len) catch {
                arena.deinit();
                return;
            };
            for (items, owned) |item, *copy| copy.* = .{
                .id = a.dupe(u8, item.id) catch return arena.deinit(),
                .parent_id = a.dupe(u8, item.parent_id) catch return arena.deinit(),
                .kind = item.kind,
                .name = a.dupe(u8, item.name) catch return arena.deinit(),
                .detail = a.dupe(u8, item.detail) catch return arena.deinit(),
                .model = a.dupe(u8, item.model) catch return arena.deinit(),
                .output = a.dupe(u8, item.output) catch return arena.deinit(),
                .started_at_ms = item.started_at_ms,
            };
            job.session.guest_activity_mutex.lockUncancelable(self.io);
            if (job.session.guest_activity_arena) |*old| old.deinit();
            job.session.guest_activity_arena = arena;
            job.session.guest_activity = owned;
            job.session.guest_activity_mutex.unlock(self.io);

            const line = proto.encode(self.gpa, proto.DaemonMsg{ .guest_activity = .{
                .sid = job.sid,
                .items = items,
            } }) catch return;
            self.events.push(self.io, .{ .turn_activity = .{ .sid = job.sid, .line = line } }) catch self.gpa.free(line);
        }

        fn onGuestProcess(ctx: ?*anyopaque, pid: u32) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            job.daemon.events.push(job.daemon.io, .{ .turn_guest_pid = .{ .sid = job.sid, .pid = pid } }) catch {};
        }

        fn onUsageCredits(ctx: ?*anyopaque, active: bool) void {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            job.daemon.events.push(job.daemon.io, .{ .turn_usage_credits = .{
                .sid = job.sid,
                .active = active,
            } }) catch {};
        }

        fn onTask(ctx: ?*anyopaque, parent_block_id: u64, args_json: []const u8) tools_registry.ExecOut {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            if (job.kind != .root) return taskError(self.gpa, "nested task calls are disabled");

            const parsed = std.json.parseFromSlice(task_tool.Args, self.gpa, args_json, .{
                .ignore_unknown_fields = false,
            }) catch return taskError(self.gpa, "task arguments do not match the schema");
            defer parsed.deinit();
            const args = parsed.value;
            if (std.mem.trim(u8, args.prompt, " \t\r\n").len == 0)
                return taskError(self.gpa, "task prompt must not be empty");
            if (args.max_rounds == 0 or args.max_rounds > 32)
                return taskError(self.gpa, "task max_rounds must be between 1 and 32");

            var model: ?[]u8 = null;
            if (args.model) |requested| {
                switch (self.resolveTaskModel(job.model, requested)) {
                    .ok => |resolved| model = resolved,
                    .err => |msg| return .{ .output = msg.text, .output_owned = msg.owned, .status = .err },
                }
            }

            const prompt = self.gpa.dupe(u8, args.prompt) catch {
                if (model) |m| self.gpa.free(m);
                return taskError(self.gpa, "out of memory");
            };

            var future = TaskFuture{};
            self.events.push(self.io, .{ .child_start = .{
                .parent_sid = job.sid,
                .parent_block_id = parent_block_id,
                .prompt = prompt,
                .model = model,
                .effort = args.effort,
                .max_rounds = args.max_rounds,
                .future = &future,
            } }) catch {
                self.gpa.free(prompt);
                if (model) |m| self.gpa.free(m);
                return taskError(self.gpa, "daemon is shutting down");
            };
            return future.wait(self.io);
        }

        /// Tools for other sessions: executed by the dispatcher, which owns
        /// every session; this turn parks until it answers.
        fn onAgentTool(ctx: ?*anyopaque, name: []const u8, args_json: []const u8) tools_registry.ExecOut {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            const owned_name = self.gpa.dupe(u8, name) catch return taskError(self.gpa, "out of memory");
            const owned_args = self.gpa.dupe(u8, args_json) catch {
                self.gpa.free(owned_name);
                return taskError(self.gpa, "out of memory");
            };
            var future = TaskFuture{};
            self.events.push(self.io, .{ .agent_tool = .{ .sid = job.sid, .name = owned_name, .args_json = owned_args, .future = &future } }) catch {
                self.gpa.free(owned_name);
                self.gpa.free(owned_args);
                return taskError(self.gpa, "daemon is shutting down");
            };
            return future.wait(self.io);
        }

        fn pollSteer(ctx: ?*anyopaque, gpa: std.mem.Allocator) ?block.Input {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            // Transfer to the loop's allocator (same gpa in practice).
            _ = gpa;
            return self.takeQueuedInput(job.session);
        }

        /// Close only if the queue is empty while holding the same mutex used
        /// by dispatcher enqueue. Once true is returned, future busy-state
        /// input gets a correlated error instead of being stranded.
        fn tryCloseSteer(ctx: ?*anyopaque) bool {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            job.session.steer_mutex.lockUncancelable(self.io);
            defer job.session.steer_mutex.unlock(self.io);
            if (job.session.steer_queue.items.len > 0) return false;
            job.session.steer_accepting = false;
            return true;
        }

        fn onApprovalNeeded(ctx: ?*anyopaque, id: u64, call_id: []const u8, tool: []const u8, args_json: []const u8) bool {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            var id_buf: [24]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{id}) catch return false;
            const line = proto.encode(self.gpa, proto.DaemonMsg{ .approval_request = .{
                .sid = job.sid,
                .approval_id = id_str,
                .call_id = call_id,
                .tool = tool,
                .args_json = args_json,
            } }) catch return false;
            self.events.push(self.io, .{ .turn_awaiting = .{ .sid = job.sid, .line = line } }) catch {
                self.gpa.free(line);
                return false;
            };
            const payload = std.json.Stringify.valueAlloc(self.gpa, .{
                .sid = job.sid,
                .approval_id = id,
                .call_id = call_id,
                .tool = tool,
                .args_json = args_json,
            }, .{}) catch return true;
            self.extensions.fireHook(.on_approval_needed, payload);
            self.gpa.free(payload);
            return true;
        }

        fn onApprovalDone(ctx: ?*anyopaque, id: u64, verdict: approval.Verdict) void {
            _ = id;
            _ = verdict;
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            self.events.push(self.io, .{ .turn_resumed = .{ .sid = job.sid } }) catch {};
        }

        /// ask_user publication: same turn_awaiting machinery as approvals —
        /// pending-line replay, awaiting state, phone nudge — different wire.
        fn onQuestionNeeded(ctx: ?*anyopaque, id: u64, question: []const u8, options: []const []const u8) bool {
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            var id_buf: [24]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{id}) catch return false;
            const line = proto.encode(self.gpa, proto.DaemonMsg{ .question_request = .{
                .sid = job.sid,
                .question_id = id_str,
                .question = question,
                .options = options,
            } }) catch return false;
            self.events.push(self.io, .{ .turn_awaiting = .{ .sid = job.sid, .line = line } }) catch {
                self.gpa.free(line);
                return false;
            };
            return true;
        }

        fn onQuestionDone(ctx: ?*anyopaque, id: u64) void {
            _ = id;
            const job: *TurnJob = @ptrCast(@alignCast(ctx.?));
            const self = job.daemon;
            self.events.push(self.io, .{ .turn_resumed = .{ .sid = job.sid } }) catch {};
        }
    };

    // ----------------------------------------------------------- fan-out --

    const FanCtx = struct { self: *Daemon, sid: u64, line: []const u8 };

    fn fanOutLine(self: *Daemon, sid: u64, line: []const u8) void {
        const ctx = FanCtx{ .self = self, .sid = sid, .line = line };
        self.forEachClient(ctx, fanOne);
    }

    fn fanOne(ctx: FanCtx, client: *Client) void {
        if (!client.said_hello or !client.subscribed(ctx.sid)) return;
        ctx.self.sendLine(client, ctx.line);
    }

    fn fanOutActivityLine(self: *Daemon, sid: u64, line: []const u8) void {
        const ctx = FanCtx{ .self = self, .sid = sid, .line = line };
        self.forEachClient(ctx, struct {
            fn send(c: FanCtx, client: *Client) void {
                if (!client.said_hello or (!client.subscribed(c.sid) and !client.watches_sessions)) return;
                c.self.sendLine(client, c.line);
            }
        }.send);
    }

    /// Approval requests are actionable multiplexer state, not transcript
    /// traffic: session-watch clients receive them even when that session is
    /// not focused/subscribed, so switching to it presents the real card.
    fn fanOutActionableLine(self: *Daemon, sid: u64, line: []const u8) void {
        const ctx = FanCtx{ .self = self, .sid = sid, .line = line };
        self.forEachClient(ctx, struct {
            fn send(c: FanCtx, client: *Client) void {
                if (!client.said_hello or (!client.subscribed(c.sid) and !client.watches_sessions)) return;
                c.self.sendLine(client, c.line);
            }
        }.send);
    }

    fn sendLine(self: *Daemon, client: *Client, line: []const u8) void {
        if (line.len > proto.max_line_bytes) {
            self.sendResponseTooLarge(client);
            return;
        }
        const copy = self.gpa.dupe(u8, line) catch return;
        _ = self.enqueueLine(client, copy);
    }

    /// The session's approval or question stops waiting, however it ended
    /// (answered anywhere, interrupted, its bridge gone): logged as resolved.
    fn clearPendingApproval(self: *Daemon, session: *Session) void {
        const line = session.pending_approval_line orelse return;
        defer self.gpa.free(line);
        session.pending_approval_line = null;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const waiting = attention.pending(arena_state.allocator(), line) orelse return;
        const detail = attention.resolvedDetail(arena_state.allocator(), waiting) catch return;
        self.recordAttention(session.id, .resolved, detail);
    }

    /// Answer a parked Claude Code bridge prompt (no-op for unknown ids).
    /// Replies to the waiting bridge client and returns the session's public
    /// state to running — the delegated turn itself never stopped.
    fn resolveCcPending(self: *Daemon, session: *Session, approval_id: u64, verdict: approval.Verdict) void {
        const pending = session.cc_pending orelse return;
        if (pending.approval_id != approval_id) return;
        session.cc_pending = null;
        session.park_clock.end(self.io, nowMs(self.io));
        if (self.lookupClient(pending.client_id)) |bridge| {
            self.sendTo(bridge, .{ .cc_approval_result = .{
                .sid = session.id,
                .decision = switch (verdict) {
                    .approved => .granted,
                    .denied => .denied,
                },
            } });
        }
        self.clearPendingApproval(session);
        if (session.state == .awaiting_approval) {
            const phase_started = nowMs(self.io);
            session.phase_started_at_ms.store(phase_started, .release);
            session.phase.store(@backingInt(proto.TurnPhase.provider), .release);
            session.state = .running;
            self.store.setSessionStatus(session.id, "running") catch {};
            self.broadcastStatus(session.id, .running);
        }
    }

    /// cc_question options arrive as a raw JSON array of strings from the
    /// bridge; anything else is a malformed ask and is refused.
    fn parseQuestionOptions(arena: std.mem.Allocator, options_json: []const u8) ?[]const []const u8 {
        const parsed = std.json.parseFromSliceLeaky([]const []const u8, arena, options_json, .{}) catch return null;
        if (parsed.len < 2 or parsed.len > 9) return null;
        for (parsed) |option| {
            const trimmed = std.mem.trim(u8, option, " \t\r\n");
            if (trimmed.len == 0 or option.len > 1024) return null;
        }
        return parsed;
    }

    /// Answer a parked bridge ask_user question (no-op for unknown ids).
    fn resolveCcQuestion(self: *Daemon, session: *Session, question_id: u64, answer: ?[]const u8) void {
        const pending = session.cc_question_pending orelse return;
        if (pending.approval_id != question_id) return;
        session.cc_question_pending = null;
        session.park_clock.end(self.io, nowMs(self.io));
        if (self.lookupClient(pending.client_id)) |bridge| {
            self.sendTo(bridge, .{ .cc_question_result = .{ .sid = session.id, .answer = answer } });
        }
        self.clearPendingApproval(session);
        if (session.state == .awaiting_approval) {
            session.phase_started_at_ms.store(nowMs(self.io), .release);
            session.phase.store(@backingInt(proto.TurnPhase.provider), .release);
            session.state = .running;
            self.store.setSessionStatus(session.id, "running") catch {};
            self.broadcastStatus(session.id, .running);
        }
    }

    /// A dying bridge client takes its parked prompt with it — approval or
    /// question alike: without this, the session would sit in
    /// awaiting_approval answering to nobody.
    fn dropCcPendingForClient(self: *Daemon, client_id: u64) void {
        var it = self.sessions.valueIterator();
        while (it.next()) |session_ptr| {
            const session = session_ptr.*;
            var dropped = false;
            if (session.cc_question_pending) |pending| if (pending.client_id == client_id) {
                session.cc_question_pending = null;
                session.park_clock.end(self.io, nowMs(self.io));
                dropped = true;
            };
            if (session.cc_pending) |pending| if (pending.client_id == client_id) {
                session.cc_pending = null;
                session.park_clock.end(self.io, nowMs(self.io));
                dropped = true;
            };
            if (!dropped) continue;
            self.clearPendingApproval(session);
            if (session.state == .awaiting_approval) {
                const phase_started = nowMs(self.io);
                session.phase_started_at_ms.store(phase_started, .release);
                session.phase.store(@backingInt(proto.TurnPhase.provider), .release);
                session.state = .running;
                self.store.setSessionStatus(session.id, "running") catch {};
                self.broadcastStatus(session.id, .running);
            }
        }
    }

    fn sendPendingApprovals(self: *Daemon, client: *Client) void {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            if (session.archived or client.subscribed(session.id)) continue;
            if (session.pending_approval_line) |line| self.sendLine(client, line);
        }
    }

    fn broadcastStatus(self: *Daemon, sid: u64, state: proto.SessionState) void {
        self.broadcastStatusErr(sid, state, null);
    }

    /// The session's whole input queue as a `queued` line: what is queued in
    /// memory for the running turn, then what a pause holds in the store.
    /// Null when empty and `allow_empty` is false (a subscribe needs no
    /// clearing message).
    fn queuedLine(self: *Daemon, session: *Session, allow_empty: bool) ?[]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const paused = self.store.pausedInputs(arena, session.id) catch &.{};
        // Encoded under the lock: a turn's poll_steer takes from the front
        // and frees what it took.
        session.steer_mutex.lockUncancelable(self.io);
        defer session.steer_mutex.unlock(self.io);
        const sent = session.steer_sent.items;
        const queued = session.steer_queue.items;
        const items = arena.alloc(proto.QueuedInput, sent.len + queued.len + paused.len) catch return null;
        @memcpy(items[0..sent.len], sent);
        @memcpy(items[sent.len..][0..queued.len], queued);
        @memcpy(items[sent.len + queued.len ..], paused);
        if (items.len == 0 and !allow_empty) return null;
        return proto.encode(self.gpa, proto.DaemonMsg{ .queued = .{ .sid = session.id, .items = items } }) catch null;
    }

    /// A turn takes the oldest queued input. It shows as sent, and can no
    /// longer be taken back, until its steer block appears (retireSentInput).
    /// Turn thread.
    pub fn takeQueuedInput(self: *Daemon, session: *Session) ?block.Input {
        const taken = take: {
            session.steer_mutex.lockUncancelable(self.io);
            defer session.steer_mutex.unlock(self.io);
            if (session.pause_requested.load(.acquire) or session.steer_queue.items.len == 0) return null;
            const queued = session.steer_queue.orderedRemove(0);
            if (dupeInput(self.gpa, queued.input)) |copy| {
                session.steer_sent.append(self.gpa, .{ .id = queued.id, .input = copy, .sent = true }) catch copy.deinit(self.gpa);
            } else |_| {}
            break :take queued.input;
        };
        self.events.push(self.io, .{ .queue_changed = session.id }) catch {};
        return taken;
    }

    /// A steer block is the agent reading a sent input: it leaves the queue.
    /// Matched by text, since a guest's replayed steer carries no id.
    pub fn retireSentInput(self: *Daemon, session: *Session, text: []const u8) void {
        session.steer_mutex.lockUncancelable(self.io);
        defer session.steer_mutex.unlock(self.io);
        for (session.steer_sent.items, 0..) |queued, i| if (std.mem.eql(u8, queued.input.text, text)) {
            session.steer_sent.orderedRemove(i).input.deinit(self.gpa);
            return;
        };
    }

    /// After any change to a session's queue: every subscriber gets it whole.
    fn publishQueue(self: *Daemon, session: *Session) void {
        const line = self.queuedLine(session, true) orelse return;
        defer self.gpa.free(line);
        self.fanOutLine(session.id, line);
    }

    fn broadcastUsageCredits(self: *Daemon, sid: u64, state: proto.SessionState, active: bool) void {
        const session = self.sessions.get(sid);
        const status_now = nowMs(self.io);
        const active_turn = state == .running or state == .awaiting_approval;
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .status = .{
            .sid = sid,
            .state = state,
            .pause = if (session) |ses| sessionPauseState(ses) else .none,
            .phase = if (session) |ses| if (active_turn)
                @fromBackingInt(@intCast(ses.phase.load(.acquire)))
            else
                null else null,
            .turn_ms = if (session) |ses| if (active_turn)
                elapsedSince(ses.turn_started_at_ms.load(.acquire), status_now)
            else
                null else null,
            .phase_ms = if (session) |ses| if (active_turn)
                elapsedSince(ses.phase_started_at_ms.load(.acquire), status_now)
            else
                null else null,
            .usage_credits = active,
            .guest_pid = if (session) |ses| ses.guest_pid.load(.acquire) else 0,
        } }) catch return;
        defer self.gpa.free(line);
        const ctx = FanCtx{ .self = self, .sid = sid, .line = line };
        self.forEachClient(ctx, struct {
            fn send(value: FanCtx, client: *Client) void {
                if (!client.said_hello or (!client.subscribed(value.sid) and !client.watches_sessions)) return;
                value.self.sendLine(client, value.line);
            }
        }.send);
    }

    /// Status with its reason attached: an error state must never reach a
    /// client without the text that explains it.
    fn broadcastStatusErr(self: *Daemon, sid: u64, state: proto.SessionState, err_text: ?[]const u8) void {
        const session = self.sessions.get(sid);
        // A turn that ended has nothing streaming (clients drop theirs too).
        if (session) |ses| if (state == .idle or state == .done or state == .err) endLiveStream(self.gpa, ses, .both);
        // ...and agents waiting on it get its answer.
        if (state == .idle or state == .done or state == .err) self.resolveAgentWaits(sid);
        const status_now = nowMs(self.io);
        const active_turn = state == .running or state == .awaiting_approval;
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .status = .{
            .sid = sid,
            .state = state,
            .pause = if (session) |ses| sessionPauseState(ses) else .none,
            .err_text = err_text,
            .phase = if (session) |ses| if (active_turn)
                @fromBackingInt(@intCast(ses.phase.load(.acquire)))
            else
                null else null,
            .turn_ms = if (session) |ses| if (active_turn)
                elapsedSince(ses.turn_started_at_ms.load(.acquire), status_now)
            else
                null else null,
            .phase_ms = if (session) |ses| if (active_turn)
                elapsedSince(ses.phase_started_at_ms.load(.acquire), status_now)
            else
                null else null,
            .usage_credits = if (session) |ses| ses.usage_credits.load(.acquire) else false,
            .guest_pid = if (session) |ses| ses.guest_pid.load(.acquire) else 0,
        } }) catch return;
        defer self.gpa.free(line);
        const ctx = FanCtx{ .self = self, .sid = sid, .line = line };
        self.forEachClient(ctx, struct {
            fn send(value: FanCtx, client: *Client) void {
                if (!client.said_hello or (!client.subscribed(value.sid) and !client.watches_sessions)) return;
                value.self.sendLine(client, value.line);
            }
        }.send);
    }

    /// Councils are config, not daemon state: read fresh on every request so
    /// hand-edits to config.toml are visible without a reload verb.
    fn sendCouncilList(self: *Daemon, client: *Client) !void {
        var loaded = config.load(self.gpa, self.io, self.environ) catch {
            self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
            return;
        };
        defer loaded.deinit();
        const infos = try self.gpa.alloc(proto.CouncilInfo, loaded.value.councils.len);
        defer self.gpa.free(infos);
        for (loaded.value.councils, 0..) |council, i| {
            infos[i] = .{ .name = council.name, .models = council.models };
        }
        self.sendTo(client, .{ .council_list_result = .{ .councils = infos } });
    }

    // ---- tools for other sessions (tools/sessions.zig) ----------------

    /// Run one agent tool call from session `caller_sid`, or with sid 0 from
    /// the assistant outside Marlin named `outside`, and answer it, now or
    /// (wait_for_session on a working session) when that turn ends.
    fn agentTool(self: *Daemon, caller_sid: u64, outside: []const u8, name: []const u8, args_json: []const u8, reply: AgentReply) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const result = self.runAgentTool(arena, caller_sid, outside, name, args_json, reply) catch |err|
            AgentResult{ .text = std.fmt.allocPrint(arena, "error: {t}", .{err}) catch "error", .status = .err };
        if (!result.parked) self.finishAgentTool(reply, result.text, result.status);
    }

    fn hostName(buf: *[256]u8) []const u8 {
        buf.* = @splat(0);
        return if (gethostname(buf, buf.len) == 0) std.mem.sliceTo(buf, 0) else "";
    }

    fn sendVoiceStatus(self: *Daemon, client: *Client) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var host_buf: [256]u8 = undefined;
        const status = voice_host.status(arena.allocator(), self.io, self.environ, hostName(&host_buf)) catch {
            self.sendTo(client, .{ .err = .{ .code = "voice", .msg = "cannot read Marlin's config on the daemon's machine" } });
            return;
        };
        self.sendTo(client, .{ .voice_status_result = status });
    }

    fn startVoiceSetup(self: *Daemon, client: *Client, engine_name: []const u8, mode_name: []const u8) void {
        const engine = voice.Engine.parse(engine_name) orelse
            return self.sendTo(client, .{ .voice_setup_result = .{ .ok = false, .msg = "unknown voice engine" } });
        if (self.voice_setup_thread != null)
            return self.sendTo(client, .{ .voice_setup_result = .{ .ok = false, .msg = "a voice setup is already running on the daemon's machine" } });
        const job = self.gpa.create(VoiceSetupJob) catch return;
        job.* = .{
            .daemon = self,
            .client_id = client.id,
            .engine = engine,
            .mode = if (std.mem.eql(u8, mode_name, "toggle")) .toggle else .ptt,
            .progress = .{ .on_chunk = VoiceSetupJob.onChunk },
        };
        self.voice_setup_job = job;
        self.voice_setup_thread = std.Thread.spawn(.{}, VoiceSetupJob.run, .{job}) catch {
            self.gpa.destroy(job);
            self.voice_setup_job = null;
            self.sendTo(client, .{ .voice_setup_result = .{ .ok = false, .msg = "could not start the voice setup" } });
            return;
        };
    }

    fn startVoiceTranscribe(self: *Daemon, client: *Client, request_id: u64, audio_base64: []const u8) void {
        if (self.voice_transcribe_thread != null)
            return self.sendTo(client, .{ .voice_transcript = .{ .request_id = request_id, .err = "another clip is being transcribed; try again in a moment" } });
        const decoder = std.base64.standard.Decoder;
        const audio = self.gpa.alloc(u8, decoder.calcSizeForSlice(audio_base64) catch 0) catch return;
        decoder.decode(audio, audio_base64) catch {
            self.gpa.free(audio);
            return self.sendTo(client, .{ .voice_transcript = .{ .request_id = request_id, .err = "the clip did not arrive intact" } });
        };
        const job = self.gpa.create(VoiceTranscribeJob) catch {
            self.gpa.free(audio);
            return;
        };
        job.* = .{ .daemon = self, .client_id = client.id, .request_id = request_id, .audio = audio };
        self.voice_transcribe_thread = std.Thread.spawn(.{}, VoiceTranscribeJob.run, .{job}) catch {
            self.gpa.free(audio);
            self.gpa.destroy(job);
            self.sendTo(client, .{ .voice_transcript = .{ .request_id = request_id, .err = "could not start transcribing" } });
            return;
        };
    }

    fn finishAgentTool(self: *Daemon, reply: AgentReply, output: []const u8, status: block.ToolStatus) void {
        switch (reply) {
            .future => |future| {
                if (self.gpa.dupe(u8, output)) |owned| {
                    if (!future.resolve(self.io, owned, true, status)) self.gpa.free(owned);
                } else |_| {
                    _ = future.resolve(self.io, "error: out of memory", false, .err);
                }
            },
            .client => |c| if (self.lookupClient(c.client_id)) |client|
                self.sendTo(client, .{ .agent_tool_result = .{ .request_id = c.request_id, .output = output, .status = status } }),
        }
    }

    const AgentPeer = struct { sid: u64, handle: []const u8, title: []const u8, model: []const u8, cwd: []const u8, state: proto.SessionState, parent: bool };

    fn runAgentTool(self: *Daemon, arena: std.mem.Allocator, caller_sid: u64, outside: []const u8, name: []const u8, args_json: []const u8, reply: AgentReply) !AgentResult {
        if (task_tool.isTool(name)) return self.runBridgeTask(arena, caller_sid, name, args_json, reply);
        const from_outside = caller_sid == 0;
        if (from_outside and outside.len == 0) return .{ .text = "error: name the caller", .status = .err };
        // Answering prompts and reading the log are for the user's own
        // assistant outside Marlin, never for one session about another.
        if (attention.isTool(name) and !from_outside) return .{ .text = "error: unknown tool", .status = .err };
        const rows = try self.store.listSessions(false);
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        const infos = try self.sessionInfos(rows);
        defer self.freeSessionInfos(infos);
        const known = try arena.alloc(u64, infos.len);
        for (infos, known) |info, *id| id.* = info.sid;
        const peers = try arena.alloc(AgentPeer, infos.len);
        for (infos, peers) |info, *peer| {
            var buf: session_handle.Full = undefined;
            peer.* = .{
                .sid = info.sid,
                .handle = try arena.dupe(u8, session_handle.display(&buf, info.sid, known)),
                .title = try arena.dupe(u8, if (info.title.len > 0) info.title else "(untitled)"),
                .model = try arena.dupe(u8, info.model),
                .cwd = try arena.dupe(u8, info.cwd),
                .state = info.state,
                .parent = info.parent_sid != null,
            };
        }
        const me: AgentPeer = if (from_outside) .{ .sid = 0, .handle = "", .title = outside, .model = "", .cwd = "", .state = .idle, .parent = false } else for (peers) |peer| {
            if (peer.sid == caller_sid) break peer;
        } else return .{ .text = "error: this session is not in the session list", .status = .err };

        if (std.mem.eql(u8, name, attention.attention_name)) return .{ .text = try self.attentionLog(arena, args_json, peers, known) };

        if (std.mem.eql(u8, name, sessions_tool.list_name)) {
            var out: std.ArrayList(u8) = .empty;
            if (from_outside)
                try out.appendSlice(arena, "Marlin sessions:\n")
            else
                try out.print(arena, "You are {s} \"{s}\" ({s}). Other sessions:\n", .{ me.handle, me.title, me.model });
            var others: usize = 0;
            for (peers) |peer| {
                if (peer.sid == caller_sid) continue;
                others += 1;
                try out.print(arena, "\n{s}  {s}  {s}  \"{s}\"  {s}{s}", .{
                    peer.handle,                                  agentStateLabel(peer.state), peer.model, peer.title, peer.cwd,
                    if (peer.parent) "  (child session)" else "",
                });
            }
            if (others == 0) try out.appendSlice(arena, "\n(none)");
            return .{ .text = out.items };
        }

        const handle_query = blk: {
            const parsed = std.json.parseFromSliceLeaky(sessions_tool.HandleArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
                return .{ .text = "error: give the session's handle (see `sessions`)", .status = .err };
            break :blk std.mem.trim(u8, parsed.handle, " \t\r\n");
        };
        const target_sid = session_handle.resolve(handle_query, known) catch |err| return .{ .text = switch (err) {
            error.PrefixTooShort => "error: that handle is too short; use at least 4 characters",
            error.InvalidHandle => "error: that is not a session handle (see `sessions`)",
            error.NotFound => "error: no session has that handle (see `sessions`)",
            error.Ambiguous => "error: that handle matches more than one session; use more characters",
        }, .status = .err };
        const target = for (peers) |peer| {
            if (peer.sid == target_sid) break peer;
        } else unreachable;
        if (std.mem.eql(u8, name, sessions_tool.read_name)) {
            const args = std.json.parseFromSliceLeaky(sessions_tool.ReadArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
                sessions_tool.ReadArgs{ .handle = handle_query };
            const last = std.math.clamp(args.last orelse sessions_tool.default_read_blocks, 1, sessions_tool.max_read_blocks);
            var blocks: std.ArrayList(block.Block) = .empty;
            try self.store.loadTailInto(arena, &blocks, target_sid, @intCast(last));
            const tail = try sessions_tool.transcriptTail(arena, blocks.items);
            return .{ .text = try std.fmt.allocPrint(arena, "{s} \"{s}\" ({s}), {s}, in {s}:\n\n{s}", .{
                target.handle,                               target.title, target.model, agentStateLabel(target.state), target.cwd,
                if (tail.len > 0) tail else "(nothing yet)",
            }) };
        }

        // Reading one's own transcript is fine; messaging or waiting on
        // oneself would only loop or wait on this very turn.
        if (target_sid == caller_sid) return .{ .text = "error: that handle is this session", .status = .err };

        if (std.mem.eql(u8, name, sessions_tool.message_name)) {
            const args = std.json.parseFromSliceLeaky(sessions_tool.MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
                return .{ .text = "error: give handle and text", .status = .err };
            const text = std.mem.trim(u8, args.text, " \t\r\n");
            if (text.len == 0) return .{ .text = "error: the message is empty", .status = .err };
            // An outside caller has no turn to count against and starts a
            // chain rather than continuing one.
            const caller: ?*Session = if (from_outside) null else (try self.getOrLoadSession(caller_sid)) orelse return error.NoSession;
            const hops: u8 = if (caller) |c| @max(c.agent_hops, c.agent_hops_from.get(target_sid) orelse 0) +| 1 else 1;
            if (hops > sessions_tool.max_hops) return .{ .text = try std.fmt.allocPrint(arena, "not sent: this would be hop {d} of a chain of agent messages, past the limit of {d}. Tell the user what you need instead.", .{ hops, sessions_tool.max_hops }), .status = .denied };
            const session = (try self.getOrLoadSession(target_sid)) orelse return error.NoSession;
            if (session.pause_requested.load(.acquire) or self.pending_reboot != null)
                return .{ .text = "not sent: that session is paused", .status = .err };
            if (self.sessionShell(target_sid) != null)
                return .{ .text = "not sent: that session is a shell right now", .status = .err };
            const busy = session.state == .running or session.state == .awaiting_approval;
            // A message that starts a turn makes that turn the user's next
            // read in this session: ask for a short close, not a repeat.
            const brief = !busy and self.cfg.ui_brief_agent_replies;
            const message = if (from_outside) try sessions_tool.outsideMessageText(arena, outside, text) else try sessions_tool.messageText(arena, me.handle, me.title, me.model, text, brief);
            // The transcript shows the sender's words, folded under who sent
            // them; the model reads the message with its reply instructions.
            const sender = if (from_outside) outside else try sessions_tool.senderLabel(arena, me.handle, me.title);
            if (busy) {
                var owned = try self.prepareSteerInput(session.model, message, text, &.{});
                owned.from = self.gpa.dupe(u8, sender) catch |err| {
                    owned.deinit(self.gpa);
                    return err;
                };
                session.steer_mutex.lockUncancelable(self.io);
                if (!session.steer_accepting) {
                    session.steer_mutex.unlock(self.io);
                    owned.deinit(self.gpa);
                    return .{ .text = "not sent: that session is finishing its turn; try again in a moment, or wait_for_session first", .status = .err };
                }
                session.steer_queue.append(self.gpa, .{ .id = ids.next(self.io), .input = owned }) catch |err| {
                    session.steer_mutex.unlock(self.io);
                    owned.deinit(self.gpa);
                    return err;
                };
                session.steer_mutex.unlock(self.io);
                // It lands in a turn that has its own chain: only a message
                // back to this sender continues this one.
                if (caller != null) {
                    const got = try session.agent_hops_from.getOrPut(self.gpa, caller_sid);
                    got.value_ptr.* = if (got.found_existing) @max(got.value_ptr.*, hops) else hops;
                }
                self.publishQueue(session);
                self.releaseWaitsForInput(target_sid, sender);
                return .{ .text = try std.fmt.allocPrint(arena, "Delivered to {s} \"{s}\". It is busy and reads it between its steps. Call wait_for_session to get its answer.", .{ target.handle, target.title }) };
            }
            session.startAgentChain(hops);
            self.startTurnJob(session, message, &.{}, false, text, false, sender) catch |err| {
                if (err == error.SessionBusy) return .{ .text = "not sent: that session just started a turn; try again", .status = .err };
                return err;
            };
            return .{ .text = try std.fmt.allocPrint(arena, "Delivered to {s} \"{s}\". It was idle and has started on it. Call wait_for_session to get its answer.", .{ target.handle, target.title }) };
        }

        if (std.mem.eql(u8, name, sessions_tool.wait_name)) {
            if (target.state == .running or target.state == .awaiting_approval) {
                for (self.agent_waits.items) |w| if (w.caller == target_sid and w.target == caller_sid)
                    return .{ .text = try std.fmt.allocPrint(arena, "not waiting: {s} is waiting for you, so neither would ever finish. Answer it with message_session instead.", .{target.handle}), .status = .err };
                try self.agent_waits.append(self.gpa, .{ .caller = caller_sid, .target = target_sid, .reply = reply });
                return .{ .text = "", .parked = true };
            }
            return .{ .text = try self.agentWaitAnswer(arena, target_sid) };
        }

        if (std.mem.eql(u8, name, attention.approve_name)) {
            const args = std.json.parseFromSliceLeaky(attention.ApproveArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
                return .{ .text = "error: give handle, approval_id and decision", .status = .err };
            const verdict: approval.Verdict = if (std.mem.eql(u8, args.decision, "allow")) .approved else if (std.mem.eql(u8, args.decision, "deny")) .denied else return .{ .text = "error: decision is allow or deny", .status = .err };
            const waiting = self.waitingOn(arena, target_sid, .approval, args.approval_id) orelse
                return .{ .text = try std.fmt.allocPrint(arena, "not answered: {s} is not waiting on that approval (any more); see attention", .{target.handle}), .status = .err };
            self.answerApproval(waiting.session, waiting.id, verdict);
            return .{ .text = try std.fmt.allocPrint(arena, "{s} in {s} \"{s}\".", .{ if (verdict == .approved) "Allowed" else "Denied", target.handle, target.title }) };
        }

        if (std.mem.eql(u8, name, attention.answer_name)) {
            const args = std.json.parseFromSliceLeaky(attention.AnswerArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
                return .{ .text = "error: give handle, question_id and answer", .status = .err };
            const answer = std.mem.trim(u8, args.answer, " \t\r\n");
            if (answer.len == 0 or answer.len > 8192) return .{ .text = "error: answers are 1..8192 bytes", .status = .err };
            const waiting = self.waitingOn(arena, target_sid, .question, args.question_id) orelse
                return .{ .text = try std.fmt.allocPrint(arena, "not answered: {s} is not waiting on that question (any more); see attention", .{target.handle}), .status = .err };
            try self.answerQuestion(waiting.session, waiting.id, answer);
            return .{ .text = try std.fmt.allocPrint(arena, "Answered {s} \"{s}\".", .{ target.handle, target.title }) };
        }
        return .{ .text = "error: unknown tool", .status = .err };
    }

    /// The `attention` tool: logged moments after `after`, each with its
    /// session's handle and title.
    fn attentionLog(self: *Daemon, arena: std.mem.Allocator, args_json: []const u8, peers: []const AgentPeer, known: []const u64) ![]const u8 {
        const args = std.json.parseFromSliceLeaky(attention.AttentionArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch attention.AttentionArgs{};
        const latest = try self.store.lastAttentionSeq();
        // Sequence numbers have no gaps (only the oldest are pruned), so the
        // newest N start right after latest - N.
        const after = args.after orelse if (args.last) |n| latest -| std.math.clamp(n, 1, attention.max_limit) else 0;
        const limit = std.math.clamp(args.limit orelse args.last orelse attention.default_limit, 1, attention.max_limit);
        const rows = try self.store.attentionAfter(after, limit);
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        const events = try arena.alloc(attention.Event, rows.len);
        for (rows, events) |row, *event| {
            var buf: session_handle.Full = undefined;
            const title = for (peers) |peer| {
                if (peer.sid == row.sid) break peer.title;
            } else "";
            event.* = .{
                .seq = row.seq,
                .at_ms = row.at_ms,
                .handle = try arena.dupe(u8, session_handle.display(&buf, row.sid, known)),
                .title = title,
                .kind = try arena.dupe(u8, row.kind),
                .detail = try arena.dupe(u8, row.detail),
            };
        }
        return attention.eventsJson(arena, latest, events);
    }

    const Waiting = struct { session: *Session, id: u64 };

    /// Session `sid` when it is waiting on exactly this approval or question.
    fn waitingOn(self: *Daemon, arena: std.mem.Allocator, sid: u64, kind: attention.Kind, id: []const u8) ?Waiting {
        const session = self.sessions.get(sid) orelse return null;
        const line = session.pending_approval_line orelse return null;
        const waiting = attention.pending(arena, line) orelse return null;
        if (waiting.kind != kind or !std.mem.eql(u8, waiting.id, std.mem.trim(u8, id, " \t\r\n"))) return null;
        return .{ .session = session, .id = std.fmt.parseInt(u64, waiting.id, 10) catch return null };
    }

    /// Decide approval `id`, whoever asked: the native gate, else a parked
    /// Claude Code bridge prompt (same approval bar, different waiter).
    /// First decision wins; stale ones are ignored.
    fn answerApproval(self: *Daemon, session: *Session, id: u64, verdict: approval.Verdict) void {
        if (!session.gate.resolve(self.io, id, verdict))
            self.resolveCcPending(session, id, verdict);
    }

    /// Answer question `id`: the native gate, else a parked bridge question.
    /// First answer wins.
    fn answerQuestion(self: *Daemon, session: *Session, id: u64, answer: []const u8) !void {
        const copy = try self.gpa.dupe(u8, answer);
        if (session.question_gate.resolve(self.io, id, copy)) {
            // The turn thread resumes and pushes turn_resumed itself.
        } else {
            self.gpa.free(copy);
            self.resolveCcQuestion(session, id, answer);
        }
    }

    /// What wait_for_session returns: the session's state and last reply.
    fn agentWaitAnswer(self: *Daemon, arena: std.mem.Allocator, sid: u64) ![]const u8 {
        var blocks: std.ArrayList(block.Block) = .empty;
        try self.store.loadTailInto(arena, &blocks, sid, 50);
        const state: proto.SessionState = if (self.sessions.get(sid)) |s| s.state else .idle;
        const last = sessions_tool.lastReply(blocks.items) orelse "(it has not replied yet)";
        return std.fmt.allocPrint(arena, "It is {s}. Its last reply:\n\n{s}", .{ agentStateLabel(state), last });
    }

    /// `sid`'s turn ended (or it went away): answer everyone waiting on it.
    pub fn resolveAgentWaits(self: *Daemon, sid: u64) void {
        var i: usize = 0;
        while (i < self.agent_waits.items.len) {
            const w = self.agent_waits.items[i];
            if (w.target != sid) {
                i += 1;
                continue;
            }
            _ = self.agent_waits.orderedRemove(i);
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const text = self.agentWaitAnswer(arena_state.allocator(), sid) catch "error: could not read that session";
            self.finishAgentTool(w.reply, text, .ok);
        }
    }

    /// `caller` stops waiting (interrupted): answer its waits with `text`.
    fn releaseAgentWaits(self: *Daemon, caller: u64, text: []const u8, status: block.ToolStatus) void {
        var i: usize = 0;
        while (i < self.agent_waits.items.len) {
            const w = self.agent_waits.items[i];
            if (w.caller != caller) {
                i += 1;
                continue;
            }
            _ = self.agent_waits.orderedRemove(i);
            self.finishAgentTool(w.reply, text, status);
        }
    }

    /// Input reached session `sid` while it may be parked in wait_for_session:
    /// end those waits, so it takes its next step and reads the input. Left
    /// waiting, it held every message (often from the very session it waited
    /// on) and everything the user typed until that other turn ended.
    fn releaseWaitsForInput(self: *Daemon, sid: u64, who: []const u8) void {
        var i: usize = 0;
        while (i < self.agent_waits.items.len) {
            const w = self.agent_waits.items[i];
            if (w.caller != sid) {
                i += 1;
                continue;
            }
            _ = self.agent_waits.orderedRemove(i);
            var buf: session_handle.Full = undefined;
            const handle = session_handle.display(&buf, w.target, &.{});
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const text = std.fmt.allocPrint(arena_state.allocator(), "Stopped waiting on {s}: {s} sent you a message, which you read next. {s} is still working; call wait_for_session again once you have dealt with the message.", .{ handle, who, handle }) catch "Stopped waiting: a message arrived for you, which you read next.";
            self.finishAgentTool(w.reply, text, .ok);
        }
    }

    /// A bridge connection went away: its waits have no one to answer.
    fn dropClientAgentWaits(self: *Daemon, client_id: u64) void {
        var i: usize = 0;
        while (i < self.agent_waits.items.len) {
            const w = self.agent_waits.items[i];
            if (w.reply == .client and w.reply.client.client_id == client_id) {
                _ = self.agent_waits.orderedRemove(i);
            } else i += 1;
        }
    }

    /// Bridged `task` / `task_batch` from a guest session's MCP server: spawn
    /// durable read-only child session(s) on the dispatcher and park until all
    /// complete, matching native TurnHooks.onTask / loop.runTaskBatch.
    fn runBridgeTask(
        self: *Daemon,
        arena: std.mem.Allocator,
        caller_sid: u64,
        name: []const u8,
        args_json: []const u8,
        reply: AgentReply,
    ) !AgentResult {
        if (caller_sid == 0) return .{ .text = "error: task is only available inside a session", .status = .err };
        const parent = (try self.getOrLoadSession(caller_sid)) orelse
            return .{ .text = "error: parent session is not active", .status = .err };
        if (parent.kind != .root) return .{ .text = "error: nested task calls are disabled", .status = .err };
        if (parent.archived) return .{ .text = "error: parent session is archived", .status = .err };
        if (parent.cancel.load(.acquire) or parent.pause_requested.load(.acquire))
            return .{ .text = "error: cancelled", .status = .interrupted };

        const is_batch = std.mem.eql(u8, name, task_tool.batch_spec_name);
        if (!is_batch) {
            const args = std.json.parseFromSliceLeaky(task_tool.Args, arena, args_json, .{
                .ignore_unknown_fields = false,
            }) catch return .{ .text = "error: task arguments do not match the schema", .status = .err };
            if (std.mem.trim(u8, args.prompt, " \t\r\n").len == 0)
                return .{ .text = "error: task prompt must not be empty", .status = .err };
            if (args.max_rounds == 0 or args.max_rounds > 32)
                return .{ .text = "error: task max_rounds must be between 1 and 32", .status = .err };
            var model: ?[]u8 = null;
            defer if (model) |m| self.gpa.free(m);
            if (args.model) |requested| {
                switch (self.resolveTaskModel(parent.model, requested)) {
                    .ok => |resolved| model = resolved,
                    .err => |msg| {
                        defer if (msg.owned) self.gpa.free(msg.text);
                        return .{ .text = try arena.dupe(u8, msg.text), .status = .err };
                    },
                }
            }
            try self.bridge_tasks.ensureUnusedCapacity(self.gpa, 1);
            const batch = try self.gpa.create(BridgeTaskBatch);
            const slots = self.gpa.alloc(BridgeTaskSlot, 1) catch |err| {
                self.gpa.destroy(batch);
                return err;
            };
            slots[0] = .{};
            batch.* = .{
                .caller_sid = caller_sid,
                .reply = reply,
                .is_batch = false,
                .slots = slots,
                .remaining = 1,
            };
            self.startChildWithWaiter(
                caller_sid,
                null,
                args.prompt,
                model,
                args.effort,
                args.max_rounds,
                .{ .bridge = .{ .batch = batch, .index = 0 } },
            ) catch |e| {
                batch.deinit(self.gpa);
                return .{ .text = try std.fmt.allocPrint(arena, "error: could not start child session: {t}", .{e}), .status = .err };
            };
            self.bridge_tasks.appendAssumeCapacity(batch);
            return .{ .text = "", .parked = true };
        }

        const parsed = std.json.parseFromSliceLeaky(task_tool.BatchArgs, arena, args_json, .{
            .ignore_unknown_fields = false,
        }) catch return .{ .text = "error: task_batch arguments do not match the schema", .status = .err };
        if (parsed.tasks.len < 2 or parsed.tasks.len > task_tool.max_batch_tasks)
            return .{ .text = "error: task_batch requires between two and eight tasks", .status = .err };

        try self.bridge_tasks.ensureUnusedCapacity(self.gpa, 1);
        const batch = try self.gpa.create(BridgeTaskBatch);
        const slots = self.gpa.alloc(BridgeTaskSlot, parsed.tasks.len) catch |err| {
            self.gpa.destroy(batch);
            return err;
        };
        @memset(slots, .{});
        batch.* = .{
            .caller_sid = caller_sid,
            .reply = reply,
            .is_batch = true,
            .slots = slots,
            .remaining = parsed.tasks.len,
        };

        for (parsed.tasks, 0..) |args, index| {
            if (std.mem.trim(u8, args.prompt, " \t\r\n").len == 0) {
                batch.slots[index] = .{
                    .done = true,
                    .output = "error: task prompt must not be empty",
                    .output_owned = false,
                    .status = .err,
                };
                batch.remaining -= 1;
                continue;
            }
            if (args.max_rounds == 0 or args.max_rounds > 32) {
                batch.slots[index] = .{
                    .done = true,
                    .output = "error: task max_rounds must be between 1 and 32",
                    .output_owned = false,
                    .status = .err,
                };
                batch.remaining -= 1;
                continue;
            }
            var model: ?[]u8 = null;
            defer if (model) |m| self.gpa.free(m);
            if (args.model) |requested| {
                switch (self.resolveTaskModel(parent.model, requested)) {
                    .ok => |resolved| model = resolved,
                    .err => |msg| {
                        batch.slots[index] = .{ .done = true, .output = msg.text, .output_owned = msg.owned, .status = .err };
                        batch.remaining -= 1;
                        continue;
                    },
                }
            }
            self.startChildWithWaiter(
                caller_sid,
                null,
                args.prompt,
                model,
                args.effort,
                args.max_rounds,
                .{ .bridge = .{ .batch = batch, .index = index } },
            ) catch |e| {
                if (std.fmt.allocPrint(self.gpa, "error: could not start child session: {t}", .{e})) |output| {
                    batch.slots[index] = .{ .done = true, .output = output, .output_owned = true, .status = .err };
                } else |_| {
                    batch.slots[index] = .{ .done = true, .output = "error: could not start child session", .output_owned = false, .status = .err };
                }
                batch.remaining -= 1;
            };
        }

        if (batch.remaining == 0) {
            defer batch.deinit(self.gpa);
            const formatted = self.formatBridgeTaskBatch(batch);
            defer if (formatted.owned) self.gpa.free(formatted.output);
            return .{ .text = try arena.dupe(u8, formatted.output), .status = formatted.status };
        }
        self.bridge_tasks.appendAssumeCapacity(batch);
        return .{ .text = "", .parked = true };
    }

    const FormattedBatch = struct { output: []const u8, status: block.ToolStatus, owned: bool };

    fn formatBridgeTaskBatch(self: *Daemon, batch: *const BridgeTaskBatch) FormattedBatch {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const BatchResult = struct {
            index: usize,
            status: []const u8,
            result: std.json.Value,
        };
        const results = arena.alloc(BatchResult, batch.slots.len) catch
            return .{ .output = "error: task_batch out of memory", .status = .err, .owned = false };
        var overall_status: block.ToolStatus = .ok;
        for (batch.slots, results, 0..) |slot, *result, index| {
            const text = slot.output orelse "";
            if (slot.status == .interrupted) overall_status = .interrupted;
            result.* = .{
                .index = index,
                .status = @tagName(slot.status),
                .result = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch .{ .string = text },
            };
        }
        const output = std.json.Stringify.valueAlloc(self.gpa, .{ .results = results }, .{}) catch
            return .{ .output = "error: task_batch could not encode results", .status = .err, .owned = false };
        return .{ .output = output, .status = overall_status, .owned = true };
    }

    fn resolveBridgeTaskSlot(
        self: *Daemon,
        batch: *BridgeTaskBatch,
        index: usize,
        result_json: []const u8,
        result_owned: bool,
        outcome_status: block.ToolStatus,
    ) void {
        const slot = &batch.slots[index];
        if (slot.done) {
            if (result_owned) self.gpa.free(result_json);
            return;
        }
        slot.done = true;
        slot.output = result_json;
        slot.output_owned = result_owned;
        slot.status = outcome_status;
        batch.remaining -= 1;
        if (batch.remaining > 0) return;

        for (self.bridge_tasks.items, 0..) |entry, i| {
            if (entry == batch) {
                _ = self.bridge_tasks.orderedRemove(i);
                break;
            }
        }
        defer batch.deinit(self.gpa);
        if (!batch.is_batch) {
            self.finishAgentTool(batch.reply, batch.slots[0].output orelse "", batch.slots[0].status);
            return;
        }
        const formatted = self.formatBridgeTaskBatch(batch);
        defer if (formatted.owned) self.gpa.free(formatted.output);
        self.finishAgentTool(batch.reply, formatted.output, formatted.status);
    }

    /// A bridge connection went away mid-task: cancel orphaned children and
    /// release the parked batch so no turn hangs or leaks.
    fn dropClientBridgeTasks(self: *Daemon, client_id: u64) void {
        var i: usize = 0;
        while (i < self.bridge_tasks.items.len) {
            const batch = self.bridge_tasks.items[i];
            if (batch.reply == .client and batch.reply.client.client_id == client_id) {
                _ = self.bridge_tasks.orderedRemove(i);
                var sit = self.sessions.valueIterator();
                while (sit.next()) |sp| {
                    const session = sp.*;
                    if (session.task_waiter) |waiter| switch (waiter) {
                        .bridge => |b| if (b.batch == batch) {
                            session.task_waiter = null;
                            cancelActiveSession(self, session);
                        },
                        .future => {},
                    };
                }
                batch.deinit(self.gpa);
            } else i += 1;
        }
    }

    fn sendSessionList(self: *Daemon, client: *Client, include_archived: bool) !void {
        const rows = try self.store.listSessions(include_archived);
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        const infos = try self.sessionInfos(rows);
        defer self.freeSessionInfos(infos);
        self.sendTo(client, .{ .session_list_result = .{ .sessions = infos } });
    }

    /// Project durable rows through the live in-memory state. Returned info
    /// borrows row strings and owns only its outer slice.
    fn freeSessionInfos(self: *Daemon, infos: []proto.SessionInfo) void {
        for (infos) |info| self.gpa.free(info.handle);
        self.gpa.free(infos);
    }

    fn sessionInfos(self: *Daemon, rows: []const store_mod.Store.SessionListing) ![]proto.SessionInfo {
        const infos = try self.gpa.alloc(proto.SessionInfo, rows.len);
        var filled: usize = 0;
        errdefer {
            for (infos[0..filled]) |info| self.gpa.free(info.handle);
            self.gpa.free(infos);
        }
        for (rows, 0..) |row, i| {
            const full_handle = session_handle.full(row.id);
            const handle = try self.gpa.dupe(u8, &full_handle);
            errdefer self.gpa.free(handle);
            const live = self.sessions.get(row.id);
            const stored_pause = if (live == null) try self.store.getPause(row.id) else null;
            defer if (stored_pause) |paused| paused.deinit(self.gpa);

            const state = if (live) |session|
                session.state
            else
                std.meta.stringToEnum(proto.SessionState, row.status) orelse .idle;
            infos[i] = .{
                .sid = row.id,
                .parent_sid = row.parent_sid,
                .kind = row.kind,
                .parent_block_id = row.parent_block_id,
                .max_rounds = row.max_rounds,
                .title = row.title,
                .cwd = row.cwd,
                .model = row.model,
                .effort = row.effort,
                .status = row.status,
                .state = state,
                .pause = if (live) |session| sessionPauseState(session) else if (stored_pause != null) .paused else .none,
                .created_at = row.created_at,
                .tab_order = row.tab_order,
                .running = state == .running,
                .sandboxed = self.sandbox_backend != .unavailable and
                    (if (live) |session| session.sandbox_enabled else self.cfg.permissions_enabled),
                .full_access = if (live) |session| session.approval_mode == .auto else row.approval_mode == .auto,
                .plan_mode = if (live) |session| session.plan_mode else row.plan_mode,
                .usage_credits = if (live) |session| session.usage_credits.load(.acquire) else false,
                .guest_pid = if (live) |session| session.guest_pid.load(.acquire) else 0,
                .network_filtering = self.network.isActive() and
                    (if (live) |session| session.network_filtering_enabled else true),
                .archived = row.archived,
                .shell_id = if (self.sessionShell(row.id)) |host| host.id else 0,
                .shell_title = if (self.sessionShell(row.id)) |host| host.title() else "",
                .shell_cwd = if (self.sessionShell(row.id)) |host| host.cwd else "",
                .handle = handle,
            };
            filled = i + 1;
        }
        return infos;
    }

    fn hasLegacySessionWatcher(self: *Daemon) bool {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        var it = self.clients.valueIterator();
        while (it.next()) |client| {
            if (client.*.said_hello and client.*.watches_sessions and
                !client.*.watches_session_deltas) return true;
        }
        return false;
    }

    /// Compatibility path for already-running protocol-v1 clients. Current
    /// clients opt into catalog deltas, so ordinary mutations never scan or
    /// encode the complete durable session table.
    /// What the Bonjour record advertises: sessions as `marlin ls` counts them
    /// (durable, non-archived). The in-memory map holds only hydrated ones and
    /// is empty at boot, so it is the wrong measure.
    fn advertisedSessionCount(self: *Daemon) usize {
        return @intCast(self.store.countSessions(false) catch 0);
    }

    fn broadcastLegacySessionList(self: *Daemon) void {
        if (self.advertiser) |a| a.setSessions(self.advertisedSessionCount());
        if (!self.hasLegacySessionWatcher()) return;
        const rows = self.store.listSessions(false) catch return;
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        const infos = self.sessionInfos(rows) catch return;
        defer self.freeSessionInfos(infos);
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .session_list_result = .{ .sessions = infos } }) catch return;
        defer self.gpa.free(line);
        const ctx = struct { daemon: *Daemon, encoded: []const u8 }{ .daemon = self, .encoded = line };
        self.forEachClient(ctx, struct {
            fn send(value: @TypeOf(ctx), client: *Client) void {
                if (!client.said_hello or !client.watches_sessions or client.watches_session_deltas) return;
                value.daemon.sendLine(client, value.encoded);
            }
        }.send);
    }

    fn fanOutSessionDelta(self: *Daemon, line: []const u8) void {
        if (self.advertiser) |a| a.setSessions(self.advertisedSessionCount());
        const ctx = struct { daemon: *Daemon, encoded: []const u8 }{ .daemon = self, .encoded = line };
        self.forEachClient(ctx, struct {
            fn send(value: @TypeOf(ctx), client: *Client) void {
                if (!client.said_hello or !client.watches_sessions or !client.watches_session_deltas) return;
                value.daemon.sendLine(client, value.encoded);
            }
        }.send);
    }

    /// A program in a shell asked for the user: every session watcher hears
    /// it, so a shell in a background tab can still reach them.
    fn fanOutShellSignal(self: *Daemon, signal: proto.ShellSignal) void {
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .shell_signal = signal }) catch return;
        defer self.gpa.free(line);
        const ctx = struct { daemon: *Daemon, encoded: []const u8 }{ .daemon = self, .encoded = line };
        self.forEachClient(ctx, struct {
            fn send(value: @TypeOf(ctx), client: *Client) void {
                if (!client.said_hello or !client.watches_sessions) return;
                value.daemon.sendLine(client, value.encoded);
            }
        }.send);
    }

    fn fanOutSessionUpsertRow(self: *Daemon, row: store_mod.Store.SessionListing) void {
        const infos = self.sessionInfos(&.{row}) catch return;
        defer self.freeSessionInfos(infos);
        const line = proto.encode(self.gpa, proto.DaemonMsg{
            .session_upsert = .{ .session = infos[0] },
        }) catch return;
        defer self.gpa.free(line);
        self.fanOutSessionDelta(line);
    }

    fn fanOutSessionRemove(self: *Daemon, sid: u64) void {
        const line = proto.encode(self.gpa, proto.DaemonMsg{ .session_remove = .{ .sid = sid } }) catch return;
        defer self.gpa.free(line);
        self.fanOutSessionDelta(line);
    }

    /// Every open root after a reorder, so clients re-sort the strip.
    fn broadcastTabOrder(self: *Daemon, order: []const u64) void {
        for (order) |sid| {
            const row = self.store.getSessionListing(sid) catch continue;
            defer row.deinit(self.gpa);
            self.fanOutSessionUpsertRow(row);
        }
        self.broadcastLegacySessionList();
    }

    fn broadcastSessionUpsert(self: *Daemon, sid: u64) void {
        const row = self.store.getSessionListing(sid) catch {
            self.broadcastLegacySessionList();
            return;
        };
        defer row.deinit(self.gpa);
        if (row.archived)
            self.fanOutSessionRemove(sid)
        else
            self.fanOutSessionUpsertRow(row);
        self.broadcastLegacySessionList();
    }

    fn broadcastSessionTree(self: *Daemon, sid: u64, archived: bool) void {
        if (self.advertiser) |a| a.setSessions(self.advertisedSessionCount());
        const rows = self.store.listSessionTree(sid) catch {
            self.broadcastLegacySessionList();
            return;
        };
        defer {
            for (rows) |row| row.deinit(self.gpa);
            self.gpa.free(rows);
        }
        for (rows) |row| {
            if (archived or row.archived)
                self.fanOutSessionRemove(row.id)
            else
                self.fanOutSessionUpsertRow(row);
        }
        self.broadcastLegacySessionList();
    }

    /// Send the current catalog (possibly empty → client falls back to
    /// favorites).
    fn sendCatalog(self: *Daemon, client: *Client) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Local dialects lead the fetched OpenRouter catalog: they exist on
        // this machine, not in any remote list, and are only offered when
        // actually usable (binary installed / key configured). Pricing stays
        // null — unknown, never free. Versioned entries are DERIVED from the
        // catalog's anthropic slugs (dots → dashes gives the native model
        // ids Claude Code and the Messages API accept), so the choice tracks
        // reality without a hardcoded list to rot.
        var local_list: std.ArrayList([]const u8) = .empty;
        const cc_available = self.claudeCodeAvailable();
        if (cc_available) {
            // Documented `claude --model` aliases (latest of each family)
            // plus "default" = whatever the user's Claude Code config picks.
            local_list.appendSlice(arena, &.{
                "claudecode/fable",
                "claudecode/opus",
                "claudecode/sonnet",
                "claudecode/default",
            }) catch return;
            self.appendNativeAnthropicIds(arena, &local_list, "claudecode/") catch return;
        }
        if (self.museAvailable()) {
            // `default` keeps the model the user's Muse settings choose.
            local_list.append(arena, "muse/default") catch return;
        }
        if (self.agyAvailable()) {
            // `default` keeps Antigravity's configured model; the concrete
            // ones are those its last session offered (agy keeps no list on
            // disk, and asking it means starting a conversation).
            local_list.append(arena, "agy/default") catch return;
            self.appendAgyIds(arena, &local_list) catch return;
        }
        if (self.codexAvailable()) {
            // `default` delegates model selection to the user's Codex config;
            // concrete ids come from Codex's own model cache and the
            // catalog's openai/gpt-* slugs (guest_models.zig).
            local_list.append(arena, "codex/default") catch return;
            self.appendCodexIds(arena, &local_list) catch return;
        }
        if (self.environ.get("ANTHROPIC_API_KEY")) |key| if (key.len > 0) {
            self.appendNativeAnthropicIds(arena, &local_list, "anthropic/") catch return;
        };

        // A fetched OpenRouter catalog replaces the client's fallback list,
        // so retain configured native favorites that the catalog cannot know
        // about (for example `vercel/…`, `litellm/…`, or a custom provider).
        // Guest favorites stay availability-gated by the binary checks above.
        for (self.cfg.model_favorites) |favorite| {
            if (proto.isGuestModel(favorite)) continue;
            var seen = false;
            for (local_list.items) |existing| {
                if (std.mem.eql(u8, existing, favorite)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) for (self.catalog.items) |existing| {
                if (std.mem.eql(u8, existing.id, favorite)) {
                    seen = true;
                    break;
                }
            };
            if (!seen) local_list.append(arena, favorite) catch return;
        }
        const locals = local_list.items;

        const total = locals.len + self.catalog.items.len;
        const models = self.gpa.alloc([]const u8, total) catch return;
        defer self.gpa.free(models);
        const pricing = self.gpa.alloc(proto.ModelPricing, total) catch return;
        defer self.gpa.free(pricing);
        for (locals, 0..) |id, i| {
            models[i] = id;
            pricing[i] = .{ .model = id };
        }
        for (self.catalog.items, 0..) |m, i| {
            models[locals.len + i] = m.id;
            pricing[locals.len + i] = .{
                .model = m.id,
                .input_per_million = m.input_per_million,
                .output_per_million = m.output_per_million,
                .tiered = m.tiered,
            };
        }
        self.sendTo(client, .{ .model_list_result = .{ .models = models, .pricing = pricing } });
    }

    /// Versioned native model ids for the local Anthropic-family dialects,
    /// derived from the fetched OpenRouter catalog: "openrouter/anthropic/
    /// claude-opus-4.8" → "<prefix>claude-opus-4-8". Batch variants are
    /// API-only routing products, not chat models, and are skipped.
    fn appendNativeAnthropicIds(
        self: *Daemon,
        arena: std.mem.Allocator,
        list: *std.ArrayList([]const u8),
        comptime prefix: []const u8,
    ) !void {
        const catalog_prefix = "openrouter/anthropic/";
        for (self.catalog.items) |m| {
            if (!std.mem.startsWith(u8, m.id, catalog_prefix)) continue;
            const slug = m.id[catalog_prefix.len..];
            if (!std.mem.startsWith(u8, slug, "claude-")) continue;
            if (std.mem.indexOfScalar(u8, slug, ':') != null) continue;
            const entry = try std.fmt.allocPrint(arena, prefix ++ "{s}", .{slug});
            std.mem.replaceScalar(u8, entry[prefix.len..], '.', '-');
            try list.append(arena, entry);
        }
    }

    /// Concrete Codex model ids from Codex's own model cache, for the picker
    /// when the account fetch has not (yet) supplied them via the catalog.
    fn appendCodexIds(self: *Daemon, arena: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (guest_models.codexCachePath(&path_buf, self.environ)) |path| {
            if (Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(4 * 1024 * 1024))) |json| {
                // The account fetch (codex.fetchModels) already put the live
                // list in the catalog; the cache only fills in what it lacks
                // (offline, or before the first fetch lands).
                var cached: std.ArrayList([]const u8) = .empty;
                try guest_models.appendFromCodexCache(arena, &cached, json);
                for (cached.items) |id| {
                    var in_catalog = false;
                    for (self.catalog.items) |m| if (std.mem.eql(u8, m.id, id)) {
                        in_catalog = true;
                        break;
                    };
                    if (!in_catalog) try guest_models.appendUnique(arena, list, id);
                }
            } else |err| std.log.debug("codex model cache unreadable at {s}: {t}", .{ path, err });
        }
    }

    /// True when delegated sessions can actually run: an explicit binary
    /// override, or `claude` executable somewhere on the daemon's PATH.
    fn claudeCodeAvailable(self: *Daemon) bool {
        return self.guestBinaryAvailable(claude_code.binary_env, claude_code.default_binary);
    }

    fn agyAvailable(self: *Daemon) bool {
        return self.guestBinaryAvailable(agy.binary_env, agy.default_binary);
    }

    fn appendAgyIds(self: *Daemon, arena: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
        const saved = (self.store.kvGetText(agy.models_key) catch null) orelse return;
        defer self.gpa.free(saved);
        var cached: std.ArrayList([]const u8) = .empty;
        try agy.appendModelIds(arena, &cached, saved);
        for (cached.items) |id| {
            var in_catalog = false;
            for (self.catalog.items) |m| if (std.mem.eql(u8, m.id, id)) {
                in_catalog = true;
                break;
            };
            if (!in_catalog) try guest_models.appendUnique(arena, list, id);
        }
    }

    fn persistAgyModelsFromCatalog(self: *Daemon) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for (self.catalog.items) |m| {
            if (!std.mem.startsWith(u8, m.id, agy.prefix)) continue;
            const slug = m.id[agy.prefix.len..];
            if (slug.len == 0 or std.mem.eql(u8, slug, "default")) continue;
            if (out.items.len > 0) out.append(self.gpa, '\n') catch return;
            out.appendSlice(self.gpa, slug) catch return;
        }
        if (out.items.len > 0) self.store.kvSetText(agy.models_key, out.items) catch {};
    }

    fn museAvailable(self: *Daemon) bool {
        return self.guestBinaryAvailable(muse.binary_env, muse.default_binary);
    }

    /// Muse has no status command; a stored login or an API key is what it
    /// authenticates with (`muse login` writes `~/.config/muse/auth.json`).
    fn museAuthenticated(self: *Daemon) bool {
        if (!self.museAvailable()) return false;
        if (envReady(self.environ, "META_API_KEY")) return true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (self.environ.get("XDG_CONFIG_HOME")) |config_home|
            std.fmt.bufPrintSentinel(&buf, "{s}/muse/auth.json", .{config_home}, 0) catch return false
        else if (self.environ.get("HOME")) |home|
            std.fmt.bufPrintSentinel(&buf, "{s}/.config/muse/auth.json", .{home}, 0) catch return false
        else
            return false;
        return std.c.access(path, 0) == 0;
    }

    fn codexAvailable(self: *Daemon) bool {
        return self.guestBinaryAvailable(codex.binary_env, codex.default_binary);
    }

    fn guestBinaryAvailable(self: *Daemon, binary_env: []const u8, default_binary: []const u8) bool {
        if (self.environ.get(binary_env)) |override| {
            if (override.len > 0) return true;
        }
        const path = self.environ.get("PATH") orelse return false;
        var it = std.mem.tokenizeScalar(u8, path, ':');
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        while (it.next()) |dir| {
            const full = std.mem.printSentinel(&buf, "{s}/{s}", .{ dir, default_binary }, 0) catch continue;
            if (std.c.access(full, 1) == 0) return true; // 1 = X_OK
        }
        return false;
    }

    const CatalogFetchSlot = struct {
        models: ?[]CatalogModel = null,
        err: ?anyerror = null,

        fn deinit(slot: *CatalogFetchSlot, gpa: std.mem.Allocator) void {
            if (slot.models) |models| {
                for (models) |model| gpa.free(model.id);
                gpa.free(models);
                slot.models = null;
            }
        }
    };

    fn addCatalogWaiter(self: *Daemon, client_id: u64) bool {
        for (self.catalog_waiters.items) |existing| {
            if (existing == client_id) return true;
        }
        self.catalog_waiters.append(self.gpa, client_id) catch return false;
        return true;
    }

    fn flushCatalogWaiters(self: *Daemon, err: ?anyerror) void {
        defer self.catalog_waiters.clearRetainingCapacity();
        for (self.catalog_waiters.items) |client_id| {
            if (self.lookupClient(client_id)) |client| {
                if (err) |e| {
                    var msg_buf: [128]u8 = undefined;
                    self.sendTo(client, .{ .err = .{
                        .code = "catalog",
                        .msg = std.fmt.bufPrint(&msg_buf, "model catalog fetch failed: {t} — picker shows favorites", .{e}) catch "model catalog fetch failed — picker shows favorites",
                    } });
                }
                self.sendCatalog(client);
            }
        }
    }

    /// Worker thread: merge remote OpenRouter models with the installed
    /// guest catalogs in parallel, then hand owned ids to the dispatcher.
    /// Total failure falls back to favorites with a visible reason.
    fn catalogFetchMain(self: *Daemon) void {
        var fetch_err: ?anyerror = null;
        const models = self.fetchCatalog() catch |e| blk: {
            fetch_err = e;
            break :blk self.gpa.alloc(CatalogModel, 0) catch return;
        };
        self.events.push(self.io, .{ .catalog_ready = .{ .models = models, .err = fetch_err } }) catch {
            for (models) |m| self.gpa.free(m.id);
            self.gpa.free(models);
        };
    }

    fn fetchCodexCatalogSlot(self: *Daemon, slot: *CatalogFetchSlot) void {
        var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch |err| {
            slot.err = err;
            return;
        };
        defer child_environ.deinit();
        const models = codex.fetchModels(
            self.gpa,
            self.io,
            &child_environ,
            &self.catalog_cancel,
        ) catch |err| {
            slot.err = err;
            return;
        };
        defer self.gpa.free(models);
        const converted = self.gpa.alloc(CatalogModel, models.len) catch |err| {
            for (models) |model| self.gpa.free(model.id);
            slot.err = err;
            return;
        };
        for (models, 0..) |model, i| converted[i] = .{ .id = model.id };
        slot.models = converted;
    }

    fn fetchAgyCatalogSlot(self: *Daemon, slot: *CatalogFetchSlot) void {
        var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch |err| {
            slot.err = err;
            return;
        };
        defer child_environ.deinit();
        const models = agy.fetchModels(
            self.gpa,
            self.io,
            &child_environ,
            &self.catalog_cancel,
        ) catch |err| {
            slot.err = err;
            return;
        };
        defer self.gpa.free(models);
        const converted = self.gpa.alloc(CatalogModel, models.len) catch |err| {
            for (models) |model| self.gpa.free(model.id);
            slot.err = err;
            return;
        };
        for (models, 0..) |model, i| converted[i] = .{ .id = model.id };
        slot.models = converted;
    }

    fn fetchCatalog(self: *Daemon) ![]CatalogModel {
        var openrouter_slot: CatalogFetchSlot = .{};
        defer openrouter_slot.deinit(self.gpa);
        var codex_slot: CatalogFetchSlot = .{};
        defer codex_slot.deinit(self.gpa);
        var agy_slot: CatalogFetchSlot = .{};
        defer agy_slot.deinit(self.gpa);

        const codex_thread: ?std.Thread = if (self.codexAvailable())
            std.Thread.spawn(.{}, fetchCodexCatalogSlot, .{ self, &codex_slot }) catch blk: {
                fetchCodexCatalogSlot(self, &codex_slot);
                break :blk null;
            }
        else
            null;

        const agy_thread: ?std.Thread = if (self.agyAvailable())
            std.Thread.spawn(.{}, fetchAgyCatalogSlot, .{ self, &agy_slot }) catch blk: {
                fetchAgyCatalogSlot(self, &agy_slot);
                break :blk null;
            }
        else
            null;

        openrouter_slot.models = self.fetchOpenRouterCatalog() catch |err| blk: {
            openrouter_slot.err = err;
            break :blk null;
        };

        if (codex_thread) |thread| thread.join();
        if (agy_thread) |thread| thread.join();

        var out: std.ArrayList(CatalogModel) = .empty;
        errdefer {
            for (out.items) |model| self.gpa.free(model.id);
            out.deinit(self.gpa);
        }
        const slots = [_]*CatalogFetchSlot{ &openrouter_slot, &codex_slot, &agy_slot };
        var any_source = false;
        var last_err: ?anyerror = null;
        var total_models: usize = 0;
        for (slots) |slot| {
            if (slot.models) |models| {
                total_models += models.len;
                any_source = true;
            } else if (slot.err) |err| {
                last_err = err;
            }
        }
        if (!any_source) return last_err orelse error.CatalogUnavailable;
        try out.ensureTotalCapacity(self.gpa, total_models);
        for (slots) |slot| {
            if (slot.models) |models| {
                out.appendSliceAssumeCapacity(models);
                self.gpa.free(models);
                slot.models = null;
            }
        }
        std.sort.insertion(CatalogModel, out.items, {}, struct {
            fn lessThan(_: void, a: CatalogModel, b: CatalogModel) bool {
                return std.mem.lessThan(u8, a.id, b.id);
            }
        }.lessThan);
        return out.toOwnedSlice(self.gpa);
    }

    fn fetchOpenRouterCatalog(self: *Daemon) ![]CatalogModel {
        const url = try registry.openrouterModelsUrl(self.gpa, self.environ, self.cfg);
        defer self.gpa.free(url);

        const res = try http.get(
            self.gpa,
            self.io,
            self.environ,
            url,
            8 * 1024 * 1024,
            30_000,
            &self.catalog_cancel,
        );
        defer self.gpa.free(res.body);
        defer if (res.content_type) |ct| self.gpa.free(ct);
        if (res.status >= 400) return error.CatalogHttp;

        return parseCatalog(self.gpa, res.body);
    }

    fn broadcastMeta(self: *Daemon, sid: u64, tin: u64, tout: u64) void {
        if (self.sessions.get(sid)) |session|
            self.store.setSessionContext(sid, session.storedContext()) catch |err|
                std.log.warn("could not persist context gauge: {t}", .{err});
        const line = proto.encode(self.gpa, self.sessionMeta(sid, tin, tout)) catch return;
        defer self.gpa.free(line);
        self.fanOutLine(sid, line);
    }

    /// The status gauge for `sid` as the daemon knows it now.
    fn sessionMeta(self: *Daemon, sid: u64, tin: u64, tout: u64) proto.DaemonMsg {
        var used: u64 = 0;
        var limit: u64 = 0;
        if (self.sessions.get(sid)) |session| {
            used = session.context_used.load(.acquire);
            // Guests never assemble Marlin context, so the window is the one
            // they report (a lookup on `claudecode/…` would match "claude"
            // and paint a wrong gauge); none reported, no gauge.
            limit = if (proto.isGuestModel(session.model))
                session.guest_context_limit.load(.acquire)
            else
                context.contextLimit(session.model);
            if (limit == 0) used = 0;
        }
        return .{ .session_meta = .{
            .sid = sid,
            .tokens_in = tin,
            .tokens_out = tout,
            .context_used = used,
            .context_limit = limit,
        } };
    }

    // ---------------------------------------------------------- shutdown --

    /// Complete a pending /reboot once every session is quiescent. Sends the
    /// ok ack, tears down, then closes the requesting connection; ACK plus EOF
    /// is the client's cue to exec and autostart the new binary.
    // ------------------------------------------------------- handover --
    // Graceful handover (handover.zig). Outgoing: build (optional), pause
    // sessions, stop shell readers, start the successor with our listener,
    // lock and PTYs, then on its `ready` move every client with a token and
    // exit once each has arrived. Incoming: adopt all of that in serve().

    fn anySessionActive(self: *Daemon) bool {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const state = sp.*.state;
            if (sp.*.handed_over) continue;
            if (state == .running or state == .awaiting_approval) return true;
        }
        return false;
    }

    const NoticeCtx = struct { self: *Daemon, line: []const u8 };

    /// To handover watchers: a restart's progress or failure.
    fn handoverNotice(self: *Daemon, text: []const u8, err: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const line = proto.encode(arena.allocator(), proto.DaemonMsg{ .daemon_notice = .{ .text = text, .err = err } }) catch return;
        self.forEachClient(NoticeCtx{ .self = self, .line = line }, struct {
            fn send(ctx: NoticeCtx, client: *Client) void {
                if (client.said_hello and client.watches_handover) ctx.self.sendLine(client, ctx.line);
            }
        }.send);
    }

    fn requestHandover(self: *Daemon, client: *Client, force: bool, build: bool) !void {
        if (self.pending_reboot != null or self.outgoing != null) {
            self.sendTo(client, .{ .err = .{ .code = "reboot_pending", .msg = "a restart is already under way" } });
            return;
        }
        if (self.marlin_exe == null) {
            self.sendTo(client, .{ .err = .{ .code = "handover", .msg = "this Marlin cannot find its own executable to restart" } });
            return;
        }
        const out = try self.gpa.create(Outgoing);
        out.* = .{ .phase = if (build) .building else .quiescing, .requester = client.id, .force = force };
        self.outgoing = out;
        self.sendTo(client, .{ .ok = .{} });
        if (!build) return self.handoverQuiesce();
        self.handoverNotice("building Marlin…", false);
        out.build_thread = std.Thread.spawn(.{}, buildForHandover, .{self}) catch
            return self.abortHandover("could not start the build; Marlin keeps running");
    }

    /// Worker: rebuild this daemon's checkout in place (self_build.zig).
    fn buildForHandover(self: *Daemon) void {
        const msg: ?[]u8 = if (self_build.build(self.gpa, self.io, "Marlin")) |candidate| {
            self.gpa.free(candidate);
            self.events.push(self.io, .{ .handover_built = .{ .failed = false } }) catch {};
            return;
        } else |err| switch (err) {
            error.NotSourceBuild => self.gpa.dupe(u8, "this Marlin is not a source build: update it with its installer") catch null,
            else => std.fmt.allocPrint(self.gpa, "the build failed ({t}); Marlin keeps running, details in its log", .{err}) catch null,
        };
        self.events.push(self.io, .{ .handover_built = .{ .failed = true, .msg = msg } }) catch if (msg) |m| self.gpa.free(m);
    }

    fn handoverQuiesce(self: *Daemon) void {
        const out = self.outgoing orelse return;
        out.phase = .quiescing;
        self.handoverNotice("restarting Marlin…", false);
        // Kept guest turns run on and the successor follows them; the rest
        // are paused with restart intent, so the successor resumes them.
        self.detachKeptTurns();
        self.pauseActiveSessions(true, out.force) catch |err| {
            std.log.err("handover: could not pause sessions: {t}", .{err});
            return self.abortHandover("could not pause the running sessions; Marlin keeps running");
        };
        self.maybeFinishReboot();
    }

    /// Sessions are quiet: stop accepting and stop reading shells. The
    /// snapshot waits for an event behind every shell_output already queued.
    fn handoverQuiesced(self: *Daemon) void {
        const out = self.outgoing orelse return;
        out.phase = .snapshotting;
        self.handing_over.store(true, .release);
        self.nudgeAcceptLoop();
        var it = self.shells.valueIterator();
        while (it.next()) |hp| if (hp.*.pty) |pty| pty.pauseReader();
        self.events.push(self.io, .handover_snapshot) catch
            self.abortHandover("could not start the new Marlin; Marlin keeps running");
    }

    fn startSuccessor(self: *Daemon) !void {
        const out = self.outgoing orelse return;
        const lock = self.instance_lock orelse return error.NoInstanceLock;
        if (self.listen_fd < 0) return error.NoListener;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var shells: std.ArrayList(handover.ShellState) = .empty;
        var inherit: std.ArrayList(std.posix.fd_t) = .empty;
        try inherit.appendSlice(arena, &.{ self.listen_fd, lock.handle });
        var it = self.shells.valueIterator();
        while (it.next()) |hp| {
            const host = hp.*;
            const pty = host.pty orelse continue;
            const snapshot = try host.snapshot(arena);
            const encoder = std.base64.standard.Encoder;
            const encoded = try arena.alloc(u8, encoder.calcSize(snapshot.len));
            try shells.append(arena, .{
                .id = host.id,
                .sid = host.sid,
                .pid = pty.pid,
                .master_fd = pty.master,
                .cols = host.geometry.cols,
                .rows = host.geometry.rows,
                .cell_width = host.geometry.cell_width,
                .cell_height = host.geometry.cell_height,
                .cwd = host.cwd,
                .created_at_ms = host.created_at_ms,
                .ran = host.ran,
                .commands = host.commands.items,
                .snapshot_base64 = encoder.encode(encoded, snapshot),
            });
            try inherit.append(arena, pty.master);
        }
        const control = try handover.controlPair();
        out.control_fd = control[0];
        if (std.c.pipe(&out.wake) != 0) {
            out.wake = .{ -1, -1 };
            _ = std.c.close(control[1]);
            return error.PipeFailed;
        }
        for (out.wake) |fd| setCloseOnExec(fd) catch {};
        out.child = handover.spawnSuccessor(self.gpa, self.io, self.marlin_exe.?, self.environ, control[1], inherit.items) catch |err| {
            _ = std.c.close(control[1]);
            return err;
        };
        _ = std.c.close(control[1]);
        out.phase = .starting;
        out.reader = try std.Thread.spawn(.{}, readSuccessor, .{ self, out });
        try handover.send(self.gpa, out.control_fd, handover.State{
            .listen_fd = self.listen_fd,
            .lock_fd = lock.handle,
            .predecessor_pid = std.c.getpid(),
            .next_shell_id = self.next_shell_id,
            .shells = shells.items,
        });
        std.log.info("handover: started successor pid {d} with {d} shell(s)", .{ out.child.?.id.?, shells.items.len });
        self.handoverNotice("starting the new Marlin…", false);
    }

    /// Control reader (outgoing side): the successor's reports, and the
    /// arrival deadline once one is set.
    fn readSuccessor(self: *Daemon, out: *Outgoing) void {
        var reader: handover.LineReader = .{ .fd = out.control_fd };
        defer reader.deinit(self.gpa);
        while (true) {
            while (reader.take()) |line| {
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const report = handover.parseReport(arena_state.allocator(), line) catch continue;
                const kind: @FieldType(@FieldType(Event, "handover_report"), "kind") = switch (report) {
                    .ready => .ready,
                    .arrived => .arrived,
                    .failed => .failed,
                };
                const text = self.gpa.dupe(u8, switch (report) {
                    .ready => "",
                    .arrived => |a| a.token,
                    .failed => |f| f.msg,
                }) catch continue;
                self.events.push(self.io, .{ .handover_report = .{ .kind = kind, .text = text } }) catch {
                    self.gpa.free(text);
                    return;
                };
            }
            const deadline = out.deadline_ms.load(.acquire);
            const timeout: c_int = if (deadline == 0) -1 else @intCast(std.math.clamp(deadline - nowMs(self.io), 0, std.math.maxInt(c_int)));
            var fds = [_]std.c.pollfd{
                .{ .fd = out.control_fd, .events = std.c.POLL.IN, .revents = 0 },
                .{ .fd = out.wake[0], .events = std.c.POLL.IN, .revents = 0 },
            };
            const ready = std.c.poll(&fds, fds.len, timeout);
            if (ready < 0) continue; // EINTR
            if (ready == 0) {
                if (out.deadline_ms.cmpxchgStrong(deadline, 0, .acq_rel, .acquire) == null)
                    self.events.push(self.io, .handover_deadline) catch return;
                continue;
            }
            if (fds[1].revents != 0) {
                var drained: [64]u8 = undefined;
                if (std.c.read(out.wake[0], &drained, drained.len) <= 0) return;
            }
            if (fds[0].revents == 0) continue;
            const more = reader.fill(self.gpa, 64 * 1024) catch false;
            if (!more) {
                self.events.push(self.io, .handover_closed) catch {};
                return;
            }
        }
    }

    /// The successor is ready: hand each watcher a token, close every
    /// connection, let the web companion finish and free the port, and wait
    /// for the tokens to arrive.
    fn moveClients(self: *Daemon) void {
        const out = self.outgoing orelse return;
        out.phase = .moving;
        // Collected first: flushing waits, and must not hold the registry lock.
        var client_ids: std.ArrayList(u64) = .empty;
        defer client_ids.deinit(std.heap.page_allocator);
        self.forEachClient(&client_ids, struct {
            fn collect(list: *std.ArrayList(u64), client: *Client) void {
                list.append(std.heap.page_allocator, client.id) catch {};
            }
        }.collect);
        for (client_ids.items) |id| {
            const client = self.lookupClient(id) orelse continue;
            if (client.said_hello and client.watches_handover) {
                const token = handover.newToken(self.io);
                out.pending.add(self.gpa, token) catch {};
                if (self.sendToTracked(client, .{ .daemon_handover = .{ .token = &token } })) |seq| {
                    if (!self.waitForClientFlush(client, seq, 2_000))
                        std.log.warn("handover token did not flush to client {d}", .{client.id});
                }
            }
            client.stream.shutdown(self.io, .both) catch {};
        }
        if (self.web_service) |service| service.drain();
        handover.send(self.gpa, out.control_fd, handover.Command{ .web_released = .{} }) catch {};
        std.log.info("handover: moved {d} client(s), waiting for {d} to arrive", .{ client_ids.items.len, out.pending.tokens.items.len });
        if (out.pending.empty()) return self.finishHandover();
        out.deadline_ms.store(nowMs(self.io) + @as(i64, @intCast(@min(self.cfg.reboot_handover_wait_ms, std.math.maxInt(i32)))), .release);
        _ = std.c.write(out.wake[1], "x", 1);
    }

    fn finishHandover(self: *Daemon) void {
        const out = self.outgoing orelse return;
        if (out.phase == .finishing) return;
        out.phase = .finishing;
        handover.send(self.gpa, out.control_fd, handover.Command{ .done = .{} }) catch {};
        self.handed_over = true;
        // The successor runs the shells now: let go without hanging up.
        var it = self.shells.valueIterator();
        while (it.next()) |hp| if (hp.*.pty) |pty| {
            pty.release();
            hp.*.pty = null;
        };
        std.log.info("handover complete; exiting", .{});
        self.events.close(self.io);
        self.running.store(false, .release);
        self.nudgeAcceptLoop();
    }

    /// Before the successor is ready, nothing happened: carry on as before.
    fn abortHandover(self: *Daemon, msg: []const u8) void {
        const out = self.outgoing orelse return;
        std.log.warn("handover aborted: {s}", .{msg});
        self.outgoing = null;
        const requester = out.requester; // `out` is freed below
        if (out.child) |*child| child.kill(self.io);
        out.child = null;
        self.endOutgoing(out);
        var it = self.shells.valueIterator();
        while (it.next()) |hp| if (hp.*.pty) |pty| pty.resumeReader() catch |err|
            std.log.err("shell {d} stopped mirroring: {t}", .{ hp.*.id, err });
        self.handing_over.store(false, .release);
        self.nudgeAcceptLoop();
        // Kept turns this daemon handed over: follow them again.
        var sit = self.sessions.valueIterator();
        while (sit.next()) |sp| {
            sp.*.detaching = false;
            if (sp.*.handed_over) sp.*.state = .idle;
        }
        self.attachKeptTurns();
        self.resumePausedSessions(true) catch |err| std.log.err("could not resume suspended sessions: {t}", .{err});
        self.handoverNotice(msg, true);
        if (self.lookupClient(requester)) |client| self.sendTo(client, .{ .err = .{ .code = "handover", .msg = msg } });
    }

    /// Close the control channel, join its reader and any build, and free.
    fn endOutgoing(self: *Daemon, out: *Outgoing) void {
        if (out.control_fd >= 0) _ = std.c.shutdown(out.control_fd, std.c.SHUT.RDWR);
        if (out.wake[1] >= 0) _ = std.c.close(out.wake[1]);
        if (out.reader) |thread| thread.join();
        if (out.build_thread) |thread| thread.join();
        if (out.wake[0] >= 0) _ = std.c.close(out.wake[0]);
        if (out.control_fd >= 0) _ = std.c.close(out.control_fd);
        out.pending.deinit(self.gpa);
        self.gpa.destroy(out);
    }

    fn handleHandoverEvent(self: *Daemon, ev: Event) void {
        switch (ev) {
            .handover_built => |hb| {
                defer if (hb.msg) |m| self.gpa.free(m);
                const out = self.outgoing orelse return;
                if (out.build_thread) |thread| thread.join();
                out.build_thread = null;
                if (hb.failed) return self.abortHandover(hb.msg orelse "the build failed; Marlin keeps running");
                self.handoverQuiesce();
            },
            .handover_snapshot => {
                if (self.outgoing == null) return;
                self.startSuccessor() catch |err| {
                    std.log.err("handover: could not start the successor: {t}", .{err});
                    self.abortHandover("could not start the new Marlin; Marlin keeps running");
                };
            },
            .handover_report => |r| {
                defer self.gpa.free(r.text);
                const out = self.outgoing orelse return;
                switch (r.kind) {
                    .ready => if (out.phase == .starting) self.moveClients(),
                    .arrived => if (out.pending.arrive(r.text) and out.phase == .moving and out.pending.empty()) self.finishHandover(),
                    .failed => if (out.phase == .starting) {
                        std.log.err("handover: the successor failed: {s}", .{r.text});
                        const msg = std.fmt.allocPrint(self.gpa, "the new Marlin did not start ({s}); Marlin keeps running", .{r.text}) catch null;
                        defer if (msg) |m| self.gpa.free(m);
                        self.abortHandover(msg orelse "the new Marlin did not start; Marlin keeps running");
                    },
                }
            },
            .handover_closed => {
                const out = self.outgoing orelse return;
                switch (out.phase) {
                    .starting => self.abortHandover("the new Marlin exited while starting; Marlin keeps running"),
                    .moving => {
                        std.log.err("handover: the successor exited after taking over", .{});
                        self.finishHandover();
                    },
                    else => {},
                }
            },
            .handover_deadline => {
                const out = self.outgoing orelse return;
                if (out.phase != .moving) return;
                std.log.warn("handover: {d} client(s) did not arrive within {d} ms; exiting anyway", .{ out.pending.tokens.items.len, self.cfg.reboot_handover_wait_ms });
                self.finishHandover();
            },
            .handover_command => |command| switch (command) {
                .web_released => self.startDeferredWeb(),
                .done => {
                    self.startDeferredWeb();
                    self.endPredecessor();
                },
            },
            else => unreachable,
        }
    }

    // Incoming side.

    /// A client presented its token: tell the predecessor.
    fn reportArrival(self: *Daemon, token: []const u8) void {
        if (self.predecessor_fd < 0) return;
        handover.send(self.gpa, self.predecessor_fd, handover.Report{ .arrived = .{ .token = token } }) catch {};
    }

    fn startDeferredWeb(self: *Daemon) void {
        if (!self.web_deferred) return;
        self.web_deferred = false;
        if (self.web_service) |service| service.start() catch |err| std.log.warn("cannot start companion: {t}", .{err});
    }

    fn endPredecessor(self: *Daemon) void {
        if (self.predecessor_fd < 0) return;
        _ = std.c.shutdown(self.predecessor_fd, std.c.SHUT.RDWR);
        if (self.predecessor_reader) |thread| thread.join();
        self.predecessor_reader = null;
        _ = std.c.close(self.predecessor_fd);
        self.predecessor_fd = -1;
    }

    /// Control reader (incoming side): the predecessor's commands. EOF means
    /// it is gone, which is as good as done.
    fn readPredecessor(self: *Daemon, start: handover.LineReader) void {
        var reader = start;
        defer reader.deinit(self.gpa);
        while (true) {
            const line = (reader.next(self.gpa, 64 * 1024) catch null) orelse break;
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const command = handover.parseCommand(arena_state.allocator(), line) catch continue;
            switch (command) {
                .web_released => self.events.push(self.io, .{ .handover_command = .web_released }) catch return,
                .done => break,
            }
        }
        self.events.push(self.io, .{ .handover_command = .done }) catch {};
    }

    /// Take over the predecessor's running shells: a mirror restored from
    /// its snapshot, reading the inherited PTY.
    fn adoptShells(self: *Daemon, shells: []const handover.ShellState, next_shell_id: u64) void {
        self.next_shell_id = @max(self.next_shell_id, next_shell_id);
        for (shells) |state| {
            self.adoptShell(state) catch |err| {
                std.log.err("handover: could not adopt shell {d}: {t}", .{ state.id, err });
                _ = std.c.kill(-state.pid, .HUP);
                _ = std.c.close(state.master_fd);
            };
        }
    }

    fn adoptShell(self: *Daemon, state: handover.ShellState) !void {
        const geometry: shell_host.Geometry = .{ .cols = state.cols, .rows = state.rows, .cell_width = state.cell_width, .cell_height = state.cell_height };
        const decoder = std.base64.standard.Decoder;
        const snapshot = try self.gpa.alloc(u8, try decoder.calcSizeForSlice(state.snapshot_base64));
        defer self.gpa.free(snapshot);
        try decoder.decode(snapshot, state.snapshot_base64);
        const host = try shell_host.Host.fromSnapshot(self.gpa, self.io, state.id, state.sid, state.cwd, state.created_at_ms, geometry, snapshot);
        errdefer host.destroy();
        try host.restore(state.ran, state.commands);
        host.pty = try shell_pty.Shell.adopt(self.gpa, self.io, state.id, state.master_fd, state.pid, .{ .ctx = self, .output = onShellOutput, .exited = onShellExited, .settled = onShellSettled });
        try self.shells.put(self.gpa, state.id, host);
        std.log.info("handover: adopted shell {d} (pid {d})", .{ state.id, state.pid });
    }

    fn maybeFinishReboot(self: *Daemon) void {
        if (self.outgoing) |out| {
            if (out.phase == .quiescing and !self.anySessionActive()) self.handoverQuiesced();
            return;
        }
        const requester = self.pending_reboot orelse return;
        var sit = self.sessions.valueIterator();
        while (sit.next()) |sp| {
            const state = sp.*.state;
            if (state == .running or state == .awaiting_approval) return; // not yet
        }
        self.pending_reboot = null;
        // Freeze the producer boundary FIRST, exactly like Event.shutdown and
        // protocol .shutdown: cleanup drains the queue and joins threads, and
        // a payload pushed after that drain into a still-open queue is never
        // freed. Every exit path must close before flipping `running`.
        self.events.close(self.io);
        // Wake OUR still-linked listener. The replacement gate (socket path
        // plus instance lock) stays owned until cleanup has joined all turn
        // threads and released shared resources. Releasing it here allowed a
        // reconnecting TUI to start a new daemon while this process remained
        // stuck in cleanup, producing two marlind processes.
        self.running.store(false, .release);
        self.nudgeAcceptLoop();
        self.rebooting = true;
        if (self.lookupClient(requester)) |client| {
            if (self.sendToTracked(client, .{ .ok = .{} })) |ack_seq| {
                if (!self.waitForClientFlush(client, ack_seq, 2_000))
                    std.log.warn("reboot ACK did not flush to client {d}", .{requester});
            }
        }
    }

    fn notifyShutdownClients(self: *Daemon) void {
        self.forEachClient(self, struct {
            fn notify(daemon: *Daemon, client: *Client) void {
                if (!client.said_hello or !client.lifecycle_events) return;
                if (daemon.sendToTracked(client, .{ .daemon_stopping = .{} })) |seq| {
                    if (!daemon.waitForClientFlush(client, seq, 2_000))
                        std.log.warn("shutdown notice did not flush to client {d}", .{client.id});
                }
            }
        }.notify);
    }

    fn waitForClientFlush(self: *Daemon, client: *Client, target_seq: u64, timeout_ms: u32) bool {
        var elapsed_ms: u32 = 0;
        while (elapsed_ms < timeout_ms) : (elapsed_ms += 5) {
            if (client.flushed_outbox_seq.load(.acquire) >= target_seq) return true;
            self.io.sleep(.fromMilliseconds(5), .awake) catch return false;
        }
        return client.flushed_outbox_seq.load(.acquire) >= target_seq;
    }

    fn hasPendingApproval(self: *Daemon) bool {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const session = sp.*;
            if (session.state == .awaiting_approval or session.gate.isPending(self.io) != null) return true;
        }
        return false;
    }

    fn anySessionBusy(self: *Daemon) bool {
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            if (sp.*.state == .running or sp.*.state == .awaiting_approval) return true;
        }
        return false;
    }

    /// Build a complete replacement before changing either live field. A bad
    /// config, duplicate tool, or allocation failure therefore leaves every
    /// active extension and its owned config storage untouched.
    fn reloadExtensions(self: *Daemon) !void {
        var loaded = try config.load(self.gpa, self.io, self.environ);
        var loaded_transferred = false;
        defer if (!loaded_transferred) loaded.deinit();
        const replacement = try extensions.Runtime.init(self.gpa, self.io, loaded.value, self.environ);

        const previous = self.extensions;
        var previous_config = self.extension_config;
        self.extensions = replacement;
        self.extension_config = loaded;
        self.cfg = loaded.value;
        loaded_transferred = true;
        // The old servers stop reporting before they go; the new ones were
        // just listed.
        previous.watchMcp(null);
        previous.deinit();
        for (self.mcp_stale.items) |name| self.gpa.free(name);
        self.mcp_stale.clearRetainingCapacity();
        replacement.watchMcp(self.mcpHook());
        if (previous_config) |*old| old.deinit();
        self.refreshSkillCatalogs();
    }

    fn refreshSkillCatalogs(self: *Daemon) void {
        var it = self.sessions.keyIterator();
        while (it.next()) |sid| self.publishSkillCatalog(sid.*, null);
    }

    fn publishSkillCatalog(self: *Daemon, sid: u64, target: ?*Client) void {
        if (target == null) {
            self.clients_mutex.lockUncancelable(self.io);
            var it = self.clients.valueIterator();
            var interested = false;
            while (it.next()) |client| {
                if (client.*.skill_catalog and client.*.subscribed(sid)) {
                    interested = true;
                    break;
                }
            }
            self.clients_mutex.unlock(self.io);
            if (!interested) return;
        }
        self.sendSkillCatalog(sid, target) catch |err| std.log.warn("cannot refresh skill completions for {d}: {t}", .{ sid, err });
    }

    fn sendSkillCatalog(self: *Daemon, sid: u64, target: ?*Client) !void {
        const session = (try self.getOrLoadSession(sid)) orelse return;
        var index = try self.extensions.skill_index.forProject(self.io, session.cwd);
        defer index.deinit();
        const items = try self.gpa.alloc(proto.SkillInfo, index.items.items.len);
        defer self.gpa.free(items);
        for (index.items.items, items) |skill, *item| item.* = .{ .name = skill.name, .description = skill.description };
        const msg: proto.DaemonMsg = .{ .session_skills = .{ .sid = sid, .cwd = session.cwd, .skills = items } };
        if (target) |client| {
            self.sendTo(client, msg);
        } else {
            const Ctx = struct { daemon: *Daemon, sid: u64, msg: proto.DaemonMsg };
            self.forEachClient(Ctx{ .daemon = self, .sid = sid, .msg = msg }, struct {
                fn send(ctx: Ctx, client: *Client) void {
                    if (client.said_hello and client.skill_catalog and client.subscribed(ctx.sid)) ctx.daemon.sendTo(client, ctx.msg);
                }
            }.send);
        }
    }

    fn sendSetupStatus(self: *Daemon, client: *Client, probe_guests: bool) void {
        self.sendTo(client, .{ .setup_status_result = .{
            .completed = self.cfg.setup_completed,
            .default_model = self.cfg.model_default,
            .default_effort = self.cfg.effort_default,
            .codex_available = self.codexAvailable(),
            .codex_authenticated = probe_guests and self.codexAuthenticated(),
            .claude_code_available = self.claudeCodeAvailable(),
            .claude_code_authenticated = probe_guests and self.claudeCodeAuthenticated(),
            .agy_available = self.agyAvailable(),
            .openrouter_ready = envReady(self.environ, "OPENROUTER_API_KEY"),
            .vercel_ready = envReady(self.environ, "AI_GATEWAY_API_KEY"),
            .anthropic_ready = envReady(self.environ, "ANTHROPIC_API_KEY"),
            .litellm_ready = envReady(self.environ, "LITELLM_API_KEY") or configuredProvider(self.cfg, "litellm"),
            .local_ready = envReady(self.environ, "MARLIN_LOCAL_BASE_URL") or configuredProvider(self.cfg, "local"),
        } });
    }

    fn refreshSecrets(self: *Daemon) void {
        const replacement = permissions.collectSecrets(self.gpa, self.environ) catch return;
        if (self.secrets.len > 0) self.gpa.free(self.secrets);
        self.secrets = replacement;
    }

    fn codexAuthenticated(self: *Daemon) bool {
        if (!self.codexAvailable()) return false;
        var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch return false;
        defer child_environ.deinit();
        const result = process_io.run(self.gpa, self.io, .{
            .argv = &.{ codex.binaryPath(self.environ), "login", "status" },
            .environ_map = &child_environ,
            .stdout_limit = 16 * 1024,
            .stderr_limit = 16 * 1024,
            .timeout_ms = 3_000,
        }) catch return false;
        defer result.deinit(self.gpa);
        return !result.timed_out and result.term == .exited and result.term.exited == 0 and
            containsIgnoreCase(result.stdout, "chatgpt");
    }

    fn claudeCodeAuthenticated(self: *Daemon) bool {
        if (!self.claudeCodeAvailable()) return false;
        var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch return false;
        defer child_environ.deinit();
        const result = process_io.run(self.gpa, self.io, .{
            .argv = &.{ claude_code.binaryPath(self.environ), "auth", "status" },
            .environ_map = &child_environ,
            .stdout_limit = 32 * 1024,
            .stderr_limit = 16 * 1024,
            .timeout_ms = 3_000,
        }) catch return false;
        defer result.deinit(self.gpa);
        return !result.timed_out and result.term == .exited and result.term.exited == 0 and
            std.mem.indexOf(u8, result.stdout, "\"loggedIn\": true") != null;
    }

    fn sendOtelStatus(self: *Daemon, client: *Client) void {
        self.sendTo(client, .{ .otel_status_result = .{
            .enabled = self.otel_exporter != null,
            .content = if (self.otel_exporter) |exporter| exporter.capturesContent() else false,
        } });
    }

    /// Store (or, for an empty value, delete) one credentials-file entry.
    /// Best-effort: the live change already happened, so a persistence
    /// failure only costs durability, and says so in the log.
    fn persistCredential(self: *Daemon, key: []const u8, value: []const u8) void {
        const result = if (value.len == 0)
            credentials.remove(self.gpa, self.io, self.environ, key)
        else
            credentials.store(self.gpa, self.io, self.environ, key, value);
        result catch |err| std.log.warn("could not persist {s}: {t}", .{ key, err });
    }

    /// Refresh the in-memory /otel mirror (what /otel on resumes from).
    fn saveOtelConfig(self: *Daemon, endpoint: []const u8, traces_endpoint: []const u8, headers: []const u8) void {
        const saved = &self.otel_saved;
        const fields = [_]struct { dst: *[]u8, src: []const u8 }{
            .{ .dst = &saved.endpoint, .src = endpoint },
            .{ .dst = &saved.traces_endpoint, .src = traces_endpoint },
            .{ .dst = &saved.headers, .src = headers },
        };
        for (fields) |field| {
            const copy = self.gpa.dupe(u8, field.src) catch return;
            if (field.dst.len > 0) {
                @memset(field.dst.*, 0);
                self.gpa.free(field.dst.*);
            }
            field.dst.* = copy;
        }
    }

    fn sendUiConfig(self: *Daemon, client: *Client) void {
        self.sendTo(client, .{ .ui_config_result = .{
            .tab_bar = self.cfg.ui_tab_bar,
            .bell = self.cfg.ui_bell,
            .stream_pacing = self.cfg.ui_stream_pacing,
            .brief_replies = self.cfg.ui_brief_agent_replies,
            .screensaver_after_ms = self.cfg.ui_screensaver_after_ms,
            .screensaver_effect = self.cfg.ui_screensaver_effect,
        } });
    }

    fn sendMcpStatus(self: *Daemon, client: *Client) void {
        const statuses = self.extensions.mcpStatuses(self.gpa) catch {
            self.sendTo(client, .{ .err = .{ .code = "oom", .msg = "could not list MCP servers" } });
            return;
        };
        defer self.gpa.free(statuses);
        const wire = self.gpa.alloc(proto.McpServerInfo, statuses.len) catch {
            self.sendTo(client, .{ .err = .{ .code = "oom", .msg = "could not list MCP servers" } });
            return;
        };
        defer self.gpa.free(wire);
        for (statuses, wire) |status, *info| info.* = .{
            .name = status.name,
            .ready = status.ready,
            .tool_count = @intCast(status.tool_count),
            .error_message = status.error_message,
        };
        self.sendTo(client, .{ .mcp_list_result = .{ .servers = wire } });
    }

    fn refusePendingRebootForCheckpoint(self: *Daemon) void {
        if (self.outgoing != null) return self.abortHandover("could not save a paused session; Marlin keeps running");
        const requester = self.pending_reboot orelse return;
        self.pending_reboot = null;
        self.reboot_suspend = false;
        self.store.disarmRestartPauses() catch {};
        if (self.lookupClient(requester)) |client| self.sendTo(client, .{ .err = .{ .code = "checkpoint_failed", .msg = "reboot cancelled: could not persist paused session; retry /resume or reboot after fixing storage" } });
    }

    fn refusePendingRebootForApproval(self: *Daemon) void {
        if (self.reboot_suspend) return;
        const requester = self.pending_reboot orelse return;
        self.pending_reboot = null;
        if (self.lookupClient(requester)) |client| {
            self.sendTo(client, .{ .err = .{
                .code = "approval_pending",
                .msg = "reboot stopped because a running turn now needs approval; answer it, interrupt it, or retry with --force",
            } });
        }
    }

    fn nudgeAcceptLoop(self: *Daemon) void {
        const wake = self.accept_wake_write.load(.acquire);
        if (wake >= 0) {
            _ = std.c.write(wake, "x", 1);
            return;
        }
        const sock_path = proto.socketPath(self.gpa, self.environ) catch return;
        defer self.gpa.free(sock_path);
        const ua = Io.net.UnixAddress.init(sock_path) catch return;
        const s = ua.connect(self.io) catch return;
        s.close(self.io);
    }

    fn removeSocketFile(self: *Daemon) void {
        const sock_path = proto.socketPath(self.gpa, self.environ) catch return;
        defer self.gpa.free(sock_path);
        Io.Dir.cwd().deleteFile(self.io, sock_path) catch {};
    }

    fn shutdownCleanup(self: *Daemon) void {
        if (self.outgoing) |out| {
            self.outgoing = null;
            self.endOutgoing(out);
        }
        self.endPredecessor();
        var shells = self.shells.valueIterator();
        while (shells.next()) |shell| {
            // Their last state, for the next start to report; after a
            // handover the successor has them and the store.
            if (!self.handed_over) self.saveShellState(shell.*);
            shell.*.destroy();
        }
        self.shells.deinit(self.gpa);
        self.shells = .empty;
        // Nobody is left to answer: parked native turns and bridge tasks get told.
        while (self.agent_waits.pop()) |w| self.finishAgentTool(w.reply, "error: Marlin is shutting down", .err);
        self.agent_waits.deinit(self.gpa);
        {
            var bit = self.sessions.valueIterator();
            while (bit.next()) |sp| {
                if (sp.*.task_waiter) |w| if (w == .bridge) {
                    sp.*.task_waiter = null;
                };
            }
            while (self.bridge_tasks.pop()) |batch| {
                self.finishAgentTool(batch.reply, "error: child interrupted by daemon shutdown", .interrupted);
                batch.deinit(self.gpa);
            }
            self.bridge_tasks.deinit(self.gpa);
        }
        for (self.mcp_stale.items) |name| self.gpa.free(name);
        self.mcp_stale.deinit(self.gpa);
        if (self.web_service) |service| service.stop();
        if (self.advertiser) |a| a.stop();
        self.sleep_assertion.sync(false);
        self.clients_mutex.lockUncancelable(self.io);
        self.accepting_clients = false;
        self.clients_mutex.unlock(self.io);

        // Join background workers before draining their completion events
        // and releasing the shared HTTP pool and configuration.
        self.catalog_cancel.store(true, .release);
        if (self.catalog_thread) |thread| thread.join();
        self.catalog_thread = null;
        if (self.cost_thread) |thread| thread.join();
        self.cost_thread = null;
        self.catalog_fetching = false;
        self.plugin_cancel.store(true, .release);
        if (self.plugin_thread) |thread| thread.join();
        self.plugin_thread = null;
        for (self.mcp_logins.items) |job| {
            job.cancel();
            if (job.thread) |thread| thread.join();
            job.thread = null;
        }
        self.git_cancel.store(true, .release);
        if (self.git_thread) |thread| thread.join();
        self.git_thread = null;
        for (self.git_cache.items) |cached| self.gpa.free(cached.cwd);
        self.git_cache.deinit(self.gpa);
        self.recap_cancel.store(true, .release);
        if (self.recap_thread) |thread| thread.join();
        self.recap_thread = null;
        if (self.voice_setup_job) |job| job.progress.cancel.store(true, .release);
        if (self.voice_setup_thread) |thread| thread.join();
        self.voice_setup_thread = null;
        if (self.voice_setup_job) |job| self.gpa.destroy(job);
        self.voice_setup_job = null;
        if (self.voice_transcribe_thread) |thread| thread.join();
        self.voice_transcribe_thread = null;
        for (self.recap_cache.items) |cached| self.gpa.free(cached.text);
        self.recap_cache.deinit(self.gpa);
        if (self.otel_exporter) |exporter| {
            self.otel_exporter = null;
            exporter.deinit();
        }

        // The dispatcher stops at the shutdown marker, so producers that won
        // the queue lock immediately before close may still have payloads
        // behind it. Resolve child futures first and release every owned
        // payload; Mpsc only owns the value slots, not their allocations.
        while (self.events.tryPop(self.io)) |event| self.discardShutdownEvent(event);
        for (self.mcp_logins.items) |job| job.deinit();
        self.mcp_logins.deinit(self.gpa);

        for (self.catalog.items) |m| self.gpa.free(m.id);
        self.catalog.deinit(self.gpa);
        self.catalog_waiters.deinit(self.gpa);
        // Cancel running turns. Resolve child rendezvous before joining: the
        // dispatcher is no longer consuming turn_done events, so a parent
        // parked in task.wait must not depend on its child completion event.
        var cancel_it = self.sessions.valueIterator();
        while (cancel_it.next()) |sp| {
            const session = sp.*;
            cancelActiveSession(self, session);
            if (session.task_waiter) |waiter| {
                session.task_waiter = null;
                switch (waiter) {
                    .future => |future| {
                        _ = future.resolve(self.io, "error: child interrupted by daemon shutdown", false, .interrupted);
                    },
                    .bridge => {},
                }
            }
        }

        // Join and release sessions after every parked parent can make
        // progress independently of dispatcher event processing.
        var sit = self.sessions.valueIterator();
        while (sit.next()) |sp| self.destroySession(sp.*);
        self.sessions.deinit(self.gpa);
        // The saved /otel mirror may hold a bearer token; zero, then free.
        inline for (.{ &self.otel_saved.endpoint, &self.otel_saved.traces_endpoint, &self.otel_saved.headers }) |slice| {
            if (slice.*.len > 0) {
                @memset(slice.*, 0);
                self.gpa.free(slice.*);
                slice.* = &.{};
            }
        }
        self.http_pool.deinit();

        // A reboot client waits for ACK plus EOF. Open the replacement gate
        // only after worker teardown, but before closing client sockets, so
        // that EOF is a reliable signal that autostart may acquire the lock.
        if (self.rebooting) {
            self.removeSocketFile();
            self.socket_retired = true;
            self.releaseInstanceLock();
        }

        // Close all client outboxes; writer threads exit, readers hit EOF.
        self.clients_mutex.lockUncancelable(self.io);
        var cit = self.clients.valueIterator();
        while (cit.next()) |cp| {
            const client = cp.*;
            self.destroyClient(client);
        }
        self.clients.deinit(self.gpa);
        self.clients_mutex.unlock(self.io);

        // Remove the socket so the (blocked) accept loop errors out. After a
        // handover it is the successor's.
        if (!self.socket_retired and !self.handed_over) self.removeSocketFile();
        self.releaseInstanceLock();
    }

    fn releaseInstanceLock(self: *Daemon) void {
        if (self.instance_lock) |file| file.close(self.io);
        self.instance_lock = null;
    }

    fn discardShutdownEvent(self: *Daemon, event: Event) void {
        switch (event) {
            .client_msg => |value| self.gpa.free(value.msg_line),
            .client_gone, .turn_resumed, .turn_usage_credits, .turn_guest_pid, .turn_phase, .turn_detached, .shell_exited, .shell_settled, .queue_changed, .shutdown => {},
            .cost_report_done => |value| self.gpa.free(value.line),
            .handover_snapshot, .handover_closed, .handover_deadline, .handover_command => {},
            .handover_built => |value| if (value.msg) |msg| self.gpa.free(msg),
            .handover_report => |value| self.gpa.free(value.text),
            .shell_output => |value| self.gpa.free(value.bytes),
            .client_line => |value| self.gpa.free(value.line),
            .voice_done => |value| self.gpa.free(value.line),
            .mcp_tools_changed => |value| self.gpa.free(value.name),
            .turn_block => |value| self.gpa.free(value.line),
            .turn_delta => |value| {
                self.gpa.free(value.line);
                self.gpa.free(value.text);
            },
            .agent_tool => |value| {
                self.gpa.free(value.name);
                self.gpa.free(value.args_json);
                _ = value.future.resolve(self.io, "error: Marlin is shutting down", false, .err);
            },
            .turn_activity => |value| self.gpa.free(value.line),
            .turn_awaiting => |value| self.gpa.free(value.line),
            .catalog_ready => |value| {
                for (value.models) |model| self.gpa.free(model.id);
                self.gpa.free(value.models);
            },
            .recap_ready => |value| self.gpa.free(value.text),
            .plugin_ready => |job| job.deinit(),
            // Owned by mcp_logins, freed after the drain.
            .mcp_login_url, .mcp_login_done => {},
            .git_ready => |value| {
                self.gpa.free(value.cwd);
                self.gpa.destroy(value);
            },
            .turn_done => |value| {
                if (value.err_text) |text| self.gpa.free(text);
                if (value.final_text) |text| self.gpa.free(text);
            },
            .child_start => |value| {
                defer self.gpa.free(value.prompt);
                defer if (value.model) |model| self.gpa.free(model);
                _ = value.future.resolve(self.io, "error: child interrupted by daemon shutdown", false, .interrupted);
            },
        }
    }
};

const max_message_attachments: usize = 4;
/// Shell output kept in a session when its shell ends.
const shell_transcript_max_bytes: usize = 1024 * 1024;
/// A running shell's saved state is rewritten as it goes, so it keeps less.
const live_shell_max_bytes: usize = 256 * 1024;
const shell_command_max_bytes: usize = 200;
const max_attachment_bytes: usize = 10 * 1024 * 1024;
const max_message_attachment_bytes: usize = 20 * 1024 * 1024;

fn detectImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "\xff\xd8\xff")) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a")))
        return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP"))
        return "image/webp";
    return null;
}

fn dupeInput(gpa: std.mem.Allocator, input: block.Input) !block.Input {
    const text = try gpa.dupe(u8, input.text);
    errdefer gpa.free(text);
    const display = if (input.display_text) |value| try gpa.dupe(u8, value) else null;
    errdefer if (display) |value| gpa.free(value);
    const from = if (input.from) |value| try gpa.dupe(u8, value) else null;
    errdefer if (from) |value| gpa.free(value);
    return .{ .text = text, .display_text = display, .from = from, .attachments = try dupeMediaRefs(gpa, input.attachments) };
}

fn dupeMediaRefs(gpa: std.mem.Allocator, refs: []const block.MediaRef) ![]block.MediaRef {
    const out = try gpa.alloc(block.MediaRef, refs.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |ref| {
            gpa.free(ref.hash);
            gpa.free(ref.mime);
            gpa.free(ref.name);
        }
        gpa.free(out);
    }
    for (refs, 0..) |ref, i| {
        const hash = try gpa.dupe(u8, ref.hash);
        errdefer gpa.free(hash);
        const mime = try gpa.dupe(u8, ref.mime);
        errdefer gpa.free(mime);
        const name = try gpa.dupe(u8, ref.name);
        out[i] = .{ .hash = hash, .mime = mime, .name = name, .byte_len = ref.byte_len };
        initialized += 1;
    }
    return out;
}

fn freeMediaRefs(gpa: std.mem.Allocator, refs: []const block.MediaRef) void {
    for (refs) |ref| {
        gpa.free(ref.hash);
        gpa.free(ref.mime);
        gpa.free(ref.name);
    }
    if (refs.len > 0) gpa.free(refs);
}

fn attachmentErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.TooManyAttachments => "at most four images may be attached to one message",
        error.AttachmentTooLarge => "image exceeds the 10 MiB per-image or 20 MiB per-message limit",
        error.InvalidAttachmentEncoding => "image upload is not valid base64",
        error.EmptyAttachment => "image attachment is empty",
        error.UnsupportedAttachment => "supported image formats are PNG, JPEG, GIF, and WebP",
        error.AttachmentMimeMismatch => "image MIME metadata does not match its bytes",
        else => "could not store image attachment",
    };
}

fn acquireInstanceLock(io: Io, path: []const u8) !Io.File {
    return Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => error.DaemonAlreadyRunning,
        else => err,
    };
}

/// Decode OpenRouter's catalog without coupling the wire protocol to its
/// per-token string representation. Bad individual price fields degrade to
/// unknown; a malformed catalog envelope still fails the fetch as a whole.
fn parseCatalog(gpa: std.mem.Allocator, body: []const u8) ![]CatalogModel {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidCatalog;
    const data = parsed.value.object.get("data") orelse return error.InvalidCatalog;
    if (data != .array) return error.InvalidCatalog;

    var out: std.ArrayList(CatalogModel) = .empty;
    errdefer {
        for (out.items) |model| gpa.free(model.id);
        out.deinit(gpa);
    }
    for (data.array.items) |entry| {
        if (entry != .object) continue;
        const raw_id = entry.object.get("id") orelse continue;
        if (raw_id != .string or raw_id.string.len == 0) continue;
        const raw_pricing = entry.object.get("pricing");
        const full_id = try std.fmt.allocPrint(gpa, "openrouter/{s}", .{raw_id.string});
        errdefer gpa.free(full_id);
        try out.append(gpa, .{
            .id = full_id,
            .input_per_million = catalogRate(raw_pricing, "prompt"),
            .output_per_million = catalogRate(raw_pricing, "completion"),
            .tiered = catalogPricingIsTiered(raw_pricing),
        });
    }
    std.sort.insertion(CatalogModel, out.items, {}, struct {
        fn lessThan(_: void, a: CatalogModel, b: CatalogModel) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lessThan);
    return out.toOwnedSlice(gpa);
}

fn catalogPricingObject(value: ?std.json.Value) ?std.json.ObjectMap {
    const pricing = value orelse return null;
    return switch (pricing) {
        .object => |object| object,
        .array => |array| if (array.items.len > 0 and array.items[0] == .object)
            array.items[0].object
        else
            null,
        else => null,
    };
}

fn catalogPricingIsTiered(value: ?std.json.Value) bool {
    const pricing = value orelse return false;
    return pricing == .array and pricing.array.items.len > 1;
}

fn catalogRate(pricing: ?std.json.Value, field: []const u8) ?f64 {
    const object = catalogPricingObject(pricing) orelse return null;
    const raw = object.get(field) orelse return null;
    const per_token: f64 = switch (raw) {
        .string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .float => |value| value,
        .integer => |value| @floatFromInt(value),
        else => return null,
    };
    if (!std.math.isFinite(per_token) or per_token < 0) return null;
    const per_million = per_token * 1_000_000;
    return if (std.math.isFinite(per_million)) per_million else null;
}

/// Write end of the shutdown self-pipe, set before the TERM/INT handler is
/// installed. The handler only writes one byte (async-signal-safe); a watcher
/// thread turns that byte into the ordinary .shutdown dispatcher event, so a
/// signal shuts down through exactly the code path /quit and reboot use.
var shutdown_pipe_write = std.atomic.Value(i32).init(-1);

fn setCloseOnExec(fd: std.posix.fd_t) !void {
    while (true) switch (std.posix.errno(std.posix.system.fcntl(
        fd,
        std.posix.F.SETFD,
        @as(usize, std.posix.FD_CLOEXEC),
    ))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

fn onShutdownSignal(_: std.c.SIG) callconv(.c) void {
    const fd = shutdown_pipe_write.load(.acquire);
    if (fd >= 0) _ = std.c.write(fd, "T", 1);
}

fn installShutdownSignals(write_fd: std.posix.fd_t) void {
    if (std.posix.Sigaction == void) return;
    shutdown_pipe_write.store(@intCast(write_fd), .release);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

const ShutdownWatcher = struct {
    daemon: *Daemon,
    read_fd: std.posix.fd_t,

    fn run(w: ShutdownWatcher) void {
        var buf: [1]u8 = undefined;
        // Retry interrupted reads: a watcher that quits early leaves SIGTERM
        // with no effect at all.
        const n = while (true) {
            const rc = std.c.read(w.read_fd, &buf, 1);
            if (rc >= 0) break rc;
            if (std.c._errno().* != @backingInt(std.c.E.INTR)) return;
        };
        if (n == 0) return; // pipe closed: normal shutdown already underway
        std.log.info("marlind: shutdown signal received", .{});
        w.daemon.events.push(w.daemon.io, .shutdown) catch {};
        // The dispatcher nudges the accept loop after it flips running=false;
        // nudging from here races the flag and can be eaten as a client.
    }
};

fn ignoreSighup() void {
    if (std.posix.Sigaction == void) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &act, null);
}

fn posixChmod600(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = std.c.chmod(buf[0..path.len :0], 0o600);
}

/// `<dir of the store>/g`: kept guest turns' journals (guest/keeper.zig).
/// Short, since each holds a Unix socket path. Null leaves guests unkept.
fn keeperRoot(gpa: std.mem.Allocator, db_path: []const u8) ?[]u8 {
    const dir = std.fs.path.dirname(db_path) orelse return null;
    return std.fs.path.join(gpa, &.{ dir, "g" }) catch null;
}

fn cancelActiveSession(self: *Daemon, session: *Session) void {
    if (session.state != .running and session.state != .awaiting_approval) return;
    session.cancel.store(true, .release);
    session.gate.denyPending(self.io);
    session.question_gate.dismissPending(self.io);
    if (session.cc_pending) |pending|
        self.resolveCcPending(session, pending.approval_id, .denied);
    if (session.cc_question_pending) |pending|
        self.resolveCcQuestion(session, pending.approval_id, null);
}

fn agentStateLabel(state: proto.SessionState) []const u8 {
    return switch (state) {
        .idle, .done => "idle",
        .running => "running",
        .awaiting_approval => "waiting on the user",
        .err => "stopped with an error",
    };
}

fn taskError(gpa: std.mem.Allocator, message: []const u8) tools_registry.ExecOut {
    return tools_registry.ExecOut.allocPrintOrStatic(gpa, .err, "error: task failed (out of memory)", "error: {s}", .{message});
}

fn taskTitle(prompt: []const u8) []const u8 {
    const first_line = if (std.mem.indexOfScalar(u8, prompt, '\n')) |i| prompt[0..i] else prompt;
    const trimmed = std.mem.trim(u8, first_line, " \t\r");
    var end = @min(trimmed.len, 72);
    // Avoid cutting a valid UTF-8 title in the middle of a continuation run.
    while (end > 0 and end < trimmed.len and (trimmed[end] & 0xc0) == 0x80) end -= 1;
    return trimmed[0..end];
}

fn isGenericFollowUp(title: []const u8) bool {
    var normalized_buf: [72]u8 = undefined;
    var normalized_len: usize = 0;
    var pending_space = false;
    for (title) |byte| {
        if (!std.ascii.isAscii(byte)) return false;
        if (std.ascii.isAlphanumeric(byte)) {
            if (pending_space and normalized_len > 0) {
                normalized_buf[normalized_len] = ' ';
                normalized_len += 1;
            }
            normalized_buf[normalized_len] = std.ascii.toLower(byte);
            normalized_len += 1;
            pending_space = false;
        } else {
            pending_space = true;
        }
    }
    const normalized = normalized_buf[0..normalized_len];
    const generic = [_][]const u8{
        "yes",               "yep",                  "yeah",
        "ok",                "okay",                 "sure",
        "great",             "thanks",               "thank you",
        "sounds good",       "looks good",           "do it",
        "yes do it",         "yep do it",            "yeah do it",
        "ok do it",          "okay do it",           "please do it",
        "go ahead",          "make it so",           "continue",
        "continue please",   "please continue",      "try again",
        "retry",             "fix that",             "run tests",
        "run the tests",     "commit it",            "commit this",
        "commit that",       "commit these changes", "commit the changes",
        "please commit it",  "ok commit it",         "okay commit it",
        "can you commit it", "commit it please",
    };
    for (generic) |candidate| {
        if (std.mem.eql(u8, normalized, candidate)) return true;
    }
    return false;
}

fn resolveSessionCwd(
    gpa: std.mem.Allocator,
    io: Io,
    current_cwd: []const u8,
    requested: []const u8,
    home: ?[]const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, requested, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidPath;
    const resolved = if (std.mem.eql(u8, trimmed, "~"))
        try std.fs.path.resolve(gpa, &.{home orelse return error.NoHome})
    else if (std.mem.startsWith(u8, trimmed, "~/"))
        try std.fs.path.resolve(gpa, &.{ home orelse return error.NoHome, trimmed[2..] })
    else if (std.fs.path.isAbsolute(trimmed))
        try std.fs.path.resolve(gpa, &.{trimmed})
    else
        try std.fs.path.resolve(gpa, &.{ current_cwd, trimmed });
    defer gpa.free(resolved);
    const real = try Io.Dir.realPathFileAbsoluteAlloc(io, resolved, gpa);
    errdefer gpa.free(real);
    const dir = try Io.Dir.openDirAbsolute(io, real, .{});
    dir.close(io);
    const owned = try gpa.dupe(u8, real);
    gpa.free(real);
    return owned;
}

pub const TitleState = enum { none, auto, user };

/// /group: tabs of one group side by side. Groups come in the order of
/// their first tab; tabs keep their order within a group.
pub fn groupedTabOrder(arena: std.mem.Allocator, sids: []const u64, keys: []const []const u8) ![]u64 {
    const order = try arena.alloc(u64, sids.len);
    const placed = try arena.alloc(bool, sids.len);
    @memset(placed, false);
    var next: usize = 0;
    for (keys, 0..) |key, first| {
        if (placed[first]) continue;
        for (keys[first..], first..) |other, i| {
            if (placed[i] or !std.mem.eql(u8, key, other)) continue;
            placed[i] = true;
            order[next] = sids[i];
            next += 1;
        }
    }
    return order;
}

pub fn turnTitle(kind: proto.SessionKind, state: TitleState, prompt: []const u8) ?[]const u8 {
    if (kind != .root or state == .user) return null;
    const title = taskTitle(prompt);
    if (title.len == 0 or (state == .auto and isGenericFollowUp(title))) return null;
    return title;
}

test "session cwd resolves relative paths and requires an existing directory" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-session-cwd");
    defer temp.deinit();
    const child = try std.fs.path.join(gpa, &.{ temp.path, "child" });
    defer gpa.free(child);
    try Io.Dir.cwd().createDirPath(io, child);

    const resolved = try resolveSessionCwd(gpa, io, temp.path, "child/../child", null);
    defer gpa.free(resolved);
    const expected = try Io.Dir.realPathFileAbsoluteAlloc(io, child, gpa);
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, resolved);

    const home = try resolveSessionCwd(gpa, io, child, "~", temp.path);
    defer gpa.free(home);
    const expected_home = try Io.Dir.realPathFileAbsoluteAlloc(io, temp.path, gpa);
    defer gpa.free(expected_home);
    try std.testing.expectEqualStrings(expected_home, home);

    const home_child = try resolveSessionCwd(gpa, io, temp.path, "~/child", temp.path);
    defer gpa.free(home_child);
    try std.testing.expectEqualStrings(expected, home_child);

    try std.testing.expectError(error.NoHome, resolveSessionCwd(gpa, io, temp.path, "~", null));
    try std.testing.expectError(error.FileNotFound, resolveSessionCwd(gpa, io, temp.path, "missing", null));
    try std.testing.expectError(error.InvalidPath, resolveSessionCwd(gpa, io, temp.path, "  \t", null));
}

test "root turns derive titles from substantive prompts" {
    try std.testing.expectEqualStrings("integrating tetris client", turnTitle(.root, .auto, "  integrating tetris client  \nextra context").?);
    try std.testing.expectEqualStrings("fix CI", turnTitle(.root, .auto, "fix CI").?);
    try std.testing.expectEqualStrings("commit it", turnTitle(.root, .none, "commit it").?);
    try std.testing.expect(turnTitle(.root, .auto, "  \nignored") == null);
    try std.testing.expect(turnTitle(.task_child, .auto, "child prompt") == null);
    try std.testing.expect(turnTitle(.review_child, .auto, "review prompt") == null);
}

test "generic follow-ups preserve an existing root title" {
    const prompts = [_][]const u8{
        "commit it",
        "OK, commit it!",
        "continue please",
        "yeah",
        "do it",
        "fix that",
        "run the tests",
        "try again",
    };
    for (prompts) |prompt| try std.testing.expect(turnTitle(.root, .auto, prompt) == null);
}

test "only successful child turns auto-archive" {
    try std.testing.expect(shouldAutoArchiveChild(.task_child, false, null));
    try std.testing.expect(shouldAutoArchiveChild(.review_child, false, null));
    try std.testing.expect(!shouldAutoArchiveChild(.root, false, null));
    try std.testing.expect(!shouldAutoArchiveChild(.task_child, true, null));
    try std.testing.expect(!shouldAutoArchiveChild(.task_child, false, "provider failed"));
}

test "only healthy root round checkpoints auto-continue" {
    try std.testing.expect(shouldAutoContinueRoundBudget(.root, true, false, null, false));
    try std.testing.expect(!shouldAutoContinueRoundBudget(.task_child, true, false, null, false));
    try std.testing.expect(!shouldAutoContinueRoundBudget(.root, false, false, null, false));
    try std.testing.expect(!shouldAutoContinueRoundBudget(.root, true, true, null, false));
    try std.testing.expect(!shouldAutoContinueRoundBudget(.root, true, false, "failed", false));
    try std.testing.expect(!shouldAutoContinueRoundBudget(.root, true, false, null, true));
}

fn elapsedSince(started_at_ms: i64, now_ms: i64) u64 {
    return if (started_at_ms > 0 and now_ms > started_at_ms)
        @intCast(now_ms - started_at_ms)
    else
        0;
}

fn encodeTurnPhaseStatus(
    gpa: std.mem.Allocator,
    sid: u64,
    phase: proto.TurnPhase,
    turn_ms: u64,
    phase_ms: u64,
    usage_credits: bool,
) ![]u8 {
    return proto.encode(gpa, proto.DaemonMsg{ .status = .{
        .sid = sid,
        .state = .running,
        .phase = phase,
        .turn_ms = turn_ms,
        .phase_ms = phase_ms,
        .usage_credits = usage_credits,
    } });
}

test "turn phase status carries running phase metadata" {
    const gpa = std.testing.allocator;
    const line = try encodeTurnPhaseStatus(gpa, 42, .tool, 12_000, 3_000, true);
    defer gpa.free(line);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const msg = try proto.decode(proto.DaemonMsg, arena_state.allocator(), line);
    try std.testing.expectEqual(@as(u64, 42), msg.status.sid);
    try std.testing.expectEqual(proto.SessionState.running, msg.status.state);
    try std.testing.expectEqual(proto.TurnPhase.tool, msg.status.phase.?);
    try std.testing.expectEqual(@as(u64, 12_000), msg.status.turn_ms.?);
    try std.testing.expectEqual(@as(u64, 3_000), msg.status.phase_ms.?);
    try std.testing.expect(msg.status.usage_credits.?);
}

fn nowMs(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

const StopClientIoTestJob = struct {
    daemon: *Daemon,
    client: *Client,
    done: std.atomic.Value(bool) = .init(false),

    fn run(job: *StopClientIoTestJob) void {
        job.daemon.stopClientIo(job.client);
        job.done.store(true, .release);
    }
};

fn waitTestFlag(io: Io, flag: *const std.atomic.Value(bool), timeout_ms: u32) bool {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 10) {
        if (flag.load(.acquire)) return true;
        io.sleep(.fromMilliseconds(10), .awake) catch return false;
    }
    return flag.load(.acquire);
}

test "instance lock rejects a second daemon and recovers on close" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-instance-lock");
    defer temp.deinit();
    const path = try std.fs.path.join(gpa, &.{ temp.path, "daemon.lock" });
    defer gpa.free(path);

    var first = try acquireInstanceLock(io, path);
    try std.testing.expectError(error.DaemonAlreadyRunning, acquireInstanceLock(io, path));
    first.close(io);
    var replacement = try acquireInstanceLock(io, path);
    replacement.close(io);
}

test "client teardown interrupts a writer blocked on a non-reading peer" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var peer = try server.socket.address.connect(io, .{ .mode = .stream });
    defer peer.close(io);
    var client_stream = try server.accept(io);
    defer client_stream.close(io);

    var daemon: Daemon = undefined;
    daemon.outgoing = null;
    daemon.predecessor_fd = -1;
    daemon.predecessor_reader = null;
    daemon.handed_over = false;
    daemon.web_deferred = false;
    daemon.gpa = gpa;
    daemon.io = io;
    var client = Client{
        .id = 1,
        .stream = client_stream,
        .outbox = queue.Mpsc(OutboundLine).init(gpa),
    };
    defer client.outbox.deinit();
    client.writer_thread = try std.Thread.spawn(.{}, Daemon.clientWriter, .{ &daemon, &client });

    const line = try gpa.alloc(u8, 8 * 1024 * 1024);
    @memset(line, 'x');
    const queued_seq = daemon.enqueueLine(&client, line).?;
    var spin: u32 = 0;
    while (client.queued_outbox_bytes.load(.acquire) != 0 and spin < 100) : (spin += 1)
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 0), client.queued_outbox_bytes.load(.acquire));
    // Dequeue/write-start is not delivery: the writer is blocked in write(2)
    // and must not publish this sequence as flushed.
    try std.testing.expect(client.flushed_outbox_seq.load(.acquire) < queued_seq);

    var stop = StopClientIoTestJob{ .daemon = &daemon, .client = &client };
    const stop_thread = try std.Thread.spawn(.{}, StopClientIoTestJob.run, .{&stop});
    if (!waitTestFlag(io, &stop.done, 2_000)) {
        // Test cleanup must remain finite even if the regression returns.
        peer.shutdown(io, .both) catch {};
        stop_thread.join();
        return error.ClientWriterTeardownHung;
    }
    stop_thread.join();
}

test "slow-client outbox is bounded" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var peer = try server.socket.address.connect(io, .{ .mode = .stream });
    defer peer.close(io);
    var client_stream = try server.accept(io);
    defer client_stream.close(io);

    var daemon: Daemon = undefined;
    daemon.outgoing = null;
    daemon.predecessor_fd = -1;
    daemon.predecessor_reader = null;
    daemon.handed_over = false;
    daemon.web_deferred = false;
    daemon.gpa = gpa;
    daemon.io = io;
    var client = Client{
        .id = 9,
        .stream = client_stream,
        .outbox = queue.Mpsc(OutboundLine).init(gpa),
        .queued_outbox_bytes = .init(max_client_outbox_bytes),
    };
    defer client.outbox.deinit();
    const rejected = try gpa.dupe(u8, "x");
    _ = daemon.enqueueLine(&client, rejected);
    try std.testing.expect(client.outbox.closed);
    try std.testing.expectEqual(max_client_outbox_bytes, client.queued_outbox_bytes.load(.acquire));
}

test "OpenRouter catalog normalizes pricing and tolerates bad entries" {
    const gpa = std.testing.allocator;
    const models = try parseCatalog(gpa,
        \\{"data":[
        \\  {"id":"paid","pricing":{"prompt":"0.000003","completion":"0.000015"}},
        \\  {"id":"free","pricing":{"prompt":"0","completion":0}},
        \\  {"id":"tiered","pricing":[{"prompt":"0.000002","completion":"0.000012"},{"prompt":"0.000004","completion":"0.000018","min_context":200000}]},
        \\  {"id":"numeric","pricing":{"prompt":0.000001,"completion":0.0000025}},
        \\  {"id":"broken","pricing":{"prompt":"not-a-number","completion":-1}},
        \\  {"id":""}, 7, {"name":"missing id"}
        \\]}
    );
    defer {
        for (models) |model| gpa.free(model.id);
        gpa.free(models);
    }

    try std.testing.expectEqual(@as(usize, 5), models.len);
    try std.testing.expectEqualStrings("openrouter/broken", models[0].id);
    try std.testing.expectEqual(@as(?f64, null), models[0].input_per_million);
    try std.testing.expectEqual(@as(?f64, null), models[0].output_per_million);
    try std.testing.expectEqualStrings("openrouter/free", models[1].id);
    try std.testing.expectEqual(@as(?f64, 0), models[1].input_per_million);
    try std.testing.expectEqual(@as(?f64, 0), models[1].output_per_million);
    try std.testing.expectApproxEqAbs(@as(f64, 1), models[2].input_per_million.?, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), models[2].output_per_million.?, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 3), models[3].input_per_million.?, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 15), models[3].output_per_million.?, 0.000001);
    try std.testing.expect(models[4].tiered);
    try std.testing.expectApproxEqAbs(@as(f64, 2), models[4].input_per_million.?, 0.000001);
    try std.testing.expectApproxEqAbs(@as(f64, 12), models[4].output_per_million.?, 0.000001);
}

test "OpenRouter catalog rejects a malformed envelope" {
    try std.testing.expectError(
        error.InvalidCatalog,
        parseCatalog(std.testing.allocator, "{\"data\":{}}"),
    );
}

test {
    std.testing.refAllDecls(@This());
}

test "a dying bridge client unparks its session's parked cc approval" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var daemon: Daemon = undefined;
    daemon.outgoing = null;
    daemon.predecessor_fd = -1;
    daemon.predecessor_reader = null;
    daemon.handed_over = false;
    daemon.web_deferred = false;
    daemon.gpa = gpa;
    daemon.io = io;
    daemon.store = try store_mod.Store.open(gpa, null);
    defer daemon.store.close();
    daemon.clients = .empty;
    daemon.clients_mutex = .init;
    daemon.presence = .{};
    daemon.shells = .empty;
    daemon.agent_waits = .empty;
    daemon.bridge_tasks = .empty;
    defer daemon.clients.deinit(gpa);
    daemon.sessions = .empty;
    defer daemon.sessions.deinit(gpa);

    var session = Session{
        .id = 11,
        .model = try gpa.dupe(u8, "claudecode/default"),
        .cwd = try gpa.dupe(u8, "/tmp"),
    };
    defer gpa.free(session.model);
    defer gpa.free(session.cwd);
    session.state = .awaiting_approval;
    session.cc_pending = .{ .approval_id = 7, .client_id = 3 };
    session.pending_approval_line = try gpa.dupe(u8, "{\"approval_request\":{}}");
    defer if (session.pending_approval_line) |line| gpa.free(line);
    try daemon.sessions.put(gpa, session.id, &session);

    // An unrelated client dying must not touch the parked prompt.
    daemon.dropCcPendingForClient(2);
    try std.testing.expect(session.cc_pending != null);
    try std.testing.expectEqual(proto.SessionState.awaiting_approval, session.state);

    // The bridge client dying must clear the prompt and return the session
    // to running — the delegated turn itself never stopped.
    daemon.dropCcPendingForClient(3);
    try std.testing.expect(session.cc_pending == null);
    try std.testing.expect(session.pending_approval_line == null);
    try std.testing.expectEqual(proto.SessionState.running, session.state);
}

test "a /permissions grant survives the unload/rehydrate cycle" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var daemon: Daemon = undefined;
    daemon.outgoing = null;
    daemon.predecessor_fd = -1;
    daemon.predecessor_reader = null;
    daemon.handed_over = false;
    daemon.web_deferred = false;
    daemon.gpa = gpa;
    daemon.io = io;
    daemon.store = try store_mod.Store.open(gpa, null);
    defer daemon.store.close();
    daemon.cfg = .{};
    daemon.network = .{ .gpa = gpa };
    daemon.clients = .empty;
    daemon.clients_mutex = .init;
    daemon.presence = .{};
    daemon.shells = .empty;
    daemon.agent_waits = .empty;
    daemon.bridge_tasks = .empty;
    defer daemon.clients.deinit(gpa);
    daemon.sessions = .empty;
    defer daemon.sessions.deinit(gpa);

    try daemon.store.createSession(11, 0, "/tmp", "m", .auto);

    // Grant full access the way session_set_approvals does.
    const session = (try daemon.getOrLoadSession(11)).?;
    try std.testing.expectEqual(approval.Mode.default, session.approval_mode);
    session.approval_mode = .auto;
    session.approval_mode_live.store(@backingInt(approval.Mode.auto), .release);
    try daemon.store.setSessionApprovals(11, .auto);

    // The working set unloads the idle session (turn_done eviction, tab
    // switch); rehydration must not silently revoke the grant.
    daemon.unloadSession(11);
    try std.testing.expect(daemon.sessions.get(11) == null);
    const rehydrated = (try daemon.getOrLoadSession(11)).?;
    defer daemon.unloadSession(11);
    try std.testing.expectEqual(approval.Mode.auto, rehydrated.approval_mode);
    try std.testing.expectEqual(
        @backingInt(approval.Mode.auto),
        rehydrated.approval_mode_live.load(.acquire),
    );

    // Revocation clears the retained grant the same way.
    try daemon.store.setSessionApprovals(11, .default);
    daemon.unloadSession(11);
    const reloaded = (try daemon.getOrLoadSession(11)).?;
    try std.testing.expectEqual(approval.Mode.default, reloaded.approval_mode);
}

test "a disconnected requester cannot leave a delayed reboot armed" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    var daemon: Daemon = undefined;
    daemon.outgoing = null;
    daemon.predecessor_fd = -1;
    daemon.predecessor_reader = null;
    daemon.handed_over = false;
    daemon.web_deferred = false;
    daemon.gpa = gpa;
    daemon.io = threaded.io();
    daemon.clients = .empty;
    daemon.clients_mutex = .init;
    daemon.presence = .{};
    daemon.shells = .empty;
    daemon.agent_waits = .empty;
    daemon.bridge_tasks = .empty;
    defer daemon.clients.deinit(gpa);
    daemon.sessions = .empty;
    defer daemon.sessions.deinit(gpa);

    daemon.reboot_suspend = false;
    daemon.pending_reboot = 41;
    try daemon.handleEvent(.{ .client_gone = .{ .client_id = 7 } });
    try std.testing.expectEqual(@as(?u64, 41), daemon.pending_reboot);

    try daemon.handleEvent(.{ .client_gone = .{ .client_id = 41 } });
    try std.testing.expectEqual(@as(?u64, null), daemon.pending_reboot);
}

test "model display names for scrollback notes take the id's last segment" {
    try std.testing.expectEqualStrings(
        "claude-sonnet-4.5",
        Daemon.modelDisplayName("openrouter/anthropic/claude-sonnet-4.5"),
    );
    try std.testing.expectEqualStrings("fable", Daemon.modelDisplayName("claudecode/fable"));
    // No slash: the whole id is the name.
    try std.testing.expectEqualStrings("local", Daemon.modelDisplayName("local"));
}
