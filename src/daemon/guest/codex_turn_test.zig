//! Unit tests for codex_turn.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in codex_turn.zig.

const std = @import("std");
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

test "Codex file changes retain paths and normalize added and deleted contents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const item = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"type":"fileChange","changes":[{"path":"/w/new.zig","kind":{"type":"add"},"diff":"const x = 1;\n\n"},{"path":"/w/old.py","kind":{"type":"delete"},"diff":"print('old')"},{"path":"/w/from.zig","kind":{"type":"update","move_path":"/w/to.zig"},"diff":"@@ -1 +1 @@\n-old\n+new"},{"path":"/w/empty.txt","kind":{"type":"add"},"diff":""}]}
    , .{});
    const body = try @import("codex_turn.zig").codexToolBody(arena, item);
    try std.testing.expect(std.mem.indexOf(u8, body, "--- /dev/null\n+++ /w/new.zig\n@@ -0,0 +1,2 @@\n+const x = 1;\n+\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "--- /w/old.py\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-print('old')\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "--- /w/from.zig\n+++ /w/to.zig\n@@ -1 +1 @@\n-old\n+new") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "+++ /w/empty.txt\n@@ -0,0 +0,0 @@\n"));
}

const codex_turn = @import("codex_turn.zig");

test {
    std.testing.refAllDecls(codex_turn);
}

test "one-off permission approvals echo exactly the rendered scope and never persist it" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const bytes = try std.json.Stringify.valueAlloc(arena, .{ .fileSystem = .{ .write = [_][]const u8{"/build cache"} }, .network = .{ .enabled = false } }, .{});
    const requested = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const granted = try codex_turn.permissionGrant(arena, requested, true);
    try std.testing.expectEqualStrings("turn", granted.object.get("scope").?.string);
    try std.testing.expectEqualStrings(bytes, try std.json.Stringify.valueAlloc(arena, granted.object.get("permissions").?, .{}));
    const refused = try codex_turn.permissionGrant(arena, requested, false);
    try std.testing.expectEqual(@as(usize, 0), refused.object.get("permissions").?.object.count());
    try std.testing.expectError(error.BadCodexPermissionRequest, codex_turn.permissionGrant(arena, .null, true));
}

test "authentication errors never enter Codex automatic continuation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        \\{"message":"Bad Request","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":401}}}
        ,
        \\{"message":"refresh_token_reused","codexErrorInfo":"internalServerError"}
        ,
        \\{"message":"session expired","codexErrorInfo":"other"}
        ,
    }) |json| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        const failure = try codex_turn.turnFailure(arena, value);
        try std.testing.expect(!failure.recoverable);
        try std.testing.expect(std.mem.startsWith(u8, failure.text, "Codex login required:"));
    }
}

test "child turn completion is not the root turn boundary" {
    var child = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"threadId":"child-thread","turn":{"rootTurnId":"root-turn","status":"completed"}}
    , .{});
    defer child.deinit();
    try std.testing.expect(!codex_turn.isPrimaryCodexThread(child.value, "root-thread"));

    var root = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"threadId":"root-thread","turn":{"status":"completed"}}
    , .{});
    defer root.deinit();
    try std.testing.expect(codex_turn.isPrimaryCodexThread(root.value, "root-thread"));
}

test "codex permission modes reach new and resumed threads" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-permissions");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\read -r sandbox approval method < expected
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) echo '{"id":1,"result":{}}' ;;
        \\    *'"method":"account/read"'*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}' ;;
        \\    *'"method":"thread/start"'*|*'"method":"thread/resume"'*)
        \\      case "$line" in *\"method\":\"$method\"*) ;; *) exit 10 ;; esac
        \\      case "$line" in *\"sandbox\":\"$sandbox\"*) ;; *) exit 11 ;; esac
        \\      case "$line" in *\"approvalPolicy\":\"$approval\"*) ;; *) exit 12 ;; esac
        \\      case "$line" in *'"developerInstructions":"Keep the user informed'*) ;; *) exit 14 ;; esac
        \\      echo '{"id":3,"result":{"thread":{"id":"permissions-thread"}}}' ;;
        \\    *'"method":"turn/start"'*)
        \\      case "$line" in *\"approvalPolicy\":\"$approval\"*) ;; *) exit 13 ;; esac
        \\      echo '{"id":4,"result":{"turn":{"id":"permissions-turn"}}}'
        \\      echo '{"method":"item/completed","params":{"item":{"id":"reply","type":"agentMessage","text":"OK","phase":"final_answer"}}}'
        \\      echo '{"method":"turn/completed","params":{"turn":{"id":"permissions-turn","status":"completed"}}}' ;;
        \\  esac
        \\done
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-codex" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);
    const expected_path = try std.fs.path.join(gpa, &.{ temp.path, "expected" });
    defer gpa.free(expected_path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    // Exercise both fresh threads and permission changes on existing threads.
    for ([_]loop.ToolProfile{ .full, .read_only, .plan }, 1..) |profile, session_id| {
        try store.createSession(session_id, 0, temp.path, "codex/default", .auto);
        var live = std.atomic.Value(u8).init(@backingInt(approval.Mode.auto));
        const opts: loop.RunOpts = .{
            .session_id = session_id,
            .cwd = temp.path,
            .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
            .cfg = config.defaults(),
            .tool_environ = &env,
            .tool_profile = profile,
            .approval_mode = .default,
            .approval_mode_live = &live,
        };
        for ([_]approval.Mode{ .auto, .default, .auto }, 0..) |mode, turn| {
            live.store(@backingInt(mode), .release);
            const expected = try std.fmt.allocPrint(gpa, "{s} {s} {s}\n", .{
                if (profile != .full) "read-only" else if (mode == .auto) "danger-full-access" else "workspace-write",
                if (profile != .full or mode == .auto) "never" else "on-request",
                if (turn == 0) "thread/start" else "thread/resume",
            });
            defer gpa.free(expected);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = expected_path, .data = expected });
            const result = try loop.runTurn(gpa, io, &store, opts, "check permissions", &.{});
            defer gpa.free(result.text);
            try std.testing.expectEqualStrings("OK", result.text);
        }
    }
}

