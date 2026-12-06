//! Configuration: ~/.config/marlin/config.toml → an owned Config view.
//!
//! `Loaded` owns every dynamic slice referenced by `Config`; keep it alive
//! for as long as the daemon or client uses the value.

const std = @import("std");
const Io = std.Io;
const Effort = @import("effort.zig").Effort;
const credentials = @import("credentials.zig");
const toml = @import("config_toml.zig");
const visual_effect = @import("visual_effect.zig");

pub const ExecTool = toml.ExecTool;
pub const McpServer = toml.McpServer;
pub const Council = toml.Council;
pub const Provider = toml.Provider;
pub const Hooks = toml.Hooks;
pub const Policy = toml.Policy;

pub const Config = struct {
    /// The daemon completed the first-run backend/authentication flow. An
    /// absent value deliberately stays false so a genuinely fresh install
    /// enters setup, while clients with existing sessions are grandfathered.
    setup_completed: bool = false,
    /// Shared guest invocation ceiling; zero disables the deadline.
    guest_max_runtime_ms: u64 = 4 * 60 * 60 * 1000,
    /// Claude Code guests compact their context once it reaches this many
    /// tokens (CLAUDE_CODE_AUTO_COMPACT_WINDOW); 0 leaves it to Claude Code,
    /// which on a 1M-token model waits until the window is nearly full.
    /// Every request rereads the whole context, and every cache miss
    /// rewrites it, so a long-lived session costs in proportion to it.
    guest_autocompact_tokens: u64 = 300_000,
    model_default: []const u8 = "openrouter/anthropic/claude-sonnet-4.5",
    model_compaction: ?[]const u8 = null, // null → use model_default
    /// `.auto` omits the request parameter and preserves the model default.
    effort_default: Effort = .auto,
    /// OpenRouter otherwise prioritizes price. Throughput routing is the
    /// interactive-agent default; null restores OpenRouter's own policy.
    openrouter_sort: ?[]const u8 = "throughput",

    /// Model picker list (/model with no args). Curated, not fetched:
    /// OpenRouter exposes 300+ models and a dump of that is not a picker.
    /// User-defined favorites replace these defaults when present in TOML.
    model_favorites: []const []const u8 = &.{
        // Delegated guest sessions use the official binaries and their
        // existing subscription login. Aliases remain owned by each guest.
        "codex/default",
        "claudecode/fable",
        "claudecode/sonnet",
        "openrouter/anthropic/claude-sonnet-4.5",
        "openrouter/anthropic/claude-opus-4.5",
        "openrouter/openai/gpt-5.2",
        "openrouter/google/gemini-2.5-pro",
        "openrouter/x-ai/grok-4.6",
        "openrouter/deepseek/deepseek-v4",
        "openrouter/z-ai/glm-5.3",
        "openrouter/moonshotai/kimi-k3",
    },

    /// Context engine (docs/ARCHITECTURE.md §6).
    output_headroom_tokens: u32 = 16_000,
    compaction_headroom_tokens: u32 = 8_000,
    inline_tool_cap_bytes: u32 = 8_000,
    prune_protect_tokens: u32 = 40_000, // OpenCode constants
    prune_min_reclaim_tokens: u32 = 20_000,

    /// Approval defaults (docs/ARCHITECTURE.md §7).
    mutating_tools_policy: Policy = .ask,
    readonly_tools_policy: Policy = .auto,

    /// Capability permissions (docs/PERMISSIONS.md). Secret environment
    /// isolation is unconditional; this flag gates the capability
    /// approval/enforcement flow. On by default: every enforcement-affecting
    /// surface is canary-gated and fails closed to legacy ask behavior, so
    /// the flag only changes behavior on a platform whose sandbox proved
    /// itself at daemon startup. MARLIN_PERMISSIONS=0 opts out.
    permissions_enabled: bool = true,

    /// Allow-by-default hostname policy for Marlin-owned network tools.
    /// Values are comma-separated catalog ids/domains. An explicit deny wins;
    /// an explicit allow overrides subscribed feed matches.
    network_blocklists: ?[]const u8 = null,
    network_allow: ?[]const u8 = null,
    network_deny: ?[]const u8 = null,

    /// Process-boundary extensions (M5). All slices are owned by `Loaded`.
    exec_tools: []const ExecTool = &.{},
    mcp_servers: []const McpServer = &.{},
    councils: []const Council = &.{},
    /// Additional OpenAI-compatible endpoints and optional overrides for
    /// built-in providers. Secrets stay in the named environment variable.
    providers: []const Provider = &.{},
    /// Voice dictation ([voice], written by /voice setup). Dormant until
    /// enabled; nothing else in marlin mentions its dependencies.
    voice_enabled: bool = false,
    voice_engine: []const u8 = "",
    voice_mode: []const u8 = "ptt",
    voice_model: []const u8 = "",
    voice_stt_bin: []const u8 = "",
    hooks: Hooks = .{},
    skill_directories: []const []const u8 = &.{},

    /// Workspace layer (docs/WORKSPACE.md): COW shadow snapshots and write
    /// leases. Independent of permissions and OFF until M4.5 lands.
    workspace_enabled: bool = false,

    /// Daemon-managed web companion (phone PWA and `POST /mcp`). OFF by default
    /// so shared machines never expose an unauthenticated loopback control
    /// surface unless opted in. `/web enable` or `[web] enabled = true` (or
    /// `MARLIN_WEB=1` for a one-off) starts it on loopback; requests under a
    /// `hosts` name or through a proxy require a paired device (mobile/pairing.zig).
    web_enabled: bool = false,
    web_port: u16 = 8377,

    /// Addresses the bridge listens on. Loopback by default; list loopback
    /// alongside a specific LAN address (e.g. `["127.0.0.1", "172.16.1.42"]`)
    /// or use `"0.0.0.0"` with `proxy` so a reverse proxy can reach it
    /// (docs/MOBILE.md).
    web_listen: []const []const u8 = &.{"127.0.0.1"},
    /// Public names the bridge answers to besides loopback, e.g.
    /// ["marlin.example.com"]. A request under one of these names must carry
    /// a paired device cookie; the first is the address /web advertises.
    web_hosts: []const []const u8 = &.{},
    /// When set, the only non-loopback peer allowed to connect: the reverse
    /// proxy that terminates HTTPS. Its X-Forwarded-For names the client in
    /// the access log.
    web_proxy: ?[]const u8 = null,
    /// Standards-based phone push via the bounded `marlin _push` helper.
    /// On by default: it is inert until a phone actually subscribes, and the
    /// subscribe surface is the web UI, which the user already reached.
    /// `[web] push = false` turns it off.
    web_push: bool = true,

    /// Advertise this daemon on the LAN as `_marlin._tcp` (Bonjour, via the
    /// system responder) so `marlin discover` on another machine lists it:
    /// name, `.local` host, version, ssh user, live session count. Visibility
    /// only — attaching is still ssh. `[discovery] enabled = false` or
    /// `MARLIN_DISCOVERY=0` turns it off.
    discovery_enabled: bool = true,

    /// Automatic idle SQLite maintenance (`[storage]`). Orphan blobs, expired
    /// telemetry rows, incremental vacuum, and a passive WAL checkpoint run
    /// when the daemon is idle and at least `storage_gc_interval_hours` have
    /// elapsed. Setting `auto_gc = false` pauses automatic sweeps without
    /// wiping retention windows.
    storage_auto_gc: bool = true,
    storage_gc_interval_hours: u32 = 24,
    /// Days of finished `telemetry_*` rows to retain (0 keeps forever).
    /// Unexported turns are preserved when OTLP export is active.
    storage_telemetry_retention_days: u32 = 30,
    /// Days to retain referenced full tool-output bodies before demoting to
    /// tombstones during auto-GC (0 keeps all referenced bodies forever).
    storage_blob_retention_days: u32 = 0,

    /// How long a daemon handing over to its successor (`/reboot`) waits for
    /// each moved client to arrive before exiting anyway (`[reboot]
    /// handover_wait = "60s"`). Clients that miss it reconnect normally.
    reboot_handover_wait_ms: u64 = 60_000,

    /// TUI chrome (`[ui]`): the top tab strip. Toggleable live via /config;
    /// the daemon serializes persistence through setUiTabBar.
    ui_tab_bar: bool = true,
    /// Terminal bell (BEL) when a NON-focused session parks on an approval —
    /// the one out-of-band signal a multiplexer owes you while you look
    /// elsewhere. `[ui] bell = false` / `/config bell off` silences it.
    ui_bell: bool = true,
    /// Reveal a streaming reply row by row at 60 fps instead of showing each
    /// finished line at once. `[ui] stream_pacing = true` / `/config pacing on`.
    ui_stream_pacing: bool = false,
    /// A turn another session starts asks the agent to end it with one short
    /// line for the user, not a repeat of what it sent: the user reads that
    /// session later. `[ui] brief_agent_replies = false` / `/config brief off`.
    ui_brief_agent_replies: bool = true,
    /// Client-local inactivity delay before an opaque effect. Zero is off.
    ui_screensaver_after_ms: u64 = 0,
    ui_screensaver_effect: []const u8 = "matrix",
    /// The key that precedes Marlin commands in a shell session ("ctrl+b").
    ui_shell_prefix: []const u8 = "ctrl+b",
};

