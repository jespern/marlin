//! Tool registry (docs/ARCHITECTURE.md §7).
//!
//! A tool spec: name, JSON schema, parallel_safe, mutating. Sources: built-ins
//! (this dir; complete as of M2), exec tools (M5), MCP servers (M5). Dispatch
//! is uniform; the approval gate applies identically regardless of source —
//! it lives in the loop, driven by Spec.mutating + session policy.

const std = @import("std");
const Io = std.Io;

const block = @import("../../core/block.zig");
const permissions = @import("../permissions.zig");
const sandbox = @import("../sandbox.zig");
const network_policy = @import("../network_policy.zig");
const shell_network = @import("../shell_network.zig");
const bash = @import("bash.zig");
const files = @import("files.zig");
const search = @import("search.zig");
const fetch_tool = @import("fetch.zig");
const task = @import("task.zig");
const ask_user = @import("ask_user.zig");
const show_image = @import("show_image.zig");
const sessions_tool = @import("sessions.zig");
const plan = @import("plan.zig");

pub const Spec = struct {
    name: []const u8,
    description: []const u8,
    /// JSON schema for arguments, as a raw JSON string.
    schema_json: []const u8,
    /// Read-only tools may execute concurrently within a turn.
    parallel_safe: bool,
    /// Whether the tool mutates state (drives the default approval policy).
    mutating: bool,
};

/// Route conventional subprocess scratch/cache state into the sandbox's
/// existing writable temporary root. A command-local `VAR=value command`
/// assignment still wins in bash; inherited host cache paths cannot be used
/// because they sit outside the kernel write boundary.
pub fn configureSandboxEnvironment(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *std.process.Environ.Map,
    temp_root: []const u8,
) !void {
    const cache_root = try std.fs.path.join(gpa, &.{ temp_root, "cache" });
    defer gpa.free(cache_root);
    try Io.Dir.cwd().createDirPath(io, cache_root);
    try environ.put("TMPDIR", temp_root);
    try environ.put("XDG_CACHE_HOME", cache_root);
}

/// The built-in tool set (M2-complete, pi-minimalist).
pub const specs = [_]Spec{
    .{ .name = bash.spec_name, .description = bash.spec_description, .schema_json = bash.spec_schema, .parallel_safe = false, .mutating = true },
    .{ .name = files.read_spec_name, .description = files.read_spec_description, .schema_json = files.read_spec_schema, .parallel_safe = true, .mutating = false },
    .{ .name = files.write_spec_name, .description = files.write_spec_description, .schema_json = files.write_spec_schema, .parallel_safe = false, .mutating = true },
    .{ .name = files.edit_spec_name, .description = files.edit_spec_description, .schema_json = files.edit_spec_schema, .parallel_safe = false, .mutating = true },
    .{ .name = search.grep_spec_name, .description = search.grep_spec_description, .schema_json = search.grep_spec_schema, .parallel_safe = true, .mutating = false },
    .{ .name = search.glob_spec_name, .description = search.glob_spec_description, .schema_json = search.glob_spec_schema, .parallel_safe = true, .mutating = false },
    .{ .name = fetch_tool.spec_name, .description = fetch_tool.spec_description, .schema_json = fetch_tool.spec_schema, .parallel_safe = true, .mutating = false },
    .{ .name = plan.spec_name, .description = plan.spec_description, .schema_json = plan.spec_schema, .parallel_safe = false, .mutating = false },
    // Execution crosses back to the daemon dispatcher through RunOpts.on_task;
    // generic dispatch intentionally has no session/store access.
    .{ .name = task.spec_name, .description = task.spec_description, .schema_json = task.spec_schema, .parallel_safe = false, .mutating = false },
    .{ .name = task.batch_spec_name, .description = task.batch_spec_description, .schema_json = task.batch_spec_schema, .parallel_safe = false, .mutating = false },
    // Parks on the session's question gate; executed in loop.zig like task.
    .{ .name = ask_user.spec_name, .description = ask_user.spec_description, .schema_json = ask_user.spec_schema, .parallel_safe = false, .mutating = false },
    // Reads one image file; the transcript shows it inline.
    .{ .name = show_image.spec_name, .description = show_image.spec_description, .schema_json = show_image.spec_schema, .parallel_safe = true, .mutating = false },
    // Other sessions (sessions.zig): daemon-executed through RunOpts.on_agent_tool.
    // Never behind the approval gate (the hop limit bounds them); plan mode
    // and read-only children get only the reading half (loop.toolAllowed).
    sessionSpec(0),
    sessionSpec(1),
    sessionSpec(2),
    sessionSpec(3),
    sessionSpec(4),
};

fn sessionSpec(comptime i: usize) Spec {
    const s = sessions_tool.specs[i];
    return .{ .name = s.name, .description = s.description, .schema_json = s.schema, .parallel_safe = false, .mutating = false };
}

