//! marlin cc_approve — internal stdio MCP server for guest question pickers
//! and Claude permission prompts. The daemon wires it into
//! delegated Claude Code sessions as their --permission-prompt-tool
//! (`claude -p … --mcp-config {…cc_approve --sid N}`).
//!
//! Headless `claude -p` cannot show permission prompts; without this bridge
//! anything not allowlisted is auto-denied. Each prompt arrives here as an
//! MCP tools/call ({tool_name, input}), is forwarded to the daemon as ONE
//! cc_approval message on a fresh connection, and blocks until the daemon
//! answers: instantly when policy auto-allows (workspace-scoped calls),
//! otherwise after a human decides on the parked approval bar. The reply is
//! the wire format Claude Code expects back from a permission prompt tool:
//! {"behavior":"allow","updatedInput":…} or {"behavior":"deny","message":…}.
//!
//! Failure mode is always deny (Claude Code's own semantics for a broken
//! prompt tool), never a hang or a silent allow.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");

const proto = @import("../core/proto.zig");
const attach = @import("attach.zig");
const sessions_tool = @import("../daemon/tools/sessions.zig");
const show_image = @import("../daemon/tools/show_image.zig");
const task_tool = @import("../daemon/tools/task.zig");

/// One verdict, with the daemon's optional policy message (copied into a
/// fixed buffer: the wire arena dies before the reply is composed).
pub const Decision = struct {
    answer: proto.ApprovalAnswer,
    message_buf: [256]u8 = undefined,
    message_len: usize = 0,

    pub fn init(answer: proto.ApprovalAnswer, text: ?[]const u8) Decision {
        var self = Decision{ .answer = answer };
        if (text) |value| {
            self.message_len = @min(value.len, self.message_buf.len);
            @memcpy(self.message_buf[0..self.message_len], value[0..self.message_len]);
        }
        return self;
    }

    fn message(self: *const Decision) ?[]const u8 {
        return if (self.message_len == 0) null else self.message_buf[0..self.message_len];
    }
};

/// A forwarded ask_user answer. Fixed buffer like Decision; unanswered means
/// the question was dismissed (interrupt) or the daemon was unreachable.
pub const QuestionAnswer = struct {
    answer_buf: [8192]u8 = undefined,
    answer_len: usize = 0,
    answered: bool = false,

    pub fn init(text: ?[]const u8) QuestionAnswer {
        var self = QuestionAnswer{};
        if (text) |value| {
            self.answered = true;
            self.answer_len = @min(value.len, self.answer_buf.len);
            @memcpy(self.answer_buf[0..self.answer_len], value[0..self.answer_len]);
        }
        return self;
    }
    pub fn answer(self: *const QuestionAnswer) ?[]const u8 {
        return if (self.answered) self.answer_buf[0..self.answer_len] else null;
    }
};

/// Answers one forwarded prompt; injectable so tests need no daemon.
pub const Decider = struct {
    ctx: ?*anyopaque = null,
    decide: *const fn (ctx: ?*anyopaque, tool_name: []const u8, input_json: []const u8) Decision,
    ask_question: ?*const fn (ctx: ?*anyopaque, question: []const u8, options_json: []const u8) QuestionAnswer = null,
    /// Tools for other sessions (daemon/tools/sessions.zig): the result text
    /// (gpa-owned) and whether it succeeded; null when the daemon is
    /// unreachable.
    agent_tool: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, name: []const u8, args_json: []const u8) ?AgentToolResult = null,
    /// show_image: read an image from the session's working directory.
    load_image: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror!show_image.Loaded = null,
    /// Offer `approve`, Claude Code's permission prompt tool. Guests that ask
    /// for permission over their own protocol (`--no-approve`) never call it.
    approve: bool = true,
    /// Offer `task` and `task_batch` for spawning durable read-only child
    /// sessions. Child sessions pass `--no-tasks` so nested tasks stay off.
    tasks: bool = true,
};

