const std = @import("std");
const quota = @import("quota.zig");
const t = std.testing;

test {
    t.refAllDecls(quota);
}

fn value(arena: std.mem.Allocator, data: anytype) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, try std.json.Stringify.valueAlloc(arena, data, .{}), .{});
}

test "Codex reports arbitrary windows, optional resets and genuine zero" {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const window = .{ .windowDurationMins = 15, .usedPercent = 0, .resetsAt = 1234567890 };
    const limits = quota.codexUpdate(try value(arena, .{ .rateLimits = .{
        .limitId = "codex",
        .primary = window,
        .secondary = .{ .windowDurationMins = 10080, .usedPercent = 63 },
    } })).?;
    try t.expectEqual(15, limits.windows[0].?.minutes.?);
    try t.expectEqual(0, limits.windows[0].?.used_percent);
    try t.expectEqual(1234567890, limits.windows[0].?.resets_at.?);
    try t.expectEqual(63, limits.windows[1].?.used_percent);
    try t.expect(limits.windows[1].?.resets_at == null);
    try t.expect(quota.codexUpdate(try value(arena, .{ .rateLimits = .{ .limitId = "other", .primary = window } })) == null);
    try t.expect(quota.codexUpdate(try value(arena, .{ .rateLimits = .{ .primary = .{ .windowDurationMins = 300 } } })) == null);
    try t.expect(quota.codexUpdate(try value(arena, .{ .rateLimits = .{ .primary = null } })).?.windows[0] == null);
}

test "Claude usage keeps the account meter separate from model-specific limits" {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const message = try value(arena, .{ .usage_report = .{ .rate_limits = .{ .limits = .{
        .{ .kind = "weekly_all", .percent = 87, .resets_at = "2026-12-17T10:00:00.095864+00:00" },
        .{ .kind = "weekly_scoped", .percent = 31, .is_active = false },
    } } } });
    const usage = quota.claudeReport(message).?;
    try t.expect(usage.windows[0] == null);
    try t.expectEqual(87, usage.windows[1].?.used_percent);
    try t.expectEqual(10080, usage.windows[1].?.minutes.?);
    try t.expectEqual(quota.resetSeconds("2026-12-17T11:00:00+01:00").?, usage.windows[1].?.resets_at.?);
    try t.expectEqual(86400, quota.resetSeconds("1970-01-02T00:00:00Z").?);
    try t.expect(quota.resetSeconds("2026-02-29T00:00:00Z") == null);
    try t.expect(quota.claudeReport(try value(arena, .{ .usage_report = .{ .rate_limits = null } })) == null);
}
