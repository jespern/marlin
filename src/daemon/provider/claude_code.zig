//! Guest-session adapter: `claudecode/<model>` turns run through the OFFICIAL
//! `claude` binary in headless stream-json mode. Not a wire dialect.
//!
//! Why a guest and not a model: subscription (Pro/Max) inference is only
//! sanctioned through Anthropic's own binary — subscription OAuth outside
//! Claude Code is rejected (and accounts restricted). The binary is the
//! agent (its tools, permissions, context). Marlin is the multiplexer:
//! persist stream-json as blocks, attach/interrupt/reboot, park their
//! permission prompts on our approval bar. Frozen adapter — do not chase
//! parity with the native loop (docs/ARCHITECTURE.md, Native vs guest).
//!
//!   - Seatbelt, network screening, Marlin tools/MCP, task/plan, L0/L1/L2
//!     do NOT reach inside the subprocess.
//!   - The approval bar DOES: mux UX, not harness policy. ccAutoAllow is
//!     fail-closed to ask; it is not native read_file enforcement.
//!
//! This module owns argv, session identity, and event decode; the spawn
//! driver currently lives in loop.zig (a remaining wall leak).

const std = @import("std");
const Effort = @import("../../core/effort.zig").Effort;

/// Env override for the binary; also the test seam for fixture scripts.
pub const binary_env = "MARLIN_CLAUDE_CODE_BIN";
pub const default_binary = "claude";

/// Per-server MCP tool timeout for marlin's own bridge. Claude Code aborts any
/// MCP call that is silent for 30 minutes and sends no progress token to keep
/// one alive, but approve and ask_user are silent precisely while the human
/// thinks. A week is "until answered" in practice, yet still finite should the
/// bridge ever wedge; it is scoped to this server, so the user's other MCP
/// servers keep Claude's default guard. (Verified against claude 2.1.300.)
pub const bridge_tool_timeout_ms: u64 = 7 * 24 * 60 * 60 * 1000;

pub fn binaryPath(environ: ?*const std.process.Environ.Map) []const u8 {
    const env = environ orelse return default_binary;
    const override = env.get(binary_env) orelse return default_binary;
    return if (override.len == 0) default_binary else override;
}

/// Claude Code's own permission posture for the delegated session.
pub const Permissions = enum { accept_edits, bypass, plan };

/// Wiring for the marlin permission bridge: instead of headless auto-deny,
/// Claude Code's permission prompts route over MCP to
/// `<marlin_exe> cc_approve --sid <sid>`, which asks the daemon.
pub const Bridge = struct {
    marlin_exe: []const u8,
    sid: u64,
    allow_tasks: bool = true,
    token: ?[]const u8 = null,
};

pub const ArgvOpts = struct {
    binary: []const u8,
    /// Model string after "claudecode/"; "default" omits --model.
    model: []const u8,
    session_uuid: []const u8,
    /// First turn creates the Claude Code session; later turns resume it.
    fresh: bool,
    permissions: Permissions,
    /// Non-null routes permission prompts to marlin's approval gate instead
    /// of the headless default (auto-deny). Ignored under .bypass, which
    /// never prompts at all.
    bridge: ?Bridge = null,
    /// Child tasks use their parent-facing round budget. Root sessions omit
    /// the flag and rely on Marlin's wall-clock/cancel supervision instead.
    max_turns: ?u32 = null,
    /// Marlin effort; `auto` omits `--effort`. Claude Code accepts
    /// low/medium/high/xhigh/max (`claude --help`).
    effort: Effort = .auto,
    /// The user's profile section, appended after Marlin's own instructions
    /// on every invocation. Empty = none.
    profile: []const u8 = "",
    /// Invocation-local filesystem policy. No vendor settings file is edited.
    project_settings: ?[]const u8 = null,
};

/// Marlin's standing guest instructions plus the user's profile, if any.
pub fn systemPromptAppend(arena: std.mem.Allocator, base: []const u8, profile: []const u8) ![]const u8 {
    if (profile.len == 0) return base;
    return std.mem.concat(arena, u8, &.{ base, "\n\n", profile });
}

