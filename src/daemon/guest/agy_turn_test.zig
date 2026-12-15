//! Unit tests for agy_turn.zig: background task wait and reactive wakeup state
//! transitions.
const std = @import("std");
const Io = std.Io;
const agy_turn = @import("agy_turn.zig");
const agy = @import("../provider/agy.zig");
const loop = @import("../loop.zig");
const Store = @import("../store.zig").Store;

test "prompt end with open background task parks in waiting_background then finishes after reactive settle" {
    var state = agy_turn.TurnState{};

    // Prompt ends with 1 open background run_command.
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_background, state.onPromptEnd(1, false));
    try std.testing.expectEqual(agy_turn.TurnPhase.waiting_background, state.phase);

    // Waiting polls while background command is still open keep waiting.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onWaitTimeout(1, false, false, 1000));
    try std.testing.expectEqual(agy_turn.TurnPhase.waiting_background, state.phase);

    // Background command completes -> reactive wakeup begins.
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_provider, state.onUpdate(false, true, 0));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_active, state.phase);

    // Reactive wakeup calls another tool: usage_update arrives right before tool_call.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(true, false, 0));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_settling, state.phase);
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(false, true, 1));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_active, state.phase);

    // Tool finishes, final answer arrives, then usage_update -> settling -> timeout finishes turn.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(false, true, 0));
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(true, false, 0));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_settling, state.phase);
    try std.testing.expectEqual(agy_turn.TurnState.Action.finish_turn, state.onWaitTimeout(0, false, false, 5000));
}

test "subagent completion on disk transitions to reactive_active with bounded wakeup window" {
    var state = agy_turn.TurnState{};
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_background, state.onPromptEnd(1, false));

    // Subagent message lands on disk before agy emits a reactive ACP notification.
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_provider, state.onWaitTimeout(0, false, true, 1000));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_active, state.phase);
    try std.testing.expect(state.awaiting_wakeup);

    // Before the wakeup deadline, keep waiting.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onWaitTimeout(0, false, false, 3000));
    // Once the deadline passes with no reactive event (e.g. killed subagent), finish cleanly.
    try std.testing.expectEqual(
        agy_turn.TurnState.Action.finish_turn,
        state.onWaitTimeout(0, false, false, 1000 + agy_turn.follow_up_wait_ms),
    );
}

test "reactive wakeup that spawns a second background task returns to waiting_background" {
    var state = agy_turn.TurnState{};
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_background, state.onPromptEnd(1, false));
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_provider, state.onUpdate(false, true, 0));
    // Second background task launched during reactive turn; usage_update arrives with open_bg == 1.
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_background, state.onUpdate(true, false, 1));
    try std.testing.expectEqual(agy_turn.TurnPhase.waiting_background, state.phase);
}

test "background task finishing mid-step stays alive across long reactive TTFT when parent is busy" {
    var state = agy_turn.TurnState{};
    // Prompt ends after a background task already finished mid-step (open_bg == 0, pending_wakeup == true).
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onPromptEnd(0, true));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_settling, state.phase);

    // Settle window expires while agy's transcript shows SYSTEM_MESSAGE (parent_busy == true).
    try std.testing.expectEqual(agy_turn.TurnState.Action.enter_provider, state.onWaitTimeout(0, true, false, 1000));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_active, state.phase);
    try std.testing.expect(state.awaiting_wakeup);

    // LLM takes 25s (> follow_up_wait_ms) to emit its first token; parent_busy keeps extending.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onWaitTimeout(0, true, false, 10_000));
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onWaitTimeout(0, true, false, 25_000));

    // First token arrives, then usage_update -> settling -> parent_busy false -> finish_turn.
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(false, true, 0));
    try std.testing.expect(!state.awaiting_wakeup);
    try std.testing.expectEqual(agy_turn.TurnState.Action.keep_reading, state.onUpdate(true, false, 0));
    try std.testing.expectEqual(agy_turn.TurnPhase.reactive_settling, state.phase);
    try std.testing.expectEqual(agy_turn.TurnState.Action.finish_turn, state.onWaitTimeout(0, false, false, 27_000));
}

