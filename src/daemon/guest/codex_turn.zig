//! GUEST turn: Codex. Drives `codex app-server` over its JSON-RPC stdio
//! protocol using the user's existing ChatGPT login, persists items as
//! blocks, and refuses API-key billing. Same wall as claude_code_turn.zig:
//! loop.zig is the native agent turn; this file hosts a vendor agent.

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
const project_permissions = @import("../project_permissions.zig");
const Appender = loop.Appender;
const RunOpts = loop.RunOpts;
const TurnResult = loop.TurnResult;
const OtelGuest = loop.OtelGuest;
const cancelled = loop.cancelled;
const effectiveApprovalMode = loop.effectiveApprovalMode;
const nowMs = loop.nowMs;
const publishPhase = loop.publishPhase;
const resolveGuestApproval = loop.resolveGuestApproval;
const tryCloseSteering = loop.tryCloseSteering;

const shared = @import("shared.zig");
const show_image = @import("../tools/show_image.zig");
const kept_mod = @import("kept.zig");
const Kept = kept_mod.Kept;
const guest_activity = @import("activity.zig");
const compactDiagnostic = @import("claude_code_turn.zig").compactDiagnostic;
const compactionNote = @import("claude_code_turn.zig").compactionNote;
const setDelegateError = shared.setDelegateError;
const lastDelegateErrorNote = shared.lastDelegateErrorNote;
const putEnvDefault = shared.putEnvDefault;
const CcWatcher = shared.CcWatcher;
const CcStderrDrain = shared.CcStderrDrain;

const codex_line_bytes: usize = 4 * 1024 * 1024;
const max_recovery_attempts: u32 = 2;
const recovery_prompt = "Continue the interrupted task from the current saved state. Check what has already completed and do not repeat completed actions. If an action's outcome is uncertain, verify it before trying it again.";

pub const TurnFailure = struct {
    text: []const u8,
    recoverable: bool,
};

/// Only terminal vendor failures permit continuation. An RPC rejection or a
/// lost process does not establish whether its turn is still executing.
pub fn turnFailure(arena: std.mem.Allocator, value: std.json.Value) !TurnFailure {
    var message = codex.strField(value, "message") orelse "Codex turn failed without an explanation";
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, message, .{})) |decoded| {
        message = codex.strField(decoded, "detail") orelse codex.strField(decoded, "message") orelse message;
    } else |_| {}
    const info = codex.field(value, "codexErrorInfo");
    var kind: []const u8 = "other";
    var status: ?i64 = null;
    if (info) |entry| switch (entry) {
        .string => |name| kind = name,
        .object => |object| {
            if (object.count() == 1) {
                kind = object.keys()[0];
                status = codex.intField(object.values()[0], "httpStatusCode");
            }
        },
        else => {},
    };
    var recoverable = std.mem.eql(u8, kind, "serverOverloaded") or std.mem.eql(u8, kind, "internalServerError");
    for ([_][]const u8{ "httpConnectionFailed", "responseStreamConnectionFailed", "responseStreamDisconnected", "responseTooManyFailedAttempts" }) |name| {
        if (std.mem.eql(u8, kind, name)) recoverable = if (status) |code| code == 408 or (code >= 500 and code <= 599) else true;
    }
    // Observed backend failure: Codex labels this opaque rejection "other";
    // continuing the same thread succeeds. Explicit badRequest/auth/policy
    // errors remain terminal, even if their prose happens to look similar.
    if (std.mem.eql(u8, kind, "other") and std.mem.eql(u8, message, "Bad Request")) recoverable = true;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, message);
    if (!std.mem.eql(u8, kind, "other")) try text.print(arena, " (Codex: {s})", .{kind});
    if (status) |code| try text.print(arena, " (HTTP {d})", .{code});
    const details = codex.strField(value, "additionalDetails") orelse "";
    if (details.len > 0 and !std.mem.eql(u8, details, message)) try text.print(arena, ": {s}", .{details});
    if (details.len == 0 and std.mem.eql(u8, kind, "other") and std.mem.eql(u8, message, "Bad Request"))
        try text.appendSlice(arena, " (the backend supplied no further explanation)");
    if (status == 401 or guest_auth.isAuthFailure(text.items))
        return .{ .text = guest_auth.loginRequiredNote(.codex), .recoverable = false };
    return .{ .text = text.items, .recoverable = recoverable };
}

fn codexWriteLine(writer: *Io.Writer, line: []const u8) !void {
    try writer.writeAll(line);
    try writer.writeByte('\n');
    try writer.flush();
}

/// How long a closed stdin gets to end the app-server on its own before the
/// process group is signalled. Codex exits in tens of milliseconds once its
/// stdio closes; the margin only covers a slow flush.
const codex_shutdown_grace_ms: u32 = 1000;

/// The `-c otel.*` overrides for this turn, or null to leave Codex's own
/// `[otel]` configuration alone — which is what happens whenever the operator
/// already named a collector there. Marlin's override merges with (not
/// replaces) that config per key, so retargeting the endpoint would send the
/// operator's Authorization header to Marlin's collector instead.
pub fn otelOverrides(guest: ?OtelGuest, codex_config_names_collector: bool) ?codex.Otel {
    if (guest == null or codex_config_names_collector) return null;
    return .{
        .base_endpoint = guest.?.base_endpoint,
        .traces_endpoint = guest.?.traces_endpoint,
        .headers = guest.?.headers,
        .capture_content = guest.?.capture_content,
    };
}

/// Idempotent child teardown: the happy-path defer and the error-path
/// diagnostics (which must join the stderr drain BEFORE reading its tail)
/// share one implementation. The app-server is per turn, so teardown closes
/// its stdin first and waits briefly: Codex flushes its OTEL batch processors
/// on the clean exit path, and a signal — which is what this used to send
/// immediately — throws those spans away (observed live: an entire session of
/// guest telemetry lost to SIGTERM, nothing reaching the collector). Only a
/// server that ignores the closed stdin gets the group kill.
const CodexTeardown = struct {
    io: Io,
    watcher: *CcWatcher,
    watcher_thread: ?std.Thread,
    drain_thread: ?std.Thread,
    child: ?*std.process.Child,
    /// A kept app-server: its keeper reaps it (the turn removes its journal).
    kept: ?*Kept = null,
    group: std.process.Child.Id,
    done: bool = false,

    fn run(self: *CodexTeardown) void {
        if (self.done) return;
        self.done = true;
        self.watcher.done.store(true, .release);
        if (self.watcher_thread) |t| t.join();
        if (self.kept) |k| {
            k.closeStdin();
            if (!k.waitExit(codex_shutdown_grace_ms)) _ = k.terminate(0);
            return;
        }
        const child = self.child.?;
        if (process_io.closeStdinAndReap(child, self.io, codex_shutdown_grace_ms)) {
            if (self.drain_thread) |thread| thread.join();
            process_io.releaseReapedChild(child, self.io);
        } else {
            // Still running (or not ours to wait on): owned descendants must
            // not outlive the turn, so reap the whole group now. `wait` also
            // releases the pipes, so the drain joins before it runs.
            process_io.terminateProcessGroup(self.io, self.group, 0);
            if (self.drain_thread) |thread| thread.join();
            _ = child.wait(self.io) catch {};
        }
    }
};

/// The app-server died mid-conversation: say so durably, with its last
/// stderr — the only evidence there is.
fn noteCodexServerExit(gpa: std.mem.Allocator, ap: *Appender, stderr_tail: []const u8) void {
    var note_buf: [768]u8 = undefined;
    var note: []const u8 = "codex app-server exited mid-turn with no stderr output";
    if (compactDiagnostic(gpa, stderr_tail, 512)) |compact| {
        defer gpa.free(compact);
        if (compact.len > 0)
            note = std.fmt.bufPrint(&note_buf, "codex app-server exited mid-turn (stderr: {s})", .{compact}) catch note;
        setDelegateError(note);
        _ = ap.append(.{ .system_note = .{ .text = note } }) catch {};
        return;
    } else |_| {}
    setDelegateError(note);
    _ = ap.append(.{ .system_note = .{ .text = note } }) catch {};
}

