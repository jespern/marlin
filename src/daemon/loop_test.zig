//! Unit tests for loop.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in loop.zig.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const block = @import("../core/block.zig");
const proto = @import("../core/proto.zig");
const ids = @import("../core/ids.zig");
const telemetry_ids = @import("../core/telemetry.zig");
const jsonx = @import("../core/jsonx.zig");
const config = @import("../core/config.zig");
const Store = @import("store.zig").Store;
const process_io = @import("process_io.zig");
const context = @import("context.zig");
const approval = @import("approval.zig");
const permissions = @import("permissions.zig");
const sandbox = @import("sandbox.zig");
const network_policy = @import("network_policy.zig");
const extensions = @import("extensions.zig");
const provider = @import("provider/provider.zig");
const openai = @import("provider/openai_compat.zig");
const anthropic = @import("provider/anthropic.zig");
const claude_code = @import("provider/claude_code.zig");
const codex = @import("provider/codex.zig");
const http = @import("provider/http.zig");
const sse = @import("provider/sse.zig");
const tools_registry = @import("tools/registry.zig");
const task_tool = @import("tools/task.zig");
const bash_tool = @import("tools/bash.zig");
const files_tool = @import("tools/files.zig");
const Effort = @import("../core/effort.zig").Effort;
const build_options = @import("build_options");

const loop = @import("loop.zig");
const repeat = @import("../testing/repeat.zig").repeat;
const AnthropicWireChecks = loop.AnthropicWireChecks;
const RunOpts = loop.RunOpts;
const SteeringWireChecks = loop.SteeringWireChecks;
const codex_turn = loop.codex_turn;
const environmentBlock = loop.environmentBlock;
const max_parallel_tool_workers = loop.max_parallel_tool_workers;
const openrouter_web_search_prompt = loop.openrouter_web_search_prompt;
const parallelChunkEnd = loop.parallelChunkEnd;
const projectInstructions = loop.projectInstructions;
const providerErrorNote = loop.providerErrorNote;
const runTaskBatch = loop.runTaskBatch;
const runTurn = loop.runTurn;
const stampPlanTimings = loop.stampPlanTimings;
const summarize = loop.summarize;
const toolAllowed = loop.toolAllowed;

test {
    std.testing.refAllDecls(loop);
}

test "native activity classifies processes and extracts useful detail" {
    try std.testing.expectEqual(proto.GuestActivityKind.process, loop.nativeActivityKind("bash"));
    try std.testing.expectEqual(proto.GuestActivityKind.agent, loop.nativeActivityKind("task"));
    try std.testing.expectEqual(proto.GuestActivityKind.agent, loop.nativeActivityKind("task_batch"));
    try std.testing.expectEqual(proto.GuestActivityKind.tool, loop.nativeActivityKind("read_file"));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("zig build test", loop.nativeActivityDetail(arena, "{\"command\":\"zig build test\"}"));
    try std.testing.expectEqualStrings("src/main.zig", loop.nativeActivityDetail(arena, "{\"path\":\"src/main.zig\"}"));
    try std.testing.expectEqualStrings("not json", loop.nativeActivityDetail(arena, "not json"));
}

const codexAccountError = codex_turn.codexAccountError;

fn serveSteeringCompletions(io: Io, server: *Io.net.Server, checks: *SteeringWireChecks) void {
    const responses = [_][]const u8{ "FIRST", "SECOND", "THIRD" };
    for (responses, 0..) |response_text, request_index| {
        var stream = server.accept(io) catch return;
        defer stream.close(io);
        var read_buffer: [65536]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(stream, io, &read_buffer);
        var content_length: usize = 0;
        while (reader.interface.takeDelimiterInclusive('\n') catch null) |line| {
            const trimmed = std.mem.trim(u8, line, "\r\n");
            if (trimmed.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                content_length = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[15..], " "), 10) catch 0;
            }
        }
        var body_buf: [65536]u8 = undefined;
        var got: usize = 0;
        while (got < @min(content_length, body_buf.len)) {
            const n = reader.interface.readSliceShort(body_buf[got..@min(content_length, body_buf.len)]) catch break;
            if (n == 0) break;
            got += n;
        }
        const body = body_buf[0..got];
        checks.requests += 1;
        if (request_index == 1)
            checks.second_saw_first_steer = std.mem.indexOf(u8, body, "steer after first response") != null;
        if (request_index == 2)
            checks.third_saw_raced_steer = std.mem.indexOf(u8, body, "steer from close race") != null;

        var write_buffer: [4096]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(stream, io, &write_buffer);
        writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n") catch return;
        writer.interface.print(
            "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"{s}\"}}}}]}}\n\n" ++
                "data: {{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":1,\"completion_tokens\":1}}}}\n\n" ++
                "data: [DONE]\n\n",
            .{response_text},
        ) catch return;
        writer.interface.flush() catch return;
    }
}

fn serveAnthropicMessages(io: Io, server: *Io.net.Server, checks: *AnthropicWireChecks) void {
    var stream = server.accept(io) catch return;
    defer stream.close(io);
    var read_buffer: [16384]u8 = undefined;
    var reader = Io.net.Stream.Reader.init(stream, io, &read_buffer);
    var content_length: usize = 0;
    while (reader.interface.takeDelimiterInclusive('\n') catch null) |line| {
        const trimmed = std.mem.trim(u8, line, "\r\n");
        if (trimmed.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(trimmed, "x-api-key: sk-ant-test")) checks.saw_api_key = true;
        if (std.ascii.startsWithIgnoreCase(trimmed, "anthropic-version:")) checks.saw_version = true;
        if (std.ascii.startsWithIgnoreCase(trimmed, "authorization:")) checks.saw_authorization = true;
        if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
            content_length = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed[15..], " "), 10) catch 0;
        }
    }
    var body_buf: [16384]u8 = undefined;
    var got: usize = 0;
    while (got < @min(content_length, body_buf.len)) {
        const n = reader.interface.readSliceShort(body_buf[got..@min(content_length, body_buf.len)]) catch break;
        if (n == 0) break;
        got += n;
    }
    const body = body_buf[0..got];
    checks.body_ok = std.mem.indexOf(u8, body, "\"max_tokens\":8192") != null and
        std.mem.indexOf(u8, body, "\"system\":[{\"type\":\"text\"") != null and
        std.mem.indexOf(u8, body, "\"stream\":true") != null;

    var write_buffer: [4096]u8 = undefined;
    var writer = Io.net.Stream.Writer.init(stream, io, &write_buffer);
    writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n" ++
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t\",\"usage\":{\"input_tokens\":10}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"SUMMARY-OK\"}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n") catch return;
    writer.interface.flush() catch return;
}

