//! HTTP layer backed by Zig's standard HTTP client.
//!
//! Provider requests stream response bytes into the SSE parser. A daemon-owned
//! client pool retains HTTP/TLS connections across turns; bounded GETs use the
//! same transport for fetch, catalogs, and network blocklists.

const std = @import("std");
const Io = std.Io;
const process_io = @import("../process_io.zig");

/// The complete failure vocabulary of this layer. Typed on purpose: the
/// block log must be able to distinguish "user interrupted" from "provider
/// hung" from "transport died mid-body" — anyerror soup misreported a hung
/// stream as a model failure. Underlying std.http causes are flattened; the
/// interesting ones are logged at debug before mapping.
pub const Error = error{
    /// The caller's cancel flag was observed, or the Io runtime cancelled us
    /// (daemon shutdown).
    Cancelled,
    /// The watchdog fired: no response head within response_head_timeout_ms,
    /// no body bytes within idle_timeout_ms, or the absolute deadline elapsed.
    HttpTimeout,
    /// The request could not even be formed: unparseable URL or malformed
    /// extra-header line.
    InvalidRequest,
    /// Connect/TLS/proxy/send failed, or the connection died before the
    /// response head arrived — nothing of the response was received.
    ConnectFailed,
    /// The response head arrived but the body failed mid-read (peer reset,
    /// TLS damage, protocol error).
    ReadFailed,
    /// The response used a content-encoding this path refuses.
    UnsupportedEncoding,
    /// The streaming consumer rejected further bytes (for example because a
    /// provider response exceeded its bounded accumulator).
    ConsumerAborted,
    /// The request's dedicated deadline thread could not be started; the
    /// request was not attempted.
    ConcurrencyUnavailable,
    /// Target resolved to a private, loopback, link-local, or metadata IP
    /// while SSRF protection (`block_private_ips`) was active.
    BlockedAddress,
    OutOfMemory,
};

/// Zig errors carry no payload, so transport flattening would erase the
/// underlying stage, destination, and std error. Record them thread-locally:
/// requests run inline on the turn thread that reports the durable failure.
/// Each request clears this state before starting so stale detail cannot label
/// a later error.
threadlocal var transport_cause: ?anyerror = null;
threadlocal var transport_detail_buf: [256]u8 = undefined;
threadlocal var transport_detail_len: usize = 0;

/// The std-level error behind this thread's most recent flattened transport
/// failure, or null when the current request never recorded one.
pub fn lastTransportCause() ?anyerror {
    return transport_cause;
}

/// Stage and destination for the most recent transport failure. This is kept
/// beside the typed cause because `ConnectFailed (NetworkUnreachable)` still
/// does not say whether DNS, TCP, TLS, or a pooled write failed.
pub fn lastTransportDetail() ?[]const u8 {
    return if (transport_detail_len == 0) null else transport_detail_buf[0..transport_detail_len];
}

/// Format on the request thread before another request can replace its detail.
/// Non-transport errors must never inherit a previous request's cause.
pub fn failureText(gpa: std.mem.Allocator, err: anyerror) ![]u8 {
    switch (err) {
        error.ConnectFailed, error.ReadFailed, error.HttpTimeout => {
            if (lastTransportDetail()) |detail|
                return std.fmt.allocPrint(gpa, "{t} ({s})", .{ err, detail });
            if (err != error.HttpTimeout) {
                if (lastTransportCause()) |cause|
                    return std.fmt.allocPrint(gpa, "{t} ({t})", .{ err, cause });
            }
        },
        else => {},
    }
    return std.fmt.allocPrint(gpa, "{t}", .{err});
}

pub fn failureNote(gpa: std.mem.Allocator, operation: []const u8, err: anyerror) ![]u8 {
    const detail = try failureText(gpa, err);
    defer gpa.free(detail);
    return std.fmt.allocPrint(gpa, "{s} failed: {s}", .{ operation, detail });
}

fn setTransportDetail(comptime fmt: []const u8, args: anytype) void {
    const detail = std.fmt.bufPrint(&transport_detail_buf, fmt, args) catch {
        transport_detail_len = 0;
        return;
    };
    transport_detail_len = detail.len;
}

fn urlHost(url: []const u8, buffer: *[Io.net.HostName.max_len]u8) []const u8 {
    const uri = std.Uri.parse(url) catch return "unknown host";
    return (std.Io.net.HostName.fromUri(uri, buffer) catch return "unknown host").bytes;
}

fn recordTransportFailure(stage: []const u8, host: []const u8, err: anyerror) void {
    transport_cause = err;
    setTransportDetail("{s} {s}: {t}", .{ stage, host, err });
    std.log.debug("http {s} failure for {s}: {t}", .{ stage, host, err });
}

/// Classify a transport failure from before any response bytes arrived.
fn mapConnectAt(stage: []const u8, host: []const u8, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    recordTransportFailure(stage, host, err);
    return error.ConnectFailed;
}

fn mapUrlConnect(url: []const u8, stage: []const u8, err: anyerror) Error {
    var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
    return mapConnectAt(stage, urlHost(url, &host_buffer), err);
}

/// A failed write makes the HTTP framing state unknowable. Never return that
/// socket to the free pool: a later request would otherwise inherit the same
/// broken connection and fail in a loop.
fn mapRequestConnect(request: *std.http.Client.Request, url: []const u8, err: anyerror) Error {
    var cause = err;
    if (request.connection) |connection| {
        connection.closing = true;
        if (err == error.WriteFailed) {
            if (connection.stream_writer.err) |underlying| cause = underlying;
        }
    }
    return mapUrlConnect(url, "request write", cause);
}

fn mapResponseHead(request: *std.http.Client.Request, url: []const u8, err: anyerror) Error {
    var cause = err;
    if (request.connection) |connection| {
        // Parsing errors also leave the framing uncertain. Never pool this
        // connection, even when std.http failed after reading a complete head.
        connection.closing = true;
        if (err == error.ReadFailed) cause = connection.getReadError() orelse err;
    }
    return mapUrlConnect(url, "response head", cause);
}