test "Git defaults and saved project roots select the vendor sandbox on fresh and resumed Codex threads only" {
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-project-policy");
    defer temp.deinit();
    var memory = std.heap.ArenaAllocator.init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const script =
        \\#!/usr/bin/env python3
        \\import json, sys
        \\expected = json.load(open("expected.json"))
        \\for line in sys.stdin:
        \\    request = json.loads(line)
        \\    method = request.get("method")
        \\    params = request.get("params", {})
        \\    result = None
        \\    if method == "initialize":
        \\        assert params["capabilities"]["experimentalApi"] == expected["scoped"]
        \\        result = {}
        \\    elif method == "account/read":
        \\        result = {"account": {"type": "chatgpt"}}
        \\    elif method in ("thread/start", "thread/resume"):
        \\        assert method == expected["method"]
        \\        if method == "thread/resume":
        \\            assert params["threadId"] == "project-thread"
        \\            if params.get("excludeTurns") is not True:
        \\                # A long rollout exceeds the event cap in one resume reply.
        \\                # Stream the synthetic history only on regression.
        \\                turn = {"text": "x" * (1024 * 1024)}
        \\                payload = {"thread": {"id": "project-thread", "turns": [turn] * 65}}
        \\                json.dump({"id": request["id"], "result": payload}, sys.stdout)
        \\                print(flush=True)
        \\                continue
        \\        else:
        \\            assert "excludeTurns" not in params
        \\        assert params["approvalPolicy"] == expected["approval"]
        \\        if expected["scoped"]:
        \\            assert params["permissions"] == "marlin_project" and params["sandbox"] is None
        \\            config = params["config"]
        \\            assert config["default_permissions"] == "marlin_project"
        \\            policy = config["permissions"]["marlin_project"]
        \\            assert policy["extends"] == ":workspace" and policy["network"]["enabled"]
        \\            fs = policy["filesystem"]
        \\            git = expected["git"]
        \\            assert fs[git] == "write"
        \\            assert all(fs[git + "/" + k] == "read" for k in ("hooks", "config", "config.lock", "config.worktree"))
        \\            assert fs.get(expected["cache"]) == ("write" if expected["saved"] else None)
        \\        else:
        \\            assert params["permissions"] is None and params["config"] is None
        \\            assert params["sandbox"] == expected["sandbox"]
        \\        result = {"thread": {"id": "project-thread"}}
        \\    elif method == "turn/start":
        \\        assert params["permissions"] == ("marlin_project" if expected["scoped"] else None)
        \\        assert params["effort"] == ("ultra" if expected["saved"] else None)
        \\        result = {"turn": {"id": "project-turn"}}
        \\    if result is not None:
        \\        print(json.dumps({"id": request["id"], "result": result}), flush=True)
        \\    if method == "turn/start":
        \\        print(json.dumps({"method": "item/completed", "params": {"item": {"id": "answer", "type": "agentMessage", "text": "OK", "phase": "final_answer"}}}), flush=True)
        \\        print(json.dumps({"method": "turn/completed", "params": {"turn": {"id": "project-turn", "status": "completed"}}}), flush=True)
    ;
    const peer = try std.fs.path.joinZ(arena, &.{ temp.path, "peer" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = peer, .data = script });
    _ = std.c.chmod(peer, 0o755);
    const expected_path = try std.fs.path.join(arena, &.{ temp.path, "expected.json" });
    const cache = try @import("../project_permissions.zig").canonicalPath(arena, io, temp.path, "build cache");
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, peer);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    const git = try std.fs.path.join(arena, &.{ temp.path, ".git" });
    try Io.Dir.cwd().createDirPath(io, git);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ git, "HEAD" }), .data = "ref: refs/heads/main\n" });
    const project = try @import("../project_permissions.zig").projectRoot(arena, io, temp.path);
    for ([_]loop.ToolProfile{ .full, .read_only, .plan }, 1..) |tool_profile, sid| {
        try store.createSession(sid, 0, temp.path, "codex/default", .auto);
        for ([_]approval.Mode{ .default, .auto, .default }, 0..) |mode, turn| {
            const scoped = tool_profile == .full and mode == .default;
            const expected = try std.json.Stringify.valueAlloc(arena, .{
                .scoped = scoped,
                .method = if (turn == 0) "thread/start" else "thread/resume",
                .approval = if (tool_profile != .full or mode == .auto) "never" else "on-request",
                .sandbox = if (tool_profile != .full) "read-only" else if (mode == .auto) "danger-full-access" else "workspace-write",
                .cache = cache,
                .git = try Io.Dir.realPathFileAbsoluteAlloc(io, git, arena),
                .saved = turn != 0,
            }, .{});
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = expected_path, .data = expected });
            // Full access and read-only profiles remain usable even if a
            // saved project record is corrupt; neither consumes that grant.
            try store.setProjectPermissions(project, if (scoped and turn == 0) null else if (scoped)
                try std.json.Stringify.valueAlloc(arena, .{ .write_roots = [_][]const u8{cache} }, .{})
            else
                "invalid fixture record");
            const result = try loop.runTurn(gpa, io, &store, .{
                .session_id = sid,
                .cwd = temp.path,
                .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
                .cfg = config.defaults(),
                .tool_environ = &env,
                .effort = if (turn == 0) .auto else @import("../../core/effort.zig").Effort.fromName("ultra").?,
                .tool_profile = tool_profile,
                .approval_mode = mode,
            }, "use the saved project roots", &.{});
            defer gpa.free(result.text);
            try std.testing.expectEqualStrings("OK", result.text);
        }
    }
}

