//! Single-turn inference without a session, a tool bridge or a provider fallback.
//! The dispatcher resolves native credentials separately from the guest environment.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const guest = @import("../core/guest.zig");
const process = @import("process_io.zig");
const registry = @import("provider/registry.zig");
const http = @import("provider/http.zig");
const claude = @import("provider/claude_code.zig");
const codex = @import("provider/codex.zig");
const muse = @import("provider/muse.zig");
const agy = @import("provider/agy.zig");
const Cancel = std.atomic.Value(bool);

pub const Native = struct {
    pool: *http.Pool,
    ep: registry.Error!registry.Endpoint,

    fn generate(self: Native, a: Allocator, system: []const u8, input: []const u8, cancel: ?*Cancel) ![]const u8 {
        const ep = try self.ep;
        var client = try self.pool.acquire();
        defer client.deinit();
        return @import("loop.zig").summarizeBounded(self.pool.gpa, a, &client, .{
            .url = ep.url,
            .bearer = ep.bearer,
            .model = ep.model,
            .provider_name = ep.provider_name,
            .backend = ep.backend,
        }, input, cancel, .{}, system, null, 4096);
    }
};

pub fn environment(a: Allocator, source: *const Env) !Env {
    var env = Env.init(a);
    errdefer env.deinit();
    // Claude Code uses USER for keychain lookup on macOS, even with HOME set.
    for ([_][]const u8{ "PATH", "HOME", "USER", "LOGNAME", "XDG_CONFIG_HOME", "TMPDIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "MUSE_HOME", claude.binary_env, codex.binary_env, muse.binary_env, agy.binary_env }) |key| {
        if (source.get(key)) |value| try env.put(key, value);
    }
    return env;
}

fn guestError(text: []const u8) anyerror {
    if (guest.isAuthFailure(text)) return error.MeditationLoginRequired;
    var buf: [4096]u8 = undefined;
    const lower = std.ascii.lowerString(&buf, text[0..@min(buf.len, text.len)]);
    for ([_][]const u8{ "rate limit", "usage limit", "rate_limit", "quota exceeded", "hit your limit", "429" }) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return error.MeditationRateLimited;
    }
    for ([_][]const u8{ "model not found", "does not exist", "invalid model", "no access to this model", "model is not supported" }) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return error.InvalidMeditationModel;
    }
    for ([_][]const u8{ "connection refused", "connection error", "unable to connect", "econnreset", "network error" }) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return error.MeditationNetwork;
    }
    return error.MeditationGuestFailed;
}

// Parse error envelopes even on exit 1. Never print raw output, which can
// include the user's messages, or accept a partial reply after nonzero exit.
pub fn decode(a: Allocator, kind: guest.Backend, ok: bool, stdout: []const u8, stderr: []const u8) ![]const u8 {
    var answer = std.mem.trim(u8, stdout, " \t\r\n");
    switch (kind) {
        .claude_code => {
            const Result = struct { is_error: bool, result: []const u8 = "", errors: []const []const u8 = &.{} };
            if (std.json.parseFromSliceLeaky(Result, a, answer, .{ .ignore_unknown_fields = true })) |r| {
                if (r.is_error or !ok) {
                    for (r.errors) |msg| if (guestError(msg) != error.MeditationGuestFailed) return guestError(msg);
                    const failure = guestError(r.result);
                    if (failure != error.MeditationGuestFailed or stderr.len == 0) return failure;
                    return guestError(stderr);
                }
                answer = r.result;
            } else |_| return if (ok) error.InvalidMeditation else guestError(stderr);
        },
        .agy => {
            const Event = struct { event: []const u8, result: ?struct { status: []const u8, response: []const u8 = "" } = null };
            var lines = std.mem.tokenizeScalar(u8, answer, '\n');
            answer = "";
            while (lines.next()) |line| {
                const event = std.json.parseFromSliceLeaky(Event, a, line, .{ .ignore_unknown_fields = true }) catch continue;
                if (!std.mem.eql(u8, event.event, "result")) continue;
                const result = event.result orelse return error.InvalidMeditation;
                if (!std.mem.eql(u8, result.status, "SUCCESS")) return guestError(result.response);
                answer = result.response;
            }
        },
        .codex, .muse => {},
    }
    if (!ok) return guestError(stderr);
    if (answer.len == 0) return error.InvalidMeditation;
    return answer;
}