pub fn defaults() Config {
    return .{};
}

pub fn parseDurationMs(value: []const u8) !u64 {
    return toml.parseDurationMs(value);
}

/// "300k", "1m", "250000", or "off" (0).
pub fn parseTokenCount(value: []const u8) !u64 {
    return toml.parseTokenCount(value);
}

/// "300k", "1.5m" style; "off" for 0.
pub fn formatTokenCount(buf: []u8, tokens: u64) ![]const u8 {
    if (tokens == 0) return "off";
    if (tokens % 1_000_000 == 0) return std.fmt.bufPrint(buf, "{d}m", .{tokens / 1_000_000});
    if (tokens % 1_000 == 0) return std.fmt.bufPrint(buf, "{d}k", .{tokens / 1_000});
    return std.fmt.bufPrint(buf, "{d}", .{tokens});
}

pub fn formatDuration(buf: []u8, duration_ms: u64) ![]const u8 {
    if (duration_ms == 0) return "off";
    if (duration_ms % std.time.ms_per_s != 0) return error.InvalidDuration;
    if (duration_ms % std.time.ms_per_hour == 0)
        return std.fmt.bufPrint(buf, "{d}h", .{duration_ms / std.time.ms_per_hour});
    if (duration_ms % std.time.ms_per_min == 0)
        return std.fmt.bufPrint(buf, "{d}m", .{duration_ms / std.time.ms_per_min});
    return std.fmt.bufPrint(buf, "{d}s", .{duration_ms / std.time.ms_per_s});
}

