//! A real turn and a real shell in two sessions. The provider pauses on a
//! pipe, then the approval gate holds the turn while clients come and go.
const std = @import("std");
const proto = @import("proto");
const soak = @import("soak.zig");
const runner = @import("e2e_runner.zig");
const Conn = runner.ProtocolConn;
const Allocator = std.mem.Allocator;
const recv = runner.recvTagBounded;
const number = runner.uintField;

const Steering = struct {
    sid: u64,
    request: u64 = 1,
    kept: std.ArrayList([]const u8) = .empty,

    fn ack(self: *Steering, conn: *Conn, arena: Allocator) !void {
        const ok = try recv(conn, arena, "ok");
        if (number(ok, "request_id") != self.request) return error.InputAckMismatch;
        self.request += 1;
    }

    fn queue(self: *Steering, conn: *Conn, arena: Allocator) ![]const proto.QueuedInput {
        const update = try recv(conn, arena, "queued");
        if (number(update, "sid") != self.sid) return error.WrongQueue;
        const items = update.get("items") orelse return error.MissingQueue;
        const actual = try std.json.parseFromValueLeaky([]const proto.QueuedInput, arena, items, .{ .ignore_unknown_fields = true });
        if (actual.len != self.kept.items.len) return error.QueueLengthChanged;
        for (actual, self.kept.items) |item, want| {
            if (item.sent or !std.mem.eql(u8, item.input.text, want)) return error.QueueOrderChanged;
        }
        return actual;
    }

    fn exercise(self: *Steering, conn: *Conn, arena: Allocator, random: std.Random, phase: []const u8) !void {
        const count = random.intRangeAtMost(usize, 2, 6);
        const drop = random.uintLessThan(usize, count);
        const retract_at = random.intRangeAtMost(usize, drop, count - 1);
        const base = self.kept.items.len;
        for (0..count) |i| {
            const value = try std.fmt.allocPrint(arena, "{s}-{s}-{d}", .{ if (i == drop) "drop" else "keep", phase, i });
            try conn.send(proto.ClientMsg{ .input = .{ .sid = self.sid, .text = value, .request_id = self.request } });
            try self.ack(conn, arena);
            try self.kept.append(arena, value);
            const items = try self.queue(conn, arena);
            if (i == retract_at) {
                const id = items[base + drop].id;
                try conn.send(proto.ClientMsg{ .unqueue = .{ .sid = self.sid, .id = id, .request_id = self.request } });
                try self.ack(conn, arena);
                _ = self.kept.orderedRemove(base + drop);
                _ = try self.queue(conn, arena);
            }
        }
    }

    // Replay exactly this turn, including after a handover.
    fn verify(self: *const Steering, conn: *Conn, arena: Allocator, decision: proto.ApprovalAnswer, approval_id: []const u8, next: *u64) !u64 {
        try conn.send(proto.ClientMsg{ .sub = if (next.* == 1)
            .{ .sid = self.sid, .from_seq = 1, .tail_limit = 64 }
        else
            .{ .sid = self.sid, .from_seq = next.*, .replay_limit = 64 } });
        var steers: usize = 0;
        var approvals: usize = 0;
        var calls: usize = 0;
        var results: usize = 0;
        var answers: usize = 0;
        var turn_id: ?u64 = null;
        while (true) {
            const msg = try runner.recvBounded(conn, arena);
            if (runner.tagObject(msg, "err") != null) return error.ReplayFailed;
            if (msg != .object) return error.InvalidReplay;
            if (msg.object.get("replay_done")) |payload| {
                const end = try std.json.parseFromValueLeaky(@FieldType(proto.DaemonMsg, "replay_done"), arena, payload, .{ .ignore_unknown_fields = true });
                if (end.sid != self.sid or end.has_older or end.has_newer or end.newest_seq + 1 != next.*) return error.IncompleteReplay;
                break;
            }
            const payload = msg.object.get("blk") orelse continue;
            const event = try std.json.parseFromValueLeaky(@FieldType(proto.DaemonMsg, "blk"), arena, payload, .{ .ignore_unknown_fields = true });
            if (event.sid != self.sid) return error.WrongTranscript;
            if (event.b.seq != next.*) return error.ReplayGap;
            next.* += 1;
            switch (event.b.body) {
                .user_msg => |m| {
                    if (!std.mem.eql(u8, m.text, "live turn")) return error.WrongPrompt;
                    if (turn_id != null) return error.DuplicatePrompt;
                    turn_id = event.b.turn_id;
                },
                .steer => |m| {
                    if (steers >= self.kept.items.len or !std.mem.eql(u8, m.text, self.kept.items[steers])) return error.SteerMismatch;
                    steers += 1;
                },
                .tool_call => |call| {
                    if (!std.mem.eql(u8, call.call_id, "live_call") or !std.mem.eql(u8, call.name, "bash")) return error.WrongTool;
                    calls += 1;
                },
                .approval => |a| {
                    const expected: @TypeOf(a.decision) = if (decision == .granted) .granted else .denied;
                    if (!std.mem.eql(u8, a.approval_id, approval_id) or !std.mem.eql(u8, a.call_id, "live_call") or a.decision != expected) return error.ApprovalMismatch;
                    approvals += 1;
                },
                .tool_result => |result| {
                    const expected: @TypeOf(result.status) = if (decision == .granted) .ok else .denied;
                    if (!std.mem.eql(u8, result.call_id, "live_call") or result.status != expected) return error.ToolResultMismatch;
                    results += 1;
                },
                .assistant_msg => |m| {
                    if (!std.mem.eql(u8, m.text, "turn complete")) return error.WrongAnswer;
                    answers += 1;
                },
                else => {},
            }
        }
        if (calls != 1 or approvals != 1 or answers != 1 or results != 1 or steers != self.kept.items.len) return error.TranscriptMismatch;
        return turn_id orelse error.MissingPrompt;
    }
};

