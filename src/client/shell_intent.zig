//! Shell commands that only read or change files, so the transcript can show
//! them as what they are ("Edit src/web.zig") instead of as a Bash script:
//! `sed -n 1,80p f`, `cat f`, `head`/`tail f`, `sed -i … f`, `cat > f <<EOF`,
//! and the `python3 - <<'EOF'` scripts that read a file, change it, and
//! write it back. Several such steps (and leading `cd`s, and `echo ----`
//! separators) joined by `&&`, `;` or newlines still count, and a read may
//! pipe through filters that only shape its output (`| head`, `| rg -v x`).
//! Anything else in the command (a build, a search of files, a write
//! elsewhere) leaves it a Bash call, so nothing it did is hidden. The JS
//! port is webui.html shellFileIntent; keep the two in step.

const std = @import("std");

pub const Kind = enum { read, write, edit };

pub const Intent = struct {
    kind: Kind,
    /// Files in the order first touched, de-duplicated; relative ones are
    /// joined to a leading `cd` directory when it is absolute.
    paths: []const []const u8,
};

/// What one step of a command did.
pub const Action = struct {
    /// Null for a step that is not a file read or change: `text` is its
    /// command (first line).
    kind: ?Kind,
    paths: []const []const u8 = &.{},
    /// The lines a read chose ("2370-2520", "1-40", "last 20"); null for a
    /// whole file or a pattern range.
    range: ?[]const u8 = null,
    /// For a file action, the filters its output went through ("| head -4").
    text: []const u8 = "",
    remote: ?[]const u8 = null,
    search: ?[]const u8 = null,
};

/// Null unless every step of `command` is a file read or change.
pub fn classify(arena: std.mem.Allocator, command: []const u8) !?Intent {
    const actions = (try describe(arena, command)) orelse return null;
    var paths: std.ArrayList([]const u8) = .empty;
    var reads = false;
    var writes = false;
    for (actions) |action| {
        switch (action.kind orelse return null) {
            .read => reads = true,
            .write => writes = true,
            .edit => {
                reads = true;
                writes = true;
            },
        }
        for (action.paths) |path| {
            for (paths.items) |seen| {
                if (std.mem.eql(u8, seen, path)) break;
            } else try paths.append(arena, path);
        }
    }
    if (paths.items.len == 0) return null;
    return .{ .kind = if (!writes) .read else if (!reads) .write else .edit, .paths = paths.items };
}

/// Each step of `command` as what it did: file reads and changes (with the
/// lines read), and the other commands as they were typed. `cd`s and `echo`
/// labels are left out. Null when the command is beyond this lexer (`$(…)`,
/// `||`, backgrounding).
pub fn describe(arena: std.mem.Allocator, command: []const u8) !?[]const Action {
    return describeSteps(arena, command, false);
}

/// A preview may retain a recognized prefix of a complex script. Keep the
/// unknown remainder as a shell action so it cannot become a file-only call.
pub fn describePreview(arena: std.mem.Allocator, command: []const u8) !?[]const Action {
    return describeSteps(arena, command, true);
}