/// Defaults plus environment overrides, primarily for focused tests and the
/// rollout compatibility layer. Normal daemon startup uses `load` below.
pub fn fromEnviron(environ: *const std.process.Environ.Map) Config {
    var c = defaults();
    applyEnviron(&c, environ);
    return c;
}

fn applyEnviron(c: *Config, environ: *const std.process.Environ.Map) void {
    if (environ.get("MARLIN_PERMISSIONS")) |v| {
        c.permissions_enabled = std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true");
    }
    if (environ.get("MARLIN_WEB")) |v| {
        c.web_enabled = std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true");
    }
    if (environ.get("MARLIN_DISCOVERY")) |v| {
        c.discovery_enabled = std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true");
    }
    if (environ.get("MARLIN_NETWORK_BLOCKLISTS")) |value| c.network_blocklists = value;
    if (environ.get("MARLIN_NETWORK_ALLOW")) |value| c.network_allow = value;
    if (environ.get("MARLIN_NETWORK_DENY")) |value| c.network_deny = value;
    if (environ.get("MARLIN_OPENROUTER_SORT")) |value| {
        c.openrouter_sort = if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "none")) null else value;
    }
}

pub const Loaded = struct {
    gpa: std.mem.Allocator,
    arena_state: *std.heap.ArenaAllocator,
    value: Config,

    pub fn deinit(self: *Loaded) void {
        self.arena_state.deinit();
        self.gpa.destroy(self.arena_state);
        self.* = undefined;
    }
};

pub const starter_config =
    \\# Marlin starter configuration. Existing files are never rewritten.
    \\# See docs/PERMISSIONS.md for network policy scope and overrides.
    \\
    \\[network]
    \\blocklists = "hagezi-tif-mini"
    \\
;

/// Load the XDG-aware config file once. A missing file is initialized with a
/// sparse starter configuration; a present malformed file fails startup rather
/// than silently running with a different tool or approval policy than intended.
pub fn load(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !Loaded {
    const arena_state = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena_state);
    arena_state.* = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = defaults();
    const config_dir = try credentials.configDir(arena, environ);
    const default_skills = try std.fs.path.join(arena, &.{ config_dir, "skills" });
    const skill_dirs = try arena.alloc([]const u8, if (environ.get("HOME") != null) 2 else 1);
    skill_dirs[0] = default_skills;
    if (environ.get("HOME")) |home_dir|
        skill_dirs[1] = try std.fs.path.join(arena, &.{ home_dir, ".agents", "skills" });
    cfg.skill_directories = skill_dirs;

    const path = try std.fs.path.join(arena, &.{ config_dir, "config.toml" });
    const cwd = Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(io, path, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => blk: {
            var atomic = try cwd.createFileAtomic(io, path, .{ .make_path = true });
            defer atomic.deinit(io);
            try atomic.file.writeStreamingAll(io, starter_config);
            atomic.link(io) catch |link_err| switch (link_err) {
                error.PathAlreadyExists => {},
                else => return link_err,
            };
            break :blk try cwd.readFileAlloc(io, path, arena, .limited(2 * 1024 * 1024));
        },
        else => return err,
    };
    const doc = try toml.parse(arena, bytes);
    applyDocument(&cfg, doc);
    // Environment is the final override layer during the M3.5 rollout.
    applyEnviron(&cfg, environ);
    try validate(gpa, cfg);
    return .{ .gpa = gpa, .arena_state = arena_state, .value = cfg };
}

const max_config_bytes = 2 * 1024 * 1024;

/// Read the exact config bytes so daemon-owned MCP edits can be rolled back if
/// rebuilding the live extension registry fails.
pub fn readRawAlloc(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) ![]u8 {
    const dir = try credentials.configDir(gpa, environ);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "config.toml" });
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes));
}

