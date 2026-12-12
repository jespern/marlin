//! Subcommand parsing and dispatch. No business logic lives here.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");

const attach = @import("client/attach.zig");
const cc_approve = @import("client/cc_approve.zig");
const keeper = @import("daemon/guest/keeper.zig");
const daemon = @import("daemon/daemon.zig");
const headless = @import("client/headless.zig");
const pipe = @import("client/pipe.zig");
const remote_rebuild = @import("client/remote_rebuild.zig");
const discover = @import("client/discover.zig");
const top = @import("client/top.zig");
const landlock = @import("daemon/landlock.zig");
const permissions = @import("daemon/permissions.zig");
const sandbox = @import("daemon/sandbox.zig");
const tui = @import("client/tui.zig");
const web = @import("client/web.zig");

pub const Command = enum {
    attach,
    daemon,
    run,
    ls,
    discover,
    top,
    search,
    inspect,
    watch,
    diagnostics,
    archive,
    unarchive,
    kill,
    compact,
    plugin,
    mcp,
    gc,
    reboot,
    shutdown,
    web,
    help,
    version,
    resolve_host,
    cc_approve,
    _keep,
    landlock_exec,
    sandbox_probe,
    _pipe,
    _web,
    _push,
    _rebuild,

    pub fn parse(word: []const u8) ?Command {
        for (std.meta.tags(Command)) |command| {
            if (std.mem.eql(u8, word, @tagName(command))) return command;
        }
        return null;
    }
};