test "codex otel overrides stand down for an operator-configured collector" {
    const OtelGuest = @import("../loop.zig").OtelGuest;
    const guest: OtelGuest = .{
        .base_endpoint = "https://otel.mirador.org",
        .headers = "Authorization=Bearer%20marlin",
        .capture_content = true,
    };

    // No collector configured by the operator: Marlin's pass-down applies.
    const applied = codex_turn.otelOverrides(guest, false).?;
    try std.testing.expectEqualStrings("https://otel.mirador.org", applied.base_endpoint);
    try std.testing.expectEqualStrings("Authorization=Bearer%20marlin", applied.headers);
    try std.testing.expect(applied.capture_content);

    // The operator's own [otel] exporter wins outright: overriding just the
    // endpoint would pair Marlin's collector with their Authorization header.
    try std.testing.expect(codex_turn.otelOverrides(guest, true) == null);
    // Marlin not exporting: nothing to pass down either way.
    try std.testing.expect(codex_turn.otelOverrides(null, false) == null);
    try std.testing.expect(codex_turn.otelOverrides(null, true) == null);
}

test "codex app-server requests carry the turn's W3C trace context" {
    const gpa = std.testing.allocator;
    const traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
    // Request bodies are arena-owned in production; here too.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var traced_out: std.Io.Writer.Allocating = .init(gpa);
    defer traced_out.deinit();
    try codex_turn.codexRequest(
        arena,
        &traced_out.writer,
        "turn/start",
        7,
        codex.traceFor(traceparent),
        .{ .threadId = "thread-1" },
    );

    const traced = try std.json.parseFromSlice(std.json.Value, gpa, traced_out.written(), .{});
    defer traced.deinit();
    try std.testing.expectEqual(@as(i64, 7), traced.value.object.get("id").?.integer);
    // The app-server reads the JSON-RPC field, not the TRACEPARENT env var:
    // env-only runs produced parentless spans in unrelated trace ids, while
    // this field nests its spans under Marlin's turn span.
    const sent = traced.value.object.get("trace").?.object.get("traceparent").?;
    try std.testing.expectEqualStrings(traceparent, sent.string);
    try std.testing.expectEqualStrings(
        "thread-1",
        traced.value.object.get("params").?.object.get("threadId").?.string,
    );

    // No turn trace: the wire keeps exactly its pre-telemetry shape.
    var untraced_out: std.Io.Writer.Allocating = .init(gpa);
    defer untraced_out.deinit();
    try codex_turn.codexRequest(
        arena,
        &untraced_out.writer,
        "turn/start",
        7,
        codex.traceFor(null),
        .{ .threadId = "thread-1" },
    );
    const untraced = try std.json.parseFromSlice(std.json.Value, gpa, untraced_out.written(), .{});
    defer untraced.deinit();
    try std.testing.expect(untraced.value.object.get("trace") == null);
}

