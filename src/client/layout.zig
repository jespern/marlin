//! Transcript layout, folding, and cache state for the Marlin TUI.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const proto = @import("../core/proto.zig");
const effort = @import("../core/effort.zig");
const block = @import("../core/block.zig");
const agent_message = @import("../core/agent_message.zig");
const session_handle = @import("../core/session_handle.zig");
const transcript_images = @import("transcript_images.zig");
const render = @import("render.zig");
const shell_intent = @import("shell_intent.zig");
const markdown = @import("markdown.zig");
const shell_styled = @import("shell_styled.zig");
const Palette = render.Palette;
const LinkSpan = render.LinkSpan;
const SyntaxSpan = render.SyntaxSpan;
const Line = render.Line;
const spinner_frames = render.spinner_frames;
const shimmerSpans = render.shimmerSpans;
const utf8Floor = render.utf8Floor;
const clipText = render.clipText;
const isLegacyRehydration = render.isLegacyRehydration;
const rehydrationLabel = render.rehydrationLabel;
const isCompactionStatusNote = render.isCompactionStatusNote;
const nowWallMs = render.nowWallMs;
const lineText = render.lineText;
const SyntaxLanguage = render.SyntaxLanguage;
const diffLanguage = render.diffLanguage;
const syntaxSpans = render.syntaxSpans;
const shellCommandSpans = render.shellCommandSpans;
const shellDisplayCommand = render.shellDisplayCommand;
const gitLogSpans = render.gitLogSpans;
const findLinkSpans = render.findLinkSpans;
const linksForChunk = render.linksForChunk;
const resolveLineLinks = render.resolveLineLinks;
const blankLine = render.blankLine;
const wrapInto = render.wrapInto;
const wrapPrefixed = render.wrapPrefixed;
const displayWidth = render.displayWidth;
const hardCellBreak = render.hardCellBreak;
const wordBreak = render.wordBreak;
const spaces = render.spaces;
const inlineMarkdown = markdown.inlineMarkdown;
const markdownGutter = markdown.markdownGutter;
const markdownMeasure = markdown.markdownMeasure;
const appendTranslatedInline = markdown.appendTranslatedInline;
const lineWidthBytes = markdown.lineWidthBytes;
const wrapMarkdown = markdown.wrapMarkdownIn;

pub const LayoutCache = struct {
    arena_state: ?*std.heap.ArenaAllocator = null,
    lines: std.ArrayList(Line) = .empty,
    covered: usize = 0,
    width: usize = 0,
    expanded: bool = false,
    epoch: u64 = 0,
    label_state: []const u8 = "",

    pub fn allocator(self: *LayoutCache, gpa: std.mem.Allocator) !std.mem.Allocator {
        if (self.arena_state == null) {
            const st = try gpa.create(std.heap.ArenaAllocator);
            st.* = .init(gpa);
            self.arena_state = st;
        }
        return self.arena_state.?.allocator();
    }

    pub fn reset(self: *LayoutCache, gpa: std.mem.Allocator) void {
        if (self.arena_state) |st| {
            st.deinit();
            gpa.destroy(st);
        }
        // The lines list itself lives in the arena; dropping the arena
        // dropped it too.
        self.* = .{};
    }
};

/// Durable layout for the mutable tail (normally the current turn). It is
/// rebuilt only when a block or relevant state changes; spinner and stream
/// frames simply append their ephemeral lines. This keeps frame cost O(1)
/// with respect to even a very large active turn.
pub const TailLayoutCache = struct {
    /// End row for each block in the tail. Folded groups share a boundary.
    block_ends: []usize = &.{},
    arena_state: ?*std.heap.ArenaAllocator = null,
    lines: std.ArrayList(Line) = .empty,
    start: usize = 0,
    end: usize = 0,
    width: usize = 0,
    expanded: bool = false,
    epoch: u64 = 0,
    state: proto.SessionState = .idle,

    pub fn allocator(self: *TailLayoutCache, gpa: std.mem.Allocator) !std.mem.Allocator {
        if (self.arena_state == null) {
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            self.arena_state = arena;
        }
        return self.arena_state.?.allocator();
    }

    pub fn reset(self: *TailLayoutCache, gpa: std.mem.Allocator) void {
        if (self.arena_state) |arena| {
            arena.deinit();
            gpa.destroy(arena);
        }
        self.* = .{};
    }
};

/// Live assistant layout, shaped like Codex's stream: Markdown is rendered as
/// soon as it is unambiguous, and rows are revealed at a steady pace.
///
/// - Settled blocks (up to the last blank line outside a code fence) are
///   rendered once with the finished message's renderer and cached.
/// - The block being written is re-rendered with Markdown each time one of
///   its lines completes. An open code fence is rendered as if closed, so it
///   grows as a code panel; a table being written stays raw until it ends,
///   since every new row can resize its columns.
/// - The unfinished line is a plain preview, replaced as it grows.
///
/// `appendTo` takes how many rows to reveal (see `StreamPacer`); the preview
/// shows only once every complete row is revealed, so text never appears
/// out of order.
pub const StreamLayoutCache = struct {
    shown_rows: usize = 0,
    arena_state: ?*std.heap.ArenaAllocator = null,
    /// Settled Markdown rows.
    lines: std.ArrayList(Line) = .empty,
    source_len: usize = 0,
    width: usize = 0,
    first_prefix: []const u8 = "",
    continuation_prefix: []const u8 = "",
    /// Bytes of the source rendered into `lines`.
    settled_len: usize = 0,
    /// Boundary scan state: the next unscanned line, whether it is inside a
    /// code fence (and which), and the last settle point found.
    scan_pos: usize = 0,
    scan_fence: ?u8 = null,
    settle_at: usize = 0,
    /// The block being written, rendered from settled_len to block_end
    /// (just past its last complete line), in its own arena.
    block_arena: ?*std.heap.ArenaAllocator = null,
    block_lines: []const Line = &.{},
    block_end: usize = 0,
    /// The unfinished last line.
    preview: []const u8 = "",

    pub fn allocator(self: *StreamLayoutCache, gpa: std.mem.Allocator) !std.mem.Allocator {
        if (self.arena_state == null) {
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            self.arena_state = arena;
        }
        return self.arena_state.?.allocator();
    }

    pub fn reset(self: *StreamLayoutCache, gpa: std.mem.Allocator) void {
        inline for (.{ self.arena_state, self.block_arena }) |maybe| if (maybe) |arena| {
            arena.deinit();
            gpa.destroy(arena);
        };
        self.* = .{};
    }

    pub fn prepare(self: *StreamLayoutCache, gpa: std.mem.Allocator, width: usize) !void {
        if (self.width == width and self.first_prefix.len > 0) return;
        const arena = try self.allocator(gpa);
        self.width = width;
        self.first_prefix = try std.fmt.allocPrint(arena, "{s}• ", .{markdownGutter(width)});
        self.continuation_prefix = try spaces(arena, displayWidth(self.first_prefix));
    }

    /// Complete rows: settled Markdown, then the block being written. Rows
    /// past this are the preview of the unfinished line.
    pub fn committedRows(self: *const StreamLayoutCache) usize {
        const gap: usize = @intFromBool(self.lines.items.len > 0 and self.block_lines.len > 0);
        return self.lines.items.len + gap + self.block_lines.len;
    }

    /// Advance the settle point over the complete lines received since the
    /// last scan: just past a blank line that is outside a code fence.
    fn scanSettled(self: *StreamLayoutCache, text: []const u8) void {
        while (std.mem.indexOfScalarPos(u8, text, self.scan_pos, '\n')) |newline| {
            const line = std.mem.trim(u8, text[self.scan_pos..newline], " \t\r");
            self.scan_pos = newline + 1;
            if (fenceChar(line)) |char| {
                if (self.scan_fence) |fence| {
                    if (char == fence) self.scan_fence = null;
                } else self.scan_fence = char;
            } else if (line.len == 0 and self.scan_fence == null) {
                self.settle_at = self.scan_pos;
            }
        }
    }

    fn fenceChar(line: []const u8) ?u8 {
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) return line[0];
        return null;
    }

    /// Render newly settled text as Markdown, once.
    fn settle(self: *StreamLayoutCache, gpa: std.mem.Allocator, text: []const u8, cwd: []const u8) !void {
        if (self.settle_at <= self.settled_len) return;
        const arena = try self.allocator(gpa);
        const chunk = std.mem.trim(u8, text[self.settled_len..self.settle_at], "\n");
        if (chunk.len > 0) {
            if (self.lines.items.len > 0) try blankLine(arena, &self.lines);
            try wrapMarkdown(arena, cwd, &self.lines, chunk, self.width);
            trimTrailingBlank(&self.lines);
        }
        self.settled_len = self.settle_at;
        self.block_end = 0; // the block restarts after the settled text
    }

    /// Re-render the block being written when one of its lines completes.
    fn renderBlock(self: *StreamLayoutCache, gpa: std.mem.Allocator, text: []const u8, cwd: []const u8) !void {
        const end = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| @max(nl + 1, self.settled_len) else self.settled_len;
        if (end == self.block_end) return;
        self.block_end = end;
        if (self.block_arena == null) {
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            self.block_arena = arena;
        }
        _ = self.block_arena.?.reset(.retain_capacity);
        const arena = self.block_arena.?.allocator();
        var rows: std.ArrayList(Line) = .empty;
        const source = std.mem.trim(u8, text[self.settled_len..end], "\n");
        if (source.len > 0) {
            // A table still being written stays raw from its first row.
            const table_start = trailingTableStart(source);
            const markdown_part = std.mem.trimEnd(u8, source[0..table_start], "\n");
            if (markdown_part.len > 0) {
                if (self.scan_fence) |fence| {
                    // Render an open fence as if closed: a growing code panel.
                    const closed = try std.fmt.allocPrint(arena, "{s}\n{c}{c}{c}", .{ markdown_part, fence, fence, fence });
                    try wrapMarkdown(arena, cwd, &rows, closed, self.width);
                } else try wrapMarkdown(arena, cwd, &rows, markdown_part, self.width);
                trimTrailingBlank(&rows);
            }
            if (table_start < source.len) {
                if (rows.items.len > 0) try blankLine(arena, &rows);
                var raw = std.mem.splitScalar(u8, source[table_start..], '\n');
                while (raw.next()) |row| try self.appendPlain(arena, &rows, row);
            }
        }
        self.block_lines = rows.items;
    }

    /// Where a trailing run of table rows starts in `source` (its length
    /// when the source does not end in one). Code fences are not tables.
    fn trailingTableStart(source: []const u8) usize {
        var start = source.len;
        var end = source.len;
        while (end > 0) {
            const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..end], '\n')) |nl| nl + 1 else 0;
            const line = std.mem.trim(u8, source[line_start..end], " \t\r");
            if (line.len == 0 or line[0] != '|') break;
            start = line_start;
            if (line_start == 0) break;
            end = line_start - 1;
        }
        return start;
    }

    /// One source line on the plain prose rail, wrapped at the measure.
    fn appendPlain(self: *const StreamLayoutCache, arena: std.mem.Allocator, rows: *std.ArrayList(Line), text: []const u8) !void {
        var start: usize = 0;
        var first = true;
        while (true) {
            const prefix = if (first) self.first_prefix else self.continuation_prefix;
            const capacity = markdownMeasure(self.width) -| displayWidth(prefix);
            if (capacity == 0) return;
            var end = wordBreak(text, start, capacity);
            if (end == start) end = hardCellBreak(text, start, capacity);
            try rows.append(arena, .{ .text = prefix, .style = Palette.assistant, .text2 = text[start..end], .style2 = Palette.assistant });
            first = false;
            start = end;
            while (start < text.len and (text[start] == ' ' or text[start] == '\t')) start += 1;
            if (start >= text.len) return;
        }
    }

    fn trimTrailingBlank(rows: *std.ArrayList(Line)) void {
        while (rows.items.len > 0 and lineWidthBytes(rows.items[rows.items.len - 1]) == 0) rows.items.len -= 1;
    }

    pub fn update(self: *StreamLayoutCache, gpa: std.mem.Allocator, text: []const u8, width: usize) !void {
        return self.updateIn(gpa, text, width, "");
    }

    fn updateIn(self: *StreamLayoutCache, gpa: std.mem.Allocator, text: []const u8, width: usize, cwd: []const u8) !void {
        if (self.width != width or text.len < self.source_len) self.reset(gpa);
        try self.prepare(gpa, width);
        self.scanSettled(text);
        try self.settle(gpa, text, cwd);
        try self.renderBlock(gpa, text, cwd);
        self.source_len = text.len;
        const tail_start = @max(self.block_end, self.settled_len);
        self.preview = std.mem.trimStart(u8, text[tail_start..], "\n");
    }

    /// Append up to `reveal` complete rows, and the unfinished line once all
    /// complete rows are revealed.
    pub fn appendTo(self: *const StreamLayoutCache, arena: std.mem.Allocator, out: *std.ArrayList(Line), reveal: usize) !void {
        var budget = reveal;
        const settled = self.lines.items[0..@min(budget, self.lines.items.len)];
        try out.appendSlice(arena, settled);
        budget -= settled.len;
        if (settled.len < self.lines.items.len) return;
        if (self.lines.items.len > 0 and self.block_lines.len > 0) {
            if (budget == 0) return;
            try out.append(arena, .{ .text = "", .style = .{} });
            budget -= 1;
        }
        const shown = self.block_lines[0..@min(budget, self.block_lines.len)];
        try out.appendSlice(arena, shown);
        if (shown.len < self.block_lines.len or self.preview.len == 0) return;
        if (self.committedRows() > 0) try out.append(arena, .{ .text = "", .style = .{} });
        try self.appendPlain(arena, out, self.preview);
    }
};

/// Paces the reveal of streamed rows like Codex: one row per frame while the
/// backlog is small, everything at once when it grows deep or old, so bursts
/// from the network become a steady scroll without falling behind.
pub const StreamPacer = struct {
    revealed: usize = 0,
    /// When the current backlog began; zero without one.
    backlog_since_ms: i64 = 0,

    pub const catch_up_rows: usize = 8;
    pub const catch_up_age_ms: i64 = 120;

    pub fn reset(self: *StreamPacer) void {
        self.* = .{};
    }

    /// One frame: reveal a row, or all of them when behind. True while rows
    /// remain to reveal.
    pub fn tick(self: *StreamPacer, committed: usize, now_ms: i64) bool {
        if (committed < self.revealed) self.revealed = committed;
        if (self.revealed == committed) {
            self.backlog_since_ms = 0;
            return false;
        }
        if (self.backlog_since_ms == 0) self.backlog_since_ms = now_ms;
        const backlog = committed - self.revealed;
        if (backlog > catch_up_rows or now_ms - self.backlog_since_ms > catch_up_age_ms) {
            self.revealed = committed;
        } else self.revealed += 1;
        if (self.revealed == committed) self.backlog_since_ms = 0;
        return self.revealed < committed;
    }
};

/// A block reduced to what the renderer needs (owned copies).
pub const RenderBlock = struct {
    timestamp_ms: ?i64 = null,
    kind: block.BlockKind,
    /// Durable identity from the block log. Zero marks an optimistic local
    /// echo that will be reconciled when the daemon block arrives.
    seq: u64 = 0,
    turn_id: u64 = 0,
    /// Primary text (message text, tool output, note...).
    text: []u8,
    /// tool_call: "name" — used for the collapsed header line.
    label: []u8,
    call_id: []u8 = &.{},
    /// Terminal completed plan revision. Intermediate revisions stay in the
    /// pinned App plan only; retaining all of them would waste memory and
    /// render duplicate historical tables.
    plan_items: []block.PlanItem = &.{},
    status: block.ToolStatus = .ok,
    /// Content-addressed uncapped tool output. Null means `text` is already
    /// the complete result and can be copied without another daemon query.
    full_body_ref: ?[]u8 = null,
    /// shell_transcript: the output with its colors as VT text; empty when
    /// the block predates it, and `text` is drawn plain.
    styled: []u8 = &.{},
    /// shell_transcript: the command `!! <command>` ran; empty for an
    /// interactive shell.
    shell_ran: []u8 = &.{},
    /// Source payload size supplied by the tool runtime when available.
    payload_bytes: ?u64 = null,
    /// reasoning blocks: true = deliberate mid-turn narration (visible);
    /// false = raw provider reasoning (folded; ctrl+t reveals).
    commentary: bool = false,
    /// Image attachments drawn inline under the label (owned hashes).
    images: []ImageRef = &.{},
    /// user_msg/steer sent by another agent; `label` names the sender.
    /// Folded to one line; ctrl+t shows the message.
    from_agent: bool = false,
    /// Locally inserted for instant submit feedback. The matching durable
    /// block clears this bit instead of producing a duplicate render block.
    pending_echo: bool = false,
    /// Identity of the input awaiting its daemon ok/err. Zero after ack.
    pending_request_id: u64 = 0,
    /// Durable frontier at submission, so replay cannot match an older repeat.
    pending_after_seq: u64 = 0,
    /// Non-null only for a new-turn echo whose optimistic running state must
    /// be restored if the daemon rejects that exact request.
    pending_prior_state: ?proto.SessionState = null,

    pub fn deinit(self: *RenderBlock, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.label);
        if (self.call_id.len > 0) gpa.free(self.call_id);
        for (self.plan_items) |item| gpa.free(item.step);
        if (self.plan_items.len > 0) gpa.free(self.plan_items);
        if (self.full_body_ref) |ref| gpa.free(ref);
        if (self.styled.len > 0) gpa.free(self.styled);
        if (self.shell_ran.len > 0) gpa.free(self.shell_ran);
        for (self.images) |image| gpa.free(image.hash);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

pub const ImageRef = struct { hash: []u8 };

/// Transient until the daemon records the delivered input. Keep the visual
/// position independent of the replay frontier, which advances on refresh.
pub const QueuedEntry = struct {
    pub const Anchor = struct {
        seq: u64,
        stream_rows: usize,

        fn before(_: void, a: QueuedEntry, b: QueuedEntry) bool {
            if (a.anchor.seq != b.anchor.seq) return a.anchor.seq < b.anchor.seq;
            return a.anchor.stream_rows < b.anchor.stream_rows;
        }
    };
    anchor: Anchor = .{ .seq = 0, .stream_rows = 0 },
    /// Daemon queue id (`proto.QueuedInput.id`); 0 while awaiting daemon echo.
    id: u64 = 0,
    /// Client input request_id while awaiting `.ok`/`.err`; 0 once acked.
    request_id: u64 = 0,
    text: []u8,
    label: []u8,
    image_count: usize = 0,
    from_agent: bool = false,
    /// Taken by the agent runtime but not yet read between steps.
    sent: bool = false,
    /// Sent with Ctrl+Enter (interrupting the active turn to run next).
    immediate: bool = false,
    /// Durable frontier when queued, so older replay blocks cannot consume it.
    after_seq: u64 = 0,
    timestamp_ms: i64 = 0,

    pub fn deinit(self: *QueuedEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.label);
    }
};

