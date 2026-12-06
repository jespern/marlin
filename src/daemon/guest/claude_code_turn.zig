//! GUEST turn: Claude Code. Spawns the official `claude -p` binary in
//! stream-json mode, persists its event stream as blocks, bridges its
//! permission prompts onto marlin's approval bar, and bounds it with a
//! wall-clock watcher. The adapter is frozen (docs/ARCHITECTURE.md, Native
//! vs guest); this file is the wall made into a boundary the compiler
//! enforces — loop.zig stays the native agent turn.

const std = @import("std");
const guest_auth = @import("../../core/guest.zig");
const Io = std.Io;

const block = @import("../../core/block.zig");
const proto = @import("../../core/proto.zig");
const ids = @import("../../core/ids.zig");
const telemetry_ids = @import("../../core/telemetry.zig");
const config = @import("../../core/config.zig");
const Store = @import("../store.zig").Store;
const process_io = @import("../process_io.zig");
const context = @import("../context.zig");
const approval = @import("../approval.zig");
const permissions = @import("../permissions.zig");
const project_permissions = @import("../project_permissions.zig");
const sandbox = @import("../sandbox.zig");
const provider = @import("../provider/provider.zig");
const anthropic = @import("../provider/anthropic.zig");
const claude_code = @import("../provider/claude_code.zig");
const codex = @import("../provider/codex.zig");
const http = @import("../provider/http.zig");
const build_options = @import("build_options");

// The native loop owns the block appender, turn options, phase publication,
// steer handling, and approval resolution; guests borrow exactly these.
const loop = @import("../loop.zig");
const profile = @import("../profile.zig");
const Appender = loop.Appender;
const RunOpts = loop.RunOpts;
const TurnResult = loop.TurnResult;
const cancelled = loop.cancelled;
const effectiveApprovalMode = loop.effectiveApprovalMode;
const nowMs = loop.nowMs;
const publishPhase = loop.publishPhase;
const resolveGuestApproval = loop.resolveGuestApproval;
const tryCloseSteering = loop.tryCloseSteering;

const shared = @import("shared.zig");
const guest_activity = @import("activity.zig");
const kept_mod = @import("kept.zig");
const keeper = @import("keeper.zig");
const Kept = kept_mod.Kept;
const guest_tail = @import("tail.zig");
const setDelegateError = shared.setDelegateError;
const lastDelegateErrorNote = shared.lastDelegateErrorNote;
const putEnvDefault = shared.putEnvDefault;
const CcWatcher = shared.CcWatcher;
const CcStderrDrain = shared.CcStderrDrain;

/// How long a finalized Claude Code gets between SIGTERM and SIGKILL. Its
/// SIGTERM handler flushes OTLP for at most CLAUDE_CODE_OTEL_SHUTDOWN_TIMEOUT_MS
/// (2 s by default); the margin covers process exit after it.
const cc_shutdown_grace_ms: u32 = 2500;

pub fn usageCreditsTransitionNote(active: bool) []const u8 {
    return if (active)
        "Claude Code is now using API credits"
    else
        "Claude Code returned to subscription usage";
}

/// Claude Code owns execution of guest tools, so Marlin cannot observe the
/// child process directly. Keep the visible phase on `tool` while any tool
/// call reported by the stream is still awaiting its matching result.
pub fn guestToolPhase(open_tools: usize) proto.TurnPhase {
    return if (open_tools == 0) .provider else .tool;
}

fn activityDetail(arena: std.mem.Allocator, input_json: []const u8) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{}) catch return "";
    if (parsed != .object) return "";
    // "handle": the session Marlin's own session tools act on.
    inline for (.{ "description", "command", "prompt", "file_path", "pattern", "query", "handle" }) |key| {
        if (parsed.object.get(key)) |value| if (value == .string) return value.string;
    }
    return "";
}

pub const CcOutcome = struct {
    got_init: bool = false,
    got_result: bool = false,
    result_count: u32 = 0,
    input_count: u32 = 1,
    steering_finalized: bool = false,
    input_write_failed: bool = false,
    result_is_error: bool = false,
    result_error: [512]u8 = undefined,
    result_error_len: usize = 0,
    cancelled: bool = false,
    timed_out: bool = false,
    timed_out_runtime_ms: u64 = 0,
    exit_code: i64 = -1,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    cached_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    /// The session's own model, from its latest top-level message, to pick
    /// its context window out of a result's per-model usage.
    context_model: [128]u8 = undefined,
    context_model_len: usize = 0,
    /// A compact_boundary arrived.
    compacted: bool = false,
    /// gpa-owned final text (may be empty).
    final_text: std.ArrayList(u8) = .empty,
    /// The last successful result's text is already an assistant_msg block.
    /// A run with background tasks emits several results; each reply is
    /// persisted as it lands so a later kill cannot lose it.
    final_persisted: bool = false,
    stderr_tail: [4096]u8 = undefined,
    stderr_len: usize = 0,

    /// A top-level model call: its prompt is what the context holds now.
    pub fn noteContextUsed(self: *@This(), model: []const u8, tokens: u64, out: ?*std.atomic.Value(u64)) void {
        if (out) |o| o.store(tokens, .release);
        self.context_model_len = @min(model.len, self.context_model.len);
        @memcpy(self.context_model[0..self.context_model_len], model[0..self.context_model_len]);
    }

    /// One model's window from a result; only the session's own counts.
    pub fn noteContextWindow(self: *@This(), model: []const u8, tokens: u64, out: ?*std.atomic.Value(u64)) void {
        const own = self.context_model[0..self.context_model_len];
        if (own.len > 0 and !std.mem.eql(u8, own, model)) return;
        if (out) |o| o.store(tokens, .release);
    }
};

/// Claude Code's stdin: its pipe, or its keeper (which journals it).
const CcStdin = union(enum) {
    pipe: struct { file: Io.File, writer: *Io.Writer },
    kept: *Kept,

    fn close(self: CcStdin, io: Io) void {
        switch (self) {
            .pipe => |p| p.file.close(io),
            .kept => |k| k.closeStdin(),
        }
    }
};

fn writeCcUserInput(allocator: std.mem.Allocator, stdin: CcStdin, steer: bool, text: []const u8) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, .{
        .type = "user",
        .message = .{ .role = "user", .content = .{.{ .type = "text", .text = text }} },
        .parent_tool_use_id = @as(?[]const u8, null),
        .session_id = "",
    }, .{});
    defer allocator.free(encoded);
    switch (stdin) {
        .pipe => |p| {
            try p.writer.writeAll(encoded);
            try p.writer.writeByte('\n');
            try p.writer.flush();
        },
        .kept => |k| try k.writeLine(if (steer) keeper.tag_steer else keeper.tag_write, encoded),
    }
}