fn describeSteps(arena: std.mem.Allocator, command: []const u8, comptime preview: bool) !?[]const Action {
    var lexer: Lexer = .{ .arena = arena, .src = command };
    var steps: std.ArrayList(Step) = .empty;
    var parsed: usize = 0;
    while (try lexer.step()) |step| {
        try steps.append(arena, step);
        parsed = lexer.at;
    }
    if (lexer.failed and (!preview or parsed == 0)) return null;
    var actions: std.ArrayList(Action) = .empty;
    var dir: ?[]const u8 = null;
    var i: usize = 0;
    while (i < steps.items.len) {
        // A pipeline: this step and every step it pipes into.
        var last = i;
        while (steps.items[last].pipe) : (last += 1) {
            if (last + 1 >= steps.items.len) return null;
        }
        const pipeline = steps.items[i .. last + 1];
        i = last + 1;
        const head = pipeline[0];
        const whole = firstLine(command[head.start..pipeline[pipeline.len - 1].end]);
        if (head.words.len == 0) {
            if (head.redirect != null or head.heredoc != null or pipeline.len > 1) try actions.append(arena, .{ .kind = null, .text = whole });
            continue;
        }
        const name = std.fs.path.basename(head.words[0]);
        const plain = pipeline.len == 1 and head.redirect == null and head.heredoc == null;
        if (plain and std.mem.eql(u8, name, "cd") and head.words.len == 2) {
            dir = head.words[1];
            continue;
        }
        if (plain and (std.mem.eql(u8, name, "echo") or std.mem.eql(u8, name, "printf"))) continue;
        const found = try stepIntent(arena, head);
        var filtered = true;
        for (pipeline[1..]) |filter| filtered = filtered and isFilter(filter);
        if (found != null and (pipeline.len == 1 or (found.?.kind == .read and filtered))) {
            const paths = try arena.alloc([]const u8, found.?.paths.len);
            for (found.?.paths, paths) |raw, *path| path.* = if (dir != null and dir.?.len > 0 and dir.?[0] == '/' and raw.len > 0 and raw[0] != '/' and raw[0] != '~')
                try std.fs.path.join(arena, &.{ dir.?, raw })
            else
                raw;
            try actions.append(arena, .{
                .kind = found.?.kind,
                .paths = paths,
                .range = found.?.range,
                .text = if (pipeline.len > 1) firstLine(command[pipeline[1].start..pipeline[pipeline.len - 1].end]) else "",
            });
        } else {
            const ssh = std.mem.eql(u8, name, "ssh");
            const search = plain and std.mem.eql(u8, name, "rg") and head.words.len >= 2;
            try actions.append(arena, .{
                .kind = null,
                .text = whole,
                .remote = if (ssh) try sshDetail(arena, head) else null,
                .search = if (search) try searchDetail(arena, head.words) else null,
            });
        }
    }
    if (lexer.failed) {
        const rest = std.mem.trim(u8, command[parsed..], " \t\r\n");
        const line = firstLine(rest);
        try actions.append(arena, .{
            .kind = null,
            .text = if (line.len == rest.len) line else try std.mem.concat(arena, u8, &.{ line, " …" }),
        });
    }
    return actions.items;
}

fn firstLine(text: []const u8) []const u8 {
    return std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \t");
}

const Step = struct {
    words: []const []const u8,
    /// Where it is in the command: from its first word to its last (a
    /// heredoc body excluded), for showing it as typed.
    start: usize = 0,
    end: usize = 0,
    /// Its output goes to the next step (`|`).
    pipe: bool = false,
    /// `> f` or `>> f` on stdout.
    redirect: ?struct { path: []const u8, append: bool } = null,
    heredoc: ?[]const u8 = null,
};

const Found = struct { kind: Kind, paths: []const []const u8, range: ?[]const u8 = null };

fn stepIntent(arena: std.mem.Allocator, step: Step) !?Found {
    const w = step.words;
    const name = std.fs.path.basename(w[0]);
    if (std.mem.eql(u8, name, "cat")) {
        if (step.redirect) |r| {
            if (w.len != 1 or step.heredoc == null) return null;
            return .{ .kind = if (r.append) .edit else .write, .paths = try one(arena, r.path) };
        }
        if (step.heredoc != null) return null;
        // Flags (-n numbers lines) change the view, not what is read.
        var files: std.ArrayList([]const u8) = .empty;
        for (w[1..]) |arg| {
            if (arg.len == 0 or std.mem.eql(u8, arg, "-")) return null;
            if (arg[0] != '-') try files.append(arena, arg);
        }
        if (files.items.len == 0) return null;
        return .{ .kind = .read, .paths = files.items };
    }
    if (step.redirect != null) return null;
    if (std.mem.eql(u8, name, "head") or std.mem.eql(u8, name, "tail")) {
        if (step.heredoc != null) return null;
        var files: std.ArrayList([]const u8) = .empty;
        var lines: ?[]const u8 = null;
        var i: usize = 1;
        while (i < w.len) : (i += 1) {
            const arg = w[i];
            if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "-c")) {
                i += 1;
                if (i >= w.len or !allDigits(std.mem.trimStart(u8, w[i], "+-"))) return null;
                if (arg[1] == 'n') lines = w[i];
            } else if (arg.len > 1 and arg[0] == '-') {
                if (!allDigits(arg[1..])) return null; // -f and friends are not a read
                lines = arg[1..];
            } else try files.append(arena, arg);
        }
        if (files.items.len == 0) return null;
        const range: ?[]const u8 = if (lines) |n|
            if (std.mem.eql(u8, name, "head"))
                try std.fmt.allocPrint(arena, "1-{s}", .{std.mem.trimStart(u8, n, "+-")})
            else if (n[0] == '+')
                try std.fmt.allocPrint(arena, "{s}-", .{n[1..]})
            else
                try std.fmt.allocPrint(arena, "last {s}", .{std.mem.trimStart(u8, n, "-")})
        else
            null;
        return .{ .kind = .read, .paths = files.items, .range = range };
    }
    if (std.mem.eql(u8, name, "sed")) return sedIntent(arena, step);
    if (std.mem.startsWith(u8, name, "python")) return pythonIntent(arena, step);
    return null;
}

