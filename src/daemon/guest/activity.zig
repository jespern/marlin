//! Ephemeral activity tree shared by delegated guest adapters.

const std = @import("std");
const Io = std.Io;
const proto = @import("../../core/proto.zig");

pub const max_output_bytes: usize = 64 * 1024;
pub const max_items: usize = 64;
pub const max_short_field_bytes: usize = 256;
pub const max_detail_field_bytes: usize = 1024;

fn clipUtf8(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    var n = max_len;
    while (n > 0 and (s[n] & 0xc0) == 0x80) n -= 1;
    return s[0..n];
}

pub const PublishFn = *const fn (?*anyopaque, []const proto.GuestActivity) void;

const Owned = struct {
    id: []u8,
    parent_id: []u8,
    kind: proto.GuestActivityKind,
    name: []u8,
    detail: []u8,
    model: []u8,
    output: []u8,
    started_at_ms: i64,

    fn deinit(self: Owned, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.parent_id);
        gpa.free(self.name);
        gpa.free(self.detail);
        gpa.free(self.model);
        gpa.free(self.output);
    }
};

pub const Tracker = struct {
    gpa: std.mem.Allocator,
    callback: ?PublishFn,
    ctx: ?*anyopaque,
    items: std.ArrayList(Owned) = .empty,
    /// The callback set aside while muted (a journal replay).
    muted: ?PublishFn = null,
    /// Set when another thread shares the tree (a tail.Tailer adding live
    /// output): every public method then holds mutex.
    io: ?Io = null,
    mutex: Io.Mutex = .init,

    fn lock(self: *Tracker) void {
        if (self.io) |io| self.mutex.lockUncancelable(io);
    }

    fn unlock(self: *Tracker) void {
        if (self.io) |io| self.mutex.unlock(io);
    }

    pub fn init(gpa: std.mem.Allocator, callback: ?PublishFn, ctx: ?*anyopaque) Tracker {
        return .{ .gpa = gpa, .callback = callback, .ctx = ctx };
    }

    /// Build the tree without publishing it (replaying a journal).
    pub fn mute(self: *Tracker) void {
        self.lock();
        defer self.unlock();
        if (self.callback) |cb| self.muted = cb;
        self.callback = null;
    }

    /// Publish again, starting with the tree as it stands.
    pub fn unmute(self: *Tracker) void {
        self.lock();
        defer self.unlock();
        if (self.muted) |cb| self.callback = cb;
        self.muted = null;
        self.publish();
    }

    pub fn deinit(self: *Tracker) void {
        self.lock();
        defer self.unlock();
        if (self.items.items.len > 0) {
            self.clearItems();
            self.publish();
        }
        self.items.deinit(self.gpa);
    }

    pub fn start(
        self: *Tracker,
        id: []const u8,
        parent_id: []const u8,
        kind: proto.GuestActivityKind,
        name: []const u8,
        detail: []const u8,
        started_at_ms: i64,
    ) !void {
        self.lock();
        defer self.unlock();
        if (id.len == 0) return;
        const c_id = clipUtf8(id, max_short_field_bytes);
        const c_parent = clipUtf8(parent_id, max_short_field_bytes);
        const c_name = clipUtf8(name, max_short_field_bytes);
        const c_detail = clipUtf8(detail, max_detail_field_bytes);
        for (self.items.items) |*item| if (std.mem.eql(u8, item.id, c_id)) {
            const new_parent = try self.gpa.dupe(u8, c_parent);
            errdefer self.gpa.free(new_parent);
            const new_name = try self.gpa.dupe(u8, c_name);
            errdefer self.gpa.free(new_name);
            const new_detail = try self.gpa.dupe(u8, c_detail);
            self.gpa.free(item.parent_id);
            self.gpa.free(item.name);
            self.gpa.free(item.detail);
            item.parent_id = new_parent;
            item.name = new_name;
            item.detail = new_detail;
            item.kind = kind;
            self.publish();
            return;
        };
        const owned_id = try self.gpa.dupe(u8, c_id);
        errdefer self.gpa.free(owned_id);
        const owned_parent = try self.gpa.dupe(u8, c_parent);
        errdefer self.gpa.free(owned_parent);
        const owned_name = try self.gpa.dupe(u8, c_name);
        errdefer self.gpa.free(owned_name);
        const owned_detail = try self.gpa.dupe(u8, c_detail);
        errdefer self.gpa.free(owned_detail);
        const owned_model = try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(owned_model);
        const owned_output = try self.gpa.dupe(u8, "");
        errdefer self.gpa.free(owned_output);
        const owned = Owned{
            .id = owned_id,
            .parent_id = owned_parent,
            .kind = kind,
            .name = owned_name,
            .detail = owned_detail,
            .model = owned_model,
            .output = owned_output,
            .started_at_ms = started_at_ms,
        };
        if (self.items.items.len >= max_items) {
            self.items.orderedRemove(0).deinit(self.gpa);
        }
        try self.items.append(self.gpa, owned);
        self.publish();
    }

    /// Append output to an active node while keeping activity snapshots
    /// bounded. When the cap is crossed, retain the newest bytes.
    pub fn appendOutput(self: *Tracker, id: []const u8, bytes: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (id.len == 0 or bytes.len == 0) return;
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            const keep_old = @min(item.output.len, max_output_bytes -| @min(bytes.len, max_output_bytes));
            const keep_new = @min(bytes.len, max_output_bytes);
            const replacement = try self.gpa.alloc(u8, keep_old + keep_new);
            if (keep_old > 0)
                @memcpy(replacement[0..keep_old], item.output[item.output.len - keep_old ..]);
            if (keep_new > 0)
                @memcpy(replacement[keep_old..], bytes[bytes.len - keep_new ..]);
            self.gpa.free(item.output);
            item.output = replacement;
            self.publish();
            return;
        }
    }

    /// Record the model a node runs on. Unknown ids and repeats are no-ops,
    /// so adapters may report it on every message.
    pub fn setModel(self: *Tracker, id: []const u8, model: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (id.len == 0 or model.len == 0) return;
        const c_id = clipUtf8(id, max_short_field_bytes);
        const c_model = clipUtf8(model, max_short_field_bytes);
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, c_id)) continue;
            if (std.mem.eql(u8, item.model, c_model)) return;
            const replacement = try self.gpa.dupe(u8, c_model);
            self.gpa.free(item.model);
            item.model = replacement;
            self.publish();
            return;
        }
    }

    pub fn isNested(self: *Tracker, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return item.parent_id.len > 0;
        }
        return false;
    }

    pub fn contains(self: *Tracker, id: []const u8) bool {
        self.lock();
        defer self.unlock();
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return true;
        }
        return false;
    }

    pub fn finish(self: *Tracker, id: []const u8) void {
        self.lock();
        defer self.unlock();
        var removed = false;
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            const item = self.items.items[i];
            if (!std.mem.eql(u8, item.id, id) and !descendsFrom(self.items.items, item.parent_id, id)) continue;
            self.items.orderedRemove(i).deinit(self.gpa);
            removed = true;
        }
        if (removed) self.publish();
    }

    pub fn clearKind(self: *Tracker, kind: proto.GuestActivityKind) void {
        self.lock();
        defer self.unlock();
        var changed = false;
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            if (self.items.items[i].kind != kind) continue;
            self.items.orderedRemove(i).deinit(self.gpa);
            changed = true;
        }
        if (changed) self.publish();
    }

    fn clearItems(self: *Tracker) void {
        for (self.items.items) |item| item.deinit(self.gpa);
        self.items.clearRetainingCapacity();
    }

    fn publish(self: *Tracker) void {
        const callback = self.callback orelse return;
        var snapshot: std.ArrayList(proto.GuestActivity) = .empty;
        defer snapshot.deinit(self.gpa);
        snapshot.ensureTotalCapacity(self.gpa, self.items.items.len) catch return;
        for (self.items.items) |item| snapshot.appendAssumeCapacity(.{
            .id = item.id,
            .parent_id = item.parent_id,
            .kind = item.kind,
            .name = item.name,
            .detail = item.detail,
            .model = item.model,
            .output = item.output,
            .started_at_ms = item.started_at_ms,
        });
        callback(self.ctx, snapshot.items);
    }
};