/// Owns Claude Code's stdin while stdout is decoded on the turn thread.
/// Polling must be independent of stdout: a foreground shell command can
/// produce no events for minutes, which is exactly when steering matters.
const CcInputPump = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: *const RunOpts,
    stdin: CcStdin,
    max_inputs: u32,
    /// Detached: the guest's stdin stays open for the next daemon.
    keep_open: bool = false,
    mutex: Io.Mutex = .init,
    done: bool = false,
    finalized: bool = false,
    sent_total: u32 = 1,
    replayed_total: u32 = 0,
    pending_replays: std.ArrayList(block.Input) = .empty,
    write_failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *CcInputPump) void {
        defer {
            self.mutex.lockUncancelable(self.io);
            const keep = self.keep_open;
            self.mutex.unlock(self.io);
            if (!keep) self.stdin.close(self.io);
        }
        while (true) {
            self.mutex.lockUncancelable(self.io);
            if (self.done) {
                self.mutex.unlock(self.io);
                return;
            }
            var next: ?block.Input = null;
            if (self.sent_total < self.max_inputs) {
                if (self.opts.poll_steer) |poll| next = poll(self.opts.on_delta_ctx, self.gpa);
            }
            if (next) |input| {
                self.pending_replays.append(self.gpa, input) catch {
                    input.deinit(self.gpa);
                    self.mutex.unlock(self.io);
                    self.write_failed.store(true, .release);
                    return;
                };
                self.sent_total += 1;
                self.mutex.unlock(self.io);
                writeCcUserInput(self.gpa, self.stdin, true, input.text) catch {
                    self.write_failed.store(true, .release);
                    return;
                };
                continue;
            }
            self.mutex.unlock(self.io);
            self.io.sleep(.fromMilliseconds(25), .awake) catch return;
        }
    }

    /// Called for each result. Close stdin only after Claude has replayed
    /// (accepted) every message already handed to it and no background task is
    /// still keeping that result provisional. Claude may fold a steer into the
    /// current turn or emit a separate result for it, so result counts are not
    /// message counts. Holding this mutex across the daemon's atomic queue
    /// close prevents a poll/close race.
    fn result(self: *CcInputPump, background_open: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (background_open > 0 or self.replayed_total < self.sent_total) return;
        if (self.sent_total >= self.max_inputs or tryCloseSteering(self.opts.*)) {
            self.finalized = true;
            self.done = true;
        }
    }

    fn replayed(self: *CcInputPump) void {
        self.mutex.lockUncancelable(self.io);
        self.replayed_total += 1;
        self.mutex.unlock(self.io);
    }

    fn takeReplay(self: *CcInputPump) ?block.Input {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending_replays.items.len == 0) return null;
        return self.pending_replays.orderedRemove(0);
    }

    fn stop(self: *CcInputPump) void {
        self.mutex.lockUncancelable(self.io);
        self.done = true;
        self.mutex.unlock(self.io);
    }

    /// Stop without closing the guest's stdin: it is handed over.
    fn detach(self: *CcInputPump) void {
        self.mutex.lockUncancelable(self.io);
        self.keep_open = true;
        self.done = true;
        self.mutex.unlock(self.io);
    }

    fn inputCount(self: *CcInputPump) u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sent_total;
    }

    fn isFinalized(self: *CcInputPump) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.finalized;
    }

    fn deinit(self: *CcInputPump) void {
        for (self.pending_replays.items) |input| input.deinit(self.gpa);
        self.pending_replays.deinit(self.gpa);
    }
};

pub fn backgroundActivityKind(task_type: []const u8) proto.GuestActivityKind {
    return if (std.mem.eql(u8, task_type, "local_agent")) .agent else .process;
}

/// A whole block of output (a tool result, a subagent's message), ending its
/// own line so what follows (a tailed transcript, the next block) starts anew.
fn appendOutputLine(activity: *guest_activity.Tracker, id: []const u8, text: []const u8) !void {
    try activity.appendOutput(id, text);
    if (text.len > 0 and text[text.len - 1] != '\n') try activity.appendOutput(id, "\n");
}

pub fn toolActivityKind(name: []const u8) proto.GuestActivityKind {
    if (std.mem.eql(u8, name, "Agent")) return .agent;
    if (std.mem.eql(u8, name, "Bash") or std.mem.eql(u8, name, "Shell")) return .process;
    return .tool;
}

/// The reply landed but the run stays alive for its background tasks: say so
/// in the transcript and the phase, or "running" looks like a hang.
fn noteBackgroundWait(gpa: std.mem.Allocator, opts: RunOpts, ap: *Appender, open: usize, description: []const u8) !void {
    const note = if (description.len > 0 and open == 1)
        try std.fmt.allocPrint(gpa, "waiting on background task: {s}", .{description})
    else if (description.len > 0)
        try std.fmt.allocPrint(gpa, "waiting on {d} background tasks: {s}, …", .{ open, description })
    else
        try std.fmt.allocPrint(gpa, "waiting on {d} background task{s}", .{ open, if (open == 1) "" else "s" });
    defer gpa.free(note);
    _ = try ap.append(.{ .system_note = .{ .text = note } });
    if (!ap.replaying) publishPhase(opts, .background);
}

pub fn compactDiagnostic(allocator: std.mem.Allocator, text: []const u8, max: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const clipped = trimmed[0..@min(trimmed.len, max)];
    const compact = try allocator.dupe(u8, clipped);
    for (compact) |*ch| ch.* = switch (ch.*) {
        '\r', '\n', '\t' => ' ',
        else => ch.*,
    };
    return compact;
}

fn isGenericConnectionError(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return std.mem.eql(u8, trimmed, "ConnectFailed") or
        std.mem.eql(u8, trimmed, "SocketUnconnected") or
        std.mem.eql(u8, trimmed, "ReadFailed");
}

pub fn claudeErrorNote(
    allocator: std.mem.Allocator,
    detail: []const u8,
    stderr: []const u8,
) ![]u8 {
    if (guest_auth.isAuthFailure(detail) or guest_auth.isAuthFailure(stderr))
        return allocator.dupe(u8, guest_auth.loginRequiredNote(.claude_code));
    const trimmed_detail = std.mem.trim(u8, detail, " \t\r\n");
    const compact_stderr = try compactDiagnostic(allocator, stderr, 512);
    defer allocator.free(compact_stderr);
    if (isGenericConnectionError(trimmed_detail)) {
        if (compact_stderr.len > 0) {
            return std.fmt.allocPrint(
                allocator,
                "claude code connection failed: {s} (stderr: {s})",
                .{ trimmed_detail, compact_stderr },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "claude code connection failed: {s} (no transport detail reported by Claude Code)",
            .{trimmed_detail},
        );
    }
    return std.fmt.allocPrint(allocator, "claude code error: {s}", .{trimmed_detail});
}

/// The session's autocompact threshold for this invocation (0: the guest's).
pub fn guestAutocompactTokens(opts: RunOpts) u64 {
    const live = if (opts.guest_autocompact_live) |v| v.load(.acquire) else std.math.maxInt(u64);
    return if (live == std.math.maxInt(u64)) opts.cfg.guest_autocompact_tokens else live;
}

/// Keep Claude Code's prompt cache for an hour, and compact at `autocompact`
/// tokens (0: Claude Code decides). Values already in the environment win.
///
/// Claude Code caches for an hour only while the account is not drawing on
/// extra usage; drawing on it, it falls back to five minutes. Through Marlin
/// a guest often waits longer than that between requests (a long command,
/// wait_for_session, a reply from the phone), and every miss writes its whole
/// context to the cache again: in the store, 82-97% of guest cache writes were
/// such rewrites, 300-800K tokens each. An hour's write costs 2x rather than
/// 1.25x, far less than a full rewrite every five minutes.
pub fn putGuestCacheEnv(map: *std.process.Environ.Map, autocompact: u64) bool {
    var ok = putEnvDefault(map, "CLAUDE_CODE_PROMPT_CACHE_TTL", "1h");
    if (autocompact > 0) {
        var buf: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{autocompact}) catch return false;
        ok = ok and putEnvDefault(map, "CLAUDE_CODE_AUTO_COMPACT_WINDOW", text);
    }
    return ok;
}

/// The replay caught up: persist and announce from here on, starting with
/// where the turn stands.
fn ccGoLive(
    io: Io,
    opts: RunOpts,
    ap: *Appender,
    activity: *guest_activity.Tracker,
    open_tools: usize,
    replied: bool,
    background_open: usize,
) !void {
    _ = io;
    ap.replaying = false;
    ap.seq = try ap.store.lastSeq(opts.session_id);
    activity.unmute();
    publishPhase(opts, if (open_tools > 0)
        guestToolPhase(open_tools)
    else if (replied and background_open > 0)
        .background
    else
        .provider);
}

