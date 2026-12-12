//! Headless protocol clients: `marlin run`, `marlin ls`, `marlin inspect`, `marlin watch`,
//! `marlin archive`, `marlin unarchive`, `marlin kill`, and `marlin shutdown`.
//! All drive the daemon over the socket — the in-process M0 path is gone; the daemon
//! autostarts on demand (attach.connect).
//!
//! run flags:
//!   --continue        reuse the most recent session
//!   --model <m>       override the model (registry string)
//!   --quiet           suppress streaming; print only the final text
//!   --ask             create the session in default approval mode (mutating
//!                     tools ask; headless then auto-grants — e2e test seam
//!                     for the park/approve/resume path)

const std = @import("std");
const cost = @import("../core/cost.zig");
const Io = std.Io;

const block = @import("../core/block.zig");
const proto = @import("../core/proto.zig");
const config = @import("../core/config.zig");
const session_handle = @import("../core/session_handle.zig");
const attach = @import("attach.zig");
const media = @import("media.zig");
const self_build = @import("self_build.zig");

const ResolvedSession = struct {
    sid: u64,
    handle: session_handle.Full,
    handle_len: usize,

    fn text(self: *const ResolvedSession) []const u8 {
        return self.handle[0..self.handle_len];
    }
};

/// `marlin search <query>` — durable cross-session transcript search.
pub fn search(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    if (args.len == 0) {
        try eprint(io, "usage: marlin search <query>\n", .{});
        return 2;
    }
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(gpa);
    for (args, 0..) |arg, i| {
        if (i > 0) try query.append(gpa, ' ');
        try query.appendSlice(gpa, arg);
    }

    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try conn.send(.{ .session_list = .{ .include_archived = true } });
    const list = try conn.recvUntil(arena, .session_list_result);
    const ids = try sessionIds(arena, list.sessions);
    try conn.send(.{ .search = .{ .query = query.items, .limit = 100 } });
    const result = try conn.recvUntil(arena, .search_result);
    for (result.hits) |hit| {
        var handle_buf: session_handle.Full = undefined;
        const handle = session_handle.display(&handle_buf, hit.sid, ids);
        const location = if (hit.title.len > 0) hit.title else hit.cwd;
        const snippet = try arena.dupe(u8, hit.snippet);
        for (snippet) |*byte| if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') {
            byte.* = ' ';
        };
        try print(io, "{s}:{d}\t{s}\t{s}\t{s}\n", .{
            handle, hit.seq, @tagName(hit.kind), location, snippet,
        });
    }
    return 0;
}

/// `marlin diagnostics --cost`: what guest agents cost, Marlin's against the
/// vendors' own terminal UIs, from the guests' own request logs.
fn costDiagnostics(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, self_exe: []const u8, days: u32, json: bool) !u8 {
    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try conn.send(.{ .cost_report = .{ .since_days = days } });
    const report = conn.recvUntil(arena, .cost_report_result) catch {
        try eprint(io, "marlin diagnostics: the daemon could not produce a cost report\n", .{});
        return 1;
    };
    if (json) {
        try print(io, "{s}\n", .{try std.json.Stringify.valueAlloc(arena, report, .{})});
        return 0;
    }
    try print(io, "{s}", .{try formatCostReport(arena, report, days)});
    return 0;
}

pub fn formatCostReport(arena: std.mem.Allocator, report: cost.Report, days: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "Guest cost, last {d} day{s} · from {d} log file{s} on the daemon host\n", .{ days, if (days == 1) "" else "s", report.files, if (report.files == 1) "" else "s" });
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    for ([_][]const u8{ "claude_code", "codex", "agy" }) |backend| {
        const claude = std.mem.eql(u8, backend, "claude_code");
        var any = false;
        for (report.groups) |g| {
            if (!std.mem.eql(u8, g.backend, backend) or g.requests < 5) continue;
            if (!any) {
                try out.print(arena, "\n{s:<36} {s:>8} {s:>8} {s:>7} {s:>17} {s:>12}\n", .{
                    if (claude) "Claude Code" else if (std.mem.eql(u8, backend, "codex")) "Codex" else "Antigravity", "requests", "context", "cached", "rewrites", if (claude) "cost/req" else "uncached/req",
                });
                any = true;
            }
            const label = try std.fmt.allocPrint(arena, "  {s} · {s}", .{ g.model, g.client });
            const rewrites = try std.fmt.allocPrint(arena, "{d} · {s}", .{ g.rewrites, cost.formatTokens(&b2, g.rewrite_tokens) });
            const per_request = if (claude) cost.groupCostUnits(g) / g.requests else g.input / g.requests;
            try out.print(arena, "{s:<36} {d:>8} {s:>8} {d:>6.1}% {s:>17} {s:>12}\n", .{
                label, g.requests, cost.formatTokens(&b1, g.context() / g.requests), g.cachedPercent(), rewrites, cost.formatTokens(&b3, per_request),
            });
        }
    }
    if (report.sessions.len > 0) {
        try out.print(arena, "\nCostliest Marlin sessions on Claude Code\n", .{});
        for (report.sessions) |s| {
            const name = try std.fmt.allocPrint(arena, "  {s} · {s}", .{ if (s.title.len > 0) s.title[0..@min(s.title.len, 28)] else "(untitled)", s.handle });
            try out.print(arena, "{s:<46} {d:>6} req · context {s:>5} · ≈ {s:>5} · rewrites {d} ({s})\n", .{
                name, s.requests, cost.formatTokens(&b1, s.context / @max(s.requests, 1)), cost.formatTokens(&b2, s.cost_units), s.rewrites, cost.formatTokens(&b3, s.rewrite_tokens),
            });
        }
    }
    try out.print(arena, "\ncontext: tokens sent per request · rewrites: requests that wrote most of a context over 100K to the cache again\ncost: approximate, in fresh-input tokens: {s}\n", .{cost.claude_weights});
    return out.items;
}

fn daemonDiagnostics(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, self_exe: []const u8, json: bool) !u8 {
    const remote = environ.get(attach.remote_env);
    const conn = if (remote != null)
        try attach.connect(gpa, io, environ, self_exe)
    else blk: {
        const local = (try attach.tryConnect(gpa, io, environ)) orelse {
            try eprint(io, "marlin: no daemon listening\n", .{});
            return 1;
        };
        errdefer local.deinit();
        try attach.handshake(local, 2_000, null);
        break :blk local;
    };
    defer conn.deinit();
    const identity = .{
        .daemon_pid = conn.daemon_pid,
        .daemon_exe = conn.daemonExe(),
        .daemon_version = conn.daemonVersion(),
        .daemon_started_at_ms = conn.daemon_started_at_ms,
        .daemon_exe_mtime_ms = conn.daemon_exe_mtime_ms,
        .client_exe = self_exe,
        .remote = remote,
    };
    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(gpa, identity, .{});
        defer gpa.free(encoded);
        try print(io, "{s}\n", .{encoded});
    } else {
        try print(io, "daemon pid: {d}\nexecutable: {s}\nversion: {s}\nstarted (epoch ms): {d}\nbuild mtime (epoch ms): {d}\nclient: {s}\n", .{
            identity.daemon_pid,           identity.daemon_exe,          identity.daemon_version,
            identity.daemon_started_at_ms, identity.daemon_exe_mtime_ms, self_exe,
        });
        if (identity.daemon_pid == 0) try print(io, "daemon predates process identity reporting; PID/start time are unknown\n", .{});
    }
    return 0;
}

