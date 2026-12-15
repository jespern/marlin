const std = @import("std");
const proto = @import("../core/proto.zig");
const guest_models = @import("guest_models.zig");

test "Codex's own cache yields codex/<slug> for listed models only, deduplicated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var efforts: std.ArrayList(proto.ModelEfforts) = .empty;
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(arena, "codex/default");
    try guest_models.appendFromCodexCache(arena, &list, &efforts,
        \\{"fetched_at":"2026-08-25T06:07:41Z","models":[
        \\ {"slug":"gpt-5.6-sol","display_name":"GPT-5.6-Sol","visibility":"list","priority":1},
        \\ {"slug":"codex-auto-review","visibility":"hide"},
        \\ {"slug":"gpt-5.5"},
        \\ {"slug":"gpt-5.6-sol","visibility":"list"},
        \\ {"slug":"","visibility":"list"}]}
    );
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqualStrings("codex/gpt-5.6-sol", list.items[1]);
    try std.testing.expectEqualStrings("codex/gpt-5.5", list.items[2]);
}

test "Codex cache fills missing efforts without replacing live options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var efforts: std.ArrayList(proto.ModelEfforts) = .empty;
    try efforts.append(alloc, .{ .model = "codex/live", .levels = &.{.high} });
    var list: std.ArrayList([]const u8) = .empty;
    const cache = try std.json.Stringify.valueAlloc(alloc, .{ .models = .{
        .{ .slug = "live", .supported_reasoning_levels = .{.{ .effort = "low" }} },
        .{ .slug = "gpt-6.3-astra", .supported_reasoning_levels = .{ .{ .effort = "ultra" }, .{ .effort = "persistent" } } },
        .{ .slug = "hidden", .visibility = "hide", .supported_reasoning_levels = .{.{ .effort = "low" }} },
    } }, .{});
    try guest_models.appendFromCodexCache(alloc, &list, &efforts, cache);
    try std.testing.expectEqual(2, efforts.items.len);
    try std.testing.expectEqualStrings("high", efforts.items[0].levels[0].name());
    try std.testing.expectEqualStrings("codex/gpt-6.3-astra", efforts.items[1].model);
    try std.testing.expectEqualStrings("ultra", efforts.items[1].levels[0].name());
    try std.testing.expectEqualStrings("persistent", efforts.items[1].levels[1].name());
}

test "a malformed or empty cache contributes nothing and is not an error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var efforts: std.ArrayList(proto.ModelEfforts) = .empty;
    var list: std.ArrayList([]const u8) = .empty;
    try guest_models.appendFromCodexCache(arena, &list, &efforts, "{not json");
    try guest_models.appendFromCodexCache(arena, &list, &efforts, "{}");
    try guest_models.appendFromCodexCache(arena, &list, &efforts, "");
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "the cache path honours CODEX_HOME, then HOME/.codex" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var buf: [512]u8 = undefined;
    try std.testing.expect(guest_models.codexCachePath(&buf, &env) == null);
    try env.put("HOME", "/Users/j");
    try std.testing.expectEqualStrings("/Users/j/.codex/models_cache.json", guest_models.codexCachePath(&buf, &env).?);
    try env.put("CODEX_HOME", "/opt/codex");
    try std.testing.expectEqualStrings("/opt/codex/models_cache.json", guest_models.codexCachePath(&buf, &env).?);
}
