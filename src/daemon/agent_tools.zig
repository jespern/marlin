//! Inter-session agent tools (`sessions`, `read_session`, `message_session`,
//! `wait_for_session`), external MCP attention/approval/answer tools, and
//! bridged guest `task` / `task_batch` delegation. Split out of daemon.zig;
//! operates on `*daemon.Daemon`.

const std = @import("std");

const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;
const Session = daemon_mod.Session;
const AgentReply = daemon_mod.AgentReply;
const AgentResult = daemon_mod.AgentResult;
const BridgeTaskBatch = daemon_mod.BridgeTaskBatch;
const BridgeTaskSlot = daemon_mod.BridgeTaskSlot;
const block = @import("../core/block.zig");
const ids = @import("../core/ids.zig");
const proto = @import("../core/proto.zig");
const session_handle = @import("../core/session_handle.zig");
const approval = @import("approval.zig");
const attention = @import("attention.zig");
const sessions_tool = @import("tools/sessions.zig");
const task_tool = @import("tools/task.zig");

const AgentPeer = struct {
    sid: u64,
    handle: []const u8,
    title: []const u8,
    model: []const u8,
    cwd: []const u8,
    state: proto.SessionState,
    parent: bool,
};

const Waiting = struct { session: *Session, id: u64 };
const FormattedBatch = struct { output: []const u8, status: block.ToolStatus, owned: bool };

/// Run one agent tool call from session `caller_sid`, or with sid 0 from
/// the assistant outside Marlin named `outside`, and answer it, now or
/// (wait_for_session on a working session) when that turn ends.
pub fn agentTool(self: *Daemon, caller_sid: u64, outside: []const u8, name: []const u8, args_json: []const u8, reply: AgentReply) void {
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = runAgentTool(self, arena, caller_sid, outside, name, args_json, reply) catch |err|
        AgentResult{ .text = std.fmt.allocPrint(arena, "error: {t}", .{err}) catch "error", .status = .err };
    if (!result.parked) finishAgentTool(self, reply, result.text, result.status);
}

