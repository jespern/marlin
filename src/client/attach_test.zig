//! Unit tests for attach.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in attach.zig.

const std = @import("std");
const Io = std.Io;
const proto = @import("../core/proto.zig");

const attach = @import("attach.zig");
const ConnectCancel = attach.ConnectCancel;
const connect = attach.connect;
const handshake = attach.handshake;
const spawnChildConn = attach.spawnChildConn;

test {
    std.testing.refAllDecls(attach);
}

test "child transport inherits the foreground process group for ssh prompts" {
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), attach.child_pgid);
}

test "SSH resolves pipe liveness and reconnect authentication options" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    for ([_]bool{ false, true }) |reconnecting| {
        const pipe_argv = attach.remoteArgv("marlin-fixture.invalid", reconnecting);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        // -G evaluates the real SSH configuration without making a connection.
        try argv.appendSlice(gpa, &.{ "ssh", "-G", "-F", "/dev/null" });
        try argv.appendSlice(gpa, pipe_argv[1..]);
        const result = std.process.run(gpa, threaded.io(), .{ .argv = argv.items }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        for ([_][]const u8{ "serveraliveinterval 5\n", "serveralivecountmax 3\n", "connecttimeout 10\n", "requesttty false\n" }) |setting|
            try std.testing.expect(std.mem.indexOf(u8, result.stdout, setting) != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, if (reconnecting) "batchmode yes\n" else "batchmode no\n") != null);
    }
    try std.testing.expect(attach.isRetryableReconnectError(error.EndOfStream));
    try std.testing.expect(attach.isRetryableReconnectError(error.DaemonHandshakeTimedOut));
    try std.testing.expect(attach.isRetryableReconnectError(error.ReadFailed));
    try std.testing.expect(attach.isRetryableReconnectError(error.WriteFailed));
    try std.testing.expect(!attach.isRetryableReconnectError(error.DaemonError));
    try std.testing.expect(!attach.isRetryableReconnectError(error.ConnectCanceled));
}

fn stub(io: Io, path: [:0]const u8, label: []const u8) !void {
    var buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "#!/bin/sh\necho {s} \"$@\"\n", .{label});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(path, 0o700));
}

fn runShell(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, argv: []const []const u8) !?[]u8 {
    const result = std.process.run(gpa, io, .{ .argv = argv, .environ_map = env }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(result.stderr);
    return result.stdout;
}

// Regression: over ssh, `sh -lc 'exec marlin _pipe'` found a stale Homebrew
// marlin before the ~/.local/bin one the daemon ran from, so a remote reboot
// restarted the wrong daemon and !rb refused to rebuild ("package install").
test "remote commands prefer the ~/.local/bin marlin over another on PATH, in any login shell" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-remote-lookup");
    defer temp.deinit();

    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{temp.path});
    defer gpa.free(home);
    const home_bin = try std.fmt.allocPrint(gpa, "{s}/.local/bin", .{home});
    defer gpa.free(home_bin);
    const other_bin = try std.fmt.allocPrint(gpa, "{s}/other", .{temp.path});
    defer gpa.free(other_bin);
    try Io.Dir.cwd().createDirPath(io, home_bin);
    try Io.Dir.cwd().createDirPath(io, other_bin);
    const other = try std.fmt.allocPrintSentinel(gpa, "{s}/marlin", .{other_bin}, 0);
    defer gpa.free(other);
    try stub(io, other, "other");

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home);
    const path_env = try std.fmt.allocPrint(gpa, "{s}:/usr/bin:/bin", .{other_bin});
    defer gpa.free(path_env);
    try env.put("PATH", path_env);

    // No ~/.local/bin marlin: the PATH one. A plain `sh -c` keeps the test's
    // PATH (a login shell would put the host's own installs first).
    const lookup = "sh -c '" ++ attach.remote_lookup ++ "version'";
    if (try runShell(gpa, io, &env, &.{ "/bin/sh", "-c", lookup })) |out| {
        defer gpa.free(out);
        try std.testing.expectEqualStrings("other version\n", out);
    }

    const installed = try std.fmt.allocPrintSentinel(gpa, "{s}/marlin", .{home_bin}, 0);
    defer gpa.free(installed);
    try stub(io, installed, "installed");
    // The real commands, as each remote shell receives them from ssh.
    var exe_buf: [256]u8 = undefined;
    const exe = try std.fmt.bufPrint(&exe_buf, "{s}/checkout/zig-out/bin/marlin", .{temp.path});
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(exe).?);
    const exe_z = try gpa.dupeSentinel(u8, exe, 0);
    defer gpa.free(exe_z);
    try stub(io, exe_z, "daemon");
    const rebuild = try attach.remoteRebuildCommand(gpa, exe);
    defer gpa.free(rebuild);
    const fallback = try attach.remoteRebuildCommand(gpa, "");
    defer gpa.free(fallback);
    var shells_run: usize = 0;
    for ([_][]const u8{ "/bin/sh", "/bin/bash", "/bin/zsh", "/opt/homebrew/bin/fish", "/usr/bin/fish" }) |shell| {
        const cases = [_]struct { command: []const u8, want: []const u8 }{
            .{ .command = attach.remote_pipe_command, .want = "installed _pipe\n" },
            .{ .command = fallback, .want = "installed _rebuild\n" },
            .{ .command = rebuild, .want = "daemon _rebuild\n" },
        };
        for (cases) |case| {
            const out = (try runShell(gpa, io, &env, &.{ shell, "-c", case.command })) orelse break;
            defer gpa.free(out);
            try std.testing.expectEqualStrings(case.want, out);
        } else shells_run += 1;
    }
    try std.testing.expect(shells_run > 0);
}

