//! A workspace has one keyboard focus. Sessions in its other windows
//! continue using the same host connection and the same event handlers.
const std = @import("std");
const vaxis = @import("vaxis");
const tui = @import("tui.zig");
const shell = @import("shell_tab.zig");
const panes = @import("panes.zig");
const Target = panes.Target;
const App = tui.App;
const SessionView = @import("session_view.zig").SessionView;

pub const Pending = struct {
    axis: panes.Axis,
    source: Target,
    command: ?[]u8 = null,
    pub fn deinit(p: Pending, a: std.mem.Allocator) void {
        if (p.command) |c| a.free(c);
    }
};

pub fn visible(app: *const App, sid: u64) bool {
    const h = app.host orelse return false;
    return h.workspace.panes.find(.{ .host = h, .sid = sid }) != null;
}

// The strip numbers root sessions by host and standalone shells by their
// local daemon ID. A shell may still be waiting for its open reply.
pub const Tab = struct {
    host: ?*tui.Host,
    id: u64,

    pub fn fromPane(target: Target) ?Tab {
        const app = &target.host.app;
        if (target.local) |request| {
            const state = app.local.byRequest(request) orelse return null;
            return .{ .host = null, .id = state.shell_id orelse return null };
        }
        return .{ .host = target.host, .id = app.rootSessionId(target.sid) };
    }

    pub fn matches(tab: Tab, host: *tui.Host, sid: u64, local_id: ?u64) bool {
        if (local_id) |id| return tab.host == null and tab.id == id;
        return tab.host == host and tab.id == sid;
    }
};

pub fn occupied(host: *tui.Host, sid: u64, local_id: ?u64) bool {
    const t = &host.workspace.panes;
    for (t.nodes.items, 0..) |node, i| {
        if (i == t.focus) continue;
        const tab = Tab.fromPane(node.target orelse continue) orelse continue;
        if (tab.matches(host, sid, local_id)) return true;
    }
    return false;
}

pub fn tickSpinners(app: *App) void {
    app.view.spinner_frame +%= 1;
    if (app.pane_rect == null) return;
    const t = &app.host.?.workspace.panes;
    if (t.zoom or t.compact) return;
    for (t.nodes.items) |node| {
        const target = node.target orelse continue;
        if (target.local != null) continue;
        const owner = &target.host.app;
        const view = if (target.sid == owner.view.sid) &owner.view else owner.saved_views.get(target.sid) orelse continue;
        // A focused local shell can have another pane's session underneath it.
        if (view != &app.view) view.spinner_frame +%= 1;
    }
}

// During synchronous event handling or painting, expose a second live
// view to the existing single-view routines. No I/O loop reentry here.
pub const Scope = struct {
    app: *App,
    other: ?*SessionView,
    focused: bool,
    mode: tui.Mode,
    local: ?*@import("shell_state.zig").ShellState,
    cursor: @FieldType(App, "copy_cursor"),
    search: @FieldType(App, "search"),
    vim: tui.VimState,

    pub fn enter(app: *App, sid: u64) ?Scope {
        const other = if (sid == app.view.sid) null else app.saved_views.get(sid) orelse return null;
        const scope = Scope{ .app = app, .other = other, .focused = app.terminal_focused, .mode = app.mode, .local = app.local.state, .cursor = app.copy_cursor, .search = app.search, .vim = app.vim };
        if (other) |v| std.mem.swap(SessionView, &app.view, v);
        app.local.state = null;
        app.terminal_focused = false;
        app.mode = .insert;
        app.copy_cursor = null;
        app.search = .{};
        app.vim = .{};
        return scope;
    }
    pub fn leave(s: Scope) void {
        const app = s.app;
        if (s.other) |v| std.mem.swap(SessionView, &app.view, v);
        app.local.state = s.local;
        app.terminal_focused = s.focused;
        app.mode = s.mode;
        app.copy_cursor = s.cursor;
        app.search = s.search;
        app.vim = s.vim;
    }
};
pub fn route(app: *App, msg: @import("../core/proto.zig").DaemonMsg) ?Scope {
    const sid = switch (msg) {
        inline .blk, .delta, .reasoning_delta, .stream_status, .replay_done, .status, .approval_request, .question_request, .session_meta, .guest_activity, .plan_clear_result => |m| m.sid,
        else => return null,
    };
    if (sid == app.view.sid or !visible(app, sid)) return null;
    return Scope.enter(app, sid);
}

