//! Multi-line input editor for the TUI prompt (M3 REPL upgrades).
//!
//! Replaces vaxis.widgets.TextInput (single-line gap buffer) with a plain
//! contiguous buffer + byte cursor. Design:
//!
//! - Logical text may contain '\n' (Alt+Enter / Ctrl+J inserts one).
//! - Display soft-wraps at the given width; the box grows 1..max_rows rows.
//! - Large text pastes become "[paste #N: X lines]" chips whose raw bytes are
//!   expanded on submit. Staged images appear as "[image #N]" placeholders;
//!   intact placeholders are display-only and stripped from submitted text.
//! - History: Up at the first row / Down at the last row walk previous
//!   submissions; the in-progress draft is saved and restored. History is
//!   restored from the daemon separately from transcript paging.
//! - Cursor movement is codepoint-wise (UTF-8 safe, grapheme-naive: wide
//!   glyphs move as units because we step codepoints, but ZWJ sequences
//!   may take several presses — acceptable for a prompt).

const std = @import("std");
const vaxis = @import("vaxis");
const render = @import("render.zig");

pub const Editor = @This();

pub const max_rows: usize = 8;
/// Pastes larger than this (bytes or lines) become chips.
pub const chip_bytes: usize = 400;
pub const chip_lines: usize = 4;

gpa: std.mem.Allocator,
text: std.ArrayList(u8) = .empty,
/// Byte offset into `text`; always on a codepoint boundary.
cursor: usize = 0,
/// Raw paste payloads, 1-indexed by chip label.
pastes: std.ArrayList([]u8) = .empty,
/// Staged image placeholder ids currently known to this draft.
image_ids: std.ArrayList(usize) = .empty,
/// Previous submissions, oldest first.
history: std.ArrayList([]u8) = .empty,
history_bytes: usize = 0,
/// Non-null while walking history: index into `history`.
hist_idx: ?usize = null,
/// Draft saved when history walking began.
draft: ?[]u8 = null,
/// Column the cursor "wants" during vertical movement.
goal_col: ?usize = null,
/// Undo/redo snapshots (vim `u` / Ctrl+R). Insert-mode typing is grouped:
/// the TUI snapshots once at each normal→insert transition and before every
/// normal-mode mutation.
undo_stack: std.ArrayList(UndoState) = .empty,
redo_stack: std.ArrayList(UndoState) = .empty,

const UndoState = struct { text: []u8, cursor: usize };
const max_undo_states = 100;
pub const max_history_entries: usize = 200;
pub const max_history_bytes: usize = 2 * 1024 * 1024;
pub const max_history_entry_bytes: usize = 256 * 1024;

pub fn init(gpa: std.mem.Allocator) Editor {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Editor) void {
    for (self.undo_stack.items) |st| self.gpa.free(st.text);
    self.undo_stack.deinit(self.gpa);
    for (self.redo_stack.items) |st| self.gpa.free(st.text);
    self.redo_stack.deinit(self.gpa);
    self.text.deinit(self.gpa);
    for (self.pastes.items) |p| self.gpa.free(p);
    self.pastes.deinit(self.gpa);
    self.image_ids.deinit(self.gpa);
    for (self.history.items) |h| self.gpa.free(h);
    self.history.deinit(self.gpa);
    if (self.draft) |d| self.gpa.free(d);
}

pub fn isEmpty(self: *const Editor) bool {
    return self.text.items.len == 0;
}

pub fn isWalkingHistory(self: *const Editor) bool {
    return self.hist_idx != null;
}

// ---------------------------------------------------------------- history --

/// Record a submitted message (called for our own submits AND for replayed
/// user_msg blocks, so history persists across reboots). Exact duplicates
/// collapse to their newest occurrence, matching shell-history recall.
pub fn pushHistory(self: *Editor, entry: []const u8) void {
    if (entry.len == 0 or entry.len > max_history_entry_bytes) return;
    var i: usize = 0;
    while (i < self.history.items.len) {
        if (!std.mem.eql(u8, self.history.items[i], entry)) {
            i += 1;
            continue;
        }
        const duplicate = self.history.orderedRemove(i);
        self.history_bytes -= duplicate.len;
        self.gpa.free(duplicate);
        if (self.hist_idx) |idx| self.hist_idx = if (idx <= i) idx else idx - 1;
        break;
    }
    while (self.history.items.len >= max_history_entries or
        self.history_bytes > max_history_bytes - entry.len)
    {
        const oldest = self.history.orderedRemove(0);
        self.history_bytes -= oldest.len;
        self.gpa.free(oldest);
        if (self.hist_idx) |idx| self.hist_idx = if (idx == 0) null else idx - 1;
    }
    const owned = self.gpa.dupe(u8, entry) catch return;
    self.history_bytes += owned.len;
    self.history.append(self.gpa, owned) catch {
        self.history_bytes -= owned.len;
        self.gpa.free(owned);
    };
}

pub fn clearHistory(self: *Editor) void {
    for (self.history.items) |entry| self.gpa.free(entry);
    self.history.clearRetainingCapacity();
    self.history_bytes = 0;
    self.hist_idx = null;
    if (self.draft) |draft| self.gpa.free(draft);
    self.draft = null;
}

/// Drop the most recent history entry if it matches `entry` (used when
/// pulling a queued message back into the composer so a subsequent Up does
/// not recall a duplicate of it).
pub fn removeLastMatchingHistory(self: *Editor, entry: []const u8) void {
    if (self.history.items.len == 0) return;
    const last_idx = self.history.items.len - 1;
    if (!std.mem.eql(u8, self.history.items[last_idx], entry)) return;
    const removed = self.history.pop().?;
    self.history_bytes -= removed.len;
    self.gpa.free(removed);
    if (self.hist_idx) |idx| {
        if (idx >= self.history.items.len) {
            self.hist_idx = if (self.history.items.len == 0) null else self.history.items.len - 1;
        }
    }
}