test "!rb rebuilds the daemon's own checkout unless its path needs quoting" {
    const gpa = std.testing.allocator;
    const plain = try attach.remoteRebuildCommand(gpa, "/Users/j/Work/marlin/zig-out/bin/marlin");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("sh -lc 'exec /Users/j/Work/marlin/zig-out/bin/marlin _rebuild'", plain);
    const lookup = "sh -lc '" ++ attach.remote_lookup ++ "_rebuild'";
    for ([_][]const u8{ "", "zig-out/bin/marlin", "/Users/j/My Work/marlin", "/x/it's/marlin", "/x/$(id)/marlin" }) |exe| {
        const command = try attach.remoteRebuildCommand(gpa, exe);
        defer gpa.free(command);
        try std.testing.expectEqualStrings(lookup, command);
    }
}

const FlakyHelloServer = struct {
    io: Io,
    server: *Io.net.Server,
    failed: std.atomic.Value(bool) = .init(false),

    fn readHello(self: *FlakyHelloServer, stream: Io.net.Stream) !void {
        var rbuf: [4096]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(stream, self.io, &rbuf);
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (!std.mem.startsWith(u8, line, "{\"hello\":")) return error.BadHello;
    }

    fn serve(self: *FlakyHelloServer) !void {
        {
            var first = try self.server.accept(self.io);
            defer first.close(self.io);
            try self.readHello(first);
        }

        var second = try self.server.accept(self.io);
        defer second.close(self.io);
        try self.readHello(second);
        var wbuf: [1024]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(second, self.io, &wbuf);
        try writer.interface.writeAll(
            "{\"hello_ok\":{\"proto_version\":2,\"daemon_version\":\"test\",\"network_filtering\":true}}\n",
        );
        try writer.interface.flush();
    }

    fn run(self: *FlakyHelloServer) void {
        self.serve() catch self.failed.store(true, .release);
    }
};

const SilentHelloServer = struct {
    io: Io,
    server: *Io.net.Server,
    failed: std.atomic.Value(bool) = .init(false),

    fn serve(self: *SilentHelloServer) !void {
        var stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var reader = Io.net.Stream.Reader.init(stream, self.io, &rbuf);
        _ = try reader.interface.takeDelimiterInclusive('\n');
        // Deliberately never send hello_ok. The client's absolute handshake
        // deadline shuts down both directions and releases this read.
        _ = reader.interface.takeDelimiterInclusive('\n') catch return;
        return error.UnexpectedSecondMessage;
    }

    fn run(self: *SilentHelloServer) void {
        self.serve() catch self.failed.store(true, .release);
    }
};

