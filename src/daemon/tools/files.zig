//! File tools: read_file (M0), write_file + edit (M2).
//!
//! read_file: line-windowed (offset/limit), 1-indexed "N|content" output like
//! every agent expects; binary detection; byte cap.
//! write_file: full overwrite, parent dirs created.
//! edit: exact string-replace with a whitespace-tolerant fuzzy fallback;
//! old_string must match exactly once (unless replace_all).

const std = @import("std");
const Io = std.Io;

const permissions = @import("../permissions.zig");

pub const read_spec_name = "read_file";
pub const read_spec_description =
    "Read a text file with line numbers. Returns lines as 'N|content'. " ++
    "Use offset (1-indexed first line) and limit for large files.";
pub const read_spec_schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer","minimum":1},"limit":{"type":"integer","minimum":1}},"required":["path"]}
;

pub const ReadArgs = struct {
    path: []const u8,
    offset: u64 = 1,
    limit: u64 = 2000,
};

pub const max_read_bytes: usize = 2 * 1024 * 1024;

fn cancelled(flag: ?*const std.atomic.Value(bool)) bool {
    return if (flag) |value| value.load(.acquire) else false;
}

/// Returns formatted output (caller frees). Errors are returned as text so
/// the model can react (missing file, binary, etc.) — tool errors are data.
pub fn readFile(gpa: std.mem.Allocator, io: Io, args: ReadArgs, cwd: []const u8) ![]u8 {
    return readFileCancelable(gpa, io, args, cwd, null);
}

pub fn readFileCancelable(
    gpa: std.mem.Allocator,
    io: Io,
    args: ReadArgs,
    cwd: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    if (cancelled(cancel)) return error.Cancelled;
    // Resolve relative to session cwd.
    const abs = if (std.fs.path.isAbsolute(args.path))
        try gpa.dupe(u8, args.path)
    else
        try std.fs.path.join(gpa, &.{ cwd, args.path });
    defer gpa.free(abs);

    // Protected-path refusal (ARCHITECTURE §7): credential material is
    // refused as tool-result data, checked on both the requested path and
    // its symlink-resolved target. Explicit capability grants are the
    // designed escape hatch, not silence.
    if (try protectedReadRefusal(gpa, io, abs, args.path)) |refusal| return refusal;

    var dir = Io.Dir.cwd();
    const contents = dir.readFileAlloc(io, abs, gpa, .limited(max_read_bytes)) catch |e| {
        return std.fmt.allocPrint(gpa, "error: cannot read '{s}': {t}", .{ args.path, e });
    };
    defer gpa.free(contents);
    if (cancelled(cancel)) return error.Cancelled;

    // Binary sniff: NUL byte in the first 4k.
    const sniff = contents[0..@min(contents.len, 4096)];
    if (std.mem.indexOfScalar(u8, sniff, 0) != null) {
        return std.fmt.allocPrint(gpa, "error: '{s}' looks binary ({d} bytes)", .{ args.path, contents.len });
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var line_no: u64 = 0;
    var shown: u64 = 0;
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        if (line_no & 0x3ff == 0 and cancelled(cancel)) return error.Cancelled;
        line_no += 1;
        if (line_no < args.offset) continue;
        if (shown >= args.limit) {
            const w = try std.fmt.allocPrint(gpa, "... [truncated at line {d}; more lines follow]", .{line_no - 1});
            defer gpa.free(w);
            try out.appendSlice(gpa, w);
            break;
        }
        const prefix = try std.fmt.allocPrint(gpa, "{d}|", .{line_no});
        defer gpa.free(prefix);
        try out.appendSlice(gpa, prefix);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
        shown += 1;
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "(empty file)");
    return out.toOwnedSlice(gpa);
}

/// True when `abs` (or its symlink-resolved target / deepest existing ancestor)
/// is protected credential material. Fails CLOSED on resolution errors so
/// nonexistent paths through symlinks or `..` cannot bypass protection.
pub fn protectedPathHit(gpa: std.mem.Allocator, io: Io, abs: []const u8) bool {
    return permissions.isProtectedRealPath(gpa, io, "/", abs);
}