fn histPrev(self: *Editor) void {
    if (self.history.items.len == 0) return;
    if (self.hist_idx == null) {
        // Entering history: stash the draft.
        if (self.draft) |d| self.gpa.free(d);
        self.draft = self.gpa.dupe(u8, self.text.items) catch return;
        self.hist_idx = self.history.items.len;
    }
    if (self.hist_idx.? == 0) return;
    self.hist_idx = self.hist_idx.? - 1;
    self.setText(self.history.items[self.hist_idx.?]);
}

fn histNext(self: *Editor) void {
    const idx = self.hist_idx orelse return;
    if (idx + 1 < self.history.items.len) {
        self.hist_idx = idx + 1;
        self.setText(self.history.items[self.hist_idx.?]);
    } else {
        // Past the newest: restore the draft.
        self.hist_idx = null;
        const d = self.draft orelse {
            self.setText("");
            return;
        };
        self.draft = null;
        self.setText(d);
        self.gpa.free(d);
    }
}

fn setText(self: *Editor, s: []const u8) void {
    self.text.clearRetainingCapacity();
    self.text.appendSlice(self.gpa, s) catch {};
    self.cursor = self.text.items.len;
    self.goal_col = null;
}

/// Replace the current draft with a selected history entry. Unlike walking
/// history with Up/Down, a picker selection is an explicit new draft.
pub fn replaceText(self: *Editor, s: []const u8) void {
    self.setText(s);
    self.hist_idx = null;
    if (self.draft) |draft| {
        self.gpa.free(draft);
        self.draft = null;
    }
}

// ------------------------------------------------------------------ paste --

/// Bracketed-paste arrival. Small pastes insert inline (newlines and all —
/// the editor is multi-line now); big ones become chips.
pub fn paste(self: *Editor, data: []const u8) void {
    const nlines = 1 + std.mem.count(u8, data, "\n");
    if (data.len <= chip_bytes and nlines <= chip_lines) {
        self.insertSlice(data);
        return;
    }
    const owned = self.gpa.dupe(u8, data) catch return;
    self.pastes.append(self.gpa, owned) catch {
        self.gpa.free(owned);
        return;
    };
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "[paste #{d}: {d} lines]", .{
        self.pastes.items.len, nlines,
    }) catch return;
    self.insertSlice(label);
}

pub fn insertImagePlaceholder(self: *Editor, index: usize) void {
    var label_buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "[image #{d}]", .{index}) catch return;
    if (!self.hasImageId(index)) {
        self.image_ids.append(self.gpa, index) catch {};
    }
    if (self.cursor > 0 and !std.ascii.isWhitespace(self.text.items[self.cursor - 1])) self.insertSlice(" ");
    self.insertSlice(label);
    if (self.cursor == self.text.items.len or !std.ascii.isWhitespace(self.text.items[self.cursor])) self.insertSlice(" ");
}

pub fn hasImageId(self: *const Editor, id: usize) bool {
    return std.mem.indexOfScalar(usize, self.image_ids.items, id) != null;
}

pub fn removeImageId(self: *Editor, id: usize) void {
    if (std.mem.indexOfScalar(usize, self.image_ids.items, id)) |idx| {
        _ = self.image_ids.swapRemove(idx);
    }
}

pub fn clearImageIds(self: *Editor) void {
    self.image_ids.clearRetainingCapacity();
}

pub fn containsImagePlaceholder(text: []const u8, id: usize) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '[' and std.mem.startsWith(u8, text[i..], "[image #")) {
            if (parseImageLabel(text[i..])) |image| {
                if (image.index == id) return true;
                i += image.label_len - 1;
            }
        }
    }
    return false;
}

pub fn referencesImageId(self: *const Editor, id: usize) bool {
    if (containsImagePlaceholder(self.text.items, id)) return true;
    if (self.draft) |d| if (containsImagePlaceholder(d, id)) return true;
    for (self.undo_stack.items) |st| if (containsImagePlaceholder(st.text, id)) return true;
    for (self.redo_stack.items) |st| if (containsImagePlaceholder(st.text, id)) return true;
    return false;
}

/// Submit-time expansion replaces text-paste chips and removes image
/// placeholders backed by the staged attachment count. Caller owns the
/// returned slice. Resets the editor.
pub fn takeExpandedWithImages(self: *Editor, image_count: usize) ![]u8 {
    return self.takeExpandedImpl(null, image_count, false);
}

/// Submit-time expansion that strips only the exact staged image placeholder
/// ids still attached to this draft. Caller owns the returned slice. Resets
/// the editor.
pub fn takeExpandedWithImageIds(self: *Editor, active_ids: []const usize) ![]u8 {
    return self.takeExpandedImpl(active_ids, 0, false);
}

pub fn takeExpandedSensitive(self: *Editor) ![]u8 {
    return self.takeExpandedImpl(null, 0, true);
}

fn takeExpandedImpl(self: *Editor, active_ids: ?[]const usize, image_count: usize, sensitive: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(self.gpa);
    const t = self.text.items;
    var i: usize = 0;
    while (i < t.len) {
        if (t[i] == '[' and std.mem.startsWith(u8, t[i..], "[paste #")) {
            if (parseChipLabel(t[i..])) |chip| {
                if (chip.index >= 1 and chip.index <= self.pastes.items.len) {
                    try out.appendSlice(self.gpa, self.pastes.items[chip.index - 1]);
                    i += chip.label_len;
                    continue;
                }
            }
        } else if (t[i] == '[' and std.mem.startsWith(u8, t[i..], "[image #")) {
            if (parseImageLabel(t[i..])) |image| {
                const is_active = if (active_ids) |ids|
                    std.mem.indexOfScalar(usize, ids, image.index) != null
                else
                    image.index >= 1 and image.index <= image_count;
                if (is_active) {
                    i += image.label_len;
                    if (out.items.len > 0 and std.ascii.isWhitespace(out.items[out.items.len - 1])) {
                        while (i < t.len and std.ascii.isWhitespace(t[i])) : (i += 1) {}
                    }
                    continue;
                }
            }
        }
        try out.append(self.gpa, t[i]);
        i += 1;
    }
    if (sensitive)
        self.clearSensitive()
    else
        self.clear();
    return out.toOwnedSlice(self.gpa);
}