test "connect retries when a dying daemon closes during hello" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-attach");
    defer temp.deinit();
    const socket_path = try std.fs.path.join(gpa, &.{ temp.path, "daemon.sock" });
    defer gpa.free(socket_path);

    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("MARLIN_SOCKET", socket_path);

    const ua = try Io.net.UnixAddress.init(socket_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);
    var flaky = FlakyHelloServer{ .io = io, .server = &server };
    const thread = try std.Thread.spawn(.{}, FlakyHelloServer.run, .{&flaky});
    var joined = false;
    defer if (!joined) {
        if (ua.connect(io)) |wake| wake.close(io) else |_| {}
        thread.join();
    };

    const conn = try connect(gpa, io, &environ, "/unused/marlin");
    defer conn.deinit();
    thread.join();
    joined = true;

    try std.testing.expect(!flaky.failed.load(.acquire));
    try std.testing.expect(conn.network_filtering);
    try std.testing.expectEqual(@as(u64, 0), conn.daemon_pid);
    try std.testing.expectEqualStrings("", conn.daemonExe());
    try std.testing.expectEqualStrings("", conn.hostname());
}

test "child transport handshakes over subprocess stdio" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // A fake `_pipe`: consume the hello line, answer hello_ok, then swallow
    // everything until stdin EOF (which deinit provides by closing it).
    const conn = try spawnChildConn(gpa, io, &.{
        "/bin/sh",
        "-c",
        "read line; printf '{\"hello_ok\":{\"proto_version\":2,\"daemon_version\":\"fake\",\"sandbox_available\":true,\"daemon_pid\":4242,\"daemon_exe\":\"/srv/marlin\",\"hostname\":\"buildbox.example.com\",\"daemon_started_at_ms\":123,\"daemon_exe_mtime_ms\":100}}\\n'; cat > /dev/null",
    });
    handshake(conn, 5_000, null) catch |err| {
        conn.deinit();
        return err;
    };
    defer conn.deinit();
    try std.testing.expect(conn.sandbox_available);
    try std.testing.expect(conn.transport == .child);
    try std.testing.expectEqual(@as(u64, 4242), conn.daemon_pid);
    try std.testing.expectEqualStrings("/srv/marlin", conn.daemonExe());
    try std.testing.expectEqualStrings("buildbox.example.com", conn.hostname());
    try std.testing.expectEqual(@as(i64, 123), conn.daemon_started_at_ms);
    try std.testing.expectEqual(@as(i64, 100), conn.daemon_exe_mtime_ms);
}

test "handshake cancellation interrupts a blocked child transport" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const conn = try spawnChildConn(gpa, io, &.{ "/bin/sh", "-c", "read line; sleep 30" });
    var cancel = ConnectCancel{};
    const CancelJob = struct {
        io: Io,
        cancel: *ConnectCancel,

        fn run(job: *@This()) void {
            job.io.sleep(.fromMilliseconds(100), .awake) catch {};
            job.cancel.cancel();
        }
    };
    var job = CancelJob{ .io = io, .cancel = &cancel };
    const thread = try std.Thread.spawn(.{}, CancelJob.run, .{&job});
    defer thread.join();

    try std.testing.expectError(error.ConnectCanceled, handshake(conn, 5_000, &cancel));
    conn.deinit();
}

test "connect times out when an accepted socket never completes hello" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var temp = try @import("../testing/temp_dir.zig").Dir.initFromProcess(gpa, io, "marlin-attach-timeout");
    defer temp.deinit();
    const socket_path = try std.fs.path.join(gpa, &.{ temp.path, "daemon.sock" });
    defer gpa.free(socket_path);

    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("MARLIN_SOCKET", socket_path);

    const ua = try Io.net.UnixAddress.init(socket_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);
    var silent = SilentHelloServer{ .io = io, .server = &server };
    const thread = try std.Thread.spawn(.{}, SilentHelloServer.run, .{&silent});
    defer thread.join();

    try std.testing.expectError(
        error.DaemonHandshakeTimedOut,
        connect(gpa, io, &environ, "/unused/marlin"),
    );
    try std.testing.expect(!silent.failed.load(.acquire));
}

fn stopFixture(script: []const u8, command: proto.ClientMsg, expected: ?anyerror) !void {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const conn = try spawnChildConn(gpa, threaded.io(), &.{ "/bin/sh", "-c", script });
    defer conn.deinit();
    const result = attach.requestStop(conn, command, 200);
    if (expected) |err| {
        try std.testing.expectError(err, result);
    } else try result;
}

test "reboot requires acknowledgement before disconnect" {
    try stopFixture("read line; exit 0", .{ .reboot = .{} }, error.EndOfStream);
    try stopFixture("read line; printf '{\"ok\":{}}\\n'", .{ .reboot = .{} }, null);
}