pub fn finishAgentTool(self: *Daemon, reply: AgentReply, output: []const u8, status: block.ToolStatus) void {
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

fn runAgentTool(self: *Daemon, arena: std.mem.Allocator, caller_sid: u64, outside: []const u8, name: []const u8, args_json: []const u8, reply: AgentReply) !AgentResult {
    if (task_tool.isTool(name)) return runBridgeTask(self, arena, caller_sid, name, args_json, reply);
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

    if (std.mem.eql(u8, name, attention.attention_name)) return .{ .text = try attentionLog(self, arena, args_json, peers, known) };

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

    if (std.mem.eql(u8, name, sessions_tool.pane_name)) {
        if (from_outside) return .{ .text = "requires a foreground Marlin session", .status = .denied };
        const caller = (try self.getOrLoadSession(caller_sid)) orelse return error.NoSession;
        if (caller.kind != .root or caller.plan_mode) return .{ .text = "read-only sessions cannot open panes", .status = .denied };
        const Context = struct {
            daemon: *Daemon,
            source: u64,
            target: u64,
            sent: bool = false,
            fn send(ctx: *@This(), client: *daemon_mod.Client) void {
                if (!client.said_hello or !client.watches_sessions or !client.subscribed(ctx.source)) return;
                ctx.daemon.sendTo(client, .{ .show_pane = .{ .sid = ctx.source, .target_sid = ctx.target } });
                ctx.sent = true;
            }
        };
        var ctx = Context{ .daemon = self, .source = caller_sid, .target = target_sid };
        self.forEachClient(&ctx, Context.send);
        if (!ctx.sent) return .{ .text = "no terminal watching this session", .status = .err };
        return .{ .text = "Requested a pane on watching terminals. Display is not confirmed." };
    }
    if (std.mem.eql(u8, name, sessions_tool.message_name)) {
        const args = std.json.parseFromSliceLeaky(sessions_tool.MessageArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
            return .{ .text = "error: give handle and text", .status = .err };
        const text = std.mem.trim(u8, args.text, " \t\r\n");
        if (text.len == 0) return .{ .text = "error: the message is empty", .status = .err };
        // An outside caller has no turn to count against and starts a
        // chain rather than continuing one.
        const caller: ?*Session = if (from_outside) null else (try self.getOrLoadSession(caller_sid)) orelse return error.NoSession;
        // Enforce read-only / plan-mode isolation server-side so guest bridges
        // cannot bypass it by steering a writable root session.
        if (caller) |c| {
            if (c.kind != .root or c.plan_mode) {
                return .{ .text = "not sent: read-only and plan-mode sessions may inspect other sessions, not message them", .status = .denied };
            }
            if (c.agent_messages_sent >= sessions_tool.max_hops) {
                return .{ .text = try std.fmt.allocPrint(arena, "not sent: this turn has reached its limit of {d} inter-session messages. Tell the user what you need instead.", .{sessions_tool.max_hops}), .status = .denied };
            }
        }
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
            if (caller) |c| {
                c.agent_messages_sent +|= 1;
                const got = try session.agent_hops_from.getOrPut(self.gpa, caller_sid);
                got.value_ptr.* = if (got.found_existing) @max(got.value_ptr.*, hops) else hops;
            }
            self.publishQueue(session);
            releaseWaitsForInput(self, target_sid, sender);
            return .{ .text = try std.fmt.allocPrint(arena, "Delivered to {s} \"{s}\". It is busy and reads it between its steps. Call wait_for_session to get its answer.", .{ target.handle, target.title }) };
        }
        if (caller) |c| c.agent_messages_sent +|= 1;
        session.startAgentChain(hops);
        self.startTurnJob(session, message, &.{}, false, text, false, sender) catch |err| {
            if (err == error.SessionBusy) return .{ .text = "not sent: that session just started a turn; try again", .status = .err };
            return err;
        };
        return .{ .text = try std.fmt.allocPrint(arena, "Delivered to {s} \"{s}\". It was idle and has started on it. Call wait_for_session to get its answer.", .{ target.handle, target.title }) };
    }

    if (std.mem.eql(u8, name, sessions_tool.wait_name)) {
        if (target.state == .running or target.state == .awaiting_approval) {
            if (caller_sid != 0 and waitCreatesCycle(self, caller_sid, target_sid))
                return .{ .text = try std.fmt.allocPrint(arena, "not waiting: {s} is waiting for you (directly or via another session), so neither would ever finish. Answer it with message_session instead.", .{target.handle}), .status = .err };
            try self.agent_waits.append(self.gpa, .{ .caller = caller_sid, .target = target_sid, .reply = reply });
            return .{ .text = "", .parked = true };
        }
        return .{ .text = try agentWaitAnswer(self, arena, target_sid) };
    }

    if (std.mem.eql(u8, name, attention.approve_name)) {
        const args = std.json.parseFromSliceLeaky(attention.ApproveArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
            return .{ .text = "error: give handle, approval_id and decision", .status = .err };
        const verdict: approval.Verdict = if (std.mem.eql(u8, args.decision, "allow")) .approved else if (std.mem.eql(u8, args.decision, "deny")) .denied else return .{ .text = "error: decision is allow or deny", .status = .err };
        const waiting = waitingOn(self, arena, target_sid, .approval, args.approval_id) orelse
            return .{ .text = try std.fmt.allocPrint(arena, "not answered: {s} is not waiting on that approval (any more); see attention", .{target.handle}), .status = .err };
        answerApproval(self, waiting.session, waiting.id, verdict);
        return .{ .text = try std.fmt.allocPrint(arena, "{s} in {s} \"{s}\".", .{ if (verdict == .approved) "Allowed" else "Denied", target.handle, target.title }) };
    }

    if (std.mem.eql(u8, name, attention.answer_name)) {
        const args = std.json.parseFromSliceLeaky(attention.AnswerArgs, arena, args_json, .{ .ignore_unknown_fields = true }) catch
            return .{ .text = "error: give handle, question_id and answer", .status = .err };
        const answer = std.mem.trim(u8, args.answer, " \t\r\n");
        if (answer.len == 0 or answer.len > 8192) return .{ .text = "error: answers are 1..8192 bytes", .status = .err };
        const waiting = waitingOn(self, arena, target_sid, .question, args.question_id) orelse
            return .{ .text = try std.fmt.allocPrint(arena, "not answered: {s} is not waiting on that question (any more); see attention", .{target.handle}), .status = .err };
        try answerQuestion(self, waiting.session, waiting.id, answer);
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
pub fn answerApproval(self: *Daemon, session: *Session, id: u64, verdict: approval.Verdict) void {
    if (!session.gate.resolve(self.io, id, verdict))
        self.resolveCcPending(session, id, verdict);
}

/// Answer question `id`: the native gate, else a parked bridge question.
/// First answer wins.
pub fn answerQuestion(self: *Daemon, session: *Session, id: u64, answer: []const u8) !void {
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
        const text = agentWaitAnswer(self, arena_state.allocator(), sid) catch "error: could not read that session";
        finishAgentTool(self, w.reply, text, .ok);
    }
}

/// `caller` stops waiting (interrupted): answer its waits with `text`.
pub fn releaseAgentWaits(self: *Daemon, caller: u64, text: []const u8, status: block.ToolStatus) void {
    var i: usize = 0;
    while (i < self.agent_waits.items.len) {
        const w = self.agent_waits.items[i];
        if (w.caller != caller) {
            i += 1;
            continue;
        }
        _ = self.agent_waits.orderedRemove(i);
        finishAgentTool(self, w.reply, text, status);
    }
}

/// Input reached session `sid` while it may be parked in wait_for_session:
/// end those waits, so it takes its next step and reads the input. Left
/// waiting, it held every message (often from the very session it waited
/// on) and everything the user typed until that other turn ended.
pub fn releaseWaitsForInput(self: *Daemon, sid: u64, who: []const u8) void {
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
        finishAgentTool(self, w.reply, text, .ok);
    }
}

/// A bridge connection went away: its waits have no one to answer.
pub fn dropClientAgentWaits(self: *Daemon, client_id: u64) void {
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
        const formatted = formatBridgeTaskBatch(self, batch);
        defer if (formatted.owned) self.gpa.free(formatted.output);
        return .{ .text = try arena.dupe(u8, formatted.output), .status = formatted.status };
    }
    self.bridge_tasks.appendAssumeCapacity(batch);
    return .{ .text = "", .parked = true };
}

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

pub fn resolveBridgeTaskSlot(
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
        finishAgentTool(self, batch.reply, batch.slots[0].output orelse "", batch.slots[0].status);
        return;
    }
    const formatted = formatBridgeTaskBatch(self, batch);
    defer if (formatted.owned) self.gpa.free(formatted.output);
    finishAgentTool(self, batch.reply, formatted.output, formatted.status);
}