pub fn takeExpanded(self: *Editor) ![]u8 {
    return self.takeExpandedWithImages(0);
}

const ChipRef = struct { index: usize, label_len: usize };

fn parseChipLabel(s: []const u8) ?ChipRef {
    // "[paste #" already matched by caller; parse digits, then require
    // ": ... ]" with no intervening newline or '['.
    const prefix = "[paste #".len;
    var j: usize = prefix;
    var index: usize = 0;
    var digits: usize = 0;
    while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
        index = index * 10 + (s[j] - '0');
        digits += 1;
    }
    if (digits == 0 or j >= s.len or s[j] != ':') return null;
    while (j < s.len) : (j += 1) {
        if (s[j] == ']') return .{ .index = index, .label_len = j + 1 };
        if (s[j] == '\n' or s[j] == '[') return null;
    }
    return null;
}

fn parseImageLabel(s: []const u8) ?ChipRef {
    const prefix = "[image #".len;
    var j: usize = prefix;
    var index: usize = 0;
    var digits: usize = 0;
    while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
        index = index * 10 + (s[j] - '0');
        digits += 1;
    }
    if (digits == 0 or j >= s.len or s[j] != ']') return null;
    return .{ .index = index, .label_len = j + 1 };
}

pub fn clear(self: *Editor) void {
    self.clearImpl(false);
}

pub fn clearSensitive(self: *Editor) void {
    self.clearImpl(true);
}

fn clearImpl(self: *Editor, sensitive: bool) void {
    for (self.undo_stack.items) |st| {
        if (sensitive) @memset(st.text, 0);
        self.gpa.free(st.text);
    }
    self.undo_stack.clearRetainingCapacity();
    for (self.redo_stack.items) |st| {
        if (sensitive) @memset(st.text, 0);
        self.gpa.free(st.text);
    }
    self.redo_stack.clearRetainingCapacity();
    if (sensitive) {
        @memset(self.text.allocatedSlice(), 0);
        self.text.clearAndFree(self.gpa);
    } else {
        self.text.clearRetainingCapacity();
    }
    self.cursor = 0;
    self.goal_col = null;
    self.hist_idx = null;
    if (self.draft) |d| {
        if (sensitive) @memset(d, 0);
        self.gpa.free(d);
        self.draft = null;
    }
    for (self.pastes.items) |p| {
        if (sensitive) @memset(p, 0);
        self.gpa.free(p);
    }
    self.pastes.clearRetainingCapacity();
    self.image_ids.clearRetainingCapacity();
}

// ---------------------------------------------------------------- editing --

pub fn insertSlice(self: *Editor, data: []const u8) void {
    self.text.insertSlice(self.gpa, self.cursor, data) catch return;
    self.cursor += data.len;
    self.goal_col = null;
    self.hist_idx = null;
}

pub fn insertNewline(self: *Editor) void {
    self.insertSlice("\n");
}

fn prevCpStart(t: []const u8, i: usize) usize {
    if (i == 0) return 0;
    var j = i - 1;
    while (j > 0 and (t[j] & 0b1100_0000) == 0b1000_0000) : (j -= 1) {}
    return j;
}

fn nextCpEnd(t: []const u8, i: usize) usize {
    if (i >= t.len) return t.len;
    const len = std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
    return @min(i + len, t.len);
}

fn nextChip(self: *const Editor, from: usize) ?Range {
    const t = self.text.items;
    var i = from;
    while (i < t.len) : (i += 1) {
        if (t[i] != '[') continue;
        if (std.mem.startsWith(u8, t[i..], "[paste #")) {
            if (parseChipLabel(t[i..])) |chip| {
                if (chip.index >= 1 and chip.index <= self.pastes.items.len) {
                    return .{ .start = i, .end = i + chip.label_len };
                }
            }
        } else if (std.mem.startsWith(u8, t[i..], "[image #")) {
            if (parseImageLabel(t[i..])) |image| {
                if (self.hasImageId(image.index)) {
                    return .{ .start = i, .end = i + image.label_len };
                }
            }
        }
    }
    return null;
}

/// Live chip strictly containing byte offset `pos`.
fn chipContaining(self: *const Editor, pos: usize) ?Range {
    var i: usize = 0;
    while (self.nextChip(i)) |chip| {
        if (chip.start < pos and pos < chip.end) return chip;
        if (chip.start >= pos) break;
        i = chip.end;
    }
    return null;
}

/// Live chip covering byte offset `pos` (including its opening '[').
fn chipAt(self: *const Editor, pos: usize) ?Range {
    var i: usize = 0;
    while (self.nextChip(i)) |chip| {
        if (chip.start <= pos and pos < chip.end) return chip;
        if (chip.start > pos) break;
        i = chip.end;
    }
    return null;
}

/// Expand [start, end) so no live chip is partially deleted.
fn expandRangeOverChips(self: *const Editor, start: usize, end: usize) Range {
    const t = self.text.items;
    var lo = @min(start, t.len);
    var hi = @min(@max(end, lo), t.len);
    if (hi == lo) return .{ .start = lo, .end = hi };
    var i: usize = 0;
    while (self.nextChip(i)) |chip| {
        if (lo < chip.end and hi > chip.start) {
            lo = @min(lo, chip.start);
            hi = @max(hi, chip.end);
        }
        i = chip.end;
    }
    return .{ .start = lo, .end = hi };
}