/// Non-null when `abs` (or its symlink-resolved target) is protected: the
/// refusal text to return as the tool result. Errors (OOM) propagate — the
/// access must not proceed just because the refusal could not be printed.
pub fn protectedReadRefusal(
    gpa: std.mem.Allocator,
    io: Io,
    abs: []const u8,
    display: []const u8,
) !?[]u8 {
    if (!protectedPathHit(gpa, io, abs)) return null;
    return try std.fmt.allocPrint(
        gpa,
        "error: refusing to read protected path '{s}' (credential material; see docs/PERMISSIONS.md)",
        .{display},
    );
}

// ------------------------------------------------------------ write_file --

pub const write_spec_name = "write_file";
pub const write_spec_description =
    "Write content to a file, replacing it entirely. Creates parent directories. " ++
    "Use edit for targeted changes to existing files.";
pub const write_spec_schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
;

pub const WriteArgs = struct {
    path: []const u8,
    content: []const u8,
};

pub fn writeFile(gpa: std.mem.Allocator, io: Io, args: WriteArgs, cwd: []const u8) ![]u8 {
    return writeFileCancelable(gpa, io, args, cwd, null);
}

pub fn writeFileCancelable(
    gpa: std.mem.Allocator,
    io: Io,
    args: WriteArgs,
    cwd: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    if (cancelled(cancel)) return error.Cancelled;
    const abs = try resolvePath(gpa, args.path, cwd);
    defer gpa.free(abs);

    // Protected paths are refused for writes too (first council finding):
    // the result diff would render the PREVIOUS contents, so an unchecked
    // `write_file .env` exfiltrates exactly what read_file refuses.
    if (protectedPathHit(gpa, io, abs)) {
        return std.fmt.allocPrint(
            gpa,
            "error: refusing to write protected path '{s}' (credential material; see docs/PERMISSIONS.md)",
            .{args.path},
        );
    }

    const dir = Io.Dir.cwd();
    // Read the previous contents first: the result renders as a diff so the
    // change itself is reviewable in the transcript, not just a byte count.
    const previous: ?[]u8 = dir.readFileAlloc(io, abs, gpa, .limited(4 * 1024 * 1024)) catch null;
    defer if (previous) |prev| gpa.free(prev);
    if (cancelled(cancel)) return error.Cancelled;

    if (std.fs.path.dirname(abs)) |parent| {
        dir.createDirPath(io, parent) catch |e| {
            return std.fmt.allocPrint(gpa, "error: cannot create parent dirs for '{s}': {t}", .{ args.path, e });
        };
    }
    if (protectedPathHit(gpa, io, abs)) {
        return std.fmt.allocPrint(
            gpa,
            "error: refusing to write protected path '{s}' (credential material; see docs/PERMISSIONS.md)",
            .{args.path},
        );
    }
    if (cancelled(cancel)) return error.Cancelled;
    dir.writeFile(io, .{ .sub_path = abs, .data = args.content }) catch |e| {
        return std.fmt.allocPrint(gpa, "error: cannot write '{s}': {t}", .{ args.path, e });
    };
    if (previous) |old_content| {
        if (std.mem.eql(u8, old_content, args.content))
            return std.fmt.allocPrint(gpa, "wrote {d} bytes to {s} (content unchanged)", .{ args.content.len, args.path });
        const diff = unifiedDiff(gpa, old_content, 0, old_content.len, args.content) catch |e| switch (e) {
            error.DiffTooBig => return std.fmt.allocPrint(
                gpa,
                "wrote {d} bytes to {s} (change too large for an inline diff)",
                .{ args.content.len, args.path },
            ),
            else => return e,
        };
        defer gpa.free(diff);
        return std.fmt.allocPrint(gpa, "wrote {d} bytes to {s}\n{s}", .{ args.content.len, args.path, diff });
    }
    // A new file is pure additions: render the head directly (no diff engine
    // needed) and cap it so a big file cannot flood transcript and context.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var total: usize = std.mem.count(u8, args.content, "\n");
    if (args.content.len > 0 and args.content[args.content.len - 1] != '\n') total += 1;
    const intro = try std.fmt.allocPrint(gpa, "created {s} ({d} bytes)\n@@ -0,0 +1,{d} @@\n", .{
        args.path,
        args.content.len,
        total,
    });
    defer gpa.free(intro);
    try out.appendSlice(gpa, intro);
    var shown: usize = 0;
    var it = std.mem.splitScalar(u8, args.content, '\n');
    while (it.next()) |line| {
        if (shown & 0x3ff == 0 and cancelled(cancel)) return error.Cancelled;
        if (shown == total or shown == creation_preview_lines) break;
        try out.append(gpa, '+');
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
        shown += 1;
    }
    if (total > shown) {
        const more = try std.fmt.allocPrint(gpa, "… {d} more new lines", .{total - shown});
        defer gpa.free(more);
        try out.appendSlice(gpa, more);
    }
    return out.toOwnedSlice(gpa);
}