fn sedIntent(arena: std.mem.Allocator, step: Step) !?Found {
    if (step.heredoc != null) return null;
    const w = step.words;
    var in_place = false;
    var quiet = false;
    var script: ?[]const u8 = null;
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const arg = w[i];
        if (std.mem.eql(u8, arg, "-n")) {
            quiet = true;
        } else if (std.mem.startsWith(u8, arg, "-i")) {
            in_place = true;
            // BSD sed: `-i ''` (or `-i .bak`) names the backup suffix.
            if (arg.len == 2 and i + 1 < w.len and (w[i + 1].len == 0 or w[i + 1][0] == '.')) i += 1;
        } else if (std.mem.eql(u8, arg, "-E") or std.mem.eql(u8, arg, "-r")) {
            continue;
        } else if (std.mem.eql(u8, arg, "-e")) {
            i += 1;
            if (i >= w.len) return null;
            script = w[i];
        } else if (arg.len > 1 and arg[0] == '-') {
            return null;
        } else if (script == null) {
            script = arg;
        } else try files.append(arena, arg);
    }
    if (files.items.len == 0 or script == null) return null;
    if (in_place) return .{ .kind = .edit, .paths = files.items };
    // Printing lines, and nothing else, is a read.
    if (!quiet or !printsOnly(script.?)) return null;
    return .{ .kind = .read, .paths = files.items, .range = try lineRange(arena, script.?) };
}

/// "2370-2520" for `2370,2520p`, "5" for `5p`, "40-" for `40,$p`; null for
/// pattern ranges and several ranges.
fn lineRange(arena: std.mem.Allocator, script: []const u8) !?[]const u8 {
    const body = std.mem.trimEnd(u8, std.mem.trim(u8, script, " "), "p");
    if (body.len == 0 or std.mem.indexOfAny(u8, body, "/;+!p") != null) return null;
    var parts = std.mem.splitScalar(u8, body, ',');
    const from = parts.next().?;
    const to = parts.next();
    if (parts.next() != null or !allDigits(from)) return null;
    if (to) |t| {
        if (std.mem.eql(u8, t, "$")) return try std.fmt.allocPrint(arena, "{s}-", .{from});
        if (!allDigits(t)) return null;
        return try std.fmt.allocPrint(arena, "{s}-{s}", .{ from, t });
    }
    return from;
}

/// A `sed -n` script that only prints: addresses (line numbers, `$`,
/// `/regex/`, `+N`, `!`) and `p`, nothing that writes (`w`), runs (`e`), or
/// edits.
fn printsOnly(script: []const u8) bool {
    var printed = false;
    var i: usize = 0;
    while (i < script.len) : (i += 1) {
        const c = script[i];
        if (c == '/') {
            i += 1;
            while (i < script.len and script[i] != '/') : (i += 1) {
                if (script[i] == '\\') i += 1;
            }
            if (i >= script.len) return false;
        } else if (c == 'p') {
            printed = true;
        } else if (!(std.ascii.isDigit(c) or c == ',' or c == '$' or c == ';' or c == ' ' or c == '+' or c == '!')) {
            return false;
        }
    }
    return printed;
}