test "plan timing survives revisions without counting idle gaps" {
    const gpa = std.testing.allocator;
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, "/", "m", .auto);
    try store.appendBlock(.{
        .id = 1,
        .session_id = 1,
        .turn_id = 10,
        .seq = 1,
        .ts = 900,
        .body = .{ .user_msg = .{ .text = "start" } },
    });

    var first = [_]block.PlanItem{.{ .step = "Inspect", .status = .in_progress }};
    try stampPlanTimings(&store, 1, 10, &first, &.{}, 1_000);
    try std.testing.expectEqual(@as(i64, 1_000), first[0].started_at_ms);

    const first_history = [_]block.Block{.{
        .id = 2,
        .session_id = 1,
        .turn_id = 10,
        .seq = 2,
        .ts = 1_000,
        .body = .{ .plan = .{ .items = &first } },
    }};
    var completed = [_]block.PlanItem{.{ .step = "Inspect", .status = .completed }};
    try stampPlanTimings(&store, 1, 10, &completed, &first_history, 4_250);
    try std.testing.expectEqual(@as(u64, 3_250), completed[0].duration_ms);

    // An old untimed active plan ended at 4s. Resuming at 5s and completing
    // at 5.5s counts 2s + 0.5s, not the idle second between turns.
    const old_active = [_]block.PlanItem{.{ .step = "Legacy", .status = .in_progress }};
    const old_plan = block.Block{
        .id = 3,
        .session_id = 1,
        .turn_id = 20,
        .seq = 3,
        .ts = 2_000,
        .body = .{ .plan = .{ .items = &old_active } },
    };
    try store.appendBlock(old_plan);
    try store.appendBlock(.{
        .id = 4,
        .session_id = 1,
        .turn_id = 20,
        .seq = 4,
        .ts = 4_000,
        .body = .{ .assistant_msg = .{ .text = "pause" } },
    });
    try store.appendBlock(.{
        .id = 5,
        .session_id = 1,
        .turn_id = 21,
        .seq = 5,
        .ts = 5_000,
        .body = .{ .user_msg = .{ .text = "continue" } },
    });
    var legacy_done = [_]block.PlanItem{.{ .step = "Legacy", .status = .completed }};
    try stampPlanTimings(&store, 1, 21, &legacy_done, &.{old_plan}, 5_500);
    try std.testing.expectEqual(@as(u64, 2_500), legacy_done[0].duration_ms);

    const completed_history = [_]block.Block{.{
        .id = 6,
        .session_id = 1,
        .turn_id = 10,
        .seq = 6,
        .ts = 4_250,
        .body = .{ .plan = .{ .items = &completed } },
    }};
    var unchanged = [_]block.PlanItem{.{ .step = "Inspect", .status = .completed }};
    try stampPlanTimings(&store, 1, 30, &unchanged, &completed_history, 9_000);
    try std.testing.expectEqual(@as(u64, 3_250), unchanged[0].duration_ms);
}

test "plan timing leaves direct completions untimed" {
    const prior_items = [_]block.PlanItem{
        .{ .step = "Inspect", .status = .completed, .duration_ms = 300 },
        .{ .step = "Implement", .status = .in_progress, .started_at_ms = 1_000 },
        .{ .step = "Verify", .status = .pending },
    };
    const history = [_]block.Block{.{
        .id = 1,
        .session_id = 1,
        .turn_id = 1,
        .seq = 1,
        .ts = 1_000,
        .body = .{ .plan = .{ .items = &prior_items } },
    }};

    var current = [_]block.PlanItem{
        .{ .step = "Inspect", .status = .completed },
        .{ .step = "Implement", .status = .completed },
        .{ .step = "Verify", .status = .completed },
    };
    var store = try Store.open(std.testing.allocator, null);
    defer store.close();
    try store.createSession(1, 0, "/", "m", .auto);
    try stampPlanTimings(&store, 1, 1, &current, &history, 4_000);

    try std.testing.expectEqual(@as(u64, 300), current[0].duration_ms);
    try std.testing.expectEqual(@as(u64, 3_000), current[1].duration_ms);
    try std.testing.expectEqual(@as(u64, 0), current[2].duration_ms);
}

test "plan tool profile permits investigation and denies execution mutations" {
    const Probe = struct {
        fn task(_: ?*anyopaque, _: u64, _: []const u8) tools_registry.ExecOut {
            unreachable;
        }
    };
    const opts = RunOpts{
        .session_id = 1,
        .cwd = "/tmp",
        .endpoint = .{ .url = "http://unused", .bearer = null, .model = "m", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
        .tool_profile = .plan,
        .on_task = Probe.task,
    };
    try std.testing.expect(toolAllowed(opts, tools_registry.find("read_file").?));
    try std.testing.expect(toolAllowed(opts, tools_registry.find("grep").?));
    try std.testing.expect(toolAllowed(opts, tools_registry.find("fetch").?));
    try std.testing.expect(toolAllowed(opts, tools_registry.find("task").?));
    try std.testing.expect(!toolAllowed(opts, tools_registry.find("bash").?));
    try std.testing.expect(!toolAllowed(opts, tools_registry.find("write_file").?));
    try std.testing.expect(!toolAllowed(opts, tools_registry.find("edit").?));
    try std.testing.expect(!toolAllowed(opts, tools_registry.find("plan_update").?));
}

test "other sessions: offered with the daemon hook, plan mode may look but not message" {
    const Probe = struct {
        fn agent(_: ?*anyopaque, _: []const u8, _: []const u8) tools_registry.ExecOut {
            unreachable;
        }
    };
    var opts = RunOpts{
        .session_id = 1,
        .cwd = "/tmp",
        .endpoint = .{ .url = "http://unused", .bearer = null, .model = "m", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
    };
    // No daemon behind the turn: none of them.
    try std.testing.expect(!toolAllowed(opts, tools_registry.find("sessions").?));
    opts.on_agent_tool = Probe.agent;
    for ([_][]const u8{ "sessions", "read_session", "message_session", "wait_for_session" }) |name| {
        const spec = tools_registry.find(name).?;
        try std.testing.expect(toolAllowed(opts, spec));
        // Never behind the approval gate.
        try std.testing.expect(!spec.mutating);
    }
    for ([_]loop.ToolProfile{ .plan, .read_only }) |profile| {
        opts.tool_profile = profile;
        try std.testing.expect(toolAllowed(opts, tools_registry.find("read_session").?));
        try std.testing.expect(toolAllowed(opts, tools_registry.find("wait_for_session").?));
        try std.testing.expect(!toolAllowed(opts, tools_registry.find("message_session").?));
    }
}

test "ask_user publishes its phase before the question and returns the full option" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Probe = struct {
        io: Io,
        gate: *approval.QuestionGate,
        events: [4]u8 = undefined,
        len: usize = 0,

        fn phase(ctx: ?*anyopaque, p: proto.TurnPhase) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.events[self.len] = switch (p) {
                .approval => 'a',
                .tool => 't',
                else => '?',
            };
            self.len += 1;
        }
        fn question(ctx: ?*anyopaque, id: u64, _: []const u8, options: []const []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.events[self.len] = 'q';
            self.len += 1;
            // The client picks option 1; the answer lands before wait().
            return self.gate.resolve(self.io, id, std.testing.allocator.dupe(u8, options[0]) catch return false);
        }
    };
    var gate: approval.QuestionGate = .{};
    var probe: Probe = .{ .io = io, .gate = &gate };
    const opts = RunOpts{
        .session_id = 1,
        .cwd = "/tmp",
        .endpoint = .{ .url = "http://unused", .bearer = null, .model = "m", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
        .question_gate = &gate,
        .on_question = Probe.question,
        .on_phase = Probe.phase,
        .on_delta_ctx = &probe,
    };

    // A phase update is a `running` status: sent after the question it would
    // knock the client out of awaiting_approval and clear the picker card.
    const long_option = "Run the private server under Wine on this Mac (headless server + plugin with Debug=3, connect a client, capture) — this is the only way to get a real byte-exact transcript locally";
    const args = "{\"question\":\"Which route?\",\"options\":[\"" ++ long_option ++ "\",\"Skip\"]}";
    const out = loop.runAskUser(gpa, io, opts, args);
    defer out.deinit(gpa);
    try std.testing.expectEqual(block.ToolStatus.ok, out.status);
    try std.testing.expectEqualStrings(long_option, out.output);
    try std.testing.expectEqualStrings("aqt", probe.events[0..probe.len]);

    const too_long = "{\"question\":\"?\",\"options\":[\"" ++ (repeat("x", 1025)) ++ "\",\"y\"]}";
    const rejected = loop.runAskUser(gpa, io, opts, too_long);
    defer rejected.deinit(gpa);
    try std.testing.expectEqual(block.ToolStatus.err, rejected.status);
    try std.testing.expectEqual(@as(usize, 3), probe.len);
}

test "OpenRouter web search requires visible progress" {
    try std.testing.expect(std.mem.indexOf(u8, openrouter_web_search_prompt, "user-visible progress note") != null);
    try std.testing.expect(std.mem.indexOf(u8, openrouter_web_search_prompt, "Never search silently") != null);
}

test "environment block reports cwd, git absence, and inactive regimes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-envblock-test");
    defer temp.deinit();
    const dir = temp.path;

    var opts = RunOpts{
        .session_id = 1,
        .cwd = dir,
        .endpoint = .{ .url = "http://unused", .bearer = null, .model = "m", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
    };
    const env = try environmentBlock(gpa, io, &opts);
    defer gpa.free(env);

    try std.testing.expect(std.mem.indexOf(u8, env, "ENVIRONMENT") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, dir) != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "not a git repository") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "Shell sandbox: inactive") != null);
    try std.testing.expect(std.mem.indexOf(u8, env, "Network filtering: off") != null);
    opts.project_permissions = .{ .write_roots = &.{"/specific/cache with spaces"} };
    const granted_env = try environmentBlock(gpa, io, &opts);
    defer gpa.free(granted_env);
    try std.testing.expect(std.mem.indexOf(u8, granted_env, "Owner-granted project write directories: [\"/specific/cache with spaces\"]") != null);
    // A plausible date, not the epoch: the year has four digits and 20xx.
    try std.testing.expect(std.mem.indexOf(u8, env, "date: 20") != null);

    // No MARLIN.md/AGENTS.md in the fresh dir → no instructions.
    try std.testing.expect(projectInstructions(gpa, io, dir) == null);
    const agents_path = try std.fs.path.join(gpa, &.{ dir, "AGENTS.md" });
    defer gpa.free(agents_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = agents_path, .data = "Use spaces, not tabs." });
    const instructions = projectInstructions(gpa, io, dir);
    defer if (instructions) |text| gpa.free(text);
    try std.testing.expectEqualStrings("Use spaces, not tabs.", instructions.?);
}