/// The attachments that can be drawn inline, as owned refs.
pub fn imageRefs(gpa: std.mem.Allocator, refs: []const block.MediaRef) ![]ImageRef {
    var out: std.ArrayList(ImageRef) = .empty;
    errdefer {
        for (out.items) |image| gpa.free(image.hash);
        out.deinit(gpa);
    }
    for (refs) |ref| {
        if (!transcript_images.isImageMime(ref.mime) or ref.byte_len > transcript_images.max_blob_bytes) continue;
        const hash = try gpa.dupe(u8, ref.hash);
        out.append(gpa, .{ .hash = hash }) catch |err| {
            gpa.free(hash);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

/// Inline images for a durable block's attachments.
pub fn blockImageRefs(gpa: std.mem.Allocator, body: block.Body) ![]ImageRef {
    return switch (body) {
        .user_msg => |u| imageRefs(gpa, u.attachments),
        .steer => |s| imageRefs(gpa, s.attachments),
        .tool_result => |t| imageRefs(gpa, t.attachments),
        else => &.{},
    };
}

/// Where inline images come from and how big they may be drawn.
pub const ImageView = struct {
    cache: *const transcript_images.Cache,
    cell_w: u32,
    cell_h: u32,
    max_rows: u16,
};

/// True when a block before `rb` already shows image `hash`: a pasted image
/// the agent then reads is drawn once, where it was pasted.
fn shownBefore(blocks: []const RenderBlock, rb: RenderBlock, hash: []const u8) bool {
    var seen = false;
    for (blocks, 0..) |earlier, i| {
        // Each block owns its image list. Explicit show_image requests
        // get a new placement, even when the bytes are already cached.
        if (earlier.images.ptr == rb.images.ptr) {
            if (seen and rb.kind == .tool_result) {
                if (pairedToolCallIndex(blocks, i)) |call|
                    return marlinTool(blocks[call].label) != .show_image;
            }
            return seen;
        }
        if (!seen) for (earlier.images) |ref| {
            if (std.mem.eql(u8, ref.hash, hash)) seen = true;
        };
    }
    return false;
}

/// Whether `rb` has an image not already shown earlier in the transcript.
fn hasFreshImage(blocks: []const RenderBlock, rb: RenderBlock) bool {
    for (rb.images) |ref| if (!shownBefore(blocks, rb, ref.hash)) return true;
    return false;
}

/// Reserve the rows each ready image covers, under the block's label.
fn appendImageRows(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), rb: RenderBlock, transcript: *const Transcript, w: usize) !void {
    const images = transcript.images orelse return;
    const indent: u16 = 4;
    for (rb.images) |ref| {
        if (shownBefore(transcript.blocks, rb, ref.hash)) continue;
        const entry = images.cache.get(ref.hash) orelse continue;
        if (entry.state != .ready) continue;
        const max_cols: u16 = @intCast(@min(w -| indent, std.math.maxInt(u16)));
        const cells = transcript_images.fit(entry.image.width, entry.image.height, images.cell_w, images.cell_h, max_cols, images.max_rows);
        if (cells.rows == 0) continue;
        // A blank row above and below: the image does not touch its label
        // or whatever follows.
        const blank: Line = .{ .timestamp_ms = rb.timestamp_ms, .text = "", .style = .{} };
        try lines.append(alloc, blank);
        for (0..cells.rows) |row| try lines.append(alloc, .{
            .timestamp_ms = rb.timestamp_ms,
            .text = "",
            .style = .{},
            .image = .{ .hash = ref.hash, .row = @intCast(row), .rows = cells.rows, .cols = cells.cols, .col = indent },
        });
        try lines.append(alloc, blank);
    }
}

fn completedPlan(items: []const block.PlanItem) bool {
    if (items.len == 0) return false;
    for (items) |item| if (item.status != .completed) return false;
    return true;
}

const commentary_word_delimiters = " \t\r\n-_/\\.,:;!?()[]{}<>`'\"|+=*&^%$#@~";
const commentary_stop_words = [_][]const u8{
    "a", "an", "and", "as", "at", "by", "for", "from", "in", "of", "on", "only", "or", "the", "to", "with",
};

fn significantCommentaryWord(word: []const u8) bool {
    if (word.len < 2) return false;
    for (commentary_stop_words) |stop| {
        if (std.ascii.eqlIgnoreCase(word, stop)) return false;
    }
    return true;
}

fn commentaryWordStem(word: []const u8) []const u8 {
    const suffixes = [_][]const u8{ "ing", "ed", "es", "s" };
    for (suffixes) |suffix| {
        if (word.len >= suffix.len + 4 and std.ascii.endsWithIgnoreCase(word, suffix))
            return word[0 .. word.len - suffix.len];
    }
    return word;
}

fn commentaryWordsEqual(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(commentaryWordStem(a), commentaryWordStem(b));
}

fn commentaryHasWord(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, commentary_word_delimiters);
    while (words.next()) |candidate| {
        if (significantCommentaryWord(candidate) and commentaryWordsEqual(candidate, word)) return true;
    }
    return false;
}

fn commentaryWordSeenBefore(text: []const u8, word: []const u8) bool {
    const offset = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
    return commentaryHasWord(text[0..offset], word);
}

fn normalizedCommentaryEqual(a: []const u8, b: []const u8) bool {
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        while (ai < a.len and !std.ascii.isAlphanumeric(a[ai])) ai += 1;
        while (bi < b.len and !std.ascii.isAlphanumeric(b[bi])) bi += 1;
        if (ai == a.len or bi == b.len) return ai == a.len and bi == b.len;
        if (std.ascii.toLower(a[ai]) != std.ascii.toLower(b[bi])) return false;
        ai += 1;
        bi += 1;
    }
}

/// Whether `later` says what `earlier` said: it repeats most of earlier's
/// words. One-sided on purpose — a short "Decided: X" that happens to reuse
/// the words of a long explanation before it does not cover that explanation.
pub fn commentaryRestatedBy(earlier: []const u8, later: []const u8) bool {
    if (normalizedCommentaryEqual(earlier, later)) return true;

    var count: usize = 0;
    var repeated: usize = 0;
    var words = std.mem.tokenizeAny(u8, earlier, commentary_word_delimiters);
    while (words.next()) |word| {
        if (!significantCommentaryWord(word) or commentaryWordSeenBefore(earlier, word)) continue;
        count += 1;
        if (commentaryHasWord(later, word)) repeated += 1;
    }
    return count >= 5 and repeated * 10 >= count * 7;
}

fn commentarySuperseded(blocks: []const RenderBlock, index: usize) bool {
    const current = blocks[index];
    var next = index + 1;
    while (next < blocks.len and blocks[next].turn_id == current.turn_id) : (next += 1) {
        const candidate = blocks[next];
        if ((candidate.kind == .reasoning and candidate.commentary) or candidate.kind == .assistant_msg) {
            if (commentaryRestatedBy(current.text, candidate.text)) return true;
        }
    }
    return false;
}

fn clonePlanItems(gpa: std.mem.Allocator, source: []const block.PlanItem) ![]block.PlanItem {
    if (source.len == 0) return &.{};
    const items = try gpa.alloc(block.PlanItem, source.len);
    var copied: usize = 0;
    errdefer {
        for (items[0..copied]) |item| gpa.free(item.step);
        gpa.free(items);
    }
    for (source, items) |item, *copy| {
        copy.* = item;
        copy.step = try gpa.dupe(u8, item.step);
        copied += 1;
    }
    return items;
}

/// Convert a durable block into its owned presentation form without the live
/// side effects in App.applyBlock. Older history pages are buffered off-screen
/// and prepended atomically only after their replay marker arrives.
pub fn allocDurableRenderBlock(gpa: std.mem.Allocator, b: block.Block) !?RenderBlock {
    var kind = b.kind();
    var text: []const u8 = "";
    var label: []const u8 = "";
    var status: block.ToolStatus = .ok;
    var full_body_ref: ?[]const u8 = null;
    var styled: []const u8 = "";
    var shell_ran: []const u8 = "";
    var payload_bytes: ?u64 = null;
    var from_agent = false;
    var generated_text: ?[]u8 = null;
    var generated_label: ?[]u8 = null;
    var plan_items: []block.PlanItem = &.{};
    defer if (generated_text) |owned| gpa.free(owned);
    defer if (generated_label) |owned| gpa.free(owned);
    errdefer {
        for (plan_items) |item| gpa.free(item.step);
        if (plan_items.len > 0) gpa.free(plan_items);
    }

    switch (b.body) {
        .user_msg => |u| {
            if (u.synthetic or isLegacyRehydration(u.text)) {
                kind = .system_note;
                generated_text = try rehydrationLabel(gpa, u.text);
                text = generated_text.?;
            } else {
                text = u.display_text orelse u.text;
                if (u.from) |from| {
                    label = from;
                    from_agent = true;
                } else if (if (u.display_text == null) try agent_message.parseLegacy(gpa, u.text) else null) |legacy| {
                    generated_label = @constCast(legacy.from);
                    label = legacy.from;
                    text = legacy.body;
                    from_agent = true;
                } else if (u.attachments.len > 0) {
                    generated_label = try mediaLabel(gpa, u.attachments);
                    label = generated_label.?;
                }
            }
        },
        .steer => |s| {
            text = s.display_text orelse s.text;
            if (s.from) |from| {
                label = from;
                from_agent = true;
            } else if (if (s.display_text == null) try agent_message.parseLegacy(gpa, s.text) else null) |legacy| {
                generated_label = @constCast(legacy.from);
                label = legacy.from;
                text = legacy.body;
                from_agent = true;
            } else if (s.attachments.len > 0) {
                generated_label = try mediaLabel(gpa, s.attachments);
                label = generated_label.?;
            }
        },
        .assistant_msg => |a| text = a.text,
        .reasoning => |r| text = r.text,
        .tool_call => |tc| {
            text = tc.args_json;
            label = tc.name;
        },
        .tool_result => |tr| {
            text = tr.inline_body;
            status = tr.status;
            full_body_ref = tr.full_body_ref;
            payload_bytes = tr.payload_bytes;
            if (tr.attachments.len > 0) {
                generated_label = try mediaLabel(gpa, tr.attachments);
                label = generated_label.?;
            }
        },
        .approval => |ap| text = if (ap.decision) |decision| @tagName(decision) else "pending",
        .plan => |plan| {
            if (!completedPlan(plan.items)) return null;
            plan_items = try clonePlanItems(gpa, plan.items);
        },
        .system_note => |sn| {
            if (isCompactionStatusNote(sn.text)) return null;
            text = sn.text;
        },
        .compaction => text = "context compacted",
        .shell_transcript => |st| {
            text = st.text;
            styled = st.styled orelse "";
            shell_ran = st.ran orelse "";
            generated_label = try shellExitLabel(gpa, st);
            label = generated_label.?;
        },
    }

    const owned_text = if (generated_text) |owned| blk: {
        generated_text = null;
        break :blk owned;
    } else try gpa.dupe(u8, text);
    errdefer gpa.free(owned_text);
    const owned_label = if (generated_label) |owned| blk: {
        generated_label = null;
        break :blk owned;
    } else try gpa.dupe(u8, label);
    errdefer gpa.free(owned_label);
    const owned_ref = if (full_body_ref) |ref| try gpa.dupe(u8, ref) else null;
    errdefer if (owned_ref) |ref| gpa.free(ref);
    const call_id = switch (b.body) {
        .tool_call => |call| call.call_id,
        .tool_result => |result| result.call_id,
        else => "",
    };
    const owned_call_id: []u8 = if (call_id.len > 0) try gpa.dupe(u8, call_id) else &.{};
    errdefer if (owned_call_id.len > 0) gpa.free(owned_call_id);
    const owned_styled: []u8 = if (styled.len > 0) try gpa.dupe(u8, styled) else &.{};
    errdefer if (owned_styled.len > 0) gpa.free(owned_styled);
    const owned_ran: []u8 = if (shell_ran.len > 0) try gpa.dupe(u8, shell_ran) else &.{};
    errdefer if (owned_ran.len > 0) gpa.free(owned_ran);
    const owned_images = try blockImageRefs(gpa, b.body);

    return .{
        .kind = kind,
        .seq = b.seq,
        .timestamp_ms = b.ts,
        .turn_id = b.turn_id,
        .commentary = b.body == .reasoning and b.body.reasoning.commentary,
        .text = owned_text,
        .label = owned_label,
        .images = owned_images,
        .from_agent = from_agent,
        .call_id = owned_call_id,
        .plan_items = plan_items,
        .status = status,
        .full_body_ref = owned_ref,
        .payload_bytes = payload_bytes,
        .styled = owned_styled,
        .shell_ran = owned_ran,
    };
}

pub fn mediaLabel(gpa: std.mem.Allocator, refs: []const block.MediaRef) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (refs, 0..) |ref, i| {
        if (i > 0) try out.append(gpa, '\n');
        try out.print(gpa, "▣ {s} · {s} · {Bi:.1}", .{ ref.name, ref.mime, ref.byte_len });
    }
    return out.toOwnedSlice(gpa);
}

pub fn wrapPromptCard(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    text: []const u8,
    width: usize,
) !void {
    return wrapInputCard(arena, lines, text, width, false, "");
}

/// One queue card for adjacent inputs. Only the pinned copy is height limited.
pub fn layoutQueuedLines(
    arena: std.mem.Allocator,
    queued: []const QueuedEntry,
    width: usize,
    max_rows: usize,
) !std.ArrayList(Line) {
    var lines: std.ArrayList(Line) = .empty;
    if (queued.len == 0 or max_rows < 2 or width < 12) return lines;

    const body_width = width -| 4;
    if (body_width < 8) return lines;

    var has_cancellable = false;
    var has_immediate = false;
    for (queued) |item| {
        if (!item.sent) has_cancellable = true;
        if (item.immediate) has_immediate = true;
    }

    const header_prefix: []const u8 = if (has_immediate)
        "   Sending now…"
    else if (!has_cancellable)
        "   " ++ sent_label
    else if (queued.len == 1)
        "   Queued"
    else
        try std.fmt.allocPrint(arena, "   {d} queued", .{queued.len});

    const hint: []const u8 = if (!has_cancellable or has_immediate)
        ""
    else if (width >= 60)
        "  ·  ↑ edit · Ctrl+X cancel · Ctrl+Enter send now"
    else if (width >= 40)
        "  ·  ↑ edit · Ctrl+X cancel"
    else
        "";

    try lines.append(arena, .{
        .text = header_prefix,
        .style = Palette.prompt_hint,
        .text2 = hint,
        .style2 = Palette.prompt_hint_dim,
        .fill_style = Palette.prompt_panel,
    });

    var body: std.ArrayList(Line) = .empty;
    for (queued) |item| {
        const display_text = try queuedDisplayText(arena, item);
        const first_prefix: []const u8 = if (item.sent and has_cancellable) " · " else " ↪ ";
        const first_style = if (item.sent and has_cancellable) Palette.prompt_hint else Palette.steer;
        if (std.mem.trim(u8, display_text, " \t\r\n").len == 0) {
            try body.append(arena, .{
                .text = first_prefix,
                .style = first_style,
                .text2 = if (item.label.len > 0) item.label else "(empty input)",
                .style2 = Palette.steer_text,
                .fill_style = Palette.prompt_panel,
                .timestamp_ms = item.timestamp_ms,
            });
            continue;
        }
        var first = true;
        var logical = std.mem.splitScalar(u8, display_text, '\n');
        while (logical.next()) |raw_line| {
            var rest = raw_line;
            while (true) {
                const take = render.promptRowEnd(rest, 0, body_width);
                try body.append(arena, .{
                    .text = if (first) first_prefix else "   ",
                    .style = if (first) first_style else Palette.steer_text,
                    .text2 = rest[0..take],
                    .style2 = Palette.steer_text,
                    .fill_style = Palette.prompt_panel,
                    .timestamp_ms = item.timestamp_ms,
                });
                first = false;
                rest = rest[take..];
                if (rest.len == 0) break;
            }
        }
    }

    const body_budget = max_rows - 1;
    if (body.items.len <= body_budget) {
        try lines.appendSlice(arena, body.items);
        if (lines.items.len < max_rows) {
            try lines.append(arena, .{
                .text = "",
                .style = Palette.prompt_text,
                .fill_style = Palette.prompt_panel,
            });
        }
    } else {
        const keep = body_budget -| 1;
        try lines.appendSlice(arena, body.items[0..keep]);
        try lines.append(arena, .{
            .text = "   … more queued",
            .style = Palette.prompt_hint,
            .fill_style = Palette.prompt_panel,
        });
    }
    return lines;
}

/// A queue entry the agent took but has not read (Claude Code reads its
/// input between steps). webui.html says the same.
pub const sent_label = "Sent, read at its next step";

fn queuedDisplayText(arena: std.mem.Allocator, item: QueuedEntry) ![]const u8 {
    const base_text = if (item.from_agent and item.label.len > 0)
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ item.label, item.text })
    else
        item.text;
    if (item.image_count == 0) return base_text;
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.trim(u8, base_text, " \t\r\n").len > 0) {
        try out.appendSlice(arena, base_text);
    }
    for (1..item.image_count + 1) |idx| {
        if (out.items.len > 0 and !std.ascii.isWhitespace(out.items[out.items.len - 1])) {
            try out.append(arena, ' ');
        }
        try out.print(arena, "[image #{d}]", .{idx});
    }
    return out.items;
}

fn wrapInputCard(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    text: []const u8,
    width: usize,
    steer: bool,
    /// Above the text: "Queued" or "Sent…" while the agent has not read it.
    state: []const u8,
) !void {
    const first_prefix = if (steer) " ↪ " else " ❯ ";
    const continuation = "   ";
    const text_style = if (steer) Palette.steer_text else Palette.prompt_text;
    const prefix_cells: usize = 3;
    const body_width = width -| (prefix_cells + 1); // keep right padding
    if (body_width < 8) return;

    const head = try std.fmt.allocPrint(arena, "{s}{s}", .{ if (state.len > 0) "   " else "", state });
    try lines.append(arena, .{ .text = head, .style = Palette.prompt_hint, .fill_style = Palette.prompt_panel });
    // A message with no text (an image alone, say) still gets a visible
    // body rather than a bare prompt mark.
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        var placeholder_style = text_style;
        placeholder_style.italic = true;
        try lines.append(arena, .{
            .text = first_prefix,
            .style = if (steer) Palette.steer else Palette.prompt_mark,
            .text2 = "(empty input)",
            .style2 = placeholder_style,
            .fill_style = Palette.prompt_panel,
        });
        try lines.append(arena, .{ .text = "", .style = Palette.prompt_text, .fill_style = Palette.prompt_panel });
        return;
    }
    var first = true;
    var logical = std.mem.splitScalar(u8, text, '\n');
    while (logical.next()) |raw_line| {
        const source_links = try findLinkSpans(arena, raw_line);
        var rest = raw_line;
        while (true) {
            const take = render.promptRowEnd(rest, 0, body_width);
            const chunk_start = raw_line.len - rest.len;
            const prefix = if (first) first_prefix else continuation;
            const links = try linksForChunk(
                arena,
                source_links,
                chunk_start,
                chunk_start + take,
                prefix.len,
            );
            try lines.append(arena, .{
                .text = prefix,
                .style = if (!first) text_style else if (steer) Palette.steer else Palette.prompt_mark,
                .text2 = rest[0..take],
                .style2 = text_style,
                .fill_style = Palette.prompt_panel,
                .links = links,
                .links_resolved = true,
            });
            first = false;
            if (take == rest.len) break;
            rest = rest[take..];
        }
    }
    try lines.append(arena, .{ .text = "", .style = Palette.prompt_text, .fill_style = Palette.prompt_panel });
}

/// Reasoning/progress narration: a small mark and assistant-priority text,
/// flat on the default background. CONTENT-ONLY like every renderer — the layout loop
/// owns all separating air (see layoutBlockRange's section discipline).
pub fn wrapReasoningCard(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    text: []const u8,
    width: usize,
) !void {
    const prefix = "  · ";
    const cont = "    ";

    // Commentary arrives with inline markdown (**bold**, `code`, links);
    // render it instead of showing the markers verbatim. Newlines flatten
    // to spaces — the card is prose, not layout.
    const flat = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, flat, '\n', ' ');
    const im = try inlineMarkdown(arena, flat);

    const avail = @max(@as(usize, 8), (width -| 2) -| prefix.len);
    var start: usize = 0;
    var first = true;
    while (first or start < im.text.len) {
        var end = wordBreak(im.text, start, avail);
        if (end == start and start < im.text.len) end = hardCellBreak(im.text, start, avail);
        const head: []const u8 = if (first) prefix else cont;
        var styles: std.ArrayList(SyntaxSpan) = .empty;
        var links: std.ArrayList(LinkSpan) = .empty;
        try appendTranslatedInline(arena, &styles, &links, im, start, end, head.len);
        try lines.append(arena, .{
            .text = head,
            .style = if (first) Palette.reasoning_mark else Palette.reasoning,
            .text2 = im.text[start..end],
            .style2 = Palette.reasoning,
            .syntax = styles.items,
            .links = links.items,
            .links_resolved = true,
        });
        first = false;
        start = end;
        while (start < im.text.len and im.text[start] == ' ') start += 1;
        if (start >= im.text.len) break;
    }
}

