//! Unit tests for effort.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in effort.zig.

const std = @import("std");

const effort = @import("effort.zig");
const Effort = effort.Effort;

test {
    std.testing.refAllDecls(effort);
}

test "reasoning effort parses case-insensitively and auto omits provider value" {
    try std.testing.expectEqual(Effort.high, Effort.parse("HIGH").?);
    try std.testing.expect(Effort.parse("turbo") == null);
    try std.testing.expect(Effort.auto.providerValue() == null);
    try std.testing.expectEqualStrings("xhigh", Effort.xhigh.providerValue().?);
}

test "formatModelLabel renders hyphenated effort suffixes as model/effort" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("gemini-4-neon/high", try effort.formatModelLabel(arena, "gemini-4-neon-high"));
    try std.testing.expectEqualStrings("gemini-4-neon/medium", try effort.formatModelLabel(arena, "gemini-4-neon-medium"));
    try std.testing.expectEqualStrings("gemini-4-neon/low", try effort.formatModelLabel(arena, "gemini-4-neon-low"));
    try std.testing.expectEqualStrings("gemini-4-neon/xhigh", try effort.formatModelLabel(arena, "agy/gemini-4-neon-xhigh"));
    try std.testing.expectEqualStrings("gemini-4-neon/high", try effort.formatModelLabel(arena, "agy/gemini-4-neon/high"));
    try std.testing.expectEqualStrings("gemini-3.5-flash-lite", try effort.formatModelLabel(arena, "gemini-3.5-flash-lite"));
    try std.testing.expectEqualStrings("claude-opus-4-6", try effort.formatModelLabel(arena, "claude-opus-4-6"));
    try std.testing.expectEqualStrings("gpt-5.5", try effort.formatModelLabel(arena, "openai/gpt-5.5"));
    try std.testing.expectEqualStrings("qwen-max", try effort.formatModelLabel(arena, "qwen-max"));
}
