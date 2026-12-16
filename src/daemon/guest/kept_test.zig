const std = @import("std");
const Io = std.Io;
const kept = @import("kept.zig");
const shared = @import("shared.zig");

// Case: a long Codex session failed every turn after a restart with
// "codex app-server exited mid-turn": its thread/resume reply, the whole
// thread on one line, was longer than the journal reader's buffer, and the
// reader called that a failed read rather than a line to accumulate.
test "a journal line longer than the reader's buffer is read whole" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-kept");
    defer temp.deinit();

    const long = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(long);
    @memset(long, 'x');
    var journal: std.ArrayList(u8) = .empty;
    defer journal.deinit(gpa);
    try journal.appendSlice(gpa, "first\n");
    try journal.appendSlice(gpa, long);
    try journal.appendSlice(gpa, "\nlast\n");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out = try std.fmt.bufPrint(&path_buf, "{s}/out", .{temp.path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = journal.items });

    // No keeper listens: the guest ended, and its journal is read to the end.
    const k = try kept.Kept.attach(gpa, io, temp.path);
    defer k.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var acc: std.ArrayList(u8) = .empty;
    const reader = &k.reader.interface;
    try std.testing.expectEqualStrings("first\n", (try shared.takeEventLine(reader, arena, &acc, shared.max_event_line_bytes)).?);
    const got = (try shared.takeEventLine(reader, arena, &acc, shared.max_event_line_bytes)).?;
    try std.testing.expectEqual(long.len + 1, got.len);
    try std.testing.expectEqualStrings("last\n", (try shared.takeEventLine(reader, arena, &acc, shared.max_event_line_bytes)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try shared.takeEventLine(reader, arena, &acc, shared.max_event_line_bytes));
}

test "Attach dupe/deinit and DetachFile preserve Antigravity handover state" {
    const gpa = std.testing.allocator;
    const orig = kept.Attach{
        .dir = "/tmp/k",
        .replay_until = 512,
        .inputs_sent = 2,
        .round = 1,
        .phase = "waiting_background",
        .detached_at_ms = 1_700_000_000_000,
        .active_subagents = &.{
            .{ .id = "sub-1", .started_at_ms = 1_699_999_900_000 },
            .{ .id = "sub-2", .started_at_ms = 1_699_999_950_000 },
        },
    };
    const cloned = try orig.dupe(gpa);
    defer cloned.deinit(gpa);
    try std.testing.expectEqualStrings("/tmp/k", cloned.dir);
    try std.testing.expectEqualStrings("waiting_background", cloned.phase);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), cloned.detached_at_ms);
    try std.testing.expectEqual(@as(usize, 2), cloned.active_subagents.len);
    try std.testing.expectEqualStrings("sub-1", cloned.active_subagents[0].id);
    try std.testing.expectEqual(@as(i64, 1_699_999_900_000), cloned.active_subagents[0].started_at_ms);

    // Backwards-compatible decode of older detach.json without new fields.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const legacy = try std.json.parseFromSliceLeaky(
        kept.DetachFile,
        arena_state.allocator(),
        "{\"consumed\":42,\"inputs_sent\":1}",
        .{ .ignore_unknown_fields = true },
    );
    try std.testing.expectEqual(@as(u64, 42), legacy.consumed);
    try std.testing.expectEqualStrings("", legacy.phase);
    try std.testing.expectEqual(@as(usize, 0), legacy.active_subagents.len);
}

test "keeper borrows whole commands and releases large fragments after delivery" {
    const Collector = struct {
        bytes: std.ArrayList(u8) = .empty,

        fn receive(self: *@This(), line: []const u8) void {
            self.bytes.appendSlice(std.testing.allocator, line) catch unreachable;
        }
    };
    var sink = Collector{};
    defer sink.bytes.deinit(std.testing.allocator);
    var commands: @import("keeper.zig").CommandBuffer = .{};
    defer commands.deinit();

    try commands.feed("whello\nsnext\n", &sink, Collector.receive);
    try std.testing.expectEqual(0, commands.partial.capacity);
    try commands.feed("w", &sink, Collector.receive);
    const payload = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    try commands.feed(payload, &sink, Collector.receive);
    const prefix = "whello\nsnext\n";
    try std.testing.expectEqualStrings(prefix, sink.bytes.items);
    try commands.feed("\nc\n", &sink, Collector.receive);
    try std.testing.expectEqual(0, commands.partial.capacity);
    try std.testing.expectEqual('w', sink.bytes.items[prefix.len]);
    try std.testing.expectEqualSlices(u8, payload, sink.bytes.items[prefix.len + 1 ..][0..payload.len]);
    try std.testing.expectEqualStrings("\nc\n", sink.bytes.items[prefix.len + 1 + payload.len ..]);
}