/// std.http.Client loads its CA bundle and certificate clock (`client.now`)
/// lazily inside request(). The DNS-preflight path dials TLS connections
/// directly via connectTcpOptions, which skips that init — and
/// Connection.Tls.create unwraps `client.now.?`: a panic in Debug and
/// undefined behavior in release (observed live as every provider request
/// on a cold pool failing ConnectFailed). Mirror request()'s init, with the
/// same locking discipline, before any direct TLS connect.
pub fn ensureTlsReady(client: *std.http.Client) Error!void {
    const io = client.io;
    {
        client.ca_bundle_lock.lockShared(io) catch return error.Cancelled;
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| {
        transport_cause = err;
        return error.ConnectFailed;
    };
    client.ca_bundle_lock.lock(io) catch return error.Cancelled;
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

pub const Response = struct {
    status: i64,
    /// Collected error body when status >= 400 (allocated, caller frees).
    error_body: ?[]u8,
};

pub const StreamRequest = struct {
    url: [:0]const u8,
    bearer: ?[]const u8,
    body_json: []const u8,
    /// Extra headers as complete `Name: value` lines.
    extra_headers: []const []const u8 = &.{},
    /// Bound DNS lookup and initial connection establishment. This is not a
    /// model-latency deadline: a connected provider may legitimately take
    /// much longer before returning response headers.
    connect_timeout_ms: i64 = 10_000,
    /// Abort if a connected provider does not return response headers within
    /// this long. Kept separate from connect_timeout_ms so cold/queued model
    /// starts are not mistaken for network connection failures.
    response_head_timeout_ms: i64 = 120_000,
    /// Abort if no response bytes arrive for this long.
    idle_timeout_ms: i64 = 120_000,
    /// Absolute wall-clock bound for one streaming request. Unlike the idle
    /// deadline, chatty bytes cannot extend it forever.
    total_timeout_ms: i64 = 30 * 60 * 1000,
    cancel: ?*std.atomic.Value(bool) = null,
    /// Pre-body liveness for callers that want an informative status line.
    on_wait: ?*const fn (ctx: ?*anyopaque, elapsed_ms: u64) void = null,
    on_wait_ctx: ?*anyopaque = null,
};

/// Daemon-owned std.http client. std.http's connection pool is threadsafe;
/// individual requests remain exclusive to their turn thread.
pub const Pool = struct {
    gpa: std.mem.Allocator,
    io: Io,
    client: std.http.Client,
    proxy_arena: std.heap.ArenaAllocator,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        environ: ?*const std.process.Environ.Map,
    ) !Pool {
        var self = Pool{
            .gpa = gpa,
            .io = io,
            .client = .{ .allocator = gpa, .io = io },
            .proxy_arena = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer self.client.deinit();
        errdefer self.proxy_arena.deinit();
        if (environ) |env| try self.client.initDefaultProxies(self.proxy_arena.allocator(), env);
        return self;
    }

    pub fn deinit(self: *Pool) void {
        self.client.deinit();
        self.proxy_arena.deinit();
        self.* = undefined;
    }

    pub fn acquire(self: *Pool) Error!Client {
        return .{ .client = &self.client };
    }
};

pub const Client = struct {
    client: *std.http.Client,
    owned: ?*std.http.Client = null,

    pub fn init(gpa: std.mem.Allocator, io: Io) Error!Client {
        const client = try gpa.create(std.http.Client);
        client.* = .{ .allocator = gpa, .io = io };
        return .{ .client = client, .owned = client };
    }

    pub fn deinit(self: *Client) void {
        if (self.owned) |owned| {
            const allocator = owned.allocator;
            owned.deinit();
            allocator.destroy(owned);
        }
        self.* = undefined;
    }

    pub fn streamPost(
        self: *Client,
        gpa: std.mem.Allocator,
        req: StreamRequest,
        ctx: anytype,
        comptime on_chunk: fn (@TypeOf(ctx), []const u8) bool,
    ) Error!Response {
        return streamPostTimed(self.client, gpa, req, ctx, on_chunk);
    }
};

pub fn streamPost(
    gpa: std.mem.Allocator,
    io: Io,
    req: StreamRequest,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), []const u8) bool,
) Error!Response {
    var client = try Client.init(gpa, io);
    defer client.deinit();
    return client.streamPost(gpa, req, ctx, on_chunk);
}

const StreamProgress = struct {
    response_started: std.atomic.Value(bool) = .init(false),
    activity_generation: std.atomic.Value(u64) = .init(0),
    aborted: std.atomic.Value(bool) = .init(false),
    connection_mutex: Io.Mutex = .init,
    connection: ?*std.http.Client.Connection = null,

    fn registerConnection(self: *StreamProgress, io: Io, connection: *std.http.Client.Connection) void {
        self.connection_mutex.lockUncancelable(io);
        defer self.connection_mutex.unlock(io);
        self.connection = connection;
        if (self.aborted.load(.acquire)) shutdownConnection(io, connection);
    }

    fn clearConnection(self: *StreamProgress, io: Io) void {
        self.connection_mutex.lockUncancelable(io);
        defer self.connection_mutex.unlock(io);
        self.connection = null;
    }

    fn abort(self: *StreamProgress, io: Io) void {
        self.aborted.store(true, .release);
        self.connection_mutex.lockUncancelable(io);
        defer self.connection_mutex.unlock(io);
        if (self.connection) |connection| shutdownConnection(io, connection);
    }
};

fn shutdownConnection(io: Io, connection: *std.http.Client.Connection) void {
    connection.closing = true;
    connection.stream_reader.stream.shutdown(io, .both) catch {};
}

const DeadlineReason = enum(u8) {
    none,
    cancelled,
    response_head_timeout,
    idle_timeout,
    total_timeout,
};