test "Codex failure classification keeps permanent errors terminal and preserves details" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { json: []const u8, recoverable: bool, text: []const u8 }{
        .{ .json = "{\"message\":\"{\\\"detail\\\":\\\"Bad Request\\\"}\",\"codexErrorInfo\":\"other\"}", .recoverable = true, .text = "Bad Request (the backend supplied no further explanation)" },
        .{ .json = "{\"message\":\"connection lost\",\"codexErrorInfo\":{\"responseStreamDisconnected\":{\"httpStatusCode\":503}},\"additionalDetails\":\"request id abc\"}", .recoverable = true, .text = "connection lost (Codex: responseStreamDisconnected) (HTTP 503): request id abc" },
        .{ .json = "{\"message\":\"Unauthorized\",\"codexErrorInfo\":{\"httpConnectionFailed\":{\"httpStatusCode\":401}}}", .recoverable = false, .text = @import("../../core/guest.zig").loginRequiredNote(.codex) },
    }) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.json, .{});
        const failure = try codex_turn.turnFailure(arena, value);
        try std.testing.expectEqual(case.recoverable, failure.recoverable);
        try std.testing.expectEqualStrings(case.text, failure.text);
    }
    for ([_][]const u8{ "unauthorized", "badRequest", "contextWindowExceeded", "usageLimitExceeded", "rateLimitExceeded", "cyberPolicy", "misalignmentPolicyViolation", "sandboxError" }) |kind| {
        const raw = try std.fmt.allocPrint(arena, "{{\"message\":\"Bad Request\",\"codexErrorInfo\":\"{s}\"}}", .{kind});
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        try std.testing.expect(!(try codex_turn.turnFailure(arena, value)).recoverable);
    }
}