fn descendsFrom(items: []const Owned, parent_id: []const u8, ancestor_id: []const u8) bool {
    var cursor = parent_id;
    var depth: usize = 0;
    while (cursor.len > 0 and depth < items.len) : (depth += 1) {
        if (std.mem.eql(u8, cursor, ancestor_id)) return true;
        var next: []const u8 = "";
        for (items) |item| if (std.mem.eql(u8, item.id, cursor)) {
            next = item.parent_id;
            break;
        };
        cursor = next;
    }
    return false;
}

test "finishing an agent removes its active descendants" {
    var seen: usize = 99;
    const Sink = struct {
        fn publish(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* = items.len;
        }
    };
    var tracker = Tracker.init(std.testing.allocator, Sink.publish, &seen);
    defer tracker.deinit();
    try tracker.start("agent", "", .agent, "Agent", "inspect", 1);
    try tracker.start("tool", "agent", .tool, "Bash", "tests", 2);
    try std.testing.expectEqual(@as(usize, 2), seen);
    tracker.finish("agent");
    try std.testing.expectEqual(@as(usize, 0), seen);
}

test "activity output is appended and bounded to its newest bytes" {
    var last: [16]u8 = undefined;
    var last_len: usize = 0;
    const Sink = struct {
        fn publish(ctx: ?*anyopaque, items: []const proto.GuestActivity) void {
            const state: *struct { buf: *[16]u8, len: *usize } = @ptrCast(@alignCast(ctx.?));
            if (items.len == 0) return;
            state.len.* = @min(state.buf.len, items[0].output.len);
            @memcpy(state.buf[0..state.len.*], items[0].output[items[0].output.len - state.len.* ..]);
        }
    };
    var state = .{ .buf = &last, .len = &last_len };
    var tracker = Tracker.init(std.testing.allocator, Sink.publish, &state);
    defer tracker.deinit();
    try tracker.start("p", "", .process, "Bash", "echo", 1);
    try tracker.appendOutput("p", "hello ");
    try tracker.appendOutput("p", "world");
    try std.testing.expectEqualStrings("hello world", last[0..last_len]);

    const oversized = try std.testing.allocator.alloc(u8, max_output_bytes + 8);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');
    @memcpy(oversized[oversized.len - 4 ..], "tail");
    try tracker.appendOutput("p", oversized);
    try std.testing.expectEqualStrings("xxxxxxxxxxxx", last[0..12]);
    try std.testing.expectEqualStrings("tail", last[12..16]);
}

test "activity tracker caps item count and field lengths" {
    var tracker = Tracker.init(std.testing.allocator, null, null);
    defer tracker.deinit();
    var id_buf: [16]u8 = undefined;
    for (0..max_items + 20) |i| {
        const id = try std.fmt.bufPrint(&id_buf, "item-{d}", .{i});
        try tracker.start(id, "", .tool, "Bash", "detail", @intCast(i));
    }
    try std.testing.expectEqual(max_items, tracker.items.items.len);

    const huge = try std.testing.allocator.alloc(u8, max_detail_field_bytes + 500);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'z');
    try tracker.start(huge, "", .tool, huge, huge, 999);
    const newest = tracker.items.items[tracker.items.items.len - 1];
    try std.testing.expectEqual(max_short_field_bytes, newest.id.len);
    try std.testing.expectEqual(max_short_field_bytes, newest.name.len);
    try std.testing.expectEqual(max_detail_field_bytes, newest.detail.len);
}