const StreamDeadline = struct {
    io: Io,
    cancel: ?*std.atomic.Value(bool),
    progress: *StreamProgress,
    response_head_timeout_ms: i64,
    idle_timeout_ms: i64,
    total_timeout_ms: i64,
    on_wait: ?*const fn (ctx: ?*anyopaque, elapsed_ms: u64) void = null,
    on_wait_ctx: ?*anyopaque = null,
    done: std.atomic.Value(bool) = .init(false),
    reason: std.atomic.Value(DeadlineReason) = .init(.none),
    thread: std.Thread = undefined,

    fn start(self: *StreamDeadline) !void {
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    fn finish(self: *StreamDeadline) DeadlineReason {
        self.done.store(true, .release);
        self.thread.join();
        return self.reason.load(.acquire);
    }

    fn watch(self: *StreamDeadline) void {
        var response_started = self.progress.response_started.load(.acquire);
        var activity_generation = self.progress.activity_generation.load(.acquire);
        var elapsed_ms: i64 = 0;
        var total_elapsed_ms: i64 = 0;
        var last_wait_report_ms: i64 = 0;
        while (!self.done.load(.acquire)) {
            if (isCancelled(self.cancel)) return self.fire(.cancelled);
            const current_started = self.progress.response_started.load(.acquire);
            const current_generation = self.progress.activity_generation.load(.acquire);
            if (current_started != response_started or current_generation != activity_generation) {
                response_started = current_started;
                activity_generation = current_generation;
                elapsed_ms = 0;
            }
            const timeout_ms = @max(if (response_started) self.idle_timeout_ms else self.response_head_timeout_ms, 1);
            const total_timeout_ms = @max(self.total_timeout_ms, 1);
            if (total_elapsed_ms >= total_timeout_ms) return self.fire(.total_timeout);
            if (elapsed_ms >= timeout_ms)
                return self.fire(if (response_started) .idle_timeout else .response_head_timeout);
            if (!response_started and elapsed_ms - last_wait_report_ms >= 1000) {
                if (self.on_wait) |cb| cb(self.on_wait_ctx, @intCast(elapsed_ms));
                last_wait_report_ms = elapsed_ms;
            }
            const sleep_ms = @min(@min(timeout_ms - elapsed_ms, total_timeout_ms - total_elapsed_ms), 25);
            self.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch return self.fire(.cancelled);
            elapsed_ms += sleep_ms;
            total_elapsed_ms += sleep_ms;
        }
    }

    fn fire(self: *StreamDeadline, reason: DeadlineReason) void {
        if (self.done.load(.acquire)) return;
        self.reason.store(reason, .release);
        self.progress.abort(self.io);
    }
};

fn streamPostTimed(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    stream_req: StreamRequest,
    ctx: anytype,
    comptime on_chunk: fn (@TypeOf(ctx), []const u8) bool,
) Error!Response {
    transport_cause = null;
    transport_detail_len = 0;
    if (stream_req.on_wait) |cb| cb(stream_req.on_wait_ctx, 0);
    const pooled = try acquirePooledOrPreflightDns(
        client,
        gpa,
        stream_req.url,
        stream_req.connect_timeout_ms,
        stream_req.cancel,
        false,
    );
    var progress = StreamProgress{};
    var deadline = StreamDeadline{
        .io = client.io,
        .cancel = stream_req.cancel,
        .progress = &progress,
        .response_head_timeout_ms = stream_req.response_head_timeout_ms,
        .idle_timeout_ms = stream_req.idle_timeout_ms,
        .total_timeout_ms = stream_req.total_timeout_ms,
        .on_wait = stream_req.on_wait,
        .on_wait_ctx = stream_req.on_wait_ctx,
    };
    deadline.start() catch {
        if (pooled) |connection| client.connection_pool.release(connection, client.io);
        return error.ConcurrencyUnavailable;
    };
    const result = streamPostRun(client, gpa, stream_req, ctx, &progress, pooled, on_chunk);
    const reason = deadline.finish();
    if (reason != .none) {
        if (result) |response| {
            if (response.error_body) |body| gpa.free(body);
        } else |_| {}
        return switch (reason) {
            .cancelled => error.Cancelled,
            .response_head_timeout => {
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                setTransportDetail(
                    "response head {s}: timed out after {d} ms",
                    .{ urlHost(stream_req.url, &host_buffer), stream_req.response_head_timeout_ms },
                );
                return error.HttpTimeout;
            },
            .idle_timeout => {
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                setTransportDetail(
                    "response body {s}: idle for {d} ms",
                    .{ urlHost(stream_req.url, &host_buffer), stream_req.idle_timeout_ms },
                );
                return error.HttpTimeout;
            },
            .total_timeout => {
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                setTransportDetail(
                    "request {s}: exceeded {d} ms total deadline",
                    .{ urlHost(stream_req.url, &host_buffer), stream_req.total_timeout_ms },
                );
                return error.HttpTimeout;
            },
            .none => unreachable,
        };
    }
    return result;
}

fn streamPostRun(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    stream_req: StreamRequest,
    ctx: anytype,
    progress: *StreamProgress,
    pooled_connection: ?*std.http.Client.Connection,
    comptime on_chunk: fn (@TypeOf(ctx), []const u8) bool,
) Error!Response {
    var owns_pooled_connection = pooled_connection != null;
    errdefer if (owns_pooled_connection)
        client.connection_pool.release(pooled_connection.?, client.io);
    if (isCancelled(stream_req.cancel)) return error.Cancelled;

    const uri = std.Uri.parse(stream_req.url) catch return error.InvalidRequest;
    var header_storage = try gpa.alloc(std.http.Header, stream_req.extra_headers.len);
    defer gpa.free(header_storage);
    for (stream_req.extra_headers, 0..) |line, i| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
        header_storage[i] = .{
            .name = std.mem.trim(u8, line[0..colon], " \t"),
            .value = std.mem.trim(u8, line[colon + 1 ..], " \t"),
        };
        if (header_storage[i].name.len == 0) return error.InvalidRequest;
    }

    var auth_storage: ?[]u8 = null;
    defer if (auth_storage) |auth| gpa.free(auth);
    const authorization: std.http.Client.Request.Headers.Value = if (stream_req.bearer) |token| blk: {
        auth_storage = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token});
        break :blk .{ .override = auth_storage.? };
    } else .omit;

    var request = client.request(.POST, uri, .{
        .connection = pooled_connection,
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = authorization,
            .user_agent = .{ .override = "marlin/0.0" },
            .content_type = .{ .override = "application/json" },
            // Streaming must never sit behind a decompression window: a
            // gzipped SSE stream buffers whole windows before yielding, so
            // deltas arrive in bursts minutes late (or only at stream end).
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = header_storage,
    }) catch |err| {
        if (pooled_connection) |connection| connection.closing = true;
        return mapUrlConnect(stream_req.url, "request setup", err);
    };
    owns_pooled_connection = false;
    defer request.deinit();
    progress.registerConnection(client.io, request.connection.?);
    defer progress.clearConnection(client.io);
    if (progress.aborted.load(.acquire)) return error.Cancelled;

    request.transfer_encoding = .{ .content_length = stream_req.body_json.len };
    var body_writer = request.sendBodyUnflushed(&.{}) catch |err| return mapRequestConnect(&request, stream_req.url, err);
    body_writer.writer.writeAll(stream_req.body_json) catch |err| return mapRequestConnect(&request, stream_req.url, err);
    body_writer.end() catch |err| return mapRequestConnect(&request, stream_req.url, err);
    request.connection.?.flush() catch |err| return mapRequestConnect(&request, stream_req.url, err);

    var response = request.receiveHead(&.{}) catch |err| return mapResponseHead(&request, stream_req.url, err);
    progress.response_started.store(true, .release);
    markActivity(progress);
    const status: i64 = @backingInt(response.head.status);
    const is_error = status >= 400;

    var error_body: std.ArrayList(u8) = .empty;
    errdefer error_body.deinit(gpa);
    var transfer_buffer: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buffer);

    while (true) {
        if (isCancelled(stream_req.cancel)) {
            if (request.connection) |connection| connection.closing = true;
            return error.Cancelled;
        }
        // Deliver whatever has arrived, as soon as one byte exists.
        // readSliceShort would block until its whole buffer filled, holding
        // live deltas hostage to a fill quota (worst case: until EOF).
        reader.fill(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                const cause = response.bodyErr() orelse error.ReadFailed;
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                recordTransportFailure("response body", urlHost(stream_req.url, &host_buffer), cause);
                return error.ReadFailed;
            },
        };
        const bytes = reader.buffered();
        markActivity(progress);
        if (is_error) {
            const room = 64 * 1024 - error_body.items.len;
            if (room > 0) try error_body.appendSlice(gpa, bytes[0..@min(bytes.len, room)]);
        } else {
            if (!on_chunk(ctx, bytes)) {
                if (request.connection) |connection| connection.closing = true;
                return error.ConsumerAborted;
            }
        }
        reader.toss(bytes.len);
    }

    return .{
        .status = status,
        .error_body = if (is_error) try error_body.toOwnedSlice(gpa) else null,
    };
}