/// `marlin diagnostics [handle] [--json]` — durable local timing evidence.
/// `--daemon` reports the connected process without requiring a session.
/// Without either, inspect the newest non-archived session.
pub fn diagnostics(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    var json = false;
    var daemon_only = false;
    var cost_days: ?u32 = null;
    var handle: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--daemon")) {
            daemon_only = true;
        } else if (std.mem.eql(u8, arg, "--cost")) {
            cost_days = cost_days orelse 7;
        } else if (std.mem.eql(u8, arg, "--since") and i + 1 < args.len) {
            i += 1;
            const text = args[i];
            const days = if (std.mem.endsWith(u8, text, "d")) text[0 .. text.len - 1] else text;
            cost_days = std.fmt.parseInt(u32, days, 10) catch {
                try eprint(io, "marlin diagnostics: --since takes days, like 7d or 30d\n", .{});
                return 2;
            };
        } else if (handle == null) {
            handle = arg;
        } else {
            try eprint(io, "usage: marlin diagnostics [session-handle | --daemon] [--json]\n", .{});
            return 2;
        }
    }

    if (cost_days) |days| return costDiagnostics(gpa, io, environ, self_exe, days, json);
    if (daemon_only) {
        if (handle != null) {
            try eprint(io, "usage: marlin diagnostics [session-handle | --daemon] [--json]\n", .{});
            return 2;
        }
        return daemonDiagnostics(gpa, io, environ, self_exe, json);
    }

    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sid: u64 = 0;
    if (handle) |query| {
        sid = ((try resolveSessionArg(io, conn, arena, query)) orelse return 2).sid;
    } else {
        try conn.send(.{ .session_list = .{ .include_archived = false } });
        const list = try conn.recvUntil(arena, .session_list_result);
        if (list.sessions.len == 0) {
            try eprint(io, "marlin diagnostics: no sessions\n", .{});
            return 1;
        }
        sid = list.sessions[0].sid;
    }

    try conn.send(.{ .diagnostics = .{ .sid = sid } });
    const report = conn.recvUntil(arena, .diagnostics_result) catch {
        try eprint(io, "marlin diagnostics: daemon could not produce a report\n", .{});
        return 1;
    };
    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(arena, report, .{});
        try print(io, "{s}\n", .{encoded});
        return 0;
    }

    try print(io, "session {x}\n", .{report.sid});
    try print(io, "sample  {d} turns · {d} ok · {d} failed · {d} interrupted · {d} abandoned · {d} checkpoints\n", .{
        report.sample_turns,
        report.successful_turns,
        report.failed_turns,
        report.interrupted_turns,
        report.abandoned_turns,
        report.checkpoint_turns,
    });
    try print(io, "provider  {d} requests · p50 {d:.2}s · p95 {d:.2}s · TTFT p50 {d:.2}s · p95 {d:.2}s\n", .{
        report.provider_requests,
        seconds(report.provider_p50_ms),
        seconds(report.provider_p95_ms),
        seconds(report.ttft_p50_ms),
        seconds(report.ttft_p95_ms),
    });
    try print(io, "local  measured prep p50 {d:.2}s · p95 {d:.2}s\n", .{
        seconds(report.local_prep_p50_ms),
        seconds(report.local_prep_p95_ms),
    });
    try print(io, "legacy pre-provider  p50 {d:.2}s · p95 {d:.2}s · max {d:.2}s · {d} ≥1s\n", .{
        seconds(report.pre_provider_p50_ms),
        seconds(report.pre_provider_p95_ms),
        seconds(report.pre_provider_max_ms),
        report.pre_provider_slow_turns,
    });
    try print(io, "tools  {d} calls\n", .{report.tool_calls});
    if (report.last_turn_id != 0) {
        try print(io, "last  {s} · {d:.2}s · trace {s}\n", .{
            report.last_outcome,
            seconds(report.last_duration_ms),
            report.last_trace_id,
        });
        if (report.last_error.len > 0) try print(io, "error  {s}\n", .{report.last_error});
        for (report.last_rounds) |round| {
            try print(io, "  provider #{d}  {s} · {d:.2}s · TTFT {d:.2}s · {d} bytes · {d} in/{d} out", .{
                round.round + 1,
                round.status,
                seconds(round.duration_ms),
                seconds(round.ttft_ms),
                round.bytes,
                round.tokens_in,
                round.tokens_out,
            });
            if (round.round == 0) try print(io, " · pre-provider {d:.2}s", .{seconds(round.pre_provider_ms)});
            const local_ms = round.context_load_ms +| round.setup_ms +| round.assemble_ms +| round.body_ms;
            if (local_ms > 0) try print(io, " · local {d:.2}s [setup {d:.2}s, db {d:.2}s ({d}ms wait, {d} rows/{d} bytes/{d} steps), assemble {d:.2}s, body {d:.2}s]", .{
                seconds(local_ms),
                seconds(round.setup_ms),
                seconds(round.context_load_ms),
                round.store_wait_ms,
                round.context_rows,
                round.context_bytes,
                round.context_vm_steps,
                seconds(round.assemble_ms),
                seconds(round.body_ms),
            });
            if (round.provider.len > 0) try print(io, " · {s}", .{round.provider});
            if (round.generation_id.len > 0) try print(io, " · {s}", .{round.generation_id});
            try print(io, "\n", .{});
        }
        for (report.last_tools) |tool| try print(io, "  tool {s}  {s} · {d:.2}s\n", .{
            tool.name,
            tool.status,
            seconds(tool.duration_ms),
        });
    } else {
        try print(io, "last  no telemetry yet (run a new turn after this build)\n", .{});
    }
    try print(io, "OTLP  {s}", .{if (report.otlp_enabled) "enabled" else "disabled"});
    if (report.otlp_enabled) try print(io, " · {d} pending", .{report.otlp_pending});
    if (report.otlp_last_error.len > 0) try print(io, " · last error: {s}", .{report.otlp_last_error});
    try print(io, "\n", .{});
    return 0;
}

fn seconds(ms: u64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000.0;
}