test "Codex terminal failure continues the same thread with bounded attempts and cancellation" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-recovery");
    defer temp.deinit();
    const script =
        \\#!/bin/sh
        \\read -r mode < mode
        \\n=0
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) echo '{"id":1,"result":{}}' ;;
        \\    *'"method":"account/read"'*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}' ;;
        \\    *'"method":"thread/start"'*) echo '{"id":3,"result":{"thread":{"id":"saved-thread"}}}' ;;
        \\    *'"method":"turn/start"'*)
        \\      n=$((n+1))
        \\      echo "$n" > attempts
        \\      case "$line" in *'"threadId":"saved-thread"'*) ;; *) exit 10 ;; esac
        \\      if [ "$n" -gt 1 ]; then
        \\        case "$line" in *'Continue the interrupted task from the current saved state.'*) ;; *) exit 11 ;; esac
        \\        case "$line" in *ORIGINAL_REQUEST*) exit 12 ;; esac
        \\      fi
        \\      id=$((n+3))
        \\      if [ "$mode" = rpc ] && [ "$n" -gt 1 ]; then
        \\        echo '{"id":5,"error":{"code":-32602,"message":"invalid continuation"}}'
        \\        continue
        \\      fi
        \\      echo "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn-$n\"}}}"
        \\      if [ "$n" -eq 1 ]; then
        \\        echo '{"method":"item/started","params":{"threadId":"saved-thread","item":{"type":"commandExecution","id":"only-once","command":"completed action"}}}'
        \\        echo '{"method":"item/completed","params":{"threadId":"saved-thread","item":{"type":"commandExecution","id":"only-once","status":"completed","aggregatedOutput":"done"}}}'
        \\      fi
        \\      echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"saved-thread","tokenUsage":{"last":{"inputTokens":12,"outputTokens":4}}}}'
        \\      if [ "$mode" = vendor ] || { [ "$mode" = recover ] && [ "$n" -gt 1 ]; }; then
        \\        echo '{"method":"error","params":{"threadId":"child","turnId":"child-turn","willRetry":false,"error":{"message":"child failure"}}}'
        \\        echo '{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"child-turn","status":"failed","error":{"message":"child failure"}}}}'
        \\        echo '{"method":"turn/completed","params":{"threadId":"saved-thread","turn":{"id":"stale-turn","status":"failed","error":{"message":"stale failure"}}}}'
        \\        echo '{"method":"error","params":{"threadId":"saved-thread","willRetry":true,"error":{"message":"vendor is retrying","codexErrorInfo":"internalServerError"}}}'
        \\        echo '{"method":"item/completed","params":{"threadId":"saved-thread","item":{"type":"agentMessage","id":"reply","text":"RECOVERED","phase":"final_answer"}}}'
        \\        echo "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"saved-thread\",\"turn\":{\"id\":\"turn-$n\",\"status\":\"completed\"}}}"
        \\      else
        \\        kind=other
        \\        [ "$mode" != permanent ] || kind=unauthorized
        \\        echo "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"saved-thread\",\"turn\":{\"id\":\"turn-$n\",\"status\":\"failed\",\"error\":{\"message\":\"{\\\"detail\\\":\\\"Bad Request\\\"}\",\"codexErrorInfo\":\"$kind\"}}}}"
        \\      fi ;;
        \\  esac
        \\done
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-codex" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);
    const mode_path = try std.fs.path.join(gpa, &.{ temp.path, "mode" });
    defer gpa.free(mode_path);
    const attempts_path = try std.fs.path.join(gpa, &.{ temp.path, "attempts" });
    defer gpa.free(attempts_path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");
    const Probe = struct {
        cancel: std.atomic.Value(bool) = .init(false),
        cancel_recovery: bool,
        recovery_notes: usize = 0,

        fn onBlock(ctx: ?*anyopaque, b: block.Block) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (b.body != .system_note) return;
            if (std.mem.indexOf(u8, b.body.system_note.text, "Continuing the existing thread automatically") == null) return;
            self.recovery_notes += 1;
            if (self.cancel_recovery) self.cancel.store(true, .release);
        }
    };
    for ([_][]const u8{ "recover", "repeat", "permanent", "cancel", "deadline", "vendor", "rpc" }) |mode| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = mode_path, .data = mode });
        var store = try Store.open(gpa, null);
        defer store.close();
        try store.createSession(1, 0, temp.path, "codex/default", .auto);
        var probe = Probe{ .cancel_recovery = std.mem.eql(u8, mode, "cancel") };
        var cfg = config.defaults();
        const deadline = std.mem.eql(u8, mode, "deadline");
        cfg.guest_max_runtime_ms = if (deadline) 2_000 else 10_000;
        const opts: loop.RunOpts = .{
            .session_id = 1,
            .cwd = temp.path,
            .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
            .cfg = cfg,
            .tool_environ = &env,
            .cancel = &probe.cancel,
            .on_block = Probe.onBlock,
            .on_delta_ctx = &probe,
        };
        const expected_attempts: usize = if (std.mem.eql(u8, mode, "repeat")) 3 else if (std.mem.eql(u8, mode, "recover") or std.mem.eql(u8, mode, "rpc")) 2 else 1;
        if (std.mem.eql(u8, mode, "recover") or std.mem.eql(u8, mode, "vendor") or std.mem.eql(u8, mode, "cancel")) {
            const result = try loop.runTurn(gpa, io, &store, opts, "ORIGINAL_REQUEST", &.{});
            defer gpa.free(result.text);
            try std.testing.expectEqual(probe.cancel_recovery, result.interrupted);
            if (!probe.cancel_recovery) try std.testing.expectEqualStrings("RECOVERED", result.text);
            try std.testing.expectEqual(@as(u64, expected_attempts * 12), result.tokens_in);
            try std.testing.expectEqual(@as(u64, expected_attempts * 4), result.tokens_out);
        } else if (deadline) {
            try std.testing.expectError(error.DelegateTimeout, loop.runTurn(gpa, io, &store, opts, "ORIGINAL_REQUEST", &.{}));
        } else {
            try std.testing.expectError(error.DelegateFailed, loop.runTurn(gpa, io, &store, opts, "ORIGINAL_REQUEST", &.{}));
            const detail = @import("shared.zig").lastDelegateErrorNote().?;
            try std.testing.expect(std.mem.indexOf(u8, detail, if (std.mem.eql(u8, mode, "repeat")) "Stopped after 2" else if (std.mem.eql(u8, mode, "rpc")) "invalid continuation" else "Codex login required") != null);
        }
        const attempts = try Io.Dir.cwd().readFileAlloc(io, attempts_path, gpa, .limited(100));
        defer gpa.free(attempts);
        const made = try std.fmt.parseInt(usize, std.mem.trim(u8, attempts, "\n"), 10);
        if (deadline) {
            // The deadline holds through recovery pauses (1 s, then 2 s):
            // it ends the turn as a timeout, in the second pause or, on a
            // loaded machine slow to start the fake, already in the first.
            try std.testing.expect(made == 1 or made == 2);
            try std.testing.expectEqual(made, probe.recovery_notes);
        } else {
            try std.testing.expectEqual(expected_attempts, made);
            try std.testing.expectEqual(if (probe.cancel_recovery) expected_attempts else expected_attempts - 1, probe.recovery_notes);
        }
        const blocks = try store.getBlocks(1, 1, 100);
        defer {
            for (blocks) |*b| b.deinit();
            gpa.free(blocks);
        }
        var calls: usize = 0;
        var results: usize = 0;
        for (blocks) |b| {
            if (b.blk.body == .tool_call) calls += 1;
            if (b.blk.body == .tool_result) results += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), calls);
        try std.testing.expectEqual(@as(usize, 1), results);
    }
}