/// Replace config.toml atomically. Readers see either the complete old file or
/// the complete new file, never a partially written MCP table.
pub fn replaceRaw(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    bytes: []const u8,
) !void {
    if (bytes.len > max_config_bytes) return error.StreamTooLong;
    const dir = try credentials.configDir(gpa, environ);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "config.toml" });
    defer gpa.free(path);
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn addMcpServer(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
    cmd: []const []const u8,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try addMcpServerText(gpa, current, name, cmd);
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

pub fn removeMcpServer(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try removeMcpServerText(gpa, current, name);
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

/// Persist one `[ui]` boolean (`tab_bar`, `bell`, `stream_pacing`,
/// `brief_agent_replies`), editing the user's
/// config.toml surgically: replace the existing key line, insert it into an
/// existing [ui] table, or append a fresh table — everything else stays
/// byte-for-byte, and the result must reparse before it may replace the file.
pub fn setUiFlag(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    key: []const u8,
    enabled: bool,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try setScalarText(gpa, current, "ui", key, if (enabled) "true" else "false");
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

/// Persist `[web] enabled` — the durable half of /web enable|disable. The
/// same surgical single-key edit as setUiFlag: everything else in the user's
/// config.toml stays byte-for-byte.
pub fn setWebEnabled(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    enabled: bool,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try setScalarText(gpa, current, "web", "enabled", if (enabled) "true" else "false");
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

pub fn canonicalScreensaverEffect(value: []const u8) ![]const u8 {
    const kind = visual_effect.Kind.parse(value) orelse return error.InvalidScreensaverEffect;
    if (!kind.configurable()) return error.InvalidScreensaverEffect;
    return kind.name();
}

pub fn validateScreensaverEffect(value: []const u8) !void {
    _ = try canonicalScreensaverEffect(value);
}

/// Persist the client-local screensaver timeout and effect in one atomic edit.
pub fn setUiScreensaver(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    duration: []const u8,
    effect_name: []const u8,
) !void {
    _ = try parseDurationMs(duration);
    const canonical_effect = try canonicalScreensaverEffect(effect_name);
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);

    var duration_literal: std.ArrayList(u8) = .empty;
    defer duration_literal.deinit(gpa);
    try appendTomlString(&duration_literal, gpa, duration);
    const with_duration = try setScalarText(gpa, current, "ui", "screensaver_after", duration_literal.items);
    defer gpa.free(with_duration);

    var effect_literal: std.ArrayList(u8) = .empty;
    defer effect_literal.deinit(gpa);
    try appendTomlString(&effect_literal, gpa, canonical_effect);
    const updated = try setScalarText(gpa, with_duration, "ui", "screensaver_effect", effect_literal.items);
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

/// Persist the result of the provider onboarding flow in one atomic config
/// replacement. Secrets are intentionally absent; the daemon writes those to
/// the separate 0600 credentials file before calling this helper.
pub fn setProviderSetup(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    model: []const u8,
    provider_name: []const u8,
    base_url: []const u8,
    api_key_env: []const u8,
) !void {
    if (model.len == 0 or std.mem.indexOfScalar(u8, model, '/') == null)
        return error.InvalidSetupModel;
    if (provider_name.len > 0) {
        try validateToolName(provider_name);
        if (std.mem.eql(u8, provider_name, "claudecode") or std.mem.eql(u8, provider_name, "codex") or
            std.mem.eql(u8, provider_name, "muse") or std.mem.eql(u8, provider_name, "agy"))
            return error.ReservedProviderName;
        if (base_url.len > 0 and
            !(std.mem.startsWith(u8, base_url, "http://") or std.mem.startsWith(u8, base_url, "https://")))
            return error.InvalidProviderBaseUrl;
        try validateApiKeyEnv(api_key_env);
    }

    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);

    var model_literal: std.ArrayList(u8) = .empty;
    defer model_literal.deinit(gpa);
    try appendTomlString(&model_literal, gpa, model);
    const with_model = try setScalarText(gpa, current, "model", "default", model_literal.items);
    defer gpa.free(with_model);
    const with_setup = try setScalarText(gpa, with_model, "setup", "completed", "true");
    defer gpa.free(with_setup);

    var updated: ?[]u8 = try gpa.dupe(u8, with_setup);
    defer if (updated) |bytes| gpa.free(bytes);
    if (provider_name.len > 0) {
        const section = try std.fmt.allocPrint(gpa, "providers.{s}", .{provider_name});
        defer gpa.free(section);
        if (base_url.len > 0) {
            var literal: std.ArrayList(u8) = .empty;
            defer literal.deinit(gpa);
            try appendTomlString(&literal, gpa, base_url);
            const next = try setScalarText(gpa, updated.?, section, "base_url", literal.items);
            gpa.free(updated.?);
            updated = next;
        }
        var key_literal: std.ArrayList(u8) = .empty;
        defer key_literal.deinit(gpa);
        try appendTomlString(&key_literal, gpa, api_key_env);
        const next = try setScalarText(gpa, updated.?, section, "api_key_env", key_literal.items);
        gpa.free(updated.?);
        updated = next;
    }

    // Parsing catches malformed generated TOML; full config validation also
    // catches a custom provider missing its URL or credential declaration.
    var verify_arena = std.heap.ArenaAllocator.init(gpa);
    defer verify_arena.deinit();
    const doc = try toml.parse(verify_arena.allocator(), updated.?);
    var cfg = defaults();
    applyDocument(&cfg, doc);
    try validate(gpa, cfg);
    try replaceRaw(gpa, io, environ, updated.?);
}

/// Set `key = value` inside `[section]` of a TOML document, preserving all
/// other bytes. Section/key matching mirrors the parser (trimmed lines,
/// comments stripped); the produced text is parse-verified by the caller's
/// value being a valid literal and a final toml.parse here.
pub fn setScalarText(
    gpa: std.mem.Allocator,
    current: []const u8,
    section: []const u8,
    key: []const u8,
    value: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var in_section = false;
    var replaced = false;
    var offset: usize = 0;
    while (offset < current.len) {
        const line_end = std.mem.indexOfScalarPos(u8, current, offset, '\n') orelse current.len;
        const next = if (line_end < current.len) line_end + 1 else line_end;
        const raw = current[offset..line_end];
        const line = std.mem.trim(u8, raw, " \t\r");

        if (line.len > 0 and line[0] == '[') {
            if (in_section and !replaced) {
                // Leaving the target section without having found the key:
                // insert it at the section's end, before this next header.
                try out.print(gpa, "{s} = {s}\n", .{ key, value });
                replaced = true;
            }
            const header = std.mem.trim(u8, std.mem.trim(u8, line, "[]"), " \t");
            in_section = std.mem.eql(u8, header, section);
        } else if (in_section and !replaced) {
            if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                const line_key = std.mem.trim(u8, line[0..eq], " \t");
                if (std.mem.eql(u8, line_key, key)) {
                    try out.print(gpa, "{s} = {s}\n", .{ key, value });
                    replaced = true;
                    offset = next;
                    continue;
                }
            }
        }
        try out.appendSlice(gpa, current[offset..next]);
        if (next == line_end and line_end == current.len and raw.len > 0) try out.append(gpa, '\n');
        offset = next;
    }
    if (!replaced) {
        if (in_section) {
            // Section was the last one in the file; append the key to it.
            try out.print(gpa, "{s} = {s}\n", .{ key, value });
        } else {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
            if (out.items.len > 0) try out.append(gpa, '\n');
            try out.print(gpa, "[{s}]\n{s} = {s}\n", .{ section, key, value });
        }
    }

    var verify_arena = std.heap.ArenaAllocator.init(gpa);
    defer verify_arena.deinit();
    _ = try toml.parse(verify_arena.allocator(), out.items);
    return out.toOwnedSlice(gpa);
}

/// Define or replace a named review council (durable [[council]] table).
/// Replace semantics make /council set the edit verb too.
pub fn setCouncil(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
    models: []const []const u8,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try setCouncilText(gpa, current, name, models);
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

pub fn removeCouncil(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const updated = try removeCouncilText(gpa, current, name);
    defer gpa.free(updated);
    try replaceRaw(gpa, io, environ, updated);
}

/// Persist the complete [voice] section (replace-or-append): /voice setup
/// owns every key, so whole-section replacement keeps hand edits from
/// half-surviving a re-setup.
pub fn setVoice(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    enabled: bool,
    engine: []const u8,
    mode: []const u8,
    model: []const u8,
    stt_bin: []const u8,
) !void {
    const current = try readRawAlloc(gpa, io, environ);
    defer gpa.free(current);
    const without = try removeSectionText(gpa, current, "[voice]");
    defer gpa.free(without);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, without);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
    if (out.items.len > 0) try out.append(gpa, '\n');
    try out.print(gpa, "[voice]\nenabled = {}\n", .{enabled});
    try out.appendSlice(gpa, "engine = ");
    try appendTomlString(&out, gpa, engine);
    try out.appendSlice(gpa, "\nmode = ");
    try appendTomlString(&out, gpa, mode);
    if (model.len > 0) {
        try out.appendSlice(gpa, "\nmodel = ");
        try appendTomlString(&out, gpa, model);
    }
    try out.appendSlice(gpa, "\nstt_bin = ");
    try appendTomlString(&out, gpa, stt_bin);
    try out.append(gpa, '\n');

    var verify_arena = std.heap.ArenaAllocator.init(gpa);
    defer verify_arena.deinit();
    _ = try toml.parse(verify_arena.allocator(), out.items);
    try replaceRaw(gpa, io, environ, out.items);
}

/// Remove one `[section]` (header through the line before the next header).
/// Absent section returns the input unchanged.
pub fn removeSectionText(gpa: std.mem.Allocator, current: []const u8, header: []const u8) ![]u8 {
    var offset: usize = 0;
    while (offset < current.len) {
        const line_end = std.mem.indexOfScalarPos(u8, current, offset, '\n') orelse current.len;
        const next = if (line_end < current.len) line_end + 1 else line_end;
        const line = std.mem.trim(u8, current[offset..line_end], " \t\r");
        if (!std.mem.eql(u8, line, header)) {
            offset = next;
            continue;
        }
        var section_end = next;
        while (section_end < current.len) {
            const candidate_end = std.mem.indexOfScalarPos(u8, current, section_end, '\n') orelse current.len;
            const candidate = std.mem.trim(u8, current[section_end..candidate_end], " \t\r");
            if (candidate.len > 0 and candidate[0] == '[') break;
            section_end = if (candidate_end < current.len) candidate_end + 1 else candidate_end;
        }
        const out = try gpa.alloc(u8, current.len - (section_end - offset));
        @memcpy(out[0..offset], current[0..offset]);
        @memcpy(out[offset..], current[section_end..]);
        return out;
    }
    return gpa.dupe(u8, current);
}

pub fn setCouncilText(
    gpa: std.mem.Allocator,
    current: []const u8,
    name: []const u8,
    models: []const []const u8,
) ![]u8 {
    try validateToolName(name);
    if (models.len == 0) return error.CouncilMissingModels;
    for (models) |model| {
        if (std.mem.indexOfScalar(u8, model, '/') == null) return error.CouncilBadModel;
    }

    // Replace-or-append: strip any existing table with this name first.
    const without = removeCouncilText(gpa, current, name) catch |err| switch (err) {
        error.UnknownCouncil => try gpa.dupe(u8, current),
        else => return err,
    };
    defer gpa.free(without);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, without);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
    if (out.items.len > 0) try out.append(gpa, '\n');
    try out.appendSlice(gpa, "[[council]]\nname = ");
    try appendTomlString(&out, gpa, name);
    try out.appendSlice(gpa, "\nmodels = [");
    for (models, 0..) |model, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try appendTomlString(&out, gpa, model);
    }
    try out.appendSlice(gpa, "]\n");

    // Validate the generated document before it can replace the user's file.
    var verify_arena = std.heap.ArenaAllocator.init(gpa);
    defer verify_arena.deinit();
    _ = try toml.parse(verify_arena.allocator(), out.items);
    return out.toOwnedSlice(gpa);
}