pub fn plugin(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const parser = @import("../core/plugin_command.zig");
    const words = try gpa.alloc([]const u8, args.len);
    defer gpa.free(words);
    for (args, words) |arg, *word| word.* = arg;
    const command = parser.parse(words) orelse {
        try eprint(io, "usage: marlin {s}\n", .{parser.usage[1..]});
        return 2;
    };
    const conn = try attach.connect(gpa, io, environ, self_exe);
    defer conn.deinit();
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    try conn.send(.{ .plugin = .{ .command = command, .cwd = cwd } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const result = try conn.recvUntil(arena_state.allocator(), .plugin_result);
    if (result.ok) try print(io, "{s}\n", .{result.message}) else try eprint(io, "{s}\n", .{result.message});
    return if (result.ok) 0 else 1;
}

const token_usage = "usage: marlin mcp token [list] | new <name> [read|act|read,act] | revoke <id or name>\n";

/// Tokens for Marlin's own MCP server (mobile/mcp_tokens.zig): a new one
/// is printed once, on stdout alone, so it can be piped into a secret store.
fn mcpToken(gpa: std.mem.Allocator, io: Io, conn: *attach.Conn, args: []const [:0]const u8) !u8 {
    if (args.len == 0 or (args.len == 1 and std.mem.eql(u8, args[0], "list"))) {
        try conn.send(.{ .mcp_token_list = .{} });
    } else if ((args.len == 2 or args.len == 3) and std.mem.eql(u8, args[0], "new")) {
        try conn.send(.{ .mcp_token_create = .{ .name = args[1], .scopes = if (args.len == 3) args[2] else "read" } });
    } else if (args.len == 2 and std.mem.eql(u8, args[0], "revoke")) {
        try conn.send(.{ .mcp_token_revoke = .{ .which = args[1] } });
    } else {
        try eprint(io, token_usage, .{});
        return 2;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    while (true) {
        switch (conn.recv(arena_state.allocator()) catch return 1) {
            .err => |e| {
                try eprint(io, "marlin: {s}\n", .{e.msg});
                return 1;
            },
            .mcp_token_created => |t| {
                try eprint(io, "token {d} \"{s}\" ({s}); shown once, keep it secret:\n", .{ t.id, t.name, t.scopes });
                try print(io, "{s}\n", .{t.token});
                return 0;
            },
            .mcp_token_list_result => |r| {
                if (r.tokens.len == 0) try print(io, "no MCP tokens\n", .{});
                for (r.tokens) |t| try print(io, "{d}\t{s}\t{s}\n", .{ t.id, t.name, t.scopes });
                return 0;
            },
            else => {},
        }
    }
}

pub fn mcp(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    if (args.len > 0 and std.mem.eql(u8, args[0], "token")) return mcpToken(gpa, io, conn, args[1..]);
    var command_args: ?[][]const u8 = null;
    defer if (command_args) |owned| gpa.free(owned);
    if (args.len == 0 or (args.len == 1 and std.mem.eql(u8, args[0], "list"))) {
        try conn.send(.{ .mcp_list = .{} });
    } else if (args.len == 2 and std.mem.eql(u8, args[0], "restart")) {
        try conn.send(.{ .mcp_restart = .{ .name = args[1] } });
    } else if (args.len == 3 and std.mem.eql(u8, args[0], "add") and config.isMcpUrlArgument(args[2])) {
        const owned = try gpa.alloc([]const u8, 1);
        command_args = owned;
        owned[0] = args[2];
        try conn.send(.{ .mcp_add = .{ .name = args[1], .cmd = owned } });
    } else if (args.len >= 4 and std.mem.eql(u8, args[0], "add") and std.mem.eql(u8, args[2], "--")) {
        const owned = try gpa.alloc([]const u8, args.len - 3);
        command_args = owned;
        for (args[3..], owned) |arg, *dest| dest.* = arg;
        try conn.send(.{ .mcp_add = .{ .name = args[1], .cmd = owned } });
    } else if (args.len == 2 and std.mem.eql(u8, args[0], "remove")) {
        try conn.send(.{ .mcp_remove = .{ .name = args[1] } });
    } else if (args.len == 1 and std.mem.eql(u8, args[0], "reload")) {
        try conn.send(.{ .mcp_reload = .{} });
    } else if ((args.len == 2 or args.len == 3) and std.mem.eql(u8, args[0], "login")) {
        try conn.send(.{ .mcp_login = .{ .name = args[1], .callback = if (args.len == 3) args[2] else null } });
        return mcpNotes(io, conn);
    } else if (args.len == 2 and std.mem.eql(u8, args[0], "logout")) {
        try conn.send(.{ .mcp_logout = .{ .name = args[1] } });
        return mcpNotes(io, conn);
    } else {
        try eprint(io, "usage: marlin mcp [list|add <name> -- <command> [args...]|add <name> <https-url>|remove <name>|restart <name>|reload|login <name> [callback-url]|logout <name>|token ...]\n", .{});
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const result = conn.recvUntil(arena_state.allocator(), .mcp_list_result) catch return 1;
    if (result.servers.len == 0) {
        try print(io, "no MCP servers configured\n", .{});
        return 0;
    }
    var healthy = true;
    for (result.servers) |server| {
        if (server.ready) {
            try print(io, "{s}\tready\t{d} tools\n", .{ server.name, server.tool_count });
        } else {
            healthy = false;
            try print(io, "{s}\tunavailable\t{s}\n", .{ server.name, server.error_message orelse "unknown error" });
        }
    }
    return if (healthy) 0 else 1;
}

/// Print login progress until the daemon says the exchange is over.
fn mcpNotes(io: Io, conn: *attach.Conn) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(conn.gpa);
    defer arena_state.deinit();
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const note = conn.recvUntil(arena_state.allocator(), .mcp_note) catch return 1;
        if (note.ok) try print(io, "{s}\n", .{note.message}) else try eprint(io, "{s}\n", .{note.message});
        if (note.done) return if (note.ok) 0 else 1;
    }
}

fn sessionIds(arena: std.mem.Allocator, sessions: []const proto.SessionInfo) ![]u64 {
    const ids = try arena.alloc(u64, sessions.len);
    for (sessions, 0..) |session, i| ids[i] = session.sid;
    return ids;
}

fn resolvedSession(sid: u64, known: []const u64) ResolvedSession {
    var handle_buf: session_handle.Full = undefined;
    const handle = session_handle.display(&handle_buf, sid, known);
    return .{ .sid = sid, .handle = handle_buf, .handle_len = handle.len };
}

/// Resolve every command-line session reference against the complete durable
/// catalog, including archived sessions. Null means a diagnostic was printed.
fn resolveSessionArg(
    io: Io,
    conn: *attach.Conn,
    arena: std.mem.Allocator,
    query: []const u8,
) !?ResolvedSession {
    try conn.send(.{ .session_list = .{ .include_archived = true, .lookup = query } });
    const list = try conn.recvUntil(arena, .session_list_result);
    const ids = list.known_ids orelse try sessionIds(arena, list.sessions);
    const sid = session_handle.resolve(query, ids) catch |err| {
        switch (err) {
            error.PrefixTooShort => try eprint(io, "marlin: session handle '{s}' is too short (use at least {d} characters)\n", .{ query, session_handle.min_prefix_len }),
            error.InvalidHandle => try eprint(io, "marlin: invalid session handle '{s}'\n", .{query}),
            error.NotFound => try eprint(io, "marlin: no session matches '{s}'\n", .{query}),
            error.Ambiguous => {
                try eprint(io, "marlin: session handle '{s}' is ambiguous; use more characters:\n", .{query});
                for (list.sessions) |session| {
                    if (!session_handle.matchesPrefix(query, session.sid)) continue;
                    var handle_buf: session_handle.Full = undefined;
                    const handle = session_handle.display(&handle_buf, session.sid, ids);
                    const title = if (session.title.len > 0) session.title else "(untitled)";
                    try eprint(io, "  {s}  {s}  {s}\n", .{ handle, title, session.cwd });
                }
            },
        }
        return null;
    };
    return resolvedSession(sid, ids);
}

pub const Flags = struct {
    continue_last: bool = false,
    model: ?[]const u8 = null,
    quiet: bool = false,
    ask: bool = false,
    image: ?[]const u8 = null,
    task: ?[]const u8 = null,
};

pub fn parseFlags(args: []const [:0]const u8) !Flags {
    var f = Flags{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--continue")) {
            f.continue_last = true;
        } else if (std.mem.eql(u8, a, "--quiet")) {
            f.quiet = true;
        } else if (std.mem.eql(u8, a, "--ask")) {
            f.ask = true;
        } else if (std.mem.eql(u8, a, "--model")) {
            i += 1;
            if (i >= args.len) return error.MissingModelArg;
            f.model = args[i];
        } else if (std.mem.eql(u8, a, "--image")) {
            i += 1;
            if (i >= args.len) return error.MissingImageArg;
            f.image = args[i];
        } else if (f.task == null) {
            f.task = a;
        } else {
            return error.UnexpectedArg;
        }
    }
    return f;
}

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const flags = parseFlags(args) catch {
        try eprint(io, "usage: marlin run [--continue] [--model <m>] [--image <path>] [--quiet] \"task\"\n", .{});
        return 2;
    };
    const task = flags.task orelse {
        try eprint(io, "marlin run: missing task text\n", .{});
        return 2;
    };

    var pending_image: ?media.Pending = null;
    defer if (pending_image) |*image| image.deinit(gpa);
    if (flags.image) |path| {
        var local_cwd_buf: [4096]u8 = undefined;
        const local_cwd_len = try std.process.currentPath(io, &local_cwd_buf);
        pending_image = media.fromPath(gpa, io, local_cwd_buf[0..local_cwd_len], path) catch |err| {
            try eprint(io, "marlin: cannot attach image '{s}': {t}\n", .{ path, err });
            return 2;
        };
    }

    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var model_str: []const u8 = flags.model orelse "";
    var effort: proto.ReasoningEffort = .auto;

    // Headless mode never prompts. Ask the daemon host for its durable
    // default (important over SSH), and fail before creating a doomed session
    // when a fresh installation has not completed interactive setup.
    var remote_home: ?[]const u8 = null;
    if (!flags.continue_last) {
        try conn.send(.{ .setup_status = .{ .probe_guests = false } });
        const setup = try conn.recvUntil(arena, .setup_status_result);
        if (conn.transport == .child) {
            if (!std.fs.path.isAbsolute(setup.home)) {
                try eprint(io, "marlin run: remote home unavailable, update the remote daemon\n", .{});
                return 1;
            }
            remote_home = setup.home;
        }
        const resolved = @import("setup.zig").SetupReadiness.fromWire(setup).resolveInitialModel(setup.default_model);
        if (flags.model == null and !resolved.ready) {
            try eprint(io, "marlin run: no guest agent or API key is configured; install a guest CLI, run /setup in Marlin, or pass --model\n", .{});
            return 2;
        }
        if (flags.model == null) model_str = resolved.model;
        effort = setup.default_effort;
    }

    // Resolve the session id.
    var sid: u64 = 0;
    if (flags.continue_last) {
        try conn.send(.{ .session_list = .{} });
        const list = try conn.recvUntil(arena, .session_list_result);
        if (list.sessions.len == 0) {
            try eprint(io, "marlin: no session to continue\n", .{});
            return 1;
        }
        sid = list.sessions[0].sid; // newest first
    } else {
        var cwd_buf: [4096]u8 = undefined;
        const cwd = remote_home orelse cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
        // Headless one-shots auto-approve: there is no one to ask.
        const approvals: []const u8 = if (flags.ask) "default" else "auto";
        try conn.send(.{ .session_create = .{
            .cwd = cwd,
            .model = model_str,
            .effort = effort,
            .approvals = approvals,
        } });
        const created = try conn.recvUntil(arena, .session_created);
        sid = created.sid;
    }

    // Subscribe live-only (we don't need history replayed) and start the turn.
    try conn.send(.{ .sub = .{ .sid = sid, .from_seq = 0 } });
    var uploads: [1]proto.AttachmentUpload = undefined;
    const upload_slice: []const proto.AttachmentUpload = if (pending_image) |image| blk: {
        uploads[0] = .{ .name = image.name, .mime = image.mime, .data_base64 = image.data_base64 };
        break :blk uploads[0..1];
    } else &.{};
    try conn.send(.{ .input = .{ .sid = sid, .text = task, .attachments = upload_slice } });

    // Stream until the session goes idle/err again.
    var final_text: ?[]u8 = null;
    defer if (final_text) |t| gpa.free(t);
    var tokens_in: u64 = 0;
    var tokens_out: u64 = 0;
    var saw_running = false;
    var failed = false;
    var failure_text: ?[]u8 = null;
    defer if (failure_text) |text| gpa.free(text);

    while (true) {
        var msg_arena = std.heap.ArenaAllocator.init(gpa);
        defer msg_arena.deinit();
        const msg = conn.recv(msg_arena.allocator()) catch break;
        switch (msg) {
            .delta => |d| {
                if (d.sid == sid and !flags.quiet) try print(io, "{s}", .{d.text});
            },
            .blk => |b| {
                if (b.sid != sid) continue;
                switch (b.b.body) {
                    .assistant_msg => |am| {
                        if (final_text) |t| gpa.free(t);
                        final_text = try gpa.dupe(u8, am.text);
                    },
                    .tool_call => |tc| {
                        if (!flags.quiet) try print(io, "\n[tool: {s}]\n", .{tc.name});
                    },
                    .system_note => |sn| {
                        if (!flags.quiet) try print(io, "\n[{s}]\n", .{sn.text});
                    },
                    else => {},
                }
            },
            .status => |s| {
                if (s.sid != sid) continue;
                switch (s.state) {
                    .running => saw_running = true,
                    .idle => if (saw_running) break,
                    .err => {
                        failed = true;
                        if (s.err_text) |text| {
                            if (failure_text) |old| gpa.free(old);
                            failure_text = try gpa.dupe(u8, text);
                        }
                        if (saw_running) break;
                        saw_running = true; // err before running=already done
                    },
                    else => {},
                }
                if (s.state == .err) break;
            },
            .session_meta => |m| {
                if (m.sid == sid) {
                    tokens_in = m.tokens_in;
                    tokens_out = m.tokens_out;
                }
            },
            .approval_request => |ar| {
                // A --continue'd interactive session may still be in "ask"
                // mode; headless grants everything (same as approvals=auto).
                if (ar.sid == sid) {
                    try conn.send(.{ .approve = .{ .sid = sid, .approval_id = ar.approval_id, .decision = .granted } });
                }
            },
            .err => |e| {
                try eprint(io, "marlin: daemon error {s}: {s}\n", .{ e.code, e.msg });
                return 1;
            },
            else => {},
        }
    }

    if (failed) {
        if (failure_text) |text|
            try eprint(io, "\nmarlin: {s}\n", .{text})
        else
            try eprint(io, "\nmarlin: turn failed (see session log)\n", .{});
        return 1;
    }
    if (flags.quiet) {
        try print(io, "{s}\n", .{final_text orelse ""});
    } else {
        var resolved = resolvedSession(sid, &.{});
        // Collision extension needs the complete catalog. Failure to refresh
        // this cosmetic suffix must not turn a completed agent run into an
        // error, so retain the ordinary eight-character fallback.
        if (conn.send(.{ .session_list = .{ .include_archived = true } })) |_| {
            if (conn.recvUntil(arena, .session_list_result)) |list| {
                if (sessionIds(arena, list.sessions)) |ids| resolved = resolvedSession(sid, ids) else |_| {}
            } else |_| {}
        } else |_| {}
        try print(io, "\n\n[{d} in / {d} out tokens, session {s}]\n", .{ tokens_in, tokens_out, resolved.text() });
    }
    return 0;
}

