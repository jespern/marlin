//! A local tab is a standalone PTY, never an agent session. The session
//! stays subscribed behind it. Only the visible PTY needs a client mirror.
//! A separate Unix connection keeps IDs, replies and keystrokes independent
//! even when the session transport points at another daemon over SSH.
const std = @import("std");
const vaxis = @import("vaxis");
const proto = @import("../core/proto.zig");
const attach = @import("attach.zig");
const tui = @import("tui.zig");
const App = tui.App;
const DaemonLines = @import("daemon_lines.zig").DaemonLines;
const shell = @import("shell_tab.zig");
const ShellState = @import("shell_state.zig").ShellState;
const Palette = @import("render.zig").Palette;

pub const Tabs = struct {
    // Detached !c viewers still receive their own completion. Match the
    // request first, then the daemon-assigned shell id.
    const Capture = struct { request: u64, id: ?u64 };
    parked: std.ArrayList(*ShellState) = .empty,
    captures: std.ArrayList(Capture) = .empty,
    catalog: []const proto.ShellInfo = &.{},
    catalog_arena: ?std.heap.ArenaAllocator = null,
    state: ?*ShellState = null,
    conn: ?*attach.Conn = null,
    thread: ?std.Thread = null,
    lines: ?*DaemonLines = null,
    exe: []const u8 = "",
    cancel: attach.ConnectCancel = .{},
    ready: bool = false,
    discovering: bool = false,
    scroll_mode: bool = false,

    /// Discover surviving tabs without starting a local daemon just because
    /// the user attached to a remote one. Neither path blocks the UI.
    pub fn start(self: *Tabs, app: *App, lines: *DaemonLines, exe: []const u8) void {
        self.lines = lines;
        self.exe = exe;
        self.connect(app, false);
    }

    fn connect(self: *Tabs, app: *App, autostart: bool) void {
        self.discovering = !autostart;
        self.thread = std.Thread.spawn(.{}, connectWorker, .{ self, app, autostart }) catch {
            if (self.state != null) self.fail(app, "could not start the local shell connection");
            return;
        };
    }

    fn connectWorker(self: *Tabs, app: *App, autostart: bool) void {
        const result = self.dial(app, autostart);
        const wake = self.lines.?.push(app.io, .{ .local_connected = result }) catch {
            if (result) |c| c.deinit() else |_| {}
            return;
        };
        if (wake) app.loop.?.postEvent(.daemon_ready) catch {};
    }

    fn dial(self: *Tabs, app: *App, autostart: bool) !*attach.Conn {
        const env = app.environ orelse return error.NoEnvironment;
        if (autostart) {
            var local = try env.clone(app.gpa);
            defer local.deinit();
            _ = local.swapRemove(attach.remote_env);
            return attach.connectCancelable(app.gpa, app.io, &local, self.exe, &self.cancel);
        }
        const c = try attach.tryConnect(app.gpa, app.io, env) orelse return error.NoLocalDaemon;
        errdefer c.deinit();
        try attach.handshake(c, attach.handshake_timeout_ms, &self.cancel);
        return c;
    }

    pub fn connected(self: *Tabs, app: *App, result: anyerror!*attach.Conn) void {
        self.thread.?.join();
        self.thread = null;
        const c = result catch |err| {
            self.ready = true;
            if (self.state == null) return;
            if (self.discovering and err == error.NoLocalDaemon) return self.connect(app, true);
            self.leave(app);
            app.setNotice("could not connect to local Marlin ({t})", .{err});
            return;
        };
        if (!c.standalone_shells) {
            c.deinit();
            if (self.state != null) self.fail(app, "restart the local daemon with the new Marlin to use local tabs");
            return;
        }
        self.conn = c;
        self.thread = std.Thread.spawn(.{}, tui.readerThread, .{ app.gpa, c, app.loop.?, self.lines.?, true }) catch {
            self.conn = null;
            c.deinit();
            self.fail(app, "could not read local shells");
            return;
        };
        c.send(.{ .shell_list = .{ .standalone = true } }) catch {
            c.shutdown();
            return;
        };
        if (self.state) |state| self.request(app, state);
        for (self.parked.items) |s| self.request(app, s);
    }

    pub fn stop(self: *Tabs) void {
        self.cancel.cancel();
        if (self.conn) |c| c.shutdown();
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.conn) |c| c.deinit();
        self.conn = null;
    }

    pub fn disconnected(self: *Tabs, app: *App) void {
        self.stop();
        self.cancel = .{};
        if (self.captures.items.len != 0) app.setNotice("local command copy interrupted", .{});
        self.captures.clearRetainingCapacity();
        self.catalog = &.{};
        for (self.parked.items) |s| s.destroy();
        self.parked.clearRetainingCapacity();
        if (self.state != null) self.fail(app, "local shell connection lost");
        self.connect(app, false);
    }

    pub fn deinit(self: *Tabs, gpa: std.mem.Allocator) void {
        for (self.parked.items) |s| s.destroy();
        self.parked.deinit(gpa);
        self.captures.deinit(gpa);
        if (self.state) |state| state.destroy();
        if (self.catalog_arena) |a| a.deinit();
    }

    pub fn has(self: *const Tabs, r: u64) bool {
        return self.byRequest(r) != null;
    }
    pub fn park(self: *Tabs, app: *App) !void {
        const state = self.state orelse return;
        try self.parked.append(app.gpa, state);
        state.local_scroll = self.scroll_mode;
        self.state = null;
        self.scroll_mode = false;
    }
    pub fn unpark(self: *Tabs, app: *App, r: u64) void {
        if (self.state) |s| if (s.request_id == r) return;
        for (self.parked.items, 0..) |s, i| if (s.request_id == r) {
            _ = self.parked.swapRemove(i);
            self.park(app) catch unreachable;
            self.state = s;
            self.scroll_mode = s.local_scroll;
            return;
        };
    }
    pub fn discard(self: *Tabs, app: *App, r: u64) void {
        if (self.state) |s| if (s.request_id == r) return self.leave(app);
        for (self.parked.items, 0..) |s, i| if (s.request_id == r) {
            _ = self.parked.swapRemove(i);
            if (self.conn) |c| if (s.shell_id) |id| c.send(.{ .shell_detach = .{ .shell_id = id } }) catch {};
            s.destroy();
            return;
        };
    }
    pub fn open(self: *Tabs, app: *App) void {
        self.select(app, null);
    }

    pub fn select(self: *Tabs, app: *App, id: ?u64) void {
        if (id) |shell_id| if (app.host) |h| {
            for (h.workspace.panes.nodes.items, 0..) |n, i| {
                const p = n.target orelse continue;
                const r = p.local orelse continue;
                if (p.host.app.local.byRequest(r)) |s| if (s.shell_id == shell_id) return @import("pane_ui.zig").focus(app, i);
            }
        };
        if (self.state) |state| if (state.shell_id == id) return;
        self.begin(app, id, "", false, null);
    }

    pub fn run(self: *Tabs, app: *App, command: []const u8, capture: bool) void {
        self.begin(app, null, command, capture, if (command.len == 0) null else app.view.sid);
    }

    pub fn runSplit(self: *Tabs, app: *App, command: []const u8) void {
        self.begin(app, null, command, false, null);
    }

    pub fn standalone(self: *const Tabs) bool {
        const state = self.state orelse return false;
        return state.inline_sid == null;
    }

    pub fn forSession(self: *const Tabs, sid: u64) ?*ShellState {
        if (self.state) |s| if (s.inline_sid == sid) return s;
        for (self.parked.items) |s| if (s.inline_sid == sid) return s;
        return null;
    }

    // Keep the PTY attached when switching away. Returning to its session
    // restores the live command or its exit status without rerunning it.
    pub fn switchAway(self: *Tabs, app: *App) void {
        if (self.standalone()) return self.leave(app);
        self.park(app) catch self.leave(app);
    }

    pub fn syncSession(self: *Tabs, app: *App) void {
        if (app.web_view) return;
        if (self.state) |s| {
            if (s.inline_sid == null or s.inline_sid == app.view.sid) return;
            self.switchAway(app);
        }
        if (self.forSession(app.view.sid)) |s| self.unpark(app, s.request_id);
    }

    fn begin(self: *Tabs, app: *App, id: ?u64, command: []const u8, capture: bool, inline_sid: ?u64) void {
        if (self.lines == null and self.conn == null) {
            app.setNotice("local shell connection unavailable", .{});
            return;
        }
        const state = ShellState.create(app.gpa) catch return;
        if (command.len != 0) {
            state.command = app.gpa.dupe(u8, command) catch {
                state.destroy();
                return app.setNotice("could not prepare local command", .{});
            };
            state.capture = capture;
        }
        self.switchAway(app);
        state.inline_sid = inline_sid;
        app.web_view = false;
        app.shell_prefix_pending = false;
        self.state = state;
        state.attached = false;
        state.shell_id = id;
        state.request_id = shell.nextRequestId(app);
        app.refresh_requested = true;
        if (self.conn != null) return self.request(app, state);
        if (self.thread == null) self.connect(app, true);
    }

    fn request(self: *Tabs, app: *App, state: *ShellState) void {
        if (state.command.len != 0 and !self.conn.?.shell_capture)
            return self.fail(app, "update the local daemon to run local commands");
        const grid = shell.gridSize(app, 0);
        state.sent_cols = grid.cols;
        state.sent_rows = grid.rows;
        const msg: proto.ClientMsg = if (state.shell_id) |id| .{ .shell_attach = .{
            .request_id = state.request_id,
            .shell_id = id,
            .theme = shell.theme(app),
            .cols = grid.cols,
            .rows = grid.rows,
            .cell_width = grid.cell_width,
            .cell_height = grid.cell_height,
        } } else .{ .shell_open = .{
            .request_id = state.request_id,
            .cwd = app.localShellCwd(),
            .command = if (state.command.len != 0) state.command else null,
            .capture = state.capture,
            .theme = shell.theme(app),
            .cols = grid.cols,
            .rows = grid.rows,
            .cell_width = grid.cell_width,
            .cell_height = grid.cell_height,
        } };
        self.conn.?.send(msg) catch self.fail(app, "could not reach the local shell");
    }

    pub fn leave(self: *Tabs, app: *App) void {
        const state = self.state orelse return;
        if (state.capture and !state.finished and self.conn != null) {
            self.captures.append(app.gpa, .{ .request = state.request_id, .id = state.shell_id }) catch {
                app.setNotice("could not keep pending copy", .{});
                if (state.shell_id) |id| self.conn.?.send(.{ .shell_detach = .{ .shell_id = id } }) catch {};
            };
        } else if (!state.finished) {
            if (self.conn) |c| if (state.shell_id) |id| {
                for (self.captures.items) |capture| {
                    if (capture.id == id) break;
                } else c.send(.{ .shell_detach = .{ .shell_id = id } }) catch {};
            };
        }
        state.destroy();
        self.state = null;
        if (app.terminal_focused) _ = app.unread_completions.remove(app.rootSessionId(app.view.sid));
        self.scroll_mode = false;
        app.shell_prefix_pending = false;
        app.refresh_requested = true;
    }

    fn fail(self: *Tabs, app: *App, reason: []const u8) void {
        if (self.state) |s| s.capture = false;
        self.leave(app);
        app.setNotice("{s}", .{reason});
    }

    pub fn byRequest(self: *const Tabs, r: u64) ?*ShellState {
        if (self.state) |s| if (s.request_id == r) return s;
        for (self.parked.items) |s| if (s.request_id == r) return s;
        return null;
    }

    fn inlineCommand(self: *const Tabs, id: u64) bool {
        if (self.state) |s| if (s.inline_sid != null and s.shell_id == id) return true;
        for (self.parked.items) |s| if (s.inline_sid != null and s.shell_id == id) return true;
        for (self.captures.items) |c| if (c.id == id) return true;
        return false;
    }

    // Each host watches the same local daemon. Its list can arrive before
    // the opener sees shell_opened, so reconcile on both messages.
    fn hideCommands(self: *Tabs, owner: *const Tabs) void {
        if (self.catalog_arena == null) return;
        // proto.decode allocates the entire list in our private arena.
        const entries = @constCast(self.catalog);
        var count: usize = 0;
        for (entries, 0..) |info, i| {
            if (owner.inlineCommand(info.shell_id)) continue;
            if (i != count) entries[count] = info;
            count += 1;
        }
        self.catalog = entries[0..count];
    }

    fn hideOnOtherHosts(self: *const Tabs, app: *const App) void {
        const host = app.host orelse return;
        for (host.workspace.hosts.items) |h| if (h != host) h.app.local.hideCommands(self);
    }

    pub fn handle(self: *Tabs, app: *App, line: []u8) void {
        defer app.gpa.free(line);
        const c = self.conn orelse return;
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const msg = proto.decode(proto.DaemonMsg, arena.allocator(), line) catch return;
        const original = self.state;
        const scroll = self.scroll_mode;
        var switched = false;
        for (self.parked.items, 0..) |s, i| {
            const matches = switch (msg) {
                .shell_opened => |m| m.request_id == s.request_id,
                .err => |m| m.request_id == s.request_id,
                inline .shell_output, .shell_exited, .shell_snapshot => |m| m.shell_id == s.shell_id,
                else => false,
            };
            if (matches) {
                self.state = self.parked.swapRemove(i);
                switched = true;
                break;
            }
        }
        defer if (switched) {
            if (self.state) |s| self.parked.appendAssumeCapacity(s);
            self.state = original;
            self.scroll_mode = scroll;
        };
        const state = self.state;
        for (self.captures.items, 0..) |*capture, i| switch (msg) {
            .shell_opened => |opened| if (opened.request_id == capture.request) {
                capture.id = opened.shell_id;
                self.hideOnOtherHosts(app);
                return;
            },
            .shell_exited => |exit| if (capture.id == exit.shell_id) {
                _ = self.captures.swapRemove(i);
                app.copyCommand(exit.output);
                break;
            },
            .err => |err| if (err.request_id == capture.request) {
                _ = self.captures.swapRemove(i);
                app.setNotice("{s}", .{err.msg});
                return;
            },
            else => break,
        };
        switch (msg) {
            .shell_list_result => |list| {
                self.ready = true;
                // proto.decode owns all strings in this arena.
                if (self.catalog_arena) |a| a.deinit();
                self.catalog_arena = arena;
                arena = .init(app.gpa);
                self.catalog = list.shells;
                if (state) |s| if (s.attached and !s.finished and self.indexOf(s.shell_id.?) == null) self.leave(app);
                self.hideCommands(self);
                if (app.host) |host| for (host.workspace.hosts.items) |h| {
                    if (h != host) self.hideCommands(&h.app.local);
                };
                app.restoreShell();
                app.saved_shell = null;
            },
            .shell_opened => |opened| {
                if (state == null or state.?.request_id != opened.request_id) {
                    if (state == null or state.?.shell_id != opened.shell_id)
                        c.send(.{ .shell_detach = .{ .shell_id = opened.shell_id } }) catch {};
                    return;
                }
                state.?.shell_id = opened.shell_id;
                state.?.attached = true;
                if (state.?.inline_sid != null) self.hideOnOtherHosts(app);
            },
            .shell_snapshot => |snap| {
                const s = state orelse return;
                if (!s.attached or s.shell_id != snap.shell_id) return;
                shell.restoreSnapshot(app, s, snap);
                if (s.emulator == null) return self.leave(app);
                if (s.pending.items.len != 0) {
                    shell.sendInputOn(app, c, s, s.pending.items);
                    s.pending.clearRetainingCapacity();
                }
            },
            .shell_output => |out| shell.feedOutput(app, c, if (state != null and state.?.shell_id == out.shell_id) state else null, out),
            .shell_exited => |exit| if (state) |s| {
                if (s.shell_id != exit.shell_id) return;
                s.finished = true;
                if (s.capture) app.copyCommand(exit.output);
                if (s.command.len == 0 or s.capture) return self.leave(app);
                s.exit_code = exit.code;
            },
            .err => |err| if (state) |s| {
                if (err.request_id == s.request_id) self.fail(app, err.msg);
            },
            else => {},
        }
    }

    fn indexOf(self: *const Tabs, id: u64) ?usize {
        for (self.catalog, 0..) |info, i| if (info.shell_id == id) return i;
        return null;
    }

    /// The local tabs follow all the roots. Cross the boundary only
    /// when the normal session traversal would wrap.
    pub fn cycle(self: *Tabs, app: *App, direction: i8) bool {
        const tabs = self.catalog;
        if (tabs.len == 0) return false;
        if (self.state) |state| {
            if (state.shell_id) |id| if (self.indexOf(id)) |i| {
                if ((direction > 0 and i + 1 < tabs.len) or (direction < 0 and i > 0)) {
                    self.select(app, tabs[if (direction > 0) i + 1 else i - 1].shell_id);
                    return true;
                }
            };
            const target = tui.nextRootTabSid(app, 0, direction) orelse app.view.sid;
            app.chooseTab(null, target, null);
            return true;
        }
        const edge = tui.nextRootTabSid(app, 0, -direction);
        if (edge != null and edge.? != app.rootSessionId(app.view.sid)) return false;
        self.select(app, tabs[if (direction > 0) 0 else tabs.len - 1].shell_id);
        return true;
    }

    fn send(self: *Tabs, app: *App, bytes: []const u8) void {
        const state = self.state orelse return;
        if (state.live() == null) {
            state.pending.appendSlice(app.gpa, bytes) catch {};
            return;
        }
        shell.sendInputOn(app, self.conn.?, state, bytes);
    }

    pub fn key(self: *Tabs, app: *App, k: vaxis.Key) void {
        const state = self.state orelse return;
        const emulator = state.live();
        if (state.finished) {
            if (k.codepoint == vaxis.Key.enter or k.codepoint == vaxis.Key.escape or k.codepoint == 'q') return self.leave(app);
            if (k.codepoint == 'y') {
                const em = emulator orelse return;
                const text = em.terminal.screens.active.dumpStringAllocUnwrapped(app.gpa, .{ .screen = .{} }) catch return;
                defer app.gpa.free(text);
                app.copyCommand(std.mem.trimEnd(u8, text, " \n"));
                return self.leave(app);
            }
            if (emulator) |em| switch (k.codepoint) {
                'k', vaxis.Key.up => em.scroll(-1),
                'j', vaxis.Key.down => em.scroll(1),
                vaxis.Key.page_up => em.scroll(-@as(isize, em.rows())),
                vaxis.Key.page_down => em.scroll(em.rows()),
                else => {},
            };
            return;
        }
        if (app.shell_prefix_pending) {
            app.shell_prefix_pending = false;
            if (app.shell_prefix.matches(k)) return self.send(app, &.{app.shell_prefix.literal()});
            if (!k.mods.alt and !k.mods.ctrl and !k.mods.super) switch (k.codepoint) {
                'n' => return app.cycleTab(1),
                'p' => return app.cycleTab(-1),
                '1'...'9' => return app.jumpToTab(k.codepoint - '0'),
                'l' => return self.open(app),
                'c' => {
                    self.switchAway(app);
                    app.newSession() catch app.setNotice("could not create session", .{});
                    return;
                },
                'd' => return self.leave(app),
                'q' => {
                    app.should_quit = true;
                    return;
                },
                '[', vaxis.Key.escape => {
                    self.scroll_mode = true;
                    return;
                },
                else => return,
            };
        } else {
            if (app.shell_prefix.matches(k)) {
                app.shell_prefix_pending = true;
                return;
            }
            if (k.mods.alt and k.codepoint >= '1' and k.codepoint <= '9') return app.jumpToTab(k.codepoint - '0');
            if (@import("keys.zig").optionTabNavigationDirection(k)) |direction| return app.cycleTab(direction);
            if (!self.scroll_mode and emulator != null and !emulator.?.onAlternateScreen() and @import("keys.zig").isNewSessionKey(k)) {
                self.switchAway(app);
                app.newSession() catch app.setNotice("could not create session", .{});
                return;
            }
            if (self.scroll_mode) {
                const em = emulator orelse return;
                switch (k.codepoint) {
                    'k', vaxis.Key.up => em.scroll(-1),
                    'j', vaxis.Key.down => em.scroll(1),
                    vaxis.Key.page_up => em.scroll(-@as(isize, em.rows())),
                    vaxis.Key.page_down => em.scroll(em.rows()),
                    'i', 'a', 'G', vaxis.Key.escape, vaxis.Key.enter => {
                        em.scrollToBottom();
                        self.scroll_mode = false;
                    },
                    'q' => self.leave(app),
                    else => {},
                }
                return;
            }
        }
        const em = emulator orelse return shell.holdKey(state, k);
        if (k.matches(vaxis.Key.escape, .{}) and !em.onAlternateScreen()) {
            self.scroll_mode = true;
            return;
        }
        em.scrollToBottom();
        var out: std.Io.Writer.Allocating = .init(app.gpa);
        defer out.deinit();
        em.encodeKey(&out.writer, k) catch return;
        self.send(app, out.written());
    }

    pub fn paste(self: *Tabs, app: *App, text: []u8) void {
        if (self.scroll_mode or self.state.?.finished) return;
        const em = self.state.?.live() orelse {
            app.bell_pending = true;
            return;
        };
        em.scrollToBottom();
        var out: std.Io.Writer.Allocating = .init(app.gpa);
        defer out.deinit();
        em.encodePaste(&out.writer, text) catch return;
        self.send(app, out.written());
    }

    pub fn mouse(self: *Tabs, app: *App, m: vaxis.Mouse) void {
        const state = self.state orelse return;
        const em = state.live() orelse return;
        const row = @as(i32, m.row) - state.screen_top;
        if (row < 0 or row >= state.screen_height or m.col < 0 or m.col >= em.cols()) return;
        if (em.tracksMouse() and !self.scroll_mode and !self.state.?.finished) {
            const grid = shell.gridSize(app, 0);
            var out: std.Io.Writer.Allocating = .init(app.gpa);
            defer out.deinit();
            em.encodeMouse(&out.writer, m, @intCast(m.col), @intCast(row), grid.cell_width, grid.cell_height) catch return;
            self.send(app, out.written());
        } else if (m.button == .wheel_up or m.button == .wheel_down) {
            em.scroll(if (m.button == .wheel_up) -3 else 3);
        }
    }

    pub fn draw(self: *Tabs, app: *App, win: vaxis.Window, arena: std.mem.Allocator, pane_label: []const vaxis.Segment) !void {
        const state = self.state orelse return;
        const grid = shell.gridSize(app, 0);
        const bar = win.child(.{ .y_off = win.height - 1, .height = 1 });
        bar.fill(.{ .style = Palette.status_bar });
        const status = if (state.finished) (if (state.exit_code) |code| try std.fmt.allocPrint(arena, " local · exit {d} · press Enter to return · y copy", .{code}) else " local · stopped · press Enter to return · y copy") else if (app.shell_prefix_pending) " local shell · w panes · 1-9 tab · n/p next/prev · l local shell · c session · d return · q detach" else if (self.scroll_mode) " local shell · scroll · i resume" else if (state.live() == null) " opening local shell…" else " local shell";
        const cwd = if (state.inline_sid != null) app.localShellCwd() else if (state.shell_id) |id| if (self.indexOf(id)) |i| self.catalog[i].cwd else "" else "";
        const prefix = bar.print(pane_label, .{ .wrap = .none });
        _ = bar.print(&.{
            .{ .text = status, .style = Palette.status_approval },
            .{ .text = "  ", .style = Palette.status_bar },
            .{ .text = if (app.notice.items.len > 0) app.notice.items else cwd, .style = if (app.notice.items.len > 0) Palette.status_notice else Palette.status_bar },
        }, .{ .col_offset = prefix.col, .wrap = .none });
        const live = state.live();
        if (live) |em| if (!state.finished and (grid.cols != state.sent_cols or grid.rows != state.sent_rows)) {
            try em.resize(grid.cols, grid.rows);
            self.conn.?.send(.{ .shell_resize = .{ .shell_id = state.shell_id.?, .cols = grid.cols, .rows = grid.rows, .cell_width = grid.cell_width, .cell_height = grid.cell_height } }) catch return;
            state.sent_cols = grid.cols;
            state.sent_rows = grid.rows;
        };
        // A standalone split has no conversation of its own. Drawing
        // app.view here could duplicate a neighbour's private transcript.
        if (state.inline_sid == null and app.host != null and app.host.?.workspace.panes.active()) {
            state.screen_height = grid.rows;
            state.screen_top = @intCast(app.tabBarRows());
        } else {
            state.screen_height = if (live) |em| @min(em.inlineRows(), grid.rows) else 1;
            state.screen_top = try @import("draw.zig").drawShellContext(app, win, arena, grid.rows - state.screen_height);
        }
        const em = live orelse return win.hideCursor();
        try em.draw(arena, win.child(.{ .y_off = state.screen_top, .height = state.screen_height }));
        if (self.scroll_mode or state.finished) win.hideCursor();
    }
};
