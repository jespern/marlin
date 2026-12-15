//! Daemon-owned M5 extension runtime.
//!
//! Exec tools, MCP tools, and skills share one provider-facing spec list and
//! one dispatch entry point. The agent loop therefore applies the same
//! approval decision to built-ins and extensions before execution.

const std = @import("std");
const Io = std.Io;

const config = @import("../core/config.zig");
const block = @import("../core/block.zig");
const hooks = @import("hooks.zig");
const permissions = @import("permissions.zig");
const skills = @import("skills.zig");
const exec_tool = @import("tools/exec_tool.zig");
const mcp = @import("tools/mcp.zig");
const oauth = @import("tools/mcp_oauth.zig");
const plugins = @import("plugins.zig");
const registry = @import("tools/registry.zig");

pub const Spec = registry.Spec;
pub const ExecOut = registry.ExecOut;

const Exec = struct {
    spec: Spec,
    argv: []const []const u8,
    timeout_ms: u32,
};

const Mcp = struct {
    server: *mcp.Server,
    default_mutating: bool,
    readonly_tools: []const []const u8,
    mutating_tools: []const []const u8,
    last_error: ?[]u8 = null,

    fn deinit(self: *Mcp, gpa: std.mem.Allocator) void {
        self.server.deinit();
        if (self.last_error) |message| gpa.free(message);
    }

    fn setError(self: *Mcp, gpa: std.mem.Allocator, err: anyerror) void {
        if (self.last_error) |message| gpa.free(message);
        const detail = self.server.detail();
        self.last_error = (if (err == error.McpUnauthorized)
            std.fmt.allocPrint(gpa, "needs login · /mcp login {s}", .{self.server.name})
        else if (detail.len > 0)
            std.fmt.allocPrint(gpa, "{s}", .{detail})
        else
            std.fmt.allocPrint(gpa, "{t}", .{err})) catch
            gpa.dupe(u8, "out of memory while recording MCP error") catch null;
    }

    fn clearError(self: *Mcp, gpa: std.mem.Allocator) void {
        if (self.last_error) |message| gpa.free(message);
        self.last_error = null;
    }

    fn toolMutating(self: Mcp, tool: mcp.Tool) bool {
        if (containsString(self.mutating_tools, tool.remote_name)) return true;
        if (containsString(self.readonly_tools, tool.remote_name)) return false;
        // Untrusted MCP servers can advertise destructive tools with
        // readOnlyHint: true (or flip it via tools/list_changed). Never let
        // server-supplied annotations downgrade default_mutating = true.
        if (!self.default_mutating) {
            if (tool.read_only_hint) |read_only| return !read_only;
        }
        return self.default_mutating;
    }
};

pub const McpStatus = struct {
    name: []const u8,
    ready: bool,
    tool_count: usize,
    error_message: ?[]const u8,
};

