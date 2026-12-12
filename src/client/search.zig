//! Search for the TUI: readline-style reverse history search over authored
//! prompts (Ctrl+R) and durable transcript search across sessions
//! (`/search`), including the jump that refocuses a session around a hit.
//! Split out of tui.zig; everything here operates on a `*tui.App` and the
//! methods are re-exposed there.

const std = @import("std");
const proto = @import("../core/proto.zig");
const session_handle = @import("../core/session_handle.zig");
const tui = @import("tui.zig");
const App = tui.App;
const PickerKind = tui.PickerKind;
const initial_replay_blocks = tui.initial_replay_blocks;
const deinitPlan = tui.deinitPlan;
const Editor = @import("editor.zig");
const shell_tab = @import("shell_tab.zig");

/// Search a shell session's transcript rows (conversation and terminal),
/// then show the newest match; n/N step through the rest.
fn searchLines(self: *App, query: []const u8) void {
    self.picker = null;
    self.clearSearchHits();
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const width: u16 = @intCast(std.math.clamp(self.term_cols, 1, std.math.maxInt(u16)));
    const lines = tui.layoutView(arena.allocator(), self, width) catch return;
    for (0..lines.len()) |index| {
        const text = @import("render.zig").lineText(arena.allocator(), lines.at(index)) catch continue;
        if (containsIgnoreCase(text, query) != null) self.search.line_hits.append(self.gpa, index) catch return;
    }
    self.picker_filter.clearRetainingCapacity();
    const count = self.search.line_hits.items.len;
    if (count == 0) {
        self.setNotice("no match for '{s}'", .{query});
        return;
    }
    self.search.cursor = count - 1;
    self.setNotice("{d} match{s} · n/N to step", .{ count, if (count == 1) "" else "es" });
    jumpToLine(self, self.search.line_hits.items[count - 1]);
}

/// Bring transcript line `line` into view in normal mode and highlight it.
fn jumpToLine(self: *App, line: usize) void {
    self.mode = .normal;
    self.search.highlight_line = line;
    const total = self.view.last_total_lines;
    const view_h = @max(self.view.last_view_h, 1);
    // Center it where possible; draw clamps to the transcript's extent.
    const bottom_gap = (total -| 1) -| line;
    self.view.scroll_up = bottom_gap -| (view_h / 2);
    self.refresh_requested = true;
}

pub const SearchHitOwned = struct {
    host: ?*tui.Host = null,
    sid: u64,
    seq: u64,
    label: []u8,

    fn deinit(self: *SearchHitOwned, gpa: std.mem.Allocator) void {
        gpa.free(self.label);
    }
};

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i <= haystack.len - needle.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Small, allocation-free fuzzy matcher for authored-input recall. FTS is
/// intentionally not involved: Ctrl+R should match sparse subsequences and
/// reward word starts/contiguous runs like a shell-history picker.
pub fn fuzzyHistoryScore(candidate: []const u8, query: []const u8) ?i64 {
    if (query.len == 0) return 0;
    var at: usize = 0;
    var previous: ?usize = null;
    var score: i64 = 0;
    for (query) |query_byte| {
        const q = std.ascii.toLower(query_byte);
        var found: ?usize = null;
        while (at < candidate.len) : (at += 1) {
            if (std.ascii.toLower(candidate[at]) == q) {
                found = at;
                break;
            }
        }
        const index = found orelse return null;
        score += 10;
        if (previous) |prev| {
            if (index == prev + 1) score += 12;
        }
        if (index == 0 or std.ascii.isWhitespace(candidate[index - 1]) or
            std.mem.indexOfScalar(u8, "/_-.:", candidate[index - 1]) != null)
            score += 8;
        score -= @intCast(@min(index, 100));
        previous = index;
        at = index + 1;
    }
    score -= @intCast(@min(candidate.len / 16, 100));
    return score;
}

pub fn clearTranscriptForSearch(self: *App) void {
    self.clearHistoryBackfill();
    for (self.view.blocks.items) |*rendered| rendered.deinit(self.gpa);
    self.view.blocks.clearRetainingCapacity();
    self.view.delta.clearRetainingCapacity();
    self.view.reasoning_delta.clearRetainingCapacity();
    deinitPlan(self.gpa, &self.view.plan);
    self.view.layout_cache.reset(self.gpa);
    self.view.tail_layout_cache.reset(self.gpa);
    self.view.stream_layout_cache.reset(self.gpa);
    self.view.layout_epoch +%= 1;
    self.view.last_seq = 0;
    self.view.oldest_seq = 0;
    self.view.history_complete = false;
    self.view.history_loading = true;
    self.view.history_before_seq = 0;
    self.view.history_after_seq = 0;
    self.view.history_tail_reload = true;
    self.view.history_has_newer = false;
    self.view.history_page_failed = false;
    self.view.scroll_up = 0;
    self.view.last_total_lines = 0;
    self.view.last_first_visible = 0;
    self.search.highlight_line = null;
    self.copy_cursor = null;
    self.view.sel_anchor = null;
}