pub fn find(name: []const u8) ?*const Spec {
    // Case-insensitive: models with Claude-flavored training call `Bash` and
    // `Grep` despite the advertised lowercase names (observed live with
    // deepseek — two dead rounds of "unknown tool 'Bash'"). The caller
    // executes under the returned spec's canonical name.
    for (&specs) |*s| {
        if (std.ascii.eqlIgnoreCase(s.name, name)) return s;
    }
    // The same trained instinct reaches for Claude's names where marlin's
    // differ; map the classics rather than fail a round to spelling.
    const aliases = [_]struct { alias: []const u8, canonical: []const u8 }{
        .{ .alias = "read", .canonical = files.read_spec_name },
        .{ .alias = "write", .canonical = files.write_spec_name },
        .{ .alias = "webfetch", .canonical = fetch_tool.spec_name },
    };
    for (aliases) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.alias, name)) return find(entry.canonical);
    }
    return null;
}

/// Last-resort lookup for a name that matched no builtin or extension tool.
/// Models with their own chat templates leak markup into the name (GLM:
/// `task_batch</arg_value>`) or invent an MCP namespace for a builtin
/// (`mcp__tools__task_batch`, observed live with glm-5.3). Not part of
/// `find`: extension registration uses `find` to reject real collisions,
/// and a real `mcp__fs__read_file` must stay distinct from `read_file`.
pub fn repair(name: []const u8) ?*const Spec {
    var clean = name;
    if (std.mem.indexOfScalar(u8, clean, '<')) |i| clean = clean[0..i];
    clean = std.mem.trim(u8, clean, " \t\r\n\"'`");
    if (find(clean)) |s| return s;
    if (std.mem.startsWith(u8, clean, "mcp__")) {
        const rest = clean["mcp__".len..];
        const sep = std.mem.indexOf(u8, rest, "__") orelse return null;
        return find(rest[sep + 2 ..]);
    }
    return null;
}

pub const ExecOut = struct {
    output: []const u8,
    status: block.ToolStatus,
    output_owned: bool = true,
    payload_bytes: ?u64 = null,
    media: []MediaOutput = &.{},
    plan_items: ?[]block.PlanItem = null,

    pub fn static(output: []const u8, status: block.ToolStatus) ExecOut {
        return .{ .output = output, .status = status, .output_owned = false };
    }

    pub fn allocPrintOrStatic(
        gpa: std.mem.Allocator,
        status: block.ToolStatus,
        fallback: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) ExecOut {
        const text = std.fmt.allocPrint(gpa, fmt, args) catch return static(fallback, status);
        return .{ .output = text, .status = status };
    }

    pub fn deinit(self: ExecOut, gpa: std.mem.Allocator) void {
        if (self.output_owned) gpa.free(self.output);
        for (self.media) |item| item.deinit(gpa);
        if (self.media.len > 0) gpa.free(self.media);
        if (self.plan_items) |items| {
            for (items) |item| gpa.free(@constCast(item.step));
            gpa.free(items);
        }
    }
};

pub const MediaOutput = struct {
    bytes: []u8,
    mime: []u8,
    name: []u8,

    pub fn deinit(self: MediaOutput, gpa: std.mem.Allocator) void {
        gpa.free(self.bytes);
        gpa.free(self.mime);
        gpa.free(self.name);
    }
};

