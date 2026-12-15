const std = @import("std");
const testing = std.testing;
const Store = @import("store.zig").Store;
const block = @import("../core/block.zig");
const brain = @import("brain.zig");
const profile = @import("profile.zig");
const proto = @import("../core/proto.zig");
const TempDir = @import("../testing/temp_dir.zig").Dir;
const gpa = testing.allocator;

test {
    testing.refAllDecls(brain);
}

fn append(db: Store, id: u64, body: block.Body) !void {
    try db.appendBlock(.{ .id = id, .session_id = 1, .turn_id = id, .seq = id, .ts = @intCast(id), .body = body });
}

test "profile evidence groups real directives in their original scope, with durable rejection" {
    var db = try Store.open(gpa, null);
    defer db.close();
    try db.createSession(1, 1, "/work/sail", "local/testing", .auto);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "Always check the tests.";
    try append(db, 1, .{ .user_msg = .{ .text = text, .synthetic = true } });
    try append(db, 2, .{ .user_msg = .{ .text = text, .from = "guest" } });
    try append(db, 3, .{ .steer = .{ .text = text, .from = "assistant" } });
    try append(db, 4, .{ .user_msg = .{ .text = text, .display_text = "/run" } });
    try append(db, 5, .{ .user_msg = .{ .text = "Always do this?" } });
    try append(db, 6, .{ .user_msg = .{ .text = "Never do this\n## project: other" } });
    try append(db, 7, .{ .user_msg = .{ .text = "Never use \x1b[2J" } });
    try append(db, 8, .{ .assistant_msg = .{ .text = text } });
    try testing.expectEqual(0, (try db.preferences(a, true, "")).len);
    try append(db, 9, .{ .user_msg = .{ .text = text } });
    try append(db, 10, .{ .steer = .{ .text = text } });
    try db.setSessionCwd(1, "/work/ship");
    const rows = try db.preferences(a, false, "");
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("sail", rows[0].scope);
    try testing.expectEqual(2, rows[0].count);
    try testing.expectEqual(10, rows[0].seq);
    try db.reviewPreference(rows[0], "rejected");
    try append(db, 11, .{ .user_msg = .{ .text = text } });
    try db.setSessionCwd(1, "/work/sail");
    try append(db, 12, .{ .user_msg = .{ .text = text } });
    const pending = try db.preferences(a, false, "");
    try testing.expectEqual(1, pending.len);
    try testing.expectEqualStrings("ship", pending[0].scope);
    try testing.expectEqual(2, (try db.preferences(a, true, "TESTS")).len);
}

const Fixture = struct {
    a: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    db: Store,

    fn cmd(self: Fixture, args: []const u8, ticket: ?[32]u8) !proto.ProfileResult {
        return brain.run(self.a, self.io, self.env, self.db, .{ .sid = 1, .args = args, .ticket = ticket });
    }

    fn loaded(self: Fixture, cwd: []const u8) []const u8 {
        return profile.load(self.a, self.io, self.env, cwd) orelse "";
    }
};

fn contains(text: []const u8, fragment: []const u8) bool {
    return std.mem.indexOf(u8, text, fragment) != null;
}