const creation_preview_lines = 40;

// ------------------------------------------------------------------ edit --

pub const edit_spec_name = "edit";
pub const edit_spec_description =
    "Replace old_string with new_string in a file. old_string must match exactly once " ++
    "(include surrounding context to disambiguate), or set replace_all:true. " ++
    "Falls back to a whitespace-tolerant match when no exact match exists.";
pub const edit_spec_schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"}},"required":["path","old_string","new_string"]}
;

pub const EditArgs = struct {
    path: []const u8,
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool = false,
};

pub fn editFile(gpa: std.mem.Allocator, io: Io, args: EditArgs, cwd: []const u8) ![]u8 {
    return editFileCancelable(gpa, io, args, cwd, null);
}

pub fn editFileCancelable(
    gpa: std.mem.Allocator,
    io: Io,
    args: EditArgs,
    cwd: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) ![]u8 {
    if (cancelled(cancel)) return error.Cancelled;
    if (args.old_string.len == 0)
        return gpa.dupe(u8, "error: old_string must not be empty");
    if (std.mem.eql(u8, args.old_string, args.new_string))
        return gpa.dupe(u8, "error: old_string and new_string are identical");

    const abs = try resolvePath(gpa, args.path, cwd);
    defer gpa.free(abs);

    // Same protected-path refusal as write_file: the edit result renders
    // surrounding context from the current contents.
    if (protectedPathHit(gpa, io, abs)) {
        return std.fmt.allocPrint(
            gpa,
            "error: refusing to edit protected path '{s}' (credential material; see docs/PERMISSIONS.md)",
            .{args.path},
        );
    }

    const dir = Io.Dir.cwd();
    const contents = dir.readFileAlloc(io, abs, gpa, .limited(max_read_bytes)) catch |e| {
        return std.fmt.allocPrint(gpa, "error: cannot read '{s}': {t}", .{ args.path, e });
    };
    defer gpa.free(contents);
    if (cancelled(cancel)) return error.Cancelled;

    const rr = replaceExact(gpa, contents, args.old_string, args.new_string, args.replace_all) catch |e| switch (e) {
        error.NotFound => blk: {
            // Fuzzy fallback: match ignoring per-line leading/trailing blanks.
            break :blk fuzzyReplace(gpa, contents, args.old_string, args.new_string) catch |fe| switch (fe) {
                error.NotFound => return std.fmt.allocPrint(gpa,
                    \\error: old_string not found in '{s}' (also tried whitespace-tolerant match). Re-read the file and retry with exact text.
                , .{args.path}),
                error.Ambiguous => return ambiguousMsg(gpa, args.path),
                else => return fe,
            };
        },
        error.Ambiguous => return ambiguousMsg(gpa, args.path),
        error.ResultTooLarge => return std.fmt.allocPrint(gpa, "error: edited output for '{s}' exceeds {d} byte limit", .{ args.path, max_write_bytes }),
        else => return e,
    };
    defer gpa.free(rr.text);

    if (cancelled(cancel)) return error.Cancelled;
    dir.writeFile(io, .{ .sub_path = abs, .data = rr.text }) catch |e| {
        return std.fmt.allocPrint(gpa, "error: cannot write '{s}': {t}", .{ args.path, e });
    };

    // Single-site edits get a mini unified diff (with enclosing-declaration
    // context, git-style) appended: confirmation for the model, and the TUI
    // renders it as a colored diff. Multi-site (replace_all) keeps the
    // one-line summary — N scattered hunks are noise in both places.
    if (rr.count == 1) {
        if (unifiedDiff(gpa, contents, rr.at, rr.old_len, args.new_string)) |diff| {
            defer gpa.free(diff);
            return std.fmt.allocPrint(gpa, "replaced 1 occurrence(s) in {s}\n{s}", .{ args.path, diff });
        } else |_| {}
    }
    return std.fmt.allocPrint(gpa, "replaced {d} occurrence(s) in {s}", .{ rr.count, args.path });
}

fn ambiguousMsg(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\error: old_string matches more than once in '{s}'. Add surrounding context to make it unique, or set replace_all:true.
    , .{path});
}