pub fn generate(a: Allocator, io: Io, env: *const Env, name: []const u8, system: []const u8, prompt: []const u8, cancel: ?*Cancel, native: ?Native) ![]const u8 {
    const kind = guest.backend(name) orelse return (native orelse return error.UnknownProvider).generate(a, system, prompt, cancel);
    const id = guest.modelName(name) orelse return error.InvalidMeditationModel;
    const use_default = std.mem.eql(u8, id, "default");
    var args: std.ArrayList([]const u8) = .empty;
    var input = if (kind == .claude_code) prompt else try std.mem.concat(a, u8, &.{ system, "\n\n", prompt });
    var random: [12]u8 = undefined;
    io.random(&random);
    const root = env.get("TMPDIR") orelse "/tmp";
    const cwd = try std.fs.path.join(a, &.{ root, try std.fmt.allocPrint(a, "marlin-meditate-{x}", .{random}) });
    try Io.Dir.cwd().createDir(io, cwd, @fromBackingInt(0o700));
    defer Io.Dir.cwd().deleteTree(io, cwd) catch {};
    switch (kind) {
        .claude_code => {
            // --bare bypasses the subscription login, so disable tools explicitly.
            const settings = try std.json.Stringify.valueAlloc(a, .{ .disableAllHooks = true, .autoMemoryEnabled = false }, .{});
            try args.appendSlice(a, &.{ claude.binaryPath(env), "-p" });
            if (!use_default) try args.appendSlice(a, &.{ "--model", id });
            try args.appendSlice(a, &.{ "--output-format", "json", "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--no-chrome", "--setting-sources", "", "--settings", settings, "--system-prompt", system });
        },
        .codex => {
            try args.appendSlice(a, &.{ codex.binaryPath(env), "exec", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check", "--sandbox", "read-only", "--disable", "shell_tool", "--disable", "unified_exec", "--disable", "apps", "--disable", "hooks", "-c", "web_search=\"disabled\"" });
            if (!use_default) try args.appendSlice(a, &.{ "--model", id });
            try args.append(a, "-");
        },
        .muse => {
            // Muse requires a regular file. Keep the prompt out of argv.
            const path = try std.fs.path.join(a, &.{ cwd, "prompt" });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .flags = .{ .permissions = .fromMode(0o600), .exclusive = true }, .data = input });
            input = "";
            try args.appendSlice(a, &.{ muse.binaryPath(env), "exec", "--preset", "empty", "--no-session-log", "--disable-web-tools", "--permission-profile", ":read-only", "--prompt-file", path });
            if (!use_default) try args.appendSlice(a, &.{ "--model", id });
        },
        .agy => {
            const settings = try std.json.Stringify.valueAlloc(a, .{ .permissions = .{ .deny = .{ "read_file(*)", "write_file(*)", "read_url(*)", "execute_url(*)", "command(*)", "mcp(*)" } } }, .{});
            try args.appendSlice(a, &.{ agy.binaryPath(env), "--input-format", "stream-json", "--output-format", "stream-json", "--disable-slash-commands", "--sandbox", "--mode", "plan", "--settings", settings });
            if (!use_default) try args.appendSlice(a, &.{ "--model", id });
            const event = try std.json.Stringify.valueAlloc(a, .{ .event = "user", .message = .{ .content = input } }, .{});
            input = try std.mem.concat(a, u8, &.{ event, "\n" });
        },
    }
    const response = process.run(a, io, .{ .argv = args.items, .cwd = .{ .path = cwd }, .environ_map = env, .stdin = input, .timeout_ms = 120_000, .stdout_limit = 512 * 1024, .stderr_limit = 128 * 1024, .cancel = cancel }) catch |err| switch (err) {
        error.FileNotFound => return error.MeditationBinaryMissing,
        else => return err,
    };
    if (response.timed_out) return error.MeditationTimedOut;
    return decode(a, kind, response.term == .exited and response.term.exited == 0, response.stdout, response.stderr);
}