test "project instructions load AGENT.md before a turn and refresh after edits or cwd changes" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-agent-instructions");
    defer temp.deinit();
    var dir = try Io.Dir.cwd().openDir(io, temp.path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "AGENT.md", .data = "singular instructions" });
    {
        const text = projectInstructions(gpa, io, temp.path).?;
        defer gpa.free(text);
        try std.testing.expectEqualStrings("singular instructions", text);
    }
    try dir.writeFile(io, .{ .sub_path = "AGENT.md", .data = "edited instructions" });
    {
        const text = projectInstructions(gpa, io, temp.path).?;
        defer gpa.free(text);
        try std.testing.expectEqualStrings("edited instructions", text);
    }
    try dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "conventional instructions" });
    {
        const text = projectInstructions(gpa, io, temp.path).?;
        defer gpa.free(text);
        try std.testing.expectEqualStrings("conventional instructions", text);
    }
    try dir.writeFile(io, .{ .sub_path = "MARLIN.md", .data = "Marlin instructions" });
    {
        const text = projectInstructions(gpa, io, temp.path).?;
        defer gpa.free(text);
        try std.testing.expectEqualStrings("Marlin instructions", text);
    }
    try dir.createDirPath(io, "next");
    const next = try std.fs.path.join(gpa, &.{ temp.path, "next" });
    defer gpa.free(next);
    try std.testing.expect(projectInstructions(gpa, io, next) == null);
}

test "root round budget becomes an automatic continuation checkpoint" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-round-checkpoint-test");
    defer temp.deinit();
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "m", .auto);

    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "http://unused", .bearer = null, .model = "m", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
        .max_rounds = 0,
        .auto_continue_round_budget = true,
    }, "work", &.{});
    defer gpa.free(result.text);

    try std.testing.expect(result.round_budget_reached);
    try std.testing.expect(!result.interrupted);
    const loaded = try store.getBlocks(1, 1, 10);
    defer {
        for (loaded) |*item| item.deinit();
        gpa.free(loaded);
    }
    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqualStrings("internal round checkpoint reached", loaded[1].blk.body.system_note.text);
}

test "guest launch errors distinguish unavailable working directories from missing binaries" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-guest-spawn");
    defer temp.deinit();
    const missing = try std.fs.path.join(gpa, &.{ temp.path, "missing" });
    defer gpa.free(missing);
    const file = try std.fs.path.join(gpa, &.{ temp.path, "file" });
    defer gpa.free(file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "not a directory" });

    for ([_]@import("../core/guest.zig").Backend{ .claude_code, .codex }) |backend| {
        for ([_][]const u8{ missing, file, temp.path }) |cwd| {
            const valid_cwd = std.mem.eql(u8, cwd, temp.path);
            var env = std.process.Environ.Map.init(gpa);
            defer env.deinit();
            try env.put(if (backend == .claude_code) claude_code.binary_env else codex.binary_env, if (valid_cwd) missing else "/bin/sh");
            var store = try Store.open(gpa, null);
            defer store.close();
            try store.createSession(1, 0, cwd, if (backend == .claude_code) "claudecode/default" else "codex/default", .auto);
            try std.testing.expectError(error.DelegateSpawnFailed, runTurn(gpa, io, &store, .{
                .session_id = 1,
                .cwd = cwd,
                .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = backend } },
                .cfg = .{},
                .tool_environ = &env,
            }, "inspect", &.{}));
            const loaded = try store.getBlocks(1, 1, 100);
            defer {
                for (loaded) |*lb| lb.deinit();
                gpa.free(loaded);
            }
            try std.testing.expectEqual(@as(usize, 2), loaded.len);
            const note = loaded[1].blk.body.system_note.text;
            try std.testing.expectEqualStrings(note, loop.lastDelegateErrorNote().?);
            if (valid_cwd) {
                try std.testing.expect(std.mem.indexOf(u8, note, "binary not found") != null);
                try std.testing.expect(std.mem.indexOf(u8, note, if (backend == .claude_code) "MARLIN_CLAUDE_CODE_BIN" else "MARLIN_CODEX_BIN") != null);
            } else {
                try std.testing.expect(std.mem.startsWith(u8, note, "working directory unavailable"));
                try std.testing.expect(std.mem.indexOf(u8, note, cwd) != null);
                try std.testing.expect(std.mem.indexOf(u8, note, "/cwd <existing-directory>") != null);
                try std.testing.expect(std.mem.indexOf(u8, note, "binary not found") == null);
            }
        }
    }
}