pub const WatchOptions = struct {
    handle: ?[]const u8 = null,
    json: bool = false,
    until_idle: bool = false,
};

pub fn parseWatchOptions(args: []const [:0]const u8) !WatchOptions {
    var options = WatchOptions{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (std.mem.eql(u8, arg, "--until-idle")) {
            options.until_idle = true;
        } else if (std.mem.startsWith(u8, arg, "--") or options.handle != null) {
            return error.InvalidArgument;
        } else {
            options.handle = arg;
        }
    }
    if (options.handle == null) return error.MissingHandle;
    return options;
}

/// A read-only projection of one live subscription. Every JSON event is one
/// complete line; finalized blocks avoid duplicate token/final-message output.
pub const WatchStream = struct {
    sid: u64,
    handle: []const u8,
    options: WatchOptions,
    writer: *Io.Writer,

    fn json(self: *WatchStream, value: anytype) !void {
        try std.json.Stringify.value(value, .{}, self.writer);
        try self.writer.writeByte('\n');
    }

    pub fn fail(self: *WatchStream, code: []const u8, message: []const u8) !u8 {
        if (self.options.json) {
            try self.json(.{ .event = "error", .session = self.handle, .code = code, .message = message });
        } else {
            try self.writer.print("error: {s}: {s}\n", .{ code, message });
        }
        try self.writer.flush();
        return 1;
    }

    /// Null continues watching. Terminal session states only end the stream
    /// when requested; an approval or a parked question never counts as done.
    pub fn accept(self: *WatchStream, msg: proto.DaemonMsg) !?u8 {
        switch (msg) {
            .status => |status| {
                if (status.sid != self.sid) return null;
                if (self.options.json) {
                    try self.json(.{
                        .event = "status",
                        .session = self.handle,
                        .state = status.state,
                        .phase = status.phase,
                        .pause = status.pause,
                        .err_text = status.err_text,
                    });
                } else {
                    try self.writer.print("{s}", .{@tagName(status.state)});
                    if (status.phase) |phase| try self.writer.print(" ({s})", .{@tagName(phase)});
                    if (status.pause != .none) try self.writer.print(" · {s}", .{@tagName(status.pause)});
                    if (status.err_text) |text| try self.writer.print(": {s}", .{text});
                    try self.writer.writeByte('\n');
                }
                try self.writer.flush();
                if (self.options.until_idle) switch (status.state) {
                    .idle, .done => return 0,
                    .err => return 1,
                    else => {},
                };
            },
            .blk => |entry| {
                if (entry.sid != self.sid) return null;
                if (self.options.json) {
                    try self.json(.{
                        .event = "block",
                        .session = self.handle,
                        .seq = entry.b.seq,
                        .ts = entry.b.ts,
                        .body = entry.b.body,
                    });
                } else switch (entry.b.body) {
                    .assistant_msg => |message| try self.writer.print("{s}\n", .{message.text}),
                    .user_msg => |message| if (!message.synthetic) {
                        try self.writer.print("> {s}\n", .{message.display_text orelse message.text});
                    },
                    .steer => |message| try self.writer.print("> {s}\n", .{message.display_text orelse message.text}),
                    .reasoning => |reasoning| if (reasoning.commentary) {
                        try self.writer.print("{s}\n", .{reasoning.text});
                    },
                    .tool_call => |call| try self.writer.print("[tool: {s}]\n", .{call.name}),
                    .tool_result => |result| try self.writer.print("[tool: {s}]\n", .{@tagName(result.status)}),
                    .system_note => |note| try self.writer.print("[{s}]\n", .{note.text}),
                    else => try self.writer.print("[{s}]\n", .{@tagName(entry.b.kind())}),
                }
                try self.writer.flush();
            },
            .err => |err| return try self.fail(err.code, err.msg),
            .daemon_stopping => return try self.fail("daemon_stopping", "daemon is stopping; reconnect to watch again"),
            else => {},
        }
        return null;
    }
};

