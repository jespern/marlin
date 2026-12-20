//! Last focused tabs and named client layouts. The daemon owns transcripts, drafts and tab order.
//! The client owns host order, selection and the scroll position of each view.
const std = @import("std");
const tui = @import("tui.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const panes = @import("panes.zig");
const ui = @import("pane_ui.zig");

// Preorder avoids persisting runtime pointers, indices or shell commands.
pub const Window = union(enum) {
    branch: struct { axis: panes.Axis, ratio: u16 },
    leaf: struct { host: []const u8, sid: u64, shell: ?Shell = null, focused: bool },
};
fn serialize(t: *const panes.Tree, i: usize, a: Allocator, out: *std.ArrayList(Window)) !void {
    const n = t.at(i);
    if (n.split) |s| {
        try out.append(a, .{ .branch = .{ .axis = s.axis, .ratio = s.ratio } });
        try serialize(t, s.a, a, out);
        try serialize(t, s.b, a, out);
        return;
    }
    const p = n.target.?;
    var saved: ?Shell = null;
    if (p.local) |request| {
        const tabs = &p.host.app.local;
        const state = tabs.byRequest(request) orelse return error.WorkspaceIncomplete;
        for (tabs.catalog) |info| if (info.shell_id == state.shell_id) {
            saved = .{ .id = info.shell_id, .created_at_ms = info.created_at_ms };
            break;
        };
        if (saved == null) return error.WorkspaceIncomplete;
    }
    try out.append(a, .{ .leaf = .{ .host = p.host.name(), .sid = p.sid, .shell = saved, .focused = t.focus == i } });
}
fn parseNode(ws: *tui.Workspace, t: *panes.Tree, items: []const Window, parent: ?usize, depth: usize) !usize {
    const i = t.nodes.items.len;
    if (i >= items.len or depth > 256) return error.InvalidWorkspace;
    const n = try t.nodes.addOne(ws.gpa);
    n.* = .{ .parent = parent };
    switch (items[i]) {
        .branch => |b| {
            if (b.ratio == 0 or b.ratio >= 1000) return error.InvalidWorkspace;
            const left = try parseNode(ws, t, items, i, depth + 1);
            const right = try parseNode(ws, t, items, i, depth + 1);
            t.at(i).split = .{ .axis = b.axis, .ratio = b.ratio, .a = left, .b = right };
        },
        .leaf => |l| {
            const h = ws.find(l.host) orelse return error.MissingHost;
            const app = &h.app;
            var p = panes.Target{ .host = h, .sid = l.sid };
            if (l.shell) |s| {
                const tabs = &app.local;
                for (tabs.catalog) |info| {
                    if (info.shell_id != s.id or info.created_at_ms != s.created_at_ms) continue;
                    try tabs.park(app);
                    tabs.select(app, s.id);
                    p.local = (tabs.state orelse return error.MissingShell).request_id;
                    try tabs.park(app);
                    break;
                } else return error.MissingShell;
            } else if (l.sid == 0 or (app.view.sid != l.sid and app.sessionSummary(l.sid) == null)) return error.MissingSession;
            if (t.find(p) != null) return error.InvalidWorkspace;
            n.target = p;
            if (l.focused) t.focus = i;
        },
    }
    return i;
}
fn loadTree(app: *tui.App, layout: Layout) !void {
    const ws = app.host.?.workspace;
    const t = &ws.panes;
    if (layout.windows.len < 3) return error.InvalidWorkspace;
    ui.only(app);
    errdefer {
        for (ws.hosts.items) |h| while (h.app.local.parked.pop()) |s| s.destroy();
        t.deinit(ws.gpa);
    }
    _ = try parseNode(ws, t, layout.windows, null, 0);
    if (t.nodes.items.len != layout.windows.len or t.at(t.focus).target == null) return error.InvalidWorkspace;
    // Each host keeps one active session. Load its other visible views
    // through the ordinary subscription path before restoring keyboard focus.
    for (t.nodes.items) |n| if (n.target) |p| {
        if (p.local != null) continue;
        const owner = &p.host.app;
        try ui.subscribeBeside(owner, p.sid);
    };
    ui.focus(app, t.focus);
    t.zoom = layout.zoom;
}

pub const Shell = struct { id: u64, created_at_ms: i64 };
pub const Position = struct { sid: u64, rows: usize };
pub const Selection = struct {
    name: []const u8,
    sid: u64,
    positions: []const Position = &.{},
};
pub const Layout = struct {
    version: u8 = 1,
    windows: []const Window = &.{},
    zoom: bool = false,
    active: []const u8,
    hosts: []const Selection,
    shell: ?Shell = null,
};

pub fn path(a: Allocator, env: *const std.process.Environ.Map, name: []const u8) ![]u8 {
    if (name.len == 0) return error.InvalidWorkspace;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidWorkspace;
    const filename = try std.fmt.allocPrint(a, "{s}.json", .{name});
    defer a.free(filename);
    return statePath(a, env, "workspaces", filename);
}

fn statePath(a: Allocator, env: *const std.process.Environ.Map, dir: []const u8, filename: []const u8) ![]u8 {
    if (env.get("XDG_STATE_HOME")) |root| if (std.fs.path.isAbsolute(root))
        return std.fs.path.join(a, &.{ root, "marlin", dir, filename });
    const home = env.get("HOME") orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(home)) return error.NoHome;
    return std.fs.path.join(a, &.{ home, ".local", "state", "marlin", dir, filename });
}

