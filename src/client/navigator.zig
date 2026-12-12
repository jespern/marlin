//! Snapshot labels while the picker is open. An upsert must never redirect
//! Enter to whatever moved into the selected row.
const std = @import("std");
const tui = @import("tui.zig");
const commands = @import("commands.zig");

const Action = union(enum) {
    tab: struct { host: ?*tui.Host, sid: u64, shell_id: ?u64 = null },
    command: []const u8,
};

pub const Navigator = struct {
    memory: ?std.heap.ArenaAllocator = null,
    labels: []const []const u8 = &.{},
    actions: []const Action = &.{},

    pub fn clear(self: *Navigator) void {
        if (self.memory) |m| m.deinit();
        self.* = .{};
    }

    pub fn open(self: *Navigator, app: *tui.App, query: []const u8) !void {
        self.clear();
        errdefer self.clear();
        self.memory = .init(app.gpa);
        const a = self.memory.?.allocator();
        var labels: std.ArrayList([]const u8) = .empty;
        var actions: std.ArrayList(Action) = .empty;
        const hosts = if (app.host) |h| h.workspace.hosts.items else &.{};
        for (0..@max(1, hosts.len)) |n| {
            const h = if (hosts.len == 0) null else hosts[n];
            const owner = if (h) |host| &host.app else app;
            const name = if (h) |host| host.name() else "local";
            const row = if (hosts.len > 1)
                try std.fmt.allocPrint(a, "host · {s} · {s}", .{ name, h.?.tab_mark })
            else
                try std.fmt.allocPrint(a, "host · {s}", .{name});
            try labels.append(a, row);
            try actions.append(a, .{ .tab = .{ .host = h, .sid = owner.view.sid } });
        }
        // Host names take precedence over matching model or directory names.
        for (0..@max(1, hosts.len)) |n| {
            const h = if (hosts.len == 0) null else hosts[n];
            const owner = if (h) |host| &host.app else app;
            const name = if (h) |host| host.name() else "local";
            for (owner.sessions.items) |s| {
                try labels.append(a, try std.fmt.allocPrint(a, "{s} · {s} · {s} · {s}", .{
                    name, if (s.title.len != 0) s.title else "session", s.cwd, s.model,
                }));
                try actions.append(a, .{ .tab = .{ .host = h, .sid = s.sid } });
            }
        }
        for (app.local.catalog, 1..) |shell, n| {
            try labels.append(a, try std.fmt.allocPrint(a, "local shell {d} · {s} · {s}", .{ n, shell.title, shell.cwd }));
            try actions.append(a, .{ .tab = .{ .host = null, .sid = 0, .shell_id = shell.shell_id } });
        }
        for (commands.composer_commands) |cmd| {
            try labels.append(a, try std.fmt.allocPrint(a, "{s}{s} · {s}", .{ cmd.name, cmd.usage, cmd.description }));
            try actions.append(a, .{ .command = cmd.name });
        }
        self.labels = labels.items;
        self.actions = actions.items;
        app.openPicker(.navigator);
        try app.picker_filter.appendSlice(app.gpa, query);
    }

    pub fn apply(self: *Navigator, app: *tui.App, label: []const u8) void {
        for (self.labels, self.actions) |entry, action| {
            if (entry.ptr != label.ptr) continue;
            defer self.clear();
            switch (action) {
                .tab => |tab| {
                    const owner = if (tab.host) |h| &h.app else app;
                    if (tab.shell_id == null and tab.sid != owner.view.sid and owner.sessionSummary(tab.sid) == null)
                        return app.setNotice("session closed", .{});
                    app.chooseTab(tab.host, tab.sid, tab.shell_id);
                },
                .command => |command| {
                    if (!app.view.editor.isEmpty()) return app.setNotice("draft kept · clear it before inserting a command", .{});
                    app.view.editor.insertSlice(command);
                    app.view.editor.insertSlice(" ");
                    app.mode = .insert;
                },
            }
            return;
        }
    }
};
