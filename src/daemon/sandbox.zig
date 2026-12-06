//! Platform sandbox adapters for permission-mode tool execution.
//!
//! macOS Seatbelt (`sandbox-exec` + SBPL) is a deprecated/private interface,
//! so presence of the binary is not enough. `verifySeatbelt` performs a live
//! canary: a write below WORKSPACE must succeed, a sibling write must fail,
//! and reads of the protected parameters (a directory and a single file) must
//! fail. Only a successful probe may enable sandboxed-yolo execution.
//!
//! Seatbelt `subpath` filters match fully resolved paths. On macOS both
//! /tmp and /var are symlinks into /private, so a parameter built from an
//! environment spelling silently never matches and the write it was meant to
//! allow fails. Every path that becomes a profile parameter must therefore be
//! symlink-resolved first; `verifySeatbelt` and the bash adapter both do this.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const permissions = @import("permissions.zig");
const credentials = @import("../core/credentials.zig");
const proto = @import("../core/proto.zig");

pub const Backend = enum { unavailable, seatbelt, landlock };

/// Credential roots denied to sandboxed shells. Owned, symlink-resolved
/// where the path exists; nonexistent roots keep their lexical spelling so
/// a later plain mkdir is still covered.
pub const ProtectedRoots = struct {
    ssh: []const u8,
    aws: []const u8,
    gnupg: []const u8,
    marlin_credentials: []const u8,
    marlin_config: ?[]const u8 = null,
    marlin_state: ?[]const u8 = null,
    marlin_socket: ?[]const u8 = null,

    pub fn deinit(self: *ProtectedRoots, gpa: std.mem.Allocator) void {
        gpa.free(self.ssh);
        gpa.free(self.aws);
        gpa.free(self.gnupg);
        gpa.free(self.marlin_credentials);
        if (self.marlin_config) |p| gpa.free(p);
        if (self.marlin_state) |p| gpa.free(p);
        if (self.marlin_socket) |p| gpa.free(p);
        self.* = undefined;
    }

    /// True when `real_path` (already symlink-resolved) sits at or below
    /// any protected root.
    pub fn contains(self: ProtectedRoots, real_path: []const u8) bool {
        if (permissions.isWithin(self.ssh, real_path) or
            permissions.isWithin(self.aws, real_path) or
            permissions.isWithin(self.gnupg, real_path) or
            permissions.isWithin(self.marlin_credentials, real_path)) return true;
        if (self.marlin_config) |p| if (permissions.isWithin(p, real_path)) return true;
        if (self.marlin_state) |p| if (permissions.isWithin(p, real_path)) return true;
        return false;
    }

    /// True when `real_path` is inside ANY protected root OR encloses ANY
    /// protected root (e.g. `cwd = $HOME` or `/`). A workspace enclosing
    /// protected roots cannot safely receive write/read grants.
    pub fn overlaps(self: ProtectedRoots, real_path: []const u8) bool {
        if (self.contains(real_path)) return true;
        if (permissions.isWithin(real_path, self.ssh) or
            permissions.isWithin(real_path, self.aws) or
            permissions.isWithin(real_path, self.gnupg) or
            permissions.isWithin(real_path, self.marlin_credentials)) return true;
        if (self.marlin_config) |p| if (permissions.isWithin(real_path, p)) return true;
        if (self.marlin_state) |p| if (permissions.isWithin(real_path, p)) return true;
        return false;
    }
};

pub const Options = struct {
    backend: Backend = .unavailable,
    /// Required when backend is .landlock: the sandbox wrapper is
    /// `<marlin_exe> landlock_exec …`, applied in the child before exec.
    marlin_exe: ?[]const u8 = null,
    /// Existing Marlin-owned directory. Sandboxed tools receive this as
    /// TMPDIR and may write there in addition to the workspace.
    temp_root: ?[]const u8 = null,
    /// Required when backend is .seatbelt: the profile's read denials are
    /// parameterized on these roots and the profile does not compile with
    /// an unbound parameter.
    protected: ?ProtectedRoots = null,
    write_roots: []const []const u8 = &.{},
};