/// Keep the normal view readable while Ctrl+T retains the complete text.
/// Bound the source window as well as the rows: live thinking can be large.
pub fn wrapReasoningPreview(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    text: []const u8,
    width: usize,
    latest: bool,
) !void {
    const budget = @min(@max(width, 8) * 3 * 4, 4096);
    const start = if (latest and text.len > budget) render.nextCpEndFor(text, text.len - budget) else 0;
    const end = if (latest) text.len else utf8Floor(text, @min(text.len, budget));
    var preview: std.ArrayList(Line) = .empty;
    try wrapReasoningCard(arena, &preview, text[start..end], width -| 2);
    const count = @min(preview.items.len, 3);
    const first = if (latest) preview.items.len - count else 0;
    const output_start = lines.items.len;
    try lines.appendSlice(arena, preview.items[first..][0..count]);
    if (count == 0) return;
    const head = &lines.items[output_start];
    const marker = if (first > 0 or start > 0) "  … " else "  · ";
    const shift = marker.len - head.text.len;
    if (shift > 0) {
        const syntax = try arena.dupe(SyntaxSpan, head.syntax);
        for (syntax) |*span| {
            span.start += shift;
            span.end += shift;
        }
        head.syntax = syntax;
        const links = try arena.dupe(LinkSpan, head.links);
        for (links) |*span| {
            span.start += shift;
            span.end += shift;
        }
        head.links = links;
    }
    head.text = marker;
    head.style = Palette.reasoning_mark;
    if (!latest and (preview.items.len > count or end < text.len)) {
        lines.items[lines.items.len - 1].text3 = " …";
        lines.items[lines.items.len - 1].style3 = Palette.collapse_hint;
    }
}

pub const CollapsedToolRun = struct {
    count: usize,
    /// First block after the run.
    next: usize,
};

pub fn isDiffOutput(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "\n@@ ") != null or std.mem.startsWith(u8, text, "@@ ");
}

/// Tools whose diff output is a change the agent MADE. Only these stop the
/// collapse run below; a diff the agent merely read (`bash git diff …`) is
/// ordinary command output and collapses like any other success. Covers both
/// vocabularies: native (edit/write_file) and guest sessions (Edit/Write/…),
/// whose adapters emit unified diffs.
pub fn isFileEditTool(label: []const u8) bool {
    const authored = [_][]const u8{ "edit", "write_file", "Edit", "Write", "MultiEdit", "NotebookEdit" };
    for (authored) |name| {
        if (std.mem.eql(u8, label, name)) return true;
    }
    return false;
}

/// Successful network reads remain visible even when ordinary successful
/// tools fold into "Ran N commands". Their often-large result bodies stay
/// collapsed; the durable row records exactly which URL/query was accessed.
pub fn isNetworkReadTool(label: []const u8) bool {
    return std.ascii.eqlIgnoreCase(label, "fetch") or
        std.ascii.eqlIgnoreCase(label, "webfetch") or
        std.ascii.eqlIgnoreCase(label, "websearch") or
        std.ascii.eqlIgnoreCase(label, "web_search");
}

/// A failed command can emit hundreds of perfectly ordinary compiler or test
/// lines. Reserve red for the lines that actually summarize the failure; the
/// surrounding transcript stays at the same quiet level as successful tool
/// output, so the useful diagnostic remains easy to find.
pub fn isSalientToolErrorLine(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    const prefixes = [_][]const u8{
        "error:",
        "fatal:",
        "panic:",
        "fail ",
        "fail:",
        "denied:",
        "blocked:",
        "permission denied",
        "access denied",
        "[exit code:",
    };
    for (prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(trimmed, prefix)) return true;
    }
    return std.ascii.findIgnoreCase(trimmed, " fail ") != null or
        std.ascii.findIgnoreCase(trimmed, ": permission denied") != null or
        std.ascii.findIgnoreCase(trimmed, ": access denied") != null;
}

/// A calls-first batch can be visible while its tools are still running.
/// Return its extent only when it is the incomplete tail of the transcript.
pub fn pendingToolBatch(blocks: []const RenderBlock, start: usize) ?CollapsedToolRun {
    if (start >= blocks.len or blocks[start].kind != .tool_call) return null;
    const turn_id = blocks[start].turn_id;
    if (start > 0 and
        blocks[start - 1].kind == .tool_call and
        blocks[start - 1].turn_id == turn_id) return null;

    var calls_end = start;
    while (calls_end < blocks.len and
        blocks[calls_end].kind == .tool_call and
        blocks[calls_end].turn_id == turn_id) : (calls_end += 1)
    {}
    const count = calls_end - start;
    if (count < 2) return null;

    var i = calls_end;
    var results: usize = 0;
    scan_results: while (i < blocks.len and results < count and blocks[i].turn_id == turn_id) {
        switch (blocks[i].kind) {
            .approval, .reasoning, .system_note, .plan => i += 1,
            .tool_result => {
                results += 1;
                i += 1;
            },
            else => break :scan_results,
        }
    }
    if (results < count and i == blocks.len) return .{ .count = count, .next = i };
    return null;
}

/// A session this client knows, for naming the one a session tool targets.
pub const SessionRef = struct { sid: u64, title: []const u8 };

pub const MarlinTool = enum { list, read, message, wait, show_image };

/// Marlin's own agent tools that read as what they do: the cross-session
/// tools (sessions, read_session, message_session, wait_for_session) and
/// show_image, under each backend's name, like isAskUserTool.
pub fn marlinTool(name: []const u8) ?MarlinTool {
    var bare = name;
    for ([_][]const u8{ "mcp__marlin__", "mcp_marlin_", "MCP marlin/" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) bare = name[prefix.len..];
    }
    const table = [_]struct { []const u8, MarlinTool }{
        .{ "sessions", .list },           .{ "read_session", .read },
        .{ "message_session", .message }, .{ "wait_for_session", .wait },
        .{ "show_image", .show_image },
    };
    for (table) |entry| if (std.mem.eql(u8, bare, entry[0])) return entry[1];
    return null;
}

/// A Marlin tool call said as what it does: "Waiting on" "jev · 1a2b3c4d",
/// with a message's first line as the note. The target is the session's
/// title and handle when this client knows the session, else the handle
/// the agent typed. `name` is the shorter form a run of calls lists: the
/// title alone, or the handle when there is no title.
pub const MarlinToolLine = struct { tool: MarlinTool, verb: []const u8, target: []const u8 = "", note: []const u8 = "", name: []const u8 = "" };

pub fn marlinToolLine(
    arena: std.mem.Allocator,
    name: []const u8,
    args_json: []const u8,
    sessions: []const SessionRef,
    done: bool,
) !?MarlinToolLine {
    const tool = marlinTool(name) orelse return null;
    const args = marlinToolArgs(arena, args_json) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => MarlinToolArgs{},
    };
    return try marlinToolLineFrom(arena, tool, args, sessions, done);
}

fn marlinToolLineFrom(
    arena: std.mem.Allocator,
    tool: MarlinTool,
    args: MarlinToolArgs,
    sessions: []const SessionRef,
    done: bool,
) !MarlinToolLine {
    const verb: []const u8 = switch (tool) {
        .list => if (done) "Listed sessions" else "Listing sessions",
        .read => if (done) "Read session" else "Reading session",
        .message => "Message to",
        .wait => if (done) "Waited on" else "Waiting on",
        .show_image => if (done) "Showed" else "Showing",
    };
    if (tool == .list) return .{ .tool = tool, .verb = verb };
    if (tool == .show_image) {
        const file = std.fs.path.basename(args.path orelse "");
        return .{ .tool = tool, .verb = verb, .target = file, .name = file };
    }
    const query = args.handle orelse return .{ .tool = tool, .verb = verb };
    const note = if (args.text) |text|
        std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t\r")
    else
        "";
    for (sessions) |s| {
        if (!session_handle.matchesPrefix(query, s.sid)) continue;
        const known = try arena.alloc(u64, sessions.len);
        for (sessions, known) |other, *sid| sid.* = other.sid;
        var buf: session_handle.Full = undefined;
        const handle = try arena.dupe(u8, session_handle.display(&buf, s.sid, known));
        return .{
            .tool = tool,
            .verb = verb,
            .target = try std.fmt.allocPrint(arena, "{s} · {s}", .{ if (s.title.len > 0) s.title else "(untitled)", handle }),
            .note = note,
            .name = if (s.title.len > 0) s.title else handle,
        };
    }
    return .{ .tool = tool, .verb = verb, .target = query, .note = note, .name = query };
}

/// A run of calls to one session tool in a folded trail, said in one row:
/// "Message to steward, postgres, voyage". A call whose result failed
/// ends the run, so its error stays under its own row. The run's message
/// note shows only when every call sent the same first line.
const MarlinToolRun = struct { line: MarlinToolLine, last: usize };

fn marlinToolRun(
    arena: std.mem.Allocator,
    blocks: []const RenderBlock,
    start: usize,
    end: usize,
    sessions: []const SessionRef,
) !?MarlinToolRun {
    const first = blocks[start];
    const tool = marlinTool(first.label) orelse return null;
    if (tool == .show_image) return null;
    var names: std.ArrayList([]const u8) = .empty;
    var note: ?[]const u8 = null;
    var calls: usize = 0;
    var done = true;
    var last = start;
    var i = start;
    scan: while (i < end) : (i += 1) {
        const b = blocks[i];
        if (b.turn_id != first.turn_id) break;
        switch (b.kind) {
            .tool_call => {
                if (marlinTool(b.label) != tool) break;
                const result = pairedToolResult(blocks, i);
                if (result) |r| if (r.status != .ok) break;
                if (result == null) done = false;
                const line = (try marlinToolLine(arena, b.label, b.text, sessions, false)).?;
                calls += 1;
                note = if (note) |seen| (if (std.mem.eql(u8, seen, line.note)) seen else "") else line.note;
                for (names.items) |seen| if (std.mem.eql(u8, seen, line.name)) {
                    last = i;
                    continue :scan;
                };
                if (line.name.len > 0) try names.append(arena, line.name);
            },
            .tool_result => {
                const call = pairedToolCallIndex(blocks, i) orelse break;
                if (call < start) break;
            },
            else => break,
        }
        last = i;
    }
    if (calls < 2) return null;
    const line = try marlinToolLineFrom(arena, tool, .{}, sessions, done);
    return .{ .line = .{
        .tool = tool,
        .verb = line.verb,
        .target = try std.mem.join(arena, ", ", names.items),
        .note = note orelse "",
    }, .last = last };
}

const RepeatedToolRun = struct {
    calls: [3]usize = .{ 0, 0, 0 },
    counts: [3]usize = .{ 0, 0, 0 },
    period: usize = 0,
    last: usize = 0,
};

fn isFoldableRepeatCall(blocks: []const RenderBlock, call_idx: usize) bool {
    const rb = blocks[call_idx];
    if (rb.kind != .tool_call) return false;
    if (isAskUserTool(rb.label) or marlinTool(rb.label) != null) return false;
    if (pairedToolResult(blocks, call_idx)) |res| {
        if (res.status != .ok) return false;
        if (hasFreshImage(blocks, res)) return false;
        if (isFileEditTool(rb.label) and isDiffOutput(res.text)) return false;
    }
    return true;
}

/// Group consecutive repeated tool calls (`A, A, A` → `A · ×3`) and short
/// alternating cycles (`A, B, A, B, A` → `A · ×3`, `B · ×2`) as they arrive.
/// Failures, authored diffs, images, prose, and turn boundaries break the run.
fn repeatedToolRun(
    arena: std.mem.Allocator,
    blocks: []const RenderBlock,
    start: usize,
    end: usize,
    cwd: []const u8,
) !?RepeatedToolRun {
    if (!isFoldableRepeatCall(blocks, start)) return null;
    const turn_id = blocks[start].turn_id;
    const Entry = struct { call_idx: usize, last_block: usize, name: []const u8, arg: []const u8 };
    var seq: std.ArrayList(Entry) = .empty;
    var i = start;
    while (i < end) : (i += 1) {
        const b = blocks[i];
        if (b.turn_id != turn_id) break;
        switch (b.kind) {
            .tool_call => {
                if (!isFoldableRepeatCall(blocks, i)) break;
                const res = pairedToolResult(blocks, i);
                // Compact previews can coincide even for distinct commands.
                const name = toolDisplayName(b.label);
                const arg = if (std.ascii.eqlIgnoreCase(b.label, "bash"))
                    rawShellCommand(arena, b.text) orelse b.text
                else
                    (try completedToolDisplayArg(arena, b, res, cwd)) orelse "";
                try seq.append(arena, .{ .call_idx = i, .last_block = i, .name = name, .arg = arg });
            },
            .tool_result => {
                const call = pairedToolCallIndex(blocks, i) orelse break;
                if (call < start) break;
                var in_seq = false;
                for (seq.items) |entry| if (entry.call_idx == call) {
                    in_seq = true;
                    break;
                };
                if (!in_seq) break;
                seq.items[seq.items.len - 1].last_block = i;
            },
            else => break,
        }
    }
    for ([_]usize{ 1, 2, 3 }) |period| {
        if (seq.items.len < period * 2) continue;
        var matched: usize = period;
        while (matched < seq.items.len) : (matched += 1) {
            const a = seq.items[matched];
            const b = seq.items[matched % period];
            if (!std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.arg, b.arg)) break;
        }
        if (matched < period * 2) continue;
        var run = RepeatedToolRun{ .period = period, .last = seq.items[matched - 1].last_block };
        for (0..period) |pos| {
            run.calls[pos] = seq.items[pos].call_idx;
            run.counts[pos] = matched / period + @intFromBool(pos < (matched % period));
        }
        return run;
    }
    return null;
}

// The guest activity snapshot caps detail at 1 KiB. Prefer the corresponding
// recorded call when a multiline script would otherwise be incomplete.
fn activityCall(item: proto.GuestActivity, blocks: []const RenderBlock) ?RenderBlock {
    if (item.id.len > 0 and blocks.len > 0) {
        const turn_id = blocks[blocks.len - 1].turn_id;
        var i = blocks.len;
        while (i > 0 and blocks[i - 1].turn_id == turn_id) {
            i -= 1;
            const rb = blocks[i];
            if (rb.kind == .tool_call and std.mem.eql(u8, rb.call_id, item.id))
                return rb;
        }
    }
    return null;
}

/// A live activity row for one of Marlin's own tools, said as what it does
/// ("Waiting on chat · cbf5d5c5"), else null. The call's block carries its
/// arguments; without one (marlin top, a subagent's call) the activity's
/// detail does: Codex's arguments as JSON, Claude Code's bare handle.
pub fn marlinActivityLabel(
    arena: std.mem.Allocator,
    item: proto.GuestActivity,
    blocks: []const RenderBlock,
    sessions: []const SessionRef,
) !?[]const u8 {
    const tool = marlinTool(item.name) orelse return null;
    if (activityCall(item, blocks)) |rb| return marlinToolStatus(arena, rb, sessions);
    const args = marlinToolArgs(arena, item.detail) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => MarlinToolArgs{ .handle = if (looksLikeHandle(item.detail)) item.detail else null },
    };
    return try marlinStatusText(arena, try marlinToolLineFrom(arena, tool, args, sessions, false));
}

fn looksLikeHandle(text: []const u8) bool {
    if (text.len < session_handle.min_prefix_len or text.len > session_handle.full_len) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

const MarlinToolArgs = struct { handle: ?[]const u8 = null, text: ?[]const u8 = null, path: ?[]const u8 = null };

/// The handle and text of a session tool call. Claude Code and native calls
/// carry them at the top; Codex records its whole MCP item under "arguments"
/// (an object, or a JSON string); Antigravity nests rawInput under "input".
fn marlinToolArgs(arena: std.mem.Allocator, args_json: []const u8) !MarlinToolArgs {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{});
    if (root != .object) return .{};
    const top = root.object;
    var nested: ?std.json.ObjectMap = null;
    if (top.get("arguments")) |v| switch (v) {
        .object => |o| nested = o,
        .string => |s| {
            const inner = try std.json.parseFromSliceLeaky(std.json.Value, arena, s, .{});
            if (inner == .object) nested = inner.object;
        },
        else => {},
    } else if (top.get("input")) |v| switch (v) {
        .object => |o| nested = o,
        else => {},
    };
    const str = struct {
        fn get(primary: ?std.json.ObjectMap, fallback: std.json.ObjectMap, key: []const u8) ?[]const u8 {
            if (primary) |o| if (o.get(key)) |v| if (v == .string) return v.string;
            const v = fallback.get(key) orelse return null;
            return if (v == .string) v.string else null;
        }
    }.get;
    return .{
        .handle = str(nested, top, "handle"),
        .text = str(nested, top, "text"),
        .path = str(nested, top, "path"),
    };
}

/// A Marlin tool's row: the verb, its target, and a message's first line.
fn appendMarlinToolLine(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    rb: RenderBlock,
    line: MarlinToolLine,
    w: usize,
) !void {
    const output_start = lines.items.len;
    defer stampOutputLines(lines.items[output_start..], rb.timestamp_ms);
    // A message sent leads with its direction, not the tool glyph, so the
    // conversation between sessions reads apart from the machinery.
    const glyph = if (line.tool == .message) message_out_glyph else "⚙";
    const head = try std.fmt.allocPrint(alloc, "  {s} {s}{s}", .{ glyph, line.verb, if (line.target.len > 0) " " else "" });
    const target = line.target[0..hardCellBreak(line.target, 0, w -| (displayWidth(head) + 2))];
    var note: []const u8 = "";
    if (line.note.len > 0) {
        const room = w -| (displayWidth(head) + displayWidth(target) + 5);
        const cut = hardCellBreak(line.note, 0, room);
        if (cut > 0) note = try std.fmt.allocPrint(alloc, ": {s}{s}", .{ line.note[0..cut], if (cut < line.note.len) "…" else "" });
    }
    try lines.append(alloc, .{
        .text = head,
        .style = Palette.tool,
        .text2 = target,
        .style2 = Palette.tool_cmd,
        .text3 = note,
        .style3 = Palette.collapse_hint,
        .syntax = if (line.tool == .message) try arrowSpan(alloc, Palette.message_out) else &.{},
    });
}

/// Which way a message between sessions went: ← received, → sent.
pub const message_in_glyph = "←";
pub const message_out_glyph = "→";

/// The arrow at the head of a message row ("  ← …"), in its direction's
/// colour; the rest of the row keeps its own styles.
fn arrowSpan(alloc: std.mem.Allocator, style: vaxis.Style) ![]const SyntaxSpan {
    const span = try alloc.alloc(SyntaxSpan, 1);
    span[0] = .{ .start = 2, .end = 2 + message_in_glyph.len, .style = style };
    return span;
}

/// A tool call's row: a session tool said as what it does, anything else
/// as its name and argument.
fn appendCallLine(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    rb: RenderBlock,
    cwd: []const u8,
    sessions: []const SessionRef,
    w: usize,
    note: ?[]const u8,
    result: ?RenderBlock,
) !void {
    if (try marlinToolLine(alloc, rb.label, rb.text, sessions, result != null)) |line| {
        var display = line;
        if (line.tool == .show_image and result != null and result.?.images.len == 0)
            display.verb = "Image unavailable ·";
        return appendMarlinToolLine(alloc, lines, rb, display, w);
    }
    try appendToolCallLine(alloc, lines, rb, cwd, w, note, result);
}

/// The running-status words for a call: a session tool as what it does
/// ("Waiting on jev · 1a2b3c4d"), else null.
fn marlinToolStatus(arena: std.mem.Allocator, rb: RenderBlock, sessions: []const SessionRef) !?[]const u8 {
    const line = (try marlinToolLine(arena, rb.label, rb.text, sessions, false)) orelse return null;
    return try marlinStatusText(arena, line);
}

fn marlinStatusText(arena: std.mem.Allocator, line: MarlinToolLine) ![]const u8 {
    if (line.target.len == 0) return line.verb;
    return try std.fmt.allocPrint(arena, "{s} {s}", .{ line.verb, line.target });
}

/// ask_user under each backend's name: native, Claude Code's MCP prefix,
/// and Codex's "MCP server/tool" label.
pub fn isAskUserTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "ask_user") or
        std.mem.eql(u8, name, "mcp__marlin__ask_user") or
        std.mem.eql(u8, name, "mcp_marlin_ask_user") or
        std.mem.eql(u8, name, "MCP marlin/ask_user");
}

/// An ask_user call as what happened rather than as tool machinery: the
/// question, every option with the pick marked, and the user's own words
/// when they typed instead of picking. Without a result the options stand
/// unmarked (the turn ended before an answer).
pub fn appendQuestionRecord(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    call: RenderBlock,
    result: ?RenderBlock,
    w: usize,
) !void {
    const args = questionArgs(alloc, call.text);
    const answered = result != null and result.?.status == .ok;
    const answer: ?[]const u8 = if (result) |r| questionAnswer(alloc, r.text) else null;
    try blankLine(alloc, lines);
    try wrapPrefixed(alloc, lines, "  ? ", if (args.question.len > 0) args.question else "(question)", Palette.question_head, w);
    var picked = false;
    for (args.options, 1..) |option, n| {
        const chosen = answered and std.mem.eql(u8, std.mem.trim(u8, option, " \t"), answer.?);
        picked = picked or chosen;
        const row = try std.fmt.allocPrint(alloc, "{s} {d}. {s}", .{ if (chosen) "✓" else " ", n, option });
        try wrapPrefixed(alloc, lines, "    ", row, if (chosen) Palette.user else Palette.question_option, w);
    }
    if (picked) return;
    if (answered and answer.?.len > 0)
        try wrapPrefixed(alloc, lines, "  ↳ ", answer.?, Palette.user, w)
    else if (result != null)
        try wrapPrefixed(alloc, lines, "  ↳ ", if (answer.?.len > 0) answer.? else "no answer", Palette.note, w);
}