pub const GetResult = struct {
    status: i64,
    body: []u8,
    content_type: ?[]u8,
};

pub const GetOneResult = struct {
    status: i64,
    body: []u8,
    content_type: ?[]u8,
    location: ?[]u8,
};

/// Bounded GET following up to five redirects.
pub fn get(
    gpa: std.mem.Allocator,
    io: Io,
    environ: ?*const std.process.Environ.Map,
    url: [:0]const u8,
    max_bytes: usize,
    timeout_ms: i64,
    cancel: ?*std.atomic.Value(bool),
) Error!GetResult {
    var pool = Pool.init(gpa, io, environ) catch |err| return mapUrlConnect(url, "http setup", err);
    defer pool.deinit();
    const result = try getImpl(&pool.client, gpa, url, max_bytes, timeout_ms, cancel, .init(5), false);
    if (result.location) |location| gpa.free(location);
    return .{ .status = result.status, .body = result.body, .content_type = result.content_type };
}

/// Bounded GET without following redirects. The fetch tool authorizes every
/// hop before making the next request.
pub fn getOne(
    gpa: std.mem.Allocator,
    io: Io,
    environ: ?*const std.process.Environ.Map,
    url: [:0]const u8,
    max_bytes: usize,
    timeout_ms: i64,
    cancel: ?*std.atomic.Value(bool),
) Error!GetOneResult {
    var pool = Pool.init(gpa, io, environ) catch |err| return mapUrlConnect(url, "http setup", err);
    defer pool.deinit();
    return getImpl(&pool.client, gpa, url, max_bytes, timeout_ms, cancel, .unhandled, false);
}

/// Like `getOne`, refusing loopback, RFC 1918, link-local, cloud metadata,
/// and ULA addresses after DNS resolution (defeats SSRF and DNS rebinding).
pub fn getOnePublic(
    gpa: std.mem.Allocator,
    io: Io,
    environ: ?*const std.process.Environ.Map,
    url: [:0]const u8,
    max_bytes: usize,
    timeout_ms: i64,
    cancel: ?*std.atomic.Value(bool),
) Error!GetOneResult {
    var pool = Pool.init(gpa, io, environ) catch |err| return mapUrlConnect(url, "http setup", err);
    defer pool.deinit();
    return getImpl(&pool.client, gpa, url, max_bytes, timeout_ms, cancel, .unhandled, true);
}

