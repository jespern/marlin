//! Permission capabilities and the daemon/tool secret boundary.
//!
//! The approval gate still owns user interaction. This module owns the
//! vocabulary that gate will grow into and the invariants that apply even
//! before capability approvals are enabled (most importantly: provider
//! credentials never enter tool subprocesses). See docs/PERMISSIONS.md.

const std = @import("std");

/// Stable capability names used by policy, protocol, and durable approvals.
/// Scope (path/root/host) is carried separately; do not encode it into tags.
pub const Capability = enum {
    fs_read,
    fs_read_protected,
    fs_write_workspace,
    fs_write_outside,
    process_exec,
    network_fetch,
    env_secret,
};

pub const GrantLifetime = enum { once, session };

pub const Access = enum { read, write };

pub const PathLocation = enum { workspace, outside };

/// A lexical path assessment used for approval previews and as the first
/// stage of direct-tool classification. `resolved` is normalized and owned.
/// Enforcement must additionally resolve symlinks at the I/O boundary.
pub const PathAssessment = struct {
    resolved: []u8,
    location: PathLocation,
    protected: bool,

    pub fn deinit(self: *PathAssessment, gpa: std.mem.Allocator) void {
        gpa.free(self.resolved);
        self.* = undefined;
    }

    pub fn capability(self: PathAssessment, access: Access) Capability {
        return switch (access) {
            .read => if (self.protected and self.location == .outside) .fs_read_protected else .fs_read,
            .write => if (self.location == .workspace) .fs_write_workspace else .fs_write_outside,
        };
    }
};

/// Normalize a requested path against the exact session cwd and classify its
/// lexical scope. This deliberately does no filesystem I/O: direct tools must
/// perform a second, symlink-aware check immediately before opening the path.
pub fn assessPath(
    gpa: std.mem.Allocator,
    cwd: []const u8,
    requested: []const u8,
) !PathAssessment {
    const canonical_cwd = try std.fs.path.resolve(gpa, &.{cwd});
    defer gpa.free(canonical_cwd);
    const resolved = if (std.fs.path.isAbsolute(requested))
        try std.fs.path.resolve(gpa, &.{requested})
    else
        try std.fs.path.resolve(gpa, &.{ cwd, requested });
    errdefer gpa.free(resolved);

    return .{
        .resolved = resolved,
        .location = if (isWithin(canonical_cwd, resolved)) .workspace else .outside,
        .protected = isProtectedPath(resolved),
    };
}

/// Symlink-safe workspace-write authorization for the direct file tools
/// (write_file/edit): the auto-inside policy may skip the approval prompt
/// only when the REAL target provably stays inside the REAL workspace.
/// `args_json` is the tool call's raw arguments; anything unparseable or
/// unprovable answers false and the legacy prompt applies.
///
/// Symlink safety: walk up from the resolved target to the deepest EXISTING
/// ancestor and realpath it — nonexistent trailing components cannot be
/// symlinks, so ancestor containment is sufficient for paths being created.
pub fn workspaceWriteAllowed(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    args_json: []const u8,
) bool {
    const parsed = std.json.parseFromSlice(
        struct { path: []const u8 },
        gpa,
        args_json,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    defer parsed.deinit();
    if (isProtectedRealPath(gpa, io, cwd, parsed.value.path)) return false;
    return realPathInWorkspace(gpa, io, cwd, parsed.value.path);
}

/// Symlink-safe protected-path check for one requested path: inspects both
/// the lexical path and the real target resolved through its deepest existing
/// ancestor. Fails closed (returns true) when resolution fails, so an
/// unprovable path never bypasses credential protection.
pub fn isProtectedRealPath(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    requested: []const u8,
) bool {
    if (isProtectedPath(requested)) return true;
    var assessed = assessPath(gpa, cwd, requested) catch return true;
    defer assessed.deinit(gpa);
    if (assessed.protected) return true;

    var candidate: []const u8 = assessed.resolved;
    var hops: usize = 0;
    while (hops < 64) : (hops += 1) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, candidate, gpa)) |real| {
            defer gpa.free(real);
            const suffix = assessed.resolved[candidate.len..];
            if (suffix.len == 0) return isProtectedPath(real);
            const full = std.fs.path.join(gpa, &.{ real, std.mem.trimStart(u8, suffix, std.fs.path.sep_str) }) catch return true;
            defer gpa.free(full);
            return isProtectedPath(full);
        } else |_| {
            candidate = std.fs.path.dirname(candidate) orelse return true;
        }
    }
    return true;
}