/// Map Marlin effort onto Claude `--effort`. `auto` means omit the flag.
/// `none`/`minimal` have no CC equivalent and collapse to `low`.
pub fn effortFlag(effort: Effort) ?[]const u8 {
    return switch (effort.standard() orelse return null) {
        .auto => null,
        .none, .minimal, .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max => "max",
    };
}

pub fn buildArgv(arena: std.mem.Allocator, opts: ArgvOpts) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        opts.binary,
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        // Echo stdin messages so the turn driver can persist a steer only
        // after Claude Code has accepted it onto the live session.
        "--replay-user-messages",
        "--verbose",
        "--include-partial-messages",
        // Preserve Claude's own subagent hierarchy in stream-json. The
        // adapter consumes parent_tool_use_id for live activity; forwarded
        // child prose is never flattened into the parent's answer.
        "--forward-subagent-text",
    });
    if (!std.mem.eql(u8, opts.model, "default")) {
        if (opts.model.len == 0 or opts.model[0] == '-') return error.InvalidModel;
        for (opts.model) |c| if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return error.InvalidModel;
        try argv.appendSlice(arena, &.{ "--model", opts.model });
    }
    if (opts.fresh) {
        try argv.appendSlice(arena, &.{ "--session-id", opts.session_uuid });
    } else {
        try argv.appendSlice(arena, &.{ "--resume", opts.session_uuid });
    }
    // The marlin MCP server rides along whenever there is a bridge target:
    // beyond permission prompts it carries ask_user, the interactive
    // multiple-choice picker — wanted in EVERY permission mode, bypass
    // included. The system-prompt note is what makes the model reach for it.
    if (opts.bridge) |bridge| {
        const sid_arg = try std.fmt.allocPrint(arena, "{d}", .{bridge.sid});
        const bridge_args: []const []const u8 = if (bridge.allow_tasks)
            &.{ "cc_approve", "--sid", sid_arg }
        else
            &.{ "cc_approve", "--sid", sid_arg, "--no-tasks" };
        const mcp_config = if (bridge.token) |tok|
            try std.json.Stringify.valueAlloc(arena, .{
                .mcpServers = .{ .marlin = .{
                    .type = "stdio",
                    .command = bridge.marlin_exe,
                    .args = bridge_args,
                    .timeout = bridge_tool_timeout_ms,
                    .env = .{ .MARLIN_BRIDGE_TOKEN = tok },
                } },
            }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{
                .mcpServers = .{ .marlin = .{
                    .type = "stdio",
                    .command = bridge.marlin_exe,
                    .args = bridge_args,
                    .timeout = bridge_tool_timeout_ms,
                } },
            }, .{});
        try argv.appendSlice(arena, &.{
            "--mcp-config",           mcp_config,
            "--append-system-prompt", try systemPromptAppend(arena, @import("../../core/guest.zig").interactive_instructions, opts.profile),
        });
    }
    switch (opts.permissions) {
        .accept_edits => {
            if (opts.bridge != null) {
                // Bridge mode: default permissions, with every prompt routed
                // to marlin over MCP. acceptEdits would silently skip the
                // bridge for edits, losing outside-workspace protection.
                try argv.appendSlice(arena, &.{
                    "--permission-mode",        "default",
                    "--permission-prompt-tool", "mcp__marlin__approve",
                });
            } else {
                try argv.appendSlice(arena, &.{ "--permission-mode", "acceptEdits" });
            }
        },
        .bypass => try argv.append(arena, "--dangerously-skip-permissions"),
        .plan => try argv.appendSlice(arena, &.{ "--permission-mode", "plan" }),
    }
    if (opts.permissions == .accept_edits) {
        if (opts.project_settings) |settings| try argv.appendSlice(arena, &.{ "--settings", settings });
    }
    if (opts.max_turns) |limit| {
        try argv.appendSlice(arena, &.{
            "--max-turns",
            try std.fmt.allocPrint(arena, "{d}", .{limit}),
        });
    }
    if (opts.bridge == null) try argv.appendSlice(arena, &.{
        "--append-system-prompt", try systemPromptAppend(arena, @import("../../core/guest.zig").progress_instructions, opts.profile),
    });
    if (effortFlag(opts.effort)) |level| {
        try argv.appendSlice(arena, &.{ "--effort", level });
    }
    return argv.items;
}