const ReplaceResult = struct {
    text: []u8,
    count: usize,
    /// Byte offset of the (first) match in the ORIGINAL text + its length —
    /// what the diff renderer needs to window the change.
    at: usize = 0,
    old_len: usize = 0,
};

pub const max_write_bytes: usize = 4 * 1024 * 1024;

pub fn replaceExact(
    gpa: std.mem.Allocator,
    haystack: []const u8,
    old: []const u8,
    new: []const u8,
    replace_all: bool,
) !ReplaceResult {
    const n = std.mem.count(u8, haystack, old);
    if (n == 0) return error.NotFound;
    if (n > 1 and !replace_all) return error.Ambiguous;
    const replacements: usize = if (replace_all) n else 1;
    const base_len = haystack.len - replacements * old.len;
    const added_len = std.math.mul(usize, replacements, new.len) catch return error.ResultTooLarge;
    const final_len = std.math.add(usize, base_len, added_len) catch return error.ResultTooLarge;
    if (final_len > max_write_bytes) return error.ResultTooLarge;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, final_len);
    var rest = haystack;
    var count: usize = 0;
    var first_at: usize = 0;
    while (std.mem.indexOf(u8, rest, old)) |at| {
        if (count == 0) first_at = (haystack.len - rest.len) + at;
        try out.appendSlice(gpa, rest[0..at]);
        try out.appendSlice(gpa, new);
        rest = rest[at + old.len ..];
        count += 1;
        if (!replace_all) break;
    }
    try out.appendSlice(gpa, rest);
    return .{ .text = try out.toOwnedSlice(gpa), .count = count, .at = first_at, .old_len = old.len };
}

/// Whitespace-tolerant single replace: finds a run of lines in `haystack`
/// whose trimmed forms equal the trimmed lines of `old`, exactly once, and
/// splices `new` in their place (verbatim). Restores nothing fancier —
/// indentation of the replacement is the model's responsibility.
pub fn fuzzyReplace(
    gpa: std.mem.Allocator,
    haystack: []const u8,
    old: []const u8,
    new: []const u8,
) !ReplaceResult {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(gpa);
    var oit = std.mem.splitScalar(u8, std.mem.trim(u8, old, "\n"), '\n');
    while (oit.next()) |l| try old_lines.append(gpa, std.mem.trim(u8, l, " \t\r"));
    if (old_lines.items.len == 0) return error.NotFound;

    // Index haystack line offsets.
    var lines: std.ArrayList(struct { start: usize, end: usize }) = .empty;
    defer lines.deinit(gpa);
    {
        var start: usize = 0;
        var i: usize = 0;
        while (i <= haystack.len) : (i += 1) {
            if (i == haystack.len or haystack[i] == '\n') {
                try lines.append(gpa, .{ .start = start, .end = i });
                start = i + 1;
            }
        }
    }

    var match_at: ?usize = null;
    var i: usize = 0;
    outer: while (i + old_lines.items.len <= lines.items.len) : (i += 1) {
        for (old_lines.items, 0..) |ol, j| {
            const hl = lines.items[i + j];
            const trimmed = std.mem.trim(u8, haystack[hl.start..hl.end], " \t\r");
            if (!std.mem.eql(u8, trimmed, ol)) continue :outer;
        }
        if (match_at != null) return error.Ambiguous;
        match_at = i;
    }
    const at = match_at orelse return error.NotFound;

    const first = lines.items[at];
    const last = lines.items[at + old_lines.items.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, haystack[0..first.start]);
    try out.appendSlice(gpa, new);
    try out.appendSlice(gpa, haystack[last.end..]);
    return .{ .text = try out.toOwnedSlice(gpa), .count = 1, .at = first.start, .old_len = last.end - first.start };
}

// -------------------------------------------------------------- diffing --