test "runAgyTurn stays alive across early end_turn until background command and reactive wakeup finish" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const script =
        \\#!/bin/sh
        \\set -eu
        \\# initialize, session/new, session/prompt
        \\IFS= read -r _
        \\echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\IFS= read -r _
        \\echo '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-bg","configOptions":[]}}'
        \\IFS= read -r _
        \\echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-bg","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"run_command","status":"in_progress","kind":"execute","title":"build project","rawInput":{"CommandLine":"zig build"}}}}'
        \\mkdir -p "$HOME/.gemini/antigravity-cli/brain/s-bg/.system_generated/tasks"
        \\echo 'compiling...' > "$HOME/.gemini/antigravity-cli/brain/s-bg/.system_generated/tasks/task-2.log"
        \\echo '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-bg","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"waiting"}}}}'
        \\echo '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}'
        \\sleep 0.2
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-bg","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","name":"run_command","status":"completed","kind":"execute","title":"build project","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-bg","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nall done"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-bg","update":{"sessionUpdate":"usage_update","used":42,"size":1000}}}'
        \\cat > /dev/null
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ root, "fake-agy" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(agy.binary_env, script_path);
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, root, "agy/default", .auto);
    const result = try loop.runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = root,
        .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .agy } },
        .cfg = .{ .guest_max_runtime_ms = 10_000 },
        .tool_environ = &env,
        .approval_mode = .auto,
    }, "build it", &.{});
    defer gpa.free(result.text);

    try std.testing.expectEqualStrings("all done", result.text);
    const blocks = try store.getBlocks(1, 1, 100);
    defer {
        for (blocks) |*b| b.deinit();
        gpa.free(blocks);
    }
    var saw_wait_note = false;
    var saw_final = false;
    for (blocks) |entry| switch (entry.blk.body) {
        .system_note => |n| if (std.mem.indexOf(u8, n.text, "waiting on background task: build project") != null) {
            saw_wait_note = true;
        },
        .assistant_msg => |m| if (std.mem.eql(u8, m.text, "all done")) {
            saw_final = true;
        },
        else => {},
    };
    try std.testing.expect(saw_wait_note);
    try std.testing.expect(saw_final);
}

test "runAgyTurn waits for .system_generated subagent reply after early end_turn" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const script =
        \\#!/bin/sh
        \\set -eu
        \\IFS= read -r _
        \\printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\IFS= read -r _
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-sub","configOptions":[]}}'
        \\IFS= read -r _
        \\mkdir -p "$HOME/.gemini/antigravity-cli/brain/s-sub/.system_generated/subagents"
        \\mkdir -p "$HOME/.gemini/antigravity-cli/brain/s-sub/.system_generated/messages"
        \\printf '%s' '{"conversationId":"sub-1","subagentDescriptor":{"typeName":"self","role":"Sleeper"},"state":"SUBAGENT_STATE_ALIVE"}' > "$HOME/.gemini/antigravity-cli/brain/s-sub/.system_generated/subagents/sub-1.json"
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-sub","update":{"sessionUpdate":"tool_call","toolCallId":"call_sub","name":"invoke_subagent","status":"in_progress","kind":"other","title":"Run invoke_subagent"}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-sub","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_sub","name":"invoke_subagent","status":"completed","kind":"other","title":"Run invoke_subagent"}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-sub","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"waiting_sub"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}'
        \\sleep 0.2
        \\printf '%s' '{"id":"msg-1","sender":"sub-1","recipient":"s-sub","content":"SUB_DONE"}' > "$HOME/.gemini/antigravity-cli/brain/s-sub/.system_generated/messages/msg-1.json"
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-sub","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n\nsubagent finished"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-sub","update":{"sessionUpdate":"usage_update","used":55,"size":1000}}}'
        \\cat > /dev/null
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ root, "fake-agy-sub" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(agy.binary_env, script_path);
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, root, "agy/default", .auto);
    const result = try loop.runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = root,
        .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .agy } },
        .cfg = .{ .guest_max_runtime_ms = 10_000 },
        .tool_environ = &env,
        .approval_mode = .auto,
    }, "spawn sleeper", &.{});
    defer gpa.free(result.text);

    try std.testing.expectEqualStrings("subagent finished", result.text);
}

