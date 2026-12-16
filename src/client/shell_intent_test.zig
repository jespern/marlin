//! Unit tests for shell_intent.zig: which Bash calls are only file reads or
//! changes, from commands agents really send.
const std = @import("std");
const shell_intent = @import("shell_intent.zig");

test {
    std.testing.refAllDecls(shell_intent);
}

fn expectIntent(command: []const u8, kind: ?shell_intent.Kind, paths: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try shell_intent.classify(arena.allocator(), command);
    if (kind == null) {
        if (got != null) {
            std.debug.print("expected Bash, got {t} for: {s}\n", .{ got.?.kind, command });
            return error.TestUnexpectedResult;
        }
        return;
    }
    const intent = got orelse {
        std.debug.print("expected {t}, got Bash for: {s}\n", .{ kind.?, command });
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(kind.?, intent.kind);
    try std.testing.expectEqual(paths.len, intent.paths.len);
    for (paths, intent.paths) |want, have| try std.testing.expectEqualStrings(want, have);
}

test "reads: line ranges, cat, head and tail, also several and after a cd" {
    try expectIntent("sed -n 1,80p src/client/voice.zig", .read, &.{"src/client/voice.zig"});
    try expectIntent("sed -n '2370,2520p' src/client/layout.zig; sed -n 1,10p src/main.zig", .read, &.{ "src/client/layout.zig", "src/main.zig" });
    try expectIntent("cd /Users/j/Work/marlin && sed -n 590,640p src/client/render.zig", .read, &.{"/Users/j/Work/marlin/src/client/render.zig"});
    try expectIntent("cat ~/.config/marlin/config.toml", .read, &.{"~/.config/marlin/config.toml"});
    try expectIntent("head -n 40 README.md\ntail -20 docs/USING.md 2>/dev/null", .read, &.{ "README.md", "docs/USING.md" });
}

test "sed reads: pattern ranges, echo separators, and pipes through filters" {
    try expectIntent("sed -n '/^pub fn layoutLines(/,/^}/p' src/client/layout.zig", .read, &.{"src/client/layout.zig"});
    try expectIntent("sed -n '/a\\/b/,+3p;10p' x.zig", .read, &.{"x.zig"});
    try expectIntent("sed -n 225,260p src/daemon/context.zig; echo ----; sed -n 600,680p src/daemon/loop.zig", .read, &.{ "src/daemon/context.zig", "src/daemon/loop.zig" });
    try expectIntent("sed -n 8780,8840p src/terminal/PageList.zig | rg -v '^\\s*$'", .read, &.{"src/terminal/PageList.zig"});
    try expectIntent("sed -n 1,30p src/styles/tokens.css | grep -n -e x | head -4", .read, &.{"src/styles/tokens.css"});
    try expectIntent("cat src/x.zig | wc -l", .read, &.{"src/x.zig"});
    try expectIntent("cat -n src/x.zig | sed -n 10,20p", .read, &.{"src/x.zig"});
    try expectIntent("sed -n 40,44p docs/a.md | cut -c1-400", .read, &.{"docs/a.md"});
    try expectIntent("python3 -I - <<'EOF'\np='a.zig'\ns=open(p).read()\nEOF", .read, &.{"a.zig"});
}

test "changes: sed -i, cat > file, and python scripts that rewrite a file" {
    try expectIntent("sed -i '' 's/errdefer out/defer out/' src/core/config.zig", .edit, &.{"src/core/config.zig"});
    try expectIntent("sed -i 's/a/b/' x.txt y.txt", .edit, &.{ "x.txt", "y.txt" });
    try expectIntent("cat > src/daemon/voice_host_test.zig <<'EOF'\nconst std = @import(\"std\");\nEOF", .write, &.{"src/daemon/voice_host_test.zig"});
    try expectIntent("cat >> notes.md <<EOF\nmore\nEOF\n", .edit, &.{"notes.md"});
    // The rep() pattern: the paths are first arguments; text inside the
    // triple-quoted replacements (other file names, code) is not.
    try expectIntent(
        \\cd /Users/j/Work/marlin && python3 - <<'EOF'
        \\def rep(p, old, new):
        \\    s=open(p).read(); assert s.count(old)==1, (p, old[:60]); open(p,'w').write(s.replace(old,new))
        \\rep('src/client/tui.zig', '''const voice = @import("voice.zig");''', '''const voice = @import("../core/voice.zig");''')
        \\rep('src/client/keys.zig', """x = 'a.zig'""", """x = 'b.zig'""")
        \\EOF
    , .edit, &.{ "/Users/j/Work/marlin/src/client/tui.zig", "/Users/j/Work/marlin/src/client/keys.zig" });
    try expectIntent(
        \\python3 - <<'EOF'
        \\p='src/client/attach.zig'
        \\s=open(p).read()
        \\print(s.count('remote'))
        \\EOF
    , .read, &.{"src/client/attach.zig"});
    try expectIntent(
        \\python3 - <<'EOF'
        \\import os
        \\p=os.path.expanduser('~/.config/marlin/config.toml')
        \\open(p,'a').write('[voice]\\n')
        \\open('out.txt','w').write('x')
        \\EOF
    , .write, &.{ "~/.config/marlin/config.toml", "out.txt" });
}

test "anything else in the command keeps it a Bash call" {
    for ([_][]const u8{
        "sed -n 1,5p src/x.zig && zig build test",
        // A filter given files of its own searches them; tee writes; sh runs.
        "sed -n 1,5p src/x.zig | rg x src",
        "sed -n 1,5p src/x.zig | tee out.txt",
        "sed -n 1,5p src/x.zig | sh",
        "sed -n 1,5p src/x.zig | head > out.txt",
        "sed -n 1,5p src/x.zig || true",
        "sed -i '' 's/a/b/' x.zig | head",
        "sed -n '/x/w out.txt' src/x.zig",
        "sed -n '1e date' src/x.zig",
        "echo ---",
        "sed -n 1,5p src/x.zig |",
        "python3 - <<'EOF'\np='a.zig'\nopen(p,'w').write('x')\nEOF\nzig build",
        "python3 - <<'EOF'\nimport subprocess\np='a.zig'\nopen(p).read()\nEOF",
        "python3 -c 'print(1)'",
        "python3 -m http.server - <<'EOF'\nopen('a.zig').read()\nEOF",
        "rg -n x src",
        "cat > notes.md",
        "echo hi > notes.md",
        "tail -f daemon.log",
        "sed '/x/p' src/x.zig",
        "sed -n 1,5p $FILE",
        "cat $(ls *.zig)",
        "sed -n 1,5p f 2>err.log",
        "cd /tmp",
        "> notes.md",
        "python3 - <<'EOF'\nprint('hello')\nEOF",
    }) |command| try expectIntent(command, null, &.{});
}

test "describe: each step as what it did, with the lines a read chose" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = (try shell_intent.describe(a,
        \\cd /w && sed -n 2370,2520p src/layout.zig; echo ----; head -n 40 README.md | rg -v x
        \\tail -20 log.txt; tail -n +5 b.txt; sed -n '/^fn x/,/^}/p' c.zig
        \\python3 - <<'EOF'
        \\p='src/tui.zig'
        \\s=open(p).read(); open(p,'w').write(s)
        \\EOF
        \\zig build test 2>&1 | tail -3
    )).?;
    const Want = struct { kind: ?shell_intent.Kind, path: []const u8 = "", range: ?[]const u8 = null, text: []const u8 = "" };
    const want = [_]Want{
        .{ .kind = .read, .path = "/w/src/layout.zig", .range = "2370-2520" },
        .{ .kind = .read, .path = "/w/README.md", .range = "1-40", .text = "rg -v x" },
        .{ .kind = .read, .path = "/w/log.txt", .range = "last 20" },
        .{ .kind = .read, .path = "/w/b.txt", .range = "5-" },
        .{ .kind = .read, .path = "/w/c.zig" },
        .{ .kind = .edit, .path = "/w/src/tui.zig" },
        .{ .kind = null, .text = "zig build test 2>&1 | tail -3" },
    };
    try std.testing.expectEqual(want.len, actions.len);
    for (want, actions) |w, got| {
        try std.testing.expectEqual(w.kind, got.kind);
        if (w.kind != null) try std.testing.expectEqualStrings(w.path, got.paths[0]);
        if (w.range) |r| try std.testing.expectEqualStrings(r, got.range.?) else try std.testing.expect(got.range == null);
        try std.testing.expectEqualStrings(w.text, got.text);
    }
    // Beyond the lexer: no description, the command shows as typed.
    try std.testing.expect(try shell_intent.describe(a, "sed -n 1,5p $(ls *.zig)") == null);
    try std.testing.expect(try shell_intent.describe(a, "make || make clean") == null);
}