fn getImpl(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
    timeout_ms: i64,
    cancel: ?*std.atomic.Value(bool),
    redirect_behavior: std.http.Client.Request.RedirectBehavior,
    block_private_ips: bool,
) Error!GetOneResult {
    transport_cause = null;
    transport_detail_len = 0;
    const pooled = try acquirePooledOrPreflightDns(client, gpa, url, timeout_ms, cancel, block_private_ips);
    var progress = StreamProgress{};
    var deadline = StreamDeadline{
        .io = client.io,
        .cancel = cancel,
        .progress = &progress,
        .response_head_timeout_ms = timeout_ms,
        .idle_timeout_ms = timeout_ms,
        .total_timeout_ms = timeout_ms,
    };
    deadline.start() catch {
        if (pooled) |connection| client.connection_pool.release(connection, client.io);
        return error.ConcurrencyUnavailable;
    };
    const result = getRun(client, gpa, url, max_bytes, cancel, redirect_behavior, &progress, pooled);
    const reason = deadline.finish();
    if (reason != .none) {
        if (result) |response| {
            gpa.free(response.body);
            if (response.content_type) |value| gpa.free(value);
            if (response.location) |value| gpa.free(value);
        } else |_| {}
        return switch (reason) {
            .cancelled => error.Cancelled,
            .response_head_timeout, .idle_timeout, .total_timeout => {
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                setTransportDetail(
                    "request {s}: timed out after {d} ms",
                    .{ urlHost(url, &host_buffer), timeout_ms },
                );
                return error.HttpTimeout;
            },
            .none => unreachable,
        };
    }
    return result;
}

fn getRun(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
    cancel: ?*std.atomic.Value(bool),
    redirect_behavior: std.http.Client.Request.RedirectBehavior,
    progress: *StreamProgress,
    pooled_connection: ?*std.http.Client.Connection,
) Error!GetOneResult {
    var owns_pooled_connection = pooled_connection != null;
    errdefer if (owns_pooled_connection)
        client.connection_pool.release(pooled_connection.?, client.io);
    if (isCancelled(cancel)) return error.Cancelled;

    const uri = std.Uri.parse(url) catch return error.InvalidRequest;
    var request = client.request(.GET, uri, .{
        .connection = pooled_connection,
        .redirect_behavior = redirect_behavior,
        .headers = .{ .user_agent = .{ .override = "marlin/0.0" } },
    }) catch |err| {
        if (pooled_connection) |connection| connection.closing = true;
        return mapUrlConnect(url, "request setup", err);
    };
    owns_pooled_connection = false;
    defer request.deinit();
    progress.registerConnection(client.io, request.connection.?);
    defer progress.clearConnection(client.io);
    if (progress.aborted.load(.acquire)) return error.Cancelled;
    request.sendBodiless() catch |err| return mapRequestConnect(&request, url, err);

    var redirect_buffer: [8192]u8 = undefined;
    var response = request.receiveHead(if (redirect_behavior == .unhandled) &.{} else &redirect_buffer) catch |err| return mapResponseHead(&request, url, err);
    const status: i64 = @backingInt(response.head.status);
    const content_type = if (response.head.content_type) |value| try gpa.dupe(u8, value) else null;
    errdefer if (content_type) |value| gpa.free(value);
    const location = if (response.head.location) |value| try gpa.dupe(u8, value) else null;
    errdefer if (location) |value| gpa.free(value);

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    var transfer_buffer: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = switch (response.head.content_encoding) {
        .identity => response.reader(&transfer_buffer),
        .gzip, .deflate => response.readerDecompressing(&transfer_buffer, &decompress, &decompress_buffer),
        else => return error.UnsupportedEncoding,
    };
    var chunk: [16 * 1024]u8 = undefined;
    while (body.items.len < max_bytes) {
        if (isCancelled(cancel)) {
            if (request.connection) |connection| connection.closing = true;
            return error.Cancelled;
        }
        const n = reader.readSliceShort(chunk[0..@min(chunk.len, max_bytes - body.items.len)]) catch |err| switch (err) {
            error.ReadFailed => {
                const cause = response.bodyErr() orelse error.ReadFailed;
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                recordTransportFailure("response body", urlHost(url, &host_buffer), cause);
                return error.ReadFailed;
            },
        };
        if (n == 0) break;
        try body.appendSlice(gpa, chunk[0..n]);
    }
    if (body.items.len == max_bytes and request.connection != null) request.connection.?.closing = true;

    return .{
        .status = status,
        .body = try body.toOwnedSlice(gpa),
        .content_type = content_type,
        .location = location,
    };
}

pub const max_captured_headers = 4;

/// Receives a streamed response body. Returning false ends the read early
/// and closes the connection; it is not an error.
pub const BodySink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};

/// One bounded request of any method, for callers that need more than the
/// provider stream: a body with its own content type, extra headers, and
/// named response headers (MCP sessions, OAuth challenges).
pub const Exchange = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    headers: []const std.http.Header = &.{},
    bearer: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    body: ?[]const u8 = null,
    max_bytes: usize = 1024 * 1024,
    /// Absolute bound on the whole exchange, head and body.
    timeout_ms: i64 = 30_000,
    cancel: ?*std.atomic.Value(bool) = null,
    /// Response header names (case-insensitive) copied into `captured`.
    capture: []const []const u8 = &.{},
    /// Stream the body here instead of collecting it.
    sink: ?BodySink = null,
    /// When true, reject loopback, RFC 1918, link-local, metadata, and ULA IPs
    /// both as literals and after DNS resolution.
    block_private_ips: bool = false,
};

pub const ExchangeResult = struct {
    status: i64,
    body: []u8,
    content_type: ?[]u8,
    captured: [max_captured_headers]?[]u8 = @splat(null),

    pub fn deinit(self: ExchangeResult, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        if (self.content_type) |value| gpa.free(value);
        for (self.captured) |value| if (value) |v| gpa.free(v);
    }
};