/// Subscribe once and block on actual events. This client neither sends input
/// nor answers approvals, and a disconnected stream cannot imply completion.
pub fn streamWatch(gpa: std.mem.Allocator, conn: *attach.Conn, stream: *WatchStream) !u8 {
    try conn.send(.{ .sub = .{ .sid = stream.sid, .from_seq = 0 } });
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const msg = conn.recv(arena.allocator()) catch |err| {
            return stream.fail(@errorName(err), "daemon connection lost before the watch ended");
        };
        if (try stream.accept(msg)) |code| return code;
    }
}

pub fn watch(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const options = parseWatchOptions(args) catch {
        try eprint(io, "usage: marlin watch <session-handle> [--json] [--until-idle]\n", .{});
        return 2;
    };
    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var resolved = (try resolveSessionArg(io, conn, arena.allocator(), options.handle.?)) orelse return 2;
    var buffer: [8192]u8 = undefined;
    var output: Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
    var stream = WatchStream{ .sid = resolved.sid, .handle = resolved.text(), .options = options, .writer = &output.interface };
    return streamWatch(gpa, conn, &stream);
}

const InspectOptions = struct {
    handle: ?[]const u8 = null,
    json: bool = false,
    limit: u32 = 20,
    around_seq: u64 = 0,
    kind: ?block.BlockKind = null,
    latest_turn: bool = false,
    plan_only: bool = false,
};

pub fn parseInspectOptions(args: []const [:0]const u8) !InspectOptions {
    var options = InspectOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (std.mem.eql(u8, arg, "--blocks")) {
            options.plan_only = false;
        } else if (std.mem.eql(u8, arg, "--plan")) {
            options.plan_only = true;
        } else if (std.mem.eql(u8, arg, "--limit")) {
            i += 1;
            if (i >= args.len) return error.MissingLimit;
            options.limit = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidLimit;
            if (options.limit == 0 or options.limit > 512) return error.InvalidLimit;
        } else if (std.mem.eql(u8, arg, "--around")) {
            i += 1;
            if (i >= args.len) return error.MissingSequence;
            options.around_seq = std.fmt.parseInt(u64, args[i], 10) catch return error.InvalidSequence;
            if (options.around_seq == 0) return error.InvalidSequence;
        } else if (std.mem.eql(u8, arg, "--kind")) {
            i += 1;
            if (i >= args.len) return error.MissingKind;
            options.kind = std.meta.stringToEnum(block.BlockKind, args[i]) orelse return error.InvalidKind;
        } else if (std.mem.eql(u8, arg, "--turn")) {
            i += 1;
            if (i >= args.len) return error.MissingTurn;
            if (!std.mem.eql(u8, args[i], "latest")) return error.InvalidTurn;
            options.latest_turn = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownOption;
        } else if (options.handle == null) {
            options.handle = arg;
        } else {
            return error.UnexpectedArg;
        }
    }
    if (options.handle == null) return error.MissingHandle;
    if (options.plan_only and (options.kind != null or options.latest_turn or options.around_seq != 0)) return error.ConflictingOptions;
    return options;
}

const InspectResult = struct {
    handle: []const u8,
    session: proto.SessionInfo,
    status: proto.SessionState,
    phase: ?proto.TurnPhase,
    error_text: ?[]const u8,
    oldest_seq: u64,
    newest_seq: u64,
    has_older: bool,
    has_newer: bool,
    blocks: []const block.Block,
    plan_items: []const block.PlanItem,
    plan_pinned: bool,
    diagnostics: proto.Diagnostics,
};