test "delegated claude code turn persists rate-limit transitions through its ordered appender" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-cc-turn-test");
    defer temp.deinit();

    // Fixture `claude`: validates the sanctioned invocation shape, then
    // emits a canned stream-json transcript (one tool round + result).
    const script =
        \\#!/bin/sh
        \\case "$*" in *"--output-format stream-json"*) ;; *) exit 9 ;; esac
        \\case "$*" in *"--include-partial-messages"*) ;; *) exit 9 ;; esac
        \\case "$*" in *"--session-id "*) ;; *) exit 9 ;; esac
        \\case "$*" in *"--dangerously-skip-permissions"*) ;; *) exit 9 ;; esac
        \\case "$*" in *"--model fable-5"*) ;; *) exit 9 ;; esac
        \\echo '{"type":"system","subtype":"init","session_id":"x"}'
        \\echo '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"do the thing"}]}}'
        \\echo '{"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":true}}'
        \\echo '{"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":true}}'
        \\echo '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"checking live reasoning"}}}'
        \\echo '{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"streaming live prose"}}}'
        \\echo '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"checked repo"},{"type":"text","text":"scanning repo"},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}'
        \\echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"file.txt"}]}}'
        \\echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"agent-tool","name":"Agent","input":{"description":"inspect tests","run_in_background":true}}]}}'
        \\echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"agent-task","task_type":"local_agent","description":"inspect tests"}]}'
        \\echo '{"type":"system","subtype":"task_started","task_id":"agent-task","tool_use_id":"agent-tool","task_type":"local_agent","description":"inspect tests","is_backgrounded":true}'
        \\echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"agent-tool","content":"agent launched"}]}}'
        \\echo '{"type":"assistant","parent_tool_use_id":"agent-tool","message":{"content":[{"type":"tool_use","id":"child-tool","name":"Bash","input":{"command":"zig build test"}}]}}'
        \\echo '{"type":"user","parent_tool_use_id":"agent-tool","message":{"content":[{"type":"tool_result","tool_use_id":"child-tool","content":"ok"}]}}'
        \\echo '{"type":"system","subtype":"task_notification","task_id":"agent-task","tool_use_id":"agent-tool","status":"completed","summary":"Agent finished"}'
        \\printf '%s\n' '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"<task-notification>\n<task-id>agent-task</task-id>\n<tool-use-id>agent-tool</tool-use-id>\n<output-file>/tmp/tasks/agent-task.output</output-file>\n<status>completed</status>\n<summary>Agent \"inspect tests\" finished</summary>\n<result># Findings\n\nAll good.</result>\n</task-notification>"}]}}'
        \\echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        \\echo '{"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":false}}'
        \\echo '{"type":"result","subtype":"success","result":"DELEGATE-OK","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":90}}'
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-claude" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(claude_code.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "claudecode/fable-5", .auto);

    const DeltaProbe = struct {
        text: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        saw_agent_child: bool = false,

        fn onText(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.text.appendSlice(std.testing.allocator, text) catch @panic("oom");
        }

        fn onReasoning(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.reasoning.appendSlice(std.testing.allocator, text) catch @panic("oom");
        }

        fn onActivity(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var saw_agent = false;
            var saw_child = false;
            for (items) |item| {
                if (item.kind == .agent and std.mem.eql(u8, item.id, "agent-tool")) saw_agent = true;
                if (std.mem.eql(u8, item.id, "child-tool") and std.mem.eql(u8, item.parent_id, "agent-tool")) saw_child = true;
            }
            self.saw_agent_child = self.saw_agent_child or (saw_agent and saw_child);
        }
    };
    var probe = DeltaProbe{};
    defer probe.text.deinit(gpa);
    defer probe.reasoning.deinit(gpa);
    var usage_credits = std.atomic.Value(bool).init(false);
    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "fable-5", .backend = .{ .guest = .claude_code } },
        .cfg = .{},
        .tool_environ = &env,
        .approval_mode = .auto,
        .usage_credits_live = &usage_credits,
        .on_delta = DeltaProbe.onText,
        .on_reasoning_delta = DeltaProbe.onReasoning,
        .on_guest_activity = DeltaProbe.onActivity,
        .on_delta_ctx = &probe,
    }, "do the thing", &.{});
    defer gpa.free(result.text);

    try std.testing.expectEqualStrings("DELEGATE-OK", result.text);
    try std.testing.expectEqualStrings("streaming live prose", probe.text.items);
    try std.testing.expectEqualStrings("checking live reasoning", probe.reasoning.items);
    try std.testing.expect(probe.saw_agent_child);
    try std.testing.expectEqual(@as(u64, 100), result.tokens_in);
    try std.testing.expectEqual(@as(u64, 5), result.tokens_out);

    const loaded = try store.getBlocks(1, 1, 1000);
    defer {
        for (loaded) |*lb| lb.deinit();
        gpa.free(loaded);
    }
    const expected_kinds = [_][]const u8{
        "user_msg",
        "system_note",
        "reasoning",
        "reasoning",
        "tool_call",
        "tool_result",
        "tool_call",
        "tool_result",
        "system_note",
        "system_note",
        "assistant_msg",
    };
    try std.testing.expectEqual(expected_kinds.len, loaded.len);
    for (expected_kinds, loaded) |want, lb| {
        try std.testing.expectEqualStrings(want, @tagName(lb.blk.body));
    }
    try std.testing.expectEqualStrings("Claude Code is now using API credits", loaded[1].blk.body.system_note.text);
    // The duplicate active event produces no duplicate durable note.
    try std.testing.expect(!loaded[2].blk.body.reasoning.commentary);
    try std.testing.expectEqualStrings("checked repo", loaded[2].blk.body.reasoning.text);
    try std.testing.expect(loaded[3].blk.body.reasoning.commentary);
    try std.testing.expectEqualStrings("scanning repo", loaded[3].blk.body.reasoning.text);
    try std.testing.expectEqualStrings("Bash", loaded[4].blk.body.tool_call.name);
    try std.testing.expectEqualStrings("file.txt", loaded[5].blk.body.tool_result.inline_body);
    try std.testing.expectEqualStrings("Agent", loaded[6].blk.body.tool_call.name);
    // Claude's echo of the notification as a user message is not a steer.
    try std.testing.expectEqualStrings("Agent finished", loaded[8].blk.body.system_note.text);
    try std.testing.expectEqualStrings("Claude Code returned to subscription usage", loaded[9].blk.body.system_note.text);
    try std.testing.expect(!usage_credits.load(.acquire));
}

test "a task-notification echo with no system event is the report, never user input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-cc-echo-test");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\IFS= read -r initial
        \\echo '{"type":"system","subtype":"init","session_id":"x"}'
        \\echo '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"start"}]}}'
        \\printf '%s\n' '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"<task-notification>\n<task-id>agent-task</task-id>\n<tool-use-id>agent-tool</tool-use-id>\n<output-file>/tmp/tasks/agent-task.output</output-file>\n<status>completed</status>\n<summary>Agent \"inspect tests\" finished</summary>\n<result># Findings\n\nAll good.</result>\n</task-notification>"}]}}'
        \\echo '{"type":"result","subtype":"success","result":"DONE","usage":{"input_tokens":1,"output_tokens":1}}'
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-claude" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(claude_code.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "claudecode/fable-5", .auto);
    var usage_credits = std.atomic.Value(bool).init(false);
    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "fable-5", .backend = .{ .guest = .claude_code } },
        .cfg = .{},
        .tool_environ = &env,
        .approval_mode = .auto,
        .usage_credits_live = &usage_credits,
    }, "start", &.{});
    defer gpa.free(result.text);
    const loaded = try store.getBlocks(1, 1, 1000);
    defer {
        for (loaded) |*lb| lb.deinit();
        gpa.free(loaded);
    }
    var notes: usize = 0;
    for (loaded) |lb| switch (lb.blk.body) {
        .steer => return error.NotificationShownAsUserInput,
        .system_note => |n| if (std.mem.eql(u8, n.text, "Agent \"inspect tests\" finished")) {
            notes += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), notes);
}

test "delegated claude code turn consumes a steer racing finalization" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-cc-steer-test");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\IFS= read -r initial
        \\echo '{"type":"system","subtype":"init","session_id":"x"}'
        \\echo '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"start"}]}}'
        \\echo '{"type":"result","subtype":"success","result":"FIRST","usage":{"input_tokens":1,"output_tokens":1}}'
        \\IFS= read -r steer
        \\echo '{"type":"user","isReplay":true,"message":{"content":[{"type":"text","text":"guest steer"}]}}'
        \\echo '{"type":"result","subtype":"success","result":"STEERED","usage":{"input_tokens":1,"output_tokens":1}}'
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-claude" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(claude_code.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "claudecode/fable-5", .auto);

    const Probe = struct {
        pending: bool = false,
        closes: usize = 0,

        fn poll(ctx: ?*anyopaque, allocator: std.mem.Allocator) ?block.Input {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!self.pending) return null;
            self.pending = false;
            const text = allocator.dupe(u8, "guest steer") catch return null;
            const display = allocator.dupe(u8, "/guest-skill") catch {
                allocator.free(text);
                return null;
            };
            return .{ .text = text, .display_text = display };
        }

        fn tryClose(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.closes += 1;
            if (self.closes == 1) {
                self.pending = true;
                return false;
            }
            return true;
        }
    };
    var probe = Probe{};
    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "fable-5", .backend = .{ .guest = .claude_code } },
        .cfg = config.defaults(),
        .tool_environ = &env,
        .approval_mode = .auto,
        .on_delta_ctx = &probe,
        .input_display_text = "/initial-skill",
        .poll_steer = Probe.poll,
        .try_close_steer = Probe.tryClose,
    }, "start", &.{});
    defer gpa.free(result.text);

    try std.testing.expectEqualStrings("STEERED", result.text);
    try std.testing.expectEqual(@as(usize, 2), probe.closes);
    const loaded = try store.getBlocks(1, 1, 1000);
    defer {
        for (loaded) |*lb| lb.deinit();
        gpa.free(loaded);
    }
    const expected = [_]block.BlockKind{ .user_msg, .assistant_msg, .steer, .assistant_msg };
    try std.testing.expectEqual(expected.len, loaded.len);
    try std.testing.expectEqualStrings("/initial-skill", loaded[0].blk.body.user_msg.display_text.?);
    try std.testing.expectEqualStrings("guest steer", loaded[2].blk.body.steer.text);
    try std.testing.expectEqualStrings("/guest-skill", loaded[2].blk.body.steer.display_text.?);
    for (expected, loaded) |kind, lb| try std.testing.expectEqual(kind, std.meta.activeTag(lb.blk.body));
}