const QuestionArgs = struct { question: []const u8 = "", options: []const []const u8 = &.{} };

/// Native and Claude Code store `{question, options}`; Codex nests them under
/// `arguments`; Antigravity nests rawInput under `input`.
pub fn questionArgs(alloc: std.mem.Allocator, args_json: []const u8) QuestionArgs {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, args_json, .{}) catch return .{};
    if (root != .object) return .{};
    const obj = if (root.object.get("question") != null)
        root.object
    else if (root.object.get("arguments")) |inner|
        (if (inner == .object) inner.object else root.object)
    else if (root.object.get("input")) |inner|
        (if (inner == .object) inner.object else root.object)
    else
        root.object;
    var out: QuestionArgs = .{};
    if (obj.get("question")) |q| if (q == .string) {
        out.question = q.string;
    };
    if (obj.get("options")) |opts| if (opts == .array) {
        var list: std.ArrayList([]const u8) = .empty;
        for (opts.array.items) |o| if (o == .string) list.append(alloc, o.string) catch return out;
        out.options = list.items;
    };
    return out;
}

/// The answer text: verbatim for native and Claude Code; Codex hands back
/// the MCP result object, whose text content is the answer. A JSON null
/// (Codex's body for a call that never returned) is no answer.
pub fn questionAnswer(alloc: std.mem.Allocator, body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "null")) return "";
    if (trimmed.len == 0 or trimmed[0] != '{') return trimmed;
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, trimmed, .{}) catch return trimmed;
    if (root != .object) return trimmed;
    const content = root.object.get("content") orelse return trimmed;
    if (content != .array) return trimmed;
    var out: std.ArrayList(u8) = .empty;
    for (content.array.items) |item| {
        if (item != .object) continue;
        const text = item.object.get("text") orelse continue;
        if (text != .string) continue;
        if (out.items.len > 0) out.append(alloc, '\n') catch return trimmed;
        out.appendSlice(alloc, text.string) catch return trimmed;
    }
    return if (out.items.len > 0) std.mem.trim(u8, out.items, " \t\r\n") else trimmed;
}

/// Flatten blocks + delta into wrapped display lines for a given width.
/// Returned list and its line slices use `arena` (per-frame).
/// Render blocks[start..end) as display lines. `alloc` owns every derived
/// string: the frame arena for the live tail, the layout cache's arena for
/// baked completed turns. `allow_fold` enables the running-command fold,
/// which reads live session state and therefore applies only to the tail.
/// Ctrl+T exposes the recorded script verbatim, including setup, quoting and
/// heredocs. Hard wrapping keeps indentation and spaces intact when copied.
fn appendShellScript(arena: std.mem.Allocator, lines: *std.ArrayList(Line), raw: []const u8, width: usize) !void {
    const header = "  ⚙ Bash ";
    const prefix = if (width > displayWidth(header) + 2) header else "";
    const indent = try spaces(arena, displayWidth(prefix));
    const cells = @max(1, width -| (displayWidth(prefix) + 2));
    var first = true;
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |row| {
        var start: usize = 0;
        while (true) {
            const end = hardCellBreak(row, start, cells);
            const head = if (first) prefix else indent;
            try lines.append(arena, .{
                .text = head,
                .style = Palette.tool,
                .text2 = row[start..end],
                .style2 = Palette.shell_command,
                .syntax = try shellCommandSpans(arena, row[start..end], head.len),
                .copy = if (start > 0) render.continuationCopy(indent.len, false) else .{ .content_col = @intCast(indent.len) },
            });
            first = false;
            if (end >= row.len) break;
            start = end;
        }
    }
}

/// The collapsed-transcript machinery renders call/result pairs from two
/// places (the sequential walk and batch-failure expansion); one renderer
/// each keeps them identical.
pub fn appendToolCallLine(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    rb: RenderBlock,
    cwd: []const u8,
    w: usize,
    /// Dim annotation after the argument (e.g. "96 bytes" distilled from an
    /// authored diff's intro line, which is not rendered as a body line).
    note: ?[]const u8,
    /// A paired completed result can carry fields omitted from the started
    /// event. Codex WebSearch, for example, reports an empty query at start
    /// and the actual query only on completion.
    completed_result: ?RenderBlock,
) !void {
    const output_start = lines.items.len;
    defer stampOutputLines(lines.items[output_start..], rb.timestamp_ms);
    // Keep the machinery subdued. Bash commands receive semantic shell
    // roles; for file tools the emphasized value is a path.
    const preview = try callPreview(alloc, rb, completed_result, cwd);
    const name = preview.name;
    const head = try std.fmt.allocPrint(alloc, "  ⚙ {s} ", .{name});
    const note_text: []const u8 = if (note) |n|
        try std.fmt.allocPrint(alloc, " · {s}", .{n})
    else
        "";
    if (preview.arg.len > 0) {
        const h = preview.arg;
        const available = w -| (displayWidth(head) + displayWidth(note_text) + 2);
        const end = hardCellBreak(h, 0, available);
        const hi_capped = if (end < h.len and available > 0 and std.ascii.eqlIgnoreCase(rb.label, "bash"))
            try std.mem.concat(alloc, u8, &.{ h[0..hardCellBreak(h, 0, available - 1)], "…" })
        else
            h[0..end];
        const is_bash = std.mem.eql(u8, name, "Bash");
        try lines.append(alloc, .{
            .text = head,
            .style = Palette.tool,
            .text2 = hi_capped,
            .style2 = if (is_bash) Palette.shell_command else Palette.tool_cmd,
            .text3 = note_text,
            .style3 = Palette.collapse_hint,
            .syntax = if (is_bash)
                try shellCommandSpans(alloc, hi_capped, head.len)
            else
                try diffCountSpans(alloc, note_text, head.len + hi_capped.len),
        });
    } else {
        const bare_head = if (note_text.len > 0) std.mem.trimEnd(u8, head, " ") else head;
        try lines.append(alloc, .{
            .text = bare_head,
            .style = Palette.tool,
            .text2 = note_text,
            .style2 = Palette.collapse_hint,
            .syntax = try diffCountSpans(alloc, note_text, bare_head.len),
        });
    }
}

pub fn appendNetworkSuccessLine(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    rb: RenderBlock,
    result: RenderBlock,
    cwd: []const u8,
    w: usize,
) !void {
    const output_start = lines.items.len;
    defer stampOutputLines(lines.items[output_start..], result.timestamp_ms);
    const action: []const u8 = if (std.ascii.findIgnoreCase(rb.label, "search") != null)
        "Searched"
    else
        "Fetched";
    const head = try std.fmt.allocPrint(alloc, "  ✓ {s} ", .{action});
    const arg = (try completedToolDisplayArg(alloc, rb, result, cwd)) orelse toolDisplayName(rb.label);
    const capped = arg[0..utf8Floor(arg, @min(arg.len, w -| (head.len + 2)))];
    const payload_bytes: u64 = result.payload_bytes orelse @intCast(result.text.len);
    const detail = try std.fmt.allocPrint(alloc, "{s} · {Bi:.1}", .{
        if (capped.len < arg.len) "…" else "",
        payload_bytes,
    });
    try lines.append(alloc, .{
        .text = head,
        .style = Palette.note,
        .text2 = capped,
        .style2 = Palette.tool_cmd,
        .text3 = detail,
        .style3 = Palette.collapse_hint,
    });
}

/// Color the compact diffstat at the end of a tool-line note without
/// sacrificing the separate machinery/path/note styles used by the row.
fn diffCountSpans(alloc: std.mem.Allocator, note: []const u8, base: usize) ![]const SyntaxSpan {
    const plus_space = std.mem.lastIndexOf(u8, note, " +") orelse return &.{};
    const minus_space = std.mem.indexOfPos(u8, note, plus_space + 2, " -") orelse return &.{};
    const plus = plus_space + 1;
    const minus = minus_space + 1;
    if (plus + 1 == minus_space or minus + 1 == note.len) return &.{};
    for (note[plus + 1 .. minus_space]) |c| if (!std.ascii.isDigit(c)) return &.{};
    for (note[minus + 1 ..]) |c| if (!std.ascii.isDigit(c)) return &.{};

    const spans = try alloc.alloc(SyntaxSpan, 2);
    spans[0] = .{
        .start = base + plus,
        .end = base + minus_space,
        .style = .{ .fg = Palette.diff_add.fg, .bold = true },
    };
    spans[1] = .{
        .start = base + minus,
        .end = base + note.len,
        .style = .{ .fg = Palette.diff_del.fg, .bold = true },
    };
    return spans;
}

/// The ⚙-line annotation distilled from an authored diff's intro line:
/// "created x (96 bytes)" → "96 bytes" · "edited 2 hunks in x" → "2 hunks" ·
/// "wrote 84 bytes to x" → "84 bytes" · "replaced 3 occurrence(s) in x" →
/// "3 occurrence(s)". Null when the first line matches no known intro.
pub fn diffIntroNote(text: []const u8) ?[]const u8 {
    const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (std.mem.endsWith(u8, first, " bytes)")) {
        if (std.mem.lastIndexOfScalar(u8, first, '(')) |open|
            return first[open + 1 .. first.len - 1];
    }
    if (std.mem.startsWith(u8, first, "wrote ")) {
        if (std.mem.indexOf(u8, first, " bytes to ")) |at| return first[6 .. at + 6];
    }
    for ([_][]const u8{ " hunk", " occurrence" }) |word| {
        const at = std.mem.indexOf(u8, first, word) orelse continue;
        const count_start = (std.mem.lastIndexOfScalar(u8, first[0..at], ' ') orelse continue) + 1;
        const in_at = std.mem.indexOfPos(u8, first, at, " in ") orelse continue;
        return first[count_start..in_at];
    }
    return null;
}

const DiffStats = struct {
    added: usize = 0,
    removed: usize = 0,
};

/// Count changed lines in native and guest-authored diffs. Creation previews
/// carry their omitted-line count explicitly, so their diffstat remains exact.
fn diffStats(text: []const u8) DiffStats {
    var stats: DiffStats = .{};
    var in_hunk = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@ ")) in_hunk = true;
        if (line.len == 0) in_hunk = false;
        if (std.mem.startsWith(u8, line, "+") and (in_hunk or !std.mem.startsWith(u8, line, "+++"))) {
            stats.added += 1;
        } else if (std.mem.startsWith(u8, line, "-") and (in_hunk or !std.mem.startsWith(u8, line, "---"))) {
            stats.removed += 1;
        } else if (std.mem.startsWith(u8, line, "… ") and std.mem.endsWith(u8, line, " more new lines")) {
            const count = line["… ".len .. line.len - " more new lines".len];
            stats.added += std.fmt.parseInt(usize, count, 10) catch 0;
        }
    }
    return stats;
}

pub fn diffSummaryNote(alloc: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const intro = diffIntroNote(text);
    if (intro == null and !isDiffOutput(text)) return null;
    const stats = diffStats(text);
    if (intro) |note| {
        if (stats.added == 0 and stats.removed == 0) return note;
        return try std.fmt.allocPrint(alloc, "{s} · +{d} -{d}", .{ note, stats.added, stats.removed });
    }
    return try std.fmt.allocPrint(alloc, "+{d} -{d}", .{ stats.added, stats.removed });
}

pub fn appendToolResultLines(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), rb: RenderBlock, tool_label: []const u8) !void {
    const output_start = lines.items.len;
    defer stampOutputLines(lines.items[output_start..], rb.timestamp_ms);
    // Collapsed: show at most 8 lines — but a diff the agent
    // AUTHORED (edit/write tools) shows whole (up to 24) because
    // a truncated diff misleads. Diffs merely read via bash keep
    // diff coloring but the ordinary cap.
    // A shown image's row already says so; the image follows.
    if (marlinTool(tool_label) == .show_image and rb.status == .ok) return;
    const is_diff = isDiffOutput(rb.text);
    const authored = is_diff and isFileEditTool(tool_label);
    const max_shown: usize = if (authored) 24 else 8;
    var language = if (is_diff) diffLanguage(rb.text) else SyntaxLanguage.generic;
    var shown: usize = 0;
    var total: usize = 0;
    var diff_nums: DiffLineNumbers = .{};
    var first = true;
    var it = std.mem.splitScalar(u8, rb.text, '\n');
    while (it.next()) |l| {
        defer first = false;
        if (l.len == 0) diff_nums.active = false;
        if (!diff_nums.active and (std.mem.startsWith(u8, l, "--- ") or std.mem.startsWith(u8, l, "+++ ")) and
            !std.mem.eql(u8, l[4..], "/dev/null")) language = render.languageForPath(l[4..]);
        // An authored diff's intro line ("created x (96 bytes)") is rendered
        // as a dim note on the ⚙ line instead; the hunks speak for themselves.
        if (first and authored and rb.status == .ok and diffIntroNote(rb.text) != null) continue;
        total += 1;
        if (shown < max_shown) {
            if (rb.status == .ok and is_diff) {
                if (try appendDiffLine(alloc, lines, "    ", l, language, Palette.tool_out, &diff_nums))
                    shown += 1
                else
                    total -= 1;
                continue;
            } else if (rb.status != .ok) {
                // One failure marker establishes the section;
                // repeating it for every stack-frame line creates
                // a solid red wall with no visual hierarchy.
                const prefix: []const u8 = if (shown == 0) switch (rb.status) {
                    .err => "    ✗ ",
                    .denied => "    ⊘ ",
                    .interrupted => "    ⏹ ",
                    .ok => unreachable,
                } else "      ";
                const salient = isSalientToolErrorLine(l) or
                    (rb.status == .denied and shown == 0);
                try lines.append(alloc, .{
                    .text = prefix,
                    .style = if (shown == 0) Palette.tool_err else Palette.tool_out,
                    .text2 = l,
                    .style2 = if (salient) Palette.tool_err else Palette.tool_out,
                });
            } else {
                const glyph = "    ";
                const git_syntax = try gitLogSpans(alloc, l, glyph.len);
                if (git_syntax.len > 0) {
                    try lines.append(alloc, .{
                        .text = glyph,
                        .style = Palette.tool_out,
                        .text2 = l,
                        .style2 = Palette.git_subject,
                        .syntax = git_syntax,
                    });
                } else {
                    const prefixed = try std.fmt.allocPrint(alloc, "{s}{s}", .{ glyph, l });
                    try lines.append(alloc, .{ .text = prefixed, .style = Palette.tool_out });
                }
            }
            shown += 1;
        }
    }
    if (total > shown) {
        const more = try std.fmt.allocPrint(alloc, "    … {d} more lines", .{total - shown});
        try lines.append(alloc, .{ .text = more, .style = Palette.tool_out });
    }
}

/// One completed tool batch: N consecutive same-turn calls followed by
/// their N results (approval/reasoning/note blocks may interleave). Results
/// are persisted in call order, so pairing is positional.
pub const ScannedBatch = struct {
    next: usize,
    complete: bool,
    ok_count: usize,
};

pub const ExpandPair = struct {
    call: usize,
    result: usize,
    show_result: bool = true,
};

/// Prefer durable call IDs; when IDs are unavailable, fall back to a
/// calls-first batch with results in the same order.
fn pairedToolResult(blocks: []const RenderBlock, call_idx: usize) ?RenderBlock {
    if (call_idx >= blocks.len or blocks[call_idx].kind != .tool_call) return null;
    const turn_id = blocks[call_idx].turn_id;
    if (blocks[call_idx].call_id.len > 0) {
        for (blocks[call_idx + 1 ..]) |candidate| {
            if (candidate.turn_id != turn_id) break;
            if (candidate.kind == .tool_result and std.mem.eql(u8, candidate.call_id, blocks[call_idx].call_id)) return candidate;
        }
        return null;
    }
    var calls_start = call_idx;
    while (calls_start > 0 and blocks[calls_start - 1].kind == .tool_call and
        blocks[calls_start - 1].turn_id == turn_id) : (calls_start -= 1)
    {}
    const ordinal = call_idx - calls_start;

    var calls_end = call_idx + 1;
    while (calls_end < blocks.len and blocks[calls_end].kind == .tool_call and
        blocks[calls_end].turn_id == turn_id) : (calls_end += 1)
    {}

    var result_ordinal: usize = 0;
    var i = calls_end;
    while (i < blocks.len and blocks[i].turn_id == turn_id) : (i += 1) {
        switch (blocks[i].kind) {
            .approval, .reasoning, .system_note, .plan => {},
            .tool_result => {
                if (result_ordinal == ordinal) return blocks[i];
                result_ordinal += 1;
            },
            else => break,
        }
    }
    return null;
}

fn pairedToolCallIndex(blocks: []const RenderBlock, result_idx: usize) ?usize {
    const result = blocks[result_idx];
    if (result.call_id.len == 0) return null;
    var i = result_idx;
    while (i > 0) {
        i -= 1;
        if (blocks[i].turn_id != result.turn_id) break;
        if (blocks[i].kind == .tool_call and std.mem.eql(u8, blocks[i].call_id, result.call_id)) return i;
    }
    return null;
}

/// Scan the batch starting at `start`; pairs that must stay visible (failed
/// results, or author-diffs from the edit/write tools whose truncation would
/// mislead) are appended to `expand`. Successful network reads retain only a
/// compact success row: page/search result bodies remain folded.
pub fn scanToolBatch(
    alloc: std.mem.Allocator,
    blocks: []const RenderBlock,
    start: usize,
    expand: *std.ArrayList(ExpandPair),
) !ScannedBatch {
    const turn_id = blocks[start].turn_id;
    var calls_end = start;
    while (calls_end < blocks.len and
        blocks[calls_end].kind == .tool_call and
        blocks[calls_end].turn_id == turn_id) : (calls_end += 1)
    {}
    const call_count = calls_end - start;

    var matched: usize = 0;
    var ok_count: usize = 0;
    var i = calls_end;
    while (i < blocks.len and matched < call_count) : (i += 1) {
        switch (blocks[i].kind) {
            .approval, .reasoning, .system_note, .plan => {},
            .tool_result => {
                const call_idx = pairedToolCallIndex(blocks, i) orelse start + matched;
                const failed = blocks[i].status != .ok;
                const author_diff = isDiffOutput(blocks[i].text) and
                    isFileEditTool(blocks[call_idx].label);
                const network_read = !failed and isNetworkReadTool(blocks[call_idx].label);
                const question = isAskUserTool(blocks[call_idx].label);
                // An image a tool returned is there to be seen, unless the
                // transcript already shows it (the agent read a pasted one).
                const image = hasFreshImage(blocks, blocks[i]);
                if (failed or author_diff or network_read or question or image) {
                    try expand.append(alloc, .{
                        .call = call_idx,
                        .result = i,
                        .show_result = !network_read,
                    });
                } else {
                    ok_count += 1;
                }
                matched += 1;
            },
            else => break,
        }
    }
    return .{ .next = i, .complete = matched == call_count, .ok_count = ok_count };
}

/// Emit and reset the accumulated "Ran N commands" summary. Deferred so
/// consecutive tool stretches merge across interleaved commentary cards
/// instead of stacking one summary line per provider round.
pub fn flushRanSummary(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), pending: *usize, timestamp_ms: ?i64) !void {
    if (pending.* == 0) return;
    try blankLine(alloc, lines);
    const summary = try std.fmt.allocPrint(alloc, "Ran {d} {s}", .{
        pending.*,
        if (pending.* == 1) "command" else "commands",
    });
    try lines.append(alloc, .{
        .timestamp_ms = timestamp_ms,
        .text = "  • ",
        .style = Palette.note,
        .text2 = summary,
        .style2 = Palette.assistant,
        .text3 = " · ctrl+t to view transcript",
        .style3 = Palette.collapse_hint,
    });
    pending.* = 0;
}

pub const PlanTableWidths = struct { task: usize, time: usize };