/// Deterministic v4-shaped UUID from the marlin session id: the Claude Code
/// session identity needs no storage or migration — it is re-derivable after
/// any daemon restart, and --resume/--session-id take it from here.
pub fn sessionUuid(buf: *[36]u8, sid: u64) []const u8 {
    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("marlin-claude-code-session");
    hasher.update(std.mem.asBytes(&sid));
    hasher.final(&digest);
    var bytes: [16]u8 = digest[0..16].*;
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122 variant
    const hex = "0123456789abcdef";
    var out: usize = 0;
    for (bytes, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            buf[out] = '-';
            out += 1;
        }
        buf[out] = hex[b >> 4];
        buf[out + 1] = hex[b & 0xf];
        out += 2;
    }
    return buf[0..36];
}

// --------------------------------------------------------------- events --

pub const TaskNotification = struct {
    task_id: []const u8,
    tool_use_id: []const u8,
    summary: []const u8,
};

/// A replayed user message, unless it is Claude Code's own
/// `<task-notification>` envelope (see Event.replayed_task_notification).
fn replayedUser(text: []const u8) Event {
    return if (taskNotificationEnvelope(text)) |n| .{ .replayed_task_notification = n } else .{ .replayed_user = text };
}

/// The fields of a `<task-notification>…</task-notification>` message;
/// null for anything else.
pub fn taskNotificationEnvelope(text: []const u8) ?TaskNotification {
    const body = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, body, "<task-notification>")) return null;
    return .{
        .task_id = tagText(body, "task-id") orelse "",
        .tool_use_id = tagText(body, "tool-use-id") orelse "",
        .summary = tagText(body, "summary") orelse "background task finished",
    };
}

fn tagText(body: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open = "<" ++ tag ++ ">";
    const start = (std.mem.indexOf(u8, body, open) orelse return null) + open.len;
    const end = std.mem.indexOfPos(u8, body, start, "</" ++ tag ++ ">") orelse return null;
    return std.mem.trim(u8, body[start..end], " \t\r\n");
}

pub const Event = union(enum) {
    /// system/init: the Claude Code session is live.
    init,
    /// Incremental assistant prose from --include-partial-messages.
    text_delta: []const u8,
    /// Incremental thinking from --include-partial-messages.
    reasoning_delta: []const u8,
    /// Completed assistant text content block (progress commentary or final prose).
    text: []const u8,
    /// Completed prose emitted by a forwarded Claude subagent.
    child_output: struct {
        parent_tool_use_id: []const u8,
        text: []const u8,
    },
    /// Model reported on a forwarded Claude subagent message.
    child_model: struct {
        parent_tool_use_id: []const u8,
        model: []const u8,
    },
    /// Completed assistant thinking content block.
    reasoning: []const u8,
    /// Assistant tool_use content block.
    tool_use: struct {
        id: []const u8,
        name: []const u8,
        parent_tool_use_id: []const u8 = "",
        /// Re-stringified input object (arena-owned).
        input_json: []const u8,
    },
    /// Tool result echoed back to the model (flattened to text).
    tool_result: struct {
        tool_use_id: []const u8,
        parent_tool_use_id: []const u8 = "",
        text: []const u8,
        is_error: bool,
        /// Image content blocks (base64), kept as the result's attachments.
        images: []const ResultImage = &.{},
    },
    /// Claude Code's structured signal that paid usage credits are active.
    usage_credits: bool,
    /// The prompt size of a top-level model call (fresh input + cache reads
    /// + cache writes): what the session's context window holds now.
    context_used: struct { model: []const u8, tokens: u64 },
    /// From a result's modelUsage: a model's context window. Results list
    /// every model the invocation used, subagents and helpers included.
    context_window: struct { model: []const u8, tokens: u64 },
    /// system/compact_boundary: Claude Code compacted its context, on
    /// /compact ("manual") or near its limit ("auto").
    compacted: struct { trigger: []const u8, pre_tokens: u64, post_tokens: ?u64 },
    /// system/background_tasks_changed: the authoritative open-task list.
    /// After a `result`, a non-empty list means the run is parked waiting
    /// for these to finish (it emits another result when they do).
    background_tasks: []const BackgroundTask,
    /// system/task_notification: a background task finished.
    task_notification: TaskNotification,
    /// system/task_started: links Claude's durable background-task id to the
    /// tool-use id used by forwarded subagent events.
    task_started: struct {
        task_id: []const u8,
        tool_use_id: []const u8,
        parent_task_id: []const u8,
        task_type: []const u8,
        description: []const u8,
        is_backgrounded: bool,
    },
    /// A root user message replayed from stream-json stdin.
    replayed_user: []const u8,
    /// A `<task-notification>` envelope Claude Code wrote into the
    /// conversation as a user message when a background task finished. It
    /// echoes system/task_notification; it is not the user's input.
    replayed_task_notification: TaskNotification,
    /// Terminal event: the turn's outcome and usage.
    result: struct {
        text: []const u8,
        is_error: bool,
        /// Joined `errors` array (e.g. "No conversation found with session
        /// ID: …"); empty on success.
        error_text: []const u8,
        /// Billed input for the whole invocation: fresh + cache reads +
        /// cache writes (each priced differently — the splits are below).
        tokens_in: u64,
        tokens_out: u64,
        cached_tokens: u64,
        cache_write_tokens: u64,
    },
};