test "delegated turn recovers when claude has never seen the derived session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-cc-resume-test");
    defer temp.deinit();

    // The observed live behavior: `--resume <unknown>` exits 0 with an
    // is_error result and NO init event; `--session-id` then works.
    const script =
        \\#!/bin/sh
        \\case "$*" in
        \\*"--resume "*)
        \\  echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"","usage":{"input_tokens":0,"output_tokens":0},"errors":["No conversation found with session ID: x"]}'
        \\  exit 0 ;;
        \\esac
        \\echo '{"type":"system","subtype":"init","session_id":"x"}'
        \\echo '{"type":"result","subtype":"success","result":"RECOVERED-OK","usage":{"input_tokens":3,"output_tokens":2}}'
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-claude" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(claude_code.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "claudecode/claude-fable-5", .auto);

    const opts = RunOpts{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "claude-fable-5", .backend = .{ .guest = .claude_code } },
        .cfg = .{},
        .tool_environ = &env,
        .approval_mode = .auto,
    };
    // A prior turn makes the session look resumable on the marlin side.
    const first = try runTurn(gpa, io, &store, opts, "first turn", &.{});
    gpa.free(first.text);

    // Second turn: --resume fails the way the real binary does; the retry
    // must flip to --session-id and succeed instead of persisting "".
    const second = try runTurn(gpa, io, &store, opts, "hello fable", &.{});
    defer gpa.free(second.text);
    try std.testing.expectEqualStrings("RECOVERED-OK", second.text);
}

test "delegated turn reads the outcome of a claude that exits before reading its prompt" {
    // Case: on fast Linux runners the fake claude above exited before marlin
    // wrote the prompt. The broken pipe aborted the turn, and the stderr and
    // deadline threads it had started outlived their frame and crashed a
    // later test. A prompt larger than any pipe buffer makes the race certain.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-cc-early-exit-test");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\echo '{"type":"system","subtype":"init","session_id":"x"}'
        \\echo '{"type":"result","subtype":"success","result":"EARLY-EXIT-OK","usage":{"input_tokens":1,"output_tokens":1}}'
        \\exec 0<&-
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-claude" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(claude_code.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "claudecode/claude-fable-5", .auto);

    const huge_prompt = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(huge_prompt);
    @memset(huge_prompt, 'x');
    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "claude-fable-5", .backend = .{ .guest = .claude_code } },
        .cfg = .{},
        .tool_environ = &env,
        .approval_mode = .auto,
    }, huge_prompt, &.{});
    defer gpa.free(result.text);
    try std.testing.expectEqualStrings("EARLY-EXIT-OK", result.text);
}

test "codex guest never silently falls back to API-key billing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const api_key = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(),
        \\{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}
    , .{});
    try std.testing.expect(std.mem.indexOf(u8, codexAccountError(api_key).?, "using an API key") != null);

    const chatgpt = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(),
        \\{"account":{"type":"chatgpt","email":"test@example.com","planType":"plus"},"requiresOpenaiAuth":true}
    , .{});
    try std.testing.expect(codexAccountError(chatgpt) == null);
}