pub fn exchange(client: *std.http.Client, gpa: std.mem.Allocator, req: Exchange) Error!ExchangeResult {
    if (req.capture.len > max_captured_headers) return error.InvalidRequest;
    transport_cause = null;
    transport_detail_len = 0;
    const pooled = try acquirePooledOrPreflightDns(client, gpa, req.url, req.timeout_ms, req.cancel, req.block_private_ips);
    var progress = StreamProgress{};
    var deadline = StreamDeadline{
        .io = client.io,
        .cancel = req.cancel,
        .progress = &progress,
        .response_head_timeout_ms = req.timeout_ms,
        .idle_timeout_ms = req.timeout_ms,
        .total_timeout_ms = req.timeout_ms,
    };
    deadline.start() catch {
        if (pooled) |connection| client.connection_pool.release(connection, client.io);
        return error.ConcurrencyUnavailable;
    };
    const result = exchangeRun(client, gpa, req, &progress, pooled);
    const reason = deadline.finish();
    if (reason != .none) {
        if (result) |response| response.deinit(gpa) else |_| {}
        return switch (reason) {
            .cancelled => error.Cancelled,
            .response_head_timeout, .idle_timeout, .total_timeout => {
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                setTransportDetail("request {s}: timed out after {d} ms", .{ urlHost(req.url, &host_buffer), req.timeout_ms });
                return error.HttpTimeout;
            },
            .none => unreachable,
        };
    }
    return result;
}

fn exchangeRun(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    req: Exchange,
    progress: *StreamProgress,
    pooled_connection: ?*std.http.Client.Connection,
) Error!ExchangeResult {
    var owns_pooled_connection = pooled_connection != null;
    errdefer if (owns_pooled_connection)
        client.connection_pool.release(pooled_connection.?, client.io);
    if (isCancelled(req.cancel)) return error.Cancelled;

    const uri = std.Uri.parse(req.url) catch return error.InvalidRequest;
    var auth_storage: ?[]u8 = null;
    defer if (auth_storage) |auth| gpa.free(auth);
    const authorization: std.http.Client.Request.Headers.Value = if (req.bearer) |token| blk: {
        auth_storage = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token});
        break :blk .{ .override = auth_storage.? };
    } else .omit;
    var extra: std.ArrayList(std.http.Header) = .empty;
    defer extra.deinit(gpa);
    for (req.headers) |h| {
        if (!validHttpHeader(h.name, h.value)) return error.InvalidRequest;
        try extra.append(gpa, h);
    }
    if (req.accept) |accept| {
        if (!validHttpHeader("Accept", accept)) return error.InvalidRequest;
        try extra.append(gpa, .{ .name = "Accept", .value = accept });
    }

    var request = client.request(req.method, uri, .{
        .connection = pooled_connection,
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = authorization,
            .user_agent = .{ .override = "marlin/0.0" },
            .content_type = if (req.content_type) |value| .{ .override = value } else .omit,
            // A streamed reply must not sit behind a decompression window.
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = extra.items,
    }) catch |err| {
        if (pooled_connection) |connection| connection.closing = true;
        return mapUrlConnect(req.url, "request setup", err);
    };
    owns_pooled_connection = false;
    defer request.deinit();
    progress.registerConnection(client.io, request.connection.?);
    defer progress.clearConnection(client.io);
    if (progress.aborted.load(.acquire)) return error.Cancelled;

    if (req.body) |body| {
        request.transfer_encoding = .{ .content_length = body.len };
        var body_writer = request.sendBodyUnflushed(&.{}) catch |err| return mapRequestConnect(&request, req.url, err);
        body_writer.writer.writeAll(body) catch |err| return mapRequestConnect(&request, req.url, err);
        body_writer.end() catch |err| return mapRequestConnect(&request, req.url, err);
        request.connection.?.flush() catch |err| return mapRequestConnect(&request, req.url, err);
    } else {
        request.sendBodiless() catch |err| return mapRequestConnect(&request, req.url, err);
    }

    var response = request.receiveHead(&.{}) catch |err| return mapResponseHead(&request, req.url, err);
    progress.response_started.store(true, .release);
    markActivity(progress);
    var result: ExchangeResult = .{ .status = @backingInt(response.head.status), .body = &.{}, .content_type = null };
    errdefer result.deinit(gpa);
    if (response.head.content_type) |value| result.content_type = try gpa.dupe(u8, value);
    // Header strings die once the body reader starts; copy them first.
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        for (req.capture, 0..) |name, i| {
            if (result.captured[i] != null or !std.ascii.eqlIgnoreCase(header.name, name)) continue;
            result.captured[i] = try gpa.dupe(u8, header.value);
        }
    }

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    var transfer_buffer: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var total: usize = 0;
    while (total < req.max_bytes) {
        if (isCancelled(req.cancel)) {
            if (request.connection) |connection| connection.closing = true;
            return error.Cancelled;
        }
        reader.fill(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                const cause = response.bodyErr() orelse error.ReadFailed;
                var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
                recordTransportFailure("response body", urlHost(req.url, &host_buffer), cause);
                return error.ReadFailed;
            },
        };
        const bytes = reader.buffered();
        const take = bytes[0..@min(bytes.len, req.max_bytes - total)];
        markActivity(progress);
        total += take.len;
        if (req.sink) |sink| {
            if (!sink.func(sink.ctx, take)) {
                if (request.connection) |connection| connection.closing = true;
                reader.toss(take.len);
                break;
            }
        } else try body.appendSlice(gpa, take);
        reader.toss(take.len);
    }
    if (total >= req.max_bytes and request.connection != null) request.connection.?.closing = true;
    result.body = try body.toOwnedSlice(gpa);
    return result;
}

fn markActivity(progress: *StreamProgress) void {
    _ = progress.activity_generation.fetchAdd(1, .release);
}