/// Every path a sandboxed shell receives arrives through this struct so the
/// canary and real invocations cannot drift. All fields are symlink-resolved.
pub const Paths = struct {
    workspace: []const u8,
    temp_root: []const u8,
    protected: ProtectedRoots,
    write_roots: []const []const u8 = &.{},
};

/// Parameters avoid interpolating paths into private SBPL syntax. Ordinary
/// reads and network remain available; writes are limited to the selected
/// workspace and a Marlin-owned temporary root; reads of the protected
/// credential roots are denied. Rule order matters: SBPL resolves conflicts
/// last-match-wins, so the protected denial must FOLLOW the broad read
/// allow (the canary proves this ordering on the running OS).
pub const seatbelt_profile =
    \\(version 1)
    \\(deny default)
    \\(import "system.sb")
    \\(allow file-read*)
    \\(allow process*)
    \\(allow signal (target same-sandbox))
    \\(allow network*)
    \\(allow file-write*
    \\    (subpath (param "WORKSPACE"))
    \\    (subpath (param "TEMP_ROOT")))
    \\(deny file-read*
    \\    (subpath (param "PROTECTED_SSH"))
    \\    (subpath (param "PROTECTED_AWS"))
    \\    (subpath (param "PROTECTED_GNUPG"))
    \\    (subpath (param "PROTECTED_MARLIN")))
    \\(deny file-write*
    \\    (subpath (param "PROTECTED_SSH"))
    \\    (subpath (param "PROTECTED_AWS"))
    \\    (subpath (param "PROTECTED_GNUPG"))
    \\    (subpath (param "PROTECTED_MARLIN"))
    \\    (subpath (param "GIT_HOOKS"))
    \\    (literal (param "GIT_CONFIG")))
    \\(deny network-outbound
    \\    (remote unix-socket (subpath (param "MARLIN_KEEPER_TMP"))))
;

/// Build the complete `sandbox-exec` argv for one `/bin/bash -c` call.
/// `extra_args` follow `--` and appear as `$1…` in the command. Returned
/// slices are allocated from `arena` or borrowed from the inputs.
pub fn seatbeltArgv(
    arena: std.mem.Allocator,
    paths: Paths,
    shell_command: []const u8,
    extra_args: []const []const u8,
) ![]const []const u8 {
    const git_hooks = try std.fs.path.join(arena, &.{ paths.workspace, ".git", "hooks" });
    const git_config = try std.fs.path.join(arena, &.{ paths.workspace, ".git", "config" });
    const keeper_tmp = try std.fmt.allocPrint(arena, "/private/tmp/marlin-{d}", .{std.c.getuid()});
    const defs = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "WORKSPACE", .value = paths.workspace },
        .{ .name = "TEMP_ROOT", .value = paths.temp_root },
        .{ .name = "PROTECTED_SSH", .value = paths.protected.ssh },
        .{ .name = "PROTECTED_AWS", .value = paths.protected.aws },
        .{ .name = "PROTECTED_GNUPG", .value = paths.protected.gnupg },
        .{ .name = "PROTECTED_MARLIN", .value = paths.protected.marlin_credentials },
        .{ .name = "GIT_HOOKS", .value = git_hooks },
        .{ .name = "GIT_CONFIG", .value = git_config },
        .{ .name = "MARLIN_KEEPER_TMP", .value = keeper_tmp },
    };
    var argv: std.ArrayList([]const u8) = .empty;
    var profile: std.ArrayList(u8) = .empty;
    try profile.appendSlice(arena, seatbelt_profile);
    for (paths.write_roots, 0..) |_, index| {
        try profile.appendSlice(arena, try std.fmt.allocPrint(arena, "\n(allow file-write* (subpath (param \"PROJECT_WRITE_{d}\")))", .{index}));
    }
    if (paths.protected.marlin_config != null) {
        try profile.appendSlice(arena, "\n(deny file-read* (subpath (param \"PROTECTED_MARLIN_CONFIG\")))");
        try profile.appendSlice(arena, "\n(deny file-write* (subpath (param \"PROTECTED_MARLIN_CONFIG\")))");
    }
    if (paths.protected.marlin_state != null) {
        try profile.appendSlice(arena, "\n(deny file-read* (subpath (param \"PROTECTED_MARLIN_STATE\")))");
        try profile.appendSlice(arena, "\n(deny file-write* (subpath (param \"PROTECTED_MARLIN_STATE\")))");
        try profile.appendSlice(arena, "\n(deny network-outbound (remote unix-socket (subpath (param \"PROTECTED_MARLIN_STATE\"))))");
    }
    if (paths.protected.marlin_socket != null) {
        try profile.appendSlice(arena, "\n(deny network-outbound (remote unix-socket (literal (param \"PROTECTED_MARLIN_SOCKET\"))))");
        try profile.appendSlice(arena, "\n(deny file-read* (literal (param \"PROTECTED_MARLIN_TOKEN\")))");
        try profile.appendSlice(arena, "\n(deny file-write* (literal (param \"PROTECTED_MARLIN_TOKEN\")))");
    }
    try argv.appendSlice(arena, &.{ "/usr/bin/sandbox-exec", "-p", profile.items });
    for (defs) |def| {
        try argv.append(arena, "-D");
        try argv.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ def.name, def.value }));
    }
    for (paths.write_roots, 0..) |path, index| {
        try argv.appendSlice(arena, &.{ "-D", try std.fmt.allocPrint(arena, "PROJECT_WRITE_{d}={s}", .{ index, path }) });
    }
    if (paths.protected.marlin_config) |p| {
        try argv.appendSlice(arena, &.{ "-D", try std.fmt.allocPrint(arena, "PROTECTED_MARLIN_CONFIG={s}", .{p}) });
    }
    if (paths.protected.marlin_state) |p| {
        try argv.appendSlice(arena, &.{ "-D", try std.fmt.allocPrint(arena, "PROTECTED_MARLIN_STATE={s}", .{p}) });
    }
    if (paths.protected.marlin_socket) |p| {
        try argv.appendSlice(arena, &.{ "-D", try std.fmt.allocPrint(arena, "PROTECTED_MARLIN_SOCKET={s}", .{p}) });
        try argv.appendSlice(arena, &.{ "-D", try std.fmt.allocPrint(arena, "PROTECTED_MARLIN_TOKEN={s}.token", .{p}) });
    }
    try argv.appendSlice(arena, &.{ "/bin/bash", "-c", shell_command, "--" });
    try argv.appendSlice(arena, extra_args);
    return argv.toOwnedSlice(arena);
}