// Size one-shot commands before spawn. A short command may finish
// before we paint its first frame and send the normal resize.
const Dimensions = struct {
    cols: usize,
    rows: u16,
    fn restore(self: Dimensions, app: *App) void {
        app.term_cols = self.cols;
        app.term_rows = self.rows;
    }
};
fn initialSize(app: *App, axis: panes.Axis) Dimensions {
    const before = Dimensions{ .cols = app.term_cols, .rows = app.term_rows };
    const top: u16 = @intCast(app.tabBarRows());
    const height = if (app.pane_rect != null) app.term_rows else app.term_rows -| top;
    if (axis == .columns and before.cols >= 41) app.term_cols = (before.cols - 1) / 2;
    app.term_rows = (if (axis == .rows and height >= 13) (height - 1) / 2 else height) +| top;
    return before;
}

pub fn split(app: *App, axis: panes.Axis, args: []const u8) !void {
    const host = app.host orelse return error.NoWorkspace;
    const ws = host.workspace;
    const tree = &ws.panes;
    const source = Target.current(host);
    const arg = std.mem.trim(u8, args, " \t");
    try tree.nodes.ensureUnusedCapacity(app.gpa, 3);
    if (arg.len > 0 and arg[0] == '!' and !std.mem.startsWith(u8, arg, "!!")) {
        try app.local.park(app);
        const initial = initialSize(app, axis);
        defer initial.restore(app);
        app.local.runSplit(app, std.mem.trimStart(u8, arg[1..], " \t"));
        if (app.local.state == null) {
            if (source.local) |r| app.local.unpark(app, r);
            return;
        }
        try tree.divide(app.gpa, source, Target.current(host), axis);
        return;
    }
    if (arg.len == 0 or std.mem.startsWith(u8, arg, "!!")) {
        if (app.awaiting_new_session) return error.AlreadyCreating;
        const command = if (arg.len == 0) null else try app.gpa.dupe(u8, std.mem.trimStart(u8, arg[2..], " \t"));
        errdefer if (command) |c| app.gpa.free(c);
        try app.newSession();
        if (!app.awaiting_new_session) return error.SetupRequired;
        app.pane_request = .{ .source = source, .axis = axis, .command = command };
        return;
    }
    var match: ?Target = null;
    for ([_]bool{ true, false }) |title| {
        for (ws.hosts.items) |h| {
            for (h.app.sessions.items) |s| {
                if (!std.ascii.eqlIgnoreCase(arg, if (title) s.title else std.fs.path.basename(s.cwd))) continue;
                if (match != null) return error.AmbiguousSession;
                match = .{ .host = h, .sid = s.sid };
            }
        }
        if (match != null) break;
    }
    const target = match orelse return error.NoSuchSession;
    if (std.meta.eql(source, target)) return;
    if (tree.find(target)) |i| return focus(app, i);
    try tree.divide(app.gpa, source, target, axis);
    focus(app, tree.focus);
}

pub fn created(app: *App, sid: u64, p: Pending) !void {
    const host = app.host.?;
    const ws = host.workspace;
    const t = &ws.panes;
    const target = Target{ .host = host, .sid = sid };
    const active = ws.ticker.load(.acquire) orelse app;
    const prior = Target.current(active.host.?);
    const changed = !std.meta.eql(prior, p.source);
    if (changed and t.find(p.source) == null) {
        app.setNotice("session created · original pane no longer visible", .{});
        return;
    }
    if (changed) t.select(t.find(p.source).?);
    try t.divide(app.gpa, p.source, target, p.axis);
    try app.local.park(app);
    const model = try app.gpa.dupe(u8, app.view.model.items);
    defer app.gpa.free(model);
    const effort = app.view.effort;
    try app.switchSession(sid, true);
    if (app.view.model.items.len == 0) app.setModelStr(model);
    app.view.effort = effort;
    if (app.view.cwd.items.len == 0) app.setCwdStr(app.pending_new_cwd.items);
    app.mode = .insert;
    if (p.command) |cmd| {
        const initial = initialSize(app, p.axis);
        defer initial.restore(app);
        shell.open(app, cmd);
    }
    if (changed) if (t.find(prior)) |i| focus(app, i);
}