/// `marlin inspect <handle>` — bounded, structured session investigation.
pub fn inspect(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const options = parseInspectOptions(args) catch {
        try eprint(io, "usage: marlin inspect <session-handle> [--json] [--blocks] [--kind <kind>] [--limit N] [--around SEQ] [--plan] [--turn latest]\n", .{});
        return 2;
    };
    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{err});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try conn.send(.{ .session_list = .{ .include_archived = true } });
    const list = try conn.recvUntil(arena, .session_list_result);
    const ids = try sessionIds(arena, list.sessions);
    const sid = session_handle.resolve(options.handle.?, ids) catch |err| {
        switch (err) {
            error.PrefixTooShort => try eprint(io, "marlin: session handle '{s}' is too short (use at least {d} characters)\n", .{ options.handle.?, session_handle.min_prefix_len }),
            error.Ambiguous => try eprint(io, "marlin: session handle '{s}' is ambiguous\n", .{options.handle.?}),
            error.NotFound => try eprint(io, "marlin: no session matches '{s}'\n", .{options.handle.?}),
            error.InvalidHandle => try eprint(io, "marlin: invalid session handle '{s}'\n", .{options.handle.?}),
        }
        return 2;
    };
    const session = for (list.sessions) |candidate| {
        if (candidate.sid == sid) break candidate;
    } else unreachable;
    var handle_buf: session_handle.Full = undefined;
    const handle = session_handle.display(&handle_buf, sid, ids);

    var blocks: std.ArrayList(block.Block) = .empty;
    try conn.send(.{ .sub = .{
        .sid = sid,
        .tail_limit = if (options.plan_only) 1 else options.limit,
        .around_seq = if (options.plan_only) 0 else options.around_seq,
        .replay_done = true,
    } });
    var replay: ?@FieldType(proto.DaemonMsg, "replay_done") = null;
    while (replay == null) {
        const msg = try conn.recv(arena);
        switch (msg) {
            .blk => |item| {
                if (item.sid == sid) try blocks.append(arena, item.b);
            },
            .replay_done => |done| {
                if (done.sid == sid) replay = done;
            },
            .err => |err| {
                try eprint(io, "marlin inspect: {s}: {s}\n", .{ err.code, err.msg });
                return 1;
            },
            else => {},
        }
    }
    const replay_done = replay orelse return error.MissingReplayMarker;

    // A centered replay may deliberately stop before the live edge and omit
    // status. A live-only subscription always yields current state without
    // forcing inspect to page through the intervening transcript.
    try conn.send(.{ .sub = .{ .sid = sid, .from_seq = 0 } });
    var state = session.state;
    var phase: ?proto.TurnPhase = null;
    var error_text: ?[]const u8 = null;
    while (true) {
        const msg = try conn.recv(arena);
        switch (msg) {
            .status => |status| {
                if (status.sid != sid) continue;
                state = status.state;
                phase = status.phase;
                error_text = status.err_text;
                break;
            },
            .err => |err| {
                try eprint(io, "marlin inspect: {s}: {s}\n", .{ err.code, err.msg });
                return 1;
            },
            else => {},
        }
    }
    try conn.send(.{ .unsub = .{ .sid = sid } });
    try conn.send(.{ .diagnostics = .{ .sid = sid } });
    const report = conn.recvUntil(arena, .diagnostics_result) catch {
        try eprint(io, "marlin inspect: daemon could not produce diagnostics\n", .{});
        return 1;
    };

    var selected: std.ArrayList(block.Block) = .empty;
    var selected_turn: ?u64 = null;
    if (options.latest_turn) {
        for (blocks.items) |item| selected_turn = @max(selected_turn orelse 0, item.turn_id);
    }
    if (!options.plan_only) for (blocks.items) |item| {
        if (options.kind) |kind| if (item.kind() != kind) continue;
        if (selected_turn) |turn_id| if (item.turn_id != turn_id) continue;
        try selected.append(arena, item);
    };

    const result = InspectResult{
        .handle = handle,
        .session = session,
        .status = state,
        .phase = phase,
        .error_text = error_text,
        .oldest_seq = replay_done.oldest_seq,
        .newest_seq = replay_done.newest_seq,
        .has_older = replay_done.has_older,
        .has_newer = replay_done.has_newer,
        .blocks = selected.items,
        .plan_items = replay_done.plan_items,
        .plan_pinned = replay_done.plan_pinned,
        .diagnostics = report,
    };
    if (options.json) {
        const encoded = try std.json.Stringify.valueAlloc(arena, result, .{});
        try print(io, "{s}\n", .{encoded});
        return 0;
    }
    try printInspect(io, result, options.plan_only);
    return 0;
}

fn printInspect(io: Io, result: InspectResult, plan_only: bool) !void {
    if (!plan_only) {
        const title = if (result.session.title.len > 0) result.session.title else "(untitled)";
        try print(io, "session {s}  {s}\n", .{ result.handle, title });
        try print(io, "state   {s}", .{@tagName(result.status)});
        if (result.phase) |phase| try print(io, " ({s})", .{@tagName(phase)});
        try print(io, "\nmodel   {s} · effort {s}\n", .{ result.session.model, @tagName(result.session.effort) });
        try print(io, "cwd     {s}\n", .{result.session.cwd});
        try print(io, "kind    {s} · created {d} · archived {s} · plan mode {s}\n", .{
            @tagName(result.session.kind),
            result.session.created_at,
            if (result.session.archived) "yes" else "no",
            if (result.session.plan_mode) "on" else "off",
        });
        if (result.session.parent_sid) |parent| try print(io, "parent  {x}", .{parent});
        if (result.session.parent_block_id) |block_id| try print(io, " · block {d}", .{block_id});
        if (result.session.parent_sid != null) try print(io, "\n", .{});
        if (result.error_text) |text| try print(io, "error   {s}\n", .{text});
        try print(io, "range   {d}..{d} · older {s} · newer {s}\n", .{
            result.oldest_seq,
            result.newest_seq,
            if (result.has_older) "yes" else "no",
            if (result.has_newer) "yes" else "no",
        });
        try print(io, "last    {s} · {d:.2}s · {d} sampled turns · {d} provider requests · {d} tool calls\n", .{
            result.diagnostics.last_outcome,
            seconds(result.diagnostics.last_duration_ms),
            result.diagnostics.sample_turns,
            result.diagnostics.provider_requests,
            result.diagnostics.tool_calls,
        });
        if (result.diagnostics.last_error.len > 0) try print(io, "failure {s}\n", .{result.diagnostics.last_error});
    }

    try print(io, "plan    {s}\n", .{if (result.plan_pinned) "active" else "complete or absent"});
    if (result.plan_items.len == 0) {
        try print(io, "  (none)\n", .{});
    } else for (result.plan_items) |item| {
        try print(io, "  [{s}] {s}", .{ @tagName(item.status), item.step });
        if (item.duration_ms > 0) try print(io, " ({d:.2}s)", .{seconds(item.duration_ms)});
        try print(io, "\n", .{});
    }
    if (plan_only) return;

    try print(io, "blocks  {d}\n", .{result.blocks.len});
    for (result.blocks) |item| {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const body = try std.json.Stringify.valueAlloc(arena_state.allocator(), item.body, .{});
        try print(io, "  #{d} turn {d} {s} @{d}  {s}\n", .{ item.seq, item.turn_id, @tagName(item.kind()), item.ts, body });
    }
}

pub fn ls(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const include_archived = if (args.len == 0)
        false
    else if (args.len == 1 and std.mem.eql(u8, args[0], "--all"))
        true
    else {
        try eprint(io, "usage: marlin ls [--all]\n", .{});
        return 2;
    };
    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Always load archived ids so every displayed handle is globally unique;
    // ordinary `ls` merely filters those rows from its output.
    try conn.send(.{ .session_list = .{ .include_archived = true, .brief = true } });
    const list = try conn.recvUntil(arena, .session_list_result);
    const rows = list.brief orelse legacy: {
        const entries = try arena.alloc(proto.BriefSession, list.sessions.len);
        for (entries, list.sessions) |*entry, s| entry.* = .{
            .sid = s.sid,
            .title = s.title,
            .model = s.model,
            .archived = s.archived,
            .child = s.parent_sid != null,
            .running = s.running,
        };
        break :legacy entries;
    };
    const ids = try arena.alloc(u64, rows.len);
    for (rows, ids) |s, *id| id.* = s.sid;
    var visible: usize = 0;
    for (rows) |session| if (include_archived or !session.archived) {
        visible += 1;
    };
    if (visible == 0) {
        try print(io, "no sessions\n", .{});
        return 0;
    }
    const handles = try session_handle.displayAll(arena, ids);
    var buf: [8192]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    for (rows, handles) |s, handle| {
        if (!include_archived and s.archived) continue;
        const marker: []const u8 = if (s.running) "●" else " ";
        const hierarchy: []const u8 = if (s.child) "  ↳" else "";
        const title = if (s.title.len > 0) s.title else "(untitled)";
        const archived = if (s.archived) "  archived" else "";
        try stdout.interface.print("{s}{s} {s}  {s}  [{s}]{s}\n", .{ marker, hierarchy, handle, title, s.model, archived });
    }
    try stdout.interface.flush();
    return 0;
}