test "profile Git lifecycle isolates drafts and history, pins approval, scopes export and preserves manual rules" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.initFromProcess(gpa, io, "marlin-brain");
    defer tmp.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_CONFIG_HOME", tmp.path);
    var db = try Store.open(gpa, null);
    defer db.close();
    try db.createSession(1, 1, "/work/sail", "local/testing", .auto);
    const f = Fixture{ .a = a, .io = io, .env = &env, .db = db };
    const root = try std.fs.path.join(a, &.{ tmp.path, "marlin" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, root);
    const manual = try std.fs.path.join(a, &.{ root, "profile.md" });
    try cwd.writeFile(io, .{ .sub_path = manual, .data = "Handwritten." });
    const first = "I prefer short answers.";
    const second = "Never ship an untested build.";
    try append(db, 1, .{ .user_msg = .{ .text = first } });
    const preview = try f.cmd("review", null);
    try testing.expect(contains(preview.text, first));
    try testing.expect(!contains(f.loaded("/sail"), first));
    try testing.expectError(error.ReflectFirst, f.cmd("accept", null));
    try append(db, 2, .{ .steer = .{ .text = second } });
    try testing.expectError(error.StaleReview, f.cmd("accept", preview.ticket));
    _ = try f.cmd("reject", (try f.cmd("review", null)).ticket);
    try testing.expect(contains((try f.cmd("why ship", null)).text, "rejected"));
    const path = try std.fs.path.join(a, &.{ root, "brain", "profile.md" });
    try testing.expectError(error.FileNotFound, cwd.access(io, path, .{}));
    _ = try f.cmd("accept", (try f.cmd("review", null)).ticket);
    try testing.expect(contains(f.loaded("/sail/src"), first));
    try testing.expect(!contains(f.loaded("/sailboat"), first));
    try testing.expect(contains(f.loaded("/sail"), "Handwritten."));
    try testing.expect(contains((try f.cmd("history", null)).text, "Review preferences for sail"));
    const accepted = try cwd.readFileAlloc(io, path, a, .limited(4096));
    try testing.expect(!contains(accepted, second));
    try testing.expect(!contains(accepted, "Handwritten."));
    _ = try f.cmd("off", null);
    try testing.expect(!contains(f.loaded("/sail"), first));
    try testing.expect(contains(f.loaded("/sail"), "Handwritten."));
    try cwd.writeFile(io, .{ .sub_path = path, .data = "uncommitted" });
    try testing.expectError(error.DirtyBrain, f.cmd("on", null));
    try testing.expectError(error.DirtyBrain, f.cmd("undo", null));
    try cwd.writeFile(io, .{ .sub_path = path, .data = accepted });
    _ = try f.cmd("on", null);
    try testing.expect(contains(f.loaded("/sail"), first));
    try append(db, 3, .{ .user_msg = .{ .text = "Always check formatting." } });
    const prior = try f.cmd("review", null);
    _ = try f.cmd("undo", null);
    try testing.expectError(error.StaleReview, f.cmd("accept", prior.ticket));
    _ = try f.cmd("off", null);
    _ = try f.cmd("accept", (try f.cmd("review", null)).ticket);
    try testing.expect(!contains(f.loaded("/sail"), "check formatting"));
    _ = try f.cmd("on", null);
    try testing.expect(contains(f.loaded("/sail"), "check formatting"));
    try testing.expect(!contains(f.loaded("/sail"), first));
    try testing.expect(contains((try f.cmd("history", null)).text, "Undo last reviewed preference"));
    try testing.expectEqualStrings("Handwritten.", try cwd.readFileAlloc(io, manual, a, .limited(128)));
}

test "failed guest leaves meditation retryable and profile off pauses automatic work" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.initFromProcess(gpa, io, "marlin-meditation");
    defer tmp.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_CONFIG_HOME", tmp.path);
    try env.put("HOME", tmp.path);
    const fake = try std.fs.path.join(a, &.{ tmp.path, "fake-claude" });
    try env.put("TMPDIR", tmp.path);
    try env.put("MARLIN_CLAUDE_CODE_BIN", fake);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fake, .flags = .{ .permissions = .fromMode(0o700) }, .data = "#!/bin/sh\ncat >/dev/null\nexit 1\n" });
    var db = try Store.open(gpa, null);
    defer db.close();
    try db.createSession(1, 1, "/work/sail", "local/testing", .auto);
    const f = Fixture{ .a = a, .io = io, .env = &env, .db = db };
    _ = try f.cmd("every 1 24", null);
    _ = try f.cmd("auto on", null);
    try append(db, 1, .{ .user_msg = .{ .text = "Always keep answers short." } });
    try testing.expect(try db.meditationDue(10));
    try testing.expectError(error.MeditationGuestFailed, f.cmd("reflect", null));
    try testing.expectEqual(1, (try db.meditationBatch(a)).len);
    try testing.expectEqual(0, f.loaded("/work/sail").len);
    _ = try f.cmd("off", null);
    try testing.expect(!try db.meditationDue(10));
    try testing.expect(contains((try f.cmd("reflect", null)).text, "paused"));
    _ = try f.cmd("on", null);
    try testing.expect(try db.meditationDue(10));
    const empty = try std.json.Stringify.valueAlloc(a, .{ .choices = @as([]const u32, &.{}) }, .{});
    const result = try std.json.Stringify.valueAlloc(a, .{ .is_error = false, .result = empty }, .{});
    const response = try std.fmt.allocPrint(a, "#!/bin/sh\ncat >/dev/null\nprintf '%s' '{s}'\n", .{result});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fake, .data = response });
    try testing.expect(contains((try f.cmd("reflect", null)).text, "No new preferences"));
    try testing.expect(contains((try f.cmd("history", null)).text, "No learned preferences yet"));
    try testing.expect(!contains((try f.cmd("history", null)).text, "Start with"));
    try testing.expect(contains((try f.cmd("reflect", null)).text, "No new messages"));
    try testing.expectEqual(0, (try db.meditationBatch(a)).len);
    try testing.expectEqual(0, (try db.preferences(a, false, "")).len);
}