test "shutdown acknowledgement without disconnect times out" {
    try stopFixture("read line; printf '{\"ok\":{}}\\n'; sleep 30", .{ .shutdown = .{} }, error.DaemonStopTimedOut);
    try stopFixture("read line; read again", .{ .shutdown = .{} }, error.DaemonStopTimedOut);
    try stopFixture("read line; printf '{\"ok\":{}}\\n'", .{ .shutdown = .{} }, null);
}

test "remote stop closes its command stream after acknowledgement" {
    try stopFixture("read line; printf '{\"ok\":{}}\\n'; read again", .{ .reboot = .{} }, null);
}

test "spawnRemoteRebuild places -- before host and rejects option-shaped hosts" {
    const argv = attach.remoteRebuildArgv("victory.local", "sh -lc 'exec /bin/marlin _rebuild'");
    try std.testing.expectEqualStrings("--", argv[6]);
    try std.testing.expectEqualStrings("victory.local", argv[7]);

    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    try std.testing.expectError(
        error.InvalidRemoteHost,
        attach.spawnRemoteRebuild(std.testing.allocator, threaded.io(), "-oProxyCommand=id", "/bin/marlin"),
    );
}

test "remote TUI sends lookup before hello_ok and preserves the buffered reply" {
    const gpa = std.testing.allocator;
    const hello = try proto.encode(gpa, proto.DaemonMsg{ .hello_ok = .{ .proto_version = proto.proto_version, .daemon_version = "fake" } });
    defer gpa.free(hello);
    const result = try proto.encode(gpa, proto.DaemonMsg{ .session_list_result = .{ .sessions = &.{}, .known_ids = &.{17} } });
    defer gpa.free(result);
    const list_request: @FieldType(proto.ClientMsg, "session_list") = .{
        .include_archived = true,
        .lookup = "@17",
        .tui_attach = .{ .tail_limit = 96, .prompt_history_limit = 20 },
    };
    const request = try proto.encode(gpa, proto.ClientMsg{ .session_list = list_request });
    defer gpa.free(request);
    // Withhold both responses until we have the exact second request.
    const conn = try spawnChildConn(gpa, std.testing.io, &.{
        "/bin/sh", "-c",
        \\IFS= read -r greeting && IFS= read -r lookup && [ "$lookup" = "$1" ] || exit 1
        \\printf '%s%s' "$2" "$3"
        \\cat >/dev/null
        ,
        "peer",    std.mem.trimEnd(u8, request, "\n"),
        hello,     result,
    });
    defer conn.deinit();
    try attach.handshakeWithRead(conn, 5_000, null, .{ .list = list_request });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = try conn.recvUntil(arena.allocator(), .session_list_result);
    try std.testing.expectEqualSlices(u64, &.{17}, list.known_ids.?);
    // An older daemon returns metadata alone. The regular sub is still due.
    try std.testing.expect(list.subscribed_sid == null);
}

test "remote reconnect sends bounded catch-up before hello_ok" {
    const gpa = std.testing.allocator;
    const sub: attach.Subscription = .{ .sid = 17, .from_seq = 93, .replay_limit = 96 };
    const request = try proto.encode(gpa, proto.ClientMsg{ .sub = sub });
    defer gpa.free(request);
    const watch = try proto.encode(gpa, proto.ClientMsg{ .session_watch = proto.TuiAttach.watch });
    defer gpa.free(watch);
    const hello = try proto.encode(gpa, proto.DaemonMsg{ .hello_ok = .{ .proto_version = proto.proto_version, .daemon_version = "fake" } });
    defer gpa.free(hello);
    const conn = try spawnChildConn(gpa, std.testing.io, &.{
        "/bin/sh", "-c",
        \\IFS= read -r greeting && IFS= read -r replay && [ "$replay" = "$1" ] || exit 1
        \\IFS= read -r watch && [ "$watch" = "$3" ] || exit 1
        \\printf '%s' "$2"
        \\cat >/dev/null
        ,
        "peer",    std.mem.trimEnd(u8, request, "\n"),
        hello,     std.mem.trimEnd(u8, watch, "\n"),
    });
    defer conn.deinit();
    try attach.handshakeWithRead(conn, 5_000, null, .{ .replay = sub });
    try std.testing.expect(conn.watching_sessions);
}