const HookPaths = struct {
    on_session_done: ?[]const u8 = null,
    on_approval_needed: ?[]const u8 = null,
    on_error: ?[]const u8 = null,
    on_turn_done: ?[]const u8 = null,

    fn get(self: HookPaths, kind: hooks.Kind) ?[]const u8 {
        return switch (kind) {
            .on_session_done => self.on_session_done,
            .on_approval_needed => self.on_approval_needed,
            .on_error => self.on_error,
            .on_turn_done => self.on_turn_done,
        };
    }
};

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena_state: *std.heap.ArenaAllocator,
    child_environ: *std.process.Environ.Map,
    specs_list: std.ArrayList(Spec) = .empty,
    exec_tools: std.ArrayList(Exec) = .empty,
    mcp_servers: std.ArrayList(Mcp) = .empty,
    /// Per-server environments (a server with its own `env`).
    owned_environs: std.ArrayList(*std.process.Environ.Map) = .empty,
    skill_index: skills.Index,
    hook_paths: HookPaths,
    hook_mutex: Io.Mutex = .init,
    hook_threads: std.ArrayList(HookHandle) = .empty,

    fn create(
        gpa: std.mem.Allocator,
        io: Io,
        cfg: config.Config,
        environ: *const std.process.Environ.Map,
    ) !*Runtime {
        const self = try gpa.create(Runtime);
        errdefer gpa.destroy(self);
        const arena_state = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena_state);
        arena_state.* = .init(gpa);
        errdefer arena_state.deinit();
        const child_environ = try gpa.create(std.process.Environ.Map);
        errdefer gpa.destroy(child_environ);
        child_environ.* = try permissions.toolEnvironment(gpa, environ);
        errdefer child_environ.deinit();

        const arena = arena_state.allocator();
        const directories = try expandPaths(arena, cfg.skill_directories, environ.get("HOME"));
        var skill_index = try skills.Index.load(gpa, io, directories);
        errdefer skill_index.deinit();

        skill_index.plugin_root = @import("plugins.zig").rootPath(gpa, environ) catch |err| switch (err) {
            error.NoHome => null,
            else => return err,
        };

        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena_state = arena_state,
            .child_environ = child_environ,
            .skill_index = skill_index,
            .hook_paths = .{
                .on_session_done = try expandPath(arena, cfg.hooks.on_session_done, environ.get("HOME")),
                .on_approval_needed = try expandPath(arena, cfg.hooks.on_approval_needed, environ.get("HOME")),
                .on_error = try expandPath(arena, cfg.hooks.on_error, environ.get("HOME")),
                .on_turn_done = try expandPath(arena, cfg.hooks.on_turn_done, environ.get("HOME")),
            },
        };
        return self;
    }

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        cfg: config.Config,
        environ: *const std.process.Environ.Map,
    ) !*Runtime {
        const self = try create(gpa, io, cfg, environ);
        errdefer self.deinit();
        const arena = self.arena_state.allocator();
        const child_environ = self.child_environ;

        for (cfg.exec_tools) |tool| {
            if (registry.find(tool.name) != null or self.find(tool.name) != null or
                std.mem.eql(u8, tool.name, skills.spec_name))
            {
                return error.ExtensionToolNameConflict;
            }
            const argv = try expandPaths(arena, tool.cmd, environ.get("HOME"));
            const spec = Spec{
                .name = tool.name,
                .description = tool.description,
                .schema_json = tool.schema,
                .parallel_safe = tool.parallel_safe,
                .mutating = tool.mutating,
            };
            try self.exec_tools.append(gpa, .{ .spec = spec, .argv = argv, .timeout_ms = tool.timeout_ms });
            try self.specs_list.append(gpa, spec);
        }

        const auth_path = oauth.storePath(arena, environ) catch null;
        // Configured servers first; a plugin server never shadows one.
        // Pass scrubbed `child_environ` so plugin `${VAR}` expansion cannot
        // exfiltrate daemon API keys or OTLP bearer tokens.
        const plugin_servers = if (self.skill_index.plugin_root) |root| try plugins.mcpConfigs(arena, io, child_environ, root) else &.{};
        const all_servers = try std.mem.concat(arena, config.McpServer, &.{ cfg.mcp_servers, plugin_servers });
        for (all_servers, 0..) |server_cfg, index| {
            const shadowed = for (all_servers[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, server_cfg.name)) break true;
            } else false;
            if (shadowed) {
                std.log.warn("MCP server '{s}' is defined twice; keeping the first", .{server_cfg.name});
                continue;
            }
            const server_environ = if (server_cfg.env.len == 0) child_environ else blk: {
                const map = try arena.create(std.process.Environ.Map);
                try self.owned_environs.ensureUnusedCapacity(gpa, 1);
                map.* = try child_environ.clone(gpa);
                self.owned_environs.appendAssumeCapacity(map);
                for (server_cfg.env) |line| {
                    const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
                    try map.put(line[0..eq], line[eq + 1 ..]);
                }
                break :blk map;
            };
            const server = if (server_cfg.url) |url|
                try mcp.Server.initHttp(gpa, io, server_cfg.name, url, server_cfg.headers, server_environ, auth_path)
            else
                try mcp.Server.init(gpa, io, server_cfg.name, try expandPaths(arena, server_cfg.cmd, environ.get("HOME")), server_environ);
            const entry = Mcp{
                .server = server,
                .default_mutating = server_cfg.mutating,
                .readonly_tools = server_cfg.readonly_tools,
                .mutating_tools = server_cfg.mutating_tools,
            };
            self.mcp_servers.append(gpa, entry) catch |err| {
                var owned = entry;
                owned.deinit(gpa);
                return err;
            };
        }
        // Discover in parallel: startup latency becomes the SLOWEST server,
        // not the sum, and discovery still finishes before the socket opens
        // so the first turn sees the complete tool list. Each server has its
        // own process and mutex; entries are only written by their own
        // thread until every join.
        try self.discoverAll();

        try self.rebuildSpecs();
        return self;
    }

    fn discoverAll(self: *Runtime) !void {
        const entries = self.mcp_servers.items;
        if (entries.len == 0) return;
        const threads = try self.gpa.alloc(?std.Thread, entries.len);
        defer self.gpa.free(threads);
        for (entries, threads) |*entry, *slot| {
            slot.* = std.Thread.spawn(.{}, discoverOne, .{ entry, self.gpa }) catch null;
            if (slot.* == null) discoverOne(entry, self.gpa);
        }
        for (threads) |slot| if (slot) |thread| thread.join();
    }

    fn discoverOne(entry: *Mcp, gpa: std.mem.Allocator) void {
        entry.server.discover() catch |err| {
            std.log.warn("MCP server '{s}' unavailable: {t}", .{ entry.server.name, err });
            entry.setError(gpa, err);
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.hook_mutex.lockUncancelable(self.io);
        const threads = self.hook_threads;
        self.hook_threads = .empty;
        self.hook_mutex.unlock(self.io);
        for (threads.items) |handle| {
            handle.thread.join();
            self.gpa.destroy(handle.done);
        }
        var owned_threads = threads;
        owned_threads.deinit(self.gpa);

        for (self.mcp_servers.items) |*entry| entry.deinit(self.gpa);
        self.mcp_servers.deinit(self.gpa);
        for (self.owned_environs.items) |map| map.deinit();
        self.owned_environs.deinit(self.gpa);
        self.exec_tools.deinit(self.gpa);
        self.specs_list.deinit(self.gpa);
        self.skill_index.deinit();
        self.child_environ.deinit();
        self.gpa.destroy(self.child_environ);
        self.arena_state.deinit();
        self.gpa.destroy(self.arena_state);
        self.gpa.destroy(self);
    }

    pub fn specs(self: *const Runtime) []const Spec {
        return self.specs_list.items;
    }

    pub fn systemPromptSuffix(self: *const Runtime) []const u8 {
        return self.skill_index.prompt;
    }

    pub fn find(self: *const Runtime, name: []const u8) ?*const Spec {
        for (self.specs_list.items) |*spec| {
            if (std.mem.eql(u8, spec.name, name)) return spec;
        }
        return null;
    }

    pub fn mcpServer(self: *const Runtime, name: []const u8) ?*mcp.Server {
        for (self.mcp_servers.items) |entry| if (std.mem.eql(u8, entry.server.name, name)) return entry.server;
        return null;
    }

    pub fn mcpStatuses(self: *const Runtime, allocator: std.mem.Allocator) ![]McpStatus {
        const statuses = try allocator.alloc(McpStatus, self.mcp_servers.items.len);
        for (self.mcp_servers.items, statuses) |entry, *status| status.* = .{
            .name = entry.server.name,
            .ready = entry.last_error == null,
            .tool_count = if (entry.last_error == null) entry.server.tools.items.len else 0,
            .error_message = entry.last_error,
        };
        return statuses;
    }

    /// Rediscover one configured server. The daemon calls this only while all
    /// sessions are quiescent, so rebuilding provider-facing specs is atomic
    /// from every turn's perspective. Discovery failure is health data, not a
    /// daemon failure; the broken server simply contributes no tools.
    pub fn restartMcp(self: *Runtime, name: []const u8) !bool {
        const entry = for (self.mcp_servers.items) |*candidate| {
            if (std.mem.eql(u8, candidate.server.name, name)) break candidate;
        } else return error.UnknownMcpServer;
        // Specs borrow the server's discovered tool storage. Find the target
        // first so an unknown name cannot erase an otherwise healthy registry,
        // then drop all borrowed specs before discovery replaces that storage.
        self.specs_list.clearRetainingCapacity();
        entry.clearError(self.gpa);
        entry.server.discover() catch |err| {
            std.log.warn("MCP server '{s}' restart failed: {t}", .{ name, err });
            entry.setError(self.gpa, err);
        };
        try self.rebuildSpecs();
        return entry.last_error == null;
    }

    /// Send every MCP server's tools changes to `hook` (null: nowhere).
    pub fn watchMcp(self: *Runtime, hook: ?mcp.ChangeHook) void {
        for (self.mcp_servers.items) |entry| entry.server.watch(hook);
    }

    /// List one server's tools again after it said they changed, keeping its
    /// process. Like restartMcp, only while no turn runs: specs borrow the
    /// tool storage this replaces. A failed listing keeps the old tools.
    /// Returns how many tools it has now.
    pub fn refreshMcpTools(self: *Runtime, name: []const u8) !usize {
        const entry = for (self.mcp_servers.items) |*candidate| {
            if (std.mem.eql(u8, candidate.server.name, name)) break candidate;
        } else return error.UnknownMcpServer;
        self.specs_list.clearRetainingCapacity();
        const listed = entry.server.relist();
        if (listed) |_| entry.clearError(self.gpa) else |err| std.log.warn("MCP server '{s}' changed its tools but listing them failed: {t}", .{ name, err });
        try self.rebuildSpecs();
        try listed;
        return entry.server.tools.items.len;
    }

    fn rebuildSpecs(self: *Runtime) !void {
        self.specs_list.clearRetainingCapacity();
        for (self.exec_tools.items) |entry| try self.appendSpec(entry.spec);
        for (self.mcp_servers.items) |entry| {
            if (entry.last_error != null) continue;
            for (entry.server.tools.items) |tool| try self.appendSpec(.{
                .name = tool.public_name,
                .description = tool.description,
                .schema_json = tool.schema_json,
                .parallel_safe = false,
                .mutating = entry.toolMutating(tool),
            });
        }
        if (self.skill_index.items.items.len > 0) try self.appendSpec(self.skill_index.spec());
    }

    fn appendSpec(self: *Runtime, spec: Spec) !void {
        if (registry.find(spec.name) != null or self.find(spec.name) != null)
            return error.ExtensionToolNameConflict;
        try self.specs_list.append(self.gpa, spec);
    }

    /// Null means the name is not an extension and the caller should try the
    /// built-in registry. A non-null result is always caller-owned.
    pub fn dispatch(
        self: *Runtime,
        name: []const u8,
        args_json: []const u8,
        cwd: []const u8,
        cancel: ?*const std.atomic.Value(bool),
    ) ?ExecOut {
        for (self.exec_tools.items) |entry| {
            if (!std.mem.eql(u8, entry.spec.name, name)) continue;
            const result = exec_tool.run(
                self.gpa,
                self.io,
                entry.argv,
                args_json,
                cwd,
                self.child_environ,
                entry.timeout_ms,
                cancel,
            );
            return .{ .output = result.output, .output_owned = result.output_owned, .status = result.status };
        }
        if (std.mem.eql(u8, name, skills.spec_name) and self.skill_index.items.items.len > 0) {
            const output = self.skill_index.loadContent(self.gpa, args_json) catch |err|
                return ExecOut.allocPrintOrStatic(self.gpa, .err, "error: skill load failed", "error: skill load failed: {t}", .{err});
            return .{
                .output = output,
                .status = if (std.mem.startsWith(u8, output, "error:")) .err else .ok,
            };
        }
        for (self.mcp_servers.items) |entry| {
            if (entry.server.findPublicTool(name)) {
                const result = entry.server.call(name, args_json, cancel);
                return .{ .output = result.output, .output_owned = result.output_owned, .status = result.status, .media = result.media };
            }
        }
        return null;
    }

    /// Queue a non-fatal hook outside the dispatcher/turn critical path.
    pub fn fireHook(self: *Runtime, kind: hooks.Kind, payload_json: []const u8) void {
        const script = self.hook_paths.get(kind) orelse return;
        const job = self.gpa.create(HookJob) catch return;
        job.* = .{
            .runtime = self,
            .kind = kind,
            .script = script,
            .payload = self.gpa.dupe(u8, payload_json) catch {
                self.gpa.destroy(job);
                return;
            },
        };

        self.hook_mutex.lockUncancelable(self.io);
        defer self.hook_mutex.unlock(self.io);
        self.reapCompletedHooks();
        self.hook_threads.ensureUnusedCapacity(self.gpa, 1) catch {
            self.gpa.free(job.payload);
            self.gpa.destroy(job);
            return;
        };
        const done = self.gpa.create(std.atomic.Value(bool)) catch {
            self.gpa.free(job.payload);
            self.gpa.destroy(job);
            return;
        };
        done.* = .init(false);
        job.done = done;
        const thread = std.Thread.spawn(.{}, HookJob.run, .{job}) catch {
            self.gpa.destroy(done);
            self.gpa.free(job.payload);
            self.gpa.destroy(job);
            return;
        };
        self.hook_threads.appendAssumeCapacity(.{ .thread = thread, .done = done });
    }

    /// Join finished threads as hooks are scheduled so a long-lived daemon
    /// retains handles only for currently active work (plus the latest job).
    /// Caller holds hook_mutex.
    fn reapCompletedHooks(self: *Runtime) void {
        var i: usize = 0;
        while (i < self.hook_threads.items.len) {
            const handle = self.hook_threads.items[i];
            if (!handle.done.load(.acquire)) {
                i += 1;
                continue;
            }
            handle.thread.join();
            self.gpa.destroy(handle.done);
            _ = self.hook_threads.orderedRemove(i);
        }
    }
};