pub fn write(a: Allocator, io: Io, file: []const u8, layout: Layout) !void {
    try writeState(a, io, file, layout, true);
}

fn writeState(a: Allocator, io: Io, file: []const u8, value: anytype, sync: bool) !void {
    const data = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(data);
    var atomic = try Io.Dir.cwd().createFileAtomic(io, file, .{
        .permissions = .fromMode(0o600),
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, data);
    if (sync) try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn read(arena: Allocator, io: Io, file: []const u8) !Layout {
    const data = try Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1024 * 1024));
    const layout = try std.json.parseFromSliceLeaky(Layout, arena, data, .{});
    if (layout.version != 1) return error.UnsupportedWorkspace;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (layout.hosts) |entry| {
        if (entry.sid == 0 or entry.name.len == 0 or entry.name[0] == '-') return error.InvalidWorkspace;
        for (entry.name) |c| if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return error.InvalidWorkspace;
        if ((try seen.getOrPut(arena, entry.name)).found_existing) return error.InvalidWorkspace;
    }
    if (!seen.contains(layout.active)) return error.InvalidWorkspace;
    return layout;
}

fn focusedShell(app: *const tui.App) ?Shell {
    const state = app.local.state orelse return null;
    const id = state.shell_id orelse return null;
    for (app.local.catalog) |s| if (id == s.shell_id)
        return .{ .id = id, .created_at_ms = s.created_at_ms };
    return null;
}

/// One small, atomic hint per destination. Separate files let simultaneous
/// clients update unrelated hosts without overwriting each other's choices.
pub const Focus = struct {
    sid: u64,
    shell: ?Shell = null,
    web: bool = false,

    pub fn current(app: *const tui.App) Focus {
        return .{ .sid = app.view.sid, .shell = focusedShell(app), .web = app.web_view };
    }

    fn filename(a: Allocator, env: *const std.process.Environ.Map, host: []const u8) ![]u8 {
        const socket = if (std.mem.eql(u8, host, "local")) env.get("MARLIN_SOCKET") orelse "" else "";
        const key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, host), socket);
        var buf: [32]u8 = undefined;
        return statePath(a, env, "focus", try std.fmt.bufPrint(&buf, "{x}.json", .{key}));
    }

    pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map, host: []const u8) ?Focus {
        const file = filename(arena, env, host) catch return null;
        const data = Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(4096)) catch return null;
        return std.json.parseFromSliceLeaky(Focus, arena, data, .{}) catch null;
    }

    pub fn save(self: Focus, a: Allocator, io: Io, env: *const std.process.Environ.Map, host: []const u8) !void {
        const file = try filename(a, env, host);
        defer a.free(file);
        // Keep tab switching off the synchronous disk flush path.
        try writeState(a, io, file, self, false);
    }
};