fn codexWriteValue(arena: std.mem.Allocator, writer: *Io.Writer, value: anytype) !void {
    const encoded = try std.json.Stringify.valueAlloc(arena, value, .{});
    try codexWriteLine(writer, encoded);
}

/// One app-server request. The W3C context is omitted entirely when Marlin is
/// not exporting, so an untraced turn puts exactly the old bytes on the wire.
/// `pub` so the sibling test can pin both wire shapes.
pub fn codexRequest(
    arena: std.mem.Allocator,
    writer: *Io.Writer,
    comptime method: []const u8,
    id: i64,
    trace: ?codex.Trace,
    params: anytype,
) !void {
    if (trace) |wire_trace| {
        try codexWriteValue(arena, writer, .{
            .method = method,
            .id = id,
            .trace = wire_trace,
            .params = params,
        });
    } else {
        try codexWriteValue(arena, writer, .{
            .method = method,
            .id = id,
            .params = params,
        });
    }
}

fn codexWaitResponse(
    arena: std.mem.Allocator,
    reader: *Io.Reader,
    request_id: i64,
) !codex.Response {
    // Even metadata and notifications can exceed the reader's fixed buffer.
    // Keep the guest event limit and distinguish overflow from a dead peer.
    // Arena-owned, deliberately not deinited: the decoded Response may
    // reference these bytes, which therefore live until the turn arena does.
    var acc: std.ArrayList(u8) = .empty;
    while (true) {
        const line = shared.takeEventLine(reader, arena, &acc, shared.max_event_line_bytes) catch |err| switch (err) {
            error.LineTooLong => return error.CodexEventLineTooLong,
            error.ReadFailed => return error.CodexAppServerExited,
            error.OutOfMemory => return error.OutOfMemory,
        } orelse return error.CodexAppServerExited;
        const inbound = codex.decodeLine(arena, line) catch continue;
        switch (inbound) {
            .response => |response| if (response.id == request_id) return response,
            else => {},
        }
    }
}

fn codexRpcError(arena: std.mem.Allocator, response: codex.Response) ?[]const u8 {
    const value = response.err orelse return null;
    if (codex.strField(value, "message")) |message|
        return if (guest_auth.isAuthFailure(message)) guest_auth.loginRequiredNote(.codex) else message;
    return codex.stringify(arena, value) catch "app-server request failed";
}

fn codexToolName(arena: std.mem.Allocator, item: std.json.Value) !?[]const u8 {
    const kind = codex.strField(item, "type") orelse return null;
    if (std.mem.eql(u8, kind, "commandExecution")) return "Bash";
    if (std.mem.eql(u8, kind, "fileChange")) return "Edit";
    if (std.mem.eql(u8, kind, "webSearch")) return "WebSearch";
    if (std.mem.eql(u8, kind, "imageView")) return "ImageView";
    if (std.mem.eql(u8, kind, "imageGeneration")) return "ImageGeneration";
    if (std.mem.eql(u8, kind, "sleep")) return "Sleep";
    if (std.mem.eql(u8, kind, "mcpToolCall")) {
        return try std.fmt.allocPrint(arena, "MCP {s}/{s}", .{
            codex.strField(item, "server") orelse "server",
            codex.strField(item, "tool") orelse "tool",
        });
    }
    if (std.mem.eql(u8, kind, "dynamicToolCall") or
        std.mem.eql(u8, kind, "collabAgentToolCall"))
    {
        return codex.strField(item, "tool") orelse kind;
    }
    return null;
}

pub fn codexToolBody(arena: std.mem.Allocator, item: std.json.Value) ![]const u8 {
    const kind = codex.strField(item, "type") orelse return codex.stringify(arena, item);
    if (std.mem.eql(u8, kind, "commandExecution"))
        return codex.strField(item, "aggregatedOutput") orelse "";
    if (std.mem.eql(u8, kind, "fileChange")) {
        const changes = codex.field(item, "changes") orelse return "file change completed";
        if (changes != .array) return "file change completed";
        var joined: std.ArrayList(u8) = .empty;
        for (changes.array.items) |change| {
            const diff = codex.strField(change, "diff") orelse continue;
            const path = codex.strField(change, "path") orelse "unknown file";
            const change_kind = codex.field(change, "kind") orelse .null;
            const action = codex.strField(change_kind, "type") orelse "update";
            const added = std.mem.eql(u8, action, "add");
            const deleted = std.mem.eql(u8, action, "delete");
            const destination = codex.strField(change_kind, "move_path") orelse path;
            if (joined.items.len > 0) try joined.append(arena, '\n');
            try joined.print(arena, "--- {s}\n+++ {s}\n", .{
                if (added) "/dev/null" else path,
                if (deleted) "/dev/null" else destination,
            });
            // Add/delete events contain file contents, not unified diffs.
            if (added or deleted) {
                const count = if (diff.len == 0) 0 else std.mem.count(u8, diff, "\n") + @intFromBool(!std.mem.endsWith(u8, diff, "\n"));
                try joined.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{
                    @as(usize, if (deleted and count > 0) 1 else 0),
                    if (deleted) count else 0,
                    @as(usize, if (added and count > 0) 1 else 0),
                    if (added) count else 0,
                });
                var it = std.mem.splitScalar(u8, diff, '\n');
                while (it.next()) |line| {
                    if (line.len == 0 and it.index == null) break;
                    try joined.print(arena, "{c}{s}\n", .{ @as(u8, if (added) '+' else '-'), line });
                }
            } else {
                try joined.appendSlice(arena, diff);
                if (!std.mem.endsWith(u8, diff, "\n")) try joined.append(arena, '\n');
            }
        }
        return if (joined.items.len > 0) joined.items else "file change completed";
    }
    if (codex.field(item, "result")) |result| {
        if (result != .null) return codex.stringify(arena, result);
    }
    if (codex.field(item, "error")) |err_value| {
        if (codex.strField(err_value, "message")) |message| return message;
        if (err_value == .string) return err_value.string;
        if (err_value != .null) return codex.stringify(arena, err_value);
    }
    if (codex.field(item, "result") != null) return "";
    return codex.stringify(arena, item);
}

/// The MCP content blocks of a finished mcpToolCall: result.content.
fn mcpResultContent(item: std.json.Value) ?std.json.Value {
    const kind = codex.strField(item, "type") orelse return null;
    if (!std.mem.eql(u8, kind, "mcpToolCall")) return null;
    const result = codex.field(item, "result") orelse return null;
    if (result != .object) return null;
    return result.object.get("content");
}

pub fn mcpResultImages(arena: std.mem.Allocator, item: std.json.Value) ![]const claude_code.ResultImage {
    return claude_code.contentImages(arena, mcpResultContent(item));
}

/// The text blocks of an MCP result, joined by newlines.
pub fn mcpResultText(arena: std.mem.Allocator, item: std.json.Value) ![]const u8 {
    const content = mcpResultContent(item) orelse return "";
    if (content != .array) return "";
    var joined: std.ArrayList(u8) = .empty;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = part.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const text = part.object.get("text") orelse continue;
        if (text != .string) continue;
        if (joined.items.len > 0) try joined.append(arena, '\n');
        try joined.appendSlice(arena, text.string);
    }
    return joined.items;
}

fn codexStatus(item: std.json.Value) block.ToolStatus {
    const status = codex.strField(item, "status") orelse return .ok;
    return if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "declined")) .err else .ok;
}

fn codexActivityKind(item: std.json.Value) proto.GuestActivityKind {
    const kind = codex.strField(item, "type") orelse "";
    if (std.mem.eql(u8, kind, "commandExecution") or std.mem.eql(u8, kind, "sleep")) return .process;
    return .tool;
}

