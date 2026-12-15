//! SQLite keeps sources and review decisions local. Only reviewed or evidence-backed rules go
//! to the portable Git repo. The turn path reads an atomic export of main.
//! All allocations live in one command arena on a dedicated worker.
const std = @import("std");
const Io = std.Io;
const Store = @import("store.zig").Store;
const profile = @import("profile.zig");
const process = @import("process_io.zig");
const handles = @import("../core/session_handle.zig");
const credentials = @import("../core/credentials.zig");
const proto = @import("../core/proto.zig");
const meditation = @import("meditation.zig");

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn reply(sid: u64, text: []const u8) proto.ProfileResult {
    return .{ .sid = sid, .text = text };
}

const usage =
    \\ /meditate · /profile show · reflect · auto on|off · model [provider/id] · every <messages> <hours>
    \\ /profile pending · review · accept · reject · why [text] · history · undo · on · off
;
const disabled = "\n";
const prefix = "Review preferences for ";

fn readProfile(a: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(profile.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
}

fn write(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = @fromBackingInt(0o600),
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

const Repo = struct {
    a: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    env: std.process.Environ.Map,

    fn git(self: *Repo, args: []const []const u8, input: []const u8) ![]const u8 {
        const flags = [_][]const u8{
            "git",              "-c",                   "core.hooksPath=/dev/null",    "-c",                     "core.fsmonitor=false",
            "-c",               "commit.gpgSign=false", "-c",                          "maintenance.auto=false", "-c",
            "user.name=Marlin", "-c",                   "user.email=marlin@localhost",
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.a, &flags);
        try argv.appendSlice(self.a, args);
        const result = try process.run(self.a, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.dir },
            .environ_map = &self.env,
            .stdin = input,
            .timeout_ms = 5000,
            .stdout_limit = profile.max_bytes,
            .stderr_limit = 4096,
        });
        if (result.timed_out) return error.GitTimedOut;
        if (result.term != .exited or result.term.exited != 0) return error.GitFailed;
        return result.stdout;
    }

    fn line(self: *Repo, args: []const []const u8) ![]const u8 {
        return std.mem.trimEnd(u8, try self.git(args, ""), "\r\n");
    }

    fn open(self: *Repo, create: bool) !?[]const u8 {
        const cwd = Io.Dir.cwd();
        try self.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try self.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try self.env.put("GIT_NO_LAZY_FETCH", "1");
        try self.env.put("GIT_TERMINAL_PROMPT", "0");
        try self.env.put("GIT_ALLOW_PROTOCOL", "");
        try self.env.put("GIT_DIR", ".git");
        try self.env.put("GIT_WORK_TREE", ".");
        const stat = cwd.statFile(self.io, self.dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (!create) return null;
                try cwd.createDirPath(self.io, std.fs.path.dirname(self.dir).?);
                // Failed Git startup must leave first use retryable.
                var random: [12]u8 = undefined;
                self.io.random(&random);
                var temp = self.*;
                temp.dir = try std.fmt.allocPrint(self.a, "{s}-{x}", .{ self.dir, random });
                try cwd.createDir(self.io, temp.dir, @fromBackingInt(0o700));
                errdefer cwd.deleteTree(self.io, temp.dir) catch {};
                _ = try temp.line(&.{ "init", "-b", "main", "." });
                try write(self.io, try std.fs.path.join(self.a, &.{ temp.dir, profile.file_name }), "");
                _ = try temp.line(&.{ "add", "--", profile.file_name });
                _ = try temp.line(&.{ "commit", "-m", "Start reviewed profile" });
                const head = try temp.line(&.{ "rev-parse", "HEAD" });
                try cwd.renamePreserve(temp.dir, cwd, self.dir, self.io);
                return head;
            },
            else => return err,
        };
        if (stat.kind != .directory) return error.InvalidBrainDirectory;
        const dot = try std.fs.path.join(self.a, &.{ self.dir, ".git" });
        if ((try cwd.statFile(self.io, dot, .{ .follow_symlinks = false })).kind != .directory) return error.InvalidBrainDirectory;
        if (!eql(try self.line(&.{ "symbolic-ref", "HEAD" }), "refs/heads/main")) return error.CheckOutBrainMain;
        if ((try self.line(&.{ "status", "--porcelain", "--untracked-files=no" })).len != 0) return error.DirtyBrain;
        const head = try self.line(&.{ "rev-parse", "HEAD" });
        // mktree below builds exactly one file. Never drop other tracked files.
        const tree = try self.line(&.{ "ls-tree", head });
        if (!std.mem.startsWith(u8, tree, "100644 blob ") or !std.mem.endsWith(u8, tree, "\tprofile.md") or std.mem.indexOfScalar(u8, tree, '\n') != null) return error.ExpectedOnlyProfileMd;
        return head;
    }

    fn content(self: *Repo, rev: []const u8) ![]const u8 {
        const object = try std.mem.concat(self.a, u8, &.{ rev, ":profile.md" });
        const bytes = try self.git(&.{ "cat-file", "blob", object }, "");
        if (bytes.len > profile.max_bytes or !std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidProfile;
        return bytes;
    }

    // Build an immutable candidate without editing the user's checkout or
    // staging their files. Publish only by fast-forwarding from the reviewed base.
    fn commit(self: *Repo, base: []const u8, bytes: []const u8, message: []const u8) !void {
        if (bytes.len > profile.max_bytes) return error.ProfileTooLarge;
        const blob = std.mem.trimEnd(u8, try self.git(&.{ "hash-object", "-w", "--stdin" }, bytes), "\r\n");
        const entry = try std.fmt.allocPrint(self.a, "100644 blob {s}\tprofile.md\n", .{blob});
        const tree = std.mem.trimEnd(u8, try self.git(&.{"mktree"}, entry), "\r\n");
        const tip = try self.line(&.{ "commit-tree", tree, "-p", base, "-m", message });
        if (!eql(try self.line(&.{ "rev-parse", "HEAD" }), base)) return error.StaleReview;
        _ = try self.line(&.{ "merge", "--ff-only", "--no-edit", tip });
        if (!eql(try self.line(&.{ "rev-parse", "HEAD" }), tip)) return error.StaleReview;
    }
};