pub const AgentToolResult = struct { text: []u8, ok: bool };

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    var sid: ?u64 = null;
    var approve = true;
    var tasks = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--no-approve")) {
            approve = false;
        } else if (std.mem.eql(u8, args[i], "--no-tasks")) {
            tasks = false;
        } else if (std.mem.eql(u8, args[i], "--sid") and i + 1 < args.len) {
            i += 1;
            sid = std.fmt.parseInt(u64, args[i], 10) catch null;
        }
    }
    const session_id = sid orelse {
        std.log.err("usage: marlin cc_approve --sid <sid> [--no-approve] [--no-tasks] (internal)", .{});
        return 2;
    };

    var daemon_decider = DaemonDecider{
        .gpa = gpa,
        .io = io,
        .environ = environ,
        .self_exe = self_exe,
        .sid = session_id,
    };
    const decider = Decider{
        .ctx = &daemon_decider,
        .decide = DaemonDecider.decide,
        .ask_question = DaemonDecider.askQuestion,
        .agent_tool = DaemonDecider.agentTool,
        .load_image = DaemonDecider.loadImage,
        .approve = approve,
        .tasks = tasks,
    };

    var in_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var writer = Io.File.stdout().writer(io, &out_buf);

    while (true) {
        const line = proto.readLineAlloc(gpa, &reader.interface) catch break;
        defer gpa.free(line);
        const reply = handleLine(gpa, line, decider) orelse continue;
        defer gpa.free(reply);
        writer.interface.writeAll(reply) catch break;
        writer.interface.writeAll("\n") catch break;
        writer.interface.flush() catch break;
    }
    return 0;
}

/// How long a bridged call keeps asking across a daemon restart.
const restart_retry_ms: i64 = 120_000;