pub const BackgroundTask = struct {
    task_id: []const u8,
    run_id: []const u8 = "",
    task_type: []const u8 = "",
    description: []const u8 = "",
};

/// Decode one stream-json line into zero or more events (an assistant
/// message carries several content blocks). Event payloads are arena-owned.
/// Unknown/irrelevant lines decode to nothing — the stream format grows.
pub fn decodeLine(
    arena: std.mem.Allocator,
    line: []const u8,
    out: *std.ArrayList(Event),
) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return error.BadLine;
    const root = switch (parsed) {
        .object => |o| o,
        else => return error.BadLine,
    };
    const t = strField(root, "type") orelse return error.BadLine;

    if (std.mem.eql(u8, t, "system")) {
        const st = strField(root, "subtype") orelse return;
        if (std.mem.eql(u8, st, "init")) {
            try out.append(arena, .init);
        } else if (std.mem.eql(u8, st, "compact_boundary")) {
            const meta: ?std.json.ObjectMap = if (root.get("compact_metadata")) |m| if (m == .object) m.object else null else null;
            try out.append(arena, .{ .compacted = .{
                .trigger = if (meta) |m| strField(m, "trigger") orelse "" else "",
                .pre_tokens = if (meta) |m| uintField(m, "pre_tokens") orelse 0 else 0,
                .post_tokens = if (meta) |m| uintField(m, "post_tokens") else null,
            } });
        } else if (std.mem.eql(u8, st, "background_tasks_changed")) {
            const tasks: []const std.json.Value = if (root.get("tasks")) |v| switch (v) {
                .array => |a| a.items,
                else => &.{},
            } else &.{};
            const decoded = try arena.alloc(BackgroundTask, tasks.len);
            for (tasks, decoded) |task, *copy| copy.* = if (task == .object) .{
                .task_id = strField(task.object, "task_id") orelse "",
                .run_id = strField(task.object, "run_id") orelse "",
                .task_type = strField(task.object, "task_type") orelse "",
                .description = strField(task.object, "description") orelse "",
            } else .{ .task_id = "" };
            try out.append(arena, .{ .background_tasks = decoded });
        } else if (std.mem.eql(u8, st, "task_notification")) {
            try out.append(arena, .{ .task_notification = .{
                .task_id = strField(root, "task_id") orelse "",
                .tool_use_id = strField(root, "tool_use_id") orelse "",
                .summary = strField(root, "summary") orelse "background task finished",
            } });
        } else if (std.mem.eql(u8, st, "task_started")) {
            try out.append(arena, .{ .task_started = .{
                .task_id = strField(root, "task_id") orelse "",
                .tool_use_id = strField(root, "tool_use_id") orelse "",
                .parent_task_id = strField(root, "parent_task_id") orelse "",
                .task_type = strField(root, "task_type") orelse "",
                .description = strField(root, "description") orelse "",
                .is_backgrounded = boolField(root, "is_backgrounded") orelse false,
            } });
        }
        return;
    }
    if (std.mem.eql(u8, t, "assistant")) {
        const parent_tool_use_id = strField(root, "parent_tool_use_id") orelse "";
        const content = messageContent(root) orelse return;
        for (content) |item| {
            if (item != .object) continue;
            const bt = strField(item.object, "type") orelse continue;
            if (std.mem.eql(u8, bt, "text")) {
                const text = strField(item.object, "text") orelse continue;
                if (text.len == 0) continue;
                if (parent_tool_use_id.len > 0)
                    try out.append(arena, .{ .child_output = .{
                        .parent_tool_use_id = parent_tool_use_id,
                        .text = text,
                    } })
                else
                    try out.append(arena, .{ .text = text });
            } else if (std.mem.eql(u8, bt, "thinking")) {
                if (parent_tool_use_id.len > 0) continue;
                const text = strField(item.object, "thinking") orelse continue;
                if (text.len > 0) try out.append(arena, .{ .reasoning = text });
            } else if (std.mem.eql(u8, bt, "tool_use")) {
                const input = item.object.get("input") orelse std.json.Value{ .null = {} };
                try out.append(arena, .{ .tool_use = .{
                    .id = strField(item.object, "id") orelse "",
                    .name = strField(item.object, "name") orelse "",
                    .parent_tool_use_id = parent_tool_use_id,
                    .input_json = try stringifyValue(arena, input),
                } });
            }
        }
        if (parent_tool_use_id.len > 0) if (messageModel(root)) |model|
            try out.append(arena, .{ .child_model = .{
                .parent_tool_use_id = parent_tool_use_id,
                .model = model,
            } });
        if (parent_tool_use_id.len == 0) if (messageUsage(root)) |usage| {
            try out.append(arena, .{ .context_used = .{
                .model = messageModel(root) orelse "",
                .tokens = (uintField(usage, "input_tokens") orelse 0) +
                    (uintField(usage, "cache_read_input_tokens") orelse 0) +
                    (uintField(usage, "cache_creation_input_tokens") orelse 0),
            } });
        };
        return;
    }
    if (std.mem.eql(u8, t, "stream_event")) {
        const parent_tool_use_id: []const u8 = strField(root, "parent_tool_use_id") orelse "";
        if (parent_tool_use_id.len > 0) return;
        const event = root.get("event") orelse return;
        if (event != .object) return;
        if (!std.mem.eql(u8, strField(event.object, "type") orelse "", "content_block_delta")) return;
        const delta = event.object.get("delta") orelse return;
        if (delta != .object) return;
        const dt = strField(delta.object, "type") orelse return;
        if (std.mem.eql(u8, dt, "text_delta")) {
            const text = strField(delta.object, "text") orelse return;
            if (text.len > 0) try out.append(arena, .{ .text_delta = text });
        } else if (std.mem.eql(u8, dt, "thinking_delta")) {
            const text = strField(delta.object, "thinking") orelse return;
            if (text.len > 0) try out.append(arena, .{ .reasoning_delta = text });
        }
        return;
    }
    if (std.mem.eql(u8, t, "user")) {
        const parent_tool_use_id = strField(root, "parent_tool_use_id") orelse "";
        const replay = parent_tool_use_id.len == 0 and (boolField(root, "isReplay") orelse false);
        // A slash command (/compact) is echoed as its output, a plain string:
        // still the replay that tells Marlin the message was taken.
        if (replay) if (messageString(root)) |text| {
            try out.append(arena, replayedUser(text));
            return;
        };
        const content = messageContent(root) orelse return;
        if (replay) {
            for (content) |item| {
                if (item != .object) continue;
                if (!std.mem.eql(u8, strField(item.object, "type") orelse "", "text")) continue;
                if (strField(item.object, "text")) |text| try out.append(arena, replayedUser(text));
            }
        }
        var first_result: ?usize = null;
        var result_count: usize = 0;
        for (content) |item| {
            if (item != .object) continue;
            const bt = strField(item.object, "type") orelse continue;
            if (!std.mem.eql(u8, bt, "tool_result")) continue;
            try out.append(arena, .{ .tool_result = .{
                .tool_use_id = strField(item.object, "tool_use_id") orelse "",
                .parent_tool_use_id = parent_tool_use_id,
                .text = try flattenContent(arena, item.object.get("content")),
                .is_error = boolField(item.object, "is_error") orelse false,
                .images = try contentImages(arena, item.object.get("content")),
            } });
            if (first_result == null) first_result = out.items.len - 1;
            result_count += 1;
        }
        // The event-level toolUseResult describes ONE result; only adopt it
        // when the mapping is unambiguous, and never over an error text.
        if (result_count == 1) {
            const tr = &out.items[first_result.?].tool_result;
            if (!tr.is_error) {
                if (diffFromToolUseResult(arena, root)) |diff| tr.text = diff;
            }
        }
        return;
    }
    if (std.mem.eql(u8, t, "rate_limit_event")) {
        const info = root.get("rate_limit_info") orelse return;
        if (info != .object) return;
        const overage_in_use = boolField(info.object, "overageInUse");
        const using_overage = boolField(info.object, "isUsingOverage");
        if (overage_in_use == null and using_overage == null) return;
        try out.append(arena, .{
            .usage_credits = (overage_in_use orelse false) or (using_overage orelse false),
        });
        return;
    }
    if (std.mem.eql(u8, t, "result")) {
        if (root.get("modelUsage")) |models| if (models == .object) {
            var it = models.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                const window = uintField(entry.value_ptr.object, "contextWindow") orelse continue;
                try out.append(arena, .{ .context_window = .{ .model = entry.key_ptr.*, .tokens = window } });
            }
        };
        var tokens_in: u64 = 0;
        var tokens_out: u64 = 0;
        var cached: u64 = 0;
        var cache_write: u64 = 0;
        if (root.get("usage")) |u| if (u == .object) {
            tokens_in = uintField(u.object, "input_tokens") orelse 0;
            tokens_out = uintField(u.object, "output_tokens") orelse 0;
            cached = uintField(u.object, "cache_read_input_tokens") orelse 0;
            cache_write = uintField(u.object, "cache_creation_input_tokens") orelse 0;
        };
        const subtype = strField(root, "subtype") orelse "";
        var error_text: std.ArrayList(u8) = .empty;
        if (root.get("errors")) |errs| if (errs == .array) {
            for (errs.array.items) |item| {
                if (item != .string) continue;
                if (error_text.items.len > 0) try error_text.appendSlice(arena, "; ");
                try error_text.appendSlice(arena, item.string);
            }
        };
        try out.append(arena, .{
            .result = .{
                .text = strField(root, "result") orelse "",
                // Trust either error signal: an auth failure (logged-out claude,
                // observed live) reports subtype "success" WITH is_error true.
                .is_error = !std.mem.eql(u8, subtype, "success") or
                    (boolField(root, "is_error") orelse false),
                .error_text = error_text.items,
                .tokens_in = tokens_in +| cached +| cache_write,
                .tokens_out = tokens_out,
                .cached_tokens = cached,
                .cache_write_tokens = cache_write,
            },
        });
        return;
    }
    // Unknown types are forward-compatible and ignored.
}

