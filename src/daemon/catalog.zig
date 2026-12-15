//! Model catalog discovery, guest binary availability, and OpenRouter catalog
//! parsing. Split out of daemon.zig; operates on `*daemon.Daemon`.

const std = @import("std");
const Io = std.Io;

const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;
const Client = daemon_mod.Client;
const proto = @import("../core/proto.zig");
const permissions = @import("permissions.zig");
const registry = @import("provider/registry.zig");
const claude_code = @import("provider/claude_code.zig");
const codex = @import("provider/codex.zig");
const muse = @import("provider/muse.zig");
const agy = @import("provider/agy.zig");
const guest_models = @import("guest_models.zig");
const http = @import("provider/http.zig");

pub const CatalogModel = struct {
    id: []u8,
    input_per_million: ?f64 = null,
    output_per_million: ?f64 = null,
    tiered: bool = false,
    efforts: []const proto.ReasoningEffort = &.{},

    pub fn deinit(self: CatalogModel, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.efforts);
    }
};

const CatalogFetchSlot = struct {
    models: ?[]CatalogModel = null,
    err: ?anyerror = null,

    fn deinit(slot: *CatalogFetchSlot, gpa: std.mem.Allocator) void {
        if (slot.models) |models| {
            for (models) |model| model.deinit(gpa);
            gpa.free(models);
            slot.models = null;
        }
    }
};

/// Send the current catalog (possibly empty → client falls back to
/// favorites).
pub fn sendCatalog(self: *Daemon, client: *Client) void {
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Local dialects lead the fetched OpenRouter catalog: they exist on
    // this machine, not in any remote list, and are only offered when
    // actually usable (binary installed / key configured). Pricing stays
    // null — unknown, never free. Versioned entries are DERIVED from the
    // catalog's anthropic slugs (dots → dashes gives the native model
    // ids Claude Code and the Messages API accept), so the choice tracks
    // reality without a hardcoded list to rot.
    var local_list: std.ArrayList([]const u8) = .empty;
    var efforts: std.ArrayList(proto.ModelEfforts) = .empty;
    for (self.catalog.items) |m| {
        if (m.efforts.len > 0) efforts.append(arena, .{ .model = m.id, .levels = m.efforts }) catch return;
    }
    const cc_available = claudeCodeAvailable(self);
    if (cc_available) {
        // Documented `claude --model` aliases (latest of each family)
        // plus "default" = whatever the user's Claude Code config picks.
        local_list.appendSlice(arena, &.{
            "claudecode/fable",
            "claudecode/opus",
            "claudecode/sonnet",
            "claudecode/default",
        }) catch return;
        appendNativeAnthropicIds(self, arena, &local_list, "claudecode/") catch return;
    }
    if (museAvailable(self)) {
        // `default` keeps the model the user's Muse settings choose.
        local_list.append(arena, "muse/default") catch return;
    }
    if (agyAvailable(self)) {
        // `default` keeps Antigravity's configured model; the concrete
        // ones are those its last session offered (agy keeps no list on
        // disk, and asking it means starting a conversation).
        local_list.append(arena, "agy/default") catch return;
        appendAgyIds(self, arena, &local_list) catch return;
    }
    if (codexAvailable(self)) {
        // `default` delegates model selection to the user's Codex config;
        // concrete ids come from Codex's own model cache and the
        // catalog's openai/gpt-* slugs (guest_models.zig).
        local_list.append(arena, "codex/default") catch return;
        appendCodexIds(self, arena, &local_list, &efforts) catch return;
    }
    if (self.environ.get("ANTHROPIC_API_KEY")) |key| if (key.len > 0) {
        appendNativeAnthropicIds(self, arena, &local_list, "anthropic/") catch return;
    };

    // A fetched OpenRouter catalog replaces the client's fallback list,
    // so retain configured native favorites that the catalog cannot know
    // about (for example `vercel/…`, `litellm/…`, or a custom provider).
    // Guest favorites stay availability-gated by the binary checks above.
    for (self.cfg.model_favorites) |favorite| {
        if (proto.isGuestModel(favorite)) continue;
        var seen = false;
        for (local_list.items) |existing| {
            if (std.mem.eql(u8, existing, favorite)) {
                seen = true;
                break;
            }
        }
        if (!seen) for (self.catalog.items) |existing| {
            if (std.mem.eql(u8, existing.id, favorite)) {
                seen = true;
                break;
            }
        };
        if (!seen) local_list.append(arena, favorite) catch return;
    }
    const locals = local_list.items;

    const total = locals.len + self.catalog.items.len;
    const models = self.gpa.alloc([]const u8, total) catch return;
    defer self.gpa.free(models);
    const pricing = self.gpa.alloc(proto.ModelPricing, total) catch return;
    defer self.gpa.free(pricing);
    for (locals, 0..) |id, i| {
        models[i] = id;
        pricing[i] = .{ .model = id };
    }
    for (self.catalog.items, 0..) |m, i| {
        models[locals.len + i] = m.id;
        pricing[locals.len + i] = .{
            .model = m.id,
            .input_per_million = m.input_per_million,
            .output_per_million = m.output_per_million,
            .tiered = m.tiered,
        };
    }
    const meditation = @import("meditation.zig");
    const selected = meditation.model(arena, self.store) catch meditation.default_model;
    self.sendTo(client, .{ .model_list_result = .{ .models = models, .pricing = pricing, .meditation_model = selected, .efforts = efforts.items } });
}