pub fn moveLeft(self: *Editor) void {
    var next = prevCpStart(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.start;
    self.cursor = next;
    self.goal_col = null;
}

pub fn moveRight(self: *Editor) void {
    var next = nextCpEnd(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.end;
    self.cursor = next;
    self.goal_col = null;
}

/// Option+Left / Alt+B: move to the beginning of the previous word.
/// A word is letters, digits, underscore, or any non-ASCII codepoint;
/// punctuation and whitespace are boundaries. This follows readline's
/// backward-word behavior: skip boundaries, then skip the word itself.
pub fn moveWordLeft(self: *Editor) void {
    var next = wordStartBefore(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.start;
    self.cursor = next;
    self.goal_col = null;
}

fn wordStartBefore(t: []const u8, cursor: usize) usize {
    var i = cursor;
    while (i > 0) {
        const start = prevCpStart(t, i);
        if (isWordCodepoint(t[start..i])) break;
        i = start;
    }
    while (i > 0) {
        const start = prevCpStart(t, i);
        if (!isWordCodepoint(t[start..i])) break;
        i = start;
    }
    return i;
}

/// Option+Right / Alt+F: move to the end of the next word.
pub fn moveWordRight(self: *Editor) void {
    var next = wordEndAfter(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.end;
    self.cursor = next;
    self.goal_col = null;
}

fn wordEndAfter(t: []const u8, cursor: usize) usize {
    var i = cursor;
    while (i < t.len) {
        const end = nextCpEnd(t, i);
        if (isWordCodepoint(t[i..end])) break;
        i = end;
    }
    while (i < t.len) {
        const end = nextCpEnd(t, i);
        if (!isWordCodepoint(t[i..end])) break;
        i = end;
    }
    return i;
}

fn isWordCodepoint(bytes: []const u8) bool {
    const cp = std.unicode.utf8Decode(bytes) catch return false;
    if (cp >= 0x80) return true;
    return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_';
}

pub fn deleteBefore(self: *Editor) void {
    if (self.cursor == 0) return;
    const start = prevCpStart(self.text.items, self.cursor);
    self.deleteRange(start, self.cursor);
}

pub fn deleteAfter(self: *Editor) void {
    const t = self.text.items;
    if (self.cursor >= t.len) return;
    const end = nextCpEnd(t, self.cursor);
    self.deleteRange(self.cursor, end);
}

/// Start of the logical line containing byte offset i.
fn lineStart(t: []const u8, i: usize) usize {
    if (std.mem.lastIndexOfScalar(u8, t[0..i], '\n')) |nl| return nl + 1;
    return 0;
}

/// End (exclusive of '\n') of the logical line containing byte offset i.
fn lineEnd(t: []const u8, i: usize) usize {
    if (std.mem.indexOfScalarPos(u8, t, i, '\n')) |nl| return nl;
    return t.len;
}

pub fn moveLineStart(self: *Editor) void {
    self.cursor = lineStart(self.text.items, self.cursor);
    self.goal_col = null;
}

/// First non-blank byte of the logical line containing offset i (vim `^`);
/// the line end when the line is all blanks.
fn firstNonBlank(t: []const u8, i: usize) usize {
    var p = lineStart(t, i);
    const end = lineEnd(t, i);
    while (p < end and (t[p] == ' ' or t[p] == '\t')) p += 1;
    return p;
}

pub fn moveFirstNonBlank(self: *Editor) void {
    self.cursor = firstNonBlank(self.text.items, self.cursor);
    self.goal_col = null;
}

// ---- WORD motions (vim W/B/E): whitespace-delimited, unlike word/non-word
// runs for w/b/e. Byte-level blanks are enough; every UTF-8 continuation byte
// is non-blank.

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n';
}

/// vim `W`: start of the next WORD.
fn wordStartAfterBig(t: []const u8, i: usize) usize {
    var p = i;
    while (p < t.len and !isBlank(t[p])) p += 1;
    while (p < t.len and isBlank(t[p])) p += 1;
    return p;
}

/// vim `B`: start of the current/previous WORD.
fn wordStartBeforeBig(t: []const u8, i: usize) usize {
    var p = i;
    while (p > 0 and isBlank(t[p - 1])) p -= 1;
    while (p > 0 and !isBlank(t[p - 1])) p -= 1;
    return p;
}

/// vim `E` in the between-characters cursor model: just past the end of the
/// current WORD, or of the next one when already at a WORD's end.
fn wordEndAfterBig(t: []const u8, i: usize) usize {
    var p = i;
    while (p < t.len and isBlank(t[p])) p += 1;
    while (p < t.len and !isBlank(t[p])) p += 1;
    return p;
}

pub fn moveWORDStart(self: *Editor) void {
    var next = wordStartAfterBig(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.end;
    self.cursor = next;
    self.goal_col = null;
}

pub fn moveWORDLeft(self: *Editor) void {
    var next = wordStartBeforeBig(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.start;
    self.cursor = next;
    self.goal_col = null;
}

pub fn moveWORDEnd(self: *Editor) void {
    var next = wordEndAfterBig(self.text.items, self.cursor);
    if (self.chipContaining(next)) |chip| next = chip.end;
    self.cursor = next;
    self.goal_col = null;
}

/// True when the cursor sits on whitespace or past the end — vim's `cw`
/// special case (cw == ce) applies only on a non-blank.
pub fn cursorOnBlank(self: *const Editor) bool {
    const t = self.text.items;
    return self.cursor >= t.len or isBlank(t[self.cursor]);
}

fn bracketPartner(b: u8) ?u8 {
    return switch (b) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        else => null,
    };
}

/// vim `%`: the bracket matching the one under the cursor — or under the
/// first bracket at/after the cursor on this line. Null when nothing matches.
pub fn matchingBracket(self: *const Editor) ?usize {
    const t = self.text.items;
    const end = lineEnd(t, self.cursor);
    var i = self.cursor;
    while (i < end and bracketPartner(t[i]) == null) i += 1;
    if (i >= end) return null;
    const here = t[i];
    const partner = bracketPartner(here).?;
    const forward = here == '(' or here == '[' or here == '{';
    var depth: usize = 0;
    if (forward) {
        var j = i;
        while (j < t.len) : (j += 1) {
            if (t[j] == here) depth += 1 else if (t[j] == partner) {
                depth -= 1;
                if (depth == 0) return j;
            }
        }
    } else {
        var j = i + 1;
        while (j > 0) {
            j -= 1;
            if (t[j] == here) depth += 1 else if (t[j] == partner) {
                depth -= 1;
                if (depth == 0) return j;
            }
        }
    }
    return null;
}

pub fn moveMatchingBracket(self: *Editor) void {
    if (self.matchingBracket()) |p| {
        self.cursor = p;
        self.goal_col = null;
    }
}

/// `d%`/`c%`/`y%`: inclusive, cursor through the matching bracket.
pub fn matchingBracketRange(self: *const Editor) ?Range {
    const p = self.matchingBracket() orelse return null;
    return .{ .start = @min(self.cursor, p), .end = @max(self.cursor, p) + 1 };
}

pub fn moveLineEnd(self: *Editor) void {
    self.cursor = lineEnd(self.text.items, self.cursor);
    self.goal_col = null;
}

pub fn deleteToLineEnd(self: *Editor) void {
    const end = lineEnd(self.text.items, self.cursor);
    self.deleteRange(self.cursor, end);
}

pub fn deleteToLineStart(self: *Editor) void {
    const start = lineStart(self.text.items, self.cursor);
    self.deleteRange(start, self.cursor);
}

/// Option+Delete / Alt+Backspace: delete backward using the same word
/// boundaries as Option+Left.
pub fn deleteWordBefore(self: *Editor) void {
    const start = wordStartBefore(self.text.items, self.cursor);
    self.deleteRange(start, self.cursor);
}

/// Ctrl+W: delete the whitespace-delimited word before the cursor.
pub fn deleteWordBeforeWhitespace(self: *Editor) void {
    const t = self.text.items;
    var i = self.cursor;
    while (i > 0 and isSpace(t[i - 1])) i -= 1;
    while (i > 0 and !isSpace(t[i - 1])) i -= 1;
    self.deleteRange(i, self.cursor);
}

/// Alt+D / Option+Forward Delete: delete forward using the same word
/// boundaries as Option+Right.
pub fn deleteWordAfter(self: *Editor) void {
    const end = wordEndAfter(self.text.items, self.cursor);
    self.deleteRange(self.cursor, end);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Vertical movement within the text. Returns false when the cursor is
/// already on the first/last display row — the caller then walks history.
/// Down on the last row first jumps to the end of the text, so history is
/// only walked from there.
pub fn moveUp(self: *Editor, width: usize) bool {
    const rows = self.layoutRows(width);
    const pos = self.cursorRowCol(rows, width);
    if (pos.row == 0) return false;
    self.placeCursor(rows, pos.row - 1, self.takeGoal(pos.col), width);
    return true;
}

pub fn moveDown(self: *Editor, width: usize) bool {
    const rows = self.layoutRows(width);
    const pos = self.cursorRowCol(rows, width);
    if (pos.row + 1 >= rows.len) {
        if (self.cursor == self.text.items.len) return false;
        self.cursor = self.text.items.len;
        self.goal_col = null;
        return true;
    }
    self.placeCursor(rows, pos.row + 1, self.takeGoal(pos.col), width);
    return true;
}

fn takeGoal(self: *Editor, current: usize) usize {
    if (self.goal_col) |g| return g;
    self.goal_col = current;
    return current;
}

pub fn histUp(self: *Editor) void {
    self.histPrev();
}

pub fn histDown(self: *Editor) void {
    self.histNext();
}

// ---------------------------------------------------------------- display --

/// A display row: byte range into `text` (newline excluded).
pub const Row = struct { start: usize, end: usize };

var row_buf: [256]Row = undefined;

/// Word-wrap layout shared with submitted prompt cards. Explicit newlines
/// stay hard boundaries; oversized words split on display-cell boundaries.
/// Returns rows in a static buffer (single-threaded TUI).
pub fn layoutRows(self: *const Editor, width: usize) []Row {
    const w = @max(width, 4);
    var n: usize = 0;
    var offset: usize = 0;
    var logical = std.mem.splitScalar(u8, self.text.items, '\n');
    while (logical.next()) |line| {
        var start: usize = 0;
        while (true) {
            const end = render.promptRowEnd(line, start, w);
            if (n == row_buf.len) return &row_buf;
            row_buf[n] = .{ .start = offset + start, .end = offset + end };
            n += 1;
            if (end == line.len) break;
            start = end;
        }
        offset += line.len + 1;
    }
    return row_buf[0..n];
}

pub const RowCol = struct { row: usize, col: usize };

pub fn cursorRowCol(self: *const Editor, rows: []const Row, width: usize) RowCol {
    _ = width;
    const t = self.text.items;
    for (rows, 0..) |r, ri| {
        // Cursor belongs to this row if within [start, end]; for a row that
        // ends in '\n' the position == end means "before the newline".
        const is_last = ri == rows.len - 1;
        const upper = if (is_last) r.end else r.end;
        if (self.cursor >= r.start and self.cursor <= upper) {
            // On soft-wrap boundaries cursor==end of row N == start of N+1;
            // prefer the later row so typing continues on the visible line,
            // except when the row ends with a hard newline.
            if (!is_last and self.cursor == r.end and
                (r.end >= t.len or t[r.end] != '\n'))
                continue;
            return .{ .row = ri, .col = render.displayWidth(t[r.start..self.cursor]) };
        }
    }
    return .{ .row = if (rows.len == 0) 0 else rows.len - 1, .col = 0 };
}

fn placeCursor(self: *Editor, rows: []const Row, row: usize, goal: usize, width: usize) void {
    _ = width;
    const t = self.text.items;
    const r = rows[row];
    var col: usize = 0;
    var i = r.start;
    var previous = i;
    var graphemes = vaxis.unicode.graphemeIterator(t[r.start..r.end]);
    while (col < goal) {
        const grapheme = graphemes.next() orelse break;
        const bytes = grapheme.bytes(t[r.start..r.end]);
        previous = i;
        col += render.displayWidth(bytes);
        i += bytes.len;
    }
    // A soft-wrap boundary belongs to the following row. Stay on the target
    // row when its word-wrapped line is shorter than the desired column.
    var pos = if (i == r.end and row + 1 < rows.len and rows[row + 1].start == r.end and i > r.start)
        previous
    else
        i;
    if (self.chipContaining(pos)) |chip| {
        pos = if (pos - chip.start <= chip.end - pos) chip.start else chip.end;
    }
    self.cursor = pos;
}

/// How many rows the input box needs at `width` (1..max_rows).
pub fn displayHeight(self: *const Editor, width: usize) usize {
    const n = self.layoutRows(width).len;
    return @max(1, @min(n, max_rows));
}

/// Draw into `win` (height = displayHeight rows). The prompt and editable
/// text have separate styles so a parent input panel can keep one continuous
/// background beneath both. Continuation rows get matching indent.
pub fn draw(
    self: *const Editor,
    win: vaxis.Window,
    prompt: []const u8,
    prompt_style: vaxis.Style,
    text_style: vaxis.Style,
) void {
    self.drawImpl(win, prompt, prompt_style, text_style, false);
}

pub fn drawMasked(
    self: *const Editor,
    win: vaxis.Window,
    prompt: []const u8,
    prompt_style: vaxis.Style,
    text_style: vaxis.Style,
) void {
    self.drawImpl(win, prompt, prompt_style, text_style, true);
}

fn drawImpl(
    self: *const Editor,
    win: vaxis.Window,
    prompt: []const u8,
    prompt_style: vaxis.Style,
    text_style: vaxis.Style,
    masked: bool,
) void {
    const w: usize = win.width;
    const prompt_width: usize = win.gwidth(prompt);
    if (w <= prompt_width + 2) return;
    const body_w = w - prompt_width;
    const rows = self.layoutRows(body_w);
    const pos = self.cursorRowCol(rows, body_w);
    const h: usize = win.height;

    // Scroll the row window to keep the cursor visible.
    const first = if (pos.row >= h) pos.row + 1 - h else 0;
    const t = self.text.items;

    var screen_row: usize = 0;
    var ri = first;
    while (ri < rows.len and screen_row < h) : (ri += 1) {
        if (ri == 0) {
            _ = win.printSegment(.{ .text = prompt, .style = prompt_style }, .{
                .row_offset = @intCast(screen_row),
                .wrap = .none,
            });
        } else {
            // Continuation indent aligns with the prompt.
            var continuation_style = text_style;
            continuation_style.fg = .{ .index = 7 };
            continuation_style.dim = true;
            _ = win.printSegment(.{ .text = "…", .style = continuation_style }, .{
                .row_offset = @intCast(screen_row),
                .wrap = .none,
            });
        }
        const seg = t[rows[ri].start..rows[ri].end];
        if (seg.len > 0) {
            const child = win.child(.{
                .x_off = @intCast(prompt_width),
                .y_off = @intCast(screen_row),
                .width = @intCast(body_w),
                .height = 1,
            });
            if (masked) {
                var col: usize = 0;
                var graphemes = vaxis.unicode.graphemeIterator(seg);
                while (col < body_w) {
                    const grapheme = graphemes.next() orelse break;
                    const bytes = grapheme.bytes(seg);
                    _ = child.printSegment(.{ .text = "•", .style = text_style }, .{
                        .col_offset = @intCast(col),
                        .wrap = .none,
                    });
                    col += render.displayWidth(bytes);
                }
            } else {
                _ = child.printSegment(.{ .text = seg, .style = text_style }, .{ .wrap = .none });
            }
        }
        screen_row += 1;
    }

    win.showCursor(@intCast(prompt_width + pos.col), @intCast(pos.row - first));
}

// ------------------------------------------------------------------ tests --

// ------------------------------------------------- vim operator ranges --

/// Half-open byte range in `text`, produced by the motion/text-object
/// helpers below and consumed by the composer's d/c/y operators.
pub const Range = struct { start: usize, end: usize };

/// Delete [start, end) and leave the cursor at the excision point, expanding
/// over any partially overlapped live placeholder chip.
pub fn deleteRange(self: *Editor, start: usize, end: usize) void {
    const r = self.expandRangeOverChips(start, end);
    if (r.end == r.start) return;
    self.text.replaceRange(self.gpa, r.start, r.end - r.start, "") catch return;
    self.cursor = r.start;
    self.goal_col = null;
}

/// vim `w` as an operator target: from the cursor to the start of the next
/// word (dw eats the word under the cursor plus trailing separators).
pub fn wordForwardRange(self: *const Editor) Range {
    const t = self.text.items;
    var i = self.cursor;
    if (i >= t.len) return .{ .start = i, .end = i };
    if (isWordCodepoint(t[i..nextCpEnd(t, i)])) {
        while (i < t.len and isWordCodepoint(t[i..nextCpEnd(t, i)])) i = nextCpEnd(t, i);
    } else {
        while (i < t.len and t[i] != ' ' and t[i] != '\n' and !isWordCodepoint(t[i..nextCpEnd(t, i)])) i = nextCpEnd(t, i);
    }
    while (i < t.len and t[i] == ' ') i += 1;
    return .{ .start = self.cursor, .end = i };
}

/// vim `b` as an operator target: from the previous word start to the cursor.
pub fn wordBackRange(self: *const Editor) Range {
    const t = self.text.items;
    var i = self.cursor;
    while (i > 0 and (t[i - 1] == ' ' or t[i - 1] == '\n')) i -= 1;
    while (i > 0) {
        const start = prevCpStart(t, i);
        if (!isWordCodepoint(t[start..i])) break;
        i = start;
    }
    return .{ .start = i, .end = self.cursor };
}

/// The logical line under the cursor. `with_newline` includes the trailing
/// '\n' (dd); cc keeps it so the line survives as an empty shell.
pub fn lineRangeAt(self: *const Editor, with_newline: bool) Range {
    const t = self.text.items;
    const start = lineStart(t, self.cursor);
    var end = if (std.mem.indexOfScalarPos(u8, t, @min(self.cursor, t.len), '\n')) |nl| nl else t.len;
    if (with_newline and end < t.len) end += 1;
    return .{ .start = start, .end = end };
}

pub fn toLineEndRange(self: *const Editor) Range {
    const t = self.text.items;
    const end = if (std.mem.indexOfScalarPos(u8, t, @min(self.cursor, t.len), '\n')) |nl| nl else t.len;
    return .{ .start = self.cursor, .end = end };
}

pub fn toLineStartRange(self: *const Editor) Range {
    return .{ .start = lineStart(self.text.items, self.cursor), .end = self.cursor };
}

/// `d^` / `c^`: between the cursor and the first non-blank, in either
/// direction (vim's `^` is exclusive, so from inside the indentation it
/// reaches forward).
pub fn toFirstNonBlankRange(self: *const Editor) Range {
    const target = firstNonBlank(self.text.items, self.cursor);
    return .{ .start = @min(target, self.cursor), .end = @max(target, self.cursor) };
}

/// iw / aw: the word under the cursor; `around` extends over trailing
/// spaces (or leading when there are none trailing), vim-style.
pub fn innerWordRange(self: *const Editor, around: bool) ?Range {
    const t = self.text.items;
    if (t.len == 0) return null;
    var lo = @min(self.cursor, t.len - 1);
    if (!isWordCodepoint(t[lo..nextCpEnd(t, lo)])) {
        // On a separator, the object is the separator run.
        var hi = lo;
        while (hi < t.len and !isWordCodepoint(t[hi..nextCpEnd(t, hi)]) and t[hi] != '\n') hi = nextCpEnd(t, hi);
        while (lo > 0) {
            const p = prevCpStart(t, lo);
            if (isWordCodepoint(t[p..lo]) or t[p] == '\n') break;
            lo = p;
        }
        return .{ .start = lo, .end = hi };
    }
    while (lo > 0) {
        const p = prevCpStart(t, lo);
        if (!isWordCodepoint(t[p..lo])) break;
        lo = p;
    }
    var hi = self.cursor;
    while (hi < t.len and isWordCodepoint(t[hi..nextCpEnd(t, hi)])) hi = nextCpEnd(t, hi);
    if (around) {
        var padded = hi;
        while (padded < t.len and t[padded] == ' ') padded += 1;
        if (padded > hi) {
            hi = padded;
        } else {
            while (lo > 0 and t[lo - 1] == ' ') lo -= 1;
        }
    }
    return .{ .start = lo, .end = hi };
}

/// i"/a" (and friends): the quoted span on the cursor's line — the pair
/// enclosing the cursor, or the first pair after it.
pub fn quoteRange(self: *const Editor, quote: u8, around: bool) ?Range {
    const t = self.text.items;
    const line = self.lineRangeAt(false);
    var positions_buf: [128]usize = undefined;
    var n: usize = 0;
    var i = line.start;
    while (i < line.end and n < positions_buf.len) : (i += 1) {
        if (t[i] == quote) {
            positions_buf[n] = i;
            n += 1;
        }
    }
    if (n < 2) return null;
    var pair: usize = 0;
    while (pair + 1 < n) : (pair += 2) {
        const open = positions_buf[pair];
        const close = positions_buf[pair + 1];
        if (self.cursor <= close or pair + 3 >= n + 1 and pair + 2 >= n) {
            if (self.cursor <= close) {
                return if (around)
                    .{ .start = open, .end = close + 1 }
                else
                    .{ .start = open + 1, .end = close };
            }
        }
    }
    return null;
}

/// i(/a( and bracket friends: nearest enclosing pair with nesting, across
/// the whole (possibly multi-line) draft.
pub fn delimRange(self: *const Editor, open: u8, close: u8, around: bool) ?Range {
    const t = self.text.items;
    if (t.len == 0) return null;
    const at = @min(self.cursor, t.len - 1);
    var open_idx: ?usize = if (t[at] == open) at else null;
    if (open_idx == null) {
        var depth: usize = 0;
        var i = at;
        while (i > 0) {
            i -= 1;
            if (t[i] == close) {
                depth += 1;
            } else if (t[i] == open) {
                if (depth == 0) {
                    open_idx = i;
                    break;
                }
                depth -= 1;
            }
        }
    }
    const o = open_idx orelse return null;
    var depth: usize = 0;
    var j = o + 1;
    while (j < t.len) : (j += 1) {
        if (t[j] == open) {
            depth += 1;
        } else if (t[j] == close) {
            if (depth == 0) {
                return if (around)
                    .{ .start = o, .end = j + 1 }
                else
                    .{ .start = o + 1, .end = j };
            }
            depth -= 1;
        }
    }
    return null;
}

// -------------------------------------------------------------- undo/redo --

/// Snapshot the current state as an undo point. Call BEFORE a mutation.
pub fn pushUndo(self: *Editor) void {
    if (self.undo_stack.items.len > 0) {
        const top = self.undo_stack.items[self.undo_stack.items.len - 1];
        if (std.mem.eql(u8, top.text, self.text.items)) return; // no-op edit
    }
    const snap = self.gpa.dupe(u8, self.text.items) catch return;
    self.undo_stack.append(self.gpa, .{ .text = snap, .cursor = self.cursor }) catch {
        self.gpa.free(snap);
        return;
    };
    if (self.undo_stack.items.len > max_undo_states) {
        const oldest = self.undo_stack.orderedRemove(0);
        self.gpa.free(oldest.text);
    }
    for (self.redo_stack.items) |st| self.gpa.free(st.text);
    self.redo_stack.clearRetainingCapacity();
}

fn restoreState(self: *Editor, st: UndoState) void {
    self.text.clearRetainingCapacity();
    self.text.appendSlice(self.gpa, st.text) catch {};
    self.cursor = @min(st.cursor, self.text.items.len);
    self.goal_col = null;
}

pub fn undo(self: *Editor) bool {
    const st = self.undo_stack.pop() orelse return false;
    const current = self.gpa.dupe(u8, self.text.items) catch {
        self.gpa.free(st.text);
        return false;
    };
    self.redo_stack.append(self.gpa, .{ .text = current, .cursor = self.cursor }) catch self.gpa.free(current);
    self.restoreState(st);
    self.gpa.free(st.text);
    return true;
}

pub fn redo(self: *Editor) bool {
    const st = self.redo_stack.pop() orelse return false;
    const current = self.gpa.dupe(u8, self.text.items) catch {
        self.gpa.free(st.text);
        return false;
    };
    self.undo_stack.append(self.gpa, .{ .text = current, .cursor = self.cursor }) catch self.gpa.free(current);
    self.restoreState(st);
    self.gpa.free(st.text);
    return true;
}

// ------------------------------------------------------- vim-mode helpers --

/// vim `w`: cursor to the start of the NEXT word (moveWordRight is `e`).
pub fn moveWordStart(self: *Editor) void {
    var next = self.wordForwardRange().end;
    if (self.chipContaining(next)) |chip| next = chip.end;
    self.cursor = next;
    self.goal_col = null;
}

/// vim `e` as an operator target: cursor through the end of the word.
pub fn wordEndRange(self: *const Editor) Range {
    return .{ .start = self.cursor, .end = wordEndAfter(self.text.items, self.cursor) };
}

pub fn wordForwardRangeBig(self: *const Editor) Range {
    return .{ .start = self.cursor, .end = wordStartAfterBig(self.text.items, self.cursor) };
}

pub fn wordBackRangeBig(self: *const Editor) Range {
    return .{ .start = wordStartBeforeBig(self.text.items, self.cursor), .end = self.cursor };
}

pub fn wordEndRangeBig(self: *const Editor) Range {
    return .{ .start = self.cursor, .end = wordEndAfterBig(self.text.items, self.cursor) };
}

/// iW / aW: the whitespace-delimited WORD under the cursor (or the blank run
/// when on one); `around` takes trailing blanks, or leading when none trail.
pub fn innerWORDRange(self: *const Editor, around: bool) ?Range {
    const t = self.text.items;
    if (t.len == 0) return null;
    var lo = @min(self.cursor, t.len - 1);
    var hi = lo;
    if (isBlank(t[lo])) {
        while (hi < t.len and isBlank(t[hi]) and t[hi] != '\n') hi += 1;
        while (lo > 0 and isBlank(t[lo - 1]) and t[lo - 1] != '\n') lo -= 1;
        return .{ .start = lo, .end = hi };
    }
    while (lo > 0 and !isBlank(t[lo - 1])) lo -= 1;
    while (hi < t.len and !isBlank(t[hi])) hi += 1;
    if (around) {
        var padded = hi;
        while (padded < t.len and t[padded] == ' ') padded += 1;
        if (padded > hi) {
            hi = padded;
        } else {
            while (lo > 0 and t[lo - 1] == ' ') lo -= 1;
        }
    }
    return .{ .start = lo, .end = hi };
}

/// `count` logical lines starting at the cursor's line (for 2dd/3yy).
pub fn linesRange(self: *const Editor, count: usize, with_newline: bool) Range {
    const t = self.text.items;
    const start = lineStart(t, self.cursor);
    var end = start;
    var remaining = @max(count, 1);
    while (remaining > 0) : (remaining -= 1) {
        end = if (std.mem.indexOfScalarPos(u8, t, end, '\n')) |nl| nl + 1 else t.len;
        if (end == t.len) break;
    }
    if (!with_newline and end > start and end <= t.len and end > 0 and t[end - 1] == '\n') end -= 1;
    return .{ .start = start, .end = end };
}

/// vim `r`: replace the codepoint under the cursor, cursor stays on it.
pub fn replaceUnderCursor(self: *Editor, replacement: []const u8) void {
    const t = self.text.items;
    if (self.cursor >= t.len or replacement.len == 0) return;
    if (self.chipAt(self.cursor) != null) return;
    const end = nextCpEnd(t, self.cursor);
    self.text.replaceRange(self.gpa, self.cursor, end - self.cursor, replacement) catch return;
    self.goal_col = null;
}

/// vim `~`: toggle ASCII case under the cursor and advance.
pub fn toggleCaseUnderCursor(self: *Editor) void {
    const t = self.text.items;
    if (self.cursor >= t.len) return;
    if (self.chipAt(self.cursor) != null) return;
    const ch = t[self.cursor];
    if (std.ascii.isLower(ch)) {
        self.text.items[self.cursor] = std.ascii.toUpper(ch);
    } else if (std.ascii.isUpper(ch)) {
        self.text.items[self.cursor] = std.ascii.toLower(ch);
    }
    self.cursor = nextCpEnd(t, self.cursor);
    self.goal_col = null;
}

/// vim `o`/`O`: open a new line below/above and place the cursor on it.
pub fn openLine(self: *Editor, below: bool) void {
    const line = self.lineRangeAt(false);
    if (below) {
        self.text.insertSlice(self.gpa, line.end, "\n") catch return;
        self.cursor = line.end + 1;
    } else {
        self.text.insertSlice(self.gpa, line.start, "\n") catch return;
        self.cursor = line.start;
    }
    self.goal_col = null;
}

/// vim J: join the next line onto this one — the newline (plus the next
/// line's leading whitespace) collapses to a single space, or to nothing
/// when either side is empty.
pub fn joinLines(self: *Editor) bool {
    const t = self.text.items;
    const line = self.lineRangeAt(false);
    if (line.end >= t.len) return false; // no next line
    var cut_end = line.end + 1;
    while (cut_end < t.len and (t[cut_end] == ' ' or t[cut_end] == '\t')) cut_end += 1;
    const left_empty = line.end == line.start;
    const right_empty = cut_end >= t.len or t[cut_end] == '\n';
    const glue: []const u8 = if (left_empty or right_empty) "" else " ";
    self.text.replaceRange(self.gpa, line.end, cut_end - line.end, glue) catch return false;
    self.cursor = line.end;
    self.goal_col = null;
    return true;
}

/// Find a character on the cursor's line (vim f/t/F/T). Returns the byte
/// index of the target character, honoring `count` occurrences.
pub fn findOnLine(self: *const Editor, ch: u8, forward: bool, count: usize) ?usize {
    const t = self.text.items;
    const line = self.lineRangeAt(false);
    var remaining = @max(count, 1);
    if (forward) {
        var i = @min(self.cursor + 1, line.end);
        while (i < line.end) : (i += 1) {
            if (t[i] == ch) {
                remaining -= 1;
                if (remaining == 0) return i;
            }
        }
    } else {
        var i = self.cursor;
        while (i > line.start) {
            i -= 1;
            if (t[i] == ch) {
                remaining -= 1;
                if (remaining == 0) return i;
            }
        }
    }
    return null;
}