test "runAgyTurn waits when background command finishes mid-step before usage_update and reactive TTFT exceeds settle window" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Reproduces the task-669 race:
    // 1. Prompt ends with task-1 open -> waiting_background.
    // 2. task-1 completes -> reactive_active; model launches task-2 (git commit).
    // 3. task-2 completes BEFORE the model's "waiting on commit" reply finishes
    //    (open_bg drops to 0, message + SYSTEM_MESSAGE written to disk).
    // 4. Model's "waiting on commit" reply finishes with usage_update (open_bg == 0).
    // 5. Reactive LLM step takes 2.2s (> 1.5s reactive_settle_ms) before emitting
    //    the final answer and writing PLANNER_RESPONSE (DONE) to transcript.jsonl.
    const script =
        \\#!/bin/sh
        \\set -eu
        \\IFS= read -r _
        \\printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\IFS= read -r _
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-race","configOptions":[]}}'
        \\IFS= read -r _
        \\BRAIN="$HOME/.gemini/antigravity-cli/brain/s-race/.system_generated"
        \\mkdir -p "$BRAIN/logs" "$BRAIN/messages/undelivered" "$BRAIN/tasks"
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"run_command","status":"in_progress","kind":"execute","title":"zig build test"}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"waiting tests"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}'
        \\sleep 0.1
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","name":"run_command","status":"completed","kind":"execute","title":"zig build test","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"run_command","status":"in_progress","kind":"execute","title":"git commit"}}}'
        \\# task-2 finishes while the model is still generating "waiting commit"
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","name":"run_command","status":"completed","kind":"execute","title":"git commit","content":[{"type":"content","content":{"type":"text","text":"[branch abc1234] ok"}}]}}}'
        \\printf '%s' '{"id":"msg-669","sender":"s-race/task-2","priority":"MESSAGE_PRIORITY_HIGH","content":"git commit finished"}' > "$BRAIN/messages/msg-669.json"
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"waiting commit"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"usage_update","used":50,"size":1000}}}'
        \\printf '%s' '{"msg-669":true}' > "$BRAIN/messages/read.json"
        \\printf '%s\n' '{"step_index":670,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"waiting commit"}' >> "$BRAIN/logs/transcript.jsonl"
        \\printf '%s\n' '{"step_index":671,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"task-2 finished"}' >> "$BRAIN/logs/transcript.jsonl"
        \\# Simulate LLM TTFT longer than reactive_settle_ms (1.5s)
        \\sleep 2.2
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"commit abc1234 landed"}}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-race","update":{"sessionUpdate":"usage_update","used":60,"size":1000}}}'
        \\printf '%s\n' '{"step_index":672,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"commit abc1234 landed"}' >> "$BRAIN/logs/transcript.jsonl"
        \\cat > /dev/null
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ root, "fake-agy-race" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(agy.binary_env, script_path);
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, root, "agy/default", .auto);
    const result = try loop.runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = root,
        .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .agy } },
        .cfg = .{ .guest_max_runtime_ms = 15_000 },
        .tool_environ = &env,
        .approval_mode = .auto,
    }, "test and commit", &.{});
    defer gpa.free(result.text);

    try std.testing.expectEqualStrings("commit abc1234 landed", result.text);
}