test "codex guest persists app-server items and resumes its durable thread" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-turn-test");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\case "$*" in "-c sandbox_workspace_write.network_access=true -c mcp_servers.marlin="*" app-server --listen stdio://") ;; *) exit 9 ;; esac
        \\[ -z "$OPENAI_API_KEY" ] || exit 7
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      echo '{"id":1,"result":{"userAgent":"fake"}}' ;;
        \\    *'"method":"account/read"'*)
        \\      echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"test@example.com","planType":"plus"},"requiresOpenaiAuth":true}}' ;;
        \\    *'"method":"thread/start"'*) action=accept; content='{}'
        \\      echo '{"id":3,"result":{"thread":{"id":"thread_marlin_test"}}}' ;;
        \\    *'"method":"thread/resume"'*) action=decline; content=null
        \\      echo '{"id":3,"result":{"thread":{"id":"thread_marlin_test"}}}' ;;
        \\    *'"method":"turn/start"'*)
        \\      echo '{"id":4,"result":{"turn":{"id":"turn_test","items":[],"status":"inProgress"}}}'
        \\      echo '{"method":"item/completed","params":{"threadId":"thread_marlin_test","turnId":"turn_test","completedAtMs":1,"item":{"id":"msg_0","type":"agentMessage","text":"checking workspace","phase":"commentary"}}}'
        \\      echo '{"method":"item/started","params":{"threadId":"thread_marlin_test","turnId":"turn_test","startedAtMs":2,"item":{"id":"cmd_1","type":"commandExecution","command":"pwd","commandActions":[],"cwd":"/tmp","status":"inProgress"}}}'
        \\      echo '{"id":"approval-1","method":"item/commandExecution/requestApproval","params":{"threadId":"thread_marlin_test","turnId":"turn_test","itemId":"cmd_1","command":"pwd","cwd":"/tmp","startedAtMs":2}}'
        \\      IFS= read -r approval
        \\      case "$approval" in *'"decision":"accept"'*) ;; *) exit 8 ;; esac
        \\      echo '{"method":"mcpServer/elicitation/request","id":0,"params":{"threadId":"thread_marlin_test","turnId":"turn_test","serverName":"marlin","mode":"form","_meta":{"codex_approval_kind":"mcp_tool_call","tool_name":"ask_user","tool_params":{"question":"test"}},"message":"Allow the marlin MCP server to run tool \"ask_user\"?","requestedSchema":{"type":"object","properties":{}}}}'
        \\      IFS= read -r approval
        \\      case "$approval" in *'"id":0'*'"action":"accept"'*) ;; *) exit 12 ;; esac
        \\      echo "$OTHER_PICKER"
        \\      IFS= read -r approval
        \\      case "$approval" in *'"id":0'*'"action":"'"$action"'","content":'"$content"*) ;; *) exit 10 ;; esac
        \\      echo '{"id":1,"method":"mcpServer/elicitation/request","params":{"mode":"form","serverName":"other","message":"Enter a name","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}}}}}'
        \\      IFS= read -r form
        \\      case "$form" in *'"id":1'*'"action":"cancel"'*) ;; *) exit 11 ;; esac
        \\      echo '{"method":"item/completed","params":{"threadId":"thread_marlin_test","turnId":"turn_test","completedAtMs":3,"item":{"id":"cmd_1","type":"commandExecution","command":"pwd","commandActions":[],"cwd":"/tmp","status":"completed","aggregatedOutput":"/tmp\\n","exitCode":0}}}'
        \\      echo '{"method":"item/started","params":{"threadId":"thread_marlin_test","turnId":"turn_test","item":{"id":"spawn_1","type":"subAgentActivity","kind":"started","agentThreadId":"child_thread","agentPath":"/root/scout"}}}'
        \\      echo '{"method":"item/started","params":{"threadId":"child_thread","turnId":"child_turn","item":{"id":"child_cmd","type":"commandExecution","command":"sleep 1","cwd":"/tmp","status":"inProgress"}}}'
        \\      echo '{"method":"item/commandExecution/outputDelta","params":{"threadId":"child_thread","turnId":"child_turn","itemId":"child_cmd","delta":"working\\n"}}'
        \\      echo '{"method":"item/agentMessage/delta","params":{"threadId":"child_thread","turnId":"child_turn","itemId":"child_msg","delta":"scouting "}}'
        \\      echo '{"method":"item/agentMessage/delta","params":{"threadId":"child_thread","turnId":"child_turn","itemId":"child_msg","delta":"files"}}'
        \\      echo '{"method":"item/completed","params":{"threadId":"child_thread","turnId":"child_turn","item":{"id":"child_msg","type":"agentMessage","text":"scouting files"}}}'
        \\      echo '{"method":"turn/completed","params":{"threadId":"child_thread","turn":{"id":"child_turn","rootTurnId":"turn_test","status":"completed"}}}'
        \\      echo '{"method":"item/started","params":{"threadId":"thread_marlin_test","turnId":"turn_test","item":{"id":"child_done","type":"subAgentActivity","kind":"completed","agentThreadId":"child_thread","agentPath":"/root/scout"}}}'
        \\      echo '{"method":"item/agentMessage/delta","params":{"threadId":"thread_marlin_test","turnId":"turn_test","itemId":"msg_1","delta":"CODEX-OK"}}'
        \\      echo '{"method":"item/completed","params":{"threadId":"thread_marlin_test","turnId":"turn_test","completedAtMs":4,"item":{"id":"msg_1","type":"agentMessage","text":"CODEX-OK","phase":"final_answer"}}}'
        \\      echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"thread_marlin_test","turnId":"turn_test","tokenUsage":{"last":{"inputTokens":12,"cachedInputTokens":3,"outputTokens":4,"reasoningOutputTokens":1,"totalTokens":16},"total":{"inputTokens":12,"cachedInputTokens":3,"outputTokens":4,"reasoningOutputTokens":1,"totalTokens":16},"modelContextWindow":200000}}}'
        \\      echo '{"method":"turn/completed","params":{"threadId":"thread_marlin_test","turn":{"id":"turn_test","items":[],"status":"completed"}}}' ;;
        \\  esac
        \\done
        \\
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-codex" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, script_path);
    const other_picker = try std.json.Stringify.valueAlloc(gpa, .{
        .method = "mcpServer/elicitation/request",
        .id = 0,
        .params = .{
            .threadId = "thread_marlin_test",
            .turnId = "turn_test",
            .serverName = "other",
            .mode = "form",
            ._meta = .{ .codex_approval_kind = "mcp_tool_call", .tool_name = "ask_user", .tool_params = .{ .question = "test" } },
            .requestedSchema = .{ .type = "object", .properties = struct {}{} },
        },
    }, .{});
    defer gpa.free(other_picker);
    try env.put("OTHER_PICKER", other_picker);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("OPENAI_API_KEY", "must-not-reach-guest-tools");
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "codex/default", .auto);

    const ActivityProbe = struct {
        io: Io,
        gate: approval.Gate = .{},
        mcp_requests: usize = 0,

        saw_nested_process: bool = false,
        saw_command_detail: bool = false,
        saw_command_output: bool = false,
        saw_agent_output: bool = false,

        fn decide(ctx: ?*anyopaque, id: u64, _: []const u8, tool: []const u8, args: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, tool, "Bash")) return self.gate.resolve(self.io, id, .approved);
            if (!std.mem.eql(u8, tool, "MCP other/ask_user") or std.mem.indexOf(u8, args, "question") == null) return false;
            self.mcp_requests += 1;
            return self.gate.resolve(self.io, id, if (self.mcp_requests == 1) .approved else .denied);
        }

        fn publish(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var agent = false;
            var process = false;
            for (items) |item| {
                if (item.kind == .agent and std.mem.eql(u8, item.id, "child_thread")) {
                    agent = true;
                    // A subagent's prose is its live output, a line per message.
                    if (std.mem.indexOf(u8, item.output, "scouting files\n") != null) self.saw_agent_output = true;
                }
                if (item.kind == .process and std.mem.eql(u8, item.parent_id, "child_thread")) {
                    process = true;
                    if (std.mem.indexOf(u8, item.detail, "sleep 1") != null) self.saw_command_detail = true;
                    if (std.mem.indexOf(u8, item.output, "working") != null) self.saw_command_output = true;
                }
            }
            self.saw_nested_process = self.saw_nested_process or (agent and process);
        }
    };
    var activity_probe = ActivityProbe{ .io = io };
    const opts = RunOpts{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
        .cfg = config.defaults(),
        .tool_environ = &env,
        .marlin_exe = "/test/marlin",
        .approval_mode = .default,
        .gate = &activity_probe.gate,
        .on_approval_needed = ActivityProbe.decide,
        .on_guest_activity = ActivityProbe.publish,
        .on_delta_ctx = &activity_probe,
    };
    const first = try runTurn(gpa, io, &store, opts, "inspect", &.{});
    defer gpa.free(first.text);
    try std.testing.expectEqualStrings("CODEX-OK", first.text);
    try std.testing.expect(activity_probe.saw_nested_process);
    try std.testing.expect(activity_probe.saw_command_detail);
    try std.testing.expect(activity_probe.saw_command_output);
    try std.testing.expect(activity_probe.saw_agent_output);
    try std.testing.expectEqual(@as(u64, 12), first.tokens_in);
    try std.testing.expectEqual(@as(u64, 4), first.tokens_out);
    const thread_id = (try store.getCodexThreadId(1)).?;
    defer gpa.free(thread_id);
    try std.testing.expectEqualStrings("thread_marlin_test", thread_id);

    const second = try runTurn(gpa, io, &store, opts, "continue", &.{});
    defer gpa.free(second.text);
    try std.testing.expectEqualStrings("CODEX-OK", second.text);

    const loaded = try store.getBlocks(1, 1, 1000);
    defer {
        for (loaded) |*item| item.deinit();
        gpa.free(loaded);
    }
    const expected = [_]block.BlockKind{
        .user_msg, .reasoning, .tool_call, .approval, .approval, .tool_result, .assistant_msg,
        .user_msg, .reasoning, .tool_call, .approval, .approval, .tool_result, .assistant_msg,
    };
    try std.testing.expectEqual(expected.len, loaded.len);
    for (expected, loaded) |kind, item| try std.testing.expectEqual(kind, item.blk.kind());
    try std.testing.expect(loaded[1].blk.body.reasoning.commentary);
    try std.testing.expectEqual(@as(usize, 2), activity_probe.mcp_requests);
    try std.testing.expectEqual(.granted, loaded[4].blk.body.approval.decision);
    try std.testing.expectEqual(.denied, loaded[11].blk.body.approval.decision);
    try std.testing.expectEqualStrings("Bash", loaded[2].blk.body.tool_call.name);
    try std.testing.expectEqualStrings("/tmp\n", loaded[5].blk.body.tool_result.inline_body);
}