fn codexActivityDetail(arena: std.mem.Allocator, item: std.json.Value) ![]const u8 {
    inline for (.{ "description", "prompt", "query", "path" }) |key| {
        if (codex.strField(item, key)) |value| if (value.len > 0) return value;
    }
    if (codex.field(item, "command")) |command|
        return if (command == .string) command.string else codex.stringify(arena, command);
    if (codex.field(item, "arguments")) |args| return codex.stringify(arena, args);
    if (codex.strField(item, "cwd")) |cwd| return cwd;
    return "";
}

fn codexActivityParent(item: std.json.Value) []const u8 {
    return codex.strField(item, "parentId") orelse
        codex.strField(item, "parentItemId") orelse
        codex.strField(item, "parent_item_id") orelse "";
}

pub fn isPrimaryCodexThread(params: std.json.Value, thread_id: []const u8) bool {
    const event_thread = codex.strField(params, "threadId") orelse return true;
    return std.mem.eql(u8, event_thread, thread_id);
}

fn codexSubagentEvent(
    activity: *guest_activity.Tracker,
    item: std.json.Value,
    started_at_ms: i64,
) !bool {
    const item_type = codex.strField(item, "type") orelse return false;
    if (!std.mem.eql(u8, item_type, "subAgentActivity")) return false;
    const agent_id = codex.strField(item, "agentThreadId") orelse return true;
    const kind = codex.strField(item, "kind") orelse "";
    if (std.mem.eql(u8, kind, "completed") or std.mem.eql(u8, kind, "interrupted")) {
        activity.finish(agent_id);
        return true;
    }
    if (activity.contains(agent_id)) return true;
    try activity.start(
        agent_id,
        "",
        .agent,
        "Agent",
        codex.strField(item, "agentPath") orelse "",
        started_at_ms,
    );
    return true;
}

pub fn codexThreadStarted(
    activity: *guest_activity.Tracker,
    params: std.json.Value,
    root_thread_id: []const u8,
    started_at_ms: i64,
) !void {
    const thread = codex.field(params, "thread") orelse return;
    const id = codex.strField(thread, "id") orelse return;
    const raw_parent = codex.strField(thread, "parentThreadId") orelse return;
    const parent = if (std.mem.eql(u8, raw_parent, root_thread_id)) "" else raw_parent;
    const name = codex.strField(thread, "agentNickname") orelse
        codex.strField(thread, "agentRole") orelse "Agent";
    try activity.start(
        id,
        parent,
        .agent,
        name,
        codex.strField(thread, "preview") orelse "",
        started_at_ms,
    );
    try activity.setModel(id, codex.strField(thread, "model") orelse "");
}

fn appendCodexItemStarted(
    arena: std.mem.Allocator,
    ap: *Appender,
    opts: RunOpts,
    item: std.json.Value,
) !void {
    const name = (try codexToolName(arena, item)) orelse return;
    const call_id = codex.strField(item, "id") orelse return;
    const args = try codex.stringify(arena, item);
    // Same redaction discipline as the native tool_call append.
    const persisted_args = (try permissions.redactSecrets(arena, opts.secrets, args)) orelse args;
    _ = try ap.append(.{ .tool_call = .{
        .call_id = call_id,
        .name = name,
        .args_json = persisted_args,
    } });
    if (!ap.replaying) if (opts.on_tool) |callback| callback(opts.on_delta_ctx, name, .start);
}

/// Codex can replace an oversized MCP result with a JSON text block and
/// elide the middle of the base64 data. A saved event can wrap it again.
/// Interpret this envelope only for Marlin's own completed show_image.
fn wrappedImageResult(arena: std.mem.Allocator, item: std.json.Value) !?std.json.Value {
    var content = mcpResultContent(item) orelse return null;
    for (0..2) |_| {
        if (content != .array or content.array.items.len != 1) return null;
        const part = content.array.items[0];
        if (!std.mem.eql(u8, codex.strField(part, "type") orelse "", "text")) return null;
        const text = codex.strField(part, "text") orelse return null;
        if (!std.mem.startsWith(u8, text, "{")) return null;
        const result = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (codex.boolField(result, "isError") orelse false) return null;
        content = codex.field(result, "content") orelse return null;
        if (content == .array and content.array.items.len == 2 and
            std.mem.eql(u8, codex.strField(content.array.items[0], "type") orelse "", "image") and
            std.mem.eql(u8, codex.strField(content.array.items[1], "type") orelse "", "text")) return content;
    }
    return null;
}

const RecoveredImage = struct { file: show_image.Loaded, hash: []const u8 };

/// Recover clipped bytes using the tool's original argument and the same
/// protected-path, format and size checks as the bridge. Never follow a
/// filename from tool output or substitute a changed file during replay.
fn recoverImage(arena: std.mem.Allocator, io: Io, cwd: []const u8, item: std.json.Value, note: []const u8) !?RecoveredImage {
    const arguments = codex.field(item, "arguments") orelse return null;
    const path = codex.strField(arguments, "path") orelse return null;
    const hash = show_image.receiptHash(note) orelse return null;
    const loaded = show_image.load(arena, io, path, cwd) catch return null;
    const actual = try Store.blobHashAlloc(arena, loaded.bytes);
    if (!std.mem.eql(u8, actual, hash)) return null;
    return .{ .file = loaded, .hash = actual };
}

pub fn appendCodexToolCompleted(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    ap: *Appender,
    opts: RunOpts,
    item: std.json.Value,
) !bool {
    const name = (try codexToolName(arena, item)) orelse return false;
    const call_id = codex.strField(item, "id") orelse return false;
    // An MCP tool's images (show_image) are stored as attachments, and only
    // its text becomes the body: the base64 is not something to read.
    if (ap.replaying) return true;
    const ours = std.mem.eql(u8, codex.strField(item, "type") orelse "", "mcpToolCall") and
        std.mem.eql(u8, codex.strField(item, "server") orelse "", "marlin") and
        std.mem.eql(u8, codex.strField(item, "tool") orelse "", show_image.spec_name) and
        std.mem.eql(u8, codex.strField(item, "status") orelse "", "completed") and
        !(codex.boolField(codex.field(item, "result") orelse .null, "isError") orelse false);
    const wrapped = if (ours) try wrappedImageResult(arena, item) else null;
    var images = if (wrapped) |content| try claude_code.contentImages(arena, content) else try mcpResultImages(arena, item);
    var raw_body = if (wrapped) |content|
        codex.strField(content.array.items[1], "text") orelse ""
    else if (images.len > 0) try mcpResultText(arena, item) else try codexToolBody(arena, item);
    var recovered: ?RecoveredImage = null;
    var status = codexStatus(item);
    if (ours and images.len == 1) {
        if (std.mem.indexOf(u8, images[0].data_base64, "chars truncated") != null) {
            images = &.{};
            recovered = try recoverImage(arena, ap.io, opts.cwd, item, raw_body);
            if (recovered == null) {
                raw_body = "Image data was clipped and the original could not be verified.";
                status = .err;
            }
        }
        if (show_image.receiptHash(raw_body)) |hash| raw_body = raw_body[0 .. raw_body.len - show_image.receipt_marker.len - hash.len];
    }
    const redacted = try permissions.redactSecrets(gpa, opts.secrets, raw_body);
    defer if (redacted) |value| gpa.free(value);
    const body = redacted orelse raw_body;
    var result: @FieldType(block.Body, "tool_result") = .{
        .call_id = call_id,
        .status = status,
        .inline_body = body[0..@min(body.len, opts.cfg.inline_tool_cap_bytes)],
        .full_body_ref = null,
    };
    if (recovered) |image| {
        const file = image.file;
        result.attachments = &.{.{ .hash = image.hash, .mime = file.mime, .name = file.name, .byte_len = file.bytes.len }};
        _ = try ap.appendWithBlob(.{ .tool_result = result }, image.hash, file.bytes);
    } else try shared.appendGuestResult(gpa, ap, result, images);
    if (opts.on_tool) |callback| callback(opts.on_delta_ctx, name, .done);
    return true;
}