fn nowMs(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .awake);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// Forwards to the daemon over a fresh socket connection per prompt: the
/// connection doubles as the pending request's lifetime (the daemon drops a
/// parked prompt when its bridge client disappears).
const DaemonDecider = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    sid: u64,

    fn decide(ctx: ?*anyopaque, tool_name: []const u8, input_json: []const u8) Decision {
        const self: *DaemonDecider = @ptrCast(@alignCast(ctx.?));
        return self.ask(tool_name, input_json) catch Decision.init(.denied, null);
    }

    fn ask(self: *DaemonDecider, tool_name: []const u8, input_json: []const u8) !Decision {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const result = try self.call(arena_state.allocator(), .cc_approval_result, .{ .cc_approval = .{
            .sid = self.sid,
            .tool = tool_name,
            .args_json = input_json,
        } });
        return Decision.init(result.decision, result.message);
    }

    /// One request, asked again if the daemon restarts (graceful handover)
    /// before answering: its connection ends, or it refuses the request
    /// while its successor starts. Requests a restarting daemon refuses were
    /// never acted on, so asking again cannot do anything twice. Gives up
    /// after `restart_retry_ms` without an answer.
    fn call(
        self: *DaemonDecider,
        arena: std.mem.Allocator,
        comptime tag: std.meta.Tag(proto.DaemonMsg),
        request: proto.ClientMsg,
    ) !@FieldType(proto.DaemonMsg, @tagName(tag)) {
        return self.callWithRetry(arena, tag, request, true);
    }

    fn callWithRetry(
        self: *DaemonDecider,
        arena: std.mem.Allocator,
        comptime tag: std.meta.Tag(proto.DaemonMsg),
        request: proto.ClientMsg,
        retry_after_send: bool,
    ) !@FieldType(proto.DaemonMsg, @tagName(tag)) {
        const started = nowMs(self.io);
        var delay_ms: i64 = 100;
        while (true) {
            if (self.callOnce(arena, tag, request, retry_after_send)) |result| return result else |err| switch (err) {
                error.OutOfMemory, error.DaemonError, error.DaemonDisconnected => return err,
                // Refused while restarting, or the connection ended before
                // a non-idempotent request was sent.
                else => {
                    if (nowMs(self.io) - started > restart_retry_ms) return err;
                    self.io.sleep(.fromMilliseconds(delay_ms), .awake) catch return err;
                    delay_ms = @min(delay_ms * 2, 1000);
                },
            }
        }
    }

    fn callOnce(
        self: *DaemonDecider,
        arena: std.mem.Allocator,
        comptime tag: std.meta.Tag(proto.DaemonMsg),
        request: proto.ClientMsg,
        retry_after_send: bool,
    ) !@FieldType(proto.DaemonMsg, @tagName(tag)) {
        const conn = try attach.connect(self.gpa, self.io, self.environ, self.self_exe);
        defer conn.deinit();
        try conn.send(request);
        while (true) {
            const msg = conn.recv(arena) catch |err| {
                if (!retry_after_send) return error.DaemonDisconnected;
                return err;
            };
            if (msg == tag) return @field(msg, @tagName(tag));
            if (msg == .err) {
                if (std.mem.eql(u8, msg.err.code, "restarting")) return error.DaemonRestarting;
                std.log.err("daemon: {s}: {s}", .{ msg.err.code, msg.err.msg });
                return error.DaemonError;
            }
        }
    }

    /// Claude Code starts this bridge in the session's directory.
    fn loadImage(ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror!show_image.Loaded {
        const self: *DaemonDecider = @ptrCast(@alignCast(ctx.?));
        const cwd = try Io.Dir.cwd().realPathFileAlloc(self.io, ".", gpa);
        defer gpa.free(cwd);
        return show_image.load(gpa, self.io, path, cwd);
    }

    fn agentTool(ctx: ?*anyopaque, gpa: std.mem.Allocator, name: []const u8, args_json: []const u8) ?AgentToolResult {
        const self: *DaemonDecider = @ptrCast(@alignCast(ctx.?));
        return self.forwardAgentTool(gpa, name, args_json) catch null;
    }

    /// The connection lives as long as the call: wait_for_session and task /
    /// task_batch answer only when the target turn(s) end. Never retry task
    /// tools after the request is sent so a crash cannot double-spawn children.
    fn forwardAgentTool(self: *DaemonDecider, gpa: std.mem.Allocator, name: []const u8, args_json: []const u8) !AgentToolResult {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const result = try self.callWithRetry(
            arena_state.allocator(),
            .agent_tool_result,
            .{ .agent_tool = .{ .request_id = 1, .sid = self.sid, .name = name, .args_json = args_json } },
            !task_tool.isTool(name),
        );
        return .{ .text = try gpa.dupe(u8, result.output), .ok = result.status == .ok };
    }

    fn askQuestion(ctx: ?*anyopaque, question: []const u8, options_json: []const u8) QuestionAnswer {
        const self: *DaemonDecider = @ptrCast(@alignCast(ctx.?));
        return self.forwardQuestion(question, options_json) catch QuestionAnswer.init(null);
    }

    fn forwardQuestion(self: *DaemonDecider, question: []const u8, options_json: []const u8) !QuestionAnswer {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const result = try self.call(arena_state.allocator(), .cc_question_result, .{ .cc_question = .{
            .sid = self.sid,
            .question = question,
            .options_json = options_json,
        } });
        return QuestionAnswer.init(result.answer);
    }
};

