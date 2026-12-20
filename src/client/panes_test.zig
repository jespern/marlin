const std = @import("std");
const panes = @import("panes.zig");
const expect = std.testing.expect;
test {
    std.testing.refAllDecls(panes);
}
test "nested windows retain sizes, directional focus and order across narrow screens" {
    const gpa = std.testing.allocator;
    var t = panes.Tree{};
    defer t.deinit(gpa);
    const host = try gpa.create(@import("tui.zig").Host);
    defer gpa.destroy(host);
    const a = panes.Target{ .host = host, .sid = 1 };
    const b = panes.Target{ .host = host, .sid = 2 };
    const c = panes.Target{ .host = host, .sid = 3 };
    try t.divide(gpa, a, b, .columns);
    try t.divide(gpa, b, c, .rows);
    const area = panes.Rect{ .w = 121, .h = 31 };
    t.layout(area);
    try expect(t.at(t.focus).rect.h == 15);
    try expect(t.neighbor(.rows, true) == t.find(b));
    try expect(t.neighbor(.columns, true) == t.find(a));
    try expect(t.cycle() == t.find(a));
    t.resize(.columns, 4);
    t.layout(.{ .w = 35, .h = 15 });
    try expect(t.compact);
    t.layout(area);
    try expect(t.at(t.focus).rect.w == 64);
    t.move(.columns, true);
    t.layout(area);
    try expect(t.at(t.focus).rect.x == 0 and t.at(t.focus).rect.h == 31);
    const removed = t.focus;
    t.remove(removed);
    try expect(t.visible(removed, area) == null);
    t.layout(area);
    try expect(t.find(c) == null and t.find(a) != null and t.find(b) != null);
}

test "random window edits tile every cell exactly once, including reused slots" {
    const gpa = std.testing.allocator;
    const host = try gpa.create(@import("tui.zig").Host);
    defer gpa.destroy(host);
    var t = panes.Tree{};
    defer t.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(0x5f117);
    const random = prng.random();
    var count: usize = 2;
    try t.divide(gpa, .{ .host = host, .sid = 1 }, .{ .host = host, .sid = 2 }, .columns);
    for (0..1500) |step| {
        const axis: panes.Axis = if (random.boolean()) .rows else .columns;
        switch (random.uintLessThan(u8, 6)) {
            0 => if (count < 15) {
                try t.divide(gpa, t.at(t.focus).target.?, .{ .host = host, .sid = step + 3 }, axis);
                count += 1;
            },
            1 => if (count > 2) {
                t.remove(t.focus);
                count -= 1;
            },
            2 => t.move(axis, random.boolean()),
            3 => t.resize(axis, random.intRangeAtMost(i32, -200, 200)),
            4 => t.equalize(),
            else => t.select(t.cycle()),
        }
        const area = panes.Rect{ .w = random.intRangeAtMost(u16, 20, 500), .h = random.intRangeAtMost(u16, 5, 130) };
        t.layout(area);
        var covered: usize = 0;
        var leaves: usize = 0;
        for (t.nodes.items, 0..) |n, i| {
            if (n.target != null) leaves += 1;
            const rect = t.visible(i, area) orelse continue;
            const r = if (n.split != null) n.divider else rect;
            try expect(r.x + r.w <= area.w and r.y + r.h <= area.h);
            covered += @as(usize, r.w) * r.h;
        }
        try expect(t.at(t.focus).target != null and leaves == count);
        try expect(covered == @as(usize, area.w) * area.h);
    }
}