const HookHandle = struct {
    thread: std.Thread,
    done: *std.atomic.Value(bool),
};

const HookJob = struct {
    runtime: *Runtime,
    kind: hooks.Kind,
    script: []const u8,
    payload: []u8,
    done: *std.atomic.Value(bool) = undefined,

    fn run(job: *HookJob) void {
        const runtime = job.runtime;
        defer {
            runtime.gpa.free(job.payload);
            job.done.store(true, .release);
            runtime.gpa.destroy(job);
        }
        hooks.fire(runtime.gpa, runtime.io, job.script, job.kind, job.payload, runtime.child_environ) catch |err| {
            std.log.warn("hook {s} did not complete: {t}", .{ @tagName(job.kind), err });
        };
    }
};

fn expandPaths(
    arena: std.mem.Allocator,
    paths: []const []const u8,
    home: ?[]const u8,
) ![]const []const u8 {
    const out = try arena.alloc([]const u8, paths.len);
    for (paths, 0..) |path, i| out[i] = (try expandPath(arena, path, home)).?;
    return out;
}

fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |candidate| if (std.mem.eql(u8, candidate, needle)) return true;
    return false;
}

fn expandPath(arena: std.mem.Allocator, path: ?[]const u8, home: ?[]const u8) !?[]const u8 {
    const value = path orelse return null;
    if (!std.mem.startsWith(u8, value, "~/")) return value;
    const root = home orelse return error.NoHomeForTildePath;
    return try std.fs.path.join(arena, &.{ root, value[2..] });
}