/// Versioned native model ids for the local Anthropic-family dialects,
/// derived from the fetched OpenRouter catalog: "openrouter/anthropic/
/// claude-opus-4.8" → "<prefix>claude-opus-4-8". Batch variants are
/// API-only routing products, not chat models, and are skipped.
fn appendNativeAnthropicIds(
    self: *Daemon,
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    comptime prefix: []const u8,
) !void {
    const catalog_prefix = "openrouter/anthropic/";
    for (self.catalog.items) |m| {
        if (!std.mem.startsWith(u8, m.id, catalog_prefix)) continue;
        const slug = m.id[catalog_prefix.len..];
        if (!std.mem.startsWith(u8, slug, "claude-")) continue;
        if (std.mem.indexOfScalar(u8, slug, ':') != null) continue;
        const entry = try std.fmt.allocPrint(arena, prefix ++ "{s}", .{slug});
        std.mem.replaceScalar(u8, entry[prefix.len..], '.', '-');
        try list.append(arena, entry);
    }
}

/// Concrete Codex model ids from Codex's own model cache, for the picker
/// when the account fetch has not (yet) supplied them via the catalog.
fn appendCodexIds(self: *Daemon, arena: std.mem.Allocator, list: *std.ArrayList([]const u8), efforts: *std.ArrayList(proto.ModelEfforts)) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (guest_models.codexCachePath(&path_buf, self.environ)) |path| {
        if (Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(4 * 1024 * 1024))) |json| {
            // The account fetch (codex.fetchModels) already put the live
            // list in the catalog; the cache only fills in what it lacks
            // (offline, or before the first fetch lands).
            var cached: std.ArrayList([]const u8) = .empty;
            try guest_models.appendFromCodexCache(arena, &cached, efforts, json);
            for (cached.items) |id| {
                var in_catalog = false;
                for (self.catalog.items) |m| if (std.mem.eql(u8, m.id, id)) {
                    in_catalog = true;
                    break;
                };
                if (!in_catalog) try guest_models.appendUnique(arena, list, id);
            }
        } else |err| std.log.debug("codex model cache unreadable at {s}: {t}", .{ path, err });
    }
}

/// True when delegated sessions can actually run: an explicit binary
/// override, or `claude` executable somewhere on the daemon's PATH.
pub fn claudeCodeAvailable(self: *Daemon) bool {
    return guestBinaryAvailable(self, claude_code.binary_env, claude_code.default_binary);
}