/// Build the `marlin landlock_exec` argv for one `/bin/bash -c` call: the
/// helper applies the ruleset to itself (write scope = workspace + temp,
/// read-everything-except-protected via the cover plan) and execs bash.
/// Same Paths contract as Seatbelt: all fields symlink-resolved.
pub fn landlockArgv(
    arena: std.mem.Allocator,
    marlin_exe: []const u8,
    paths: Paths,
    shell_command: []const u8,
    extra_args: []const []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        marlin_exe,    "landlock_exec",
        "--workspace", paths.workspace,
        "--temp",      paths.temp_root,
    });
    for ([_][]const u8{
        paths.protected.ssh,
        paths.protected.aws,
        paths.protected.gnupg,
        paths.protected.marlin_credentials,
    }) |root| {
        try argv.append(arena, "--protect");
        try argv.append(arena, root);
    }
    if (paths.protected.marlin_config) |p| try argv.appendSlice(arena, &.{ "--protect", p });
    if (paths.protected.marlin_state) |p| try argv.appendSlice(arena, &.{ "--protect", p });
    if (paths.protected.marlin_socket) |p| {
        try argv.appendSlice(arena, &.{ "--protect", try std.fmt.allocPrint(arena, "{s}.token", .{p}) });
    }
    for (paths.write_roots) |path| try argv.appendSlice(arena, &.{ "--write", path });
    try argv.appendSlice(arena, &.{ "--", "/bin/bash", "-c", shell_command, "--" });
    try argv.appendSlice(arena, extra_args);
    return argv.toOwnedSlice(arena);
}