test "tool-free responses consume steering and close the final-poll race" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var checks = SteeringWireChecks{};
    const server_thread = try std.Thread.spawn(.{}, serveSteeringCompletions, .{ io, &server, &checks });

    const url = try std.fmt.allocPrintSentinel(gpa, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()}, 0);
    defer gpa.free(url);
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-steering-test");
    defer temp.deinit();
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "test/model", .auto);

    const SteerProbe = struct {
        polls: usize = 0,
        close_calls: usize = 0,
        raced_pending: bool = false,

        fn poll(ctx: ?*anyopaque, allocator: std.mem.Allocator) ?block.Input {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.polls += 1;
            if (self.polls == 2) {
                const text = allocator.dupe(u8, "steer after first response") catch return null;
                const display = allocator.dupe(u8, "/steer-skill") catch {
                    allocator.free(text);
                    return null;
                };
                return .{ .text = text, .display_text = display };
            }
            if (self.raced_pending) {
                self.raced_pending = false;
                return .{ .text = allocator.dupe(u8, "steer from close race") catch return null };
            }
            return null;
        }

        fn tryClose(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.close_calls += 1;
            if (self.close_calls == 1) {
                self.raced_pending = true;
                return false;
            }
            return true;
        }
    };
    var probe = SteerProbe{};
    const result = try runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = temp.path,
        .endpoint = .{ .url = url, .bearer = null, .model = "test/model", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
        .approval_mode = .auto,
        .on_delta_ctx = &probe,
        .input_display_text = "/initial-skill",
        .poll_steer = SteerProbe.poll,
        .try_close_steer = SteerProbe.tryClose,
    }, "initial request", &.{});
    defer gpa.free(result.text);
    server_thread.join();

    try std.testing.expectEqualStrings("THIRD", result.text);
    try std.testing.expectEqual(@as(usize, 3), checks.requests);
    try std.testing.expect(checks.second_saw_first_steer);
    try std.testing.expect(checks.third_saw_raced_steer);
    try std.testing.expectEqual(@as(usize, 2), probe.close_calls);

    const loaded = try store.getBlocks(1, 1, 1000);
    defer {
        for (loaded) |*lb| lb.deinit();
        gpa.free(loaded);
    }
    const expected = [_]block.BlockKind{
        .user_msg,
        .assistant_msg,
        .steer,
        .assistant_msg,
        .steer,
        .assistant_msg,
    };
    try std.testing.expectEqual(expected.len, loaded.len);
    try std.testing.expectEqualStrings("/initial-skill", loaded[0].blk.body.user_msg.display_text.?);
    try std.testing.expectEqualStrings("/steer-skill", loaded[2].blk.body.steer.display_text.?);
    for (expected, loaded) |kind, lb| try std.testing.expectEqual(kind, std.meta.activeTag(lb.blk.body));
}

test "anthropic dialect end-to-end: headers, body shape, and SSE decode" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var checks = AnthropicWireChecks{};
    const server_thread = try std.Thread.spawn(.{}, serveAnthropicMessages, .{ io, &server, &checks });
    defer server_thread.join();

    const url = try std.fmt.allocPrintSentinel(gpa, "http://127.0.0.1:{d}/v1/messages", .{server.socket.address.getPort()}, 0);
    defer gpa.free(url);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var http_client = try http.Client.init(gpa, io);
    defer http_client.deinit();

    const summary = try summarize(gpa, arena_state.allocator(), &http_client, .{
        .url = url,
        .bearer = "sk-ant-test",
        .model = "claude-sonnet-4-5",
        .backend = .{ .native = .anthropic },
    }, "transcript to summarize", null, .{}, context.compaction_prompt, null);

    try std.testing.expectEqualStrings("SUMMARY-OK", summary);
    try std.testing.expect(checks.saw_api_key);
    try std.testing.expect(checks.saw_version);
    // The Messages API authenticates via x-api-key; a stray bearer would be
    // sent to Anthropic's servers as a foreign credential.
    try std.testing.expect(!checks.saw_authorization);
    try std.testing.expect(checks.body_ok);
}

test "provider error note extracts direct message" {
    const note = try providerErrorNote(
        std.testing.allocator,
        429,
        "{\"error\":{\"message\":\"rate limit reached\"}}",
    );
    defer std.testing.allocator.free(note);
    try std.testing.expectEqualStrings("provider HTTP 429: rate limit reached", note);
}

test "provider error note unwraps OpenRouter upstream error" {
    const body =
        \\{"error":{"message":"Provider returned error","metadata":{"raw":"{\"error\":{\"message\":\"Invalid input name\"}}","provider_name":"Azure","attempts":[{"status":400},{"status":400}]}}}
    ;
    const note = try providerErrorNote(std.testing.allocator, 400, body);
    defer std.testing.allocator.free(note);
    try std.testing.expectEqualStrings("provider HTTP 400 via Azure: Invalid input name", note);
    try std.testing.expect(std.mem.indexOf(u8, note, "attempts") == null);
    try std.testing.expect(std.mem.indexOf(u8, note, "metadata") == null);
}

test "provider error note clips malformed response bodies" {
    const body = (repeat("gateway dump\n", 80));
    const note = try providerErrorNote(std.testing.allocator, 502, body);
    defer std.testing.allocator.free(note);
    try std.testing.expect(note.len < 540);
    try std.testing.expect(std.mem.indexOfScalar(u8, note, '\n') == null);
}

test "parallel-safe groups are chunked at the worker cap" {
    var start: usize = 0;
    var chunks: usize = 0;
    var largest: usize = 0;
    while (start < 20) {
        const end = parallelChunkEnd(start, 20);
        const width = end - start;
        try std.testing.expect(width > 0);
        try std.testing.expect(width <= max_parallel_tool_workers);
        largest = @max(largest, width);
        chunks += 1;
        start = end;
    }
    try std.testing.expectEqual(@as(usize, 8), max_parallel_tool_workers);
    try std.testing.expectEqual(@as(usize, 3), chunks);
    try std.testing.expectEqual(max_parallel_tool_workers, largest);
}

test "task_batch runs bounded children concurrently and preserves result order" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const BatchProbe = struct {
        gpa: std.mem.Allocator,
        io: Io,
        live: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),

        fn call(ctx: ?*anyopaque, _: u64, args_json: []const u8) tools_registry.ExecOut {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const live = self.live.fetchAdd(1, .acq_rel) + 1;
            _ = self.peak.fetchMax(live, .acq_rel);
            self.io.sleep(.fromMilliseconds(40), .awake) catch {};
            _ = self.live.fetchSub(1, .acq_rel);
            return .{
                .output = self.gpa.dupe(u8, args_json) catch @panic("oom"),
                .status = .ok,
            };
        }
    };
    var probe = BatchProbe{ .gpa = gpa, .io = io };
    const result = runTaskBatch(gpa, io, .{
        .session_id = 1,
        .cwd = "/tmp",
        .endpoint = .{ .url = "", .bearer = null, .model = "test", .backend = .{ .native = .openai_compatible } },
        .cfg = config.defaults(),
        .on_delta_ctx = &probe,
    }, 9,
        \\{"tasks":[{"prompt":"first"},{"prompt":"second"},{"prompt":"third"}]}
    , BatchProbe.call);
    defer result.deinit(gpa);

    try std.testing.expectEqual(block.ToolStatus.ok, result.status);
    try std.testing.expect(probe.peak.load(.acquire) > 1);
    try std.testing.expect(probe.peak.load(.acquire) <= task_tool.max_batch_tasks);
    const first = std.mem.indexOf(u8, result.output, "first").?;
    const second = std.mem.indexOf(u8, result.output, "second").?;
    const third = std.mem.indexOf(u8, result.output, "third").?;
    try std.testing.expect(first < second and second < third);
}

test "guest attachments materialize as content-addressed files the prompt points at" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var store = try Store.open(gpa, null);
    defer store.close();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-guest-attach-test");
    defer temp.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("TMPDIR", temp.path);

    const payload = "\x89PNG fake image bytes";
    const hash = try store.putBlob(payload, 1_000);
    defer gpa.free(@constCast(hash));

    const refs = [_]block.MediaRef{.{ .hash = hash, .mime = "image/png", .name = "screenshot.png", .byte_len = payload.len }};
    const prompt = try loop.materializeGuestAttachments(gpa, io, &store, &env, "look at this", &refs);
    defer gpa.free(prompt);

    // The prompt keeps the user text and points at the materialized file.
    try std.testing.expect(std.mem.startsWith(u8, prompt, "look at this"));
    try std.testing.expect(std.mem.indexOf(u8, prompt, "screenshot.png") != null);
    const marker = std.mem.indexOf(u8, prompt, "/marlin-attachments/").?;
    const path_start = std.mem.lastIndexOfScalar(u8, prompt[0..marker], ' ').? + 1;
    var path_end = marker;
    while (path_end < prompt.len and prompt[path_end] != ' ' and prompt[path_end] != '\n') path_end += 1;
    const path = prompt[path_start..path_end];
    try std.testing.expect(std.mem.endsWith(u8, path, ".png"));

    const written = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024));
    defer gpa.free(written);
    try std.testing.expectEqualStrings(payload, written);

    // Content-addressed: a second materialization reuses the file quietly.
    const again = try loop.materializeGuestAttachments(gpa, io, &store, &env, "look again", &refs);
    defer gpa.free(again);
    try std.testing.expect(std.mem.indexOf(u8, again, path) != null);

    try store.createSession(1, 0, temp.path, "agy/default", .auto);
    try store.createSession(2, 0, temp.path, "agy/default", .auto);
    try std.testing.expect(!loop.isGuestAttachment(io, &store, 1, &env, path));
    try store.appendBlock(.{ .id = 10, .session_id = 1, .turn_id = 10, .seq = 1, .ts = 10, .body = .{ .steer = .{ .text = "check", .attachments = &refs } } });
    try std.testing.expect(loop.isGuestAttachment(io, &store, 1, &env, path));
    try std.testing.expect(!loop.isGuestAttachment(io, &store, 2, &env, path));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "changed" });
    try std.testing.expect(!loop.isGuestAttachment(io, &store, 1, &env, path));
    try Io.Dir.cwd().deleteFile(io, path);
    const other = try std.fs.path.join(gpa, &.{ temp.path, "elsewhere" });
    defer gpa.free(other);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = other, .data = payload });
    try Io.Dir.cwd().symLink(io, other, path, .{});
    try std.testing.expect(!loop.isGuestAttachment(io, &store, 1, &env, path));
}