/// Handle one JSON-RPC line; null means no reply (notifications, garbage).
/// Returned reply is gpa-owned, newline not included.
pub fn handleLine(gpa: std.mem.Allocator, line: []const u8, decider: Decider) ?[]u8 {
    const Rpc = struct {
        id: ?std.json.Value = null,
        method: []const u8 = "",
        params: ?std.json.Value = null,
    };
    var parsed = std.json.parseFromSlice(Rpc, gpa, line, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const rpc = parsed.value;
    // Notifications (no id) never get replies, whatever the method.
    const id = rpc.id orelse return null;

    if (std.mem.eql(u8, rpc.method, "initialize")) {
        const requested: []const u8 = blk: {
            const params = rpc.params orelse break :blk default_protocol_version;
            if (params != .object) break :blk default_protocol_version;
            const v = params.object.get("protocolVersion") orelse break :blk default_protocol_version;
            break :blk if (v == .string) v.string else default_protocol_version;
        };
        const EmptyObj = struct {};
        const result = std.json.Stringify.valueAlloc(gpa, .{
            .protocolVersion = requested,
            .capabilities = .{ .tools = EmptyObj{} },
            .serverInfo = .{ .name = "marlin-approval-bridge", .version = build_options.version },
        }, .{}) catch return null;
        defer gpa.free(result);
        return rpcResult(gpa, id, result);
    }
    if (std.mem.eql(u8, rpc.method, "ping")) return rpcResult(gpa, id, "{}");
    if (std.mem.eql(u8, rpc.method, "tools/list")) {
        if (decider.agent_tool != null) return toolsWithSessions(gpa, id, decider.approve, decider.tasks);
        return rpcResult(gpa, id, base_tools_json);
    }
    if (std.mem.eql(u8, rpc.method, "tools/call")) {
        return handleToolCall(gpa, id, rpc.params, decider);
    }
    return rpcError(gpa, id, -32601, "method not found");
}

const default_protocol_version = "2025-06-18";

const base_tools_json =
    \\{"tools":[{"name":"approve","description":"Forward one Claude Code permission prompt to the marlin approval gate.","inputSchema":{"type":"object","properties":{"tool_name":{"type":"string"},"input":{"type":"object"}},"required":["tool_name","input"]}},{"name":"show_image","description":"Show the user an image file (PNG or JPEG, up to 8 MB) inline in their Marlin transcript: a chart, screenshot, or diagram you made or found. You see the image too.","inputSchema":{"type":"object","properties":{"path":{"type":"string","description":"The image file: absolute, or relative to the working directory"}},"required":["path"]}},{"name":"ask_user","description":"Ask the user a multiple-choice question, rendered as an interactive picker in their Marlin terminal. Use this whenever you would otherwise list options in prose and ask them to reply. The turn pauses until they answer; the result is the chosen option's exact text, or the user's own typed words.","inputSchema":{"type":"object","properties":{"question":{"type":"string","description":"The complete question, ending in a question mark"},"options":{"type":"array","items":{"type":"string"},"minItems":2,"maxItems":9,"description":"Distinct, mutually exclusive choices. No 'Other' option; the user can always type their own answer instead."}},"required":["question","options"]}}]}
;

fn handleToolCall(gpa: std.mem.Allocator, id: std.json.Value, params: ?std.json.Value, decider: Decider) ?[]u8 {
    const p = params orelse return rpcError(gpa, id, -32602, "missing params");
    if (p != .object) return rpcError(gpa, id, -32602, "params must be an object");
    const name = p.object.get("name") orelse return rpcError(gpa, id, -32602, "missing tool name");
    if (name != .string) return rpcError(gpa, id, -32602, "unknown tool");
    if (std.mem.eql(u8, name.string, "ask_user"))
        return handleAskUser(gpa, id, p, decider);
    if (std.mem.eql(u8, name.string, show_image.spec_name))
        return handleShowImage(gpa, id, p, decider);
    if (sessions_tool.isTool(name.string)) {
        if (!decider.tasks and (std.mem.eql(u8, name.string, sessions_tool.message_name) or std.mem.eql(u8, name.string, sessions_tool.pane_name)))
            return rpcError(gpa, id, -32602, "unknown tool");
        return handleAgentTool(gpa, id, name.string, p, decider);
    }
    if (decider.tasks and task_tool.isTool(name.string))
        return handleAgentTool(gpa, id, name.string, p, decider);
    if (!std.mem.eql(u8, name.string, "approve") or !decider.approve)
        return rpcError(gpa, id, -32602, "unknown tool");

    // Anything malformed decides as a deny, not a protocol error: Claude
    // Code treats tool errors as prompt failures and the turn dies with it.
    var tool_name: []const u8 = "";
    var input_json: []const u8 = "{}";
    var input_owned: ?[]u8 = null;
    defer if (input_owned) |owned| gpa.free(owned);
    if (p.object.get("arguments")) |arguments| {
        if (arguments == .object) {
            if (arguments.object.get("tool_name")) |tn| {
                if (tn == .string) tool_name = tn.string;
            }
            if (arguments.object.get("input")) |input| {
                input_owned = std.json.Stringify.valueAlloc(gpa, input, .{}) catch null;
                if (input_owned) |owned| input_json = owned;
            }
        }
    }
    const decision: Decision = if (tool_name.len == 0)
        Decision.init(.denied, null)
    else
        decider.decide(decider.ctx, tool_name, input_json);

    const payload = switch (decision.answer) {
        .granted => std.fmt.allocPrint(gpa,
            \\{{"behavior":"allow","updatedInput":{s}}}
        , .{input_json}) catch return null,
        .denied => blk: {
            const text = decision.message() orelse "denied via marlin approval";
            const escaped_msg = std.json.Stringify.valueAlloc(gpa, text, .{}) catch return null;
            defer gpa.free(escaped_msg);
            break :blk std.fmt.allocPrint(gpa,
                \\{{"behavior":"deny","message":{s}}}
            , .{escaped_msg}) catch return null;
        },
    };
    defer gpa.free(payload);

    // The permission payload travels as the text of one MCP content block.
    const escaped = std.json.Stringify.valueAlloc(gpa, payload, .{}) catch return null;
    defer gpa.free(escaped);
    const result = std.fmt.allocPrint(gpa,
        \\{{"content":[{{"type":"text","text":{s}}}]}}
    , .{escaped}) catch return null;
    defer gpa.free(result);
    return rpcResult(gpa, id, result);
}

/// ask_user: forward the question to the daemon's picker and return the
/// user's answer as the tool result text. A dismissed question (interrupt)
/// reports itself as such — a fact for the model, never a protocol error.
fn handleAskUser(gpa: std.mem.Allocator, id: std.json.Value, p: std.json.Value, decider: Decider) ?[]u8 {
    const forward = decider.ask_question orelse
        return rpcError(gpa, id, -32602, "ask_user unavailable");
    var question: []const u8 = "";
    var options_owned: ?[]u8 = null;
    defer if (options_owned) |owned| gpa.free(owned);
    if (p.object.get("arguments")) |arguments| {
        if (arguments == .object) {
            if (arguments.object.get("question")) |q| {
                if (q == .string) question = q.string;
            }
            if (arguments.object.get("options")) |options| {
                options_owned = std.json.Stringify.valueAlloc(gpa, options, .{}) catch null;
            }
        }
    }
    const answer: QuestionAnswer = if (question.len == 0 or options_owned == null)
        QuestionAnswer.init(null)
    else
        forward(decider.ctx, question, options_owned.?);

    const text = answer.answer() orelse "The user dismissed the question without answering; proceed with your best judgment.";
    const escaped = std.json.Stringify.valueAlloc(gpa, text, .{}) catch return null;
    defer gpa.free(escaped);
    const result = std.fmt.allocPrint(gpa,
        \\{{"content":[{{"type":"text","text":{s}}}]}}
    , .{escaped}) catch return null;
    defer gpa.free(result);
    return rpcResult(gpa, id, result);
}

/// tools/list with the tools for other sessions (and task/task_batch for root
/// sessions) after approve and ask_user, from the same specs the native agent
/// gets.
fn toolsWithSessions(gpa: std.mem.Allocator, id: std.json.Value, approve: bool, include_tasks: bool) ?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Tool = struct { name: []const u8, description: []const u8, inputSchema: std.json.Value };
    const base = std.json.parseFromSliceLeaky(struct { tools: []Tool }, arena, base_tools_json, .{}) catch return null;
    var tools: std.ArrayList(Tool) = .empty;
    for (base.tools) |tool| {
        if (!approve and std.mem.eql(u8, tool.name, "approve")) continue;
        tools.append(arena, tool) catch return null;
    }
    for (sessions_tool.specs) |spec| {
        if (!include_tasks and spec.mutating) continue;
        tools.append(arena, .{
            .name = spec.name,
            .description = spec.description,
            .inputSchema = std.json.parseFromSliceLeaky(std.json.Value, arena, spec.schema, .{}) catch return null,
        }) catch return null;
    }
    if (include_tasks) {
        for (task_tool.specs) |spec| tools.append(arena, .{
            .name = spec.name,
            .description = spec.description,
            .inputSchema = std.json.parseFromSliceLeaky(std.json.Value, arena, spec.schema, .{}) catch return null,
        }) catch return null;
    }
    const result = std.json.Stringify.valueAlloc(arena, .{ .tools = tools.items }, .{}) catch return null;
    return rpcResult(gpa, id, result);
}

