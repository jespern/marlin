//! Model reasoning-effort setting shared by clients, persistence, and
//! provider adapters. `auto` means omit the provider parameter so the
//! selected model keeps its own default.

const std = @import("std");

pub const Effort = enum {
    auto,
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,

    pub const choices = [_][]const u8{
        "auto",
        "none",
        "minimal",
        "low",
        "medium",
        "high",
        "xhigh",
        "max",
    };

    pub fn parse(value: []const u8) ?Effort {
        for (std.meta.tags(Effort)) |effort| {
            if (std.ascii.eqlIgnoreCase(value, @tagName(effort))) return effort;
        }
        return null;
    }

    pub fn providerValue(self: Effort) ?[]const u8 {
        return if (self == .auto) null else @tagName(self);
    }
};

/// Format a subagent model identifier for display, rewriting a trailing
/// hyphenated reasoning-effort suffix (`gemini-4-neon-high`) as `model/effort`
/// (`gemini-4-neon/high`) while stripping any leading vendor prefix.
pub fn formatModelLabel(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.lastIndexOfScalar(u8, raw, '/')) |last_slash| {
        const tail = raw[last_slash + 1 ..];
        const head = raw[0..last_slash];
        if (isEffortSuffix(tail) and head.len > 0) {
            const stem = if (std.mem.lastIndexOfScalar(u8, head, '/')) |prev_slash|
                head[prev_slash + 1 ..]
            else
                head;
            if (stem.len > 0) return std.fmt.allocPrint(arena, "{s}/{s}", .{ stem, tail });
        }
    }
    const slug = if (std.mem.lastIndexOfScalar(u8, raw, '/')) |slash|
        raw[slash + 1 ..]
    else
        raw;
    if (std.mem.lastIndexOfScalar(u8, slug, '-')) |dash| {
        const stem = slug[0..dash];
        const suffix = slug[dash + 1 ..];
        if (stem.len > 0 and isEffortSuffix(suffix)) {
            return std.fmt.allocPrint(arena, "{s}/{s}", .{ stem, suffix });
        }
    }
    return slug;
}

fn isEffortSuffix(s: []const u8) bool {
    const e = Effort.parse(s) orelse return false;
    return switch (e) {
        .minimal, .low, .medium, .high, .xhigh => true,
        .auto, .none, .max => false,
    };
}