/// A step a read can pipe through without touching files: it only shapes
/// what it is given (no file operands, no in-place edits).
fn isFilter(step: Step) bool {
    if (step.redirect != null or step.heredoc != null) return false;
    const w = step.words;
    const name = std.fs.path.basename(w[0]);
    var operands: usize = 0;
    var i: usize = 1;
    while (i < w.len) : (i += 1) {
        const arg = w[i];
        if (arg.len > 1 and arg[0] == '-') {
            if (std.mem.startsWith(u8, arg, "-i") or std.mem.eql(u8, arg, "-f") or std.mem.startsWith(u8, arg, "--file") or std.mem.eql(u8, arg, "-o")) return false;
            // A flag's value (`-n 40`, `-e pattern`, `-A 3`) is not a file.
            if (arg.len == 2 and i + 1 < w.len and std.mem.indexOfScalar(u8, "nceABCmkt", arg[1]) != null) i += 1;
            continue;
        }
        operands += 1;
    }
    const pattern_tools = [_][]const u8{ "grep", "rg", "sed" };
    for (pattern_tools) |tool| if (std.mem.eql(u8, name, tool)) return operands <= 1;
    const plain = [_][]const u8{ "head", "tail", "cat", "nl", "wc", "sort", "uniq", "cut" };
    for (plain) |tool| if (std.mem.eql(u8, name, tool)) return operands == 0;
    return false;
}

/// `python3 - <<'EOF'` with a script that only opens files: the paths are
/// the path-like string literals it assigns or passes first to a call
/// (`p = 'a.zig'`, `open('a.zig')`, `rep('a.zig', …)`). Writes make it a
/// write (or an edit, when it also reads).
fn pythonIntent(arena: std.mem.Allocator, step: Step) !?Found {
    const body = step.heredoc orelse return null;
    // Only `-` (read the script from stdin) and flags that change nothing
    // about what it touches (-I isolated, -u unbuffered, …).
    for (step.words[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-")) continue;
        if (arg.len < 2 or arg[0] != '-') return null;
        for (arg[1..]) |flag| if (std.mem.indexOfScalar(u8, "IuBEsS", flag) == null) return null;
    }
    for ([_][]const u8{ "subprocess", "os.system", "socket", "urllib", "requests", "rmtree", "remove(", "unlink(", "rename(", "replace(p", "exec(", "eval(", "shutil", "popen", "chmod" }) |risky| {
        if (std.mem.indexOf(u8, body, risky) != null) return null;
    }
    const writes = std.mem.indexOf(u8, body, ".write(") != null or std.mem.indexOf(u8, body, "write_text(") != null;
    const reads = std.mem.indexOf(u8, body, ".read()") != null or std.mem.indexOf(u8, body, "read_text(") != null or std.mem.indexOf(u8, body, "readlines(") != null;
    if (!writes and !reads) return null;
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c == '#') {
            i = std.mem.indexOfScalarPos(u8, body, i, '\n') orelse body.len;
            continue;
        }
        if (c != '\'' and c != '"') {
            i += 1;
            continue;
        }
        // Triple-quoted text is data (replacement code), never a path.
        if (i + 2 < body.len and body[i + 1] == c and body[i + 2] == c) {
            const close = [3]u8{ c, c, c };
            const end = std.mem.indexOfPos(u8, body, i + 3, &close) orelse return null;
            i = end + 3;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, body, i + 1, c) orelse return null;
        const literal = body[i + 1 .. end];
        const before = std.mem.trimEnd(u8, body[0..i], " \t");
        const assigned = before.len > 0 and before[before.len - 1] == '=' and (before.len < 2 or before[before.len - 2] != '=');
        const first_arg = before.len > 0 and before[before.len - 1] == '(' and (i == 0 or body[i - 1] != 'f');
        if ((assigned or first_arg) and looksLikePath(literal)) {
            for (paths.items) |seen| {
                if (std.mem.eql(u8, seen, literal)) break;
            } else try paths.append(arena, literal);
        }
        i = end + 1;
    }
    if (paths.items.len == 0) return null;
    return .{ .kind = if (writes and reads) .edit else if (writes) .write else .read, .paths = paths.items };
}

