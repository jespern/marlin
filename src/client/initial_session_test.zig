const std = @import("std");
const proto = @import("../core/proto.zig");
const initial_session = @import("initial_session.zig");

fn session(sid: u64, cwd: []const u8, archived: bool, kind: proto.SessionKind) proto.SessionInfo {
    return .{
        .sid = sid,
        .kind = kind,
        .title = "",
        .cwd = cwd,
        .model = "m",
        .status = "idle",
        .created_at = 0,
        .running = false,
        .archived = archived,
    };
}

test "bare marlin lands in the newest live root session rooted in the shell's directory" {
    const sessions = [_]proto.SessionInfo{
        session(3, "/home/j/other", false, .root),
        session(2, "/home/j/work", false, .root),
        session(1, "/home/j/work", false, .root),
    };
    try std.testing.expectEqual(@as(?usize, 1), initial_session.pick(&sessions, "/home/j/work", false));
    try std.testing.expectEqual(@as(?usize, 1), initial_session.pick(&sessions, "/home/j/work/", false)); // trailing slash
}

test "no session in this directory means a new one: null, even when others exist" {
    const sessions = [_]proto.SessionInfo{
        session(2, "/home/j/work", false, .root),
        session(1, "/home/j/work/sub", false, .root), // a subdirectory is not a match
    };
    try std.testing.expectEqual(@as(?usize, null), initial_session.pick(&sessions, "/home/j", false));
    try std.testing.expectEqual(@as(?usize, null), initial_session.pick(&sessions, "/home/j/work/sub/deeper", false));
    try std.testing.expectEqual(@as(?usize, null), initial_session.pick(&.{}, "/home/j", false));
}

test "archived sessions and children never match; an archived match yields a new session" {
    const sessions = [_]proto.SessionInfo{
        session(3, "/home/j/work", true, .root),
        session(2, "/home/j/work", false, .task_child),
    };
    try std.testing.expectEqual(@as(?usize, null), initial_session.pick(&sessions, "/home/j/work", false));
}

test "over --remote the newest live session wins regardless of directory" {
    const sessions = [_]proto.SessionInfo{
        session(3, "/srv/a", true, .root),
        session(2, "/srv/b", false, .root),
        session(1, "/home/j/work", false, .root),
    };
    try std.testing.expectEqual(@as(?usize, 1), initial_session.pick(&sessions, "/home/j/work", true));
    try std.testing.expectEqual(@as(?usize, null), initial_session.pick(&.{}, "/home/j/work", true));
}

test "explicit marlin attach picks the newest live session regardless of cwd and never creates" {
    const sessions = [_]proto.SessionInfo{
        session(4, "/home/j/old", true, .root),
        session(3, "/home/j/child", false, .task_child),
        session(2, "/home/j/other", false, .root),
        session(1, "/home/j/work", false, .root),
    };
    // Prefers newest non-archived root even if a child or archived root is newer.
    try std.testing.expectEqual(@as(?usize, 2), initial_session.pickAttach(&sessions));

    // Falls back to a live child if no live root exists.
    const child_only = [_]proto.SessionInfo{
        session(2, "/home/j/old", true, .root),
        session(1, "/home/j/child", false, .task_child),
    };
    try std.testing.expectEqual(@as(?usize, 1), initial_session.pickAttach(&child_only));

    // Empty or all-archived yields null so caller refuses instead of creating.
    const all_archived = [_]proto.SessionInfo{
        session(1, "/home/j/old", true, .root),
    };
    try std.testing.expectEqual(@as(?usize, null), initial_session.pickAttach(&all_archived));
    try std.testing.expectEqual(@as(?usize, null), initial_session.pickAttach(&.{}));
}

test "remembered focus follows the session across reorders and respects project launches" {
    const sessions = [_]proto.SessionInfo{
        session(5, "/work", false, .root),
        session(4, "/old", true, .root),
        session(3, "/work", false, .task_child),
        session(2, "/other", false, .root),
        session(1, "/work", false, .root),
    };
    try std.testing.expectEqual(4, initial_session.remembered(&sessions, 1, "/work/").?);
    try std.testing.expectEqual(3, initial_session.remembered(&sessions, 2, null).?);
    try std.testing.expectEqual(2, initial_session.remembered(&sessions, 3, null).?);
    try std.testing.expect(initial_session.remembered(&sessions, 3, "/work") == null);
    try std.testing.expect(initial_session.remembered(&sessions, 2, "/work") == null);
    try std.testing.expect(initial_session.remembered(&sessions, 4, null) == null);
    try std.testing.expect(initial_session.remembered(&sessions, 99, null) == null);
}