fn messageModel(root: std.json.ObjectMap) ?[]const u8 {
    const msg = root.get("message") orelse return null;
    if (msg != .object) return null;
    const model = strField(msg.object, "model") orelse return null;
    return if (model.len > 0) model else null;
}

fn messageUsage(root: std.json.ObjectMap) ?std.json.ObjectMap {
    const msg = root.get("message") orelse return null;
    if (msg != .object) return null;
    const usage = msg.object.get("usage") orelse return null;
    return if (usage == .object) usage.object else null;
}

fn messageString(root: std.json.ObjectMap) ?[]const u8 {
    const msg = root.get("message") orelse return null;
    if (msg != .object) return null;
    const content = msg.object.get("content") orelse return null;
    return if (content == .string) content.string else null;
}

fn messageContent(root: std.json.ObjectMap) ?[]std.json.Value {
    const msg = root.get("message") orelse return null;
    if (msg != .object) return null;
    const content = msg.object.get("content") orelse return null;
    return if (content == .array) content.array.items else null;
}

/// Claude Code attaches rich tool metadata to the EVENT, not to the
/// model-facing content: for Edit/Write/MultiEdit its `structuredPatch`
/// carries the hunks CC's own UI renders as a diff, while `message.content`
/// only says "The file … has been updated successfully". Reconstruct that
/// change in the NATIVE file tools' dialect — "<verb> … in <path>" intro plus
/// bare @@ hunks, no ---/+++ headers — so every client treats guest edits
/// exactly like native ones (collapse-stop, authored-diff line cap, language
/// sniffing from the intro path). The field is undocumented CC internals, and
/// even its NAME differs by surface: `tool_use_result` on -p stream-json
/// stdout (what we read), `toolUseResult` in the on-disk session transcripts.
/// Accept both; ANY shape surprise returns null and the caller keeps the
/// flat text (fail soft, never error).
fn diffFromToolUseResult(arena: std.mem.Allocator, root: std.json.ObjectMap) ?[]const u8 {
    const tur = root.get("tool_use_result") orelse root.get("toolUseResult") orelse return null;
    if (tur != .object) return null;
    const path = strField(tur.object, "filePath") orelse return null;
    const patch = tur.object.get("structuredPatch") orelse return null;
    if (patch != .array) return null;
    if (patch.array.items.len > 0)
        return hunkDiff(arena, path, strField(tur.object, "originalFile"), patch.array.items);
    // Write creating a new file carries no hunks, only the content; render
    // the same all-additions preview the native write tool produces.
    const kind = strField(tur.object, "type") orelse return null;
    if (!std.mem.eql(u8, kind, "create")) return null;
    const content = strField(tur.object, "content") orelse return null;
    return creationDiff(arena, path, content);
}