/// A bridge connection went away mid-task: cancel orphaned children and
/// release the parked batch so no turn hangs or leaks.
pub fn dropClientBridgeTasks(self: *Daemon, client_id: u64) void {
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
                        daemon_mod.cancelActiveSession(self, session);
                    },
                    .future => {},
                };
            }
            batch.deinit(self.gpa);
        } else i += 1;
    }
}

fn agentStateLabel(state: proto.SessionState) []const u8 {
    return switch (state) {
        .idle, .done => "idle",
        .running => "running",
        .awaiting_approval => "waiting on the user",
        .err => "stopped with an error",
    };
}

/// True when adding edge `caller -> target` would close a cycle in
/// `self.agent_waits` (catching both 2-node and 3+ node deadlocks).
fn waitCreatesCycle(self: *Daemon, caller: u64, target: u64) bool {
    var stack_buf: [64]u64 = undefined;
    var visited_buf: [64]u64 = undefined;
    var stack_len: usize = 0;
    var visited_len: usize = 0;
    stack_buf[0] = target;
    stack_len = 1;
    while (stack_len > 0) {
        stack_len -= 1;
        const cur = stack_buf[stack_len];
        if (cur == caller) return true;
        var seen = false;
        for (visited_buf[0..visited_len]) |v| if (v == cur) {
            seen = true;
            break;
        };
        if (seen) continue;
        if (visited_len < visited_buf.len) {
            visited_buf[visited_len] = cur;
            visited_len += 1;
        }
        for (self.agent_waits.items) |w| {
            if (w.caller == cur and stack_len < stack_buf.len) {
                stack_buf[stack_len] = w.target;
                stack_len += 1;
            }
        }
    }
    return false;
}