pub fn agyAvailable(self: *Daemon) bool {
    return guestBinaryAvailable(self, agy.binary_env, agy.default_binary);
}

fn appendAgyIds(self: *Daemon, arena: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
    const saved = (self.store.kvGetText(agy.models_key) catch null) orelse return;
    defer self.gpa.free(saved);
    var cached: std.ArrayList([]const u8) = .empty;
    try agy.appendModelIds(arena, &cached, saved);
    for (cached.items) |id| {
        var in_catalog = false;
        for (self.catalog.items) |m| if (std.mem.eql(u8, m.id, id)) {
            in_catalog = true;
            break;
        };
        if (!in_catalog) try guest_models.appendUnique(arena, list, id);
    }
}

pub fn persistAgyModelsFromCatalog(self: *Daemon) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.gpa);
    for (self.catalog.items) |m| {
        if (!std.mem.startsWith(u8, m.id, agy.prefix)) continue;
        const slug = m.id[agy.prefix.len..];
        if (slug.len == 0 or std.mem.eql(u8, slug, "default")) continue;
        if (out.items.len > 0) out.append(self.gpa, '\n') catch return;
        out.appendSlice(self.gpa, slug) catch return;
    }
    if (out.items.len > 0) self.store.kvSetText(agy.models_key, out.items) catch {};
}

pub fn museAvailable(self: *Daemon) bool {
    return guestBinaryAvailable(self, muse.binary_env, muse.default_binary);
}

/// Muse has no status command; a stored login or an API key is what it
/// authenticates with (`muse login` writes `~/.config/muse/auth.json`).
pub fn museAuthenticated(self: *Daemon) bool {
    if (!museAvailable(self)) return false;
    if (daemon_mod.envReady(self.environ, "META_API_KEY")) return true;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (self.environ.get("XDG_CONFIG_HOME")) |config_home|
        std.fmt.bufPrintSentinel(&buf, "{s}/muse/auth.json", .{config_home}, 0) catch return false
    else if (self.environ.get("HOME")) |home|
        std.fmt.bufPrintSentinel(&buf, "{s}/.config/muse/auth.json", .{home}, 0) catch return false
    else
        return false;
    return std.c.access(path, 0) == 0;
}

pub fn codexAvailable(self: *Daemon) bool {
    return guestBinaryAvailable(self, codex.binary_env, codex.default_binary);
}

fn guestBinaryAvailable(self: *Daemon, binary_env: []const u8, default_binary: []const u8) bool {
    if (self.environ.get(binary_env)) |override| {
        if (override.len > 0) return true;
    }
    const path = self.environ.get("PATH") orelse return false;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        const full = std.mem.printSentinel(&buf, "{s}/{s}", .{ dir, default_binary }, 0) catch continue;
        if (std.c.access(full, 1) == 0) return true; // 1 = X_OK
    }
    return false;
}

pub fn addCatalogWaiter(self: *Daemon, client_id: u64) bool {
    for (self.catalog_waiters.items) |existing| {
        if (existing == client_id) return true;
    }
    self.catalog_waiters.append(self.gpa, client_id) catch return false;
    return true;
}

pub fn flushCatalogWaiters(self: *Daemon, err: ?anyerror) void {
    defer self.catalog_waiters.clearRetainingCapacity();
    for (self.catalog_waiters.items) |client_id| {
        if (self.lookupClient(client_id)) |client| {
            if (err) |e| {
                var msg_buf: [128]u8 = undefined;
                self.sendTo(client, .{ .err = .{
                    .code = "catalog",
                    .msg = std.fmt.bufPrint(&msg_buf, "model catalog fetch failed: {t} — picker shows favorites", .{e}) catch "model catalog fetch failed — picker shows favorites",
                } });
            }
            sendCatalog(self, client);
        }
    }
}