test "codex subagent threads publish the model they run on" {
    const Sink = struct {
        model: [64]u8 = undefined,
        len: usize = 0,
        fn publish(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.len = 0;
            if (items.len == 0) return;
            self.len = @min(items[0].model.len, self.model.len);
            @memcpy(self.model[0..self.len], items[0].model[0..self.len]);
        }
    };
    var sink: Sink = .{};
    const guest_activity = @import("activity.zig");
    var tracker = guest_activity.Tracker.init(std.testing.allocator, Sink.publish, &sink);
    defer tracker.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"thread":{"id":"child","parentThreadId":"root","agentNickname":"Scout","model":"gpt-5.5-codex"}}
    , .{});
    defer parsed.deinit();
    try codex_turn.codexThreadStarted(&tracker, parsed.value, "root", 10);
    try std.testing.expectEqualStrings("gpt-5.5-codex", sink.model[0..sink.len]);

    // Repeats are no-ops and an empty report never clears a known model.
    try tracker.setModel("child", "");
    try tracker.setModel("unknown", "other");
    try std.testing.expectEqualStrings("gpt-5.5-codex", sink.model[0..sink.len]);
    try tracker.setModel("child", "gpt-5.5");
    try std.testing.expectEqualStrings("gpt-5.5", sink.model[0..sink.len]);
}

test "Codex token usage fills the turn totals and the context gauge" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"last":{"inputTokens":30000,"cachedInputTokens":28000,"outputTokens":500,"reasoningOutputTokens":120,"totalTokens":30500},"total":{"totalTokens":91000},"modelContextWindow":272000}
    , .{});
    defer parsed.deinit();
    var used: std.atomic.Value(u64) = .init(0);
    var limit: std.atomic.Value(u64) = .init(0);
    var tokens_in: u64 = 0;
    var tokens_out: u64 = 0;
    codex_turn.readTokenUsage(parsed.value, &used, &limit, &tokens_in, &tokens_out);
    try std.testing.expectEqual(@as(u64, 30000), tokens_in);
    try std.testing.expectEqual(@as(u64, 500), tokens_out);
    try std.testing.expectEqual(@as(u64, 30500), used.load(.acquire));
    try std.testing.expectEqual(@as(u64, 272000), limit.load(.acquire));

    // An unknown window (null) leaves the last known one.
    var unknown = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"last":{"inputTokens":1,"outputTokens":1,"totalTokens":2},"modelContextWindow":null}
    , .{});
    defer unknown.deinit();
    codex_turn.readTokenUsage(unknown.value, &used, &limit, &tokens_in, &tokens_out);
    try std.testing.expectEqual(@as(u64, 2), used.load(.acquire));
    try std.testing.expectEqual(@as(u64, 272000), limit.load(.acquire));
}

test "Codex /compact compacts the saved thread in a turn of its own, and never starts one" {
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-compact");
    defer temp.deinit();
    // The sequence Codex 0.166.0's app-server sends for thread/compact/start.
    const script =
        \\#!/bin/sh
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) echo '{"id":1,"result":{}}' ;;
        \\    *'"method":"account/read"'*) echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}' ;;
        \\    *'"method":"thread/resume"'*)
        \\      case "$line" in *'"excludeTurns":true'*) ;; *) exit 11 ;; esac
        \\      echo '{"id":3,"result":{"thread":{"id":"saved-thread"}}}' ;;
        \\    *'"method":"thread/start"'*) echo started > thread-started; echo '{"id":3,"result":{"thread":{"id":"new-thread"}}}' ;;
        \\    *'"method":"turn/start"'*) echo prompted > prompted; exit 9 ;;
        \\    *'"method":"thread/compact/start"'*)
        \\      case "$line" in *'"threadId":"saved-thread"'*) ;; *) exit 10 ;; esac
        \\      echo '{"id":4,"result":null}'
        \\      echo '{"method":"turn/started","params":{"threadId":"saved-thread","turn":{"id":"compact-turn","status":"inProgress"}}}'
        \\      echo '{"method":"item/started","params":{"threadId":"saved-thread","turnId":"compact-turn","item":{"type":"contextCompaction","id":"c1"}}}'
        \\      echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"saved-thread","turnId":"compact-turn","tokenUsage":{"last":{"totalTokens":21576,"inputTokens":0,"outputTokens":0},"modelContextWindow":258400}}}'
        \\      echo '{"method":"item/completed","params":{"threadId":"saved-thread","turnId":"compact-turn","item":{"type":"contextCompaction","id":"c1"}}}'
        \\      echo '{"method":"turn/completed","params":{"threadId":"saved-thread","turn":{"id":"compact-turn","status":"completed","error":null}}}' ;;
        \\  esac
        \\done
    ;
    const script_path = try std.fs.path.joinZ(gpa, &.{ temp.path, "fake-codex" });
    defer gpa.free(script_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script });
    _ = std.c.chmod(script_path, 0o755);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, script_path);
    try env.put("PATH", "/usr/bin:/bin");
    var cancel: std.atomic.Value(bool) = .init(false);
    var used: std.atomic.Value(u64) = .init(0);
    var limit: std.atomic.Value(u64) = .init(0);

    for ([_]bool{ true, false }) |has_thread| {
        var store = try Store.open(gpa, null);
        defer store.close();
        try store.createSession(1, 0, temp.path, "codex/default", .auto);
        if (has_thread) try store.setCodexThreadId(1, "saved-thread");
        const result = try loop.runTurn(gpa, io, &store, .{
            .session_id = 1,
            .cwd = temp.path,
            .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
            .cfg = config.defaults(),
            .tool_environ = &env,
            .cancel = &cancel,
            .context_used_out = &used,
            .context_limit_out = &limit,
            .guest_compact = "",
        }, "", &.{});
        defer gpa.free(result.text);
        try std.testing.expect(!result.interrupted);

        const blocks = try store.getBlocks(1, 1, 100);
        defer {
            for (blocks) |*b| b.deinit();
            gpa.free(blocks);
        }
        // No user message: /compact is not something to say to the agent.
        for (blocks) |b| try std.testing.expect(b.blk.body != .user_msg);
        try std.testing.expectEqual(@as(usize, 1), blocks.len);
        const note = blocks[0].blk.body.system_note.text;
        if (has_thread) {
            try std.testing.expectEqualStrings("≡ Codex compacted its context", note);
            try std.testing.expectEqual(@as(u64, 21576), used.load(.acquire));
            try std.testing.expectEqual(@as(u64, 258400), limit.load(.acquire));
        } else {
            try std.testing.expect(std.mem.startsWith(u8, note, "nothing to compact yet"));
        }
    }
    // Neither case started a thread or prompted the agent.
    for ([_][]const u8{ "thread-started", "prompted" }) |marker| {
        const path = try std.fs.path.join(gpa, &.{ temp.path, marker });
        defer gpa.free(path);
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, path, .{}));
    }
}