fn looksLikePath(text: []const u8) bool {
    if (text.len == 0 or text.len > 300 or text[0] == '-') return false;
    for (text) |c| if (c == ' ' or c == '\n' or c == '\t' or c == '\\' or c == '{' or c == '%') return false;
    const base = std.fs.path.basename(text);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return false;
    return dot > 0 and dot + 1 < base.len and base.len - dot <= 9;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn one(arena: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, 1);
    out[0] = path;
    return out;
}

/// Splits a command into simple commands: words with quotes removed, stdout
/// redirections, and heredoc bodies. Anything it does not understand (pipes,
/// `$(…)`, backgrounding, other redirections) sets `failed`.
const Lexer = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    at: usize = 0,
    failed: bool = false,
    preview: bool = false,

    fn step(self: *Lexer) !?Step {
        if (self.failed) return null;
        var words: std.ArrayList([]const u8) = .empty;
        var out: Step = .{ .words = &.{} };
        var delimiter: ?[]const u8 = null;
        self.skipBlanks();
        out.start = self.at;
        out.end = self.at;
        while (true) {
            self.skipBlanks();
            if (self.at >= self.src.len) break;
            const c = self.src[self.at];
            if (c == '\n' or c == ';') {
                self.at += 1;
                break;
            }
            if (std.mem.startsWith(u8, self.src[self.at..], "&&")) {
                self.at += 2;
                break;
            }
            if (c == '|') {
                if (std.mem.startsWith(u8, self.src[self.at..], "||") or std.mem.startsWith(u8, self.src[self.at..], "|&")) return self.fail();
                self.at += 1;
                out.pipe = true;
                break;
            }
            if (c == '&' or c == '`' or c == '(' or c == ')') return self.fail();
            if (std.mem.startsWith(u8, self.src[self.at..], "2>&1")) {
                self.at += 4;
                out.end = self.at;
                continue;
            }
            if (std.mem.startsWith(u8, self.src[self.at..], "2>")) {
                self.at += 2;
                self.skipBlanks();
                const target = (try self.word()) orelse return self.fail();
                if (!std.mem.eql(u8, target, "/dev/null")) return self.fail();
                out.end = self.at;
                continue;
            }
            if (std.mem.startsWith(u8, self.src[self.at..], "<<")) {
                self.at += 2;
                if (self.at < self.src.len and self.src[self.at] == '-') self.at += 1;
                self.skipBlanks();
                delimiter = (try self.word()) orelse return self.fail();
                out.end = self.at;
                continue;
            }
            if (c == '<') return self.fail();
            if (c == '>') {
                const append = std.mem.startsWith(u8, self.src[self.at..], ">>");
                self.at += if (append) 2 else 1;
                self.skipBlanks();
                const target = (try self.word()) orelse return self.fail();
                if (out.redirect != null) return self.fail();
                out.redirect = .{ .path = target, .append = append };
                out.end = self.at;
                continue;
            }
            const w = (try self.word()) orelse return self.fail();
            try words.append(self.arena, w);
            out.end = self.at;
        }
        if (delimiter) |d| {
            // The body starts on the next line and ends at a line that is
            // exactly the delimiter; the command line must end before it.
            const line_end = std.mem.lastIndexOfScalar(u8, self.src[0..self.at], '\n') orelse return self.fail();
            if (line_end + 1 != self.at) return self.fail();
            var lines = std.mem.splitScalar(u8, self.src[self.at..], '\n');
            var consumed: usize = 0;
            while (lines.next()) |line| {
                if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), d)) {
                    out.heredoc = self.src[self.at .. self.at + consumed];
                    self.at += consumed + line.len;
                    if (self.at < self.src.len) self.at += 1;
                    break;
                }
                consumed += line.len + 1;
            } else return self.fail();
        }
        out.words = words.items;
        if (words.items.len == 0 and out.redirect == null and delimiter == null and self.at >= self.src.len) return null;
        return out;
    }

    fn fail(self: *Lexer) ?Step {
        self.failed = true;
        return null;
    }

    fn skipBlanks(self: *Lexer) void {
        while (self.at < self.src.len and (self.src[self.at] == ' ' or self.src[self.at] == '\t' or
            (self.src[self.at] == '\\' and self.at + 1 < self.src.len and self.src[self.at + 1] == '\n')))
        {
            self.at += if (self.src[self.at] == '\\') 2 else 1;
        }
    }

    /// One word, quotes removed; null when it hits an operator or `$`.
    fn word(self: *Lexer) !?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var any = false;
        while (self.at < self.src.len) {
            const c = self.src[self.at];
            switch (c) {
                ' ', '\t', '\n', ';', '|', '&', '<', '>', '(', ')' => break,
                '$' => {
                    if (!self.preview or std.mem.startsWith(u8, self.src[self.at..], "$(")) return null;
                    try out.append(self.arena, c);
                    self.at += 1;
                },
                '`' => return null,
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, self.src, self.at + 1, '\'') orelse return null;
                    try out.appendSlice(self.arena, self.src[self.at + 1 .. end]);
                    self.at = end + 1;
                },
                '"' => {
                    self.at += 1;
                    while (self.at < self.src.len and self.src[self.at] != '"') : (self.at += 1) {
                        const ch = self.src[self.at];
                        if (ch == '`' or (ch == '$' and (!self.preview or std.mem.startsWith(u8, self.src[self.at..], "$(")))) return null;
                        if (ch == '\\') {
                            if (!self.preview or self.at + 1 >= self.src.len) return null;
                            if (std.mem.indexOfScalar(u8, "\\\"$`", self.src[self.at + 1]) != null) self.at += 1;
                        }
                        try out.append(self.arena, self.src[self.at]);
                    }
                    if (self.at >= self.src.len) return null;
                    self.at += 1;
                },
                '\\' => {
                    if (self.at + 1 >= self.src.len) return null;
                    try out.append(self.arena, self.src[self.at + 1]);
                    self.at += 2;
                },
                else => {
                    try out.append(self.arena, c);
                    self.at += 1;
                },
            }
            any = true;
        }
        return if (any) out.items else null;
    }
};