/// One `claude -p` invocation: spawn, decode stream-json, persist blocks.
fn ccInvoke(
    gpa: std.mem.Allocator,
    io: Io,
    opts: RunOpts,
    ap: *Appender,
    usage_credits: *bool,
    prompt: []const u8,
    fresh: bool,
    round: u32,
    /// Follow this kept guest instead of starting one: replay its journal
    /// silently up to `replay_until`, then act on what follows.
    resume_kept: ?*Kept,
    replay_until: u64,
    /// User messages the guest has already been sent (resume only).
    inputs_sent: u32,
) !CcOutcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var uuid_buf: [36]u8 = undefined;
    // A read-only guest child is read-only ONLY through the bridge's deny
    // mode (daemon ccReadOnlyAllow). Without a resolvable marlin executable
    // the bridge cannot attach and the fallback would be an unenforced
    // acceptEdits/bypass child — so refuse to start rather than degrade, and
    // never let a yolo parent's approval mode strip the bridge from a child.
    const read_only_child = opts.tool_profile == .read_only;
    if (read_only_child and opts.marlin_exe == null) return error.GuestBridgeUnavailable;
    // The bridge attaches whenever marlin is resolvable — even in bypass
    // mode, where it routes no permission prompts, it still carries the
    // ask_user picker tool. Permission ROUTING stays mode-dependent in
    // buildArgv.
    const bridge: ?claude_code.Bridge = if (opts.marlin_exe != null)
        .{ .marlin_exe = opts.marlin_exe.?, .sid = opts.session_id, .allow_tasks = !read_only_child, .token = opts.bridge_token }
    else
        null;
    const argv = try claude_code.buildArgv(arena, .{
        .binary = claude_code.binaryPath(opts.tool_environ),
        .model = opts.endpoint.model,
        .session_uuid = claude_code.sessionUuid(&uuid_buf, opts.session_id),
        .fresh = fresh,
        .permissions = if (opts.tool_profile == .plan)
            .plan
        else if (opts.approval_mode == .auto and !read_only_child)
            .bypass
        else
            .accept_edits,
        .bridge = bridge,
        // A root's max_rounds is Marlin's native-loop checkpoint size, not a
        // reason to kill one long Claude Code invocation. Root guests are
        // already bounded by the supervised four-hour ceiling; child guests
        // preserve their explicit parent-facing tool budget.
        .max_turns = if (opts.auto_continue_round_budget) null else opts.max_rounds,
        .effort = opts.effort,
        .profile = profile.load(arena, io, opts.tool_environ, opts.cwd) orelse "",
        // Keep protected-root Read/Write denies active in .read_only and .plan
        // sessions too, not only .full.
        .project_settings = if (effectiveApprovalMode(opts) == .default or read_only_child or opts.tool_profile == .plan)
            try project_permissions.claudeSettings(arena, if (opts.tool_profile == .full) opts.project_permissions else null, opts.sandbox_options.protected)
        else
            null,
    });

    // Build a scrubbed child environment (stripping daemon secrets such as
    // OPENROUTER_API_KEY / ANTHROPIC_API_KEY / AWS_* / OTEL headers), matching
    // codex_turn / agy_turn / muse_turn. Fail closed on OOM rather than ever
    // falling back to unscrubbed `opts.tool_environ`.
    var traceparent_buf: [64]u8 = undefined;
    var child_environ: ?std.process.Environ.Map = null;
    defer if (child_environ) |*map| map.deinit();
    if (opts.tool_environ) |source| {
        var map = try permissions.toolEnvironment(gpa, source);
        errdefer map.deinit();
        if (!putGuestCacheEnv(&map, guestAutocompactTokens(opts))) return error.OutOfMemory;
        if (bridge != null) {
            if (map.get("MCP_TOOL_TIMEOUT") == null) try map.put("MCP_TOOL_TIMEOUT", "86400000");
            if (map.get("MCP_TIMEOUT") == null) try map.put("MCP_TIMEOUT", "30000");
        }
        if (opts.otel_guest) |guest| {
            const trace_id = telemetry_ids.traceId(opts.session_id, ap.turn_id);
            const root_span = telemetry_ids.spanId(ap.turn_id);
            const traceparent = std.fmt.bufPrint(
                &traceparent_buf,
                "00-{s}-{s}-01",
                .{ trace_id[0..], root_span[0..] },
            ) catch unreachable;
            if (!putEnvDefault(&map, "TRACEPARENT", traceparent)) return error.OutOfMemory;
            if (!putEnvDefault(&map, "CLAUDE_CODE_ENABLE_TELEMETRY", "1")) return error.OutOfMemory;
            if (!putEnvDefault(&map, "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA", "1")) return error.OutOfMemory;
            if (!putEnvDefault(&map, "OTEL_TRACES_EXPORTER", "otlp")) return error.OutOfMemory;
            if (!putEnvDefault(&map, "OTEL_EXPORTER_OTLP_PROTOCOL", "http/protobuf")) return error.OutOfMemory;
            if (guest.base_endpoint.len > 0) {
                if (!putEnvDefault(&map, "OTEL_EXPORTER_OTLP_ENDPOINT", guest.base_endpoint)) return error.OutOfMemory;
                if (!putEnvDefault(&map, "OTEL_METRICS_EXPORTER", "otlp")) return error.OutOfMemory;
                if (!putEnvDefault(&map, "OTEL_LOGS_EXPORTER", "otlp")) return error.OutOfMemory;
            } else if (guest.traces_endpoint.len > 0) {
                if (!putEnvDefault(&map, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", guest.traces_endpoint)) return error.OutOfMemory;
            }
            if (guest.headers.len > 0)
                if (!putEnvDefault(&map, "OTEL_EXPORTER_OTLP_HEADERS", guest.headers)) return error.OutOfMemory;
            if (guest.capture_content) {
                if (!putEnvDefault(&map, "OTEL_LOG_USER_PROMPTS", "1")) return error.OutOfMemory;
                if (!putEnvDefault(&map, "OTEL_LOG_ASSISTANT_RESPONSES", "1")) return error.OutOfMemory;
                if (!putEnvDefault(&map, "OTEL_LOG_TOOL_DETAILS", "1")) return error.OutOfMemory;
                if (!putEnvDefault(&map, "OTEL_LOG_TOOL_CONTENT", "1")) return error.OutOfMemory;
            }
        }
        child_environ = map;
    }

    // A kept guest (keeper.zig) runs on through a daemon restart; without a
    // keeper it is this daemon's child, as before.
    const guest_environ = if (child_environ) |*map| map else null;
    const kept: ?*Kept = resume_kept orelse shared.spawnKept(gpa, io, opts, argv, guest_environ, round, ap.turn_id, "claude_code");
    // False once the kept guest is handed over (detached) or finished.
    var kept_owned = kept != null;
    var child: ?std.process.Child = null;
    if (kept == null) child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = opts.cwd },
        .environ_map = guest_environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        const text = try shared.spawnErrorNote(arena, io, opts.cwd, err, .claude_code);
        setDelegateError(text);
        _ = try ap.append(.{ .system_note = .{ .text = text } });
        return error.DelegateSpawnFailed;
    };
    var child_armed = child != null;
    errdefer if (child_armed) {
        process_io.terminateProcessGroup(io, child.?.id.?, 0);
        _ = child.?.wait(io) catch {};
    };
    // The guest's pid is its process group; 0 when a kept guest already
    // ended before this daemon attached (nothing left to signal).
    const guest_pid: std.posix.pid_t = if (kept) |k| k.pid else child.?.id.?;
    if (kept) |k| {
        // Parked on a prompt it waits on its bridge, which asks the next
        // daemon again: detachable then too.
        k.parked_detachable = true;
        if (opts.kept_slot) |slot| slot.set(io, k);
    }
    // A failing turn stops a kept guest too and drops its journal.
    errdefer if (kept_owned) {
        const k = kept.?;
        if (opts.kept_slot) |slot| slot.set(io, null);
        _ = k.terminate(0);
        kept_mod.removeDir(io, k.dir);
        k.deinit();
    };

    var outcome = CcOutcome{};
    errdefer outcome.final_text.deinit(gpa);

    var watcher = CcWatcher.init(io, opts.cancel, guest_pid, opts.park_clock, opts.cfg.guest_max_runtime_ms);
    watcher.max_runtime_live = opts.guest_max_runtime_live;
    const watcher_thread: ?std.Thread = if (guest_pid > 0) try std.Thread.spawn(.{}, CcWatcher.run, .{&watcher}) else null;
    var drain: CcStderrDrain = undefined;
    const drain_thread: ?std.Thread = if (child) |c| blk: {
        drain = .{ .io = io, .file = c.stderr.? };
        break :blk std.Thread.spawn(.{}, CcStderrDrain.run, .{&drain}) catch null;
    } else null;
    // Both threads point into this frame. Any error return from here on must
    // stop them and reap the child before the frame unwinds; the success path
    // tears down the same way and clears this guard first.
    child_armed = false;
    var threads_live = true;
    errdefer if (threads_live) {
        watcher.done.store(true, .release);
        if (watcher_thread) |t| t.join();
        if (child) |*c| {
            process_io.terminateProcessGroup(io, c.id.?, 0);
            if (drain_thread) |t| t.join();
            _ = c.wait(io) catch {};
        }
    };

    // Stream-json input keeps this exact Claude process alive while a steer
    // arrives. The first message is synchronous; a pump owns the pipe after
    // that so a silent long-running tool cannot starve steering.
    var stdin_buffer: [64 * 1024]u8 = undefined;
    var stdin_writer_file: Io.File.Writer = undefined;
    const stdin: CcStdin = if (kept) |k| .{ .kept = k } else blk: {
        const file = child.?.stdin.?;
        child.?.stdin = null;
        stdin_writer_file = file.writer(io, &stdin_buffer);
        break :blk .{ .pipe = .{ .file = file, .writer = &stdin_writer_file.interface } };
    };
    // A claude that exits before reading its prompt (an immediate error
    // result, e.g. an unknown --resume id) has already said why on stdout;
    // the broken pipe is not the outcome. Read that stdout as usual. A
    // followed guest already has its prompt.
    const prompt_written = if (resume_kept != null) true else if (writeCcUserInput(gpa, stdin, false, prompt)) |_|
        true
    else |err| switch (err) {
        error.OutOfMemory => {
            stdin.close(io);
            return error.OutOfMemory;
        },
        else => false,
    };
    var input_pump = CcInputPump{
        // An unwritable stdin gets no steering: the pump closes it and exits.
        .done = !prompt_written,
        .gpa = gpa,
        .io = io,
        .opts = &opts,
        .stdin = stdin,
        .sent_total = if (resume_kept != null) inputs_sent else 1,
        .max_inputs = if (opts.max_rounds >= round) opts.max_rounds - round + 1 else 1,
    };
    defer input_pump.deinit();
    const input_thread = try std.Thread.spawn(.{}, CcInputPump.run, .{&input_pump});
    var input_joined = false;
    defer if (!input_joined) {
        input_pump.stop();
        input_thread.join();
    };

    // Commentary between tool rounds; flushed when the next tool begins so
    // the final prose is never double-persisted next to the assistant_msg.
    var pending_text: std.ArrayList(u8) = .empty;
    defer pending_text.deinit(gpa);
    // Open run_in_background tasks, per Claude Code's own task list.
    var background_open: usize = 0;
    // Between a reply (`result`) and the next sub-turn: the model is idle.
    var replied = false;
    var background_description: std.ArrayList(u8) = .empty;
    defer background_description.deinit(gpa);

    // Telemetry: one round row per invocation, one tool row per completed
    // tool call — the same tables the native loop fills, so guest turns get
    // real chat/execute_tool child spans instead of an empty aggregate.
    const invoke_started_ms = nowMs(io);
    var first_event_at_ms: i64 = 0;
    const PendingTool = struct { call_id: []u8, name: []u8, started_at_ms: i64 };
    var pending_tools: std.ArrayList(PendingTool) = .empty;
    defer {
        for (pending_tools.items) |tool| {
            gpa.free(tool.call_id);
            gpa.free(tool.name);
        }
        pending_tools.deinit(gpa);
    }
    var open_tools: usize = 0;
    var activity = guest_activity.Tracker.init(gpa, opts.on_guest_activity, opts.on_delta_ctx);
    defer activity.deinit();
    // Live output of background commands and subagents, read from the files
    // Claude Code writes, from a thread of its own: the tree is shared.
    activity.io = io;
    var tail_uuid_buf: [36]u8 = undefined;
    var tailer = guest_tail.Tailer.init(gpa, io, &activity, claude_code.sessionUuid(&tail_uuid_buf, opts.session_id), opts.cwd, opts.tool_environ);
    tailer.start();
    defer tailer.deinit();
    const BackgroundLink = struct { task_id: []u8, tool_use_id: []u8 };
    var background_links: std.ArrayList(BackgroundLink) = .empty;
    defer {
        for (background_links.items) |link| {
            gpa.free(link.task_id);
            gpa.free(link.tool_use_id);
        }
        background_links.deinit(gpa);
    }
    var replayed_users: usize = 0;
    var detached = false;
    var detach_offset: u64 = 0;
    // Background tasks already reported, so Claude's echo of the same
    // notification as a user message is not shown again.
    var notified: std.ArrayList([]u8) = .empty;
    defer {
        for (notified.items) |id| gpa.free(id);
        notified.deinit(gpa);
    }

    {
        // A kept guest's stdout is its journal, read by the keeper's reader.
        var line_buf: []u8 = &.{};
        defer if (line_buf.len > 0) gpa.free(line_buf);
        var file_reader: Io.File.Reader = undefined;
        const event_reader: *Io.Reader = if (kept) |k| &k.reader.interface else blk: {
            line_buf = try gpa.alloc(u8, 512 * 1024);
            file_reader = child.?.stdout.?.reader(io, line_buf);
            break :blk &file_reader.interface;
        };
        // Following a guest another daemon read first: what it read is
        // replayed to rebuild this turn's state, without persisting or
        // announcing anything again.
        var replaying = resume_kept != null and replay_until > 0;
        if (replaying) {
            ap.replaying = true;
            activity.mute();
        }
        var line_arena_state = std.heap.ArenaAllocator.init(gpa);
        defer line_arena_state.deinit();
        var line_acc: std.ArrayList(u8) = .empty;
        defer line_acc.deinit(gpa);
        read_events: while (true) {
            const line = shared.takeEventLine(event_reader, gpa, &line_acc, shared.max_event_line_bytes) catch |err| switch (err) {
                error.LineTooLong => {
                    _ = try ap.append(.{ .system_note = .{ .text = "claude code: one event line exceeded 64 MiB and was dropped" } });
                    continue;
                },
                error.ReadFailed => {
                    // Detached while waiting: a partial line stays unread.
                    if (kept) |k| if (k.detached) {
                        detached = true;
                        detach_offset = k.consumed() - line_acc.items.len;
                    };
                    break;
                },
                error.OutOfMemory => return error.OutOfMemory,
            } orelse break;
            if (replaying and kept.?.consumed() > replay_until) {
                replaying = false;
                try ccGoLive(io, opts, ap, &activity, open_tools, replied, background_open);
            }
            _ = line_arena_state.reset(.retain_capacity);
            const line_arena = line_arena_state.allocator();
            // Claude can emit an authentication failure as an assistant
            // envelope before (or without) a terminal result. Stop promptly.
            if (std.json.parseFromSliceLeaky(std.json.Value, line_arena, line, .{})) |value| {
                if (value == .object) if (value.object.get("error")) |failure| {
                    if (failure == .string and guest_auth.isAuthFailure(failure.string)) {
                        const note = guest_auth.loginRequiredNote(.claude_code);
                        setDelegateError(note);
                        _ = try ap.append(.{ .system_note = .{ .text = note } });
                        return error.DelegateFailed;
                    }
                };
            } else |_| {}
            var events: std.ArrayList(claude_code.Event) = .empty;
            claude_code.decodeLine(line_arena, line, &events) catch continue;
            if (first_event_at_ms == 0 and events.items.len > 0) first_event_at_ms = nowMs(io);
            for (events.items) |ev| event: switch (ev) {
                .init => outcome.got_init = true,
                .text_delta => |text| {
                    if (!replaying) if (opts.on_delta) |cb| cb(opts.on_delta_ctx, text);
                },
                .reasoning_delta => |text| {
                    if (!replaying) if (opts.on_reasoning_delta) |cb| cb(opts.on_delta_ctx, text);
                },
                .text => |text| {
                    const max_pending_bytes: usize = 8 * 1024 * 1024;
                    if (pending_text.items.len < max_pending_bytes) {
                        if (pending_text.items.len > 0) try pending_text.append(gpa, '\n');
                        const room = max_pending_bytes - pending_text.items.len;
                        try pending_text.appendSlice(gpa, text[0..@min(text.len, room)]);
                    }
                },
                .child_output => |nested_output| {
                    // A tailed transcript already carries the subagent's prose.
                    if (!tailer.tailsTranscript(nested_output.parent_tool_use_id))
                        try appendOutputLine(&activity, nested_output.parent_tool_use_id, nested_output.text);
                },
                .child_model => |nested| {
                    try activity.setModel(nested.parent_tool_use_id, nested.model);
                },
                .reasoning => |text| {
                    _ = try ap.append(.{ .reasoning = .{ .text = text } });
                },
                .tool_use => |tu| {
                    try activity.start(
                        tu.id,
                        tu.parent_tool_use_id,
                        toolActivityKind(tu.name),
                        tu.name,
                        activityDetail(line_arena, tu.input_json),
                        nowMs(io),
                    );
                    if (toolActivityKind(tu.name) == .agent) tailer.watchSubagent(tu.id);
                    // Forwarded subagent tools exist to drive the live tree;
                    // persisting them would flatten child internals into the
                    // parent's transcript and duplicate the Agent result.
                    if (tu.parent_tool_use_id.len > 0) continue;
                    if (pending_text.items.len > 0) {
                        _ = try ap.append(.{ .reasoning = .{ .text = pending_text.items, .commentary = true } });
                        pending_text.clearRetainingCapacity();
                    }
                    _ = try ap.append(.{ .tool_call = .{
                        .call_id = tu.id,
                        .name = tu.name,
                        .args_json = tu.input_json,
                    } });
                    if (ap.turn_id != 0) track: {
                        // Event payloads are line-arena-owned; copy what the
                        // telemetry row will need at tool_result time.
                        const call_id = gpa.dupe(u8, tu.id) catch break :track;
                        const name = gpa.dupe(u8, tu.name) catch {
                            gpa.free(call_id);
                            break :track;
                        };
                        pending_tools.append(gpa, .{ .call_id = call_id, .name = name, .started_at_ms = nowMs(io) }) catch {
                            gpa.free(call_id);
                            gpa.free(name);
                        };
                    }
                    open_tools += 1;
                    if (!replaying) {
                        if (open_tools == 1) publishPhase(opts, guestToolPhase(open_tools));
                        if (opts.on_tool) |cb| cb(opts.on_delta_ctx, tu.name, .start);
                    }
                },
                .tool_result => |tr| {
                    const nested = tr.parent_tool_use_id.len > 0 or activity.isNested(tr.tool_use_id);
                    if (guest_tail.backgroundOutputPath(tr.text)) |path|
                        tailer.watchTaskOutput(tr.tool_use_id, path)
                    else if (!tailer.tailsTranscript(tr.tool_use_id))
                        try appendOutputLine(&activity, tr.tool_use_id, tr.text);
                    var stays_open = false;
                    for (background_links.items) |link| if (std.mem.eql(u8, link.tool_use_id, tr.tool_use_id)) {
                        stays_open = true;
                        break;
                    };
                    if (!stays_open) {
                        tailer.unwatch(tr.tool_use_id);
                        activity.finish(tr.tool_use_id);
                    }
                    if (nested) continue;
                    const cap = opts.cfg.inline_tool_cap_bytes;
                    // Same capture-time redaction as native tool results:
                    // the delegated binary can read a file containing a key
                    // the daemon also holds.
                    const redacted = try permissions.redactSecrets(gpa, opts.secrets, tr.text);
                    defer if (redacted) |r| gpa.free(r);
                    const body = redacted orelse tr.text;
                    try shared.appendGuestResult(gpa, ap, .{
                        .call_id = tr.tool_use_id,
                        .status = if (tr.is_error) .err else .ok,
                        .inline_body = body[0..@min(body.len, cap)],
                        .full_body_ref = null,
                    }, tr.images);
                    if (ap.turn_id != 0) for (pending_tools.items, 0..) |tool, i| {
                        if (!std.mem.eql(u8, tool.call_id, tr.tool_use_id)) continue;
                        const span = telemetry_ids.spanId(ids.next(io));
                        if (!replaying) ap.store.telemetryRecordTool(opts.session_id, ap.turn_id, .{
                            .round = round,
                            .call_id = tool.call_id,
                            .span_id = &span,
                            .name = tool.name,
                            .description = "",
                            .started_at_ms = tool.started_at_ms,
                            .ended_at_ms = nowMs(io),
                            .status = if (tr.is_error) "err" else "ok",
                        }) catch |err| std.log.warn("could not persist guest tool telemetry: {t}", .{err});
                        const removed = pending_tools.swapRemove(i);
                        gpa.free(removed.call_id);
                        gpa.free(removed.name);
                        break;
                    };
                    if (open_tools > 0) open_tools -= 1;
                    if (!replaying) {
                        if (open_tools == 0) publishPhase(opts, guestToolPhase(open_tools));
                        if (opts.on_tool) |cb| cb(opts.on_delta_ctx, "claude", .done);
                    }
                },
                .context_used => |used| outcome.noteContextUsed(used.model, used.tokens, opts.context_used_out),
                .context_window => |window| outcome.noteContextWindow(window.model, window.tokens, opts.context_limit_out),
                .compacted => |compaction| {
                    outcome.compacted = true;
                    const note = try compactionNote(line_arena, "Claude Code", compaction.trigger, compaction.pre_tokens, compaction.post_tokens);
                    _ = try ap.append(.{ .system_note = .{ .text = note } });
                    if (compaction.post_tokens) |post| if (opts.context_used_out) |out| out.store(post, .release);
                },
                .usage_credits => |active| {
                    if (usage_credits.* == active) continue;
                    _ = try ap.append(.{ .system_note = .{ .text = usageCreditsTransitionNote(active) } });
                    usage_credits.* = active;
                    if (opts.usage_credits_live) |live| live.store(active, .release);
                    if (!replaying) if (opts.on_usage_credits) |cb| cb(opts.on_delta_ctx, active);
                },
                .result => |r| {
                    outcome.got_result = true;
                    outcome.result_count += 1;
                    outcome.result_is_error = r.is_error;
                    outcome.result_error_len = @min(r.error_text.len, outcome.result_error.len);
                    @memcpy(outcome.result_error[0..outcome.result_error_len], r.error_text[0..outcome.result_error_len]);
                    // Usage is per sub-turn; a run that resumes after its
                    // background tasks reports one result per sub-turn.
                    outcome.tokens_in +|= r.tokens_in;
                    outcome.tokens_out +|= r.tokens_out;
                    outcome.cached_tokens +|= r.cached_tokens;
                    outcome.cache_write_tokens +|= r.cache_write_tokens;
                    outcome.final_text.clearRetainingCapacity();
                    try outcome.final_text.appendSlice(gpa, if (r.text.len > 0) r.text else pending_text.items);
                    pending_text.clearRetainingCapacity();
                    outcome.final_persisted = false;
                    // /compact answers with nothing; its note says what happened.
                    if (!r.is_error and opts.guest_compact == null) {
                        _ = try ap.append(.{ .assistant_msg = .{ .text = outcome.final_text.items } });
                        outcome.final_persisted = true;
                    }
                    replied = true;
                    if (background_open > 0) try noteBackgroundWait(gpa, opts, ap, background_open, background_description.items);
                    if (!replaying) input_pump.result(background_open);
                },
                .background_tasks => |bg| {
                    const was_open = background_open;
                    background_open = bg.len;
                    background_description.clearRetainingCapacity();
                    if (bg.len > 0) try background_description.appendSlice(gpa, bg[0].description);
                    activity.clearKind(.process);
                    for (bg) |task| try activity.start(
                        task.task_id,
                        "",
                        backgroundActivityKind(task.task_type),
                        if (std.mem.eql(u8, task.task_type, "local_bash")) "Bash" else task.task_type,
                        task.description,
                        nowMs(io),
                    );
                    // Launched after the reply landed (rare): park visibly too.
                    if (was_open == 0 and bg.len > 0 and replied)
                        try noteBackgroundWait(gpa, opts, ap, background_open, background_description.items);
                },
                .task_started => |task| {
                    if (!task.is_backgrounded or task.tool_use_id.len == 0) continue;
                    // background_tasks_changed arrives first and uses task_id;
                    // replace that provisional node with the tool-use id that
                    // forwarded child events name as their parent.
                    activity.finish(task.task_id);
                    var parent_tool_use_id: []const u8 = "";
                    for (background_links.items) |link| {
                        if (!std.mem.eql(u8, link.task_id, task.parent_task_id)) continue;
                        parent_tool_use_id = link.tool_use_id;
                        break;
                    }
                    try activity.start(
                        task.tool_use_id,
                        parent_tool_use_id,
                        backgroundActivityKind(task.task_type),
                        if (std.mem.eql(u8, task.task_type, "local_bash")) "Bash" else "Agent",
                        task.description,
                        nowMs(io),
                    );
                    var known = false;
                    for (background_links.items) |link| if (std.mem.eql(u8, link.tool_use_id, task.tool_use_id)) {
                        known = true;
                        break;
                    };
                    if (!known) {
                        const owned_task = try gpa.dupe(u8, task.task_id);
                        const owned_tool = gpa.dupe(u8, task.tool_use_id) catch |err| {
                            gpa.free(owned_task);
                            return err;
                        };
                        background_links.append(gpa, .{ .task_id = owned_task, .tool_use_id = owned_tool }) catch |err| {
                            gpa.free(owned_task);
                            gpa.free(owned_tool);
                            return err;
                        };
                    }
                },
                // Claude's echo of a notification as a user message: the
                // same report, whichever of the two arrives first.
                .replayed_task_notification => |notification| continue :event .{ .task_notification = notification },
                .task_notification => |notification| {
                    for (notified.items) |id| if (std.mem.eql(u8, id, notification.task_id)) break :event;
                    if (notification.task_id.len > 0) {
                        const id = try gpa.dupe(u8, notification.task_id);
                        notified.append(gpa, id) catch |err| {
                            gpa.free(id);
                            return err;
                        };
                    }
                    replied = false;
                    const activity_id = if (notification.tool_use_id.len > 0) notification.tool_use_id else notification.task_id;
                    tailer.unwatch(activity_id);
                    activity.finish(activity_id);
                    for (background_links.items, 0..) |link, i| {
                        if (!std.mem.eql(u8, link.tool_use_id, activity_id)) continue;
                        const removed = background_links.swapRemove(i);
                        gpa.free(removed.task_id);
                        gpa.free(removed.tool_use_id);
                        break;
                    }
                    _ = try ap.append(.{ .system_note = .{ .text = notification.summary } });
                    // The run resumes on its own: the model now reads the result.
                    if (!replaying) publishPhase(opts, .provider);
                },
                .replayed_user => |text| {
                    input_pump.replayed();
                    replayed_users += 1;
                    if (replayed_users == 1) continue; // initial prompt
                    if (input_pump.takeReplay()) |input| {
                        defer input.deinit(gpa);
                        _ = try ap.append(.{ .steer = input });
                    } else {
                        _ = try ap.append(.{ .steer = .{ .text = text } });
                    }
                },
            };
            if (replaying and kept.?.consumed() >= replay_until) {
                replaying = false;
                try ccGoLive(io, opts, ap, &activity, open_tools, replied, background_open);
            }
            // Handing over: stop at this line boundary; the next daemon
            // replays to here and carries on.
            if (kept) |k| if (k.detachRequested()) {
                detached = true;
                detach_offset = k.consumed();
                break :read_events;
            };
            // Claude's SDK stream can remain resident waiting for more input
            // even after stdin is closed after a multi-message run. Once the
            // terminal result atomically closed steering, no later stdout is
            // part of this Marlin turn.
            if (input_pump.isFinalized()) break :read_events;
        }
    }

    if (detached) {
        // Handed over: the guest runs on with its stdin open, and the next
        // daemon replays its journal to this offset before acting on it.
        input_pump.detach();
        input_thread.join();
        input_joined = true;
        threads_live = false;
        watcher.done.store(true, .release);
        if (watcher_thread) |t| t.join();
        const k = kept.?;
        kept_mod.writeJson(gpa, io, k.dir, kept_mod.detach_name, kept_mod.DetachFile{
            .consumed = @max(detach_offset, replay_until),
            .inputs_sent = input_pump.inputCount(),
        }) catch |err| std.log.err("guest keeper: could not record the handover point: {t}", .{err});
        if (opts.kept_slot) |slot| slot.set(io, null);
        kept_owned = false;
        k.deinit();
        return error.GuestDetached;
    }

    input_pump.stop();
    input_thread.join();
    input_joined = true;
    outcome.input_count = input_pump.inputCount();
    outcome.steering_finalized = input_pump.isFinalized();
    outcome.input_write_failed = input_pump.write_failed.load(.acquire);

    // The watcher signals the group by id, so it stops before anything here
    // can reap the child and free that id for reuse.
    threads_live = false;
    watcher.done.store(true, .release);
    if (watcher_thread) |t| t.join();
    outcome.cancelled = watcher.cancelled.load(.acquire);
    outcome.timed_out = watcher.timed_out.load(.acquire);
    outcome.timed_out_runtime_ms = watcher.timed_out_runtime_ms;
    if (kept) |k| {
        // Its keeper reaps it and journals how it ended. A finalized Claude
        // gets the same grace as a direct one (below).
        if (outcome.steering_finalized or !k.waitExit(cc_shutdown_grace_ms))
            _ = k.terminate(cc_shutdown_grace_ms);
        if (!outcome.steering_finalized) outcome.exit_code = k.exitCode() orelse -1;
        outcome.stderr_len = k.stderrTail(&outcome.stderr_tail).len;
        if (opts.kept_slot) |slot| slot.set(io, null);
        kept_owned = false;
        k.reap();
        kept_mod.removeDir(io, k.dir);
        k.deinit();
    } else {
        // A finalized Claude can stay resident on a closed stdin, so it is
        // signalled, but given time to exit: its SIGTERM handler ships the
        // turn's last OTLP logs (the final api_request and the
        // assistant_response), and a kill 50 ms later used to throw exactly
        // those away.
        const reaped = outcome.steering_finalized and
            process_io.terminateProcessGroupAndReap(&child.?, io, cc_shutdown_grace_ms);
        if (!reaped) {
            // Even when stdout closed without finalizing, the child (or a
            // grandchild) may still hold stderr open. Give a normally exiting
            // process a short grace to exit with its real status, then kill
            // the group so `drain_thread.join()` cannot hang forever.
            if (child.?.id) |pid| {
                const deadline = nowMs(io) + cc_shutdown_grace_ms;
                while (true) {
                    var status: c_int = 0;
                    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                    if (rc == pid) {
                        const raw: u32 = @bitCast(status);
                        outcome.exit_code = if (std.c.W.IFEXITED(raw)) std.c.W.EXITSTATUS(raw) else -1;
                        std.posix.kill(-pid, .KILL) catch {};
                        if (drain_thread) |t| t.join();
                        process_io.releaseReapedChild(&child.?, io);
                        break;
                    }
                    if (rc < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                    if (rc < 0 or nowMs(io) >= deadline) {
                        process_io.terminateProcessGroup(io, pid, 0);
                        if (drain_thread) |t| t.join();
                        const term: std.process.Child.Term = child.?.wait(io) catch .{ .exited = 255 };
                        outcome.exit_code = switch (term) {
                            .exited => |code| code,
                            else => -1,
                        };
                        break;
                    }
                    io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
            } else {
                if (drain_thread) |t| t.join();
            }
        } else {
            if (drain_thread) |t| t.join();
            // A finalized run has its result, so its exit code is never read.
            process_io.releaseReapedChild(&child.?, io);
        }
        @memcpy(outcome.stderr_tail[0..drain.len], drain.tail[0..drain.len]);
        outcome.stderr_len = drain.len;
    }

    // One model-call row per completed invocation. Claude Code's result
    // usage is the billed sum for this run (fresh + cache read + cache
    // write, split out), which is exactly what a chat span should carry.
    if (ap.turn_id != 0 and outcome.got_result) {
        const span = telemetry_ids.spanId(ids.next(io));
        ap.store.telemetryRecordRound(opts.session_id, ap.turn_id, .{
            .round = round,
            .span_id = &span,
            .started_at_ms = invoke_started_ms,
            .first_byte_at_ms = first_event_at_ms,
            .first_visible_at_ms = first_event_at_ms,
            .ended_at_ms = nowMs(io),
            .status = if (outcome.result_is_error) "err" else "ok",
            .http_status = 0,
            .response_bytes = 0,
            .provider = "claudecode",
            .provider_name = "anthropic",
            .request_model = opts.endpoint.model,
            .response_model = "",
            .server_address = "",
            .server_port = 0,
            .finish_reason = "",
            .reasoning_level = "",
            .max_tokens = 0,
            .generation_id = "",
            .usage_available = true,
            .tokens_in = outcome.tokens_in,
            .tokens_out = outcome.tokens_out,
            .cached_tokens = outcome.cached_tokens,
            .cache_write_tokens = outcome.cache_write_tokens,
            .reasoning_tokens = 0,
        }) catch |err| std.log.warn("could not persist guest round telemetry: {t}", .{err});
    }
    return outcome;
}

/// "≡ Claude Code compacted its context: 25.6k → 10.7k tokens", with
/// "automatically" when the guest did it on its own.
pub fn compactionNote(arena: std.mem.Allocator, guest: []const u8, trigger: []const u8, pre: u64, post: ?u64) ![]const u8 {
    const how = if (std.mem.eql(u8, trigger, "auto")) " automatically" else "";
    var sizes: []const u8 = "";
    if (pre > 0) {
        var pre_buf: [16]u8 = undefined;
        var post_buf: [16]u8 = undefined;
        sizes = if (post) |p|
            try std.fmt.allocPrint(arena, ": {s} → {s} tokens", .{ kiloTokens(&pre_buf, pre), kiloTokens(&post_buf, p) })
        else
            try std.fmt.allocPrint(arena, " ({s} tokens before)", .{kiloTokens(&pre_buf, pre)});
    }
    return std.fmt.allocPrint(arena, "≡ {s} compacted its context{s}{s}", .{ guest, how, sizes });
}

fn kiloTokens(buf: []u8, n: u64) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d}k", .{ n / 1000, (n % 1000) / 100 }) catch "?";
}