pub fn jumpToSearchHit(self: *App, sid: u64, seq: u64) !void {
    if (sid == self.view.sid) {
        for (self.view.blocks.items) |rendered| {
            if (rendered.seq != seq) continue;
            self.search.target_seq = seq;
            self.search.highlight_line = null;
            var handle_buf: session_handle.Full = undefined;
            self.setNotice("match → {s}:{d}", .{ self.displaySessionHandle(&handle_buf, sid), seq });
            return;
        }
    }
    if (sid != self.view.sid) {
        try self.focusSession(sid, true);
    } else {
        self.conn.send(.{ .unsub = .{ .sid = sid } }) catch {};
    }

    self.clearTranscriptForSearch();
    self.search.target_seq = seq;
    try self.conn.send(.{ .sub = .{
        .sid = sid,
        .tail_limit = initial_replay_blocks,
        .around_seq = seq,
        .prompt_history_limit = Editor.max_history_entries,
    } });
    self.rememberSession(sid);
    var handle_buf: session_handle.Full = undefined;
    self.setNotice("match → {s}:{d}", .{ self.displaySessionHandle(&handle_buf, sid), seq });
}

pub fn beginHistorySearch(self: *App) void {
    if (self.history_search.active) {
        self.cycleHistorySearch();
        return;
    }
    self.history_search.draft.clearRetainingCapacity();
    self.history_search.draft.appendSlice(self.gpa, self.view.editor.text.items) catch return;
    self.history_search.draft_cursor = self.view.editor.cursor;
    self.history_search.query.clearRetainingCapacity();
    self.history_search.match = null;
    self.history_search.active = true;
    self.refreshHistorySearch(true);
    self.conn.send(.{ .input_history = .{
        .sid = self.view.sid,
        .limit = Editor.max_history_entries,
    } }) catch {
        // The already-seeded current-session history remains useful when
        // a reconnect races the shortcut.
        self.setNotice("session input history unavailable", .{});
    };
}

pub fn refreshHistorySearch(self: *App, from_newest: bool) void {
    if (!self.history_search.active) return;
    const previous = self.history_search.match;
    var index = if (from_newest)
        self.view.editor.history.items.len
    else
        (self.history_search.match orelse self.view.editor.history.items.len);
    while (index > 0) {
        index -= 1;
        const candidate = self.view.editor.history.items[index];
        if (fuzzyHistoryScore(candidate, self.history_search.query.items) == null) continue;
        self.history_search.match = index;
        self.view.editor.replaceText(candidate);
        return;
    }
    if (!from_newest and previous != null) return;
    self.history_search.match = null;
    self.view.editor.replaceText(self.history_search.draft.items);
    self.view.editor.cursor = @min(self.history_search.draft_cursor, self.view.editor.text.items.len);
}

pub fn cycleHistorySearch(self: *App) void {
    self.refreshHistorySearch(false);
}

pub fn cancelHistorySearch(self: *App) void {
    if (!self.history_search.active) return;
    self.view.editor.replaceText(self.history_search.draft.items);
    self.view.editor.cursor = @min(self.history_search.draft_cursor, self.view.editor.text.items.len);
    self.finishHistorySearch();
}

pub fn acceptHistorySearch(self: *App) void {
    if (!self.history_search.active) return;
    self.finishHistorySearch();
}

pub fn finishHistorySearch(self: *App) void {
    self.history_search.active = false;
    self.history_search.query.clearRetainingCapacity();
    self.history_search.draft.clearRetainingCapacity();
    self.history_search.match = null;
}

pub fn clearSearchHits(self: *App) void {
    self.search.line_hits.clearRetainingCapacity();
    for (self.search.hits.items) |*hit| hit.deinit(self.gpa);
    self.search.hits.clearRetainingCapacity();
    self.search.labels.clearRetainingCapacity();
    self.search.cursor = 0;
}

pub fn openSearchPrompt(self: *App, session_id: u64) void {
    self.clearSearchHits();
    self.search.scope_sid = session_id;
    self.search.all_hosts = false;
    self.search.waiting = 0;
    self.search.pending = false;
    self.openPicker(.search_prompt);
}

pub fn cancel(self: *App) void {
    self.search.pending = false;
    self.search.waiting = 0;
    const owner = self.host orelse return;
    for (owner.workspace.hosts.items) |h| {
        if (h.search_target == self) h.search_target = null;
    }
}

fn nextId(host: ?*tui.Host) u64 {
    const h = host orelse return 0;
    h.search_id +%= 1;
    return h.search_id;
}