/// Render a git-style mini unified diff for a single replacement at byte
/// offset `at` (length `old_len`) in `original`, replaced by `new_text`.
/// 3 lines of context each side; hunk header carries the enclosing
/// declaration (git's -p behavior): the nearest preceding line that starts
/// at column 0 with an identifier-ish character.
///
///   @@ -12,7 +12,7 @@ pub fn editFile(...)
///    context
///   -old line
///   +new line
///    context
pub fn unifiedDiff(
    gpa: std.mem.Allocator,
    original: []const u8,
    at: usize,
    old_len: usize,
    new_text: []const u8,
) ![]u8 {
    const ctx_lines = 3;

    // Expand [at, at+old_len) to whole-line boundaries.
    const repl_start = if (std.mem.lastIndexOfScalar(u8, original[0..at], '\n')) |p| p + 1 else 0;
    const repl_end_raw = at + old_len;
    const repl_end = if (std.mem.indexOfScalarPos(u8, original, @min(repl_end_raw, original.len), '\n')) |p| p + 1 else original.len;

    // Walk lines to find: hunk start (ctx_lines before), line numbers, and
    // the enclosing declaration for the header.
    var line_no: usize = 1; // 1-based line number of `pos`
    var pos: usize = 0;
    var ctx_ring: [ctx_lines]usize = @splat(0);
    var ring_len: usize = 0;
    var func_ctx: []const u8 = "";
    while (pos < repl_start) {
        const eol = std.mem.indexOfScalarPos(u8, original, pos, '\n') orelse original.len;
        const line = original[pos..eol];
        // git's default "function name" heuristic: line starts at col 0
        // with a letter/underscore (covers fn/pub fn/def/class/impl...).
        if (line.len > 0 and (std.ascii.isAlphabetic(line[0]) or line[0] == '_')) {
            func_ctx = line;
        }
        // Ring of the last ctx_lines line-start offsets.
        ctx_ring[ring_len % ctx_lines] = pos;
        ring_len += 1;
        pos = eol + 1;
        line_no += 1;
    }
    const repl_start_line = line_no; // line number where the change begins
    const n_ctx_before = @min(ring_len, ctx_lines);
    const hunk_start_off = if (n_ctx_before == 0) repl_start else ctx_ring[(ring_len - n_ctx_before) % ctx_lines];
    const hunk_start_line = repl_start_line - n_ctx_before;

    // Collect the changed region's old lines.
    var old_count: usize = 0;
    {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, original[repl_start..repl_end], "\n"), '\n');
        while (it.next()) |_| old_count += 1;
    }
    // New region: prefix-of-line + new_text + suffix-of-line.
    const suffix_end = if (repl_end > 0 and original[repl_end - 1] == '\n') repl_end - 1 else repl_end;
    const new_region = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{
        original[repl_start..at],
        new_text,
        original[@min(repl_end_raw, suffix_end)..suffix_end],
    });
    defer gpa.free(new_region);
    var new_count: usize = 0;
    if (new_region.len > 0) {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, new_region, "\n"), '\n');
        while (it.next()) |_| new_count += 1;
    }

    // Context after.
    var after_end = repl_end;
    var n_ctx_after: usize = 0;
    while (n_ctx_after < ctx_lines and after_end < original.len) {
        const eol = std.mem.indexOfScalarPos(u8, original, after_end, '\n') orelse original.len;
        after_end = @min(eol + 1, original.len);
        n_ctx_after += 1;
    }

    // Cap pathological hunks (giant old_string): bail rather than spam.
    if (old_count + new_count > 80) return error.DiffTooBig;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const old_total = n_ctx_before + old_count + n_ctx_after;
    const new_total = n_ctx_before + new_count + n_ctx_after;
    try out.print(gpa, "@@ -{d},{d} +{d},{d} @@", .{ hunk_start_line, old_total, hunk_start_line, new_total });
    if (func_ctx.len > 0) {
        try out.print(gpa, " {s}", .{func_ctx[0..@min(func_ctx.len, 60)]});
    }
    try out.append(gpa, '\n');

    // Leading context.
    try emitLines(gpa, &out, original[hunk_start_off..repl_start], ' ');
    // Old / new.
    try emitLines(gpa, &out, original[repl_start..repl_end], '-');
    if (new_region.len > 0) try emitLines(gpa, &out, new_region, '+');
    // Trailing context.
    try emitLines(gpa, &out, original[repl_end..after_end], ' ');

    return out.toOwnedSlice(gpa);
}

fn emitLines(gpa: std.mem.Allocator, out: *std.ArrayList(u8), region: []const u8, marker: u8) !void {
    if (region.len == 0) return;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, region, "\n"), '\n');
    while (it.next()) |line| {
        try out.append(gpa, marker);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
}

/// Resolve a possibly-relative path against the session cwd. Caller frees.
pub fn resolvePath(gpa: std.mem.Allocator, path: []const u8, cwd: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    return std.fs.path.join(gpa, &.{ cwd, path });
}

// ---------------------------------------------------------------- tests --