test "shell previews fold exit guards only before a subsequent operation" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "cd /work || exit 1; export A=b PATH=$PWD/bin:$PATH; make check",
        "cd '/path with spaces'||exit;make check",
        "cd /work || return 2\nexport A=b\nmake check",
        "export A=b || exit 1; cd /work && make check",
    }) |command| try std.testing.expectEqualStrings("make check", try shell_intent.previewCommand(arena, command));
    for ([_][]const u8{
        "cd /work || exit 1",
        "cd /work || exit 1; ",
        "cd /work || exit 1 && make check",
        "cd /work || recover; make check",
        "cd /work || exit $(cleanup); make check",
        "cd /work || exit 1 > log; make check",
        "cd /work || exitLater; make check",
        "cd /work || exit 1 extra; make check",
    }) |command| try std.testing.expectEqualStrings(command, try shell_intent.previewCommand(arena, command));
}

test "preview skips shell options before work but retains positional arguments, output and control flow" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        "set -e\nmake check",
        "export CI=yes\nset -euo pipefail\nexport PATH=/bin:$PATH\nmake check",
        "set -o errexit -o nounset && cd /work || exit 1; make check",
        "#!/usr/bin/env bash\nset -Eeuxo pipefail  # strict\n\n# build\nmake check",
        "set +e; set -o pipefail; make check",
    }) |command| try std.testing.expectEqualStrings("make check", try shell_intent.previewCommand(arena, command));
    for ([_][]const u8{
        "set -e",
        "set -e\n",
        "set -o; make check",
        "set -n; make check",
        "set -- file; make check",
        "set -e positional; make check",
        "set -e || recover; make check",
        "set -e > log; make check",
        "set -o $(pick); make check",
    }) |command| try std.testing.expectEqualStrings(command, try shell_intent.previewCommand(arena, command));
}