fn isCancelled(cancel: ?*std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

/// A keep-alive entry can be closed by the peer while it sits idle in the
/// pool. A non-blocking peek distinguishes that FIN/reset (or unexpected
/// pending protocol bytes) from a healthy, quiet socket before a new request
/// is written. This is intentionally only a pre-send check: retrying a POST
/// after bytes leave Marlin could duplicate a paid generation.
fn pooledConnectionIsReusable(io: Io, connection: *std.http.Client.Connection) bool {
    // TLS and HTTP readers may already have read past the response boundary
    // into an orderly shutdown record. Consult both before touching the raw
    // socket so that buffered closure cannot masquerade as an idle peer.
    if (connection.reader().bufferedLen() != 0 or
        connection.stream_reader.interface.bufferedLen() != 0) return false;
    var messages: [1]Io.net.IncomingMessage = @splat(.init);
    var data: [1]u8 = undefined;
    const maybe_err, const count = connection.stream_reader.stream.socket.receiveManyTimeout(
        io,
        &messages,
        &data,
        .{ .peek = true },
        .{ .duration = .{ .raw = .zero, .clock = .awake } },
    );
    if (maybe_err) |err| return err == error.Timeout;
    // count == 1 with an empty message is EOF; actual pending bytes are also
    // unsafe between complete HTTP responses. Both cases require a fresh
    // connection. Some Io backends may report EOF as zero messages.
    _ = count;
    return false;
}

/// Darwin's threaded Io backend ultimately calls synchronous getaddrinfo,
/// which cannot be cancelled. Resolve uncached hostnames in a killable helper
/// process, then connect std.http using that numeric address while retaining
/// the original host for TLS SNI/certificate checks. Warm connections skip
/// the helper entirely.
pub fn validHttpHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':') return false;
    }
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

/// True when `addr` is loopback, unspecified, RFC 1918 private, CGNAT,
/// link-local / cloud metadata, ULA, or multicast (including IPv4-mapped IPv6).
pub fn isPrivateOrSpecialIp(addr: Io.net.IpAddress) bool {
    const v4: ?[4]u8 = switch (addr) {
        .ip4 => |a| a.bytes,
        .ip6 => |a| if (std.mem.eql(u8, a.bytes[0..12], &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }))
            a.bytes[12..16].*
        else
            null,
    };
    if (v4) |b| {
        if (b[0] == 0) return true; // 0.0.0.0/8 unspecified
        if (b[0] == 10) return true; // 10.0.0.0/8 RFC 1918
        if (b[0] == 100 and (b[1] & 0xc0) == 64) return true; // 100.64.0.0/10 CGNAT/Tailscale
        if (b[0] == 127) return true; // 127.0.0.0/8 loopback
        if (b[0] == 169 and b[1] == 254) return true; // 169.254.0.0/16 link-local / IMDS
        if (b[0] == 172 and (b[1] & 0xf0) == 16) return true; // 172.16.0.0/12 RFC 1918
        if (b[0] == 192 and b[1] == 168) return true; // 192.168.0.0/16 RFC 1918
        if (b[0] >= 224) return true; // multicast + reserved + broadcast
        return false;
    }
    const b = addr.ip6.bytes;
    var all_zero = true;
    for (b[0..15]) |x| if (x != 0) {
        all_zero = false;
        break;
    };
    if (all_zero and (b[15] == 0 or b[15] == 1)) return true; // :: or ::1
    if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7 ULA (incl. fd00:ec2::254)
    if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true; // fe80::/10 link-local
    if (b[0] == 0xff) return true; // ff00::/8 multicast
    return false;
}

fn isLocalhostName(host: []const u8) bool {
    const clean = std.mem.trimEnd(u8, host, ".");
    return std.ascii.eqlIgnoreCase(clean, "localhost") or
        (clean.len > ".localhost".len and std.ascii.endsWithIgnoreCase(clean, ".localhost"));
}