/// A guest session's /compact: Claude Code's own /compact (with any focus
/// instructions) against the session's conversation. Resume only — with no
/// conversation there is nothing to compact, and starting one would make
/// something to compact. The compact_boundary event writes the note and
/// moves the context gauge.
pub fn compactClaudeCode(
    gpa: std.mem.Allocator,
    io: Io,
    store: *Store,
    opts: RunOpts,
    ap: *Appender,
    instructions: []const u8,
) !TurnResult {
    shared.clearDelegateError();
    publishPhase(opts, .compaction);
    const prompt = if (instructions.len > 0)
        try std.fmt.allocPrint(gpa, "/compact {s}", .{instructions})
    else
        try gpa.dupe(u8, "/compact");
    defer gpa.free(prompt);
    var usage_credits = if (opts.usage_credits_live) |live| live.load(.acquire) else false;
    var outcome = try ccInvoke(gpa, io, opts, ap, &usage_credits, prompt, false, 1, null, 0, 0);
    defer outcome.final_text.deinit(gpa);
    const result: TurnResult = .{ .text = try gpa.dupe(u8, ""), .rounds = 1, .tokens_in = outcome.tokens_in, .tokens_out = outcome.tokens_out };
    errdefer gpa.free(result.text);
    try store.updateSessionUsage(opts.session_id, outcome.tokens_in, outcome.tokens_out);

    const failure: ?[]const u8 = if (!outcome.cancelled and (guest_auth.isAuthFailure(outcome.result_error[0..outcome.result_error_len]) or
        guest_auth.isAuthFailure(outcome.stderr_tail[0..outcome.stderr_len])))
        guest_auth.loginRequiredNote(.claude_code)
    else if (outcome.cancelled or outcome.timed_out or !outcome.got_init)
        null
    else if (!outcome.got_result)
        "claude code exited without finishing /compact"
    else if (outcome.result_is_error)
        if (outcome.result_error_len > 0) outcome.result_error[0..outcome.result_error_len] else "claude code could not compact its context"
    else
        null;
    if (failure) |note| {
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateFailed;
    }
    if (outcome.cancelled) {
        _ = try ap.append(.{ .system_note = .{ .text = "compaction interrupted by user" } });
        var interrupted = result;
        interrupted.interrupted = true;
        return interrupted;
    }
    if (outcome.timed_out) {
        const note = try shared.deadlineNote(gpa, "claude code", outcome.timed_out_runtime_ms);
        defer gpa.free(note);
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateTimeout;
    }
    // `--resume` of a conversation Claude Code never had exits without init.
    if (!outcome.got_init)
        _ = try ap.append(.{ .system_note = .{ .text = "nothing to compact yet: Claude Code has no conversation for this session" } })
    else if (!outcome.compacted)
        _ = try ap.append(.{ .system_note = .{ .text = "Claude Code finished /compact without compacting its context" } });
    return result;
}