test "runAgyTurn handover at end_turn in waiting_background preserves subagents and follows reactive reply" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Pre-populate Antigravity's on-disk subagent state from before /reboot.
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain/s-handover/.system_generated/subagents");
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain/s-handover/.system_generated/messages");
    try tmp.dir.createDirPath(io, ".gemini/antigravity-cli/brain/sub-1/.system_generated/logs");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/s-handover/.system_generated/subagents/sub-1.json",
        .data =
        \\{"conversationId":"sub-1","subagentDescriptor":{"typeName":"research","role":"Web Security Auditor"},"state":"SUBAGENT_STATE_ALIVE"}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".gemini/antigravity-cli/brain/sub-1/.system_generated/logs/transcript.jsonl",
        .data =
        \\{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","tool_calls":[{"name":"read_file","args":{"Path":"\"src/client/web.zig\""}}]}
        ++ "\n",
    });

    // Keeper journal: predecessor detached right after session/prompt end_turn
    // while waiting_background; reactive synthesis arrived after handover.
    const prefix =
        \\{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
    ++ "\n" ++
        \\{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-handover","configOptions":[]}}
    ++ "\n" ++
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-handover","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"waiting_sub"}}}}
    ++ "\n" ++
        \\{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":2}}}
    ++ "\n";
    const after_handover =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-handover","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"final audit report"}}}}
    ++ "\n" ++
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-handover","update":{"sessionUpdate":"usage_update","used":88,"size":1000}}}
    ++ "\n";
    const keeper_dir = try std.fs.path.join(gpa, &.{ root, "keeper" });
    defer gpa.free(keeper_dir);
    try tmp.dir.createDirPath(io, "keeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "keeper/out", .data = prefix ++ after_handover });

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");

    const msg_path = try std.fs.path.join(gpa, &.{ root, ".gemini", "antigravity-cli", "brain", "s-handover", ".system_generated", "messages", "msg-1.json" });
    defer gpa.free(msg_path);

    const ActivityProbe = struct {
        io: Io,
        msg_path: []const u8,
        saw_subagent: bool = false,
        saw_model: bool = false,
        saw_started: bool = false,
        fn onActivity(ctx: ?*anyopaque, items: []const @import("../../core/proto.zig").GuestActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            for (items) |it| {
                if (std.mem.eql(u8, it.id, "sub-1")) {
                    const first = !self.saw_subagent;
                    self.saw_subagent = true;
                    if (std.mem.eql(u8, it.model, "gemini-4-neon-high")) self.saw_model = true;
                    if (it.started_at_ms == 55_000) self.saw_started = true;
                    // Once sub-1 is live on the successor, deliver its reply so
                    // the turn settles cleanly after the reactive synthesis.
                    if (first) {
                        Io.Dir.cwd().writeFile(self.io, .{
                            .sub_path = self.msg_path,
                            .data =
                            \\{"id":"msg-1","sender":"sub-1","recipient":"s-handover","priority":"MESSAGE_PRIORITY_HIGH","content":"SUB_DONE"}
                            ,
                        }) catch {};
                    }
                }
            }
        }
    };
    var probe = ActivityProbe{ .io = io, .msg_path = msg_path };

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, root, "agy/default", .auto);
    const result = try loop.runTurn(gpa, io, &store, .{
        .session_id = 1,
        .cwd = root,
        .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .agy } },
        .cfg = .{ .guest_max_runtime_ms = 10_000 },
        .tool_environ = &env,
        .approval_mode = .auto,
        .on_delta_ctx = &probe,
        .on_guest_activity = ActivityProbe.onActivity,
        .guest_attach = .{
            .dir = keeper_dir,
            .replay_until = prefix.len,
            .inputs_sent = 1,
            .round = 1,
            .phase = "waiting_background",
            .detached_at_ms = 0,
            .active_subagents = &.{.{ .id = "sub-1", .started_at_ms = 55_000 }},
        },
    }, "", &.{});
    defer gpa.free(result.text);

    // Subagent re-adopted with model & original start time, and turn stayed
    // alive past replay_until to receive the reactive synthesis.
    try std.testing.expect(probe.saw_subagent);
    try std.testing.expect(probe.saw_model);
    try std.testing.expect(probe.saw_started);
    try std.testing.expectEqualStrings("final audit report", result.text);
}