pub fn dispatch(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    // `marlin --remote <host> [command …]` routes the entire invocation at
    // that host's daemon (Mode B). <host> is handed to ssh verbatim — ssh
    // config owns naming, keys, and jump hosts; marlin adds no host registry.
    // The host rides in MARLIN_REMOTE, which attach.connect reads, so
    // TUI/headless/web all work unchanged over ssh.
    var effective = args;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--remote")) {
        try environ.put(attach.remote_env, args[1]);
        effective = args[2..];
    }
    const explicit_attach = effective.len > 0;
    const cmd: Command = if (effective.len == 0)
        .attach
    else
        Command.parse(effective[0]) orelse .help;
    const rest = if (effective.len == 0) effective else effective[1..];

    switch (cmd) {
        .version => try stdoutPrint(io, "marlin {s}\n", .{build_options.version}),
        .resolve_host => return resolveHost(io, rest),
        // Internal permission bridge for delegated Claude Code sessions
        // (spawned via --mcp-config by the daemon); omitted from help.
        .cc_approve => return cc_approve.run(gpa, io, environ, self_exe, rest),
        // Internal keeper of one guest invocation (spawned by the daemon):
        // journals it and outlives a daemon restart; omitted from help.
        ._keep => return keeper.run(gpa, io, rest),
        // Internal Linux sandbox wrapper (spawned by the daemon's bash
        // adapter): applies a Landlock ruleset to itself, then execs.
        .landlock_exec => return landlock.run(gpa, io, rest),
        // Diagnostic: run the platform sandbox canary and report the verdict.
        .sandbox_probe => return sandboxProbe(gpa, io, environ),
        // Internal stdio↔daemon.sock bridge, the far end of `ssh <host>
        // marlin _pipe` remote attach; omitted from help.
        ._pipe => return pipe.run(gpa, io, environ, self_exe),
        ._rebuild => return remote_rebuild.run(gpa, io, environ, rest),
        .help => try stdoutPrint(io, help_text, .{}),
        // `--ready-stdout` is the autostart handshake: the daemon writes one
        // 'R' to stdout right after listen(), so the spawning client waits on
        // readiness instead of a blind timer (docs/ARCHITECTURE.md §1).
        // `--handover-fd <n>`: started by a running daemon as its successor
        // (handover.zig), with its state and control channel on fd n.
        .daemon => try daemon.Daemon.serve(
            gpa,
            io,
            environ,
            if (rest.len == 1 and std.mem.eql(u8, rest[0], "--ready-stdout")) Io.File.stdout() else null,
            if (rest.len == 2 and std.mem.eql(u8, rest[0], "--handover-fd")) std.fmt.parseInt(std.posix.fd_t, rest[1], 10) catch null else null,
        ),
        .run => return headless.run(gpa, io, environ, self_exe, rest),
        .ls => return headless.ls(gpa, io, environ, self_exe, rest),
        .discover => return discover.run(gpa, io, environ, rest),
        .top => {
            if (rest.len != 0) {
                try stdoutPrint(io, "usage: marlin top\n", .{});
                return 2;
            }
            var pick = top.AttachPick{};
            const code = try top.run(gpa, io, environ, self_exe, &pick);
            if (pick.sid) |sid| {
                var sid_buf: [25]u8 = undefined;
                const sid_str = try std.mem.printSentinel(&sid_buf, "@{d}", .{sid}, 0);
                return runTui(gpa, io, environ, self_exe, sid_str, null, false);
            }
            return code;
        },
        .search => return headless.search(gpa, io, environ, self_exe, rest),
        .inspect => return headless.inspect(gpa, io, environ, self_exe, rest),
        .watch => return headless.watch(gpa, io, environ, self_exe, rest),
        .diagnostics => return headless.diagnostics(gpa, io, environ, self_exe, rest),
        .archive => return headless.setArchived(gpa, io, environ, self_exe, rest, true),
        .unarchive => return headless.setArchived(gpa, io, environ, self_exe, rest, false),
        .kill => return headless.kill(gpa, io, environ, self_exe, rest),
        .compact => return headless.compact(gpa, io, environ, self_exe, rest),
        .plugin => return headless.plugin(gpa, io, environ, self_exe, rest),
        .mcp => return headless.mcp(gpa, io, environ, self_exe, rest),
        .gc => return headless.gc(gpa, io, environ, self_exe, rest),
        .reboot => return headless.reboot(gpa, io, environ, self_exe, rest),
        .shutdown => return headless.shutdown(gpa, io, environ),
        ._web => return web.serve(gpa, io, environ, self_exe, rest),
        // Web Push helper (daemon- and web-spawned): crypto + delivery in a
        // bounded subprocess, formerly the Node.js script.
        ._push => return @import("mobile/webpush.zig").run(gpa, io, environ, rest),
        .web => {
            if (rest.len != 0) {
                try stderrPrint(io, "marlin web shows the managed companion status; configure [web] port instead of --port.\n", .{});
                return 2;
            }
            const conn = try attach.connect(gpa, io, environ, self_exe);
            defer conn.deinit();
            try conn.send(.{ .web_status = .{} });
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const status = try conn.recvUntil(arena.allocator(), .web_status_result);
            try stdoutPrint(io, "Web companion: {s}\n{s}\n{d} paired device(s). Open /web inside Marlin to pair a phone and for the live access log.\n", .{ status.state, status.url, status.devices.len });
            return 0;
        },
        .attach => {
            const options = parseAttachArgs(rest) catch {
                try stdoutPrint(io, "usage: marlin attach [session-handle] [--session-file <path>]\n", .{});
                return 2;
            };
            return runTui(gpa, io, environ, self_exe, options.handle, options.session_file, !explicit_attach);
        },
    }
    return 0;
}

pub const AttachOptions = struct {
    handle: ?[:0]const u8 = null,
    session_file: ?[:0]const u8 = null,
};

pub fn parseAttachArgs(args: []const [:0]const u8) !AttachOptions {
    var options = AttachOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--session-file")) {
            i += 1;
            if (i >= args.len or args[i].len == 0 or options.session_file != null)
                return error.InvalidAttachArgs;
            options.session_file = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.InvalidAttachArgs;
        } else if (options.handle == null) {
            options.handle = arg;
        } else {
            return error.InvalidAttachArgs;
        }
    }
    return options;
}