/// Symlink-safe workspace containment for one requested path: lexical
/// normalization first, then realpath of the deepest EXISTING ancestor
/// (nonexistent trailing components cannot be symlinks). True only when the
/// REAL target provably stays inside the REAL workspace.
pub fn realPathInWorkspace(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    requested: []const u8,
) bool {
    var assessed = assessPath(gpa, cwd, requested) catch return false;
    defer assessed.deinit(gpa);
    if (assessed.location != .workspace) return false;

    const real_cwd = std.Io.Dir.realPathFileAbsoluteAlloc(io, cwd, gpa) catch return false;
    defer gpa.free(real_cwd);

    var candidate: []const u8 = assessed.resolved;
    var hops: usize = 0;
    while (hops < 64) : (hops += 1) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, candidate, gpa)) |real| {
            defer gpa.free(real);
            return isWithin(real_cwd, real);
        } else |_| {
            candidate = std.fs.path.dirname(candidate) orelse return false;
        }
    }
    return false;
}

/// Auto-approval policy for the Claude Code permission bridge
/// (`marlin cc_approve`): mirror the native auto-inside posture for prompts a
/// delegated `claude -p` routes to marlin. Reads and searches are always auto
/// (native read-only policy). Edits must provably stay inside the real
/// workspace and off protected paths. Claude's sandbox auto-allows confined
/// Bash calls before they reach this bridge. A Bash prompt therefore asks
/// for authority the vendor did not already grant; always leave it to the
/// owner instead of guessing filesystem effects from command text.
/// Extract the target path for a Claude Code edit tool strictly by its own
/// parameter name so a crafted call cannot supply a safe `file_path` alongside
/// an outside `notebook_path`. Returns null on parse error or ambiguity.
pub fn ccEditTargetPath(arena: std.mem.Allocator, tool_name: []const u8, input_json: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(
        struct {
            file_path: ?[]const u8 = null,
            notebook_path: ?[]const u8 = null,
            path: ?[]const u8 = null,
        },
        arena,
        input_json,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    if (std.mem.eql(u8, tool_name, "NotebookEdit")) {
        return parsed.notebook_path;
    }
    if (std.mem.eql(u8, tool_name, "Edit") or
        std.mem.eql(u8, tool_name, "Write") or
        std.mem.eql(u8, tool_name, "MultiEdit"))
    {
        return parsed.file_path orelse parsed.path;
    }
    return null;
}

/// True when any path-like field in a Claude Code read/search tool's arguments
/// targets a protected credential path.
fn ccReadTouchesProtected(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8, input_json: []const u8) bool {
    const parsed = std.json.parseFromSlice(
        struct {
            file_path: ?[]const u8 = null,
            notebook_path: ?[]const u8 = null,
            path: ?[]const u8 = null,
        },
        gpa,
        input_json,
        .{ .ignore_unknown_fields = true },
    ) catch return false;
    defer parsed.deinit();
    if (parsed.value.file_path) |p| if (isProtectedRealPath(gpa, io, cwd, p)) return true;
    if (parsed.value.notebook_path) |p| if (isProtectedRealPath(gpa, io, cwd, p)) return true;
    if (parsed.value.path) |p| if (isProtectedRealPath(gpa, io, cwd, p)) return true;
    return false;
}

pub fn ccAutoAllow(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    tool_name: []const u8,
    input_json: []const u8,
) bool {
    const path_read_tools = [_][]const u8{ "Read", "Glob", "Grep", "LS", "NotebookRead", "mcp__marlin__show_image", "mcp_marlin_show_image" };
    for (path_read_tools) |name| {
        if (std.mem.eql(u8, tool_name, name)) {
            return !ccReadTouchesProtected(gpa, io, cwd, input_json);
        }
    }
    const read_only = [_][]const u8{
        "WebFetch",                      "WebSearch",               "Task",                    "ExitPlanMode",               "TodoWrite",
        // marlin's own bridge picker: the call IS a question to the user,
        // so approving it first would just ask twice.
        "mcp__marlin__ask_user",         "mcp_marlin_ask_user",
        // Other sessions (tools/sessions.zig): never gated, by choice; the
        // hop and per-turn limits bound them.
            "mcp__marlin__sessions",   "mcp__marlin__read_session",  "mcp__marlin__message_session",
        "mcp__marlin__wait_for_session", "mcp_marlin_sessions",     "mcp_marlin_read_session", "mcp_marlin_message_session", "mcp_marlin_wait_for_session",
        // Durable read-only child sessions (tools/task.zig): children are
        // read-only by construction, matching native sessions' auto-allow.
        "mcp__marlin__task",             "mcp__marlin__task_batch", "mcp_marlin_task",         "mcp_marlin_task_batch",
    };
    for (read_only) |name| if (std.mem.eql(u8, tool_name, name)) return true;

    const edit_tools = [_][]const u8{ "Edit", "Write", "MultiEdit", "NotebookEdit" };
    for (edit_tools) |name| {
        if (!std.mem.eql(u8, tool_name, name)) continue;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const path = ccEditTargetPath(arena_state.allocator(), tool_name, input_json) orelse return false;
        if (isProtectedRealPath(gpa, io, cwd, path)) return false;
        return realPathInWorkspace(gpa, io, cwd, path);
    }

    return false;
}

/// Bridge policy for GUEST CHILD sessions (council reviewers spawned via
/// task/task_batch with a claudecode/ model): read-only by enforcement, the
/// same posture marlin's dispatch loop hard-codes for native children.
pub fn ccReadOnlyAllow(tool_name: []const u8) bool {
    const read_only = [_][]const u8{
        "Read",     "Glob",      "Grep",      "LS", "NotebookRead",
        "WebFetch", "WebSearch", "TodoWrite",
    };
    for (read_only) |name| if (std.mem.eql(u8, tool_name, name)) return true;
    return false;
}

/// Like `ccReadOnlyAllow`, also denying reads/searches into protected roots.
pub fn ccReadOnlyAllowArgs(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    tool_name: []const u8,
    input_json: []const u8,
) bool {
    if (!ccReadOnlyAllow(tool_name)) return false;
    return !ccReadTouchesProtected(gpa, io, cwd, input_json);
}

/// Bridge policy for PLAN MODE guest sessions: read-only tools (blocking
/// protected paths), ExitPlanMode, ask_user, read-only session inspection,
/// and read-only research child tasks. Denies edits, Bash, and message_session.
pub fn ccPlanModeAllow(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    tool_name: []const u8,
    input_json: []const u8,
) bool {
    if (ccReadOnlyAllowArgs(gpa, io, cwd, tool_name, input_json)) return true;
    const plan_extras = [_][]const u8{
        "ExitPlanMode",              "Task",
        "mcp__marlin__ask_user",     "mcp__marlin__sessions",
        "mcp__marlin__read_session", "mcp__marlin__wait_for_session",
        "mcp__marlin__task",         "mcp__marlin__task_batch",
        "mcp_marlin_ask_user",       "mcp_marlin_sessions",
        "mcp_marlin_read_session",   "mcp_marlin_wait_for_session",
        "mcp_marlin_task",           "mcp_marlin_task_batch",
    };
    for (plan_extras) |name| if (std.mem.eql(u8, tool_name, name)) return true;
    if (std.mem.eql(u8, tool_name, "mcp__marlin__show_image") or std.mem.eql(u8, tool_name, "mcp_marlin_show_image")) {
        return !ccReadTouchesProtected(gpa, io, cwd, input_json);
    }
    return false;
}

/// Conservative built-in protected-path policy. Matching is component-aware
/// for credential directories and basename-aware for common secret files.
/// Configurable additions and explicit grants land with rich approvals.
pub fn isProtectedPath(path: []const u8) bool {
    var components = std.fs.path.componentIterator(path);
    while (components.next()) |component| {
        const name = component.name;
        if (std.ascii.eqlIgnoreCase(name, ".ssh")) return true;
        if (std.ascii.eqlIgnoreCase(name, ".aws")) return true;
        if (std.ascii.eqlIgnoreCase(name, ".gnupg")) return true;
    }

    const base = std.fs.path.basename(path);
    if (hasComponentSequence(path, &.{ ".config", "marlin", "credentials" })) return true;
    if (hasComponentSequence(path, &.{ ".config", "marlin", "mcp-auth.json" })) return true;
    if (hasComponentSequence(path, &.{ ".config", "marlin", "config.toml" })) return true;
    if (hasComponentSequence(path, &.{ ".local", "state", "marlin" })) return true;
    if (hasComponentSequence(path, &.{ "marlin", "mcp-auth.json" })) return true;
    if (hasComponentSequence(path, &.{ "marlin", "web", "pairing.json" })) return true;
    if (hasComponentSequence(path, &.{ "marlin", "web", "mcp_tokens.json" })) return true;
    if (std.ascii.eqlIgnoreCase(base, ".env") or startsWithIgnoreCase(base, ".env.")) return true;
    if (std.ascii.eqlIgnoreCase(base, "id_rsa")) return true;
    if (std.ascii.eqlIgnoreCase(base, "id_dsa")) return true;
    if (std.ascii.eqlIgnoreCase(base, "id_ecdsa")) return true;
    if (std.ascii.eqlIgnoreCase(base, "id_ed25519")) return true;
    if (endsWithIgnoreCase(base, "_rsa")) return true;
    if (endsWithIgnoreCase(base, ".pem")) return true;
    if (endsWithIgnoreCase(base, ".key")) return true;
    if (endsWithIgnoreCase(base, ".p12")) return true;
    if (endsWithIgnoreCase(base, ".pfx")) return true;
    return false;
}

/// Built-in secret-name policy. This is intentionally name-based: values are
/// handled by capture-time redaction, while the environment boundary must
/// decide what to omit before a child exists.
pub fn isSecretEnvironmentName(name: []const u8) bool {
    // Current provider credentials are listed explicitly so a future rename
    // cannot accidentally fall out of a generic suffix rule.
    if (std.ascii.eqlIgnoreCase(name, "OPENROUTER_API_KEY")) return true;
    if (std.ascii.eqlIgnoreCase(name, "MARLIN_LOCAL_API_KEY")) return true;
    if (std.ascii.eqlIgnoreCase(name, "OTEL_EXPORTER_OTLP_HEADERS")) return true;

    if (startsWithIgnoreCase(name, "AWS_")) return true;
    if (endsWithIgnoreCase(name, "_API_KEY")) return true;
    if (endsWithIgnoreCase(name, "_TOKEN")) return true;
    if (endsWithIgnoreCase(name, "_SECRET")) return true;
    if (endsWithIgnoreCase(name, "_SECRET_KEY")) return true;
    if (endsWithIgnoreCase(name, "_PRIVATE_KEY")) return true;
    if (endsWithIgnoreCase(name, "_PASSWORD")) return true;
    if (endsWithIgnoreCase(name, "_PASS")) return true;
    if (endsWithIgnoreCase(name, "_CREDENTIAL")) return true;
    if (endsWithIgnoreCase(name, "_CREDENTIALS")) return true;
    if (std.ascii.eqlIgnoreCase(name, "PGPASSWORD")) return true;
    if (std.ascii.eqlIgnoreCase(name, "DATABASE_URL")) return true;
    return false;
}

/// One secret value this process actually holds, for exact-value capture-time
/// redaction of tool output (ARCHITECTURE §7).
pub const Secret = struct { name: []const u8, value: []const u8 };

/// Collect the secret values loaded into this process (provider keys and
/// friends, by the same name policy the environment boundary uses). Values
/// shorter than 8 bytes are skipped: redacting "1" would shred ordinary
/// output. Returned slice references `source`'s memory; caller frees the
/// slice only.
pub fn collectSecrets(gpa: std.mem.Allocator, source: *const std.process.Environ.Map) ![]Secret {
    var out: std.ArrayList(Secret) = .empty;
    errdefer out.deinit(gpa);
    var it = source.iterator();
    while (it.next()) |entry| {
        if (!isSecretEnvironmentName(entry.key_ptr.*)) continue;
        if (entry.value_ptr.len < 8) continue;
        try out.append(gpa, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
    }
    return out.toOwnedSlice(gpa);
}

/// Replace every occurrence of any collected secret value in `text` with
/// [REDACTED:<NAME>]. Returns null when nothing matched, so the common case
/// costs one scan and zero allocations.
pub fn redactSecrets(gpa: std.mem.Allocator, secrets: []const Secret, text: []const u8) !?[]u8 {
    var current: ?[]u8 = null;
    errdefer if (current) |c| gpa.free(c);
    for (secrets) |secret| {
        const haystack: []const u8 = current orelse text;
        if (std.mem.indexOf(u8, haystack, secret.value) == null) continue;
        const marker = try std.fmt.allocPrint(gpa, "[REDACTED:{s}]", .{secret.name});
        defer gpa.free(marker);
        const replaced = try std.mem.replaceOwned(u8, gpa, haystack, secret.value, marker);
        if (current) |c| gpa.free(c);
        current = replaced;
    }
    return current;
}

/// Build the complete environment visible to a tool subprocess. Non-secret
/// process context is retained (PATH/HOME/locale/etc.); matching credentials
/// are omitted. Caller owns the returned map.
pub fn toolEnvironment(
    gpa: std.mem.Allocator,
    source: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(gpa);
    errdefer out.deinit();

    var it = source.iterator();
    while (it.next()) |entry| {
        if (isSecretEnvironmentName(entry.key_ptr.*)) continue;
        try out.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    return out;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn endsWithIgnoreCase(value: []const u8, suffix: []const u8) bool {
    return value.len >= suffix.len and std.ascii.eqlIgnoreCase(value[value.len - suffix.len ..], suffix);
}

fn hasComponentSequence(path: []const u8, expected: []const []const u8) bool {
    if (expected.len == 0) return true;
    var matched: usize = 0;
    var components = std.fs.path.componentIterator(path);
    while (components.next()) |component| {
        if (std.ascii.eqlIgnoreCase(component.name, expected[matched])) {
            matched += 1;
            if (matched == expected.len) return true;
        } else {
            matched = if (std.ascii.eqlIgnoreCase(component.name, expected[0])) 1 else 0;
        }
    }
    return false;
}

/// Component-boundary containment: true when `candidate` is `root` itself
/// or lexically below it. Both sides must already be normalized (and, at
/// enforcement boundaries, symlink-resolved).
pub fn isWithin(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, root, candidate)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 0 or candidate.len <= root.len) return false;
    if (std.fs.path.isSep(root[root.len - 1])) return true;
    return std.fs.path.isSep(candidate[root.len]);
}