test "Antigravity offloaded show_image resources are loaded as inline image attachments" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    const png_bytes = @embedFile("png_sample_rgba");
    try tmp.dir.writeFile(io, .{ .sub_path = "media_0.png", .data = png_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an image\n" });

    const img_path = try std.fs.path.join(gpa, &.{ dir, "media_0.png" });
    defer gpa.free(img_path);
    const txt_path = try std.fs.path.join(gpa, &.{ dir, "notes.txt" });
    defer gpa.free(txt_path);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Offloaded PNG marker in tool result body -> extracted and base64-encoded.
    const update_json =
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c1","name":"mcp_marlin_show_image","status":"completed"}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, update_json, .{});
    const body = try std.fmt.allocPrint(
        arena,
        "Shown to the user: preview.png\n[Resource offloaded to file://{s}]\n[Resource offloaded to file://{s}]",
        .{ img_path, txt_path },
    );
    const images = try agy_turn.resultImagesWithOffload(arena, io, parsed.value, body, dir, true);
    try std.testing.expectEqual(@as(usize, 1), images.len);
    try std.testing.expectEqualStrings("image/png", images[0].media_type);

    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(images[0].data_base64);
    const decoded = try arena.alloc(u8, dec_len);
    try std.base64.standard.Decoder.decode(decoded, images[0].data_base64);
    try std.testing.expectEqualStrings(png_bytes, decoded);

    // 2. Fallback to rawInput.path on completed mcp_marlin_show_image when no marker is present.
    const fallback_json = try std.fmt.allocPrint(
        arena,
        "{{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"c2\",\"name\":\"mcp_marlin_show_image\",\"status\":\"completed\",\"rawInput\":{{\"path\":\"{s}\"}}}}",
        .{img_path},
    );
    const parsed_fb = try std.json.parseFromSlice(std.json.Value, arena, fallback_json, .{});
    const fb_images = try agy_turn.resultImagesWithOffload(arena, io, parsed_fb.value, "Shown to the user: preview.png", dir, true);
    try std.testing.expectEqual(@as(usize, 1), fb_images.len);
    try std.testing.expectEqualStrings("image/png", fb_images[0].media_type);

    // 3. Failed call never attaches images.
    const failed = try agy_turn.resultImagesWithOffload(arena, io, parsed.value, body, dir, false);
    try std.testing.expectEqual(@as(usize, 0), failed.len);
}

test "Antigravity uses available sandboxed auto on fresh and resumed default turns only" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const script =
        \\#!/usr/bin/env python3
        \\import json, os, sys
        \\want, offered, current, sandbox = os.environ["EXPECT"].split()
        \\assert ("--sandbox" in sys.argv) == (sandbox == "yes")
        \\assert "--dangerously-skip-permissions" not in sys.argv
        \\for line in sys.stdin:
        \\    r = json.loads(line)
        \\    m = r["method"]
        \\    result = {}
        \\    if m in ("session/new", "session/resume"):
        \\        values = ["default"] + (["auto"] if offered == "yes" else [])
        \\        result = dict(sessionId="session", configOptions=[dict(id="mode", currentValue=current, options=[dict(value=v) for v in values])])
        \\    elif m == "session/set_config_option":
        \\        assert r["params"]["configId"] == "mode"
        \\        current = r["params"]["value"]
        \\    elif m == "session/prompt":
        \\        assert current == want
        \\        if os.environ.get("CHECK_UPLOAD"):
        \\            text = r["params"]["prompt"][0]["text"]
        \\            path = next(x.strip().split()[0] for x in text.splitlines() if "/marlin-attachments/" in x)
        \\            for i, target in enumerate([path, path + ".other"]):
        \\                call = dict(kind="read", rawInput=dict(Path=target), toolCallId=str(i))
        \\                options = [dict(kind="allow_once", optionId="once"), dict(kind="reject_once", optionId="no")]
        \\                print(json.dumps(dict(jsonrpc="2.0", method="session/request_permission", id=51+i, params=dict(toolCall=call, options=options))), flush=True)
        \\                answer = json.loads(next(sys.stdin))
        \\                assert answer["result"]["outcome"]["optionId"] == ("once" if i == 0 else "no")
        \\        print(json.dumps(dict(jsonrpc="2.0",method="session/update",params=dict(sessionId="session",update=dict(sessionUpdate="agent_message_chunk",content=dict(type="text",text="OK"))))),flush=True)
        \\        result = dict(stopReason="end_turn")
        \\    print(json.dumps(dict(jsonrpc="2.0",id=r["id"],result=result)),flush=True)
    ;
    const path = try std.fs.path.joinZ(gpa, &.{ root, "fake-agy" });
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-agy", .data = script });
    _ = std.c.chmod(path, 0o755);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(agy.binary_env, path);
    try env.put("HOME", root);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, root, "agy/default", .auto);
    try env.put("TMPDIR", root);
    const bytes = "image bytes";
    const hash = try store.putBlob(bytes, 10);
    defer gpa.free(hash);
    const refs = [_]@import("../../core/block.zig").MediaRef{.{ .hash = hash, .mime = "image/png", .name = "upload.png", .byte_len = bytes.len }};
    var gate = @import("../approval.zig").Gate{};
    for ([_][]const u8{ "auto yes default yes", "auto yes default yes", "default no default yes", "default yes auto no", "default yes auto no", "default yes auto no" }, 0..) |expected, i| {
        try env.put("EXPECT", expected);
        try env.put("CHECK_UPLOAD", if (i == 0) "1" else "");
        const result = try loop.runTurn(gpa, io, &store, .{
            .session_id = 1,
            .cwd = root,
            .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .agy } },
            .cfg = .{ .guest_max_runtime_ms = 10_000 },
            .tool_environ = &env,
            .gate = &gate,
            .approval_mode = if (i == 3) .auto else .default,
            .tool_profile = switch (i) {
                4 => .read_only,
                5 => .plan,
                else => .full,
            },
        }, "test", if (i == 0) &refs else &.{});
        defer gpa.free(result.text);
        try std.testing.expectEqualStrings("OK", result.text);
    }
}