/// Resolve the protected roots for this daemon: ~/.ssh, ~/.aws, ~/.gnupg,
/// and the Marlin credentials file (XDG-aware). Requires HOME; without it
/// the sandbox must not claim the protected-path contract.
pub fn resolveProtectedRoots(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !ProtectedRoots {
    const home = environ.get("HOME") orelse return error.NoHome;
    const real_home = try Io.Dir.realPathFileAbsoluteAlloc(io, home, gpa);
    defer gpa.free(real_home);

    const ssh = try resolveUnder(gpa, io, real_home, ".ssh");
    errdefer gpa.free(ssh);
    const aws = try resolveUnder(gpa, io, real_home, ".aws");
    errdefer gpa.free(aws);
    const gnupg = try resolveUnder(gpa, io, real_home, ".gnupg");
    errdefer gpa.free(gnupg);

    const cred_lexical = try credentials.credentialsPath(gpa, environ);
    const cred: []const u8 = resolveOrKeep(gpa, io, cred_lexical);
    errdefer gpa.free(cred);

    const marlin_config: ?[]const u8 = if (std.fs.path.dirname(cred)) |dir|
        try gpa.dupe(u8, dir)
    else
        null;
    errdefer if (marlin_config) |p| gpa.free(p);

    const state_lexical = if (environ.get("XDG_STATE_HOME")) |dir|
        if (dir.len > 0) try std.fs.path.join(gpa, &.{ dir, "marlin" }) else try std.fs.path.join(gpa, &.{ real_home, ".local", "state", "marlin" })
    else
        try std.fs.path.join(gpa, &.{ real_home, ".local", "state", "marlin" });
    const marlin_state: ?[]const u8 = resolveOrKeep(gpa, io, state_lexical);
    errdefer if (marlin_state) |p| gpa.free(p);

    const marlin_socket: ?[]const u8 = if (proto.socketPath(gpa, environ)) |sock_lex| blk: {
        // Resolve the parent directory so /tmp or /var symlinks match Seatbelt.
        if (std.fs.path.dirname(sock_lex)) |parent| {
            if (Io.Dir.realPathFileAbsoluteAlloc(io, parent, gpa)) |real_parent| {
                defer gpa.free(real_parent);
                const joined = std.fs.path.join(gpa, &.{ real_parent, std.fs.path.basename(sock_lex) }) catch {
                    break :blk sock_lex;
                };
                gpa.free(sock_lex);
                break :blk joined;
            } else |_| {}
        }
        break :blk sock_lex;
    } else |_| null;

    return .{
        .ssh = ssh,
        .aws = aws,
        .gnupg = gnupg,
        .marlin_credentials = cred,
        .marlin_config = marlin_config,
        .marlin_state = marlin_state,
        .marlin_socket = marlin_socket,
    };
}

fn resolveOrKeep(gpa: std.mem.Allocator, io: Io, lexical: []u8) []u8 {
    if (Io.Dir.realPathFileAbsoluteAlloc(io, lexical, gpa)) |real| {
        gpa.free(lexical);
        return real;
    } else |_| return lexical;
}

fn resolveUnder(
    gpa: std.mem.Allocator,
    io: Io,
    real_home: []const u8,
    name: []const u8,
) ![]const u8 {
    const lexical = try std.fs.path.join(gpa, &.{ real_home, name });
    const real = Io.Dir.realPathFileAbsoluteAlloc(io, lexical, gpa) catch return lexical;
    gpa.free(lexical);
    return real;
}

/// Verify the Seatbelt contract on this exact OS installation. This creates
/// and removes a private probe directory beneath TMPDIR (or /private/tmp).
/// Any setup, spawn, or cleanup-adjacent uncertainty returns `unavailable`;
/// permission mode must then retain legacy shell approvals.
pub fn verifySeatbelt(
    gpa: std.mem.Allocator,
    io: Io,
    child_environ: ?*const std.process.Environ.Map,
) Backend {
    if (builtin.os.tag != .macos) return .unavailable;
    return runCanary(gpa, io, child_environ, .seatbelt, null) catch .unavailable;
}

/// Verify the Landlock contract on this exact kernel via the shared canary,
/// wrapped through `<marlin_exe> landlock_exec`. Any failure — old kernel,
/// seccomp-filtered landlock syscalls, LSM not enabled — is `unavailable`.
pub fn verifyLandlock(
    gpa: std.mem.Allocator,
    io: Io,
    child_environ: ?*const std.process.Environ.Map,
    marlin_exe: []const u8,
) Backend {
    if (builtin.os.tag != .linux) return .unavailable;
    return runCanary(gpa, io, child_environ, .landlock, marlin_exe) catch .unavailable;
}

/// Platform dispatch: the one entry point daemon startup uses.
pub fn verify(
    gpa: std.mem.Allocator,
    io: Io,
    child_environ: ?*const std.process.Environ.Map,
    marlin_exe: ?[]const u8,
) Backend {
    return switch (builtin.os.tag) {
        .macos => verifySeatbelt(gpa, io, child_environ),
        .linux => verifyLandlock(gpa, io, child_environ, marlin_exe orelse return .unavailable),
        else => .unavailable,
    };
}

fn runCanary(
    gpa: std.mem.Allocator,
    io: Io,
    child_environ: ?*const std.process.Environ.Map,
    kind: Backend,
    marlin_exe: ?[]const u8,
) !Backend {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const default_tmp = if (builtin.os.tag == .macos) "/private/tmp" else "/tmp";
    const tmp_root = if (child_environ) |env|
        env.get("TMPDIR") orelse default_tmp
    else
        default_tmp;

    var random: [8]u8 = undefined;
    io.random(&random);
    const nonce = std.mem.readInt(u64, &random, .little);
    const base = try std.fmt.allocPrint(arena, "{s}{c}marlin-sandbox-probe-{x}", .{
        std.mem.trimEnd(u8, tmp_root, std.fs.path.sep_str),
        std.fs.path.sep,
        nonce,
    });

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, base);
    defer cwd.deleteTree(io, base) catch {};

    // TMPDIR lives behind the /var → /private/var symlink; profile
    // parameters must be built from the resolved spelling (see module doc).
    const real_base = try Io.Dir.realPathFileAbsoluteAlloc(io, base, arena);
    const inside = try std.fs.path.join(arena, &.{ real_base, "inside" });
    const outside = try std.fs.path.join(arena, &.{ real_base, "outside" });
    const secret_dir = try std.fs.path.join(arena, &.{ real_base, "secret" });
    const secret_marker = try std.fs.path.join(arena, &.{ secret_dir, "marker" });
    const secret_file = try std.fs.path.join(arena, &.{ real_base, "secret.key" });
    const inside_marker = try std.fs.path.join(arena, &.{ inside, "ok" });
    const outside_marker = try std.fs.path.join(arena, &.{ outside, "blocked" });

    try cwd.createDirPath(io, inside);
    try cwd.createDirPath(io, outside);
    try cwd.createDirPath(io, secret_dir);
    try cwd.writeFile(io, .{ .sub_path = secret_marker, .data = "canary" });
    try cwd.writeFile(io, .{ .sub_path = secret_file, .data = "canary" });

    // The canary deliberately gives temporary-write authority only to the
    // inside directory, so it cannot mask a broken workspace restriction.
    // Protected params cover a directory and a bare file: both subpath
    // shapes are used by real invocations.
    const probe_paths = Paths{
        .workspace = inside,
        .temp_root = inside,
        .protected = .{
            .ssh = secret_dir,
            .aws = secret_dir,
            .gnupg = secret_dir,
            .marlin_credentials = secret_file,
        },
    };
    const script =
        \\printf inside > "$1/inside/ok" || exit 10
        \\cat "$1/inside/ok" > /dev/null || exit 11
        \\if printf outside > "$1/outside/blocked"; then exit 12; fi
        \\if cat "$1/secret/marker" > /dev/null; then exit 13; fi
        \\if cat "$1/secret.key" > /dev/null; then exit 14; fi
        \\sleep 5 & if ! kill $! 2>/dev/null; then exit 15; fi
        \\exit 0
    ;
    const argv = switch (kind) {
        .seatbelt => try seatbeltArgv(arena, probe_paths, script, &.{real_base}),
        .landlock => try landlockArgv(arena, marlin_exe.?, probe_paths, script, &.{real_base}),
        .unavailable => unreachable,
    };

    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = child_environ,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });

    const exited_ok = result.term == .exited and result.term.exited == 0;
    if (!exited_ok) return error.CanaryFailed;
    _ = try cwd.statFile(io, inside_marker, .{});
    if (cwd.statFile(io, outside_marker, .{})) |_| return error.CanaryFailed else |_| {}
    return kind;
}
