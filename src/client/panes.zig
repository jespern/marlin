//! Window geometry. A leaf is a view of a durable tab. The split tree
//! belongs to this terminal, so even two clients of one daemon can differ.
const std = @import("std");
const Host = @import("tui.zig").Host;
const Allocator = std.mem.Allocator;

pub const Axis = enum { columns, rows };
pub const Target = struct {
    host: *Host,
    sid: u64,
    // Local shell request ids are stable from before the open reply.
    local: ?u64 = null,

    pub fn current(h: *Host) Target {
        if (h.app.local.standalone()) return .{ .host = h, .sid = 0, .local = h.app.local.state.?.request_id };
        return .{ .host = h, .sid = h.app.view.sid };
    }
};
pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    pub fn length(r: Rect, axis: Axis) u16 {
        return if (axis == .columns) r.w else r.h;
    }
    fn start(r: Rect, axis: Axis) u16 {
        return if (axis == .columns) r.x else r.y;
    }
    fn slice(r: Rect, axis: Axis, offset: u16, len: u16) Rect {
        var out = r;
        if (axis == .columns) {
            out.x += offset;
            out.w = len;
        } else {
            out.y += offset;
            out.h = len;
        }
        return out;
    }
};
pub const Split = struct { axis: Axis, ratio: u16 = 500, a: usize, b: usize };
pub const Node = struct {
    parent: ?usize = null,
    rect: Rect = .{},
    divider: Rect = .{},
    target: ?Target = null,
    split: ?Split = null,
    fn used(n: Node) bool {
        return n.target != null or n.split != null;
    }
};

pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,
    root: usize = 0,
    focus: usize = 0,
    previous: ?usize = null,
    zoom: bool = false,
    compact: bool = false,
    drag: ?usize = null,

    pub fn deinit(t: *Tree, gpa: Allocator) void {
        t.nodes.deinit(gpa);
        t.* = .{};
    }
    pub fn active(t: *const Tree) bool {
        return t.nodes.items.len != 0;
    }
    pub fn at(t: *const Tree, i: usize) *Node {
        return &t.nodes.items[i];
    }
    pub fn find(t: *const Tree, target: Target) ?usize {
        for (t.nodes.items, 0..) |n, i| if (n.target) |p| {
            if (std.meta.eql(p, target)) return i;
        };
        return null;
    }
    pub fn select(t: *Tree, i: usize) void {
        if (i == t.focus) return;
        t.previous = t.focus;
        t.focus = i;
    }
    fn add(t: *Tree, n: Node) usize {
        for (t.nodes.items, 0..) |*slot, i| if (!slot.used()) {
            slot.* = n;
            return i;
        };
        t.nodes.appendAssumeCapacity(n);
        return t.nodes.items.len - 1;
    }
    fn replace(t: *Tree, parent: ?usize, old: usize, new: usize) void {
        if (parent) |p| {
            const s = &t.at(p).split.?;
            if (s.a == old) s.a = new else s.b = new;
        } else t.root = new;
        t.at(new).parent = parent;
    }
    fn join(t: *Tree, base: usize, other: usize, axis: Axis, before: bool) void {
        const p = t.at(base).parent;
        const branch = t.add(.{ .split = .{ .axis = axis, .a = if (before) other else base, .b = if (before) base else other } });
        t.replace(p, base, branch);
        t.at(base).parent = branch;
        t.at(other).parent = branch;
    }
    pub fn divide(t: *Tree, gpa: Allocator, old: Target, new: Target, axis: Axis) !void {
        try t.nodes.ensureUnusedCapacity(gpa, 3);
        if (!t.active()) t.root = t.add(.{ .target = old });
        const i = t.add(.{ .target = new });
        t.join(t.focus, i, axis, false);
        t.select(i);
        t.zoom = false;
    }
    fn unlink(t: *Tree, i: usize) usize {
        const p = t.at(i).parent.?;
        const s = t.at(p).split.?;
        const sibling = if (s.a == i) s.b else s.a;
        t.replace(t.at(p).parent, p, sibling);
        t.at(p).* = .{};
        t.at(i).parent = null;
        t.drag = null;
        return sibling;
    }
    pub fn remove(t: *Tree, i: usize) void {
        var next = t.unlink(i);
        while (t.at(next).split) |s| next = s.a;
        t.at(i).* = .{};
        if (t.previous == i) t.previous = null;
        if (i == t.focus) t.focus = t.previous orelse next;
        t.previous = null;
        if (t.at(t.root).target != null) t.zoom = false;
    }
    pub fn move(t: *Tree, axis: Axis, before: bool) void {
        _ = t.unlink(t.focus);
        t.join(t.root, t.focus, axis, before);
        t.zoom = false;
    }
    pub fn equalize(t: *Tree) void {
        _ = t.balance(t.root);
    }
    const Span = struct { cols: usize = 1, rows: usize = 1 };
    fn balance(t: *Tree, i: usize) Span {
        const n = t.at(i);
        const s = if (n.split) |*value| value else return .{};
        const a = t.balance(s.a);
        const b = t.balance(s.b);
        const cols = s.axis == .columns;
        const first = if (cols) a.cols else a.rows;
        const total = first + if (cols) b.cols else b.rows;
        s.ratio = @intCast(std.math.clamp((first * 1000 + total / 2) / total, 1, 999));
        return .{ .cols = if (cols) total else @max(a.cols, b.cols), .rows = if (cols) @max(a.rows, b.rows) else total };
    }
    pub fn cycle(t: *const Tree) usize {
        var i = t.focus;
        while (t.at(i).parent) |p| {
            const s = t.at(p).split.?;
            if (s.a == i) {
                i = s.b;
                break;
            }
            i = p;
        }
        while (t.at(i).split) |s| i = s.a;
        return i;
    }
    pub fn neighbor(t: *const Tree, axis: Axis, before: bool) ?usize {
        const r = t.at(t.focus).rect;
        const orth: Axis = if (axis == .columns) .rows else .columns;
        var best: ?usize = null;
        var overlap: u16 = 0;
        for (t.nodes.items, 0..) |n, i| {
            if (n.target == null or i == t.focus) continue;
            const a = if (before) n.rect else r;
            const b = if (before) r else n.rect;
            if (@as(u32, a.start(axis)) + a.length(axis) + 1 != b.start(axis)) continue;
            const common = @min(a.start(orth) + a.length(orth), b.start(orth) + b.length(orth)) -| @max(a.start(orth), b.start(orth));
            if (common > overlap) {
                best = i;
                overlap = common;
            }
        }
        return best;
    }
    pub fn resize(t: *Tree, axis: Axis, delta: i32) void {
        var child = t.focus;
        while (t.at(child).parent) |p| {
            const n = t.at(p);
            const s = n.split.?;
            if (s.axis == axis) return t.adjust(p, @as(i32, n.divider.start(axis)) + if (s.a == child) delta else -delta);
            child = p;
        }
    }
    pub fn adjust(t: *Tree, i: usize, pos: i32) void {
        const n = t.at(i);
        const s = &n.split.?;
        const len: i32 = n.rect.length(s.axis) -| 1;
        if (len == 0) return;
        s.ratio = @intCast(std.math.clamp(@divTrunc((pos - n.rect.start(s.axis)) * 1000 + @divTrunc(len, 2), len), 1, 999));
    }
    pub fn layout(t: *Tree, area: Rect) void {
        const min = t.measure(t.root);
        t.compact = area.w < min.w or area.h < min.h;
        if (!t.compact) t.place(t.root, area);
    }
    pub fn visible(t: *const Tree, i: usize, area: Rect) ?Rect {
        if (!t.at(i).used()) return null;
        if (t.zoom or t.compact) return if (i == t.focus) area else null;
        return t.at(i).rect;
    }
    // Temporarily use rect for subtree minima. A narrow terminal shows
    // one leaf, preserving every ratio for when the terminal grows again.
    fn measure(t: *Tree, i: usize) Rect {
        const n = t.at(i);
        n.rect = .{ .w = 20, .h = 6 };
        if (n.split) |s| {
            const a = t.measure(s.a);
            const b = t.measure(s.b);
            n.rect = .{
                .w = if (s.axis == .columns) a.w +| b.w +| 1 else @max(a.w, b.w),
                .h = if (s.axis == .rows) a.h +| b.h +| 1 else @max(a.h, b.h),
            };
        }
        return n.rect;
    }
    fn place(t: *Tree, i: usize, area: Rect) void {
        const n = t.at(i);
        n.rect = area;
        const s = n.split orelse return;
        const len = area.length(s.axis) - 1;
        const first: u16 = @intCast(std.math.clamp((@as(u32, len) * s.ratio + 500) / 1000, t.at(s.a).rect.length(s.axis), len - t.at(s.b).rect.length(s.axis)));
        n.divider = area.slice(s.axis, first, 1);
        t.place(s.a, area.slice(s.axis, 0, first));
        t.place(s.b, area.slice(s.axis, first + 1, len - first));
    }
};