pub fn setArchived(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
    archived: bool,
) !u8 {
    if (args.len != 1) {
        try eprint(io, "usage: marlin {s} <session-handle>\n", .{if (archived) "archive" else "unarchive"});
        return 2;
    }
    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const resolved = (try resolveSessionArg(io, conn, arena_state.allocator(), args[0])) orelse return 2;
    const sid = resolved.sid;
    try conn.send(.{ .session_archive = .{ .sid = sid, .archived = archived } });
    _ = try conn.recvUntil(arena_state.allocator(), .ok);
    try print(io, "{s} session {s}\n", .{ if (archived) "archived" else "restored", resolved.text() });
    return 0;
}

pub fn kill(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    if (args.len < 1) {
        try eprint(io, "usage: marlin kill <session-handle>\n", .{});
        return 2;
    }
    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const resolved = (try resolveSessionArg(io, conn, arena_state.allocator(), args[0])) orelse return 2;
    const sid = resolved.sid;
    try conn.send(.{ .session_kill = .{ .sid = sid } });
    _ = try conn.recvUntil(arena_state.allocator(), .ok);
    return 0;
}

pub fn shutdown(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !u8 {
    const conn = (attach.tryConnect(gpa, io, environ) catch null) orelse {
        try print(io, "marlin: daemon not running\n", .{});
        return 0;
    };
    defer conn.deinit();
    try attach.handshake(conn, 2_000, null);
    attach.requestStop(conn, .{ .shutdown = .{} }, 30_000) catch |err| {
        try eprint(io, "marlin: shutdown not confirmed ({t}); daemon may still be stopping\n", .{err});
        return 1;
    };
    return 0;
}

/// `marlin gc [--expire-days N]` — safe orphan sweep by default. Full blob
/// bodies are demoted only when the operator supplies an explicit horizon.
pub fn gc(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    var expire_before_ms: ?i64 = null;
    if (args.len != 0) {
        if (args.len != 2 or !std.mem.eql(u8, args[0], "--expire-days")) {
            try eprint(io, "usage: marlin gc [--expire-days N]\n", .{});
            return 2;
        }
        const days = std.fmt.parseInt(i64, args[1], 10) catch {
            try eprint(io, "marlin gc: expiry days must be a positive integer\n", .{});
            return 2;
        };
        const ms_per_day: i64 = 24 * 60 * 60 * 1000;
        if (days <= 0 or days > @divTrunc(std.math.maxInt(i64), ms_per_day)) {
            try eprint(io, "marlin gc: expiry days must be a positive integer\n", .{});
            return 2;
        }
        const now = Io.Timestamp.now(io, .real);
        const now_ms: i64 = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms));
        expire_before_ms = now_ms - days * ms_per_day;
    }

    // Through the daemon (autostarting it if needed): store.zig stays the
    // only sqlite user and the single-connection discipline holds.
    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin gc: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try conn.send(.{ .gc = .{ .expire_before_ms = expire_before_ms orelse 0 } });
    const report = conn.recvUntil(arena_state.allocator(), .gc_result) catch {
        try eprint(io, "marlin gc: maintenance failed\n", .{});
        return 1;
    };
    if (report.pruned_telemetry_turns > 0) {
        try print(io, "reclaimed {d} bytes ({d} orphan blobs, {d} expired bodies, {d} telemetry turns)\n", .{
            report.bytes_reclaimed,
            report.orphan_blobs,
            report.expired_blobs,
            report.pruned_telemetry_turns,
        });
    } else {
        try print(io, "reclaimed {d} bytes ({d} orphan blobs, {d} expired bodies)\n", .{
            report.bytes_reclaimed,
            report.orphan_blobs,
            report.expired_blobs,
        });
    }
    return 0;
}

/// `marlin compact [handle]` — manual L2 compaction. Without one: newest
/// session. Waits for the daemon to finish (status returns to idle/err).
pub fn compact(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const conn = attach.connect(gpa, io, environ, self_exe) catch |e| {
        try eprint(io, "marlin: cannot reach daemon: {t}\n", .{e});
        return 1;
    };
    defer conn.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sid: u64 = 0;
    var resolved_handle: session_handle.Full = undefined;
    var resolved_handle_len: usize = 0;
    if (args.len >= 1) {
        const resolved = (try resolveSessionArg(io, conn, arena, args[0])) orelse return 2;
        sid = resolved.sid;
        resolved_handle = resolved.handle;
        resolved_handle_len = resolved.handle_len;
    } else {
        try conn.send(.{ .session_list = .{ .include_archived = true } });
        const list = try conn.recvUntil(arena, .session_list_result);
        var selected: ?u64 = null;
        for (list.sessions) |session| {
            if (!session.archived) {
                selected = session.sid;
                break;
            }
        }
        if (selected == null) {
            try eprint(io, "marlin: no sessions\n", .{});
            return 1;
        }
        sid = selected.?;
        const ids = try sessionIds(arena, list.sessions);
        const resolved = resolvedSession(sid, ids);
        resolved_handle = resolved.handle;
        resolved_handle_len = resolved.handle_len;
    }

    try conn.send(.{ .sub = .{ .sid = sid, .from_seq = 0 } });
    try conn.send(.{ .session_compact = .{ .sid = sid } });

    // Wait for the compaction lifecycle to complete: running → idle.
    var saw_running = false;
    while (true) {
        const msg = try conn.recv(arena);
        switch (msg) {
            .status => |s| {
                if (s.sid != sid) continue;
                switch (s.state) {
                    .running => saw_running = true,
                    .idle, .done => if (saw_running) {
                        try print(io, "compacted session {s}\n", .{resolved_handle[0..resolved_handle_len]});
                        return 0;
                    },
                    .err => {
                        try eprint(io, "marlin: compaction errored\n", .{});
                        return 1;
                    },
                    else => {},
                }
            },
            .err => |e| {
                try eprint(io, "marlin: {s}: {s}\n", .{ e.code, e.msg });
                return 1;
            },
            else => {},
        }
    }
}

pub const RebuildScope = enum { none, attached, client, both };

const RebootOptions = struct {
    rebuild: RebuildScope = .none,
    force: bool = false,
    follow_up_at: ?usize = null,
};

pub fn parseRebootOptions(args: []const [:0]const u8) error{InvalidArgument}!RebootOptions {
    var options = RebootOptions{};
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--build")) {
            options.rebuild = .attached;
        } else if (std.mem.eql(u8, arg, "--build-client")) {
            options.rebuild = .client;
        } else if (std.mem.eql(u8, arg, "--build-both")) {
            options.rebuild = .both;
        } else if (std.mem.eql(u8, arg, "--force")) {
            options.force = true;
        } else if (std.mem.eql(u8, arg, "--then")) {
            options.follow_up_at = i + 1;
            break;
        } else {
            return error.InvalidArgument;
        }
    }
    return options;
}