pub fn removeCouncilText(gpa: std.mem.Allocator, current: []const u8, name: []const u8) ![]u8 {
    try validateToolName(name);
    var offset: usize = 0;
    while (offset < current.len) {
        const line_end = std.mem.indexOfScalarPos(u8, current, offset, '\n') orelse current.len;
        const next = if (line_end < current.len) line_end + 1 else line_end;
        const line = std.mem.trim(u8, current[offset..line_end], " \t\r");
        if (!std.mem.startsWith(u8, line, "[[council]]")) {
            offset = next;
            continue;
        }

        var table_end = next;
        while (table_end < current.len) {
            const candidate_end = std.mem.indexOfScalarPos(u8, current, table_end, '\n') orelse current.len;
            const candidate = std.mem.trim(u8, current[table_end..candidate_end], " \t\r");
            if (candidate.len > 0 and candidate[0] == '[') break;
            table_end = if (candidate_end < current.len) candidate_end + 1 else candidate_end;
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const table = try toml.parse(arena_state.allocator(), current[offset..table_end]);
        if (table.councils.len == 1 and std.mem.eql(u8, table.councils[0].name, name)) {
            const out = try gpa.alloc(u8, current.len - (table_end - offset));
            @memcpy(out[0..offset], current[0..offset]);
            @memcpy(out[offset..], current[table_end..]);
            return out;
        }
        offset = table_end;
    }
    return error.UnknownCouncil;
}

pub fn addMcpServerText(
    gpa: std.mem.Allocator,
    current: []const u8,
    name: []const u8,
    cmd: []const []const u8,
) ![]u8 {
    try validateToolName(name);
    if (cmd.len == 0) return error.McpServerMissingCommand;
    const remote = cmd.len == 1 and isMcpUrlArgument(cmd[0]);
    if (remote and !validMcpUrl(cmd[0])) return error.InvalidMcpUrl;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const doc = try toml.parse(arena_state.allocator(), current);
    for (doc.mcp_servers) |server| {
        if (std.mem.eql(u8, server.name, name)) return error.DuplicateMcpServer;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, current);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
    if (out.items.len > 0) try out.append(gpa, '\n');
    try out.appendSlice(gpa, "[[mcp]]\nname = ");
    try appendTomlString(&out, gpa, name);
    if (remote) {
        try out.appendSlice(gpa, "\nurl = ");
        try appendTomlString(&out, gpa, cmd[0]);
        try out.append(gpa, '\n');
    } else {
        try out.appendSlice(gpa, "\ncmd = [");
        for (cmd, 0..) |arg, i| {
            if (i > 0) try out.appendSlice(gpa, ", ");
            try appendTomlString(&out, gpa, arg);
        }
        try out.appendSlice(gpa, "]\n");
    }

    // Validate the generated document before it can replace the user's file.
    var verify_arena = std.heap.ArenaAllocator.init(gpa);
    defer verify_arena.deinit();
    _ = try toml.parse(verify_arena.allocator(), out.items);
    return out.toOwnedSlice(gpa);
}

pub fn removeMcpServerText(gpa: std.mem.Allocator, current: []const u8, name: []const u8) ![]u8 {
    try validateToolName(name);
    var offset: usize = 0;
    while (offset < current.len) {
        const line_end = std.mem.indexOfScalarPos(u8, current, offset, '\n') orelse current.len;
        const next = if (line_end < current.len) line_end + 1 else line_end;
        const line = std.mem.trim(u8, current[offset..line_end], " \t\r");
        if (!std.mem.startsWith(u8, line, "[[mcp]]")) {
            offset = next;
            continue;
        }

        var table_end = next;
        while (table_end < current.len) {
            const candidate_end = std.mem.indexOfScalarPos(u8, current, table_end, '\n') orelse current.len;
            const candidate = std.mem.trim(u8, current[table_end..candidate_end], " \t\r");
            if (candidate.len > 0 and candidate[0] == '[') break;
            table_end = if (candidate_end < current.len) candidate_end + 1 else candidate_end;
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const table = try toml.parse(arena_state.allocator(), current[offset..table_end]);
        if (table.mcp_servers.len == 1 and std.mem.eql(u8, table.mcp_servers[0].name, name)) {
            const out = try gpa.alloc(u8, current.len - (table_end - offset));
            @memcpy(out[0..offset], current[0..offset]);
            @memcpy(out[offset..], current[table_end..]);
            return out;
        }
        offset = table_end;
    }
    return error.UnknownMcpServer;
}

fn appendTomlString(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: []const u8) !void {
    try out.append(gpa, '"');
    for (value) |byte| switch (byte) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\x08' => try out.appendSlice(gpa, "\\b"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\x0c' => try out.appendSlice(gpa, "\\f"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        0...7, 11, 14...31, 127 => try out.print(gpa, "\\u00{X:0>2}", .{byte}),
        else => try out.append(gpa, byte),
    };
    try out.append(gpa, '"');
}

pub fn networkPolicyConfigured(cfg: Config) bool {
    return hasCsvEntry(cfg.network_blocklists) or hasCsvEntry(cfg.network_deny);
}

fn hasCsvEntry(value: ?[]const u8) bool {
    const raw = value orelse return false;
    var entries = std.mem.splitScalar(u8, raw, ',');
    while (entries.next()) |entry| {
        if (std.mem.trim(u8, entry, " \t\r\n").len > 0) return true;
    }
    return false;
}

pub fn applyDocument(cfg: *Config, doc: toml.Document) void {
    if (doc.setup_completed) |value| cfg.setup_completed = value;
    if (doc.guest_max_runtime_ms) |value| cfg.guest_max_runtime_ms = value;
    if (doc.guest_autocompact_tokens) |value| cfg.guest_autocompact_tokens = value;
    if (doc.model_default) |value| cfg.model_default = value;
    if (doc.model_compaction) |value| cfg.model_compaction = value;
    if (doc.model_favorites) |value| cfg.model_favorites = value;
    if (doc.output_headroom_tokens) |value| cfg.output_headroom_tokens = value;
    if (doc.compaction_headroom_tokens) |value| cfg.compaction_headroom_tokens = value;
    if (doc.inline_tool_cap_bytes) |value| cfg.inline_tool_cap_bytes = value;
    if (doc.prune_protect_tokens) |value| cfg.prune_protect_tokens = value;
    if (doc.prune_min_reclaim_tokens) |value| cfg.prune_min_reclaim_tokens = value;
    if (doc.mutating_tools_policy) |value| cfg.mutating_tools_policy = value;
    if (doc.readonly_tools_policy) |value| cfg.readonly_tools_policy = value;
    if (doc.permissions_enabled) |value| cfg.permissions_enabled = value;
    if (doc.workspace_enabled) |value| cfg.workspace_enabled = value;
    if (doc.web_enabled) |value| cfg.web_enabled = value;
    if (doc.web_port) |value| cfg.web_port = value;
    if (doc.web_listen) |value| cfg.web_listen = value;
    if (doc.web_hosts) |value| cfg.web_hosts = value;
    if (doc.web_proxy) |value| cfg.web_proxy = value;
    if (doc.web_push) |value| cfg.web_push = value;
    if (doc.discovery_enabled) |value| cfg.discovery_enabled = value;
    if (doc.storage_auto_gc) |value| cfg.storage_auto_gc = value;
    if (doc.storage_gc_interval_hours) |value| cfg.storage_gc_interval_hours = value;
    if (doc.storage_telemetry_retention_days) |value| cfg.storage_telemetry_retention_days = value;
    if (doc.storage_blob_retention_days) |value| cfg.storage_blob_retention_days = value;
    if (doc.reboot_handover_wait_ms) |value| cfg.reboot_handover_wait_ms = value;
    if (doc.ui_tab_bar) |value| cfg.ui_tab_bar = value;
    if (doc.ui_bell) |value| cfg.ui_bell = value;
    if (doc.ui_stream_pacing) |value| cfg.ui_stream_pacing = value;
    if (doc.ui_brief_agent_replies) |value| cfg.ui_brief_agent_replies = value;
    if (doc.ui_screensaver_after_ms) |value| cfg.ui_screensaver_after_ms = value;
    if (doc.ui_screensaver_effect) |value| cfg.ui_screensaver_effect = value;
    if (doc.ui_shell_prefix) |value| cfg.ui_shell_prefix = value;
    if (doc.network_blocklists) |value| cfg.network_blocklists = value;
    if (doc.network_allow) |value| cfg.network_allow = value;
    if (doc.network_deny) |value| cfg.network_deny = value;
    if (doc.skill_directories) |value| cfg.skill_directories = value;
    if (doc.openrouter_sort) |value| cfg.openrouter_sort = value;
    cfg.exec_tools = doc.exec_tools;
    cfg.mcp_servers = doc.mcp_servers;
    cfg.councils = doc.councils;
    cfg.providers = doc.providers;
    if (doc.voice_enabled) |v| cfg.voice_enabled = v;
    if (doc.voice_engine) |v| cfg.voice_engine = v;
    if (doc.voice_mode) |v| cfg.voice_mode = v;
    if (doc.voice_model) |v| cfg.voice_model = v;
    if (doc.voice_stt_bin) |v| cfg.voice_stt_bin = v;
    cfg.hooks = doc.hooks;
}

pub fn validate(gpa: std.mem.Allocator, cfg: Config) !void {
    try validateScreensaverEffect(cfg.ui_screensaver_effect);
    if (cfg.model_default.len == 0) return error.EmptyDefaultModel;
    if (cfg.output_headroom_tokens == 0 or cfg.inline_tool_cap_bytes == 0) return error.InvalidContextLimit;
    if (cfg.prune_protect_tokens <= cfg.prune_min_reclaim_tokens) return error.InvalidPruneThresholds;
    if (cfg.openrouter_sort) |sort| {
        if (!std.mem.eql(u8, sort, "throughput") and
            !std.mem.eql(u8, sort, "latency") and
            !std.mem.eql(u8, sort, "price")) return error.InvalidOpenRouterSort;
    }
    for (cfg.providers, 0..) |provider, i| {
        try validateToolName(provider.name);
        if (std.mem.eql(u8, provider.name, "claudecode") or std.mem.eql(u8, provider.name, "codex") or
            std.mem.eql(u8, provider.name, "muse") or std.mem.eql(u8, provider.name, "agy"))
            return error.ReservedProviderName;
        for (cfg.providers[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, provider.name)) return error.DuplicateProvider;
        }
        if (provider.base_url) |base_url| {
            if (base_url.len == 0 or
                !(std.mem.startsWith(u8, base_url, "http://") or std.mem.startsWith(u8, base_url, "https://")))
                return error.InvalidProviderBaseUrl;
        } else if (!isBuiltInProvider(provider.name)) {
            return error.ProviderMissingBaseUrl;
        }
        if (provider.api_key_env) |name|
            try validateApiKeyEnv(name)
        else if (!isBuiltInProvider(provider.name))
            return error.ProviderMissingApiKeyEnv;
    }
    for (cfg.exec_tools, 0..) |tool, i| {
        try validateToolName(tool.name);
        if (tool.cmd.len == 0) return error.ExecToolMissingCommand;
        for (cfg.exec_tools[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, tool.name)) return error.DuplicateExecTool;
        }
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, tool.schema, .{}) catch return error.InvalidExecToolSchema;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidExecToolSchema;
    }
    for (cfg.mcp_servers, 0..) |server, i| {
        try validateToolName(server.name);
        if ((server.cmd.len == 0) == (server.url == null)) return error.McpServerMissingCommand;
        if (server.url) |url| if (!validMcpUrl(url)) return error.InvalidMcpUrl;
        for (server.headers) |line| if (!validHeaderLine(line)) return error.InvalidMcpHeader;
        for (cfg.mcp_servers[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, server.name)) return error.DuplicateMcpServer;
        }
    }
}