test "an MCP tool's image is lifted out of a Codex result and its text kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const item = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"type":"mcpToolCall","server":"marlin","tool":"show_image","status":"completed","result":{"content":[{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"},{"type":"text","text":"Shown to the user: chart.png (12.0KiB)"}]}}
    , .{});
    const images = try codex_turn.mcpResultImages(arena, item);
    try std.testing.expectEqual(@as(usize, 1), images.len);
    try std.testing.expectEqualStrings("image/png", images[0].media_type);
    try std.testing.expectEqualStrings("iVBORw0KGgo=", images[0].data_base64);
    try std.testing.expectEqualStrings("Shown to the user: chart.png (12.0KiB)", try codex_turn.mcpResultText(arena, item));

    // Other items keep their usual body.
    const shell = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"type":"commandExecution","result":{"content":[{"type":"image","data":"AAAA","mimeType":"image/png"}]}}
    , .{});
    try std.testing.expectEqual(@as(usize, 0), (try codex_turn.mcpResultImages(arena, shell)).len);
}

test "failed Codex MCP call shows the error message when result is null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message = "user rejected MCP tool call";
    const encoded = try std.json.Stringify.valueAlloc(arena, .{
        .type = "mcpToolCall",
        .result = null,
        .@"error" = .{ .message = message },
    }, .{});
    const item = try std.json.parseFromSliceLeaky(std.json.Value, arena, encoded, .{});
    try std.testing.expectEqualStrings(message, try codex_turn.codexToolBody(arena, item));
}

test "Codex replaces a missing thread but preserves the id on other resume failures" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-codex-resume");
    defer temp.deinit();
    const script =
        \\#!/usr/bin/env python3
        \\import json, sys
        \\for line in sys.stdin:
        \\    request = json.loads(line)
        \\    method = request["method"]
        \\    if method == "initialized":
        \\        continue
        \\    response = {"id": request["id"], "result": {}}
        \\    if method == "account/read":
        \\        response["result"] = {"account": {"type": "chatgpt"}}
        \\    elif method == "thread/resume":
        \\        assert request["params"]["excludeTurns"] is True
        \\        thread = request["params"]["threadId"]
        \\        message = "no rollout found for thread id missing" if thread == "missing" else "unexpected option"
        \\        response = {"id": request["id"], "error": {"code": -32600, "message": message}}
        \\    elif method == "thread/start":
        \\        response["result"] = {"thread": {"id": "replacement"}}
        \\    elif method == "turn/start":
        \\        assert request["params"]["threadId"] == "replacement"
        \\        response["result"] = {"turn": {"id": "turn"}}
        \\    print(json.dumps(response), flush=True)
        \\    if method == "turn/start":
        \\        print(json.dumps({"method":"item/completed", "params":{"item":{"id":"answer","type":"agentMessage","text":"OK","phase":"final_answer"}}}), flush=True)
        \\        print(json.dumps({"method":"turn/completed","params":{"turn":{"id":"turn","status":"completed"}}}), flush=True)
    ;
    const peer = try std.fs.path.joinZ(gpa, &.{ temp.path, "peer" });
    defer gpa.free(peer);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = peer, .data = script });
    _ = std.c.chmod(peer, 0o755);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put(codex.binary_env, peer);
    try env.put("PATH", "/usr/bin:/bin");
    var store = try Store.open(gpa, null);
    defer store.close();
    for ([_][]const u8{ "existing", "missing" }, 1..) |saved, sid| {
        try store.createSession(sid, 0, temp.path, "codex/default", .auto);
        try store.setCodexThreadId(sid, saved);
        const result = loop.runTurn(gpa, io, &store, .{
            .session_id = sid,
            .cwd = temp.path,
            .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } },
            .cfg = config.defaults(),
            .tool_environ = &env,
        }, "continue", &.{});
        defer if (result) |answer| gpa.free(answer.text) else |_| {};
        if (sid == 1) {
            try std.testing.expectError(error.DelegateFailed, result);
        } else {
            try std.testing.expectEqualStrings("OK", (try result).text);
        }
        const id = (try store.getCodexThreadId(sid)).?;
        defer gpa.free(id);
        try std.testing.expectEqualStrings(if (sid == 1) saved else "replacement", id);
    }
}