pub fn planTableWidths(total: usize) PlanTableWidths {
    const time = @min(@as(usize, 10), @max(@as(usize, 7), total / 6));
    return .{ .task = total -| (time + 3), .time = time };
}

pub fn formatPlanDuration(alloc: std.mem.Allocator, duration_ms: u64) ![]const u8 {
    if (duration_ms == 0) return "";
    if (duration_ms < 1_000) return "<1s";
    var buf: [duration_buf_len]u8 = undefined;
    return alloc.dupe(u8, formatSeconds(&buf, (duration_ms +| 500) / 1_000));
}

pub const duration_buf_len = 32;

/// The one human elapsed-time shape in the TUI: `45s`, `8m 12s`, `1h 3m`.
/// Plans, the working ticker, live guest work, and notices all use it, so a
/// glance never has to convert 492s in its head.
pub fn formatSeconds(buf: []u8, seconds: u64) []const u8 {
    if (seconds < 60) return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch "?";
    const minutes = seconds / 60;
    if (minutes < 60) return std.fmt.bufPrint(buf, "{d}m {d}s", .{ minutes, seconds % 60 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}h {d}m", .{ minutes / 60, minutes % 60 }) catch "?";
}

fn secondsAlloc(alloc: std.mem.Allocator, seconds: i64) ![]const u8 {
    var buf: [duration_buf_len]u8 = undefined;
    return alloc.dupe(u8, formatSeconds(&buf, @intCast(@max(seconds, 0))));
}

fn planBorder(
    alloc: std.mem.Allocator,
    widths: PlanTableWidths,
    left: []const u8,
    join: []const u8,
    right: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, left);
    for (0..widths.task) |_| try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, join);
    for (0..widths.time) |_| try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, right);
    return out.toOwnedSlice(alloc);
}

/// Only the latest completed revision appears in the transcript;
/// intermediate plan updates remain implementation detail.
fn visibleCompletedPlan(blocks: []const RenderBlock, index: usize) bool {
    if (index >= blocks.len or !completedPlan(blocks[index].plan_items)) return false;
    for (blocks[index + 1 ..]) |later| {
        if (later.kind == .plan) return false;
    }
    return true;
}

fn completedPlanDuration(items: []const block.PlanItem) u64 {
    var total: u64 = 0;
    for (items) |item| total +|= item.duration_ms;
    return total;
}

fn appendArchivedPlanTable(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    items: []const block.PlanItem,
    width: usize,
) !void {
    try blankLine(alloc, lines);
    if (width < 16) {
        for (items) |item| {
            const duration = try formatPlanDuration(alloc, item.duration_ms);
            const suffix = if (duration.len > 0)
                try std.fmt.allocPrint(alloc, "  {s}", .{duration})
            else
                "";
            try lines.append(alloc, .{
                .text = "  ✔ ",
                .style = Palette.plan_done_mark,
                .text2 = item.step,
                .style2 = Palette.plan_pending,
                .text3 = suffix,
                .style3 = Palette.plan_pending,
            });
        }
    } else {
        const widths = planTableWidths(width);
        try lines.append(alloc, .{
            .text = try planBorder(alloc, widths, "┌", "┬", "┐"),
            .style = Palette.plan_header,
        });
        for (items) |item| {
            const available = widths.task -| 3;
            const end = hardCellBreak(item.step, 0, available);
            const step = item.step[0..end];
            const left = try std.fmt.allocPrint(alloc, "│ ✔ {s}", .{step});
            const left_pad = try spaces(alloc, (widths.task + 1) -| displayWidth(left));
            const duration = try formatPlanDuration(alloc, item.duration_ms);
            const time_pad = try spaces(alloc, widths.time -| (displayWidth(duration) + 1));
            const row = try std.fmt.allocPrint(alloc, "{s}{s}│{s}{s} │", .{
                left, left_pad, time_pad, duration,
            });
            const middle = left.len + left_pad.len;
            const check_start = "│ ".len;
            const spans = try alloc.alloc(SyntaxSpan, 4);
            spans[0] = .{ .start = 0, .end = "│".len, .style = Palette.plan_header };
            spans[1] = .{ .start = check_start, .end = check_start + "✔".len, .style = Palette.plan_done_mark };
            spans[2] = .{ .start = middle, .end = middle + "│".len, .style = Palette.plan_header };
            spans[3] = .{ .start = row.len - "│".len, .end = row.len, .style = Palette.plan_header };
            try lines.append(alloc, .{
                .text = row,
                .style = Palette.plan_pending,
                .syntax = spans,
            });
        }
        try lines.append(alloc, .{
            .text = try planBorder(alloc, widths, "└", "┴", "┘"),
            .style = Palette.plan_header,
        });
    }

    const total_ms = completedPlanDuration(items);
    if (total_ms > 0) {
        const duration = try formatPlanDuration(alloc, total_ms);
        const summary = try std.fmt.allocPrint(alloc, "Completed {d} {s} in {s}", .{
            items.len,
            if (items.len == 1) "step" else "steps",
            duration,
        });
        try wrapPrefixed(alloc, lines, "  ✓ ", summary, Palette.note, width);
    }
}

pub const max_layout_lines: usize = 50_000;

pub const LineRange = struct {
    start: usize,
    rows: []const Line,
};

pub const ApprovalView = struct {
    tool: []const u8,
    arg: []const u8,
    reason: []const u8 = "",
};

/// A parked ask_user question for the picker card. Option slices point into
/// the view's fixed buffers, valid for the frame like ApprovalView's.
pub const QuestionView = struct {
    question: []const u8,
    options: [9][]const u8 = undefined,
    count: usize = 0,
};

/// App-free input to transcript layout. The TUI owns the mutable caches and
/// supplies only the slices and scalar state needed for one frame.
pub const Transcript = struct {
    io: Io,
    blocks: []const RenderBlock,
    queued: []const QueuedEntry = &.{},
    show_tool_transcript: bool,
    state: proto.SessionState,
    /// Inline images; null draws labels only (no Kitty graphics).
    images: ?ImageView = null,
    layout_epoch: u64,
    delta: []const u8,
    reasoning_delta: []const u8,
    spinner_frame: usize,
    shimmer_shades: []const vaxis.Color = &render.shimmer_shades,
    turn_started_ms: i64,
    turn_phase: proto.TurnPhase = .idle,
    phase_started_ms: i64 = 0,
    call_started_ms: i64,
    stream_bytes: u64,
    stream_quiet_ms: u64,
    stream_status_at_ms: i64,
    /// The TUI's TODO table supplies its own spinner and active-step timer;
    /// suppress this competing live-status row while that table is visible.
    show_working_ticker: bool = true,
    /// Guest prose renders as assistant text, exposed thinking gets a compact
    /// preview, and tools use a one-line trail instead of "Ran N commands".
    guest: bool = false,
    guest_activity: []const proto.GuestActivity = &.{},
    cwd: []const u8 = "",
    /// Sessions this client knows, so a session tool names its target.
    sessions: []const SessionRef = &.{},
    approval: ?ApprovalView,
    question: ?QuestionView = null,
    layout_cache: *LayoutCache,
    tail_layout_cache: *TailLayoutCache,
    stream_layout_cache: *StreamLayoutCache,
    /// Streamed rows to show (StreamPacer); all of them by default.
    stream_reveal_rows: usize = std.math.maxInt(usize),
    /// Rows appended after everything else (a shell session's terminal).
    extra_lines: []const Line = &.{},
};

pub const InflightCall = struct { rb: *const RenderBlock, queued: usize };

/// The tool call executing right now. Within the active turn's tail (after
/// the last user_msg/steer), calls precede results in provider order.
pub fn currentInflightCall(blocks: []const RenderBlock) ?InflightCall {
    var start = blocks.len;
    while (start > 0) : (start -= 1) {
        const kind = blocks[start - 1].kind;
        if (kind == .user_msg or kind == .steer) break;
    }
    var calls: usize = 0;
    var results: usize = 0;
    for (blocks[start..]) |rb| switch (rb.kind) {
        .tool_call => calls += 1,
        .tool_result => results += 1,
        else => {},
    };
    if (calls <= results) return null;
    var seen: usize = 0;
    for (blocks[start..]) |*rb| {
        if (rb.kind != .tool_call) continue;
        if (seen == results) return .{ .rb = rb, .queued = calls - results - 1 };
        seen += 1;
    }
    return null;
}

fn streamStatusFresh(transcript: *const Transcript, now_ms: i64) bool {
    return transcript.stream_status_at_ms > 0 and
        now_ms - transcript.stream_status_at_ms <
            (if (transcript.stream_bytes == 0) @as(i64, 15_000) else 3000);
}

pub const StreamTraffic = enum { up, down };

pub fn streamTraffic(transcript: *const Transcript, now_ms: i64) ?StreamTraffic {
    if (transcript.turn_phase != .provider or transcript.stream_bytes == 0 or
        !streamStatusFresh(transcript, now_ms)) return null;
    return if (transcript.stream_quiet_ms < 3000) .up else .down;
}

pub fn workingLabel(transcript: *const Transcript, now_ms: i64) []const u8 {
    if (handoverInProgress(transcript.blocks)) return "Generating handover…";
    if (currentInflightCall(transcript.blocks) != null) return "Running tool…";
    return switch (transcript.turn_phase) {
        .idle => "Working…",
        .starting => "Starting turn thread…",
        .context => "Preparing request context…",
        .provider => if (streamTraffic(transcript, now_ms) != null)
            "Receiving model response…"
        else
            "Waiting for model…",
        .approval => "Waiting for approval…",
        .tool => "Running tool…",
        .child => "Waiting for child agent…",
        .background => "Waiting on background task…",
        .compaction => "Compacting context…",
        .finishing => "Finalizing response…",
    };
}

const WorkingDetail = struct {
    text: []const u8,
    shell_command: ?[]const u8 = null,
    shell_offset: usize = 0,
};

/// Compact live telemetry for the transcript ticker. The returned text begins
/// with a separator so it can be appended directly to the activity label.
pub fn workingDetail(arena: std.mem.Allocator, transcript: *const Transcript) !WorkingDetail {
    const now_ms = nowWallMs(transcript.io);
    const elapsed_s: i64 = if (transcript.turn_started_ms > 0)
        @max(0, @divTrunc(now_ms - transcript.turn_started_ms, 1000))
    else
        0;
    const phase_s: i64 = if (transcript.phase_started_ms > 0)
        @max(0, @divTrunc(now_ms - transcript.phase_started_ms, 1000))
    else
        0;
    // A guest can run dozens of tools without leaving its provider phase.
    // Use the last durable result as the clock between calls, also on reattach.
    const inflight = currentInflightCall(transcript.blocks);
    const last_tool: ?i64 = if (transcript.guest and transcript.turn_phase == .provider and inflight == null) blk: {
        var i = transcript.blocks.len;
        while (i > 0) {
            i -= 1;
            const item = transcript.blocks[i];
            if (item.kind == .user_msg or item.kind == .steer) break;
            if (item.kind == .tool_result) {
                const ts = item.timestamp_ms orelse break;
                if (ts >= transcript.turn_started_ms and ts >= transcript.phase_started_ms and ts <= now_ms) break :blk ts;
                break;
            }
        }
        break :blk null;
    } else null;
    const elapsed = if (last_tool) |ts|
        try std.fmt.allocPrint(arena, " · {s} total · {s} since tool", .{ try secondsAlloc(arena, elapsed_s), try secondsAlloc(arena, @divTrunc(now_ms - ts, 1000)) })
    else if (transcript.guest and transcript.turn_phase == .provider)
        try std.fmt.allocPrint(arena, " · {s} total", .{try secondsAlloc(arena, elapsed_s)})
    else
        try std.fmt.allocPrint(arena, " · {s} total · {s} here", .{
            try secondsAlloc(arena, elapsed_s),
            try secondsAlloc(arena, phase_s),
        });

    var detail = WorkingDetail{ .text = elapsed };
    const stream_fresh = streamStatusFresh(transcript, now_ms);
    if (stream_fresh and inflight == null) {
        const quiet_s = transcript.stream_quiet_ms / 1000;
        if (transcript.stream_bytes == 0) {
            detail.text = try std.fmt.allocPrint(arena, "{s} · waiting for provider · {s}", .{
                elapsed, try secondsAlloc(arena, @intCast(quiet_s)),
            });
        } else if (quiet_s >= 3) {
            detail.text = try std.fmt.allocPrint(arena, "{s} · streaming ↓ {Bi:.1} · last token {s} ago", .{
                elapsed, transcript.stream_bytes, try secondsAlloc(arena, @intCast(quiet_s)),
            });
        } else {
            detail.text = try std.fmt.allocPrint(arena, "{s} · streaming ↑ {Bi:.1}", .{
                elapsed, transcript.stream_bytes,
            });
        }
    }
    if (inflight) |cur| {
        const said = try marlinToolStatus(arena, cur.rb.*, transcript.sessions);
        const preview = if (said) |status| Preview{ .name = status, .arg = "" } else try callPreview(arena, cur.rb.*, null, transcript.cwd);
        const arg_full = preview.arg;
        const arg = arg_full[0..utf8Floor(arg_full, @min(arg_full.len, 60))];
        const call_s: i64 = if (transcript.call_started_ms > 0)
            @max(0, @divTrunc(nowWallMs(transcript.io) - transcript.call_started_ms, 1000))
        else
            0;
        const sep: []const u8 = if (arg.len > 0) " " else "";
        const queued = if (cur.queued > 0)
            try std.fmt.allocPrint(arena, " (+{d} queued)", .{cur.queued})
        else
            "";
        const tool_name = preview.name;
        const tool_prefix = try std.fmt.allocPrint(arena, "{s} · {s}{s}", .{
            elapsed, tool_name, sep,
        });
        detail = .{
            .text = try std.fmt.allocPrint(arena, "{s}{s} · {d}s{s}", .{ tool_prefix, arg, call_s, queued }),
            .shell_command = if (std.mem.eql(u8, tool_name, "Bash") and arg.len > 0) arg else null,
            .shell_offset = tool_prefix.len,
        };
    }
    return detail;
}

fn activityHasParent(items: []const proto.GuestActivity, parent_id: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item.id, parent_id)) return true;
    return false;
}

fn activityIsLastChild(items: []const proto.GuestActivity, index: usize, parent_id: []const u8) bool {
    for (items[index + 1 ..]) |item| {
        const effective_parent = if (activityHasParent(items, item.parent_id)) item.parent_id else "";
        if (std.mem.eql(u8, effective_parent, parent_id)) return false;
    }
    return true;
}

fn appendGuestActivityChildren(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    items: []const proto.GuestActivity,
    blocks: []const RenderBlock,
    sessions: []const SessionRef,
    parent_id: []const u8,
    depth: usize,
    now_ms: i64,
    fallback_timestamp: ?i64,
) !void {
    for (items, 0..) |item, item_index| {
        const effective_parent = if (activityHasParent(items, item.parent_id)) item.parent_id else "";
        if (!std.mem.eql(u8, effective_parent, parent_id)) continue;
        const indent = try arena.alloc(u8, depth * 3);
        @memset(indent, ' ');
        const icon: []const u8 = if (depth == 0)
            (if (item.kind == .agent) "◇" else "•")
        else if (activityIsLastChild(items, item_index, effective_parent))
            "└─"
        else
            "├─";
        const elapsed_s: i64 = if (item.started_at_ms > 0) @max(0, @divTrunc(now_ms - item.started_at_ms, 1000)) else 0;
        const said = try marlinActivityLabel(arena, item, blocks, sessions);
        const preview = if (said) |status|
            Preview{ .name = status, .arg = "" }
        else if (std.ascii.eqlIgnoreCase(item.name, "bash")) blk: {
            if (activityCall(item, blocks)) |rb| {
                if (std.ascii.eqlIgnoreCase(rb.label, "bash")) break :blk try callPreview(arena, rb, null, "");
            }
            break :blk try shellPreview(arena, item.detail, "");
        } else Preview{ .name = item.name, .arg = item.detail };
        const item_detail = preview.arg;
        const activity_head = try std.fmt.allocPrint(arena, "{s}{s} {s}", .{ indent, icon, preview.name });
        const detail = if (item_detail.len > 0) try std.fmt.allocPrint(arena, " · {s}", .{item_detail}) else "";
        const activity_text = try std.fmt.allocPrint(arena, "{s}{s}", .{ activity_head, detail });
        try lines.append(arena, .{
            .timestamp_ms = if (item.started_at_ms > 0) item.started_at_ms else fallback_timestamp,
            .text = "  ",
            .style = Palette.working,
            .text2 = activity_text,
            .style2 = if (item.kind == .agent) Palette.status_model else Palette.collapse_hint,
            .text3 = if (item.model.len > 0)
                try std.fmt.allocPrint(arena, " · {s} · {s}", .{ try effort.formatModelLabel(arena, item.model), try secondsAlloc(arena, elapsed_s) })
            else
                try std.fmt.allocPrint(arena, " · {s}", .{try secondsAlloc(arena, elapsed_s)}),
            .style3 = Palette.collapse_hint,
            .syntax = if (std.ascii.eqlIgnoreCase(preview.name, "bash") and item_detail.len > 0)
                try shellCommandSpans(arena, item_detail, 2 + activity_head.len + " · ".len)
            else
                &.{},
        });
        try appendGuestActivityChildren(arena, lines, items, blocks, sessions, item.id, depth + 1, now_ms, fallback_timestamp);
    }
}

fn stampOutputLines(lines: []Line, timestamp_ms: ?i64) void {
    const timestamp = timestamp_ms orelse return;
    var started = false;
    for (lines) |*line| {
        if (line.timestamp_ms != null) {
            started = false;
            continue;
        }
        if (!started) {
            if (std.mem.trim(u8, line.text, " ").len == 0 and line.text2.len == 0 and line.text3.len == 0) continue;
            started = true;
        }
        line.timestamp_ms = timestamp;
    }
}

/// SECTION DISCIPLINE (the transcript's one spacing rule, pinned by the
/// "transcript spacing invariant" test): every section — prompt card,
/// assistant prose, reasoning line, Ran-N summary, expanded diff pair,
/// steer, note, compaction — requests exactly ONE leading blank through
/// blankLine (which dedupes and no-ops at the top). Dense tool rows stack
/// flush within a group, but the group start breathes like any section.
/// Renderers emit content only; nothing ever appends trailing air.
pub fn layoutBlockRange(
    alloc: std.mem.Allocator,
    transcript: *const Transcript,
    lines: *std.ArrayList(Line),
    start: usize,
    end: usize,
    w: usize,
    last_tool_label: *[]const u8,
    allow_fold: bool,
) !void {
    return layoutIndexedRange(alloc, transcript, lines, start, end, w, last_tool_label, allow_fold, &.{});
}