fn hunkDiff(
    arena: std.mem.Allocator,
    path: []const u8,
    original: ?[]const u8,
    hunks: []const std.json.Value,
) ?[]const u8 {
    var acc: std.Io.Writer.Allocating = .init(arena);
    const w = &acc.writer;
    w.print("edited {d} hunk{s} in {s}\n", .{
        hunks.len,
        if (hunks.len == 1) "" else "s",
        path,
    }) catch return null;
    for (hunks) |hunk_value| {
        if (hunk_value != .object) return null;
        const hunk = hunk_value.object;
        const old_start = uintField(hunk, "oldStart") orelse return null;
        const old_lines = uintField(hunk, "oldLines") orelse return null;
        const new_start = uintField(hunk, "newStart") orelse return null;
        const new_lines = uintField(hunk, "newLines") orelse return null;
        const lines = hunk.get("lines") orelse return null;
        if (lines != .array) return null;
        w.print("@@ -{d},{d} +{d},{d} @@", .{ old_start, old_lines, new_start, new_lines }) catch return null;
        if (original) |orig| {
            const ctx = enclosingDeclaration(orig, old_start, leadingContextLines(lines.array.items));
            if (ctx.len > 0) w.print(" {s}", .{ctx[0..@min(ctx.len, 60)]}) catch return null;
        }
        w.print("\n", .{}) catch return null;
        for (lines.array.items) |line_value| {
            if (line_value != .string) return null;
            w.print("{s}\n", .{line_value.string}) catch return null;
        }
    }
    const text = acc.toOwnedSlice() catch return null;
    return std.mem.trimEnd(u8, text, "\n");
}