pub fn submitSearch(self: *App) void {
    const query = std.mem.trim(u8, self.picker_filter.items, " \t\r\n");
    if (query.len == 0 or self.search.pending) return;
    if (shell_tab.active(self) and self.search.scope_sid == self.view.sid) return searchLines(self, query);
    if (query.len > 4096) return self.setNotice("search query is too long", .{});
    self.search.pending = true;
    if (self.search.all_hosts and self.host != null) {
        const hosts = self.host.?.workspace.hosts.items;
        for (hosts) |h| {
            if (h.app.reconnecting or h.search_target != null or (&h.app != self and h.app.search.pending)) continue;
            h.app.conn.send(.{ .search = .{ .request_id = nextId(h), .query = query, .limit = 100 } }) catch continue;
            h.search_target = self;
            self.search.waiting += 1;
        }
        if (self.search.waiting == 0) self.search.pending = false;
        if (self.search.waiting != hosts.len) self.setNotice("searching {d} of {d} hosts", .{ self.search.waiting, hosts.len });
        return;
    }
    if (self.host) |h| {
        if (h.search_target != null) {
            self.search.pending = false;
            return self.setNotice("search already in progress on this host", .{});
        }
    }
    self.conn.send(.{ .search = .{
        .request_id = nextId(self.host),
        .query = query,
        .sid = self.search.scope_sid,
        .limit = 100,
    } }) catch {
        self.search.pending = false;
        self.setNotice("could not search transcript", .{});
    };
}

pub fn lost(h: *tui.Host) void {
    const target = h.search_target orelse {
        h.app.search.pending = false;
        return;
    };
    h.search_target = null;
    if (!target.search.pending or !target.search.all_hosts) return;
    target.search.waiting -|= 1;
    target.setNotice("{s} disconnected during search", .{h.name()});
    if (target.search.waiting == 0) finish(target);
}

pub fn replaceSearchHits(source: *App, result: @FieldType(proto.DaemonMsg, "search_result")) void {
    const destination = if (source.host) |h| h.search_target else null;
    const self = destination orelse source;
    if (!self.search.pending or result.sid != self.search.scope_sid) return;
    if (source.host) |h| {
        if (result.request_id != 0 and result.request_id != h.search_id) return;
        if (result.request_id == 0 and !std.mem.eql(u8, result.query, std.mem.trim(u8, self.picker_filter.items, " \t\r\n"))) return;
        h.search_target = null;
    }
    if (destination != null) {
        if (!self.search.all_hosts) return;
        self.search.waiting -|= 1;
    } else self.clearSearchHits();
    for (result.hits) |hit| {
        source.rememberSession(hit.sid);
        var handle_buf: session_handle.Full = undefined;
        const location = if (hit.title.len > 0) hit.title else hit.cwd;
        const label = std.fmt.allocPrint(self.gpa, "{s}{s}{s}:{d} · {s} · {s} · {s}", .{
            if (destination != null) source.host.?.name() else "",
            if (destination != null) " · " else "",
            source.displaySessionHandle(&handle_buf, hit.sid),
            hit.seq,
            location,
            @tagName(hit.kind),
            hit.snippet,
        }) catch continue;
        self.search.hits.append(self.gpa, .{
            .host = if (destination != null) source.host else null,
            .sid = hit.sid,
            .seq = hit.seq,
            .label = label,
        }) catch {
            self.gpa.free(label);
            continue;
        };
        self.search.labels.append(self.gpa, label) catch {
            var removed = self.search.hits.pop().?;
            removed.deinit(self.gpa);
        };
    }
    if (self.search.waiting == 0) finish(self);
}

fn finish(self: *App) void {
    self.search.pending = false;
    if (self.search.hits.items.len == 0) {
        self.picker = null;
        self.picker_filter.clearRetainingCapacity();
        self.setNotice("no transcript matches", .{});
        return;
    }
    self.picker_kind = .search;
    self.picker = 0;
    self.picker_filter.clearRetainingCapacity();
}

pub fn selectSearchHit(self: *App, label: []const u8) ?SearchHitOwned {
    for (self.search.hits.items, 0..) |hit, index| {
        if (!std.mem.eql(u8, hit.label, label)) continue;
        self.search.cursor = index;
        return hit;
    }
    return null;
}

pub fn nextSearchHit(self: *App, direction: i8) void {
    if (self.search.line_hits.items.len > 0) {
        const lines = self.search.line_hits.items.len;
        self.search.cursor = if (direction < 0)
            (self.search.cursor + lines - 1) % lines
        else
            (self.search.cursor + 1) % lines;
        return jumpToLine(self, self.search.line_hits.items[self.search.cursor]);
    }
    const len = self.search.hits.items.len;
    if (len == 0) {
        self.setNotice("no active search · press /", .{});
        return;
    }
    self.search.cursor = if (direction < 0)
        (self.search.cursor + len - 1) % len
    else
        (self.search.cursor + 1) % len;
    const hit = self.search.hits.items[self.search.cursor];
    visit(self, hit);
}

pub fn visit(self: *App, hit: SearchHitOwned) void {
    const target = if (hit.host) |h| &h.app else self;
    if (target.reconnecting) return self.setNotice("host offline", .{});
    target.jumpToSearchHit(hit.sid, hit.seq) catch return self.setNotice("could not open search match", .{});
    if (hit.host) |h| h.workspace.focus = h;
}