/// Execute a tool by name with raw (repaired) JSON args. Unknown tools and
/// argument parse failures are returned as error-text results — tool errors
/// are data the model reacts to, never harness crashes.
pub fn dispatch(
    gpa: std.mem.Allocator,
    io: Io,
    name: []const u8,
    args_json: []const u8,
    cwd: []const u8,
    source_environ: ?*const std.process.Environ.Map,
    sandbox_options: sandbox.Options,
    policy: ?*const network_policy.Policy,
    cancel: ?*std.atomic.Value(bool),
) ExecOut {
    // bash and the rg-backed grep path are the current tool subprocesses.
    // Build their environment here so new subprocess-backed tools have one
    // obvious boundary to reuse.
    var child_environ: std.process.Environ.Map = undefined;
    var has_child_environ = false;
    defer if (has_child_environ) child_environ.deinit();
    if (source_environ != null and
        (std.mem.eql(u8, name, bash.spec_name) or std.mem.eql(u8, name, search.grep_spec_name)))
    {
        child_environ = permissions.toolEnvironment(gpa, source_environ.?) catch |e| {
            return errOut(gpa, e);
        };
        has_child_environ = true;
    }
    if (has_child_environ and sandbox_options.backend != .unavailable) {
        const temp_root = sandbox_options.temp_root orelse {
            return ExecOut.static("error: sandbox temp root unavailable", .err);
        };
        configureSandboxEnvironment(gpa, io, &child_environ, temp_root) catch |e| {
            return errOut(gpa, e);
        };
    }
    const child_environ_ptr: ?*const std.process.Environ.Map = if (has_child_environ) &child_environ else null;

    if (std.mem.eql(u8, name, bash.spec_name)) {
        const parsed = parseArgs(bash.Args, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        if (policy) |active| {
            var blocked = shell_network.inspect(gpa, parsed.value.command, active) catch |e| {
                return errOut(gpa, e);
            };
            if (blocked) |*denied| {
                defer denied.deinit(gpa);
                return ExecOut.allocPrintOrStatic(
                    gpa,
                    .denied,
                    "error: network policy blocked bash command; shell command was not run",
                    "error: network policy blocked bash command '{s}' from connecting to '{s}' via {s} (matched {s}); shell command was not run",
                    .{ denied.tool, denied.host, denied.source, denied.domain },
                );
            }
        }
        const r = bash.run(gpa, io, parsed.value, cwd, child_environ_ptr, sandbox_options, cancel) catch |e| {
            if (e == error.Cancelled) return ExecOut.static("command interrupted by user", .interrupted);
            return errOut(gpa, e);
        };
        if (r.exit_code != 0) {
            const with_code = std.fmt.allocPrint(gpa, "{s}\n[exit code: {d}]", .{ r.output, r.exit_code }) catch
                return .{ .output = r.output, .status = .err };
            gpa.free(r.output);
            return .{ .output = with_code, .status = .err };
        }
        return .{ .output = r.output, .status = .ok };
    }
    if (std.mem.eql(u8, name, show_image.spec_name)) {
        const parsed = parseArgs(show_image.Args, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return show_image.run(gpa, io, parsed.value, cwd);
    }
    if (std.mem.eql(u8, name, files.read_spec_name)) {
        const parsed = parseArgs(files.ReadArgs, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return cancellableTextResult(files.readFileCancelable(gpa, io, parsed.value, cwd, cancel), gpa);
    }
    if (std.mem.eql(u8, name, files.write_spec_name)) {
        const parsed = parseArgs(files.WriteArgs, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return cancellableTextResult(files.writeFileCancelable(gpa, io, parsed.value, cwd, cancel), gpa);
    }
    if (std.mem.eql(u8, name, files.edit_spec_name)) {
        const parsed = parseArgs(files.EditArgs, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return cancellableTextResult(files.editFileCancelable(gpa, io, parsed.value, cwd, cancel), gpa);
    }
    if (std.mem.eql(u8, name, search.grep_spec_name)) {
        const parsed = parseArgs(search.GrepArgs, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return cancellableTextResult(search.grep(gpa, io, parsed.value, cwd, child_environ_ptr, cancel), gpa);
    }
    if (std.mem.eql(u8, name, search.glob_spec_name)) {
        const parsed = parseArgs(search.GlobArgs, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        return cancellableTextResult(search.glob(gpa, io, parsed.value, cwd, cancel), gpa);
    }
    if (std.mem.eql(u8, name, fetch_tool.spec_name)) {
        const parsed = parseArgs(fetch_tool.Args, gpa, args_json) orelse return argError(gpa, args_json);
        defer parsed.deinit();
        var payload_bytes: u64 = 0;
        var result = cancellableTextResult(fetch_tool.fetch(gpa, io, source_environ, parsed.value, policy, cancel, &payload_bytes), gpa);
        if (result.status == .ok) result.payload_bytes = payload_bytes;
        return result;
    }
    if (std.mem.eql(u8, name, plan.spec_name)) {
        const result = plan.run(gpa, args_json);
        return .{
            .output = result.output,
            .output_owned = result.output_owned,
            .status = result.status,
            .plan_items = result.items,
        };
    }
    return ExecOut.allocPrintOrStatic(gpa, .err, "error: unknown tool", "error: unknown tool '{s}'", .{name});
}

fn parseArgs(comptime T: type, gpa: std.mem.Allocator, args_json: []const u8) ?std.json.Parsed(T) {
    return std.json.parseFromSlice(T, gpa, args_json, .{ .ignore_unknown_fields = true }) catch null;
}

/// Convention: tool fns return `![]u8` where the text itself carries
/// "error: ..." for model-visible failures.
fn textResult(out_or_err: anyerror![]u8, gpa: std.mem.Allocator) ExecOut {
    const out = out_or_err catch |e| return errOut(gpa, e);
    const is_err = std.mem.startsWith(u8, out, "error:");
    return .{ .output = out, .status = if (is_err) .err else .ok };
}

fn cancellableTextResult(out_or_err: anyerror![]u8, gpa: std.mem.Allocator) ExecOut {
    const out = out_or_err catch |e| {
        if (e == error.Cancelled) return ExecOut.static("tool interrupted by user", .interrupted);
        return errOut(gpa, e);
    };
    const is_err = std.mem.startsWith(u8, out, "error:");
    return .{ .output = out, .status = if (is_err) .err else .ok };
}

fn argError(gpa: std.mem.Allocator, args_json: []const u8) ExecOut {
    return ExecOut.allocPrintOrStatic(
        gpa,
        .err,
        "error: could not parse tool arguments as JSON",
        "error: could not parse tool arguments as JSON. Got: {s}\nRe-issue the call with valid JSON matching the schema.",
        .{args_json[0..@min(args_json.len, 500)]},
    );
}

fn errOut(gpa: std.mem.Allocator, e: anyerror) ExecOut {
    return ExecOut.allocPrintOrStatic(gpa, .err, "error: out of memory", "error: {t}", .{e});
}

// ---------------------------------------------------------------- tests --