fn appendCodexReasoning(arena: std.mem.Allocator, ap: *Appender, item: std.json.Value) !void {
    const summary = codex.field(item, "summary") orelse return;
    if (summary != .array) return;
    var joined: std.ArrayList(u8) = .empty;
    for (summary.array.items) |part| {
        if (part != .string) continue;
        if (joined.items.len > 0) try joined.append(arena, '\n');
        try joined.appendSlice(arena, part.string);
    }
    if (joined.items.len > 0)
        _ = try ap.append(.{ .reasoning = .{ .text = joined.items } });
}

fn codexApprovalPolicy(opts: RunOpts) []const u8 {
    if (opts.tool_profile != .full) return "never";
    return if (effectiveApprovalMode(opts) == .auto) "never" else "on-request";
}

fn codexPermissions(opts: RunOpts) ?[]const u8 {
    if (opts.tool_profile != .full or effectiveApprovalMode(opts) == .auto or opts.project_permissions == null) return null;
    return project_permissions.codex_profile_name;
}

// Codex also uses elicitation for arbitrary input forms and URL flows.
// Only its marked, zero-field tool confirmations are yes/no approvals.
fn mcpToolApproval(arena: std.mem.Allocator, params: std.json.Value) !?struct { tool: []const u8, args: []const u8, is_picker: bool } {
    if (!std.mem.eql(u8, codex.strField(params, "mode") orelse "", "form")) return null;
    const meta = codex.field(params, "_meta") orelse return null;
    if (!std.mem.eql(u8, codex.strField(meta, "codex_approval_kind") orelse "", "mcp_tool_call")) return null;
    const schema = codex.field(params, "requestedSchema") orelse return null;
    const fields = codex.field(schema, "properties") orelse return null;
    if (fields != .object or fields.object.count() != 0) return null;
    const server = codex.strField(params, "serverName") orelse return null;
    const tool = codex.strField(meta, "tool_name") orelse return null;
    return .{
        .is_picker = std.mem.eql(u8, server, "marlin") and std.mem.eql(u8, tool, "ask_user"),
        .tool = try std.fmt.allocPrint(arena, "MCP {s}/{s}", .{ server, tool }),
        .args = try codex.stringify(arena, codex.field(meta, "tool_params") orelse .{ .object = .empty }),
    };
}

pub fn permissionGrant(arena: std.mem.Allocator, requested: std.json.Value, approved: bool) !std.json.Value {
    if (requested != .object) return error.BadCodexPermissionRequest;
    var result: std.json.ObjectMap = .empty;
    try result.put(arena, "permissions", if (approved) requested else .{ .object = .empty });
    try result.put(arena, "scope", .{ .string = "turn" });
    return .{ .object = result };
}

fn codexSandbox(opts: RunOpts) ?[]const u8 {
    // Full Permissions must lift both approval and filesystem restrictions:
    // workspace-write protects .git even when approvals are set to never.
    // Child/reviewer profiles stay read-only regardless of the session mode.
    if (opts.tool_profile != .full) return "read-only";
    if (codexPermissions(opts) != null) return null;
    return if (effectiveApprovalMode(opts) == .auto) "danger-full-access" else "workspace-write";
}

fn codexModel(opts: RunOpts) ?[]const u8 {
    return if (std.mem.eql(u8, opts.endpoint.model, "default")) null else opts.endpoint.model;
}

pub fn codexAccountError(account_result: std.json.Value) ?[]const u8 {
    const account = codex.field(account_result, "account");
    const account_type = if (account) |value| codex.strField(value, "type") else null;
    if (account_type != null and std.mem.eql(u8, account_type.?, "chatgpt")) return null;
    if (account_type != null and std.mem.eql(u8, account_type.?, "apiKey"))
        return "Codex guest requires a ChatGPT login, but Codex is using an API key — run `codex logout`, then `codex login` without `--with-api-key`";
    return guest_auth.loginRequiredNote(.codex);
}

fn codexSendTurnStart(
    arena: std.mem.Allocator,
    writer: *Io.Writer,
    reader: *Io.Reader,
    request_id: i64,
    thread_id: []const u8,
    opts: RunOpts,
    trace: ?codex.Trace,
    text: []const u8,
) ![]const u8 {
    try codexRequest(arena, writer, "turn/start", request_id, trace, .{
        .threadId = thread_id,
        .input = .{.{ .type = "text", .text = text }},
        .cwd = opts.cwd,
        .model = codexModel(opts),
        .effort = opts.effort.providerValue(),
        .approvalPolicy = codexApprovalPolicy(opts),
        .approvalsReviewer = "user",
        .permissions = codexPermissions(opts),
    });
    const response = try codexWaitResponse(arena, reader, request_id);
    if (codexRpcError(arena, response)) |message| {
        setDelegateError(message);
        return error.DelegateFailed;
    }
    const result = response.result orelse return error.BadCodexResponse;
    const turn = codex.field(result, "turn") orelse return error.BadCodexResponse;
    return codex.strField(turn, "id") orelse error.BadCodexResponse;
}

/// A guest session's /compact: Codex compacts the thread in a turn of its
/// own, whose id comes with turn/started (the response is null).
fn codexSendCompactStart(
    arena: std.mem.Allocator,
    writer: *Io.Writer,
    reader: *Io.Reader,
    request_id: i64,
    thread_id: []const u8,
    trace: ?codex.Trace,
) ![]const u8 {
    try codexRequest(arena, writer, "thread/compact/start", request_id, trace, .{ .threadId = thread_id });
    const response = try codexWaitResponse(arena, reader, request_id);
    if (codexRpcError(arena, response)) |message| {
        setDelegateError(message);
        return error.DelegateFailed;
    }
    return "";
}

fn sendCodexSteers(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    writer: *Io.Writer,
    opts: RunOpts,
    ap: *Appender,
    thread_id: []const u8,
    turn_id: []const u8,
    trace: ?codex.Trace,
    next_request_id: *i64,
) !usize {
    const poll = opts.poll_steer orelse return 0;
    var count: usize = 0;
    while (poll(opts.on_delta_ctx, gpa)) |text| {
        defer text.deinit(gpa);
        _ = try ap.append(.{ .steer = text });
        try codexRequest(arena, writer, "turn/steer", next_request_id.*, trace, .{
            .threadId = thread_id,
            .expectedTurnId = turn_id,
            .input = .{.{ .type = "text", .text = text.text }},
        });
        next_request_id.* += 1;
        count += 1;
    }
    return count;
}

/// Pass an app-server read's result through, noting whether the server
/// died so runCodexTurn's errdefer can surface its stderr tail.
fn markServerExit(exited: *bool, result: anytype) @TypeOf(result) {
    _ = result catch |err| {
        if (err == error.CodexAppServerExited) exited.* = true;
    };
    return result;
}

/// thread/tokenUsage/updated: the last request's usage (counted into the
/// turn's totals), and the context gauge: that request's total tokens, as
/// Codex's own gauge counts what the thread holds, against the model's
/// window when Codex knows it.
pub fn readTokenUsage(
    usage: std.json.Value,
    context_used: ?*std.atomic.Value(u64),
    context_limit: ?*std.atomic.Value(u64),
    tokens_in: *u64,
    tokens_out: *u64,
) void {
    if (codex.field(usage, "last")) |last| {
        tokens_in.* = @intCast(@max(0, codex.intField(last, "inputTokens") orelse 0));
        tokens_out.* = @intCast(@max(0, codex.intField(last, "outputTokens") orelse 0));
        if (codex.intField(last, "totalTokens")) |total| if (context_used) |out|
            out.store(@intCast(@max(0, total)), .release);
    }
    if (codex.intField(usage, "modelContextWindow")) |window| if (window > 0) if (context_limit) |out|
        out.store(@intCast(window), .release);
}

/// The replay caught up: persist, announce and write from here on.
fn codexGoLive(opts: RunOpts, ap: *Appender, activity: *guest_activity.Tracker, line_writer: *kept_mod.LineWriter) !void {
    ap.replaying = false;
    ap.seq = try ap.store.lastSeq(opts.session_id);
    line_writer.replaying = false;
    activity.unmute();
    publishPhase(opts, .provider);
}