pub const Mode = union(enum) {
    fuzz: u64,
    soak: soak.Options,

    pub fn cycles(self: Mode) u32 {
        return switch (self) {
            .fuzz => 1,
            .soak => |opt| opt.cycles,
        };
    }
};

pub const Workspace = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    release: std.Io.File,
    groups: *std.ArrayList(std.posix.pid_t),
    tab: ?u64 = null,
    turn: ?u64 = null,
    next: u64 = 1,
    pid: ?u64 = null,

    fn connect(self: *const Workspace) !*Conn {
        return runner.connectProtocol(self.gpa, self.io, self.env);
    }
};

const Context = struct {
    round: u32,
    context_rows: u64,
    context_bytes: u64,

    // The first provider request reports what was loaded before this
    // turn. Require both counters so absent telemetry cannot pass as zero.
    fn read(conn: *Conn, arena: Allocator, sid: u64, turn_id: u64) !Context {
        try conn.send(proto.ClientMsg{ .diagnostics = .{ .sid = sid, .turn_limit = 1 } });
        const report = try recv(conn, arena, "diagnostics_result");
        if (number(report, "sid") != sid or number(report, "last_turn_id") != turn_id) return error.StaleDiagnostics;
        const rounds = report.get("last_rounds") orelse return error.MissingDiagnostics;
        if (rounds != .array or rounds.array.items.len == 0) return error.MissingDiagnostics;
        const first = try std.json.parseFromValueLeaky(Context, arena, rounds.array.items[0], .{ .ignore_unknown_fields = true });
        if (first.round != 0) return error.MissingDiagnostics;
        return first;
    }
};

const Observation = struct { resources: soak.Sample, context: Context };

pub fn run(workspace: Workspace, mode: Mode) !void {
    var state = workspace;
    const io = state.io;
    const first = switch (mode) {
        .fuzz => |seed| seed,
        .soak => |opt| opt.seed,
    };
    var handover_fds: ?usize = null;
    if (mode == .soak) runner.print(io, "cycle generation handover elapsed_ms rss_KiB open_fds children context_rows context_bytes\n", .{});
    for (0..mode.cycles()) |index| {
        var memory = std.heap.ArenaAllocator.init(state.gpa);
        defer memory.deinit();
        const handover = mode == .fuzz or (index + 1) % mode.soak.every == 0;
        const start = std.Io.Timestamp.now(io, .awake);
        const seed = first +% index;
        errdefer if (mode == .soak) runner.print(io, "failed cycle {d}, seed {d}\n", .{ index + 1, seed });
        const history = if (mode == .soak) mode.soak.history else null;
        if (try cycle(&state, memory.allocator(), seed, history, handover)) |observation| {
            const sample = observation.resources;
            const context = observation.context;
            const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
            const generation = 1 + (index + 1) / mode.soak.every;
            runner.print(io, "{d} {d} {} {d} {d} {d} {d} {d} {d}\n", .{
                index + 1, generation, handover, elapsed, sample.rss_kib, sample.descriptors, sample.children, context.context_rows, context.context_bytes,
            });
            const empty = index == 0 or history == .fixed;
            if ((context.context_rows == 0) != empty or (context.context_bytes == 0) != empty) return error.UnexpectedContextHistory;
            if (sample.children != 0) return error.ChildSurvived;
            // Only compare like-for-like snapshots of fresh successors.
            if (handover) {
                if (handover_fds) |baseline| {
                    if (sample.descriptors > baseline) return error.HandoverDescriptorGrowth;
                }
                handover_fds = sample.descriptors;
            }
        }
    }
}