fn layoutIndexedRange(
    alloc: std.mem.Allocator,
    transcript: *const Transcript,
    lines: *std.ArrayList(Line),
    start: usize,
    end: usize,
    w: usize,
    last_tool_label: *[]const u8,
    allow_fold: bool,
    block_ends: []usize,
) !void {
    // A corrupt or unexpectedly pathological transcript must degrade to a
    // visible truncation, never an unbounded allocation loop in the TUI.
    const max_layout_steps = (end - start) *| 2 +| 1_024;
    var pending_ran: usize = 0;
    var pending_timestamp: ?i64 = null;
    // Dense tool rows stack flush within a group; the group START gets one
    // blank like any other section. Tracks whether the last emitted row was
    // dense machinery (tool call/result/approval) or prose.
    var last_dense = false;
    var block_idx: usize = start;
    var layout_steps: usize = 0;
    while (block_idx < end) : (block_idx += 1) {
        if (layout_steps >= max_layout_steps or lines.items.len >= max_layout_lines) {
            try lines.append(alloc, .{
                .timestamp_ms = transcript.blocks[block_idx].timestamp_ms,
                .text = "  [transcript rendering truncated at safety limit]",
                .style = Palette.tool_err,
            });
            break;
        }
        layout_steps += 1;
        const rb = transcript.blocks[block_idx];
        const block_start = lines.items.len;
        const first_block = block_idx;
        defer if (block_ends.len != 0) {
            @memset(block_ends[first_block - start .. @min(block_idx + 1, end) - start], lines.items.len);
        };
        defer stampOutputLines(lines.items[block_start..], rb.timestamp_ms);
        if (!transcript.show_tool_transcript and !transcript.guest and rb.kind == .tool_call) {
            const blocks_all = transcript.blocks;
            // Fold completed batches into one summary, merging consecutive
            // batches of this turn. Failed pairs (and author-diffs) stay
            // visible INDIVIDUALLY — one failing sibling must not dump the
            // whole group into the transcript.
            var expand: std.ArrayList(ExpandPair) = .empty;
            var folded: usize = 0;
            var scan_idx = block_idx;
            var scan_end = block_idx;
            while (scan_idx < end and
                blocks_all[scan_idx].kind == .tool_call and
                blocks_all[scan_idx].turn_id == rb.turn_id)
            {
                const batch = try scanToolBatch(alloc, blocks_all, scan_idx, &expand);
                if (!batch.complete) break;
                folded += batch.ok_count;
                scan_end = batch.next;
                scan_idx = batch.next;
                if (expand.items.len > 0) break; // surface retained rows promptly
            }

            // A trailing call/batch with no results yet is still executing:
            // fold it into the summary line instead of flashing detail lines
            // that vanish when a fast command completes. Approval-parked
            // calls keep their detail line — the user must see what they
            // are deciding on.
            var running_count: usize = 0;
            var running_call_idx: usize = 0;
            if (allow_fold and transcript.state == .running and expand.items.len == 0 and
                scan_idx < blocks_all.len and
                blocks_all[scan_idx].kind == .tool_call and
                blocks_all[scan_idx].turn_id == rb.turn_id)
            {
                if (pendingToolBatch(blocks_all, scan_idx)) |batch| {
                    running_count = batch.count;
                    scan_end = blocks_all.len;
                } else {
                    var j = scan_idx + 1;
                    while (j < blocks_all.len and blocks_all[j].kind == .approval) : (j += 1) {}
                    if (j == blocks_all.len) {
                        running_count = 1;
                        running_call_idx = scan_idx;
                        scan_end = blocks_all.len;
                    }
                }
            }

            if (expand.items.len == 0 and running_count == 0 and folded > 0) {
                pending_ran += folded;
                pending_timestamp = blocks_all[scan_end - 1].timestamp_ms;
                if (scan_end > block_idx) {
                    block_idx = scan_end - 1;
                    continue;
                }
            }
            const total_ran = pending_ran + folded;
            if (total_ran > 0 or expand.items.len > 0 or running_count > 0) {
                pending_ran = 0;
                const summary = if (total_ran > 0)
                    try std.fmt.allocPrint(alloc, "Ran {d} {s}", .{
                        total_ran,
                        if (total_ran == 1) "command" else "commands",
                    })
                else if (running_count > 1)
                    try std.fmt.allocPrint(alloc, "Running {d} commands", .{running_count})
                else if (running_count == 1)
                    "Running"
                else
                    try std.fmt.allocPrint(alloc, "{d} {s} failed", .{
                        expand.items.len,
                        if (expand.items.len == 1) "command" else "commands",
                    });
                var hint: []const u8 = " · ctrl+t to view transcript";
                if (running_count == 1) {
                    const call = blocks_all[running_call_idx];
                    if (try marlinToolStatus(alloc, call, transcript.sessions)) |said| {
                        hint = try std.fmt.allocPrint(alloc, " · {s}", .{said});
                    } else {
                        const preview = try callPreview(alloc, call, null, transcript.cwd);
                        const hi = preview.arg;
                        const capped = hi[0..utf8Floor(hi, @min(hi.len, 60))];
                        hint = try std.fmt.allocPrint(alloc, " · {s} {s}{s}", .{
                            preview.name,
                            capped,
                            if (capped.len < hi.len) "…" else "",
                        });
                    }
                } else if (total_ran > 0 and running_count > 1) {
                    hint = try std.fmt.allocPrint(alloc, " · running {d} more", .{running_count});
                }
                if (total_ran > 0 or running_count > 0) {
                    try blankLine(alloc, lines);
                    try lines.append(alloc, .{
                        .timestamp_ms = if (scan_end > block_idx) blocks_all[scan_end - 1].timestamp_ms else pending_timestamp orelse rb.timestamp_ms,
                        .text = "  • ",
                        .style = Palette.note,
                        .text2 = summary,
                        .style2 = Palette.assistant,
                        .text3 = hint,
                        .style3 = Palette.collapse_hint,
                    });
                }
                for (expand.items) |pair| {
                    // Authored diffs, failures, and network receipts are
                    // sections the user reads, not machinery: give them air
                    // instead of hugging the summary line above.
                    try blankLine(alloc, lines);
                    const result = blocks_all[pair.result];
                    if (isAskUserTool(blocks_all[pair.call].label)) {
                        try appendQuestionRecord(alloc, lines, blocks_all[pair.call], result, w);
                    } else if (pair.show_result) {
                        const note = if (result.status == .ok) try diffSummaryNote(alloc, result.text) else null;
                        try appendCallLine(alloc, lines, blocks_all[pair.call], transcript.cwd, transcript.sessions, w, note, result);
                        try appendToolResultLines(alloc, lines, result, blocks_all[pair.call].label);
                        try appendImageRows(alloc, lines, result, transcript, w);
                    } else {
                        try appendNetworkSuccessLine(alloc, lines, blocks_all[pair.call], result, transcript.cwd, w);
                    }
                }
                // Whatever follows brings its own leading blank; nothing
                // in the transcript appends trailing air.
                last_dense = false;
                if (scan_end > block_idx) {
                    block_idx = scan_end - 1;
                    continue;
                }
            }
        }
        switch (rb.kind) {
            .user_msg => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                try blankLine(alloc, lines);
                if (rb.from_agent) {
                    // A turn another session started is its business, not
                    // the user's: one row, the turn whole under ctrl+t.
                    if (!transcript.show_tool_transcript) if (agentTurnEnd(transcript.blocks, block_idx, end)) |turn_end| {
                        try appendAgentTurn(alloc, lines, transcript, block_idx, turn_end, w);
                        block_idx = turn_end - 1;
                        continue;
                    };
                    try appendAgentMessage(alloc, lines, rb, transcript.show_tool_transcript, w);
                    continue;
                }
                try wrapPromptCard(alloc, lines, rb.text, w);
                if (rb.label.len > 0)
                    try wrapPrefixed(alloc, lines, "  ", rb.label, Palette.status_model, w);
                try appendImageRows(alloc, lines, rb, transcript, w);
            },
            .assistant_msg => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                try blankLine(alloc, lines);
                try wrapMarkdown(alloc, transcript.cwd, lines, rb.text, w);
            },
            .reasoning => {
                // Guest summaries get a compact preview; native raw thinking
                // stays folded because it can contain drafted replies.
                if (transcript.guest and rb.commentary) {
                    // Deliberate progress updates: full text, assistant styling.
                    // Still superseded by a later message saying the same.
                    if (transcript.show_tool_transcript or !commentarySuperseded(transcript.blocks, block_idx)) {
                        try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                        try blankLine(alloc, lines);
                        try wrapMarkdown(alloc, transcript.cwd, lines, rb.text, w);
                    }
                } else if (transcript.guest and !transcript.show_tool_transcript) {
                    try blankLine(alloc, lines);
                    try wrapReasoningPreview(alloc, lines, rb.text, w, false);
                } else if (transcript.show_tool_transcript or
                    (rb.commentary and !commentarySuperseded(transcript.blocks, block_idx)))
                {
                    try blankLine(alloc, lines);
                    const text = if (transcript.show_tool_transcript) rb.text else try clipText(alloc, rb.text, 280);
                    try wrapReasoningCard(alloc, lines, text, w);
                }
            },
            .tool_call => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                last_tool_label.* = rb.label;
                const result = pairedToolResult(transcript.blocks, block_idx);
                if (isAskUserTool(rb.label)) {
                    // While parked, the picker card below shows it live.
                    const parked = result == null and transcript.question != null and
                        rb.turn_id == transcript.blocks[transcript.blocks.len - 1].turn_id;
                    if (!parked)
                        try appendQuestionRecord(alloc, lines, rb, result, w);
                    continue;
                }
                if (!last_dense) try blankLine(alloc, lines);
                if (!transcript.show_tool_transcript) {
                    if (try marlinToolRun(alloc, transcript.blocks, block_idx, end, transcript.sessions)) |run| {
                        try appendMarlinToolLine(alloc, lines, rb, run.line, w);
                        block_idx = run.last;
                        continue;
                    }
                    if (try repeatedToolRun(alloc, transcript.blocks, block_idx, end, transcript.cwd)) |run| {
                        for (0..run.period) |pos| {
                            const call_rb = transcript.blocks[run.calls[pos]];
                            const call_res = pairedToolResult(transcript.blocks, run.calls[pos]);
                            const count_note = try std.fmt.allocPrint(alloc, "×{d}", .{run.counts[pos]});
                            try appendCallLine(alloc, lines, call_rb, transcript.cwd, transcript.sessions, w, count_note, call_res);
                        }
                        block_idx = run.last;
                        continue;
                    }
                }
                if (transcript.show_tool_transcript and std.ascii.eqlIgnoreCase(rb.label, "bash")) {
                    if (rawShellCommand(alloc, rb.text)) |raw| {
                        try appendShellScript(alloc, lines, raw, w);
                        continue;
                    }
                }
                const note = if (result != null and result.?.status == .ok and isFileEditTool(rb.label))
                    try diffSummaryNote(alloc, result.?.text)
                else
                    null;
                try appendCallLine(alloc, lines, rb, transcript.cwd, transcript.sessions, w, note, result);
            },
            .tool_result => {
                const tool_label = if (pairedToolCallIndex(transcript.blocks, block_idx)) |call_idx|
                    transcript.blocks[call_idx].label
                else
                    last_tool_label.*;
                // The question record above already shows the answer.
                if (isAskUserTool(tool_label)) continue;
                // Guest trail: the call line is the progress signal; a
                // successful result body is machinery unless it is an
                // authored diff. Failures always show.
                if (transcript.guest and !transcript.show_tool_transcript and rb.status == .ok and
                    !hasFreshImage(transcript.blocks, rb) and !(isFileEditTool(tool_label) and isDiffOutput(rb.text))) continue;
                try appendToolResultLines(alloc, lines, rb, tool_label);
                try appendImageRows(alloc, lines, rb, transcript, w);
            },
            .approval => {
                const txt = try std.fmt.allocPrint(alloc, "    [approval: {s}]", .{rb.text});
                try wrapInto(alloc, lines, txt, .{ .text = txt, .style = Palette.note });
            },
            .steer => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                try blankLine(alloc, lines);
                if (rb.from_agent) {
                    try appendAgentMessage(alloc, lines, rb, transcript.show_tool_transcript, w);
                    continue;
                }
                try wrapInputCard(alloc, lines, rb.text, w, true, "");
                if (rb.label.len > 0)
                    try wrapPrefixed(alloc, lines, "  ", rb.label, Palette.status_model, w);
                try appendImageRows(alloc, lines, rb, transcript, w);
            },
            .plan => {
                if (visibleCompletedPlan(transcript.blocks, block_idx)) {
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try appendArchivedPlanTable(alloc, lines, rb.plan_items, w);
                }
            },
            .system_note => {
                if (std.mem.eql(u8, rb.label, "Recap") or std.mem.eql(u8, rb.label, "Last exchange")) {
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try blankLine(alloc, lines);
                    try wrapPrefixed(alloc, lines, "  ", rb.label, Palette.note, w);
                    const recap_width = markdown.markdownMeasure(w);
                    var recap_lines = std.mem.splitScalar(u8, rb.text, '\n');
                    while (recap_lines.next()) |recap_line| {
                        try markdown.appendMarkdownLine(alloc, transcript.cwd, lines, recap_line, "  ", "  ", Palette.note, recap_width, 2);
                    }
                } else if (std.mem.eql(u8, rb.label, "mcp")) {
                    // Login notes carry a sign-in URL: never clip it.
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try blankLine(alloc, lines);
                    try wrapPrefixed(alloc, lines, "  ⚿ ", rb.text, if (rb.status == .ok) Palette.note else Palette.tool_err, w);
                } else if (std.mem.eql(u8, rb.label, "profile")) {
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try blankLine(alloc, lines);
                    if (std.mem.startsWith(u8, rb.text, "# ")) {
                        try wrapMarkdown(alloc, transcript.cwd, lines, rb.text, w);
                    } else {
                        const note = try std.fmt.allocPrint(alloc, "[{s}]", .{rb.text});
                        try wrapPrefixed(alloc, lines, "  ", note, Palette.note, w);
                    }
                } else if (std.mem.eql(u8, rb.label, "diagnostics")) {
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try blankLine(alloc, lines);
                    try wrapPrefixed(alloc, lines, "  ", "diagnostics", Palette.note, w);
                    try wrapMarkdown(alloc, transcript.cwd, lines, rb.text, w);
                } else if (block.isHandoverNote(rb.text)) {
                    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                    try blankLine(alloc, lines);
                    try wrapPrefixed(alloc, lines, "  ", "handover to guest", Palette.note, w);
                    try wrapMarkdown(alloc, transcript.cwd, lines, block.handoverBody(rb.text), w);
                } else {
                    try blankLine(alloc, lines);
                    const txt = try std.fmt.allocPrint(alloc, "[{s}]", .{try clipText(alloc, rb.text, 480)});
                    try wrapPrefixed(alloc, lines, "  ", txt, Palette.note, w);
                }
            },
            .compaction => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                try blankLine(alloc, lines);
                try wrapPrefixed(alloc, lines, "  ≋ ", "context compacted", Palette.note, w);
            },
            .shell_transcript => {
                try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
                try appendShellTranscript(alloc, lines, rb.text, rb.styled, rb.shell_ran, rb.label, w);
            },
        }
    }
    try flushRanSummary(alloc, lines, &pending_ran, pending_timestamp);
}

/// Lines of a finished shell shown in a session transcript; the rest stays
/// in the block (search, copy, model context).
pub const shell_transcript_display_lines: usize = 2000;

pub fn shellExitLabel(gpa: std.mem.Allocator, st: block.ShellTranscript) ![]u8 {
    if (st.lost) {
        if (st.command) |command| return std.fmt.allocPrint(gpa, "ended when Marlin stopped · {s} was running", .{command});
        return gpa.dupe(u8, "ended when Marlin stopped");
    }
    if (st.signal) |s| return std.fmt.allocPrint(gpa, "ended by signal {d}", .{s});
    if (st.exit_code) |code| return std.fmt.allocPrint(gpa, "exited {d}", .{code});
    return gpa.dupe(u8, "exited");
}

/// A finished shell: a header, then its output verbatim, one row per line.
fn appendShellTranscript(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), text: []const u8, styled: []const u8, ran: []const u8, status: []const u8, w: usize) !void {
    try blankLine(alloc, lines);
    try lines.append(alloc, .{
        .text = "  $ ",
        .style = Palette.shell_command,
        .text2 = if (ran.len > 0) ran else "shell",
        .style2 = Palette.shell_command,
        .text3 = try std.fmt.allocPrint(alloc, " · {s}", .{status}),
        .style3 = Palette.collapse_hint,
    });
    const gutter: usize = if (ran.len > 0 and w > 2) 2 else 0;
    const prefix: []const u8 = if (gutter > 0) "  " else "";
    const content_w = @max(w -| gutter, 1);
    if (styled.len > 0) {
        const rows = try shell_styled.rows(alloc, styled);
        const skip = rows.len -| shell_transcript_display_lines;
        if (skip > 0) try lines.append(alloc, .{
            .text = try std.fmt.allocPrint(alloc, "  … {d} earlier lines", .{skip}),
            .style = Palette.collapse_hint,
        });
        // Long rows wrap, as they did in the live shell. Everything is
        // faint: the shell has ended, its output is history.
        for (rows[skip..]) |row| {
            var start: usize = 0;
            while (true) {
                const end = hardCellBreak(row.text, start, content_w);
                const chunk = row.text[start..end];
                const line_text = if (gutter > 0 and chunk.len > 0)
                    try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, chunk })
                else
                    chunk;
                const pad: usize = if (gutter > 0 and chunk.len > 0) gutter else 0;
                var spans: std.ArrayList(SyntaxSpan) = .empty;
                for (row.syntax) |span| {
                    if (span.end <= start or span.start >= end) continue;
                    var style = span.style;
                    style.dim = true;
                    try spans.append(alloc, .{ .start = pad + @max(span.start, start) - start, .end = pad + @min(span.end, end) - start, .style = style });
                }
                try lines.append(alloc, .{
                    .text = line_text,
                    .style = ended_shell_style,
                    .syntax = spans.items,
                    .links = try linksForChunk(alloc, row.links, start, end, pad),
                    .copy = .{ .join = if (start == 0) .newline else .direct, .content_col = if (pad > 0) @intCast(pad) else null },
                });
                if (end <= start or end >= row.text.len) break;
                start = end;
            }
        }
        return;
    }
    const body = std.mem.trimEnd(u8, text, "\n");
    var total: usize = 0;
    var count = std.mem.splitScalar(u8, body, '\n');
    while (count.next()) |_| total += 1;
    const skip = total -| shell_transcript_display_lines;
    if (skip > 0) try lines.append(alloc, .{
        .text = try std.fmt.allocPrint(alloc, "  … {d} earlier lines", .{skip}),
        .style = Palette.collapse_hint,
    });
    var it = std.mem.splitScalar(u8, body, '\n');
    var index: usize = 0;
    while (it.next()) |row| : (index += 1) {
        if (index < skip) continue;
        const clipped = row[0..hardCellBreak(row, 0, content_w)];
        const line_text = if (gutter > 0 and clipped.len > 0)
            try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, clipped })
        else
            clipped;
        const pad: ?u16 = if (gutter > 0 and clipped.len > 0) @intCast(gutter) else null;
        try lines.append(alloc, .{ .text = line_text, .style = ended_shell_style, .copy = .{ .join = .newline, .content_col = pad } });
    }
}

const ended_shell_style: vaxis.Style = .{ .dim = true };

fn handoverInProgress(blocks: []const RenderBlock) bool {
    var awaiting_summary = false;
    for (blocks) |rb| {
        if (rb.kind != .system_note) continue;
        if (block.isHandoverAnnounce(rb.text)) awaiting_summary = true;
        if (block.isHandoverNote(rb.text)) awaiting_summary = false;
    }
    return awaiting_summary;
}

/// Blocks of COMPLETED turns are immutable layout input: collapse runs never
/// cross turn boundaries and folding only affects the active tail. Everything
/// before the final turn-id group (which also covers optimistic echoes) is
/// safe to bake into the layout cache.
pub fn stableBlockCount(transcript: *const Transcript) usize {
    const items = transcript.blocks;
    if (items.len == 0) return 0;
    if (transcript.state != .running and transcript.state != .awaiting_approval) {
        var has_pending = false;
        for (items) |item| has_pending = has_pending or item.pending_echo;
        if (!has_pending) return items.len;
    }
    var i = items.len;
    while (i > 0 and items[i - 1].pending_echo) i -= 1;
    if (i == 0) return 0;
    const last_turn = items[i - 1].turn_id;
    while (i > 0 and (items[i - 1].pending_echo or items[i - 1].turn_id == last_turn)) i -= 1;
    for (items[0..i], 0..) |item, index| {
        if (item.pending_echo) return index;
    }
    return i;
}

fn rangeSeamNeedsBlank(stable_lines: []const Line, tail_lines: []const Line) bool {
    if (stable_lines.len == 0 or tail_lines.len == 0) return false;
    const last = stable_lines[stable_lines.len - 1];
    const first = tail_lines[0];
    const last_blank = last.text.len == 0 and last.text2.len == 0 and
        last.text3.len == 0 and last.fill_style == null;
    const first_blank = first.text.len == 0 and first.text2.len == 0 and
        first.text3.len == 0 and first.fill_style == null;
    return !last_blank and !first_blank;
}

/// A message from another agent: one quiet line naming the sender and how
/// it starts; the transcript view (ctrl+t) shows it whole.
fn appendAgentMessage(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), rb: RenderBlock, expanded: bool, w: usize) !void {
    if (expanded) {
        const head = try std.fmt.allocPrint(alloc, "  " ++ message_in_glyph ++ " from {s}", .{rb.label});
        const start = lines.items.len;
        try wrapPrefixed(alloc, lines, "", head, Palette.note, w);
        lines.items[start].syntax = try arrowSpan(alloc, Palette.message_in);
        try wrapPrefixed(alloc, lines, "    ", rb.text, Palette.collapse_hint, w);
        return;
    }
    try appendAgentLine(alloc, lines, rb, " · ctrl+t", w);
}