/// Worker thread: merge remote OpenRouter models with the installed
/// guest catalogs in parallel, then hand owned ids to the dispatcher.
/// Total failure falls back to favorites with a visible reason.
pub fn catalogFetchMain(self: *Daemon) void {
    var fetch_err: ?anyerror = null;
    const models = fetchCatalog(self) catch |e| blk: {
        fetch_err = e;
        break :blk self.gpa.alloc(CatalogModel, 0) catch return;
    };
    self.events.push(self.io, .{ .catalog_ready = .{ .models = models, .err = fetch_err } }) catch {
        for (models) |m| m.deinit(self.gpa);
        self.gpa.free(models);
    };
}

fn fetchCodexCatalogSlot(self: *Daemon, slot: *CatalogFetchSlot) void {
    var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch |err| {
        slot.err = err;
        return;
    };
    defer child_environ.deinit();
    const models = codex.fetchModels(
        self.gpa,
        self.io,
        &child_environ,
        &self.catalog_cancel,
    ) catch |err| {
        slot.err = err;
        return;
    };
    defer self.gpa.free(models);
    const converted = self.gpa.alloc(CatalogModel, models.len) catch |err| {
        for (models) |model| model.deinit(self.gpa);
        slot.err = err;
        return;
    };
    for (models, 0..) |model, i| converted[i] = .{ .id = model.id, .efforts = model.efforts };
    slot.models = converted;
}

fn fetchAgyCatalogSlot(self: *Daemon, slot: *CatalogFetchSlot) void {
    var child_environ = permissions.toolEnvironment(self.gpa, self.environ) catch |err| {
        slot.err = err;
        return;
    };
    defer child_environ.deinit();
    const models = agy.fetchModels(
        self.gpa,
        self.io,
        &child_environ,
        &self.catalog_cancel,
    ) catch |err| {
        slot.err = err;
        return;
    };
    defer self.gpa.free(models);
    const converted = self.gpa.alloc(CatalogModel, models.len) catch |err| {
        for (models) |model| model.deinit(self.gpa);
        slot.err = err;
        return;
    };
    for (models, 0..) |model, i| converted[i] = .{ .id = model.id };
    slot.models = converted;
}