fn runTui(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    self_exe: []const u8,
    sid_arg: ?[]const u8,
    session_file_path: ?[:0]const u8,
    allow_create: bool,
) !u8 {
    var reattach_sid_buf: [25]u8 = undefined;
    var next_sid = sid_arg;
    while (true) {
        var plan = tui.RebootPlan{};
        const code = try tui.run(gpa, io, environ, self_exe, next_sid, session_file_path, allow_create, &plan);
        if (plan.shell) |request| {
            const shell_result = runShellRequest(io, environ, request, true);
            request.deinit(gpa);
            _ = shell_result catch |err| {
                try stderrPrint(io, "marlin: shell escape failed: {t}\n", .{err});
            };
            next_sid = try std.mem.printSentinel(&reattach_sid_buf, "@{d}", .{plan.sid}, 0);
            continue;
        }
        if (!plan.request.requested) return code;

        var sid_buf: [25]u8 = undefined;
        const sid_str = try std.mem.printSentinel(&sid_buf, "@{d}", .{plan.sid}, 0);
        var argv: std.ArrayList([:0]const u8) = .empty;
        defer argv.deinit(gpa);
        switch (plan.request.rebuild) {
            .none => {},
            .attached => try argv.append(gpa, "--build"),
            .client => try argv.append(gpa, "--build-client"),
            .both => try argv.append(gpa, "--build-both"),
        }
        if (plan.request.force) try argv.append(gpa, "--force");
        try argv.append(gpa, "--then");
        try argv.append(gpa, "attach");
        try argv.append(gpa, sid_str);
        if (session_file_path) |path| {
            try argv.append(gpa, "--session-file");
            try argv.append(gpa, path);
        }
        return headless.reboot(gpa, io, environ, self_exe, argv.items);
    }
}

pub fn runShellRequest(
    io: Io,
    environ: *const std.process.Environ.Map,
    request: tui.ShellRequest,
    pause_after_command: bool,
) !u8 {
    const shell = environ.get("SHELL") orelse "/bin/sh";
    const interactive = request.command.len == 0;
    // A nested marlin in a local command must not inherit --remote.
    var local = try environ.clone(environ.allocator);
    defer local.deinit();
    _ = local.swapRemove(attach.remote_env);
    var child = try std.process.spawn(io, .{
        .argv = if (interactive)
            &.{shell}
        else
            &.{ shell, "-c", request.command },
        .cwd = .{ .path = request.cwd },
        .environ_map = &local,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    const code: u8 = switch (term) {
        .exited => |exit_code| exit_code,
        .signal, .stopped, .unknown => 1,
    };
    if (!interactive and pause_after_command) try waitForShellReturn(io);
    return code;
}

fn waitForShellReturn(io: Io) !void {
    var out_buf: [256]u8 = undefined;
    var writer = Io.File.stderr().writer(io, &out_buf);
    try writer.interface.writeAll("\n[press Enter to return to Marlin]");
    try writer.interface.flush();

    var byte: [1]u8 = undefined;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&byte}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0 or byte[0] == '\n' or byte[0] == '\r') return;
    }
}

fn stderrPrint(io: Io, comptime fmt: []const u8, fmt_args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var writer = Io.File.stderr().writer(io, &buf);
    try writer.interface.print(fmt, fmt_args);
    try writer.interface.flush();
}

/// Internal resolver worker. The daemon invokes this in a killable subprocess
/// because Darwin's getaddrinfo cannot be cancelled safely in a multithreaded
/// process. It intentionally emits one IPv4 address and is omitted from help.
fn resolveHost(io: Io, args: []const [:0]const u8) !u8 {
    if (args.len != 2) return 2;
    const port = std.fmt.parseInt(u16, args[1], 10) catch return 2;
    const host = Io.net.HostName.init(args[0]) catch return 2;
    var storage: [16]Io.net.HostName.LookupResult = undefined;
    var resolved: Io.Queue(Io.net.HostName.LookupResult) = .init(&storage);
    host.lookup(io, &resolved, .{ .port = port, .family = .ip4 }) catch return 1;
    while (resolved.getOneUncancelable(io)) |result| switch (result) {
        .canonical_name => {},
        .address => |address| switch (address) {
            .ip4 => |ip4| {
                try stdoutPrint(io, "{d}.{d}.{d}.{d}\n", .{
                    ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
                });
                return 0;
            },
            .ip6 => {},
        },
    } else |_| {}
    return 1;
}