/// The row a message from another agent folds to: sender, how it starts
/// (flattened and cut to fit), then `hint`. A "→" in the hint takes the
/// sent-message colour.
fn appendAgentLine(alloc: std.mem.Allocator, lines: *std.ArrayList(Line), rb: RenderBlock, hint: []const u8, w: usize) !void {
    const first = std.mem.trim(u8, rb.text[0 .. std.mem.indexOfScalar(u8, rb.text, '\n') orelse rb.text.len], " \t\r");
    const head = try std.fmt.allocPrint(alloc, "  " ++ message_in_glyph ++ " {s} · ", .{rb.label});
    // clipText appends " …" past `room`.
    const room = w -| (displayWidth(head) + displayWidth(hint) + 3);
    const clipped = try clipText(alloc, first, room);
    var spans: std.ArrayList(SyntaxSpan) = .empty;
    try spans.appendSlice(alloc, try arrowSpan(alloc, Palette.message_in));
    if (std.mem.indexOf(u8, hint, message_out_glyph)) |at| {
        const start = head.len + clipped.len + at;
        try spans.append(alloc, .{ .start = start, .end = start + message_out_glyph.len, .style = Palette.message_out });
    }
    try lines.append(alloc, .{
        .timestamp_ms = rb.timestamp_ms,
        .text = head,
        .style = Palette.note,
        .text2 = clipped,
        .style2 = Palette.collapse_hint,
        .text3 = hint,
        .style3 = Palette.collapse_hint,
        .syntax = spans.items,
    });
}

/// Where the turn that the agent message at `start` began ends (exclusive,
/// within `end`), when it folds: null when the user spoke in it, since
/// their own words never hide behind a fold.
fn agentTurnEnd(blocks: []const RenderBlock, start: usize, end: usize) ?usize {
    const turn_id = blocks[start].turn_id;
    if (turn_id == 0) return null;
    var i = start + 1;
    while (i < end and blocks[i].turn_id == turn_id) : (i += 1) {
        const b = blocks[i];
        if ((b.kind == .user_msg or b.kind == .steer) and !b.from_agent) return null;
    }
    return i;
}

/// A turn another session started, as one row: who asked and how it
/// starts, whom this session messaged back, and whether it still works.
fn appendAgentTurn(
    alloc: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    transcript: *const Transcript,
    start: usize,
    end: usize,
    w: usize,
) !void {
    var names: std.ArrayList([]const u8) = .empty;
    for (transcript.blocks[start + 1 .. end]) |b| {
        if (b.kind != .tool_call or marlinTool(b.label) != .message) continue;
        const line = (try marlinToolLine(alloc, b.label, b.text, transcript.sessions, true)) orelse continue;
        if (line.name.len == 0) continue;
        const seen = for (names.items) |n| {
            if (std.mem.eql(u8, n, line.name)) break true;
        } else false;
        if (!seen) try names.append(alloc, line.name);
    }
    const live = end == transcript.blocks.len and
        (transcript.state == .running or transcript.state == .awaiting_approval);
    var hint: std.ArrayList(u8) = .empty;
    if (names.items.len > 0) {
        try hint.appendSlice(alloc, " · " ++ message_out_glyph ++ " ");
        try hint.appendSlice(alloc, try std.mem.join(alloc, ", ", names.items));
    }
    if (live) try hint.appendSlice(alloc, " · working");
    try hint.appendSlice(alloc, " · ctrl+t");
    try appendAgentLine(alloc, lines, transcript.blocks[start], hint.items, w);
}

/// Range occupied by the active turn's prompt card in the most recent
/// layoutLines result. The active turn starts with its user_msg; prompt-card
/// rows are the contiguous filled rows at the head of the mutable tail.
pub fn activePromptLineRange(transcript: *const Transcript) ?LineRange {
    if (transcript.state != .running and transcript.state != .awaiting_approval) return null;
    const stable = stableBlockCount(transcript);
    if (stable >= transcript.blocks.len or transcript.blocks[stable].kind != .user_msg) return null;
    // Another agent's message is not the user's prompt to keep in view.
    if (transcript.blocks[stable].from_agent) return null;

    const tail_lines = transcript.tail_layout_cache.lines.items;
    var len: usize = 0;
    while (len < tail_lines.len and tail_lines[len].fill_style != null) : (len += 1) {}
    if (len == 0) return null;
    return .{
        .start = transcript.layout_cache.lines.items.len +
            @intFromBool(rangeSeamNeedsBlank(transcript.layout_cache.lines.items, tail_lines)),
        .rows = tail_lines[0..len],
    };
}

const resolved_blank_line: [1]Line = .{.{ .text = "", .style = .{}, .links_resolved = true }};
const plain_blank_line: [1]Line = .{.{ .text = "", .style = .{} }};

/// Segmented view over the baked transcript cache, active turn tail cache,
/// ephemeral live rows, and optional shell extra lines. Keeps per-frame
/// assembly O(ephemeral) instead of copying every cached line into the frame
/// arena on every draw.
pub const LineView = struct {
    segments: [6][]const Line = @splat(&.{}),
    count: usize = 0,
    total_len: usize = 0,

    cards: []const QueueCard = &.{},
    queued: []const QueuedEntry = &.{},

    /// Inline inserts reference frame memory only. Neither cached lines nor
    /// durable blocks hold pointers into the replaceable daemon queue.
    pub const QueueCard = struct {
        start: usize,
        header: usize,
        body_rows: usize,
        rows: []const Line,
        count: usize,
    };

    fn insertQueued(self: *LineView, arena: std.mem.Allocator, t: *const Transcript, w: usize, tail_start: usize, stream_start: usize) !void {
        const entries = try arena.dupe(QueuedEntry, t.queued);
        std.sort.insertion(QueuedEntry, entries, {}, QueuedEntry.Anchor.before);
        const tail = t.tail_layout_cache;
        var cards_list: std.ArrayList(QueueCard) = .empty;
        var added: usize = 0;
        var block_index = tail.start;
        // A queue snapshot may arrive before the first prompt on attach.
        if (block_index < tail.end and t.blocks[block_index].kind == .user_msg) block_index += 1;
        var i: usize = 0;
        while (i < entries.len) {
            const anchor = entries[i].anchor;
            var end = i + 1;
            while (end < entries.len and std.meta.eql(entries[end].anchor, anchor)) end += 1;
            // Keep the card after what was visible at submit time, even
            // while the same answer continues streaming below it.
            while (block_index < tail.end and t.blocks[block_index].seq <= anchor.seq) block_index += 1;
            var pos = tail_start + tail.lines.items.len;
            if (block_index < tail.end) {
                const offset = block_index - tail.start;
                const prev = if (offset > 0) tail.block_ends[offset - 1] else 0;
                pos = tail_start + @min(prev, tail.lines.items.len);
                const next = t.blocks[block_index];
                if (anchor.stream_rows > 0 and (next.kind == .assistant_msg or next.kind == .reasoning))
                    pos = @min(tail_start + @min(tail.block_ends[offset], tail.lines.items.len), pos + 1 + anchor.stream_rows);
            } else if (anchor.stream_rows > 0) {
                pos = stream_start + @min(anchor.stream_rows, t.stream_layout_cache.shown_rows);
            }
            var card = try layoutQueuedLines(arena, entries[i..end], w, max_layout_lines);
            const body_rows = card.items.len - 2; // header and bottom padding
            const before = pos > 0 and !isPlainBlank(self.at(pos - 1));
            const after = pos < self.len() and !isPlainBlank(self.at(pos));
            if (before) try card.insert(arena, 0, plain_blank_line[0]);
            if (after) try card.append(arena, plain_blank_line[0]);
            try resolveLineLinks(arena, card.items);
            try cards_list.append(arena, .{
                .start = pos + added,
                .header = pos + added + @as(usize, @intFromBool(before)),
                .body_rows = body_rows,
                .rows = card.items,
                .count = end - i,
            });
            added += card.items.len;
            i = end;
        }
        self.queued = entries;
        self.cards = cards_list.items;
        self.total_len += added;
    }

    pub const empty: LineView = .{};

    pub fn push(self: *LineView, slice: []const Line) void {
        if (slice.len == 0) return;
        self.segments[self.count] = slice;
        self.count += 1;
        self.total_len += slice.len;
    }

    pub fn len(self: LineView) usize {
        return self.total_len;
    }

    pub fn at(self: LineView, index: usize) Line {
        var remaining = index;
        for (self.cards) |card| {
            if (index < card.start) break;
            if (index - card.start < card.rows.len) return card.rows[index - card.start];
            remaining -= card.rows.len;
        }
        for (self.segments[0..self.count]) |seg| {
            if (remaining < seg.len) return seg[remaining];
            remaining -= seg.len;
        }
        unreachable;
    }

    pub fn last(self: LineView) ?Line {
        return if (self.total_len == 0) null else self.at(self.total_len - 1);
    }

    pub fn copyRange(self: LineView, arena: std.mem.Allocator, start: usize, end: usize) ![]Line {
        const clamped_end = @min(end, self.total_len);
        if (start >= clamped_end) return &.{};
        const out = try arena.alloc(Line, clamped_end - start);
        if (self.cards.len != 0) {
            for (out, start..) |*row, index| row.* = self.at(index);
            return out;
        }
        var out_idx: usize = 0;
        var pos: usize = 0;
        for (self.segments[0..self.count]) |seg| {
            const seg_end = pos + seg.len;
            if (seg_end > start and pos < clamped_end) {
                const lo = start -| pos;
                const hi = @min(seg.len, clamped_end - pos);
                const chunk = seg[lo..hi];
                @memcpy(out[out_idx .. out_idx + chunk.len], chunk);
                out_idx += chunk.len;
            }
            pos = seg_end;
            if (pos >= clamped_end) break;
        }
        return out;
    }

    pub fn toArrayList(self: LineView, arena: std.mem.Allocator) !std.ArrayList(Line) {
        return .fromOwnedSlice(try self.copyRange(arena, 0, self.total_len));
    }
};

pub fn isPlainBlank(line: Line) bool {
    return line.text.len == 0 and line.text2.len == 0 and line.text3.len == 0 and line.fill_style == null;
}

fn blankLineAfter(arena: std.mem.Allocator, prev_last: ?Line, lines: *std.ArrayList(Line)) !void {
    const prev = if (lines.items.len > 0) lines.items[lines.items.len - 1] else (prev_last orelse return);
    if (isPlainBlank(prev)) return;
    try lines.append(arena, .{ .text = "", .style = .{} });
}

pub fn layoutLines(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    transcript: *Transcript,
    width: u16,
) !std.ArrayList(Line) {
    const view = try layoutView(arena, gpa, transcript, width);
    return view.toArrayList(arena);
}

pub fn layoutView(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    transcript: *Transcript,
    width: u16,
) !LineView {
    var view: LineView = .empty;
    const w: usize = if (width == 0) 80 else width;

    // Completed turns bake once into the persistent cache; each frame then
    // costs O(ephemeral), not O(session). Any key change or epoch bump
    // (session switch, echo reconcile) rebuilds from scratch.
    // A replay can draw while idle before status makes the last turn live.
    // In that case the baked prefix must give those rows back to the tail.
    const stable = stableBlockCount(transcript);
    const cache = transcript.layout_cache;
    if (cache.width != w or cache.expanded != transcript.show_tool_transcript or
        cache.epoch != transcript.layout_epoch or cache.covered > stable)
    {
        cache.reset(gpa);
        cache.width = w;
        cache.expanded = transcript.show_tool_transcript;
        cache.epoch = transcript.layout_epoch;
    }
    if (stable > cache.covered) {
        const bake_alloc = try cache.allocator(gpa);
        const prev = cache.lines.items.len;
        var label = cache.label_state;
        try layoutBlockRange(bake_alloc, transcript, &cache.lines, cache.covered, stable, w, &label, false);
        cache.label_state = label;
        try resolveLineLinks(bake_alloc, cache.lines.items[prev..]);
        cache.covered = stable;
    }
    view.push(cache.lines.items);

    const tail_cache = transcript.tail_layout_cache;
    if (tail_cache.start != cache.covered or tail_cache.end != transcript.blocks.len or
        tail_cache.width != w or tail_cache.expanded != transcript.show_tool_transcript or
        tail_cache.epoch != transcript.layout_epoch or tail_cache.state != transcript.state)
    {
        tail_cache.reset(gpa);
        tail_cache.start = cache.covered;
        tail_cache.end = transcript.blocks.len;
        tail_cache.width = w;
        tail_cache.expanded = transcript.show_tool_transcript;
        tail_cache.epoch = transcript.layout_epoch;
        tail_cache.state = transcript.state;
        if (tail_cache.start < tail_cache.end) {
            const tail_alloc = try tail_cache.allocator(gpa);
            var label_state = cache.label_state;
            tail_cache.block_ends = try tail_alloc.alloc(usize, tail_cache.end - tail_cache.start);
            @memset(tail_cache.block_ends, max_layout_lines);
            try layoutIndexedRange(tail_alloc, transcript, &tail_cache.lines, tail_cache.start, tail_cache.end, w, &label_state, true, tail_cache.block_ends);
            try resolveLineLinks(tail_alloc, tail_cache.lines.items);
        }
    }
    // Seam between independently-built ranges: the tail is laid out into its
    // own empty list, so its first section's leading blank (a no-op at the
    // top of any range) must be restored here. Ranges split at turn
    // boundaries, so the seam is always a section start, never mid-group.
    if (rangeSeamNeedsBlank(cache.lines.items, tail_cache.lines.items))
        view.push(&resolved_blank_line);
    const tail_start = view.len();
    view.push(tail_cache.lines.items);

    const prefix_last = view.last();
    var ephemeral: std.ArrayList(Line) = .empty;
    const live_timestamp: ?i64 = if (transcript.phase_started_ms > 0) transcript.phase_started_ms else if (transcript.turn_started_ms > 0) transcript.turn_started_ms else if (transcript.blocks.len > 0) transcript.blocks[transcript.blocks.len - 1].timestamp_ms else null;
    var stream_start = view.len();
    transcript.stream_layout_cache.shown_rows = 0;
    // Live thinking follows the latest few wrapped lines. Expanded transcripts
    // expose the full stream, just as they do for completed reasoning.
    if (transcript.reasoning_delta.len > 0) {
        try blankLineAfter(arena, prefix_last, &ephemeral);
        const first = ephemeral.items.len;
        defer stampOutputLines(ephemeral.items[first..], live_timestamp);
        if (transcript.show_tool_transcript)
            try wrapReasoningCard(arena, &ephemeral, transcript.reasoning_delta, w)
        else
            try wrapReasoningPreview(arena, &ephemeral, transcript.reasoning_delta, w, true);
    }
    if (transcript.delta.len > 0) {
        const first = ephemeral.items.len;
        defer stampOutputLines(ephemeral.items[first..], live_timestamp);
        try blankLineAfter(arena, prefix_last, &ephemeral);
        try transcript.stream_layout_cache.updateIn(gpa, transcript.delta, w, transcript.cwd);
        stream_start += ephemeral.items.len;
        try transcript.stream_layout_cache.appendTo(arena, &ephemeral, transcript.stream_reveal_rows);
        transcript.stream_layout_cache.shown_rows = view.len() + ephemeral.items.len - stream_start;
    } else if (transcript.state == .running and transcript.show_working_ticker and
        (transcript.reasoning_delta.len == 0 or transcript.guest_activity.len > 0))
    {
        try blankLineAfter(arena, prefix_last, &ephemeral);
        if (transcript.guest_activity.len > 0) {
            try appendGuestActivityChildren(arena, &ephemeral, transcript.guest_activity, transcript.blocks, transcript.sessions, "", 0, nowWallMs(transcript.io), live_timestamp);
        }
        if (transcript.reasoning_delta.len == 0) {
            try blankLineAfter(arena, prefix_last, &ephemeral);
            const head = try std.fmt.allocPrint(arena, "{s} ", .{
                spinner_frames[transcript.spinner_frame % spinner_frames.len],
            });
            const now_ms = nowWallMs(transcript.io);
            const word = workingLabel(transcript, now_ms);
            const detail = try workingDetail(arena, transcript);
            var syntax: std.ArrayList(SyntaxSpan) = .empty;
            if (streamTraffic(transcript, now_ms)) |traffic| {
                const arrow = if (traffic == .up) "↑" else "↓";
                if (std.mem.indexOf(u8, detail.text, arrow)) |arrow_at| {
                    try syntax.append(arena, .{
                        .start = head.len + word.len + arrow_at,
                        .end = head.len + word.len + arrow_at + arrow.len,
                        .style = if (traffic == .up) Palette.stream_up else Palette.stream_down,
                    });
                }
            }
            try syntax.appendSlice(arena, try shimmerSpans(arena, word, head.len, transcript.spinner_frame, transcript.shimmer_shades));
            if (detail.shell_command) |command| {
                try syntax.appendSlice(arena, try shellCommandSpans(
                    arena,
                    command,
                    head.len + word.len + detail.shell_offset,
                ));
            }
            try ephemeral.append(arena, .{
                .timestamp_ms = live_timestamp,
                .text = head,
                .style = Palette.working,
                .text2 = word,
                .style2 = Palette.working,
                .text3 = detail.text,
                .style3 = Palette.collapse_hint,
                .syntax = syntax.items,
            });
        }
    }

    // Approval card.
    if (transcript.approval) |approval| {
        const first = ephemeral.items.len;
        defer stampOutputLines(ephemeral.items[first..], live_timestamp);
        try blankLineAfter(arena, prefix_last, &ephemeral);
        if (approval.reason.len > 0)
            try wrapPrefixed(arena, &ephemeral, "", approval.reason, Palette.approval_card, w);
        const arg = approval.arg;
        const card = try std.fmt.allocPrint(arena, "⚠ approve {s}{s}{s} ?  [y]es / [n]o", .{
            toolDisplayName(approval.tool),
            if (arg.len > 0) " " else "",
            arg,
        });
        try wrapPrefixed(arena, &ephemeral, "", card, Palette.approval_card, w);
    }

    // Question card: the agent asked the user to choose. Numbered options
    // answer on their digit; the composer answers in the user's own words.
    if (transcript.question) |question| {
        const first = ephemeral.items.len;
        defer stampOutputLines(ephemeral.items[first..], live_timestamp);
        try blankLineAfter(arena, prefix_last, &ephemeral);
        const head = try std.fmt.allocPrint(arena, "? {s}", .{question.question});
        try wrapPrefixed(arena, &ephemeral, "", head, Palette.approval_card, w);
        for (question.options[0..question.count], 1..) |option, n| {
            const row = try std.fmt.allocPrint(arena, "[{d}] {s}", .{ n, option });
            try wrapPrefixed(arena, &ephemeral, "  ", row, .{}, w);
        }
        try wrapPrefixed(arena, &ephemeral, "  ", "1-9 picks · or type your own answer and press Enter", Palette.tool_out, w);
    }
    if (ephemeral.items.len > 0) {
        try resolveLineLinks(arena, ephemeral.items);
        view.push(ephemeral.items);
    }
    if (transcript.extra_lines.len > 0) {
        if (view.last()) |prev| {
            if (!isPlainBlank(prev)) view.push(&plain_blank_line);
        }
        view.push(transcript.extra_lines);
    }
    if (transcript.queued.len > 0 and w >= 12)
        try view.insertQueued(arena, transcript, w, tail_start, stream_start);
    return view;
}

pub fn extractHighlightArg(tool_name: []const u8, args_json: []const u8) ?[]const u8 {
    if (isFileTool(tool_name))
        return extractJsonStringRaw(args_json, "path") orelse
            extractJsonStringRaw(args_json, "file_path");
    if (std.ascii.eqlIgnoreCase(tool_name, "bash"))
        return if (extractJsonStringRaw(args_json, "command")) |command|
            shellDisplayCommand(command)
        else
            null;
    if (std.ascii.eqlIgnoreCase(tool_name, "grep") or std.ascii.eqlIgnoreCase(tool_name, "glob"))
        return extractJsonStringRaw(args_json, "pattern");
    if (std.ascii.eqlIgnoreCase(tool_name, "fetch") or std.ascii.eqlIgnoreCase(tool_name, "webfetch"))
        return extractJsonStringRaw(args_json, "url");
    if (std.ascii.eqlIgnoreCase(tool_name, "websearch"))
        return extractJsonStringRaw(args_json, "query");
    if (std.ascii.eqlIgnoreCase(tool_name, "task"))
        return extractJsonStringRaw(args_json, "description") orelse
            extractJsonStringRaw(args_json, "prompt");
    if (std.mem.eql(u8, tool_name, "plan_update"))
        return extractJsonStringRaw(args_json, "explanation");
    for ([_][]const u8{ "path", "file_path", "command", "pattern", "url", "query", "description", "prompt" }) |key| {
        if (extractJsonStringRaw(args_json, key)) |value| return value;
    }
    return null;
}

