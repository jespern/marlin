//! Account meters supplied by the official guest processes. Never infer
//! plan usage from context tokens or read vendor credentials.
const std = @import("std");
const proto = @import("../../core/proto.zig");
const claude = @import("../provider/claude_code.zig");
const codex = @import("../provider/codex.zig");
const permissions = @import("../permissions.zig");
const process_io = @import("../process_io.zig");

fn percent(v: std.json.Value) ?u8 {
    const n: f64 = switch (v) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => return null,
    };
    return if (n >= 0 and n <= 100) @intFromFloat(@round(n)) else null;
}

pub fn codexUpdate(params: std.json.Value) ?proto.GuestQuota {
    const limits = codex.field(params, "rateLimits") orelse return null;
    // A notification can also be for an unrelated metered feature.
    if (codex.strField(limits, "limitId")) |id| {
        if (!std.mem.eql(u8, id, "codex")) return null;
    }
    var quota = proto.GuestQuota{ .backend = .codex };
    var reported = false;
    for ([_][]const u8{ "primary", "secondary" }, 0..) |key, i| {
        const window = codex.field(limits, key) orelse continue;
        if (window == .null) {
            reported = true;
            continue;
        }
        const minutes = std.math.cast(u32, codex.intField(window, "windowDurationMins") orelse continue) orelse continue;
        if (minutes == 0) continue;
        quota.windows[i] = .{
            .minutes = minutes,
            .used_percent = percent(codex.field(window, "usedPercent") orelse continue) orelse continue,
            .resets_at = codex.intField(window, "resetsAt"),
        };
        reported = true;
    }
    return if (reported) quota else null;
}

// Claude reports ISO 8601 with fractional seconds and a UTC offset.
pub fn resetSeconds(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = std.fmt.parseInt(u16, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, text[11..13], 10) catch return null;
    const min = std.fmt.parseInt(u8, text[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(u8, text[17..19], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or hour >= 24 or min >= 60 or sec >= 60) return null;
    const epoch = std.time.epoch;
    if (day < 1 or day > epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return null;
    var days: i64 = day - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    const utc = days * 86400 + @as(i64, hour) * 3600 + @as(i64, min) * 60 + sec;
    var zone = text[19..];
    if (zone[0] == '.') {
        zone = std.mem.trimStart(u8, zone[1..], "0123456789");
    }
    if (std.mem.eql(u8, zone, "Z")) return utc;
    if (zone.len != 6 or zone[3] != ':' or (zone[0] != '+' and zone[0] != '-')) return null;
    const zh = std.fmt.parseInt(u8, zone[1..3], 10) catch return null;
    const zm = std.fmt.parseInt(u8, zone[4..6], 10) catch return null;
    if (zh >= 24 or zm >= 60) return null;
    const offset = @as(i64, zh) * 3600 + @as(i64, zm) * 60;
    return if (zone[0] == '+') utc - offset else utc + offset;
}

pub fn claudeReport(message: std.json.Value) ?proto.GuestQuota {
    const report = codex.field(message, "usage_report") orelse return null;
    const rates = codex.field(report, "rate_limits") orelse return null;
    const rows = codex.field(rates, "limits") orelse return null;
    if (rows != .array) return null;
    var quota = proto.GuestQuota{ .backend = .claude_code };
    for (rows.array.items) |row| {
        const kind = codex.strField(row, "kind") orelse continue;
        // A model-specific weekly limit is not the shared weekly limit.
        const weekly = std.mem.eql(u8, kind, "weekly_all");
        if (!weekly and !std.mem.eql(u8, kind, "session")) continue;
        quota.windows[@intFromBool(weekly)] = .{
            .minutes = if (weekly) 7 * 1440 else null,
            .used_percent = percent(codex.field(row, "percent") orelse continue) orelse continue,
            .resets_at = if (codex.strField(row, "resets_at")) |s| resetSeconds(s) else null,
        };
    }
    return quota;
}

pub fn readClaude(gpa: std.mem.Allocator, io: std.Io, source: *const std.process.Environ.Map) !?proto.GuestQuota {
    var env = try permissions.toolEnvironment(gpa, source);
    defer env.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const settings = try std.json.Stringify.valueAlloc(arena, .{ .disableAllHooks = true }, .{});
    const input = try std.json.Stringify.valueAlloc(arena, .{
        .type = "user",
        .message = .{ .role = "user", .content = "/usage" },
    }, .{});
    const result = try process_io.run(gpa, io, .{
        .argv = &.{ claude.binaryPath(source), "-p", "--verbose", "--output-format", "stream-json", "--no-session-persistence", "--strict-mcp-config", "--settings", settings, "--tools", "", "--input-format", "stream-json", "--replay-user-messages" },
        .stdin = try std.fmt.allocPrint(arena, "{s}\n", .{input}),
        .cwd = .{ .path = "/" },
        .environ_map = &env,
        .stdout_limit = 512 * 1024,
    });
    defer result.deinit(gpa);
    if (result.term != .exited or result.term.exited != 0) return null;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"usage_report\"") == null) continue;
        const message = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
        if (claudeReport(message)) |quota| return quota;
    }
    return null;
}