fn cycle(state: *Workspace, arena: Allocator, seed: u64, history: ?soak.History, handover: bool) !?Observation {
    const measure = history != null;
    const io = state.io;
    const cwd = state.cwd;
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const decision: proto.ApprovalAnswer = if (random.boolean()) .granted else .denied;
    var phase: enum { shell_open, stream, approval, reconnect, reply, effect, handover, shell_resume, transcript } = .shell_open;
    errdefer std.debug.print("live turn failed during {t} with decision {t}\n", .{ phase, decision });
    const shell = try state.connect();
    defer shell.deinit();
    if (state.pid) |previous| if (previous != shell.daemon_pid) return error.UnexpectedDaemonRestart;
    state.pid = shell.daemon_pid;
    if (measure) {
        // Model a focused terminal. Otherwise each approval and completion
        // launches a notification helper that can outlive the idle event.
        try shell.send(proto.ClientMsg{ .presence = .{ .kind = .terminal, .active = true } });
        _ = try recv(shell, arena, "ok");
    }
    if (handover) try shell.send(proto.ClientMsg{ .handover_watch = .{} });
    if (state.tab == null) state.tab = (try runner.createIdleSession(shell, arena, cwd)).sid;
    var cols = random.intRangeAtMost(u16, 80, 140);
    try shell.send(proto.ClientMsg{ .shell_open = .{ .sid = state.tab.?, .cols = cols, .rows = 24 } });
    const id = number(try recv(shell, arena, "shell_opened"), "shell_id") orelse return error.ShellIdMissing;
    const value = random.intRangeAtMost(u32, 100, 99999);
    const command = try std.fmt.allocPrint(arena, "live={d}; echo before-$live\r", .{value});
    const before = try std.fmt.allocPrint(arena, "before-{d}", .{value});
    try runner.shellRoundTrip(shell, arena, id, command, before);

    // With no turn active the shell is the sole child. Register before
    // handover, while its parent is still the original daemon.
    const shell_exit: ?soak.ExitWatch = if (measure) watch: {
        const ids = try soak.childPids(arena, io, @intCast(shell.daemon_pid));
        if (ids.len != 1) return error.UnexpectedShellChildren;
        break :watch try soak.ExitWatch.init(ids[0]);
    } else null;
    defer if (shell_exit) |watch| watch.deinit();

    phase = .stream;
    var steering: Steering = undefined;
    var id_buf: [32]u8 = undefined;
    const approval_id = first: {
        const conn = try state.connect();
        defer conn.deinit();
        const sid = if (state.turn) |sid| existing: {
            try conn.send(proto.ClientMsg{ .sub = .{ .sid = sid } });
            try runner.pauseWaitState(conn, arena, sid, "none", "idle");
            break :existing sid;
        } else try runner.pauseCreate(conn, arena, cwd, "default");
        state.turn = sid;
        steering = .{ .sid = sid };
        try conn.send(proto.ClientMsg{ .input = .{ .sid = sid, .text = "live turn", .request_id = steering.request } });
        try steering.ack(conn, arena);
        const delta = try recv(conn, arena, "delta");
        if (number(delta, "sid") != sid) return error.WrongDelta;
        try steering.exercise(conn, arena, random, "stream");
        if (random.boolean()) {
            const observer = try state.connect();
            defer observer.deinit();
            try observer.send(proto.ClientMsg{ .sub = .{ .sid = sid } });
            const snapshot = try recv(observer, arena, "delta");
            const replaced = snapshot.get("replace") orelse return error.MissingStreamSnapshot;
            if (number(snapshot, "sid") != sid or replaced != .bool or !replaced.bool or
                !std.mem.eql(u8, runner.stringField(snapshot, "text") orelse "", runner.stringField(delta, "text") orelse return error.MissingDeltaText))
                return error.StreamReplayMismatch;
            _ = try steering.queue(observer, arena);
        }
        phase = .approval;
        try state.release.writeStreamingAll(io, "R");
        break :first try runner.waitApproval(conn, arena, sid, &id_buf);
    };
    {
        phase = .reconnect;
        const conn = try state.connect();
        defer conn.deinit();
        try conn.send(proto.ClientMsg{ .sub = .{ .sid = steering.sid, .from_seq = 0 } });
        var replay_buf: [32]u8 = undefined;
        const replay = try runner.waitApproval(conn, arena, steering.sid, &replay_buf);
        if (!std.mem.eql(u8, approval_id, replay)) return error.ApprovalReplayMismatch;
        _ = try steering.queue(conn, arena);
        try steering.exercise(conn, arena, random, "approval");
        if (random.boolean()) {
            try shell.send(proto.ClientMsg{ .shell_detach = .{ .shell_id = id } });
            cols = random.intRangeAtMost(u16, 80, 140);
            try runner.checkShellSnapshot(shell, arena, id, cols, before);
        }
        try runner.shellRoundTrip(shell, arena, id, "echo parked-$live\r", try std.fmt.allocPrint(arena, "parked-{d}", .{value}));

        phase = .reply;
        const peer = try state.connect();
        defer peer.deinit();
        // A second client must see the same unresolved approval even
        // after another viewer parks a shell or edits the pending queue.
        try peer.send(proto.ClientMsg{ .sub = .{ .sid = steering.sid, .from_seq = 0 } });
        var peer_buf: [32]u8 = undefined;
        const peer_id = try runner.waitApproval(peer, arena, steering.sid, &peer_buf);
        if (!std.mem.eql(u8, peer_id, approval_id)) return error.ApprovalReplayMismatch;
        const other: proto.ApprovalAnswer = if (decision == .granted) .denied else .granted;
        // The second reply is stale, even if it arrives on another connection.
        const first = if (random.boolean()) conn else peer;
        for ([_]*Conn{ first, if (first == peer) conn else peer }, [_]proto.ApprovalAnswer{ decision, other }) |client, answer| {
            try client.send(proto.ClientMsg{ .approve = .{ .sid = steering.sid, .approval_id = approval_id, .decision = answer } });
            _ = try recv(client, arena, "ok");
        }
        try runner.pauseWaitState(conn, arena, steering.sid, "none", "idle");
    }
    phase = .effect;
    const effect = try std.fs.path.join(arena, &.{ cwd, "live-effect" });
    if (std.Io.Dir.cwd().readFileAlloc(io, effect, arena, .limited(32))) |body| {
        if (decision != .granted or !std.mem.eql(u8, body, "ran")) return error.UnexpectedEffect;
        try std.Io.Dir.cwd().deleteFile(io, effect);
    } else |err| if (err != error.FileNotFound or decision == .granted) return err;

    var active = shell;
    defer if (active != shell) active.deinit();
    if (handover) {
        phase = .handover;
        const predecessor: ?soak.ExitWatch = if (measure) try soak.ExitWatch.init(@intCast(shell.daemon_pid)) else null;
        defer if (predecessor) |watch| watch.deinit();
        try shell.send(proto.ClientMsg{ .reboot = .{ .handover = true } });
        const token = try runner.waitHandoverToken(shell, arena);
        active = try state.connect();
        if (active.daemon_pid <= 1 or active.daemon_pid == shell.daemon_pid) return error.HandoverNoSuccessor;
        // Keep both groups for cleanup until the predecessor has exited.
        try state.groups.append(state.gpa, @intCast(active.daemon_pid));
        state.pid = active.daemon_pid;
        phase = .shell_resume;
        try active.send(proto.ClientMsg{ .handover_watch = .{} });
        try runner.checkShellSnapshot(active, arena, id, cols, before);
        try active.send(proto.ClientMsg{ .handover_arrived = .{ .token = token } });
        if (predecessor) |watch| {
            try watch.wait();
            if (state.groups.items.len > 1) _ = state.groups.swapRemove(state.groups.items.len - 2);
        }
    }
    try runner.shellRoundTrip(active, arena, id, "echo after-$((live+1))\r", try std.fmt.allocPrint(arena, "after-{d}", .{value + 1}));
    try active.send(proto.ClientMsg{ .shell_close = .{ .shell_id = id } });
    _ = try recv(active, arena, "shell_exited");
    if (shell_exit) |watch| try watch.wait();
    phase = .transcript;
    const turn_id = try steering.verify(active, arena, decision, approval_id, &state.next);
    const policy = history orelse return null;
    const context = try Context.read(active, arena, steering.sid, turn_id);
    // Keep exactly one connection open while sampling. The daemon closes
    // a disconnected client's descriptors asynchronously.
    const resources = try soak.Sample.read(arena, io, @intCast(active.daemon_pid));
    if (policy == .fixed) {
        // Leave the append-only log intact. Archive after sampling so both
        // modes still have the same active conversation and shell count.
        try active.send(proto.ClientMsg{ .session_archive = .{ .sid = steering.sid } });
        _ = try recv(active, arena, "ok");
        state.turn = null;
        state.next = 1;
    }
    return .{ .resources = resources, .context = context };
}