pub fn focus(app: *App, i: usize) void {
    const ws = app.host.?.workspace;
    const t = &ws.panes;
    const target = t.at(i).target.?;
    const next = &target.host.app;
    if (app.voice_rt.phase != .idle or app.paste_collect != null or app.voice_rt.remote_setup_running or app.setup.prompt != .none or app.otel_header_prompt) return;
    if (target.local) |r| {
        next.local.unpark(next, r);
    } else {
        next.local.park(next) catch return;
        next.switchSession(target.sid, true) catch return;
    }
    t.select(i);
    app.shell_prefix_pending = false;
    next.web_view = false;
    next.vim = .{};
    next.hover_mouse = null;
    if (next.view.shell != null) next.mode = .insert;
    if (next != app) ws.focus = target.host;
}

fn retire(p: Target) void {
    const app = &p.host.app;
    if (p.local) |r| {
        app.local.discard(app, r);
    } else if (app.saved_views.get(p.sid)) |v| {
        app.conn.send(.{ .unsub = .{ .sid = p.sid } }) catch {};
        v.pane_live = false;
        v.releaseStreamingBuffers(app.gpa);
        if (v.pending) |approval| app.background_approvals.put(app.gpa, p.sid, approval) catch {};
        app.trimSavedViews();
    }
}

pub fn only(app: *App) void {
    const h = app.host orelse return;
    const t = &h.workspace.panes;
    for (t.nodes.items, 0..) |n, i| if (n.target) |p| {
        if (i != t.focus) retire(p);
    };
    t.deinit(app.gpa);
}
pub fn close(app: *App, i: usize) void {
    const t = &app.host.?.workspace.panes;
    const old = t.at(i).target.?;
    const was_focused = i == t.focus;
    t.remove(i);
    if (was_focused) focus(app, t.focus);
    retire(old);
    if (t.at(t.root).split == null) t.deinit(app.gpa);
}

// Explicit session jumps can still focus a visible view, e.g. a pending approval.
pub fn reconcile(app: *App) void {
    app.local.syncSession(app);
    const h = app.host orelse return;
    const t = &h.workspace.panes;
    if (!t.active() or h.workspace.focus != null) return;
    const target = Target.current(h);
    const old = t.at(t.focus).target.?;
    if (!std.meta.eql(old, target)) {
        if (t.find(target)) |i| {
            if (old.local != null and !old.host.app.local.has(old.local.?)) return close(app, t.focus);
            t.select(i);
        } else {
            t.at(t.focus).target = target;
            retire(old);
        }
    }
    for (t.nodes.items, 0..) |n, i| if (n.target) |p| {
        if (i == t.focus) continue;
        const owner = &p.host.app;
        if (if (p.local) |r| !owner.local.has(r) else owner.view.sid != p.sid and !owner.saved_views.contains(p.sid)) {
            close(app, i);
            if (!t.active()) break;
        }
    };
}

pub fn key(app: *App, k: vaxis.Key) void {
    app.pane_prefix = false;
    const h = app.host orelse return;
    const t = &h.workspace.panes;
    const code = if (k.mods.shift) switch (k.codepoint) {
        ',' => @as(u21, '<'),
        '.' => @as(u21, '>'),
        '=' => @as(u21, '+'),
        else => k.codepoint,
    } else switch (k.codepoint) {
        vaxis.Key.left => 'h',
        vaxis.Key.down => 'j',
        vaxis.Key.up => 'k',
        vaxis.Key.right => 'l',
        else => k.codepoint,
    };
    if (code == 'v' or code == 's') return split(app, if (code == 'v') .columns else .rows, "") catch |e| app.setNotice("split failed ({t})", .{e});
    if (!t.active()) return;
    switch (code) {
        'w' => focus(app, t.cycle()),
        'p' => focus(app, t.previous orelse t.cycle()),
        'h', 'j', 'k', 'l', 'H', 'J', 'K', 'L' => {
            const lower = std.ascii.toLower(@intCast(code));
            const axis: panes.Axis = if (lower == 'h' or lower == 'l') .columns else .rows;
            const before = lower == 'h' or lower == 'k';
            if (k.mods.shift or code != lower) t.move(axis, before) else if (t.neighbor(axis, before)) |i| focus(app, i);
        },
        'x' => {
            const other = t.cycle();
            std.mem.swap(?Target, &t.at(t.focus).target, &t.at(other).target);
            t.select(other);
        },
        '+', '-', '<', '>' => t.resize(if (code == '+' or code == '-') .rows else .columns, if (code == '+' or code == '>') 1 else -1),
        '=' => t.equalize(),
        'o' => only(app),
        'z' => t.zoom = !t.zoom,
        'c' => close(app, t.focus),
        else => {},
    }
}