fn fetchCatalog(self: *Daemon) ![]CatalogModel {
    var openrouter_slot: CatalogFetchSlot = .{};
    defer openrouter_slot.deinit(self.gpa);
    var codex_slot: CatalogFetchSlot = .{};
    defer codex_slot.deinit(self.gpa);
    var agy_slot: CatalogFetchSlot = .{};
    defer agy_slot.deinit(self.gpa);

    const codex_thread: ?std.Thread = if (codexAvailable(self))
        std.Thread.spawn(.{}, fetchCodexCatalogSlot, .{ self, &codex_slot }) catch blk: {
            fetchCodexCatalogSlot(self, &codex_slot);
            break :blk null;
        }
    else
        null;

    const agy_thread: ?std.Thread = if (agyAvailable(self))
        std.Thread.spawn(.{}, fetchAgyCatalogSlot, .{ self, &agy_slot }) catch blk: {
            fetchAgyCatalogSlot(self, &agy_slot);
            break :blk null;
        }
    else
        null;

    openrouter_slot.models = fetchOpenRouterCatalog(self) catch |err| blk: {
        openrouter_slot.err = err;
        break :blk null;
    };

    if (codex_thread) |thread| thread.join();
    if (agy_thread) |thread| thread.join();

    var out: std.ArrayList(CatalogModel) = .empty;
    errdefer {
        for (out.items) |model| model.deinit(self.gpa);
        out.deinit(self.gpa);
    }
    const slots = [_]*CatalogFetchSlot{ &openrouter_slot, &codex_slot, &agy_slot };
    var any_source = false;
    var last_err: ?anyerror = null;
    var total_models: usize = 0;
    for (slots) |slot| {
        if (slot.models) |models| {
            total_models += models.len;
            any_source = true;
        } else if (slot.err) |err| {
            last_err = err;
        }
    }
    if (!any_source) return last_err orelse error.CatalogUnavailable;
    try out.ensureTotalCapacity(self.gpa, total_models);
    for (slots) |slot| {
        if (slot.models) |models| {
            out.appendSliceAssumeCapacity(models);
            self.gpa.free(models);
            slot.models = null;
        }
    }
    std.sort.insertion(CatalogModel, out.items, {}, struct {
        fn lessThan(_: void, a: CatalogModel, b: CatalogModel) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lessThan);
    return out.toOwnedSlice(self.gpa);
}

fn fetchOpenRouterCatalog(self: *Daemon) ![]CatalogModel {
    const url = try registry.openrouterModelsUrl(self.gpa, self.environ, self.cfg);
    defer self.gpa.free(url);

    const res = try http.get(
        self.gpa,
        self.io,
        self.environ,
        url,
        8 * 1024 * 1024,
        30_000,
        &self.catalog_cancel,
    );
    defer self.gpa.free(res.body);
    defer if (res.content_type) |ct| self.gpa.free(ct);
    if (res.status >= 400) return error.CatalogHttp;

    return parseCatalog(self.gpa, res.body);
}

/// Decode OpenRouter's catalog without coupling the wire protocol to its
/// per-token string representation. Bad individual price fields degrade to
/// unknown; a malformed catalog envelope still fails the fetch as a whole.
pub fn parseCatalog(gpa: std.mem.Allocator, body: []const u8) ![]CatalogModel {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidCatalog;
    const data = parsed.value.object.get("data") orelse return error.InvalidCatalog;
    if (data != .array) return error.InvalidCatalog;

    var out: std.ArrayList(CatalogModel) = .empty;
    errdefer {
        for (out.items) |model| model.deinit(gpa);
        out.deinit(gpa);
    }
    for (data.array.items) |entry| {
        if (entry != .object) continue;
        const raw_id = entry.object.get("id") orelse continue;
        if (raw_id != .string or raw_id.string.len == 0) continue;
        const raw_pricing = entry.object.get("pricing");
        const full_id = try std.fmt.allocPrint(gpa, "openrouter/{s}", .{raw_id.string});
        errdefer gpa.free(full_id);
        try out.append(gpa, .{
            .id = full_id,
            .input_per_million = catalogRate(raw_pricing, "prompt"),
            .output_per_million = catalogRate(raw_pricing, "completion"),
            .tiered = catalogPricingIsTiered(raw_pricing),
        });
    }
    std.sort.insertion(CatalogModel, out.items, {}, struct {
        fn lessThan(_: void, a: CatalogModel, b: CatalogModel) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lessThan);
    return out.toOwnedSlice(gpa);
}

fn catalogPricingObject(value: ?std.json.Value) ?std.json.ObjectMap {
    const pricing = value orelse return null;
    return switch (pricing) {
        .object => |object| object,
        .array => |array| if (array.items.len > 0 and array.items[0] == .object)
            array.items[0].object
        else
            null,
        else => null,
    };
}

fn catalogPricingIsTiered(value: ?std.json.Value) bool {
    const pricing = value orelse return false;
    return pricing == .array and pricing.array.items.len > 1;
}

fn catalogRate(pricing: ?std.json.Value, field: []const u8) ?f64 {
    const object = catalogPricingObject(pricing) orelse return null;
    const raw = object.get(field) orelse return null;
    const per_token: f64 = switch (raw) {
        .string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        .float => |value| value,
        .integer => |value| @floatFromInt(value),
        else => return null,
    };
    if (!std.math.isFinite(per_token) or per_token < 0) return null;
    const per_million = per_token * 1_000_000;
    return if (std.math.isFinite(per_million)) per_million else null;
}