pub fn runCodexTurn(
    gpa: std.mem.Allocator,
    io: Io,
    store: *Store,
    opts: RunOpts,
    ap: *Appender,
    first_text: []const u8,
) !TurnResult {
    shared.clearDelegateError();
    publishPhase(opts, .provider);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Defer to a collector the operator already told Codex about: Marlin's
    // `-c` override merges with (not replaces) that config, so it would retarget
    // the endpoint while the operator's Authorization header stayed in place.
    const otel_overrides: ?codex.Otel = if (opts.tool_environ) |environ|
        otelOverrides(opts.otel_guest, codex.configNamesCollector(gpa, io, environ))
    else
        otelOverrides(opts.otel_guest, false);
    const bridge: ?codex.Bridge = if (opts.marlin_exe) |exe|
        .{ .marlin_exe = exe, .sid = opts.session_id, .allow_tasks = opts.tool_profile != .read_only }
    else
        null;
    const instructions = try claude_code.systemPromptAppend(
        arena,
        if (bridge != null) guest_auth.interactive_instructions else guest_auth.progress_instructions,
        profile.load(arena, io, opts.tool_environ, opts.cwd) orelse "",
    );
    const argv = try codex.buildArgvWithBridge(arena, opts.tool_environ, otel_overrides, bridge);
    const project_config: ?std.json.Value = if (codexPermissions(opts) != null)
        try project_permissions.codexConfig(arena, opts.project_permissions.?, opts.sandbox_options.protected)
    else
        null;
    var guest_environ: ?std.process.Environ.Map = if (opts.tool_environ) |source|
        try permissions.toolEnvironment(gpa, source)
    else
        null;
    defer if (guest_environ) |*map| map.deinit();
    if (opts.bridge_token) |tok| {
        if (guest_environ) |*map| try map.put("MARLIN_BRIDGE_TOKEN", tok);
    }
    // The app-server nests its own spans under the W3C context on each
    // request (`codex.Trace`); the environment variable alone only reaches
    // subprocesses it spawns.
    var traceparent_buf: [64]u8 = undefined;
    const traceparent: ?[]const u8 = if (opts.otel_guest != null) blk: {
        const trace_id = telemetry_ids.traceId(opts.session_id, ap.turn_id);
        const root_span = telemetry_ids.spanId(ap.turn_id);
        const value = std.fmt.bufPrint(
            &traceparent_buf,
            "00-{s}-{s}-01",
            .{ trace_id[0..], root_span[0..] },
        ) catch unreachable;
        if (guest_environ) |*map| _ = putEnvDefault(map, "TRACEPARENT", value);
        break :blk value;
    } else null;
    const trace = codex.traceFor(traceparent);
    // A kept app-server (keeper.zig) runs on through a daemon restart; one a
    // previous daemon started is followed by replaying its journal to where
    // that daemon stopped reading, then live.
    const attach = opts.guest_attach;
    const replay_until: u64 = if (attach) |a| a.replay_until else 0;
    const resume_kept: ?*Kept = if (attach) |a| Kept.attach(gpa, io, a.dir) catch |err| {
        const note = try std.fmt.allocPrint(arena, "codex could not be followed after the restart: {t}", .{err});
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        kept_mod.removeDir(io, a.dir);
        return error.DelegateFailed;
    } else null;
    const kept: ?*Kept = resume_kept orelse shared.spawnKept(gpa, io, opts, argv, if (guest_environ) |*map| map else null, 1, ap.turn_id, "codex");
    var kept_owned = kept != null;
    // Runs after the teardown below: the keeper has reaped the app-server.
    defer if (kept_owned) {
        const k = kept.?;
        if (opts.kept_slot) |slot| slot.set(io, null);
        k.reap();
        kept_mod.removeDir(io, k.dir);
        k.deinit();
    };
    var child: ?std.process.Child = null;
    if (kept == null) child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = opts.cwd },
        .environ_map = if (guest_environ) |*map| map else null,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        const note = try shared.spawnErrorNote(arena, io, opts.cwd, err, .codex);
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateSpawnFailed;
    };
    var child_armed = child != null;
    errdefer if (child_armed) {
        process_io.terminateProcessGroup(io, child.?.id.?, 0);
        _ = child.?.wait(io) catch {};
    };
    // Its group; 0 when a followed app-server already ended (nothing to signal).
    const guest_pid: std.posix.pid_t = if (kept) |k| k.pid else child.?.id.?;
    if (kept) |k| if (opts.kept_slot) |slot| slot.set(io, k);

    var watcher = CcWatcher.init(io, opts.cancel, guest_pid, opts.park_clock, opts.cfg.guest_max_runtime_ms);
    watcher.max_runtime_live = opts.guest_max_runtime_live;
    const watcher_thread: ?std.Thread = if (guest_pid > 0) try std.Thread.spawn(.{}, CcWatcher.run, .{&watcher}) else null;
    var drain: CcStderrDrain = .{ .io = io, .file = undefined };
    const drain_thread: ?std.Thread = if (child) |c| blk: {
        drain.file = c.stderr.?;
        break :blk std.Thread.spawn(.{}, CcStderrDrain.run, .{&drain}) catch null;
    } else null;
    var teardown = CodexTeardown{
        .io = io,
        .watcher = &watcher,
        .watcher_thread = watcher_thread,
        .drain_thread = drain_thread,
        .child = if (child != null) &child.? else null,
        .kept = kept,
        .group = guest_pid,
    };
    child_armed = false;
    defer teardown.run();
    // A dead app-server used to fail as a bare CodexAppServerExited with the
    // stderr tail captured and thrown away (observed live: two ~1s failures
    // with no trace anywhere). Tear down FIRST so the drain is complete, then
    // put the tail where the user can see it.
    // errdefer cannot capture the error (Zig 0.17): the app-server reads
    // below record an exit through markServerExit instead.
    var server_exited = false;
    errdefer if (server_exited and
        !watcher.cancelled.load(.acquire) and !watcher.timed_out.load(.acquire))
    {
        teardown.run();
        var tail_buf: [4096]u8 = undefined;
        noteCodexServerExit(gpa, ap, if (kept) |k| k.stderrTail(&tail_buf) else drain.tail[0..drain.len]);
    };

    var writer_buffer: [64 * 1024]u8 = undefined;
    var writer_file: Io.File.Writer = undefined;
    var line_writer: kept_mod.LineWriter = undefined;
    const writer: *Io.Writer = if (kept) |k| blk: {
        // While replaying, what this turn writes was written already.
        line_writer = .init(k, replay_until > 0, &writer_buffer);
        break :blk &line_writer.writer;
    } else blk: {
        writer_file = child.?.stdin.?.writer(io, &writer_buffer);
        break :blk &writer_file.interface;
    };
    defer if (kept != null) line_writer.deinit();
    var line_buffer: []u8 = &.{};
    defer if (line_buffer.len > 0) gpa.free(line_buffer);
    var reader_file: Io.File.Reader = undefined;
    const reader: *Io.Reader = if (kept) |k| &k.reader.interface else blk: {
        line_buffer = try gpa.alloc(u8, codex_line_bytes);
        reader_file = child.?.stdout.?.reader(io, line_buffer);
        break :blk &reader_file.interface;
    };
    var replaying = replay_until > 0;
    if (replaying) ap.replaying = true;
    var detached = false;
    var detach_offset: u64 = 0;

    try codexRequest(arena, writer, "initialize", 1, trace, .{
        .clientInfo = .{ .name = "marlin", .title = "Marlin", .version = build_options.version },
        .capabilities = .{ .experimentalApi = codexPermissions(opts) != null },
    });
    const initialized = try markServerExit(&server_exited, codexWaitResponse(arena, reader, 1));
    if (codexRpcError(arena, initialized)) |message| {
        setDelegateError(message);
        _ = try ap.append(.{ .system_note = .{ .text = message } });
        return error.DelegateFailed;
    }
    try codexWriteValue(arena, writer, .{ .method = "initialized" });

    // Fail early with a useful login instruction instead of letting a null
    // account decay into an opaque failed turn.
    try codexRequest(arena, writer, "account/read", 2, trace, .{ .refreshToken = true });
    const account_response = try markServerExit(&server_exited, codexWaitResponse(arena, reader, 2));
    if (codexRpcError(arena, account_response)) |message| {
        setDelegateError(message);
        _ = try ap.append(.{ .system_note = .{ .text = message } });
        return error.DelegateFailed;
    }
    const account_result = account_response.result orelse return error.BadCodexResponse;
    if (codexAccountError(account_result)) |note| {
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateFailed;
    }

    var next_request_id: i64 = 3;
    var thread_id: []const u8 = undefined;
    const saved_thread_id = try store.getCodexThreadId(opts.session_id);
    defer if (saved_thread_id) |saved| gpa.free(saved);
    if (saved_thread_id) |saved| {
        try codexRequest(arena, writer, "thread/resume", next_request_id, trace, .{
            .threadId = saved,
            // Codex keeps the context. Marlin has its own block log and
            // needs only the id, even when resuming to run /compact.
            .excludeTurns = true,
            .developerInstructions = instructions,
            .cwd = opts.cwd,
            .model = codexModel(opts),
            .approvalPolicy = codexApprovalPolicy(opts),
            .approvalsReviewer = "user",
            .sandbox = codexSandbox(opts),
            .permissions = codexPermissions(opts),
            .config = project_config,
        });
        const resumed = try markServerExit(&server_exited, codexWaitResponse(arena, reader, next_request_id));
        next_request_id += 1;
        if (resumed.err) |rpc_error| {
            const message = codexRpcError(arena, resumed) orelse "Codex could not resume the saved thread";
            // Only a missing rollout permits a replacement. A rejected
            // option or transient server failure must keep the original id.
            const missing = "no rollout found for thread id ";
            if (codex.intField(rpc_error, "code") != -32600 or
                !std.mem.startsWith(u8, message, missing) or
                !std.mem.eql(u8, message[missing.len..], saved))
            {
                setDelegateError(message);
                _ = try ap.append(.{ .system_note = .{ .text = message } });
                return error.DelegateFailed;
            }
            try store.setCodexThreadId(opts.session_id, null);
            thread_id = "";
        } else {
            const result = resumed.result orelse return error.BadCodexResponse;
            const thread = codex.field(result, "thread") orelse return error.BadCodexResponse;
            thread_id = codex.strField(thread, "id") orelse return error.BadCodexResponse;
            if (!std.mem.eql(u8, thread_id, saved)) return error.BadCodexResponse;
        }
    } else {
        thread_id = "";
    }
    // Compacting needs a thread with something in it; never start one.
    if (opts.guest_compact != null and thread_id.len == 0) {
        _ = try ap.append(.{ .system_note = .{ .text = "nothing to compact yet: Codex has no thread for this session" } });
        return .{ .text = try gpa.dupe(u8, ""), .rounds = 0, .tokens_in = 0, .tokens_out = 0 };
    }
    if (thread_id.len == 0) {
        try codexRequest(arena, writer, "thread/start", next_request_id, trace, .{
            .developerInstructions = instructions,
            .cwd = opts.cwd,
            .model = codexModel(opts),
            .approvalPolicy = codexApprovalPolicy(opts),
            .approvalsReviewer = "user",
            .sandbox = codexSandbox(opts),
            .permissions = codexPermissions(opts),
            .config = project_config,
            .ephemeral = false,
        });
        const started = try markServerExit(&server_exited, codexWaitResponse(arena, reader, next_request_id));
        next_request_id += 1;
        if (codexRpcError(arena, started)) |message| {
            setDelegateError(message);
            _ = try ap.append(.{ .system_note = .{ .text = message } });
            return error.DelegateFailed;
        }
        const result = started.result orelse return error.BadCodexResponse;
        const thread = codex.field(result, "thread") orelse return error.BadCodexResponse;
        thread_id = codex.strField(thread, "id") orelse return error.BadCodexResponse;
        try store.setCodexThreadId(opts.session_id, thread_id);
    }

    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(gpa);
    try prompt.appendSlice(gpa, first_text);
    {
        var history: std.ArrayList(block.Block) = .empty;
        var history_arena_state = std.heap.ArenaAllocator.init(gpa);
        defer history_arena_state.deinit();
        store.loadContextBlocksInto(history_arena_state.allocator(), &history, opts.session_id, 1_000_000) catch {};
        prompt.clearRetainingCapacity();
        try prompt.appendSlice(gpa, try context.guestPrompt(history_arena_state.allocator(), history.items, first_text));
    }

    var active_turn_id = if (opts.guest_compact != null)
        try markServerExit(&server_exited, codexSendCompactStart(arena, writer, reader, next_request_id, thread_id, trace))
    else
        try markServerExit(&server_exited, codexSendTurnStart(arena, writer, reader, next_request_id, thread_id, opts, trace, prompt.items));
    next_request_id += 1;
    var rounds: u32 = 1;
    var tokens_in: u64 = 0;
    var tokens_out: u64 = 0;
    var current_tokens_in: u64 = 0;
    var current_tokens_out: u64 = 0;
    var final_text: std.ArrayList(u8) = .empty;
    defer final_text.deinit(gpa);
    var done = false;
    var interrupted = false;
    var failed = false;
    var failure_text: []const u8 = "codex turn failed";
    var failure_recoverable = false;
    var recovery_attempts: u32 = 0;
    var activity = guest_activity.Tracker.init(gpa, opts.on_guest_activity, opts.on_delta_ctx);
    defer activity.deinit();
    if (replaying) activity.mute();

    var line_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer line_arena_state.deinit();
    var line_acc: std.ArrayList(u8) = .empty;
    defer line_acc.deinit(gpa);
    events: while (!done) {
        const line = shared.takeEventLine(reader, gpa, &line_acc, shared.max_event_line_bytes) catch |err| switch (err) {
            error.LineTooLong => {
                _ = try ap.append(.{ .system_note = .{ .text = "codex: one event line exceeded 64 MiB and was dropped" } });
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
            try codexGoLive(opts, ap, &activity, &line_writer);
        }
        _ = line_arena_state.reset(.retain_capacity);
        const line_arena = line_arena_state.allocator();
        const inbound = codex.decodeLine(line_arena, line) catch continue;
        switch (inbound) {
            .response => |response| {
                if (response.err) |err_value| {
                    if (codex.strField(err_value, "message")) |message| {
                        setDelegateError(message);
                        failure_text = lastDelegateErrorNote().?;
                    }
                }
            },
            // The daemon that read it first answered it.
            .request => |request| if (!replaying) {
                const is_command = std.mem.eql(u8, request.method, "item/commandExecution/requestApproval");
                const is_file = std.mem.eql(u8, request.method, "item/fileChange/requestApproval");
                const is_permissions = std.mem.eql(u8, request.method, "item/permissions/requestApproval");
                const request_id = try std.json.parseFromSliceLeaky(std.json.Value, line_arena, request.id_json, .{});
                if (std.mem.eql(u8, request.method, "mcpServer/elicitation/request")) {
                    const verdict: ?approval.Verdict = if (try mcpToolApproval(line_arena, request.params)) |call| blk: {
                        // Only the bridge we installed may go straight to the
                        // picker. Its own question gate still waits for an answer.
                        if (bridge != null and call.is_picker) break :blk .approved;
                        const args = (try permissions.redactSecrets(line_arena, opts.secrets, call.args)) orelse call.args;
                        break :blk try resolveGuestApproval(gpa, io, opts, ap, request.id_json, call.tool, args);
                    } else null;
                    try codexWriteValue(line_arena, writer, .{ .id = request_id, .result = .{
                        .action = if (verdict == null) "cancel" else if (verdict == .approved) "accept" else "decline",
                        .content = if (verdict == .approved) @as(?struct {}, .{}) else null,
                        ._meta = null,
                    } });
                } else if (is_permissions) {
                    const requested = codex.field(request.params, "permissions") orelse return error.BadCodexPermissionRequest;
                    const args = try std.json.Stringify.valueAlloc(line_arena, .{
                        .permissions = requested,
                        .scope = "turn",
                        .reason = codex.strField(request.params, "reason"),
                    }, .{});
                    const call_id = codex.strField(request.params, "itemId") orelse request.id_json;
                    const verdict = try resolveGuestApproval(gpa, io, opts, ap, call_id, "Permissions", args);
                    try codexWriteValue(arena, writer, .{ .id = request_id, .result = try permissionGrant(line_arena, requested, verdict == .approved) });
                } else if (is_command or is_file) {
                    const args = try codex.stringify(line_arena, request.params);
                    const call_id = codex.strField(request.params, "itemId") orelse request.id_json;
                    const tool = if (is_command) "Bash" else "Edit";
                    const verdict = try resolveGuestApproval(gpa, io, opts, ap, call_id, tool, args);
                    try codexWriteValue(arena, writer, .{ .id = request_id, .result = .{ .decision = if (verdict == .approved) "accept" else "decline" } });
                } else {
                    try codexWriteValue(arena, writer, .{ .id = request_id, .@"error" = .{ .code = -32601, .message = "unsupported app-server request" } });
                }
            },
            .notification => |notification| {
                const params = notification.params;
                const primary_thread = isPrimaryCodexThread(params, thread_id);
                if (std.mem.eql(u8, notification.method, "thread/started")) {
                    try codexThreadStarted(&activity, params, thread_id, nowMs(io));
                } else if (std.mem.eql(u8, notification.method, "turn/started")) {
                    // A compaction's turn id arrives here, not in its response.
                    if (!primary_thread or active_turn_id.len > 0) continue;
                    const turn = codex.field(params, "turn") orelse continue;
                    active_turn_id = try arena.dupe(u8, codex.strField(turn, "id") orelse continue);
                } else if (std.mem.eql(u8, notification.method, "item/agentMessage/delta")) {
                    if (!primary_thread) {
                        // A subagent's prose is its live output in the tree.
                        const thread = codex.strField(params, "threadId") orelse continue;
                        const delta = codex.strField(params, "delta") orelse continue;
                        try activity.appendOutput(thread, delta);
                        continue;
                    }
                    if (!replaying) if (codex.strField(params, "delta")) |delta|
                        if (opts.on_delta) |callback| callback(opts.on_delta_ctx, delta);
                } else if (std.mem.eql(u8, notification.method, "item/reasoning/summaryTextDelta")) {
                    if (!primary_thread) continue;
                    if (!replaying) if (codex.strField(params, "delta")) |delta|
                        if (opts.on_reasoning_delta) |callback| callback(opts.on_delta_ctx, delta);
                } else if (std.mem.eql(u8, notification.method, "item/commandExecution/outputDelta")) {
                    const item_id = codex.strField(params, "itemId") orelse continue;
                    const delta = codex.strField(params, "delta") orelse continue;
                    try activity.appendOutput(item_id, delta);
                } else if (std.mem.eql(u8, notification.method, "item/started")) {
                    if (codex.field(params, "item")) |item| {
                        if (try codexSubagentEvent(&activity, item, nowMs(io))) continue;
                        if (try codexToolName(line_arena, item)) |name| {
                            const item_parent = codexActivityParent(item);
                            const parent = if (item_parent.len > 0)
                                item_parent
                            else if (!primary_thread)
                                codex.strField(params, "threadId") orelse ""
                            else
                                "";
                            try activity.start(
                                codex.strField(item, "id") orelse "",
                                parent,
                                codexActivityKind(item),
                                name,
                                try codexActivityDetail(line_arena, item),
                                nowMs(io),
                            );
                        }
                        if (!primary_thread) continue;
                        try appendCodexItemStarted(line_arena, ap, opts, item);
                    }
                } else if (std.mem.eql(u8, notification.method, "item/completed")) {
                    if (codex.field(params, "item")) |item| {
                        if (try codexSubagentEvent(&activity, item, nowMs(io))) continue;
                        activity.finish(codex.strField(item, "id") orelse "");
                        if (!primary_thread) {
                            // Each of a subagent's messages ends its own line.
                            if (std.mem.eql(u8, codex.strField(item, "type") orelse "", "agentMessage"))
                                if (codex.strField(params, "threadId")) |thread| try activity.appendOutput(thread, "\n");
                            continue;
                        }
                        const kind = codex.strField(item, "type") orelse "";
                        if (std.mem.eql(u8, kind, "agentMessage")) {
                            const text = codex.strField(item, "text") orelse "";
                            const phase = codex.strField(item, "phase");
                            if (phase != null and std.mem.eql(u8, phase.?, "commentary")) {
                                if (text.len > 0) _ = try ap.append(.{ .reasoning = .{ .text = text, .commentary = true } });
                            } else if (text.len > 0) {
                                _ = try ap.append(.{ .assistant_msg = .{ .text = text } });
                                final_text.clearRetainingCapacity();
                                try final_text.appendSlice(gpa, text);
                            }
                        } else if (std.mem.eql(u8, kind, "reasoning")) {
                            try appendCodexReasoning(line_arena, ap, item);
                        } else if (std.mem.eql(u8, kind, "contextCompaction")) {
                            const trigger = if (opts.guest_compact != null) "manual" else "auto";
                            const note = try compactionNote(line_arena, "Codex", trigger, 0, null);
                            _ = try ap.append(.{ .system_note = .{ .text = note } });
                        } else {
                            _ = try appendCodexToolCompleted(gpa, line_arena, ap, opts, item);
                        }
                    }
                } else if (std.mem.eql(u8, notification.method, "account/rateLimits/updated")) {
                    if (!replaying) if (opts.on_quota) |cb| {
                        if (@import("quota.zig").codexUpdate(params)) |quota| cb(opts.on_delta_ctx, quota);
                    };
                } else if (std.mem.eql(u8, notification.method, "thread/tokenUsage/updated")) {
                    if (!primary_thread) continue;
                    if (codex.field(params, "tokenUsage")) |usage|
                        readTokenUsage(usage, opts.context_used_out, opts.context_limit_out, &current_tokens_in, &current_tokens_out);
                } else if (std.mem.eql(u8, notification.method, "error")) {
                    if (!primary_thread) continue;
                    if (codex.strField(params, "turnId")) |id| if (!std.mem.eql(u8, id, active_turn_id)) continue;
                    if (codex.field(params, "error")) |err_value| {
                        const failure = try turnFailure(arena, err_value);
                        if (guest_auth.isAuthFailure(failure.text)) {
                            failure_text = failure.text;
                            failed = true;
                            break :events;
                        }
                        if (!(codex.boolField(params, "willRetry") orelse false)) {
                            failure_text = failure.text;
                            failure_recoverable = failure.recoverable;
                        }
                    }
                } else if (std.mem.eql(u8, notification.method, "turn/completed")) {
                    // App-server multiplexes child-agent turns over this same
                    // stream. A child finishing is activity, not the terminal
                    // boundary of the root turn we were asked to drive.
                    if (!primary_thread) continue;
                    const turn = codex.field(params, "turn") orelse continue;
                    if (codex.strField(turn, "id")) |id| if (active_turn_id.len > 0 and !std.mem.eql(u8, id, active_turn_id)) continue;
                    tokens_in +|= current_tokens_in;
                    tokens_out +|= current_tokens_out;
                    current_tokens_in = 0;
                    current_tokens_out = 0;
                    const status = codex.strField(turn, "status") orelse "failed";
                    interrupted = std.mem.eql(u8, status, "interrupted");
                    failed = std.mem.eql(u8, status, "failed");
                    if (codex.field(turn, "error")) |err_value| {
                        if (err_value != .null) {
                            const failure = try turnFailure(arena, err_value);
                            failure_text = failure.text;
                            failure_recoverable = failure.recoverable;
                        }
                    }

                    if (failed and failure_recoverable and recovery_attempts < max_recovery_attempts and opts.guest_compact == null and
                        !cancelled(opts.cancel) and !watcher.cancelled.load(.acquire) and !watcher.timed_out.load(.acquire))
                    {
                        recovery_attempts += 1;
                        const note = try std.fmt.allocPrint(arena, "Codex request failed: {s}. Continuing the existing thread automatically ({d}/{d}).", .{ failure_text, recovery_attempts, max_recovery_attempts });
                        _ = try ap.append(.{ .system_note = .{ .text = note } });
                        // Keep the original runtime deadline and let interrupt
                        // cancel the pause as well as the next vendor turn.
                        if (!replaying) {
                            for (0..recovery_attempts * 10) |_| {
                                if (cancelled(opts.cancel) or watcher.cancelled.load(.acquire) or watcher.timed_out.load(.acquire)) break :events;
                                try io.sleep(.fromMilliseconds(100), .awake);
                            }
                        }
                        if (cancelled(opts.cancel) or watcher.cancelled.load(.acquire) or watcher.timed_out.load(.acquire)) break :events;
                        active_turn_id = markServerExit(&server_exited, codexSendTurnStart(arena, writer, reader, next_request_id, thread_id, opts, trace, recovery_prompt)) catch |err| {
                            if (err != error.DelegateFailed) return @as(anyerror!TurnResult, err);
                            failure_text = lastDelegateErrorNote() orelse "Codex rejected automatic continuation";
                            break :events;
                        };
                        next_request_id += 1;
                        rounds += 1;
                        failed = false;
                        failure_recoverable = false;
                        failure_text = "codex turn failed";
                        shared.clearDelegateError();
                        final_text.clearRetainingCapacity();
                        continue :events;
                    }

                    // Replaying, the journal says whether the first daemon went
                    // on with a steer: it did when more of it follows.
                    var follow_up: ?block.Input = if (replaying)
                        (if (kept.?.consumed() < replay_until) block.Input{ .text = try gpa.dupe(u8, "") } else null)
                    else if (opts.poll_steer) |poll| poll(opts.on_delta_ctx, gpa) else null;
                    if (!replaying and follow_up == null and !tryCloseSteering(opts))
                        follow_up = if (opts.poll_steer) |poll| poll(opts.on_delta_ctx, gpa) else null;
                    if (!interrupted and !failed and follow_up != null) {
                        const text = follow_up.?;
                        defer text.deinit(gpa);
                        _ = try ap.append(.{ .steer = text });
                        final_text.clearRetainingCapacity();
                        active_turn_id = try markServerExit(&server_exited, codexSendTurnStart(arena, writer, reader, next_request_id, thread_id, opts, trace, text.text));
                        next_request_id += 1;
                        rounds += 1;
                        failure_recoverable = false;
                        failure_text = "codex turn failed";
                    } else {
                        if (follow_up) |text| text.deinit(gpa);
                        done = true;
                    }
                }
            },
        }
        if (!done and !replaying)
            _ = try sendCodexSteers(gpa, line_arena, writer, opts, ap, thread_id, active_turn_id, trace, &next_request_id);
        if (replaying and kept.?.consumed() >= replay_until) {
            replaying = false;
            try codexGoLive(opts, ap, &activity, &line_writer);
        }
        // Handing over: stop between events; the next daemon replays to here.
        if (!done) if (kept) |k| if (k.detachRequested()) {
            detached = true;
            detach_offset = k.consumed();
            break :events;
        };
    }

    if (detached) {
        // The app-server runs on with its stdin open for the next daemon.
        teardown.done = true;
        watcher.done.store(true, .release);
        if (watcher_thread) |t| t.join();
        const k = kept.?;
        kept_mod.writeJson(gpa, io, k.dir, kept_mod.detach_name, kept_mod.DetachFile{
            .consumed = @max(detach_offset, replay_until),
            .inputs_sent = 0,
        }) catch |err| std.log.err("guest keeper: could not record the handover point: {t}", .{err});
        if (opts.kept_slot) |slot| slot.set(io, null);
        kept_owned = false;
        k.deinit();
        return error.GuestDetached;
    }

    // A killed/interrupted rollout can publish usage without reaching its
    // turn/completed notification.
    tokens_in +|= current_tokens_in;
    tokens_out +|= current_tokens_out;

    if (watcher.cancelled.load(.acquire) or interrupted or cancelled(opts.cancel)) {
        _ = try ap.append(.{ .system_note = .{ .text = "turn interrupted by user" } });
        try store.updateSessionUsage(opts.session_id, tokens_in, tokens_out);
        return .{
            .text = try gpa.dupe(u8, final_text.items),
            .rounds = rounds,
            .tokens_in = tokens_in,
            .tokens_out = tokens_out,
            .interrupted = true,
        };
    }
    if (watcher.timed_out.load(.acquire)) {
        const note = try shared.deadlineNote(gpa, "codex", watcher.timed_out_runtime_ms);
        defer gpa.free(note);
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateTimeout;
    }
    if (!done or failed) {
        const note = if (guest_auth.isAuthFailure(failure_text))
            try gpa.dupe(u8, guest_auth.loginRequiredNote(.codex))
        else if (recovery_attempts > 0)
            try std.fmt.allocPrint(gpa, "Codex request failed: {s}. Stopped after {d} automatic continuation attempt(s); your saved thread is available to resume.", .{ failure_text, recovery_attempts })
        else
            try std.fmt.allocPrint(gpa, "Codex request failed: {s}. Your saved thread is available to resume.", .{failure_text});
        defer gpa.free(note);
        setDelegateError(note);
        _ = try ap.append(.{ .system_note = .{ .text = note } });
        return error.DelegateFailed;
    }

    publishPhase(opts, .finishing);
    try store.updateSessionUsage(opts.session_id, tokens_in, tokens_out);
    return .{
        .text = try gpa.dupe(u8, final_text.items),
        .rounds = rounds,
        .tokens_in = tokens_in,
        .tokens_out = tokens_out,
    };
}