/// Remote MCP endpoints must be HTTPS; plain HTTP only to this machine.
pub fn validMcpUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const host = switch (uri.host orelse return false) {
        inline else => |h| h,
    };
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return host.len > 0;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

pub fn isMcpUrlArgument(arg: []const u8) bool {
    return std.mem.startsWith(u8, arg, "https://") or std.mem.startsWith(u8, arg, "http://");
}

fn validHeaderLine(line: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
    const name = std.mem.trim(u8, line[0..colon], " \t");
    if (name.len == 0) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    for (line) |c| if (c == '\r' or c == '\n') return false;
    return true;
}

fn isBuiltInProvider(name: []const u8) bool {
    return std.mem.eql(u8, name, "openrouter") or
        std.mem.eql(u8, name, "anthropic") or
        std.mem.eql(u8, name, "local") or
        std.mem.eql(u8, name, "vercel") or
        std.mem.eql(u8, name, "litellm");
}

fn validateApiKeyEnv(name: []const u8) !void {
    if (std.mem.eql(u8, name, "NONE")) return;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_'))
        return error.InvalidProviderApiKeyEnv;
    for (name[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return error.InvalidProviderApiKeyEnv;
    }
    // Keep configured credentials inside the same name-based boundary used
    // to strip tool subprocess environments and redact captured output.
    if (!(startsWithIgnoreCase(name, "AWS_") or
        endsWithIgnoreCase(name, "_API_KEY") or
        endsWithIgnoreCase(name, "_TOKEN") or
        endsWithIgnoreCase(name, "_SECRET"))) return error.InvalidProviderApiKeyEnv;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn endsWithIgnoreCase(value: []const u8, suffix: []const u8) bool {
    return value.len >= suffix.len and std.ascii.eqlIgnoreCase(value[value.len - suffix.len ..], suffix);
}

fn validateToolName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidExtensionName;
    for (name) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return error.InvalidExtensionName;
    }
}