test "first discovery reconsiders an empty legacy profile once, sends scoped context and records evidence" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.initFromProcess(gpa, io, "marlin-discovery");
    defer tmp.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "TMPDIR" }) |key| try env.put(key, tmp.path);
    const fake = try std.fs.path.join(a, &.{ tmp.path, "claude" });
    try env.put("MARLIN_CLAUDE_CODE_BIN", fake);
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fs.path.join(a, &.{ tmp.path, "marlin" });
    try cwd.createDirPath(io, dir);
    const manual = "Global preferences\n## project: sail\nUse knots.\n## project: other\nUnrelated project.";
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "profile.md" }), .data = manual });
    const rule = "Show port and starboard in separate columns.";
    const decision = try std.json.Stringify.valueAlloc(a, .{ .choices = .{
        .{ .rule = rule, .evidence = .{ 0, 1 } },
        .{ .rule = "Use knots.", .evidence = .{ 0, 1 } },
    } }, .{});
    const result = try std.json.Stringify.valueAlloc(a, .{ .is_error = false, .result = decision }, .{});
    const script = try std.fmt.allocPrint(a, "#!/bin/sh\ncat > \"$HOME/request\"\nprintf '%s' '{s}'\n", .{result});
    try cwd.writeFile(io, .{ .sub_path = fake, .flags = .{ .permissions = .fromMode(0o700) }, .data = script });
    var db = try Store.open(gpa, null);
    defer db.close();
    try db.createSession(1, 1, "/work/sail", "local/testing", .auto);
    const f = Fixture{ .a = a, .io = io, .env = &env, .db = db };
    try append(db, 1, .{ .user_msg = .{ .text = "Give port a separate column." } });
    try append(db, 2, .{ .user_msg = .{ .text = "Separate port from starboard in the table." } });
    try db.kvSetInt("meditation.cursor", 2);
    try db.kvSetText("meditation.last", "Meditation · 2 inputs\nNo changes.");
    const report = try f.cmd("reflect", null);
    try testing.expect(contains(report.text, rule));
    try testing.expect(!contains(report.text, "Use knots."));
    const request = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ tmp.path, "request" }), a, .limited(4096));
    try testing.expect(contains(request, "Global preferences"));
    try testing.expect(contains(request, "Use knots."));
    try testing.expect(!contains(request, "Unrelated project."));
    try testing.expect(contains(f.loaded("/work/sail"), rule));
    try testing.expect(!contains(f.loaded("/work/other"), rule));
    try testing.expect(contains((try f.cmd("why starboard", null)).text, "#2"));
    try testing.expect(contains((try f.cmd("history", null)).text, "Review preferences for meditation"));
    _ = try f.cmd("undo", null);
    try testing.expect(!contains(f.loaded("/work/sail"), rule));
    try testing.expect(contains((try f.cmd("reflect", null)).text, "No new messages"));
}

test "profile show follows the session cwd and active files without starting a repository" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.initFromProcess(gpa, io, "marlin-show-profile");
    defer tmp.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_CONFIG_HOME", tmp.path);
    var db = try Store.open(gpa, null);
    defer db.close();
    try db.createSession(1, 1, "/work/sail/src", "local/testing", .auto);
    const f = Fixture{ .a = a, .io = io, .env = &env, .db = db };
    const empty = try f.cmd("show", null);
    try testing.expect(contains(empty.text, "No handwritten preferences"));
    try testing.expect(contains(empty.text, "No learned preferences"));
    const cwd = std.Io.Dir.cwd();
    const root = try std.fs.path.join(a, &.{ tmp.path, "marlin" });
    try cwd.createDirPath(io, root);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ root, profile.file_name }), .data = "Global.\n## project: sail, boat\nIn sail.\n## project: other\nIn other." });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ root, profile.snapshot }), .data = "## project: sail\n- Learned sail.\n## project: other\n- Learned other." });
    const ticket: [32]u8 = @splat(1);
    const shown = try f.cmd("show", ticket);
    try testing.expect(!shown.changed);
    try testing.expectEqual(ticket, shown.ticket.?);
    try testing.expect(contains(shown.text, "Global."));
    try testing.expect(contains(shown.text, "In sail."));
    try testing.expect(contains(shown.text, "Learned sail."));
    try testing.expect(!contains(shown.text, "other"));
    try db.setSessionCwd(1, "/work/other");
    const moved = try f.cmd("show", null);
    try testing.expect(!contains(moved.text, "sail"));
    try testing.expect(contains(moved.text, "In other."));
    try testing.expect(contains(moved.text, "Learned other."));
    _ = try f.cmd("off", null);
    const off = try f.cmd("show", null);
    try testing.expect(contains(off.text, "In other."));
    try testing.expect(contains(off.text, "Learned preferences are off"));
    try testing.expect(!contains(off.text, "Learned other."));
    try testing.expectError(error.FileNotFound, cwd.access(io, try std.fs.path.join(a, &.{ root, "brain" }), .{}));
}