test "codex subagent lifecycle builds an agent node" {
    const Seen = struct {
        count: usize = 0,
        id: [32]u8 = undefined,
        id_len: usize = 0,

        fn publish(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count = items.len;
            if (items.len == 0) return;
            self.id_len = @min(items[0].id.len, self.id.len);
            @memcpy(self.id[0..self.id_len], items[0].id[0..self.id_len]);
        }
    };
    var seen = Seen{};
    var tracker = guest_activity.Tracker.init(std.testing.allocator, Seen.publish, &seen);
    defer tracker.deinit();

    var started = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"type":"subAgentActivity","agentThreadId":"child-1","agentPath":"worker","kind":"started"}
    , .{});
    defer started.deinit();
    try std.testing.expect(try codexSubagentEvent(&tracker, started.value, 10));
    try std.testing.expectEqual(@as(usize, 1), seen.count);
    try std.testing.expectEqualStrings("child-1", seen.id[0..seen.id_len]);

    var completed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"type":"subAgentActivity","agentThreadId":"child-1","agentPath":"worker","kind":"completed"}
    , .{});
    defer completed.deinit();
    try std.testing.expect(try codexSubagentEvent(&tracker, completed.value, 20));
    try std.testing.expectEqual(@as(usize, 0), seen.count);
}

test "codex thread events retain nested subagent parentage" {
    var tracker = guest_activity.Tracker.init(std.testing.allocator, null, null);
    defer tracker.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"thread":{"id":"grandchild","parentThreadId":"child","agentNickname":"Scout","preview":"inspect tests"}}
    , .{});
    defer parsed.deinit();
    try codexThreadStarted(&tracker, parsed.value, "root", 10);
    try std.testing.expect(tracker.isNested("grandchild"));
}