test "Codex wrapped and clipped show_image stores only the exact file the bridge read" {
    const bridge = @import("../../client/cc_approve.zig");
    const show = @import("../tools/show_image.zig");
    const loop = @import("../loop.zig");
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "ml-img");
    defer temp.deinit();
    const path = try std.fs.path.join(arena, &.{ temp.path, "chart.png" });
    const png = @embedFile("png_sample_rgba");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    const Fake = struct {
        fn decide(_: ?*anyopaque, _: []const u8, _: []const u8) bridge.Decision {
            unreachable;
        }
        fn load(_: ?*anyopaque, a: std.mem.Allocator, file: []const u8) !show.Loaded {
            return show.load(a, std.testing.io, file, "/");
        }
    };
    const request = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = 1,
        .method = "tools/call",
        .params = .{ .name = "show_image", .arguments = .{ .path = path } },
    }, .{});
    const response = bridge.handleLine(arena, request, .{ .decide = Fake.decide, .load_image = Fake.load }).?;
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{});
    const direct = reply.object.get("result").?;
    var result = (try std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{})).object.get("result").?;
    const data = result.object.get("content").?.array.items[0].object.getPtr("data").?;
    data.* = .{ .string = "iVBORw0KGgo…640000 chars truncated…CYII=" };
    // App-server emits the clipped result as a JSON string in a text block.
    // Saved events can repeat the wrapping.
    for (0..2) |_| {
        const text = try std.json.Stringify.valueAlloc(arena, result, .{});
        const wrapper = try std.json.Stringify.valueAlloc(arena, .{ .content = .{.{ .type = "text", .text = text }} }, .{});
        result = try std.json.parseFromSliceLeaky(std.json.Value, arena, wrapper, .{});
    }

    var store = try Store.open(gpa, null);
    defer store.close();
    try store.createSession(1, 0, temp.path, "codex/default", .auto);
    const opts: loop.RunOpts = .{ .session_id = 1, .cwd = temp.path, .endpoint = .{ .url = "", .bearer = null, .model = "default", .backend = .{ .guest = .codex } }, .cfg = .{} };
    var ap: loop.Appender = .{ .store = &store, .io = io, .opts = &opts, .seq = 0, .turn_id = 1 };
    for ([_][]const u8{ "other", "marlin", "marlin", "marlin" }, 0..) |server, i| {
        if (i == 2) try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = @embedFile("png_sample_palette") });
        const event = try std.json.Stringify.valueAlloc(arena, .{
            .type = "mcpToolCall",
            .server = server,
            .tool = "show_image",
            .status = "completed",
            .id = try std.fmt.allocPrint(arena, "call-{d}", .{i}),
            .arguments = .{ .path = "chart.png" },
            .result = if (i == 3) direct else result,
        }, .{});
        const item = try std.json.parseFromSliceLeaky(std.json.Value, arena, event, .{});
        try std.testing.expect(try codex_turn.appendCodexToolCompleted(gpa, arena, &ap, opts, item));
    }
    var blocks: std.ArrayList(block.Block) = .empty;
    try store.loadBlocksInto(arena, &blocks, 1, 0, 10);
    try std.testing.expectEqual(4, blocks.items.len);
    try std.testing.expectEqual(0, blocks.items[0].body.tool_result.attachments.len);
    const shown = blocks.items[1].body.tool_result;
    try std.testing.expectEqual(1, shown.attachments.len);
    try std.testing.expectEqualStrings("Shown to the user: chart.png", shown.inline_body);
    const bytes = try store.getBlob(shown.attachments[0].hash);
    defer gpa.free(bytes);
    try std.testing.expectEqualSlices(u8, png, bytes);
    const changed = blocks.items[2].body.tool_result;
    try std.testing.expectEqual(0, changed.attachments.len);
    try std.testing.expectEqual(.err, changed.status);
    try std.testing.expect(std.mem.indexOf(u8, changed.inline_body, "iVBOR") == null);
    // An intact result is authoritative even when the file has since changed.
    const intact = blocks.items[3].body.tool_result;
    try std.testing.expectEqual(1, intact.attachments.len);
    try std.testing.expectEqualStrings(shown.attachments[0].hash, intact.attachments[0].hash);
    try std.testing.expectEqualStrings(shown.inline_body, intact.inline_body);
}
