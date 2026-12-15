//! Model reasoning-effort setting shared by clients, persistence, and
//! provider adapters. `auto` means omit the provider parameter so the
//! selected model keeps its own default.

const std = @import("std");

/// Sessions, jobs and wire messages copy effort by value. Own the short
/// provider token inline so it survives catalog replacement and arena teardown.
pub const Effort = struct {
    bytes: [32]u8,

    pub const Standard = enum { auto, none, minimal, low, medium, high, xhigh, max };
    pub const choices: [std.meta.tags(Standard).len][]const u8 = blk: {
        var names: [std.meta.tags(Standard).len][]const u8 = undefined;
        for (std.meta.tags(Standard), 0..) |tag, i| names[i] = @tagName(tag);
        break :blk names;
    };

    pub const auto = fromName("auto").?;
    pub const none = fromName("none").?;
    pub const minimal = fromName("minimal").?;
    pub const low = fromName("low").?;
    pub const medium = fromName("medium").?;
    pub const high = fromName("high").?;
    pub const xhigh = fromName("xhigh").?;
    pub const max = fromName("max").?;

    /// Only the shared vocabulary is valid without a provider catalog.
    pub fn parse(value: []const u8) ?Effort {
        for (choices) |choice| {
            if (std.ascii.eqlIgnoreCase(value, choice)) return fromName(choice);
        }
        return null;
    }

    pub fn fromName(value: []const u8) ?Effort {
        var result: Effort = .{ .bytes = @splat(0) };
        if (value.len == 0 or value.len > result.bytes.len) return null;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
        @memcpy(result.bytes[0..value.len], value);
        return result;
    }

    pub fn name(self: *const Effort) []const u8 {
        return std.mem.sliceTo(&self.bytes, 0);
    }

    pub fn standard(self: *const Effort) ?Standard {
        return std.meta.stringToEnum(Standard, self.name());
    }

    pub fn providerValue(self: *const Effort) ?[]const u8 {
        return if (self.standard() == .auto) null else self.name();
    }

    pub fn jsonStringify(self: Effort, writer: anytype) !void {
        try writer.write(self.name());
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Effort {
        const value = try std.json.innerParse([]const u8, allocator, source, options);
        return fromName(value) orelse error.InvalidEnumTag;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !Effort {
        if (value != .string) return error.UnexpectedToken;
        return fromName(value.string) orelse error.InvalidEnumTag;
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
    return switch (e.standard().?) {
        .minimal, .low, .medium, .high, .xhigh => true,
        .auto, .none, .max => false,
    };
}