pub const Saved = struct {
    filename: ?[]u8 = null,
    memory: ?std.heap.ArenaAllocator = null,
    layout: ?Layout = null,
    incomplete: bool = false,
    restore_pending: bool = false,

    pub fn deinit(self: *Saved, gpa: Allocator) void {
        if (self.filename) |f| gpa.free(f);
        if (self.memory) |m| m.deinit();
        self.* = .{};
    }

    pub fn selection(self: *const Saved, name: []const u8) ?Selection {
        const layout = self.layout orelse return null;
        for (layout.hosts) |s| if (std.mem.eql(u8, name, s.name)) return s;
        return null;
    }

    pub fn rank(self: *const Saved, name: []const u8) usize {
        const layout = self.layout orelse return std.math.maxInt(usize);
        for (layout.hosts, 0..) |s, i| if (std.mem.eql(u8, name, s.name)) return i;
        return std.math.maxInt(usize);
    }

    pub fn save(self: *Saved, active: *tui.App) !void {
        const file = self.filename orelse return;
        const ws = active.host.?.workspace;
        if (self.incomplete or ws.connecting.items.len != 0) return error.WorkspaceIncomplete;
        var mem = std.heap.ArenaAllocator.init(ws.gpa);
        defer mem.deinit();
        const a = mem.allocator();
        const hosts = try a.alloc(Selection, ws.hosts.items.len);
        for (hosts, ws.hosts.items) |*entry, h| {
            const app = &h.app;
            var positions: std.ArrayList(Position) = .empty;
            var pending = app.restore_positions.valueIterator();
            while (pending.next()) |pos| try positions.append(a, pos.*);
            try note(a, &positions, &app.view);
            var views = app.saved_views.valueIterator();
            while (views.next()) |view| try note(a, &positions, view.*);
            entry.* = .{ .name = h.name(), .sid = app.view.sid, .positions = positions.items };
        }
        var windows: std.ArrayList(Window) = .empty;
        if (ws.panes.active()) try serialize(&ws.panes, ws.panes.root, a, &windows);
        try write(a, ws.io, file, .{ .windows = windows.items, .zoom = ws.panes.zoom, .hosts = hosts, .active = active.host.?.name(), .shell = focusedShell(active) });
    }

    fn note(a: Allocator, positions: *std.ArrayList(Position), view: anytype) !void {
        if (view.scroll_up > 0) try positions.append(a, .{ .sid = view.sid, .rows = view.scroll_up });
    }

    pub fn command(self: *Saved, app: *tui.App, action: []const u8, name: []const u8) !void {
        const h = app.host orelse return error.NoWorkspace;
        const ws = h.workspace;
        if (std.mem.eql(u8, action, "off")) {
            self.deinit(ws.gpa);
            app.setNotice("workspace saving off", .{});
            return;
        }
        if (ws.connecting.items.len != 0) return error.StillConnecting;
        var next = Saved{ .filename = try path(ws.gpa, ws.env, name) };
        errdefer next.deinit(ws.gpa);
        if (std.mem.eql(u8, action, "save")) {
            try next.save(app);
            self.deinit(ws.gpa);
            self.* = next;
            app.setNotice("saved workspace {s}", .{name});
            return;
        }
        if (!std.mem.eql(u8, action, "open")) return error.UnknownAction;
        const file = next.filename.?;
        next.filename = null;
        try self.openFile(app, file, false);
    }

    fn openFile(self: *Saved, app: *tui.App, file: []u8, automatic: bool) !void {
        const ws = app.host.?.workspace;
        var next = Saved{ .filename = file };
        errdefer next.deinit(ws.gpa);
        next.memory = .init(ws.gpa);
        const layout = try read(next.memory.?.allocator(), ws.io, next.filename.?);
        next.layout = layout;
        if (automatic) {
            const entry = next.selection(app.host.?.name()) orelse return error.MissingHost;
            if (entry.sid != app.view.sid or layout.windows.len == 0) return error.MissingSession;
            ws.gpa.free(file);
            next.filename = null;
        }
        ui.only(app);
        next.restore_pending = layout.windows.len != 0;
        if (next.restore_pending) {
            app.saved_shell = null;
            app.local.leave(app);
        }
        self.deinit(ws.gpa);
        self.* = next;
        next = .{};
        for (layout.hosts) |entry| {
            const focus = std.mem.eql(u8, entry.name, layout.active);
            if (ws.find(entry.name)) |existing| {
                self.restore(existing, focus);
                if (focus) ws.focus = existing;
            } else ws.add(app, entry.name, focus) catch {
                self.incomplete = true;
            };
        }
        self.sort(ws);
        if (self.incomplete) app.setNotice("some hosts unavailable · autosave paused", .{});
    }

    pub fn finish(self: *Saved, app: *tui.App) void {
        if (!self.restore_pending) return;
        const ws = app.host.?.workspace;
        if (ws.connecting.items.len != 0) return;
        const layout = self.layout.?;
        for (layout.windows) |w| if (w == .leaf) {
            const h = ws.find(w.leaf.host) orelse break;
            if (!h.app.catalog_ready) return;
            if (w.leaf.shell != null and !h.app.local.ready) return;
        };
        self.restore_pending = false;
        loadTree(app, layout) catch |err| {
            self.incomplete = true;
            app.setNotice("layout unavailable ({t}) · autosave paused", .{err});
        };
    }

    pub fn sort(self: *Saved, ws: *tui.Workspace) void {
        if (self.layout == null) return;
        std.sort.insertion(*tui.Host, ws.hosts.items, self, struct {
            fn less(saved: *Saved, a: *tui.Host, b: *tui.Host) bool {
                return saved.rank(a.name()) < saved.rank(b.name());
            }
        }.less);
    }

    pub fn restore(self: *Saved, h: *tui.Host, focus: bool) void {
        const app = &h.app;
        const entry = self.selection(h.name()) orelse return;
        if (app.view.sid != entry.sid and app.sessionSummary(entry.sid) == null) {
            self.incomplete = true;
            app.setNotice("workspace session unavailable · autosave paused", .{});
            return;
        }
        if (app.view.sid != entry.sid)
            app.switchSession(entry.sid, true) catch {
                self.incomplete = true;
                return;
            };
        app.restore_positions.clearRetainingCapacity();
        for (entry.positions) |pos| app.restore_positions.put(app.gpa, pos.sid, pos) catch {};
        app.restorePosition();
        if (focus and !self.restore_pending) if (self.layout.?.shell) |shell| {
            app.saved_shell = shell;
            app.restoreShell();
        };
    }
};

fn resumeFile(app: *tui.App) ![]u8 {
    const h = app.host.?;
    const file = try Focus.filename(app.gpa, &h.env, h.name());
    defer app.gpa.free(file);
    return std.fmt.allocPrint(app.gpa, "{s}.panes", .{file});
}
pub fn resumeLayout(app: *tui.App) void {
    const ws = app.host.?.workspace;
    const file = resumeFile(app) catch return;
    ws.saved.openFile(app, file, true) catch {};
}
pub fn saveLayout(app: *tui.App) void {
    const ws = app.host.?.workspace;
    if (ws.saved.restore_pending or ws.saved.incomplete) return;
    const file = resumeFile(app) catch return;
    defer app.gpa.free(file);
    if (!ws.panes.active()) {
        Io.Dir.cwd().deleteFile(app.io, file) catch {};
        return;
    }
    var snapshot = Saved{ .filename = file };
    snapshot.save(app) catch {};
}