/// A delegated turn: one or more `claude -p` invocations (steers queued
/// mid-run become follow-up invocations against the same Claude Code
/// session), with marlin persisting the structured event stream as blocks.
pub fn runClaudeCodeTurn(
    gpa: std.mem.Allocator,
    io: Io,
    store: *Store,
    opts: RunOpts,
    ap: *Appender,
    first_text: []const u8,
    fresh_first: bool,
) !TurnResult {
    shared.clearDelegateError();
    publishPhase(opts, .provider);
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    var rounds: u32 = 0;
    var fresh = fresh_first;

    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(gpa);
    try prompt.appendSlice(gpa, first_text);
    // Following a kept guest a previous daemon started: it has its prompt.
    var attach = opts.guest_attach;
    if (attach) |a| rounds = a.round -| 1;
    if (attach == null) {
        var history: std.ArrayList(block.Block) = .empty;
        var history_arena_state = std.heap.ArenaAllocator.init(gpa);
        defer history_arena_state.deinit();
        store.loadContextBlocksInto(history_arena_state.allocator(), &history, opts.session_id, 1_000_000) catch {};
        prompt.clearRetainingCapacity();
        try prompt.appendSlice(gpa, try context.guestPrompt(history_arena_state.allocator(), history.items, first_text));
    }

    var final_text: std.ArrayList(u8) = .empty;
    defer final_text.deinit(gpa);
    var usage_credits = if (opts.usage_credits_live) |live| live.load(.acquire) else false;

    while (true) {
        rounds += 1;
        var outcome = if (attach) |a| blk: {
            attach = null;
            const k = Kept.attach(gpa, io, a.dir) catch |err| {
                const note = try std.fmt.allocPrint(gpa, "claude code could not be followed after the restart: {t}", .{err});
                defer gpa.free(note);
                setDelegateError(note);
                _ = try ap.append(.{ .system_note = .{ .text = note } });
                kept_mod.removeDir(io, a.dir);
                return error.DelegateFailed;
            };
            break :blk try ccInvoke(gpa, io, opts, ap, &usage_credits, prompt.items, false, rounds, k, a.replay_until, a.inputs_sent);
        } else try ccInvoke(gpa, io, opts, ap, &usage_credits, prompt.items, fresh, rounds, null, 0, 0);
        if (!outcome.cancelled and (guest_auth.isAuthFailure(outcome.result_error[0..outcome.result_error_len]) or
            (outcome.result_is_error and guest_auth.isAuthFailure(outcome.final_text.items)) or
            guest_auth.isAuthFailure(outcome.stderr_tail[0..outcome.stderr_len])))
        {
            outcome.final_text.deinit(gpa);
            const note = guest_auth.loginRequiredNote(.claude_code);
            setDelegateError(note);
            _ = try ap.append(.{ .system_note = .{ .text = note } });
            return error.DelegateFailed;
        }
        // Session-identity mismatch: an invocation that never INITIALIZED
        // didn't run at all — `--resume` of an id Claude Code has never seen
        // exits 0 with an is_error result and no init event (observed live),
        // and `--session-id` of an existing one is the converse. Retry once
        // in the opposite mode before declaring failure.
        if (!outcome.got_init and !outcome.cancelled and !outcome.timed_out) {
            outcome.final_text.deinit(gpa);
            fresh = !fresh;
            outcome = try ccInvoke(gpa, io, opts, ap, &usage_credits, prompt.items, fresh, rounds, null, 0, 0);
        }
        defer outcome.final_text.deinit(gpa);

        // One long-lived stream-json process can now consume several user
        // messages; preserve the old round accounting/budget semantics.
        if (outcome.input_count > 1) rounds += outcome.input_count - 1;

        total_in += outcome.tokens_in;
        total_out += outcome.tokens_out;

        if (outcome.cancelled) {
            _ = try ap.append(.{ .system_note = .{ .text = "turn interrupted by user" } });
            try store.updateSessionUsage(opts.session_id, total_in, total_out);
            return .{ .text = try gpa.dupe(u8, ""), .rounds = rounds, .tokens_in = total_in, .tokens_out = total_out, .interrupted = true };
        }
        if (outcome.timed_out) {
            const note = try shared.deadlineNote(gpa, "claude code", outcome.timed_out_runtime_ms);
            defer gpa.free(note);
            setDelegateError(note);
            _ = try ap.append(.{ .system_note = .{ .text = note } });
            try store.updateSessionUsage(opts.session_id, total_in, total_out);
            return error.DelegateTimeout;
        }
        if (outcome.input_write_failed) {
            const note = "claude code closed its input before a steering message could be delivered";
            setDelegateError(note);
            _ = try ap.append(.{ .system_note = .{ .text = note } });
            try store.updateSessionUsage(opts.session_id, total_in, total_out);
            return error.DelegateFailed;
        }
        if (!outcome.got_result) {
            const stderr = try compactDiagnostic(
                gpa,
                outcome.stderr_tail[0..outcome.stderr_len],
                512,
            );
            defer gpa.free(stderr);
            const note = try std.fmt.allocPrint(
                gpa,
                "claude code exited without a result (exit {d}){s}{s}",
                .{
                    outcome.exit_code,
                    if (stderr.len > 0) ": " else "",
                    stderr,
                },
            );
            defer gpa.free(note);
            setDelegateError(note);
            _ = try ap.append(.{ .system_note = .{ .text = note } });
            try store.updateSessionUsage(opts.session_id, total_in, total_out);
            return error.DelegateFailed;
        }
        if (outcome.result_is_error) {
            // An error result must never masquerade as an empty answer.
            const detail = if (outcome.result_error_len > 0)
                outcome.result_error[0..outcome.result_error_len]
            else if (outcome.final_text.items.len > 0)
                outcome.final_text.items
            else
                "no detail reported";
            const note = try claudeErrorNote(
                gpa,
                detail,
                outcome.stderr_tail[0..outcome.stderr_len],
            );
            defer gpa.free(note);
            setDelegateError(note);
            _ = try ap.append(.{ .system_note = .{ .text = note } });
            try store.updateSessionUsage(opts.session_id, total_in, total_out);
            return error.DelegateFailed;
        }

        fresh = false;
        if (!outcome.final_persisted) _ = try ap.append(.{ .assistant_msg = .{ .text = outcome.final_text.items } });
        final_text.clearRetainingCapacity();
        try final_text.appendSlice(gpa, outcome.final_text.items);

        // The live stdin pump already performed the atomic final queue close;
        // do not repeat it in the legacy multi-invocation fallback below.
        if (outcome.steering_finalized) break;

        // Round budget. `--max-turns` bounds the subprocess, not this loop;
        // without a ceiling here a steady stream of steers runs forever. The
        // check sits BEFORE the steer poll so an unconsumed steer stays queued
        // for the next turn instead of vanishing into a round that never runs.
        if (rounds >= opts.max_rounds) break;

        // Steers queued while the subprocess ran become follow-up rounds.
        // `try_close_steer` closes the same last-poll race as the native
        // provider loop; false guarantees another poll can take the winner.
        var steer_text: ?block.Input = if (opts.poll_steer) |poll|
            poll(opts.on_delta_ctx, gpa)
        else
            null;
        if (steer_text == null and !tryCloseSteering(opts)) {
            steer_text = if (opts.poll_steer) |poll| poll(opts.on_delta_ctx, gpa) else null;
        }
        if (steer_text) |text| {
            defer text.deinit(gpa);
            _ = try ap.append(.{ .steer = text });
            prompt.clearRetainingCapacity();
            try prompt.appendSlice(gpa, text.text);
            continue;
        }
        break;
    }

    publishPhase(opts, .finishing);
    try store.updateSessionUsage(opts.session_id, total_in, total_out);
    return .{
        .text = try gpa.dupe(u8, final_text.items),
        .rounds = rounds,
        .tokens_in = total_in,
        .tokens_out = total_out,
    };
}