/// Only presentation uses this pass. A launcher must have exactly one script
/// argument. Codex joins single- and double-quoted segments in that word.
pub fn previewCommand(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const render = @import("render.zig");
    var command = raw;
    if (render.shellPayload(raw)) |payload| {
        var shell = Lexer{ .arena = arena, .src = payload, .preview = true };
        const script = (try shell.word()) orelse return raw;
        if (shell.at != payload.len) return raw;
        command = script;
    }
    return skipSetup(arena, command);
}

/// An exit guard only stops the script if setup fails. Require a literal
/// status (or none) and a statement boundary before hiding the guard.
fn skipExitGuard(lex: *Lexer) bool {
    const start = lex.at + 2; // ||
    const end = std.mem.indexOfAnyPos(u8, lex.src, start, ";\n") orelse return false;
    var words = std.mem.tokenizeAny(u8, lex.src[start..end], " \t");
    const verb = words.next() orelse return false;
    if (!std.mem.eql(u8, verb, "exit") and !std.mem.eql(u8, verb, "return")) return false;
    if (words.next()) |status| if (!allDigits(status) or words.next() != null) return false;
    lex.at = end;
    return true;
}

/// Only literal option changes are setup. Positional parameters, option
/// listings, no-execute mode and dynamically selected flags stay visible.
fn setOptionsEnd(command: []const u8) ?usize {
    const end = std.mem.indexOfAny(u8, command, ";&|\n<>()") orelse command.len;
    var words = std.mem.tokenizeAny(u8, command[0..end], " \t");
    if (!std.mem.eql(u8, words.next() orelse return null, "set")) return null;
    var found = false;
    while (words.next()) |arg| {
        if (arg[0] == '#' and found) return std.mem.indexOfScalar(u8, command, '\n') orelse command.len;
        if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) return null;
        for (arg[1..], 1..) |flag, i| {
            if (flag == 'o' and i + 1 == arg.len) {
                const name = words.next() orelse return null;
                if (!std.mem.eql(u8, name, "pipefail") and !std.mem.eql(u8, name, "errexit") and
                    !std.mem.eql(u8, name, "nounset") and !std.mem.eql(u8, name, "xtrace")) return null;
            } else if (std.mem.indexOfScalar(u8, "eEuxv", flag) == null) return null;
        }
        found = true;
    }
    return if (found) end else null;
}