pub const RebuildActions = struct {
    local: bool,
    remote: bool,
    reboot_daemon: bool,
};

pub fn rebuildActions(scope: RebuildScope, remote: bool) RebuildActions {
    return .{
        .local = scope == .client or scope == .both or (scope == .attached and !remote),
        .remote = remote and (scope == .attached or scope == .both),
        .reboot_daemon = scope != .client,
    };
}

/// Coordinated local/remote reboot. Builds remain process-boundary operations:
/// local source builds run here, remote source builds run through SSH, and the
/// daemon protocol owns only quiescence and exit.
pub fn reboot(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const options = parseRebootOptions(args) catch {
        try eprint(io, "usage: marlin reboot [--build|--build-client|--build-both] [--force] [--then <args...>]\n", .{});
        return 2;
    };
    const follow_up = if (options.follow_up_at) |at| args[at..] else &.{};
    const remote = environ.get(attach.remote_env);
    const actions = rebuildActions(options.rebuild, remote != null);

    var local_candidate: ?[]u8 = null;
    defer if (local_candidate) |path| gpa.free(path);
    if (actions.local) {
        local_candidate = self_build.build(gpa, io, "local Marlin") catch |err| {
            if (err == error.NotSourceBuild) {
                try eprint(
                    io,
                    "marlin: !rb client requires the running executable to be <checkout>/zig-out/bin/marlin\n" ++
                        "marlin: package installations should be updated with their installer or package manager\n",
                    .{},
                );
            } else {
                try eprint(io, "marlin: local build failed: {t}\n", .{err});
            }
            return 1;
        };
    }

    const exec_path = local_candidate orelse self_exe;
    if (!try sanityCheckCandidate(gpa, io, exec_path)) return 1;

    var remote_builder: ?*attach.Conn = null;
    defer if (remote_builder) |conn| conn.deinit();
    if (actions.remote) {
        const host = remote.?;
        // Rebuild the checkout the attached daemon runs from, not whatever
        // `marlin` the remote PATH finds (it can be another install).
        var exe_buf: [4096]u8 = undefined;
        const daemon_exe = remoteDaemonExe(gpa, io, environ, self_exe, &exe_buf);
        try eprint(io, "marlin: building attached Marlin on {s}...\n", .{host});
        remote_builder = attach.spawnRemoteRebuild(gpa, io, host, daemon_exe) catch |err| {
            try eprint(io, "marlin: could not start remote build: {t}\n", .{err});
            return 1;
        };
        const marker = proto.readLineAlloc(gpa, remote_builder.?.reader) catch |err| {
            try eprint(io, "marlin: remote build failed before readiness: {t}\n", .{err});
            return 1;
        };
        defer gpa.free(marker);
        if (!std.mem.eql(u8, marker, attach.rebuild_ready_marker)) {
            try eprint(io, "marlin: remote build failed — reboot aborted\n", .{});
            return 1;
        }
    }

    var handed_over = false;
    if (actions.reboot_daemon) {
        const outcome = if (remote != null)
            try rebootConnectedDaemon(gpa, io, environ, self_exe, options.force)
        else
            try rebootLocalDaemon(gpa, io, environ, options.force);
        if (outcome == .refused) return 1;
        handed_over = outcome == .handing_over;
    }

    // The daemon started the remote build as its successor: nothing to start.
    if (remote_builder) |conn| if (handed_over) {
        conn.writer.writeAll("handover\n") catch {};
        conn.writer.flush() catch {};
        remote_builder = null;
        conn.deinit();
    };

    if (remote_builder) |conn| {
        conn.writer.writeAll("continue\n") catch |err| {
            try eprint(io, "marlin: could not activate remote build: {t}\n", .{err});
            return 1;
        };
        conn.writer.flush() catch |err| {
            try eprint(io, "marlin: could not activate remote build: {t}\n", .{err});
            return 1;
        };
        const marker = proto.readLineAlloc(gpa, conn.reader) catch |err| {
            try eprint(io, "marlin: remote build did not start: {t}\n", .{err});
            return 1;
        };
        defer gpa.free(marker);
        if (!std.mem.eql(u8, marker, attach.rebuild_started_marker)) {
            try eprint(io, "marlin: remote build activation failed\n", .{});
            return 1;
        }
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, exec_path);
    for (follow_up) |a| try argv.append(gpa, a);
    // The follow-up gets this invocation's environment map, not the process's
    // original one: `--remote <host>` lives only in the map (MARLIN_REMOTE),
    // and without it `attach @sid` would ask this machine's daemon.
    const err = std.process.replace(io, .{ .argv = argv.items, .environ_map = environ });
    try eprint(io, "marlin: exec failed: {t}\n", .{err});
    return 1;
}

/// The attached daemon's executable as its hello reports it, copied into
/// `buf`; empty when unreachable (the remote lookup then decides).
fn remoteDaemonExe(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    buf: []u8,
) []const u8 {
    const conn = attach.connect(gpa, io, environ, self_exe) catch return "";
    defer conn.deinit();
    const exe = conn.daemonExe();
    if (exe.len > buf.len) return "";
    @memcpy(buf[0..exe.len], exe);
    return buf[0..exe.len];
}

fn sanityCheckCandidate(gpa: std.mem.Allocator, io: Io, candidate: []const u8) !bool {
    const result = std.process.run(gpa, io, .{
        .argv = &.{ candidate, "version" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| {
        try eprint(io, "marlin: candidate binary failed sanity exec: {t} — reboot aborted\n", .{err});
        return false;
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0 or
        !std.mem.startsWith(u8, result.stdout, "marlin "))
    {
        try eprint(io, "marlin: candidate binary failed sanity check — reboot aborted\n", .{});
        return false;
    }
    return true;
}

fn rebootConnectedDaemon(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    force: bool,
) !RebootOutcome {
    const conn = attach.connect(gpa, io, environ, self_exe) catch |err| {
        try eprint(io, "marlin: cannot reach attached daemon for reboot: {t}\n", .{err});
        return .refused;
    };
    defer conn.deinit();
    return requestReboot(gpa, io, conn, force);
}

fn rebootLocalDaemon(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    force: bool,
) !RebootOutcome {
    const conn = (attach.tryConnect(gpa, io, environ) catch null) orelse return .stopped;
    defer conn.deinit();
    try attach.handshake(conn, 2_000, null);
    return requestReboot(gpa, io, conn, force);
}

const RebootOutcome = enum { refused, stopped, handing_over };

fn requestReboot(gpa: std.mem.Allocator, io: Io, conn: *attach.Conn, force: bool) !RebootOutcome {
    _ = gpa;
    if (conn.handover)
        try eprint(io, "marlin: daemon {d} hands over to its new build...\n", .{conn.daemon_pid})
    else
        try eprint(io, "marlin: waiting for daemon {d} to quiesce and close (up to 120s)...\n", .{conn.daemon_pid});
    attach.requestStop(conn, .{ .reboot = .{ .force = force, .suspend_sessions = conn.pause_resume, .handover = conn.handover } }, 120_000) catch |err| {
        if (err == error.DaemonError)
            try eprint(io, "marlin: reboot refused; daemon remains running\n", .{})
        else
            try eprint(io, "marlin: reboot not confirmed ({t}); client replacement aborted. Disconnect cancels a reboot still waiting for quiescence.\n", .{err});
        return .refused;
    };
    return if (conn.handover) .handing_over else .stopped;
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [8192]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

fn eprint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stderr(), io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}