/// Run the platform sandbox canary exactly as daemon startup would and
/// report the verdict. Exit 0 when a backend verified.
fn sandboxProbe(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) !u8 {
    const marlin_exe: ?[:0]u8 = std.process.executablePathAlloc(io, gpa) catch null;
    defer if (marlin_exe) |exe| gpa.free(exe);
    var probe_environ = permissions.toolEnvironment(gpa, environ) catch {
        try stdoutPrint(io, "sandbox: unavailable (environment scrub failed)\n", .{});
        return 1;
    };
    defer probe_environ.deinit();
    const backend = sandbox.verify(gpa, io, &probe_environ, marlin_exe);
    try stdoutPrint(io, "sandbox: {s}\n", .{switch (backend) {
        .seatbelt => @as([]const u8, "verified (seatbelt)"),
        .landlock => "verified (landlock)",
        .unavailable => "unavailable",
    }});
    return if (backend == .unavailable) 1 else 0;
}

const help_text =
    \\marlin — a fast, simple AI agent harness
    \\
    \\usage:
    \\  marlin                 attach: the session rooted in this directory,
    \\                         or a new one here (over --remote: the newest)
    \\  marlin attach [handle] [--session-file <path>]
    \\                         attach to an existing session (newest if omitted);
    \\                         never creates one
    \\  marlin run [--continue] [--model <m>] [--image <path>] [--quiet] [--ask] "task"
    \\  marlin daemon          run the daemon in the foreground
    \\  marlin ls [--all]      list sessions
    \\  marlin top             live session overview and switcher
    \\  marlin search <query>  search durable transcripts across sessions
    \\  marlin inspect <handle> [options]  inspect session state, plan, blocks, and diagnostics
    \\      --json | --plan | --kind <kind> | --limit N | --around SEQ | --turn latest
    \\  marlin watch <handle> [--json] [--until-idle]  stream live session events
    \\  marlin diagnostics [handle] [--json]  inspect recent turn timings
    \\  marlin diagnostics --daemon [--json]  identify the connected daemon
    \\  marlin diagnostics --cost [--since 30d] [--json]  what guest agents cost, Marlin vs their own UIs
    \\  marlin archive <handle> hide a session tree without deleting it
    \\  marlin unarchive <handle> restore an archived session tree
    \\  marlin kill <handle>   interrupt a session's running turn
    \\  marlin compact [handle] manually compact a session's context
    \\  marlin plugin [list|marketplace add <repo>|marketplace update <name>|install <plugin>@<marketplace>|uninstall <plugin>@<marketplace>]
    \\  marlin mcp list       inspect configured MCP servers
    \\  marlin mcp add <name> -- <command> [args...]
    \\  marlin mcp remove <name> | restart <name> | reload
    \\  marlin mcp token [list] | new <name> [read|act|read,act] | revoke <id or name>
    \\                         tokens for Marlin's own MCP server (docs/CONFIGURATION.md)
    \\  marlin gc [--expire-days N] reclaim orphan/old full-output blobs
    \\  marlin reboot [--build|--build-client|--build-both] [--force]
    \\                         rebuild scoped source binaries, then reattach
    \\  marlin shutdown        stop the daemon
    \\  marlin web             show the daemon-managed companion status
    \\                         (127.0.0.1:8377; phones pair via /web, docs/MOBILE.md)
    \\  marlin discover [--wait S]  list the marlins on this network (Bonjour)
    \\                         with a --remote target for each
    \\  marlin --remote <host> [command …]  run any of the above against
    \\                         <host>'s daemon over ssh (host is an ssh
    \\                         destination; ssh config names apply)
    \\  marlin help | version
    \\
;

pub fn stdoutPrint(io: Io, comptime fmt: []const u8, fmt_args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try w.interface.print(fmt, fmt_args);
    try w.interface.flush();
}