// Links use terminal coordinates. Everything within a window, including
// PTY mouse reports and text selection, uses coordinates local to its body.
pub fn mouse(app: *App, original: vaxis.Mouse) ?vaxis.Mouse {
    const active = app.pane_rect orelse return original;
    const t = &app.host.?.workspace.panes;
    if (!t.active()) return original;
    var m = original;
    if (t.drag) |i| {
        if (m.type == .release or t.zoom or t.compact) t.drag = null else if (m.type == .drag) {
            t.adjust(i, if (t.at(i).split.?.axis == .columns) m.col else m.row);
        }
        return null;
    }
    if (!t.zoom and !t.compact and !app.view.sel_dragging) {
        for (t.nodes.items, 0..) |n, i| {
            if (n.split != null and n.divider.contains(m.col, m.row)) {
                if (m.type == .press and m.button == .left) t.drag = i;
                return null;
            }
            if (n.target == null or i == t.focus or !n.rect.contains(m.col, m.row)) continue;
            if (m.type == .press and m.button == .left) focus(app, i) else if (m.button == .wheel_up or m.button == .wheel_down) {
                const p = n.target.?;
                const a = &p.host.app;
                const command = a.local.forSession(p.sid);
                const scope = Scope.enter(a, if (p.local != null) a.view.sid else p.sid) orelse return null;
                defer scope.leave();
                const bar = a.show_tab_bar;
                a.show_tab_bar = false;
                defer a.show_tab_bar = bar;
                m.col -= @intCast(n.rect.x);
                m.row -= @intCast(n.rect.y);
                if (p.local) |request| {
                    a.local.state = if (scope.local != null and scope.local.?.request_id == request) scope.local else a.local.byRequest(request) orelse return null;
                    a.local.mouse(a, m);
                } else if (command) |s| {
                    a.local.state = s;
                    a.local.mouse(a, m);
                } else if (!shell.mouse(a, m)) tui.handleMouse(a, m);
            }
            return null;
        }
    }
    m.col = @intCast(@max(@as(i32, m.col) - active.x, 0));
    m.row = @intCast(@max(@as(i32, m.row) - active.y, 0));
    return m;
}

// The daemon can name a tab, never a command. Repeated requests are
// idempotent and never move the user's cursor or interrupt a zoom.
pub fn showRequested(app: *App, source: u64, sid: u64) !void {
    const h = app.host orelse return;
    if (!app.terminal_focused or app.view.sid != source or source == sid or app.local.state != null or app.imagesCovered() or app.image_view_len != 0 or app.paste_collect != null or app.sessionSummary(sid) == null or app.voice_rt.phase != .idle) return;
    const t = &h.workspace.panes;
    if (t.zoom or t.compact or visible(app, sid) or app.view.shell != null or app.history_search.active or app.setup.prompt != .none or app.otel_header_prompt) return;
    const axis: panes.Axis = if (app.term_cols >= 120) .columns else .rows;
    if (axis == .rows and app.term_rows < 14) return;
    const old = Target.current(h);
    try t.divide(app.gpa, old, .{ .host = h, .sid = sid }, axis);
    const previous = t.previous.?;
    errdefer close(app, t.focus);
    // Subscribe without disturbing editor/search state in the source.
    try subscribeBeside(app, sid);
    t.select(previous);
}

pub fn subscribeBeside(app: *App, sid: u64) !void {
    if (sid == app.view.sid) return;
    const gpa = app.gpa;
    const summary = app.sessionSummary(sid) orelse return error.MissingSession;
    var v = app.saved_views.get(sid) orelse blk: {
        const item = try gpa.create(SessionView);
        errdefer gpa.destroy(item);
        item.* = .{ .sid = sid, .editor = @import("editor.zig").init(gpa) };
        errdefer item.deinit(gpa);
        try item.model.appendSlice(gpa, summary.model);
        try item.cwd.appendSlice(gpa, summary.cwd);
        try app.saved_views.put(gpa, sid, item);
        break :blk item;
    };
    if (v.pane_live) return;
    const replay = tui.reconnectSubscription(v);
    try app.conn.send(.{ .sub = replay });
    v.history_loading = true;
    v.history_tail_reload = v.last_seq != 0 and replay.tail_limit != 0;
    v.state = summary.state;
    v.permissions_full = summary.full_access;
    v.plan_mode = summary.plan_mode;
    v.effort = summary.effort;
    v.pane_live = true;
    if (app.background_approvals.fetchRemove(sid)) |p| v.pending = p.value;
}