/// Git accepts repeated per-command configuration before its verb.
/// Fold complete literal pairs only when a subcommand follows them.
fn gitPreview(lex: *Lexer, start: usize) ![]const u8 {
    const raw = lex.src[start..];
    const executable = lex.src[start..lex.at];
    var configured = false;
    while (true) {
        lex.skipBlanks();
        const at = lex.at;
        if (!std.mem.startsWith(u8, lex.src[at..], "-c")) {
            if (!configured or at == lex.src.len or !std.ascii.isAlphabetic(lex.src[at])) return raw;
            return std.mem.concat(lex.arena, u8, &.{ executable, " ", lex.src[at..] });
        }
        const flag = (try lex.word()) orelse return raw;
        if (!std.mem.eql(u8, flag, "-c")) return raw;
        lex.skipBlanks();
        const setting = (try lex.word()) orelse return raw;
        if ((std.mem.indexOfScalar(u8, setting, '=') orelse return raw) == 0) return raw;
        configured = true;
    }
}

/// Skip only complete, simple setup steps before another command. Dynamic
/// execution, redirects and conditional fallbacks stay visible.
fn skipSetup(arena: std.mem.Allocator, command: []const u8) ![]const u8 {
    const render = @import("render.zig");
    var lex = Lexer{ .arena = arena, .src = command, .preview = true };
    var start: usize = 0;
    while (true) {
        lex.skipBlanks();
        if (lex.at == command.len) break;
        if (command[lex.at] == '#' or command[lex.at] == '\n') {
            const newline = std.mem.indexOfScalarPos(u8, command, lex.at, '\n') orelse break;
            lex.at = newline + 1;
            continue;
        }
        const at = lex.at;
        const word = (try lex.word()) orelse break;
        if (std.mem.eql(u8, std.fs.path.basename(word), "git")) return gitPreview(&lex, at);
        if (std.mem.eql(u8, word, "set")) {
            lex.at = at + (setOptionsEnd(command[at..]) orelse return command[at..]);
        } else if (std.mem.eql(u8, word, "cd")) {
            lex.skipBlanks();
            _ = (try lex.word()) orelse break;
        } else if (std.mem.eql(u8, word, "export")) {
            var count: usize = 0;
            while (true) {
                lex.skipBlanks();
                const arg = (try lex.word()) orelse break;
                if (!render.isShellAssignment(arg)) return command[start..];
                count += 1;
            }
            if (count == 0) break;
        } else if (render.isShellAssignment(word)) {
            lex.skipBlanks();
            if (lex.at < command.len and std.mem.indexOfScalar(u8, ";&|\n<>()", command[lex.at]) == null) continue;
        } else return command[at..];
        lex.skipBlanks();
        if (lex.at == command.len) break;
        if (std.mem.startsWith(u8, command[lex.at..], "||") and !skipExitGuard(&lex)) break;
        if (std.mem.startsWith(u8, command[lex.at..], "&&")) {
            lex.at += 2;
        } else if (command[lex.at] == ';' or command[lex.at] == '\n') {
            lex.at += 1;
        } else break;
        lex.skipBlanks();
        if (lex.at >= command.len) break;
        start = lex.at;
    }
    return command[start..];
}

/// Only a shell reading standard input treats a heredoc as commands. In
/// particular, the input to "bash -c ...", a script file or cat is data.
fn readsShellInput(invocation: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, invocation, " \t");
    const shell = words.next() orelse return true; // ssh host <<EOF
    if (!@import("render.zig").isShellLauncher(shell)) return false;
    while (words.next()) |arg| {
        if (arg[0] != '-') return false;
        for (arg[1..]) |flag| if (std.mem.indexOfScalar(u8, "seEuxvl", flag) == null) return false;
    }
    return true;
}