fn describe(a: std.mem.Allocator, item: Store.Preference) ![]const u8 {
    const handle = handles.full(item.sid);
    return std.fmt.allocPrint(a, "{s} · {s} · {d}× · latest in {s} #{d}\n{s}", .{
        item.scope, item.decision, item.count, handle[0..handles.default_len], item.seq, item.rule,
    });
}

pub fn run(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, store: Store, req: proto.ProfileRequest) !proto.ProfileResult {
    return runCancellable(a, io, env, store, req, null, null);
}

pub fn runCancellable(a: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, store: Store, req: proto.ProfileRequest, cancel: ?*std.atomic.Value(bool), native: ?@import("meditation_provider.zig").Native) !proto.ProfileResult {
    const dir = try credentials.configDir(a, env);
    const active = try std.fs.path.join(a, &.{ dir, profile.snapshot });
    const args = std.mem.trim(u8, req.args, " \t");
    const sid = req.sid;
    if (eql(args, "auto on") or eql(args, "auto off")) {
        const enabled = eql(args, "auto on");
        try store.kvSetInt("meditation.auto", @intFromBool(enabled));
        return reply(sid, if (enabled) "Automatic meditation on. The model receives eligible messages and relevant profile sections across this host." else "Automatic meditation off.");
    }
    if (eql(args, "model")) return reply(sid, try meditation.model(a, store));
    if (std.mem.startsWith(u8, args, "model ")) {
        const name = args[6..];
        if (!meditation.validModel(name)) return reply(sid, "Use /profile model to choose a provider/model.");
        if (native) |provider| _ = try provider.ep;
        try store.kvSetText("meditation.model", name);
        return reply(sid, try std.mem.concat(a, u8, &.{ "Meditation model · ", name }));
    }
    if (std.mem.startsWith(u8, args, "every ")) {
        const hint = "Use /profile every <messages 1–100> <hours 1–720>.";
        var it = std.mem.tokenizeScalar(u8, args[6..], ' ');
        const count = std.fmt.parseInt(u8, it.next() orelse "", 10) catch return reply(sid, hint);
        const hours = std.fmt.parseInt(u16, it.next() orelse "", 10) catch return reply(sid, hint);
        if (count == 0 or count > 100 or hours == 0 or hours > 720 or it.next() != null) return reply(sid, hint);
        try store.kvSetInt("meditation.count", count);
        try store.kvSetInt("meditation.hours", hours);
        return reply(sid, try std.fmt.allocPrint(a, "Meditate after {d} messages or {d}h with new input.", .{ count, hours }));
    }
    if (eql(args, "off")) {
        try write(io, active, disabled);
        try store.kvSetInt("meditation.paused", 1);
        return reply(sid, "Learned preferences off. History and handwritten preferences are unchanged.");
    }
    const current = try readProfile(a, io, active);
    const off = eql(current, disabled);
    if (eql(args, "show")) {
        const session = try store.getSession(sid);
        defer store.freeSession(session);
        const manual = try readProfile(a, io, try std.fs.path.join(a, &.{ dir, profile.file_name }));
        const handwritten = std.mem.trim(u8, try profile.select(a, manual, session.cwd), " \t\r\n");
        const learned = std.mem.trim(u8, try profile.select(a, current, session.cwd), " \t\r\n");
        return .{
            .sid = sid,
            .ticket = req.ticket,
            .text = try std.fmt.allocPrint(a, "# Handwritten preferences\n\n{s}\n\n# Learned preferences\n\n{s}", .{
                if (handwritten.len == 0) "No handwritten preferences for this project." else handwritten,
                if (off) "Learned preferences are off." else if (learned.len == 0) "No learned preferences for this project." else learned,
            }),
        };
    }
    if (args.len == 0) {
        const auto = try store.meditationEnabled();
        const count = try store.kvGetInt("meditation.count");
        const hours = try store.kvGetInt("meditation.hours");
        const last = try store.kvGetText("meditation.last");
        defer if (last) |v| store.gpa.free(v);
        return reply(sid, try std.fmt.allocPrint(a, "Learned preferences {s} · {s}/brain\n{s} · auto {s} · {d} messages or {d}h\n{s}\n{s}", .{
            if (off) @as([]const u8, "off") else if (current.len == 0) "empty" else "on", dir,                          try meditation.model(a, store),
            if (!auto) @as([]const u8, "off") else if (off) "paused" else "on",           if (count > 0) count else 50, if (hours > 0) hours else 24,
            last orelse "No meditation yet.",                                             usage,
        }));
    }
    var repo = Repo{ .a = a, .io = io, .dir = try std.fs.path.join(a, &.{ dir, "brain" }), .env = .init(a) };
    try repo.env.put("PATH", env.get("PATH") orelse "/usr/bin:/bin");
    if (eql(args, "reflect")) {
        if (off) return reply(sid, "Meditation paused. Use /profile on to resume.");
        const head = try repo.open(false);
        // The fixed-rule version could consume every message without creating
        // a profile. Give that evidence one bounded pass with discovery.
        const cursor = try store.kvGetInt("meditation.cursor");
        const revisit = head == null and cursor > 0 and try store.kvGetInt("meditation.discovery") == 0;
        const batch = try store.meditationBatchAfter(a, if (revisit) @max(0, cursor - 100) else cursor);
        if (batch.len == 0) return reply(sid, "No new messages to meditate on.");
        const before = if (head) |base| try repo.content(base) else "";
        if (!eql(current, before)) return error.ProfileChanged;
        const handwritten = try readProfile(a, io, try std.fs.path.join(a, &.{ dir, profile.file_name }));
        const plan = try meditation.reflect(a, io, env, try meditation.model(a, store), batch, before, handwritten, cancel, native);
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (!eql(before, plan.snapshot)) {
            // Never bring a change made during the model call into the export.
            const base = try repo.open(true) orelse return error.StaleReview;
            if (head) |original| {
                if (!eql(original, base)) return error.ProfileChanged;
            } else if ((try repo.content(base)).len != 0) return error.ProfileChanged;
            try repo.commit(base, plan.snapshot, prefix ++ "meditation");
            write(io, active, plan.snapshot) catch return error.ExportFailed;
        }
        try store.finishMeditation(@max(cursor, batch[batch.len - 1].seq), plan.sources);
        const note = try std.fmt.allocPrint(a, "Meditation · {d} inputs\n{s}", .{ batch.len, plan.summary });
        try store.kvSetText("meditation.last", note);
        return .{ .sid = sid, .text = note, .changed = plan.changes.len != 0 };
    }
    if (eql(args, "on") or eql(args, "history") or eql(args, "undo")) {
        const base = try repo.open(false) orelse {
            if (eql(args, "on")) {
                if (off) try write(io, active, "");
                try store.kvSetInt("meditation.paused", 0);
            }
            return reply(sid, if (eql(args, "on")) "Learned preferences on. No preferences learned yet." else "No learned preferences yet. History starts with the first saved preference.");
        };
        if (eql(args, "history")) return reply(sid, try repo.line(&.{ "log", "-20", "--format=%cs  %s", "--no-color" }));
        if (eql(args, "on")) {
            try write(io, active, try repo.content(base));
            try store.kvSetInt("meditation.paused", 0);
            return reply(sid, "Loaded the committed profile from main.");
        }
        if (!off and !eql(current, try repo.content(base))) return error.ProfileChanged;
        if (!std.mem.startsWith(u8, try repo.line(&.{ "log", "-1", "--format=%s", base }), prefix)) return reply(sid, "The last commit isn't a Marlin preference. Nothing undone.");
        const previous = try repo.content(try std.mem.concat(a, u8, &.{ base, "^" }));
        try repo.commit(base, previous, "Undo last reviewed preference");
        if (!off) write(io, active, previous) catch return error.ExportFailed;
        return reply(sid, "Undid the last preference in a new commit.");
    }
    const why = eql(args, "why") or std.mem.startsWith(u8, args, "why ");
    const reflect = eql(args, "review");
    const accept = eql(args, "accept");
    const reject = eql(args, "reject");
    if (!why and !reflect and !accept and !reject and !eql(args, "pending")) return reply(sid, usage);
    if ((accept or reject) and req.ticket == null) return error.ReflectFirst;
    const filter = if (why and args.len > 4) args[4..] else "";
    const rows = try store.preferences(a, why, filter);
    const learned = if (why) try store.meditationWhy(a, filter) else "";
    if (rows.len == 0 and learned.len == 0) return reply(sid, if (why) "No local evidence matches." else "No pending preferences.");
    if (why or eql(args, "pending")) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, learned);
        for (rows) |row| {
            if (out.items.len > 0) try out.appendSlice(a, "\n\n");
            try out.appendSlice(a, try describe(a, row));
        }
        return reply(sid, out.items);
    }
    const item = rows[0];
    const head = try repo.open(false);
    const before = if (head) |base| try repo.content(base) else "";
    const addition = try std.fmt.allocPrint(a, "## project: {s}\n- {s}\n", .{ item.scope, item.rule });
    const after = try std.mem.concat(a, u8, &.{ before, if (before.len == 0) @as([]const u8, "") else "\n", addition });
    var ticket: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try std.mem.concat(a, u8, &.{ head orelse "", "\x00", after }), &ticket, .{});
    if (reflect) return .{ .sid = sid, .ticket = ticket, .text = try std.fmt.allocPrint(a, "{s}\n\nprofile.md\n+ ## project: {s}\n+ - {s}\n\n/profile accept · /profile reject", .{ try describe(a, item), item.scope, item.rule }) };
    if (!std.mem.eql(u8, &ticket, &req.ticket.?)) return error.StaleReview;
    if (reject) {
        try store.reviewPreference(item, "rejected");
        return reply(sid, "Rejected. Matching evidence will stay out of pending.");
    }
    // Never implicitly import unrelated changes made by another machine.
    if (!off and !eql(current, before)) return error.ProfileChanged;
    if (std.mem.indexOf(u8, before, addition) == null) {
        const base = head orelse (try repo.open(true)).?;
        try repo.commit(base, after, try std.mem.concat(a, u8, &.{ prefix, item.scope }));
        if (!off) write(io, active, after) catch return error.ExportFailed;
    }
    try store.reviewPreference(item, "accepted");
    return reply(sid, if (off) "Committed. Learned preferences remain off." else "Accepted. The next matching turn will use the rule.");
}