fn acquirePooledOrPreflightDns(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    url: []const u8,
    timeout_ms: i64,
    cancel: ?*std.atomic.Value(bool),
    block_private_ips: bool,
) Error!?*std.http.Client.Connection {
    const uri = std.Uri.parse(url) catch return error.InvalidRequest;
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return error.InvalidRequest;
    const port: u16 = uri.port orelse switch (protocol) {
        .plain => @as(u16, 80),
        .tls => @as(u16, 443),
    };
    if (block_private_ips) {
        const host_comp = uri.host orelse return error.InvalidRequest;
        var raw_host_buffer: [Io.net.HostName.max_len]u8 = undefined;
        const raw_host = host_comp.toRaw(&raw_host_buffer) catch return error.InvalidRequest;
        const dest_raw = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
            raw_host[1 .. raw_host.len - 1]
        else
            raw_host;
        if (isLocalhostName(dest_raw)) {
            setTransportDetail("ssrf {s}: loopback host blocked", .{raw_host});
            return error.BlockedAddress;
        }
        if (Io.net.IpAddress.parse(dest_raw, port)) |lit_addr| {
            if (isPrivateOrSpecialIp(lit_addr)) {
                setTransportDetail("ssrf {s}: private or special IP blocked", .{raw_host});
                return error.BlockedAddress;
            }
        } else |_| {}
    }
    var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
    const destination = std.Io.net.HostName.fromUri(uri, &host_buffer) catch return error.InvalidRequest;
    const proxy = switch (protocol) {
        .plain => client.http_proxy,
        .tls => client.https_proxy,
    };

    if (proxy == null) {
        while (client.connection_pool.findConnection(client.io, .{
            .host = destination,
            .port = port,
            .protocol = protocol,
        }) catch |err| switch (err) {
            error.Canceled => return error.Cancelled,
        }) |connection| {
            if (pooledConnectionIsReusable(client.io, connection)) return connection;
            std.log.debug("discarding stale pooled HTTP connection to {s}:{d}", .{ destination.bytes, port });
            connection.closing = true;
            client.connection_pool.release(connection, client.io);
        }
    }

    const host = if (proxy) |configured| configured.host else destination;
    const resolve_port = if (proxy) |configured| configured.port else port;
    if (Io.net.IpAddress.parse(host.bytes, resolve_port)) |addr| {
        if (block_private_ips and proxy == null and isPrivateOrSpecialIp(addr)) {
            setTransportDetail("ssrf {s}: private or special IP blocked", .{host.bytes});
            return error.BlockedAddress;
        }
        return null;
    } else |_| {}
    if (isCancelled(cancel)) return error.Cancelled;

    const executable = std.process.executablePathAlloc(client.io, gpa) catch |err|
        return mapConnectAt("resolver setup", host.bytes, err);
    defer gpa.free(executable);
    var port_buffer: [8]u8 = undefined;
    const port_text = std.fmt.bufPrint(&port_buffer, "{d}", .{resolve_port}) catch return error.InvalidRequest;
    const bounded_ms: u32 = @intCast(@min(@max(timeout_ms, 1), std.math.maxInt(u32)));
    const result = process_io.run(gpa, client.io, .{
        .argv = &.{ executable, "resolve_host", host.bytes, port_text },
        .stdout_limit = 128,
        .stderr_limit = 4096,
        .timeout_ms = bounded_ms,
        .cancel = cancel,
    }) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => return mapConnectAt("resolver spawn", host.bytes, err),
    };
    defer result.deinit(gpa);
    if (result.timed_out) {
        setTransportDetail("dns {s}: timed out after {d} ms", .{ host.bytes, bounded_ms });
        return error.HttpTimeout;
    }
    if (result.term != .exited or result.term.exited != 0) {
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        const stderr_excerpt = stderr[0..@min(stderr.len, 120)];
        if (stderr_excerpt.len > 0)
            setTransportDetail("dns {s}: resolver {t}: {s}", .{ host.bytes, result.term, stderr_excerpt })
        else
            setTransportDetail("dns {s}: resolver {t}", .{ host.bytes, result.term });
        transport_cause = error.NameResolutionFailed;
        return error.ConnectFailed;
    }
    const resolved_text = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (block_private_ips and proxy == null) {
        const resolved_addr = Io.net.IpAddress.parse(resolved_text, resolve_port) catch {
            setTransportDetail("ssrf {s}: unparseable resolved IP", .{host.bytes});
            return error.BlockedAddress;
        };
        if (isPrivateOrSpecialIp(resolved_addr)) {
            setTransportDetail("ssrf {s} -> {s}: private or special IP blocked", .{ host.bytes, resolved_text });
            return error.BlockedAddress;
        }
    }
    const resolved_host = Io.net.HostName.init(resolved_text) catch |err|
        return mapConnectAt("resolver output", host.bytes, err);
    const connect_protocol = if (proxy) |configured| configured.protocol else protocol;
    if (connect_protocol == .tls) ensureTlsReady(client) catch |err| {
        if (err == error.ConnectFailed)
            setTransportDetail("tls setup {s}: {t}", .{ host.bytes, transport_cause orelse err });
        return err;
    };
    const connection = client.connectTcpOptions(.{
        .host = resolved_host,
        .port = resolve_port,
        .protocol = connect_protocol,
        // Connection identity remains the logical hostname: HTTPS still
        // verifies/SNI-routes the certificate for the requested origin (or
        // proxy), never for the numeric address used by connect(2).
        .proxied_host = host,
        .proxied_port = resolve_port,
    }) catch |err| return mapConnectAt("tcp connect", host.bytes, err);
    if (proxy != null) {
        // Prime the proxy connection under its logical hostname. client.connect
        // will acquire it and apply CONNECT/ordinary-proxy semantics itself.
        client.connection_pool.release(connection, client.io);
        return null;
    }
    return connection;
}

pub fn testUrl(allocator: std.mem.Allocator, server: *const Io.net.Server) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:{d}/test", .{server.socket.address.getPort()}, 0);
}

pub fn serveDelayedResponse(io: Io, server: *Io.net.Server, delay_ms: i64, body: []const u8) void {
    var stream = server.accept(io) catch return;
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = Io.net.Stream.Reader.init(stream, io, &read_buffer);
    _ = reader.interface.takeDelimiterInclusive('\n') catch return;
    io.sleep(.fromMilliseconds(delay_ms), .awake) catch return;
    var write_buffer: [4096]u8 = undefined;
    var writer = Io.net.Stream.Writer.init(stream, io, &write_buffer);
    writer.interface.print(
        "HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
        .{ body.len, body },
    ) catch return;
    writer.interface.flush() catch return;
}

pub fn discardChunk(_: void, _: []const u8) bool {
    return true;
}

pub fn streamPostTask(
    comptime Ctx: type,
    comptime on_chunk: fn (Ctx, []const u8) bool,
) fn (std.mem.Allocator, Io, StreamRequest, Ctx) Error!Response {
    return struct {
        fn run(gpa: std.mem.Allocator, io: Io, request: StreamRequest, ctx: Ctx) Error!Response {
            return @This().call(gpa, io, request, ctx);
        }

        fn call(gpa: std.mem.Allocator, io: Io, request: StreamRequest, ctx: Ctx) Error!Response {
            return @import("http.zig").streamPost(gpa, io, request, ctx, on_chunk);
        }
    }.run;
}

pub fn readTestRequest(io: Io, stream: Io.net.Stream) !void {
    var read_buffer: [8192]u8 = undefined;
    var reader = Io.net.Stream.Reader.init(stream, io, &read_buffer);
    var content_length: usize = 0;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
            const value = std.mem.trim(u8, trimmed["content-length:".len..], " \t");
            content_length = try std.fmt.parseInt(usize, value, 10);
        }
    }
    try reader.interface.discardAll(content_length);
}

pub fn writeTestResponse(io: Io, stream: Io.net.Stream, keep_alive: bool) !void {
    var write_buffer: [1024]u8 = undefined;
    var writer = Io.net.Stream.Writer.init(stream, io, &write_buffer);
    try writer.interface.print(
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: {s}\r\n\r\nok",
        .{if (keep_alive) "keep-alive" else "close"},
    );
    try writer.interface.flush();
}