/// Excerpt the script, without evaluating it or treating helper definitions
/// and nested data as commands. Keep the work bounded on the live path.
pub fn scriptPreview(arena: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    var in_function = false;
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (in_function) {
            if (std.mem.eql(u8, line, "}")) in_function = false;
            continue;
        }
        if (std.mem.endsWith(u8, line, "{") and (std.mem.indexOf(u8, line, "()") != null or
            std.mem.startsWith(u8, line, "function ")))
        {
            in_function = true;
            continue;
        }
        // Never continue into a nested heredoc or a multiline argument.
        const last = std.mem.indexOf(u8, line, "<<") != null or std.mem.endsWith(u8, line, "\\");
        line = try skipSetup(arena, line);
        if (!last and setOptionsEnd(line) == line.len) continue;
        const first = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len];
        const simple_cd = std.mem.eql(u8, first, "cd") and std.mem.indexOfAny(u8, line, ";&|<>") == null;
        if (first.len == 0 or std.mem.eql(u8, first, "export") or simple_cd or
            @import("render.zig").isShellAssignment(first))
        {
            if (last) break;
            continue;
        }
        parts[count] = line;
        count += 1;
        if (last or count == parts.len) break;
    }
    if (count == 0) return null;
    const excerpt = try std.mem.join(arena, " · ", parts[0..count]);
    return if (std.mem.trim(u8, lines.rest(), " \t\r\n").len != 0)
        try std.mem.concat(arena, u8, &.{ excerpt, " …" })
    else
        excerpt;
}

fn sshDetail(arena: std.mem.Allocator, step: Step) !?[]const u8 {
    const words = step.words;
    var stdin = step.heredoc;
    var i: usize = 1;
    while (i < words.len and std.mem.startsWith(u8, words[i], "-")) : (i += 1) {
        const option = words[i];
        if (std.mem.eql(u8, option, "--")) {
            i += 1;
            break;
        }
        for (option[1..], 1..) |flag, pos| {
            if (std.mem.indexOfScalar(u8, "BbcDEeFIiJLlmOoPpQRSWw", flag) != null) {
                if (pos + 1 == option.len) i += 1;
                break;
            }
            if (flag == 'n' or flag == 'f' or flag == 'N' or flag == 's') stdin = null;
            if (std.mem.indexOfScalar(u8, "46AaCfGgKkMNnqsTtVvXxYy", flag) == null) return null;
        }
    }
    if (i >= words.len) return null;
    const host = words[i];
    const raw = if (i + 2 == words.len) words[i + 1] else try std.mem.join(arena, " ", words[i + 1 ..]);
    const remote = try skipSetup(arena, raw);
    if (stdin) |body| {
        if (readsShellInput(remote)) {
            if (try scriptPreview(arena, body)) |summary|
                return try std.fmt.allocPrint(arena, "{s} · {s}", .{ host, summary });
        }
    }
    if (remote.len == 0) return host;
    return try std.fmt.allocPrint(arena, "{s} · {s}", .{ host, try remotePreview(arena, remote) });
}

fn searchDetail(arena: std.mem.Allocator, words: []const []const u8) !?[]const u8 {
    // Preserve flags that affect the meaning of the search, and avoid
    // confusing an option's operand with the pattern.
    var i: usize = 1;
    if (std.mem.eql(u8, words[i], "-n")) i += 1;
    if (i == words.len or std.mem.startsWith(u8, words[i], "-")) return null;
    return try std.mem.join(arena, " ", words[i..]);
}

/// Keep the remote program visible. For long psql invocations (including
/// inline scripts), excerpt the relation from the literal SQL when present.
/// This is a text preview, never a classification of a query as read-only.
fn remotePreview(arena: std.mem.Allocator, remote: []const u8) ![]const u8 {
    const line = firstLine(remote);
    const psql = std.mem.indexOf(u8, remote, "psql") orelse return line;
    const first = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len];
    const prefix: []const u8 = if (psql == 0) "" else if (@import("render.zig").isShellAssignment(first)) "… " else try std.fmt.allocPrint(arena, "{s} … ", .{first});
    var words = std.mem.tokenizeAny(u8, remote[psql..], " \t\r\n;'\"\\()");
    var verb: ?[]const u8 = null;
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "select") or std.ascii.eqlIgnoreCase(word, "delete")) verb = word;
        if (verb == null or !std.ascii.eqlIgnoreCase(word, "from")) continue;
        const table = words.next() orelse break;
        for (table) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.') return line;
        return try std.fmt.allocPrint(arena, "{s}psql … {s} … {s} {s} …", .{ prefix, verb.?, word, table });
    }
    return line;
}