/// show_image: the image goes back as MCP image content, which Claude Code
/// shows its model and echoes in its stream, where the guest translation
/// stores it as the tool result's attachment (drawn inline).
fn handleShowImage(gpa: std.mem.Allocator, id: std.json.Value, p: std.json.Value, decider: Decider) ?[]u8 {
    const loader = decider.load_image orelse return rpcError(gpa, id, -32602, "show_image unavailable");
    const path: []const u8 = blk: {
        const arguments = p.object.get("arguments") orelse break :blk "";
        if (arguments != .object) break :blk "";
        const value = arguments.object.get("path") orelse break :blk "";
        break :blk if (value == .string) value.string else "";
    };
    const Text = struct { type: []const u8 = "text", text: []const u8 };
    const loaded = loader(decider.ctx, gpa, path) catch |err| {
        const text = show_image.failureText(gpa, path, err) catch return null;
        defer gpa.free(text);
        const result = std.json.Stringify.valueAlloc(gpa, .{ .content = &[_]Text{.{ .text = text }}, .isError = true }, .{}) catch return null;
        defer gpa.free(result);
        return rpcResult(gpa, id, result);
    };
    defer gpa.free(loaded.bytes);
    const encoder = std.base64.standard.Encoder;
    const data = gpa.alloc(u8, encoder.calcSize(loaded.bytes.len)) catch return null;
    defer gpa.free(data);
    _ = encoder.encode(data, loaded.bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(loaded.bytes, &digest, .{});
    const note = std.fmt.allocPrint(gpa, "Shown to the user: {s}" ++ show_image.receipt_marker ++ "{x}", .{ loaded.name, &digest }) catch return null;
    defer gpa.free(note);
    const Image = struct { type: []const u8 = "image", data: []const u8, mimeType: []const u8 };
    const result = std.json.Stringify.valueAlloc(gpa, .{
        .content = .{ Image{ .data = data, .mimeType = loaded.mime }, Text{ .text = note } },
    }, .{}) catch return null;
    defer gpa.free(result);
    return rpcResult(gpa, id, result);
}

/// A tool for other sessions: forwarded to the daemon; its text is the
/// result, an error flagged as such so the model reads it as one.
fn handleAgentTool(gpa: std.mem.Allocator, id: std.json.Value, name: []const u8, p: std.json.Value, decider: Decider) ?[]u8 {
    const forward = decider.agent_tool orelse return rpcError(gpa, id, -32602, "unknown tool");
    const args_json = if (p.object.get("arguments")) |arguments|
        std.json.Stringify.valueAlloc(gpa, arguments, .{}) catch return null
    else
        gpa.dupe(u8, "{}") catch return null;
    defer gpa.free(args_json);
    const answer = forward(decider.ctx, gpa, name, args_json);
    defer if (answer) |a| gpa.free(a.text);
    const text = if (answer) |a| a.text else "error: could not reach the Marlin daemon";
    const ok = if (answer) |a| a.ok else false;
    const result = std.json.Stringify.valueAlloc(gpa, .{
        .content = &[_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = text }},
        .isError = !ok,
    }, .{}) catch return null;
    defer gpa.free(result);
    return rpcResult(gpa, id, result);
}

fn rpcResult(gpa: std.mem.Allocator, id: std.json.Value, result_json: []const u8) ?[]u8 {
    const id_json = std.json.Stringify.valueAlloc(gpa, id, .{}) catch return null;
    defer gpa.free(id_json);
    return std.fmt.allocPrint(gpa,
        \\{{"jsonrpc":"2.0","id":{s},"result":{s}}}
    , .{ id_json, result_json }) catch null;
}

fn rpcError(gpa: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) ?[]u8 {
    const id_json = std.json.Stringify.valueAlloc(gpa, id, .{}) catch return null;
    defer gpa.free(id_json);
    return std.fmt.allocPrint(gpa,
        \\{{"jsonrpc":"2.0","id":{s},"error":{{"code":{d},"message":"{s}"}}}}
    , .{ id_json, code, message }) catch null;
}

// ---------------------------------------------------------------- tests --