/// Hunk-header context, matching the native unifiedDiff (git's -p
/// heuristic): the nearest line at column 0 starting with a letter or
/// underscore, at or above the hunk's first CHANGED line — the hunk's own
/// leading context lines count as candidates, hence the offset.
fn enclosingDeclaration(original: []const u8, old_start: u64, leading_context: usize) []const u8 {
    if (old_start == 0) return "";
    const last_candidate = old_start - 1 + leading_context;
    var declaration: []const u8 = "";
    var line_no: u64 = 1;
    var it = std.mem.splitScalar(u8, original, '\n');
    while (it.next()) |line| : (line_no += 1) {
        if (line_no > last_candidate) break;
        if (line.len > 0 and (std.ascii.isAlphabetic(line[0]) or line[0] == '_')) declaration = line;
    }
    return declaration;
}

fn leadingContextLines(lines: []const std.json.Value) usize {
    var count: usize = 0;
    for (lines) |line_value| {
        if (line_value != .string or !std.mem.startsWith(u8, line_value.string, " ")) break;
        count += 1;
    }
    return count;
}

/// Same shape and cap as the native write tool's creation preview.
const creation_preview_lines = 40;

fn creationDiff(arena: std.mem.Allocator, path: []const u8, content: []const u8) ?[]const u8 {
    var total: usize = std.mem.count(u8, content, "\n");
    if (content.len > 0 and content[content.len - 1] != '\n') total += 1;
    if (total == 0) return null;
    var acc: std.Io.Writer.Allocating = .init(arena);
    const w = &acc.writer;
    w.print("created {s} ({d} bytes)\n@@ -0,0 +1,{d} @@\n", .{ path, content.len, total }) catch return null;
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (shown == total or shown == creation_preview_lines) break;
        w.print("+{s}\n", .{line}) catch return null;
        shown += 1;
    }
    if (total > shown) {
        w.print("… {d} more new lines\n", .{total - shown}) catch return null;
    }
    const text = acc.toOwnedSlice() catch return null;
    return std.mem.trimEnd(u8, text, "\n");
}