test "history buffer survives forced growth, compaction, pruning and overlapping sessions" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-buffer-test");
    defer temp.deinit();
    var store = try Store.open(gpa, null);
    defer store.close();
    for (1..3) |id| try store.createSession(id, 0, temp.path, "test/model", .auto);
    for (1..17) |seq| try store.appendBlock(.{
        .id = seq,
        .session_id = 1,
        .turn_id = seq,
        .seq = seq,
        .ts = 0,
        .body = .{ .user_msg = .{ .text = "prior session one" } },
    });
    const args = try std.json.Stringify.valueAlloc(gpa, .{}, .{});
    defer gpa.free(args);
    for (1..5) |seq| {
        const call_id = if (seq <= 2) "c1" else "c2";
        try store.appendBlock(.{
            .id = seq + 200,
            .session_id = 2,
            .turn_id = seq,
            .seq = seq,
            .ts = 0,
            .body = if (seq % 2 == 1) .{ .tool_call = .{ .call_id = call_id, .name = "bash", .args_json = args } } else .{ .tool_result = .{ .call_id = call_id, .status = .ok, .inline_body = "this is a prior tool output", .full_body_ref = null } },
        });
    }
    const address = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try std.fmt.allocPrintSentinel(gpa, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()}, 0);
    defer gpa.free(url);
    var checks = SteeringWireChecks{};
    var serving = try io.concurrent(serveSteeringCompletions, .{ io, &server, &checks });
    defer serving.cancel(io);

    var pool = loop.HistoryPool{};
    defer pool.slot.deinit(gpa);
    // Fill the spare with four prior rows and the new user message so
    // appending the prune note must move the array.
    try pool.slot.ensureTotalCapacityPrecise(gpa, 5);
    var cfg = config.defaults();
    cfg.compaction_headroom_tokens = std.math.maxInt(u32);
    cfg.prune_protect_tokens = 2;
    cfg.prune_min_reclaim_tokens = 1;
    const opts = RunOpts{ .history_pool = &pool, .session_id = 1, .cwd = temp.path, .endpoint = .{ .url = url, .bearer = null, .model = "test/model", .backend = .{ .native = .openai_compatible } }, .cfg = cfg, .approval_mode = .auto };
    const Job = struct {
        io: Io,
        ready: Io.Event = .unset,
        release: Io.Event = .unset,
        frontier: u64 = 0,
        ok: bool = false,
        fn phase(ctx: ?*anyopaque, p: proto.TurnPhase) void {
            if (p != .context) return;
            const job: *@This() = @ptrCast(@alignCast(ctx.?));
            job.ready.set(job.io);
            job.release.waitUncancelable(job.io);
        }
        fn run(job: *@This(), s: *Store, base: RunOpts) void {
            defer job.ready.set(job.io);
            var o = base;
            o.session_id = 2;
            o.on_phase = phase;
            o.on_delta_ctx = job;
            o.prune_frontier = &job.frontier;
            const res = runTurn(std.testing.allocator, job.io, s, o, "other session", &.{}) catch return;
            defer std.testing.allocator.free(res.text);
            job.ok = std.mem.eql(u8, res.text, "THIRD");
        }
    };
    var job = Job{ .io = io };
    // Park the pruning turn after checkout. The other session must
    // borrow a different array and return it before pruning resumes.
    const result = compact: {
        const worker = try std.Thread.spawn(.{}, Job.run, .{ &job, &store, opts });
        defer {
            job.release.set(io);
            worker.join();
        }
        try job.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        break :compact try runTurn(gpa, io, &store, opts, "compact this", &.{});
    };
    defer gpa.free(result.text);
    serving.cancel(io);
    try std.testing.expect(job.ok);
    try std.testing.expectEqual(@as(u64, 4), job.frontier);
    try std.testing.expectEqualStrings("SECOND", result.text);
    try std.testing.expectEqual(@as(usize, 3), checks.requests);
    var mem = std.heap.ArenaAllocator.init(gpa);
    defer mem.deinit();
    var list = pool.take(io);
    defer pool.put(io, gpa, &list);
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expect(list.capacity >= 20);
    const ptr = list.items.ptr;
    const stats = try store.loadContextBlocksWithListAllocator(io, mem.allocator(), gpa, &list, 1, 1_000_000);
    try std.testing.expectEqual(@as(usize, 11), stats.rows);
    try std.testing.expectEqual(@as(u64, 10), list.items[0].seq);
    for (list.items) |item| try std.testing.expectEqual(@as(u64, 1), item.session_id);
    try std.testing.expectEqualStrings("FIRST", list.items[8].body.compaction.summary);
    try std.testing.expectEqualStrings("SECOND", list.items[10].body.assistant_msg.text);
    try std.testing.expect(ptr == list.items.ptr);
}

test "history buffer keeps a bounded spare after compaction and drops oversized arrays" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, "/", "test/model", .auto);
    var pool = loop.HistoryPool{};
    defer pool.slot.deinit(gpa);

    // Keep this independent of the standard library's growth factor.
    const limit = loop.HistoryPool.limit;
    try pool.slot.ensureTotalCapacityPrecise(gpa, limit);
    try store.appendBlock(.{
        .id = 1,
        .seq = 1,
        .session_id = 1,
        .ts = 0,
        .turn_id = 1,
        .body = .{ .user_msg = .{ .text = "covered" } },
    });
    try store.appendBlock(.{
        .id = 2,
        .seq = 2,
        .session_id = 1,
        .ts = 0,
        .turn_id = 2,
        .body = .{ .compaction = .{ .summary = "summary", .covers_from_seq = 1, .covers_to_seq = 1 } },
    });
    try store.appendBlock(.{
        .id = 3,
        .seq = 3,
        .session_id = 1,
        .ts = 0,
        .turn_id = 3,
        .body = .{ .user_msg = .{ .text = "tail" } },
    });
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var items = pool.take(io);
        defer pool.put(io, gpa, &items);
        const stats = try store.loadContextBlocksWithListAllocator(io, arena.allocator(), gpa, &items, 1, 1_000_000);
        try std.testing.expectEqual(@as(u64, 2), stats.rows);
        try std.testing.expectEqualStrings("summary", items.items[0].body.compaction.summary);
        try std.testing.expectEqualStrings("tail", items.items[1].body.user_msg.text);
    }
    try std.testing.expectEqual(limit, pool.slot.capacity);
    {
        var items = pool.take(io);
        defer pool.put(io, gpa, &items);
        try std.testing.expectEqual(@as(usize, 0), items.items.len);
        try items.ensureTotalCapacityPrecise(gpa, limit + 1);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.slot.capacity);
}
