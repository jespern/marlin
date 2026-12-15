//! Initial selection for a handle-free TUI. A bare local launch stays in
//! the current project. Explicit attach and SSH can resume any live session.
const std = @import("std");
const proto = @import("../core/proto.zig");

/// A stored session ID survives tab reordering. Never resurrect an archived
/// session, or let a local project launch jump to an unrelated directory.
pub fn remembered(sessions: []const proto.SessionInfo, sid: u64, local_cwd: ?[]const u8) ?usize {
    for (sessions, 0..) |session, i| {
        if (session.sid != sid or session.archived) continue;
        if (local_cwd) |cwd| {
            if (session.kind != .root or !std.mem.eql(u8, trimSlash(session.cwd), trimSlash(cwd))) return null;
        }
        return i;
    }
    return null;
}

/// Index into `sessions` (daemon order: newest tree first), or null when a
/// fresh session in `cwd` is the right answer.
pub fn pick(sessions: []const proto.SessionInfo, cwd: []const u8, remote: bool) ?usize {
    if (remote) {
        for (sessions, 0..) |session, i| if (!session.archived) return i;
        return null;
    }
    const want = trimSlash(cwd);
    for (sessions, 0..) |session, i| {
        if (session.archived or session.kind != .root) continue;
        if (std.mem.eql(u8, trimSlash(session.cwd), want)) return i;
    }
    return null;
}

/// Index into `sessions` (daemon order: newest tree first) for explicit
/// `marlin attach` without a handle: attaches to an existing live session
/// (newest root first, else any non-archived session) and never creates one.
pub fn pickAttach(sessions: []const proto.SessionInfo) ?usize {
    for (sessions, 0..) |session, i| {
        if (!session.archived and session.kind == .root) return i;
    }
    for (sessions, 0..) |session, i| {
        if (!session.archived) return i;
    }
    return null;
}

fn trimSlash(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    return p;
}