pub const ResultImage = struct { media_type: []const u8, data_base64: []const u8 };

/// Image blocks in tool_result content: Anthropic's {"type":"image","source":
/// {"type":"base64","media_type","data"}} and MCP's {"type":"image","data",
/// "mimeType"}, as an MCP tool's result may echo either.
pub fn contentImages(arena: std.mem.Allocator, value: ?std.json.Value) ![]const ResultImage {
    const v = value orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList(ResultImage) = .empty;
    for (v.array.items) |item| {
        if (item != .object) continue;
        if (!std.mem.eql(u8, strField(item.object, "type") orelse "", "image")) continue;
        if (item.object.get("source")) |source| {
            if (source != .object) continue;
            if (!std.mem.eql(u8, strField(source.object, "type") orelse "", "base64")) continue;
            const media_type = strField(source.object, "media_type") orelse continue;
            const data = strField(source.object, "data") orelse continue;
            try out.append(arena, .{ .media_type = media_type, .data_base64 = data });
        } else {
            const media_type = strField(item.object, "mimeType") orelse continue;
            const data = strField(item.object, "data") orelse continue;
            try out.append(arena, .{ .media_type = media_type, .data_base64 = data });
        }
    }
    return out.items;
}

/// tool_result content is a string or an array of text blocks; flatten.
fn flattenContent(arena: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    const v = value orelse return "";
    switch (v) {
        .string => |s| return s,
        .array => |items| {
            var acc: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                if (item != .object) continue;
                const text = strField(item.object, "text") orelse continue;
                if (acc.items.len > 0) try acc.append(arena, '\n');
                try acc.appendSlice(arena, text);
            }
            return acc.items;
        },
        else => return "",
    }
}

fn stringifyValue(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    if (value == .null) return "{}";
    var aw: std.Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &aw.writer };
    try stringify.write(value);
    return aw.toOwnedSlice();
}

fn strField(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = map.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolField(map: std.json.ObjectMap, key: []const u8) ?bool {
    const v = map.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn uintField(map: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = map.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

// ---------------------------------------------------------------- tests --