fn isReadTool(tool_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tool_name, "read") or
        std.mem.eql(u8, tool_name, "read_file");
}

fn isFileTool(tool_name: []const u8) bool {
    return isReadTool(tool_name) or
        std.ascii.eqlIgnoreCase(tool_name, "write") or
        std.mem.eql(u8, tool_name, "write_file") or
        std.ascii.eqlIgnoreCase(tool_name, "edit");
}

const Preview = struct { name: []const u8, arg: []const u8 };

fn rawShellCommand(arena: std.mem.Allocator, args: []const u8) ?[]const u8 {
    const fields = std.json.parseFromSliceLeaky(struct { command: ?[]const u8 = null }, arena, args, .{ .ignore_unknown_fields = true }) catch return null;
    return fields.command;
}

fn callPreview(arena: std.mem.Allocator, call: RenderBlock, result: ?RenderBlock, cwd: []const u8) !Preview {
    if (std.ascii.eqlIgnoreCase(call.label, "bash")) {
        if (rawShellCommand(arena, call.text)) |raw| return shellPreview(arena, raw, cwd);
    }
    return .{ .name = toolDisplayName(call.label), .arg = (try completedToolDisplayArg(arena, call, result, cwd)) orelse "" };
}

fn shellPreview(arena: std.mem.Allocator, raw: []const u8, cwd: []const u8) !Preview {
    const command = try shell_intent.previewCommand(arena, raw);
    const plain = Preview{ .name = "Bash", .arg = command };
    const actions = (try shell_intent.describePreview(arena, command)) orelse return plain;
    if (actions.len == 1) {
        if (actions[0].search) |arg| return .{ .name = "Search", .arg = arg };
    }
    var reads = false;
    var writes = false;
    var mixed = false;
    var remote: ?usize = null;
    for (actions, 0..) |action, index| {
        if (action.remote != null and remote == null) remote = index;
        const kind = action.kind orelse {
            mixed = true;
            continue;
        };
        reads = reads or kind != .write;
        writes = writes or kind != .read;
    }
    if (remote) |index| {
        if (actions.len == 1) return .{ .name = "SSH", .arg = actions[index].remote.? };
    } else if (!reads and !writes) {
        if (actions.len > 1 and std.mem.indexOfScalar(u8, command, '\n') != null) {
            if (try shell_intent.scriptPreview(arena, command)) |excerpt| return .{ .name = "Bash", .arg = excerpt };
        }
        return plain;
    }
    const name: []const u8 = if (mixed) "Bash" else if (!writes) "Read" else if (!reads) "Write" else "Edit";
    return .{ .name = name, .arg = try shellSummary(arena, actions, mixed, remote, cwd) };
}

fn shellSummary(arena: std.mem.Allocator, actions: []const shell_intent.Action, mixed: bool, remote: ?usize, cwd: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!mixed) {
        var seen: std.ArrayList([]const u8) = .empty;
        for (actions) |action| for (action.paths) |path| {
            const item = try filePlace(arena, path, action.range, cwd);
            for (seen.items) |prior| {
                if (std.mem.eql(u8, prior, item)) break;
            } else {
                try seen.append(arena, item);
                if (out.items.len > 0) try out.appendSlice(arena, ", ");
                try out.appendSlice(arena, item);
            }
        };
        return out.items;
    }
    // Lead with the remote target even when it follows a long list of
    // local steps. Retain all other operations, including further SSH calls.
    if (remote) |index| try out.print(arena, "SSH {s}", .{actions[index].remote.?});
    for (actions, 0..) |action, index| {
        if (remote == index) continue;
        if (out.items.len > 0) try out.appendSlice(arena, " · ");
        if (action.remote) |detail| {
            try out.print(arena, "SSH {s}", .{detail});
            continue;
        }
        const kind = action.kind orelse {
            try out.appendSlice(arena, action.text);
            continue;
        };
        try out.appendSlice(arena, switch (kind) {
            .read => "read ",
            .write => "write ",
            .edit => "edit ",
        });
        for (action.paths, 0..) |path, i| {
            if (i > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, try filePlace(arena, path, action.range, cwd));
        }
        if (action.text.len > 0) try out.print(arena, " | {s}", .{action.text});
    }
    return out.items;
}

/// "src/web.zig:10-20": the shown path and the lines read, if chosen.
fn filePlace(arena: std.mem.Allocator, path: []const u8, range: ?[]const u8, cwd: []const u8) ![]const u8 {
    const shown = if (std.fs.path.isAbsolute(path)) shortenDisplayPath(path, cwd) else path;
    return if (range) |r| try std.fmt.allocPrint(arena, "{s}:{s}", .{ shown, r }) else shown;
}

pub fn toolDisplayNameFor(arena: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(tool_name, "bash")) {
        if (rawShellCommand(arena, args_json)) |raw| return (shellPreview(arena, raw, "") catch return "Bash").name;
    }
    return toolDisplayName(tool_name);
}

pub fn toolDisplayName(tool_name: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(tool_name, "sleep")) return "Sleep";
    if (isReadTool(tool_name)) return "Read";
    if (std.ascii.eqlIgnoreCase(tool_name, "write") or std.mem.eql(u8, tool_name, "write_file")) return "Write";
    if (std.ascii.eqlIgnoreCase(tool_name, "edit")) return "Edit";
    if (std.ascii.eqlIgnoreCase(tool_name, "bash")) return "Bash";
    if (std.ascii.eqlIgnoreCase(tool_name, "grep")) return "Grep";
    if (std.ascii.eqlIgnoreCase(tool_name, "glob")) return "Glob";
    if (std.ascii.eqlIgnoreCase(tool_name, "fetch") or std.ascii.eqlIgnoreCase(tool_name, "webfetch")) return "Fetch";
    if (std.ascii.eqlIgnoreCase(tool_name, "websearch")) return "Search";
    if (std.ascii.eqlIgnoreCase(tool_name, "task") or
        std.mem.eql(u8, tool_name, "mcp__marlin__task") or
        std.mem.eql(u8, tool_name, "mcp_marlin_task") or
        std.mem.eql(u8, tool_name, "MCP marlin/task")) return "Task";
    if (std.mem.eql(u8, tool_name, "task_batch") or
        std.mem.eql(u8, tool_name, "mcp__marlin__task_batch") or
        std.mem.eql(u8, tool_name, "mcp_marlin_task_batch") or
        std.mem.eql(u8, tool_name, "MCP marlin/task_batch")) return "Tasks";
    if (std.mem.eql(u8, tool_name, "plan_update")) return "Plan";
    return tool_name;
}

/// Reduce file-tool targets to session-relative paths. Absolute targets
/// outside the session retain only their basename rather than filling the
/// transcript with a machine-specific prefix.
pub fn toolDisplayArg(tool_name: []const u8, args_json: []const u8, cwd: []const u8) ?[]const u8 {
    const arg = extractHighlightArg(tool_name, args_json) orelse return null;
    const generic_path = extractJsonStringRaw(args_json, "path") orelse
        extractJsonStringRaw(args_json, "file_path");
    const is_path = isFileTool(tool_name) or
        (generic_path != null and generic_path.?.ptr == arg.ptr and generic_path.?.len == arg.len);
    if (!is_path or !std.fs.path.isAbsolute(arg)) return arg;
    return shortenDisplayPath(arg, cwd);
}

const DisplayArg = struct {
    value: []const u8,
    is_path: bool = false,
};

const DisplayArgsJson = struct {
    path: ?[]const u8 = null,
    file_path: ?[]const u8 = null,
    filePath: ?[]const u8 = null,
    notebook_path: ?[]const u8 = null,
    changes: ?[]const struct { path: []const u8 = "" } = null,
    command: ?[]const u8 = null,
    pattern: ?[]const u8 = null,
    url: ?[]const u8 = null,
    query: ?[]const u8 = null,
    description: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    explanation: ?[]const u8 = null,
};

/// Extract a display argument from parsed JSON so consumers such as the shell
/// highlighter receive the actual string value, not JSON escape syntax. The
/// parser projects only display-relevant fields, so a large Write/Edit body
/// is skipped rather than copied into the frame arena. The raw extractor
/// remains as a best-effort fallback for non-shell malformed payloads and for
/// callers that cannot provide scratch allocation.
pub fn toolDisplayArgDecoded(
    arena: std.mem.Allocator,
    tool_name: []const u8,
    args_json: []const u8,
    cwd: []const u8,
) !?[]const u8 {
    if (std.ascii.eqlIgnoreCase(tool_name, "sleep")) {
        const duration = std.json.parseFromSliceLeaky(struct {
            durationMs: ?u64 = null,
            duration_ms: ?u64 = null,
        }, arena, args_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return try formatSleepDuration(arena, duration.durationMs orelse duration.duration_ms orelse return null);
    }
    const parsed = std.json.parseFromSliceLeaky(DisplayArgsJson, arena, args_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return malformedDisplayArg(tool_name, args_json, cwd),
    };
    // A Bash call that reads or edits files says so, step by step.
    if (std.ascii.eqlIgnoreCase(tool_name, "bash")) if (parsed.command) |command| {
        return (try shellPreview(arena, command, cwd)).arg;
    };

    if (isFileEditTool(tool_name)) {
        if (parsed.changes) |changes| {
            var paths: std.ArrayList(u8) = .empty;
            for (changes) |change| {
                if (change.path.len == 0) continue;
                if (paths.items.len > 0) try paths.appendSlice(arena, ", ");
                try paths.appendSlice(arena, if (std.fs.path.isAbsolute(change.path)) shortenDisplayPath(change.path, cwd) else change.path);
            }
            if (paths.items.len > 0) return paths.items;
        }
    }
    const arg = decodedDisplayArg(tool_name, parsed) orelse blk: {
        // Antigravity nests rawInput under `input`; fall back only when
        // top-level normalized keys did not yield a display argument.
        const wrapped = std.json.parseFromSliceLeaky(struct {
            input: ?DisplayArgsJson = null,
        }, arena, args_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break :blk null,
        };
        break :blk if (wrapped.input) |nested| decodedDisplayArg(tool_name, nested) else null;
    } orelse return null;
    if (!arg.is_path or !std.fs.path.isAbsolute(arg.value)) return arg.value;
    return shortenDisplayPath(arg.value, cwd);
}

fn formatSleepDuration(arena: std.mem.Allocator, duration_ms: u64) ![]const u8 {
    if (duration_ms == 0) return "0s";
    if (duration_ms < std.time.ms_per_s) return std.fmt.allocPrint(arena, "{d}ms", .{duration_ms});
    var out: std.ArrayList(u8) = .empty;
    var remaining = duration_ms;
    for ([_]struct { u64, []const u8 }{
        .{ std.time.ms_per_hour, "h" },
        .{ std.time.ms_per_min, "m" },
    }) |unit| {
        if (remaining >= unit[0]) try out.print(arena, "{d}{s}", .{ remaining / unit[0], unit[1] });
        remaining %= unit[0];
    }
    if (remaining > 0) {
        try out.print(arena, "{d}", .{remaining / std.time.ms_per_s});
        if (remaining % std.time.ms_per_s != 0) {
            var fraction: [3]u8 = undefined;
            const digits = try std.fmt.bufPrint(&fraction, "{d:0>3}", .{remaining % std.time.ms_per_s});
            try out.print(arena, ".{s}", .{std.mem.trimEnd(u8, digits, "0")});
        }
        try out.append(arena, 's');
    }
    return out.items;
}

fn completedToolDisplayArg(
    arena: std.mem.Allocator,
    call: RenderBlock,
    result: ?RenderBlock,
    cwd: []const u8,
) !?[]const u8 {
    const started = try toolDisplayArgDecoded(arena, call.label, call.text, cwd);
    if (started) |value| if (value.len > 0) return value;
    if (isFileEditTool(call.label)) {
        const completed = result orelse return started;
        var path: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, completed.text, '\n');
        while (lines.next()) |line| {
            if ((std.mem.startsWith(u8, line, "+++ ") or std.mem.startsWith(u8, line, "--- ")) and
                !std.mem.eql(u8, line[4..], "/dev/null"))
            {
                path = line[4..];
                if (std.mem.startsWith(u8, line, "+++ ")) break;
            }
            if (std.mem.startsWith(u8, line, "@@ ")) break;
        }
        if (path) |value| return if (std.fs.path.isAbsolute(value)) shortenDisplayPath(value, cwd) else value;
    }
    if (!isNetworkReadTool(call.label)) return started;
    const completed = result orelse return started;
    const enriched = try toolDisplayArgDecoded(arena, call.label, completed.text, cwd);
    if (enriched) |value| if (value.len > 0) return value;
    return started;
}

fn malformedDisplayArg(tool_name: []const u8, args_json: []const u8, cwd: []const u8) ?[]const u8 {
    // JSON escape syntax is not shell syntax. Suppressing one malformed Bash
    // preview is preferable to handing it to the shell lexer and coloring an
    // arbitrary suffix as a quoted string.
    if (std.ascii.eqlIgnoreCase(tool_name, "bash")) return null;
    return toolDisplayArg(tool_name, args_json, cwd);
}

fn decodedDisplayArg(tool_name: []const u8, root: DisplayArgsJson) ?DisplayArg {
    if (isFileTool(tool_name) or isFileEditTool(tool_name)) {
        if (root.path) |value| return .{ .value = value, .is_path = true };
        if (root.file_path) |value| return .{ .value = value, .is_path = true };
        if (root.filePath) |value| return .{ .value = value, .is_path = true };
        if (root.notebook_path) |value| return .{ .value = value, .is_path = true };
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tool_name, "bash"))
        return if (root.command) |value| .{ .value = shellDisplayCommand(value) } else null;
    if (std.ascii.eqlIgnoreCase(tool_name, "grep") or std.ascii.eqlIgnoreCase(tool_name, "glob"))
        return if (root.pattern) |value| .{ .value = value } else null;
    if (std.ascii.eqlIgnoreCase(tool_name, "fetch") or std.ascii.eqlIgnoreCase(tool_name, "webfetch"))
        return if (root.url) |value| .{ .value = value } else null;
    if (std.ascii.eqlIgnoreCase(tool_name, "websearch"))
        return if (root.query) |value| .{ .value = value } else null;
    if (std.ascii.eqlIgnoreCase(tool_name, "task")) {
        if (root.description) |value| return .{ .value = value };
        if (root.prompt) |value| return .{ .value = value };
        return null;
    }
    if (std.mem.eql(u8, tool_name, "plan_update"))
        return if (root.explanation) |value| .{ .value = value } else null;

    for ([_]struct { ?[]const u8, bool }{
        .{ root.path, true },
        .{ root.file_path, true },
        .{ root.command, false },
        .{ root.pattern, false },
        .{ root.url, false },
        .{ root.query, false },
        .{ root.description, false },
        .{ root.prompt, false },
    }) |candidate| {
        if (candidate[0]) |value|
            return .{ .value = value, .is_path = candidate[1] };
    }
    return null;
}

fn shortenDisplayPath(arg: []const u8, cwd: []const u8) []const u8 {
    const root = if (std.mem.eql(u8, cwd, "/")) cwd else std.mem.trimEnd(u8, cwd, "/");
    if (root.len > 0 and std.mem.startsWith(u8, arg, root)) {
        if (arg.len == root.len) return ".";
        if (std.mem.eql(u8, root, "/")) return arg[1..];
        if (arg[root.len] == '/') return arg[root.len + 1 ..];
    }
    return std.fs.path.basename(arg);
}

/// Find "key":"..." and return the raw (still-escaped) string contents.
pub fn extractJsonStringRaw(json: []const u8, key: []const u8) ?[]const u8 {
    var needle_buf: [32]u8 = undefined;
    if (key.len + 3 > needle_buf.len) return null;
    const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{key}) catch return null;
    var at = std.mem.indexOf(u8, json, needle) orelse return null;
    at += needle.len;
    while (at < json.len and (json[at] == ' ' or json[at] == '\t')) at += 1;
    if (at >= json.len or json[at] != '"') return null;
    at += 1;
    var end = at;
    while (end < json.len) : (end += 1) {
        if (json[end] == '\\') {
            end += 1;
            continue;
        }
        if (json[end] == '"') break;
    }
    if (end > json.len) return null;
    return json[at..end];
}

pub fn hunkContextStart(line: []const u8) ?usize {
    if (!std.mem.startsWith(u8, line, "@@")) return null;
    const close = std.mem.indexOfPos(u8, line, 2, "@@") orelse return null;
    var start = close + 2;
    while (start < line.len and (line[start] == ' ' or line[start] == '\t')) start += 1;
    return if (start < line.len) start else null;
}

/// Turn a raw unified-diff line into a gutter + code row. Changed rows carry
/// a subtle full-width surface; syntax is an independent foreground overlay.
/// Line-number gutter state for a streamed diff: seeded by each @@ hunk
/// header, advanced per rendered line. Adds/context show the NEW file's
/// number, deletions the OLD one; inactive (no header seen) renders none.
pub const DiffLineNumbers = struct {
    old: usize = 0,
    new: usize = 0,
    active: bool = false,

    pub fn onHunk(self: *DiffLineNumbers, line: []const u8) void {
        self.active = false;
        const minus = std.mem.indexOfScalar(u8, line, '-') orelse return;
        const plus = std.mem.indexOfScalarPos(u8, line, minus, '+') orelse return;
        self.old = parseLeadingInt(line[minus + 1 ..]) orelse return;
        self.new = parseLeadingInt(line[plus + 1 ..]) orelse return;
        self.active = true;
    }

    pub fn parseLeadingInt(text: []const u8) ?usize {
        var end: usize = 0;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == 0) return null;
        return std.fmt.parseInt(usize, text[0..end], 10) catch null;
    }
};

/// Returns whether a display line was appended: @@ headers feed the
/// line-number gutter but render at most their enclosing-declaration
/// context — the raw hunk arithmetic is machinery the gutter replaces.
pub fn appendDiffLine(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    glyph: []const u8,
    line: []const u8,
    language: SyntaxLanguage,
    fallback_style: vaxis.Style,
    nums: *DiffLineNumbers,
) !bool {
    if (std.mem.startsWith(u8, line, "@@ ")) {
        nums.onHunk(line);
        const start = hunkContextStart(line) orelse return false;
        const head = try std.fmt.allocPrint(arena, "{s}… ", .{glyph});
        try lines.append(arena, .{
            .text = head,
            .style = Palette.diff_hunk,
            .text2 = line[start..],
            .style2 = Palette.diff_hunk,
            .syntax = try syntaxSpans(arena, line[start..], language, head.len),
        });
        return true;
    }

    const is_add = std.mem.startsWith(u8, line, "+") and (nums.active or !std.mem.startsWith(u8, line, "+++"));
    const is_del = std.mem.startsWith(u8, line, "-") and (nums.active or !std.mem.startsWith(u8, line, "---"));
    const is_context = std.mem.startsWith(u8, line, " ");
    if (is_add or is_del or is_context) {
        var number: usize = 0;
        if (nums.active) {
            if (is_add) {
                number = nums.new;
                nums.new += 1;
            } else if (is_del) {
                number = nums.old;
                nums.old += 1;
            } else {
                number = nums.new;
                nums.new += 1;
                nums.old += 1;
            }
        }
        const gutter = if (nums.active)
            try std.fmt.allocPrint(arena, "{s}{d:>4} {c}", .{ glyph, number, line[0] })
        else
            try std.fmt.allocPrint(arena, "{s}{c}", .{ glyph, line[0] });
        const code = line[1..];
        const code_style = if (is_add)
            Palette.diff_add_code
        else if (is_del)
            Palette.diff_del_code
        else
            Palette.diff_context;
        const marker_style = if (is_add)
            Palette.diff_add
        else if (is_del)
            Palette.diff_del
        else
            Palette.diff_context;
        const syntax = try syntaxSpans(arena, code, language, gutter.len);
        try lines.append(arena, .{
            .text = gutter,
            .style = marker_style,
            .text2 = code,
            .style2 = code_style,
            .fill_style = if (is_add or is_del) code_style else null,
            .syntax = syntax,
        });
        return true;
    }

    const text = try std.fmt.allocPrint(arena, "{s}{s}", .{ glyph, line });
    try lines.append(arena, .{ .text = text, .style = fallback_style });
    return true;
}
