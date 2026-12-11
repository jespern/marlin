//! marlin web: a localhost HTTP bridge in front of the daemon socket (POC).
//!
//! Routes:
//!   GET  /               embedded single-page UI (webui.html)
//!   GET  /events?sid=N   SSE stream on a dedicated daemon connection:
//!                        session_watch + bounded sub(sid); every daemon
//!                        NDJSON line is forwarded verbatim as one event.
//!   GET  /history?sid=N&before=S
//!                        one bounded older-history page as finite SSE
//!   POST /send           body = ONE ClientMsg JSON line, forwarded on a
//!                        fresh daemon connection; the first daemon reply
//!                        line comes back as application/json.
//!   GET  /blob?hash=H    one stored image (an attachment or a tool's
//!                        image) as raw bytes, for <img> in the transcript.
//!   POST /mcp            Marlin's MCP server for assistants outside it,
//!                        bearer tokens instead of pairing (mcp_server.zig).
//!
//! The web layer holds no session state: subscriptions live on the SSE
//! connection, everything else is stateless per request — the same shape as
//! any other marlin client.
//!
//! Binds `[web] listen` (127.0.0.1 by default). Loopback is trusted as
//! before: a loopback peer asking for a loopback Host needs no login. Every
//! other request names one of `[web] hosts` — the address a reverse proxy
//! serves over HTTPS — and must carry a paired device cookie
//! (mobile/pairing.zig): the phone types a code the terminal shows, once.
//! Unpaired requests get only the app shell, /connection, and /pair. With
//! `[web] proxy` set, no other non-loopback peer may even connect.
//! What a BROWSER can be tricked into sending identifies itself in headers:
//! DNS rebinding arrives under a foreign Host, cross-site POSTs carry a
//! foreign Origin. Both are rejected. A hostile local user is explicitly out
//! of scope (loopback is machine-wide — keep /web disabled on a multi-user box).
//! Serving honors `[web] enabled` (off by default; /web enable|disable
//! persists the switch, MARLIN_WEB=1 overrides for one-offs).
//!
//! Requests log one Common Log Format line each to stderr — the daemon's
//! companion ring captures them, so the /web tab reads like an access.log.

const std = @import("std");
const Io = std.Io;

const config = @import("../core/config.zig");
const build_options = @import("build_options");
const proto = @import("../core/proto.zig");
const attach = @import("attach.zig");
const media = @import("media.zig");

const html = @embedFile("webui.html");
const StaticAsset = struct {
    path: []const u8,
    content_type: []const u8,
    body: []const u8,
};
const webui_assets = [_]StaticAsset{
    .{ .path = "/webui/styles.css", .content_type = "text/css; charset=utf-8", .body = @embedFile("webui/styles.css") },
    .{ .path = "/webui/app.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/app.js") },
    .{ .path = "/webui/protocol.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/protocol.js") },
    .{ .path = "/webui/markdown.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/markdown.js") },
    .{ .path = "/webui/shell_format.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/shell_format.js") },
    .{ .path = "/webui/sgr.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/sgr.js") },
    .{ .path = "/webui/storage.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/storage.js") },
    .{ .path = "/webui/transcript.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/transcript.js") },
    .{ .path = "/webui/shell_view.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("webui/shell_view.js") },
};

pub fn findWebuiAsset(path: []const u8) ?StaticAsset {
    for (webui_assets) |asset| {
        if (std.mem.eql(u8, asset.path, path)) return asset;
    }
    return null;
}
const mobile_push = @import("../mobile/push.zig");
const pairing = @import("../mobile/pairing.zig");
const voice_transcribe = @import("../core/voice_transcribe.zig");
const mcp_server = @import("mcp_server.zig");
const mcp_tokens = @import("../mobile/mcp_tokens.zig");

extern "c" fn gethostname(name: [*]u8, len: usize) c_int;
const web_shell = @import("web_shell.zig");
const service_worker = @embedFile("webui-sw.js");
const icon_180 = @embedFile("webui-icon-180.png");
const icon_512 = @embedFile("webui-icon-512.jpg");
const manifest =
    \\{"name":"marlin","short_name":"marlin","start_url":"/","display":"standalone",
    \\"background_color":"#17191d","theme_color":"#17191d","icons":[
    \\{"src":"/icon-180.png","sizes":"180x180","type":"image/png"},
    \\{"src":"/icon-512.jpg","sizes":"512x512","type":"image/jpeg"}]}
;
const default_port: u16 = 8377;
/// One /send body: room for a message with the daemon's attachment ceiling
/// (4 images, 20 MiB decoded) in base64, plus the text.
pub const max_send_bytes = 28 * 1024 * 1024;
/// One dictation clip: minutes of compressed phone audio.
pub const max_clip_bytes = 25 * 1024 * 1024;

/// Maximum concurrent HTTP/SSE/WebSocket connections served by `marlin _web`.
const max_open_connections: usize = 128;
/// Per-operation socket timeout for normal request/response exchanges (seconds).
/// Cleared before entering long-lived SSE/WebSocket streams.
const http_io_timeout_s: c_long = 30;

const webui_csp =
    "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data:; connect-src 'self' ws: wss:; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";

/// Strict allowlist of `ClientMsg` variants the WebUI is permitted to send via
/// `POST /send`. Every variant here is a request-reply message used by
/// `src/client/webui/`; admin/control/persistence verbs (`shell_*`, `mcp_add`,
/// `web_pair`, `mcp_token_*`, `project_permissions`, `plugin`, `setup_apply`,
/// `cc_approval`, `shutdown`, and fire-and-forget messages) are rejected.
pub fn allowedOverWeb(msg: proto.ClientMsg) bool {
    return switch (msg) {
        .session_list,
        .session_create,
        .session_rename,
        .session_archive,
        .session_set_model,
        .session_set_sandbox,
        .session_set_approvals,
        .session_set_plan_mode,
        .session_compact,
        .session_autocompact,
        .session_runtime,
        .input,
        .unqueue,
        .approve,
        .question_answer,
        .plan_accept,
        .plan_clear,
        .interrupt,
        .model_list,
        .presence,
        .reboot,
        => true,
        else => false,
    };
}

/// Block on the daemon-held stdin pipe; its EOF means the daemon exited (any
/// cause), so exit too. Runs on a detached thread — the process dying is the
/// point, so there is nothing to join.
fn parentDeathWatch(io: Io) void {
    const in = Io.File.stdin();
    var buf: [64]u8 = undefined;
    while (true) {
        const n = in.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        // Any byte: the daemon is handing over (web_service.drain).
        if (!draining.swap(true, .acq_rel)) {
            const wake = accept_wake.load(.acquire);
            if (wake >= 0) _ = std.c.write(wake, "d", 1);
        }
    }
    std.process.exit(0);
}

/// Draining for a handover: stop accepting, let open connections finish
/// (their daemon connections are closing), then exit.
var draining: std.atomic.Value(bool) = .init(false);
/// Write end of the accept loop's wake pipe; -1 before it exists.
var accept_wake: std.atomic.Value(i32) = .init(-1);
var open_connections: std.atomic.Value(usize) = .init(0);
/// Set when the last open connection ends during a drain.
var connections_done: Io.Event = .unset;
/// How long a drain waits for open connections before exiting anyway.
const drain_grace_ms: i64 = 3_000;

pub fn serve(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    args: []const [:0]const u8,
) !u8 {
    // Off by default; enabling is an explicit user choice (/web enable
    // or `[web] enabled = true`), so honor it and say the way on.
    var loaded = config.load(gpa, io, environ) catch |e| {
        std.log.err("cannot load config: {t}", .{e});
        return 1;
    };
    defer loaded.deinit();
    const cfg = loaded.value;
    if (!cfg.web_enabled) {
        std.log.err(
            "the web ui is disabled — run /web enable in marlin (or set [web] enabled = true; MARLIN_WEB=1 for a one-off).",
            .{},
        );
        return 2;
    }
    var port: u16 = cfg.web_port;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch {
                std.log.err("invalid port '{s}'", .{args[i]});
                return 2;
            };
        }
    }
    const listen_addrs = switch (try parseListenAddrs(gpa, cfg.web_listen, port)) {
        .ok => |addrs| addrs,
        .empty => {
            std.log.err("[web] listen must name at least one IP address", .{});
            return 2;
        },
        .invalid => |bad| {
            std.log.err("[web] listen = \"{s}\" is not an IP address", .{bad});
            return 2;
        },
    };
    defer gpa.free(listen_addrs);
    const proxy: ?Io.net.IpAddress = if (cfg.web_proxy) |text| Io.net.IpAddress.parse(text, 0) catch {
        std.log.err("[web] proxy = \"{s}\" is not an IP address", .{text});
        return 2;
    } else null;

    // Connect once up front: autostarts the daemon and fails fast on a
    // broken socket before we claim the HTTP port.
    const probe = attach.connect(gpa, io, environ, self_exe) catch |e| {
        std.log.err("cannot reach daemon: {t}", .{e});
        return 1;
    };
    probe.deinit();

    // Exit when the spawning daemon goes away. Without this an orphaned
    // companion outlives its daemon and keeps the port (see web_service.zig).
    // reuse_address stays on so /reboot can rebind through TIME_WAIT; the
    // watchdog is what actually prevents two live listeners coexisting, since
    // it reaps the old companion before the new one binds.
    if (!(Io.File.stdin().isTty(io) catch true)) {
        const watch = std.Thread.spawn(.{}, parentDeathWatch, .{io}) catch null;
        if (watch) |t| t.detach();
    }

    const servers = try gpa.alloc(Io.net.Server, listen_addrs.len);
    defer gpa.free(servers);
    var bound: usize = 0;
    defer for (servers[0..bound]) |*s| s.deinit(io);
    for (listen_addrs) |addr| {
        servers[bound] = addr.listen(io, .{ .reuse_address = true }) catch |e| {
            std.log.err("cannot listen on {f}: {t}", .{ addr, e });
            return 1;
        };
        bound += 1;
    }

    const pairing_root = pairing.stateRoot(gpa, environ) catch null;
    defer if (pairing_root) |root| gpa.free(root);
    var settings: Settings = .{
        .hosts = cfg.web_hosts,
        .proxy = proxy,
        .push_enabled = cfg.web_push and environ.get("MARLIN_REMOTE") == null,
        .pairing_root = pairing_root,
    };
    var startup_buf: [512]u8 = undefined;
    std.log.info("{s}", .{formatStartupLine(&startup_buf, listen_addrs, cfg.web_hosts)});
    if (cfg.web_hosts.len > 0) {
        std.log.info("phone: https://{s}/ (paired devices only)", .{cfg.web_hosts[0]});
    } else if (!allLoopback(listen_addrs)) {
        std.log.warn("listening beyond loopback with no [web] hosts: remote requests are refused", .{});
    }

    var wake_fds: [2]std.posix.fd_t = .{ -1, -1 };
    if (std.c.pipe(&wake_fds) == 0) {
        for (wake_fds) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        accept_wake.store(wake_fds[1], .release);
    }
    defer {
        accept_wake.store(-1, .release);
        if (wake_fds[0] >= 0) _ = std.c.close(wake_fds[0]);
        if (wake_fds[1] >= 0) _ = std.c.close(wake_fds[1]);
    }
    const has_wake = wake_fds[0] >= 0;
    const pollfds = try gpa.alloc(std.c.pollfd, bound + @intFromBool(has_wake));
    defer gpa.free(pollfds);
    for (servers[0..bound], 0..) |s, idx| {
        pollfds[idx] = .{ .fd = s.socket.handle, .events = std.c.POLL.IN, .revents = 0 };
    }
    if (has_wake) {
        pollfds[bound] = .{ .fd = wake_fds[0], .events = std.c.POLL.IN, .revents = 0 };
    }
    accept_loop: while (!draining.load(.acquire)) {
        for (pollfds) |*p| p.revents = 0;
        if (std.c.poll(pollfds.ptr, @intCast(pollfds.len), -1) < 0) continue; // EINTR
        if (has_wake and pollfds[bound].revents != 0) break;
        for (servers[0..bound], 0..) |*server, idx| {
            const revents = pollfds[idx].revents;
            if (revents == 0) continue;
            if ((revents & std.c.POLL.IN) == 0) break :accept_loop;
            var stream = server.accept(io) catch {
                if (draining.load(.acquire)) break :accept_loop;
                continue;
            };
            const peer = stream.socket.address;
            if (!peerAllowed(proxy, peer)) {
                std.log.warn("refused {f}: not the [web] proxy", .{peer});
                stream.close(io);
                continue;
            }
            if (open_connections.load(.acquire) >= max_open_connections) {
                std.log.warn("refused {f}: connection limit ({d}) reached", .{ peer, max_open_connections });
                stream.close(io);
                continue;
            }
            const ctx = gpa.create(ConnCtx) catch {
                stream.close(io);
                continue;
            };
            ctx.* = .{ .gpa = gpa, .io = io, .environ = environ, .self_exe = self_exe, .stream = stream, .peer = peer, .settings = &settings };
            const thread = std.Thread.spawn(.{}, connMain, .{ctx}) catch {
                stream.close(io);
                gpa.destroy(ctx);
                continue;
            };
            thread.detach();
        }
    }
    if (draining.load(.acquire)) {
        // Refuse new connections now; the successor's companion takes the
        // port once this process is gone.
        for (servers[0..bound]) |*s| s.deinit(io);
        bound = 0;
        if (open_connections.load(.acquire) > 0)
            connections_done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(drain_grace_ms), .clock = .awake } }) catch {};
        std.process.exit(0);
    }
    return 0;
}

/// Read once at startup and shared by every connection thread.
const Settings = struct {
    /// `[web] hosts`: public names allowed in Host/Origin besides loopback.
    hosts: []const []const u8,
    proxy: ?Io.net.IpAddress,
    push_enabled: bool,
    /// pairing.json's directory; null without HOME/XDG_STATE_HOME, in which
    /// case nothing can pair and only loopback works.
    pairing_root: ?[]const u8,
    /// Serializes this process's read-modify-write of pairing.json.
    pair_mutex: Io.Mutex = .init,
    /// Serializes `/transcribe` so concurrent clips cannot OOM the host.
    transcribe_mutex: Io.Mutex = .init,
};

const ConnCtx = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
    stream: Io.net.Stream,
    peer: Io.net.IpAddress,
    settings: *Settings,
};

fn setSocketTimeout(fd: std.posix.fd_t, seconds: c_long) void {
    const tv: std.posix.timeval = .{ .sec = seconds, .usec = 0 };
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, &tv, @sizeOf(@TypeOf(tv)));
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, &tv, @sizeOf(@TypeOf(tv)));
}

fn sanitizeLogBytes(buf: []u8) void {
    for (buf) |*b| {
        if (b.* < 0x20 or b.* == 0x7f) b.* = '?';
    }
}

fn connMain(ctx: *ConnCtx) void {
    // Copied: `ctx` is freed by the defer below, which runs first.
    const io = ctx.io;
    _ = open_connections.fetchAdd(1, .acq_rel);
    defer if (open_connections.fetchSub(1, .acq_rel) == 1 and draining.load(.acquire)) connections_done.set(io);
    defer ctx.gpa.destroy(ctx);
    var stream = ctx.stream;
    defer stream.close(ctx.io);
    setSocketTimeout(stream.socket.handle, http_io_timeout_s);

    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var reader = Io.net.Stream.Reader.init(stream, ctx.io, &rbuf);
    var writer = Io.net.Stream.Writer.init(stream, ctx.io, &wbuf);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    while (true) {
        var req = http_server.receiveHead() catch return;
        handleRequest(ctx, &req) catch return;
    }
}

/// What one finished request logs: the response status and body bytes.
const Access = struct { status: std.http.Status = .ok, bytes: u64 = 0 };

/// respond() plus access accounting — every terminal reply goes through here
/// so the log line carries the real status and size.
fn reply(req: *std.http.Server.Request, access: *Access, body: []const u8, options: std.http.Server.Request.RespondOptions) !void {
    access.* = .{ .status = options.status, .bytes = body.len };
    try req.respond(body, options);
}

const clf_months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Common Log Format timestamp: `08/Sep/2026:14:12:33 +0000` (UTC — marlin
/// logs carry no local timezone database).
pub fn clfTime(buf: []u8, epoch_seconds: i64) []const u8 {
    const secs = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(epoch_seconds, 0)) };
    const year_day = secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = secs.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>2}/{s}/{d}:{d:0>2}:{d:0>2}:{d:0>2} +0000", .{
        month_day.day_index + 1,
        clf_months[month_day.month.numeric() - 1],
        year_day.year,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch buf[0..0];
}

/// The parts of a request head that outlive its body. Reading a body
/// invalidates `req.head` strings and may reuse the header buffer, so every
/// handler reads these instead.
const Head = struct {
    method: std.http.Method,
    version: std.http.Version,
    target_buf: [512]u8 = undefined,
    target_len: usize = 0,
    client_buf: [64]u8 = undefined,
    client_len: usize = 0,
    user_agent: []const u8 = "",
    user_agent_buf: [256]u8 = undefined,
    https: bool = false,

    fn target(self: *const Head) []const u8 {
        return self.target_buf[0..self.target_len];
    }
    fn client(self: *const Head) []const u8 {
        return self.client_buf[0..self.client_len];
    }
};

/// One access.log line per finished request, written directly to stderr
/// (NOT std.log: no `info:` prefix) so the companion ring and the /web tab
/// show plain Common Log Format. Streams log at completion with their total
/// body bytes, the way nginx does.
fn logAccess(ctx: *ConnCtx, head: *const Head, access: Access) void {
    var when_buf: [40]u8 = undefined;
    const when = clfTime(&when_buf, Io.Timestamp.now(ctx.io, .real).toSeconds());
    var buffer: [1024]u8 = undefined;
    var writer = Io.File.stderr().writer(ctx.io, &buffer);
    writer.interface.print("{s} - - [{s}] \"{s} {s} {s}\" {d} {d}\n", .{
        head.client(),
        when,
        @tagName(head.method),
        head.target(),
        @tagName(head.version),
        @backingInt(access.status),
        access.bytes,
    }) catch return;
    writer.interface.flush() catch {};
}

fn handleRequest(ctx: *ConnCtx, req: *std.http.Server.Request) !void {
    var head: Head = .{ .method = req.head.method, .version = req.head.version };
    head.target_len = @min(req.head.target.len, head.target_buf.len);
    @memcpy(head.target_buf[0..head.target_len], req.head.target[0..head.target_len]);
    sanitizeLogBytes(head.target_buf[0..head.target_len]);
    const trusted_proxy = isLoopback(ctx.peer) or (ctx.settings.proxy != null and sameHost(ctx.settings.proxy.?, ctx.peer));
    const forwarded_for = headerValue(req, "x-forwarded-for");
    const forwarded_host = headerValue(req, "x-forwarded-host");
    const forwarded_proto = headerValue(req, "x-forwarded-proto");
    const forwarded = headerValue(req, "forwarded");
    head.client_len = clientAddress(&head.client_buf, ctx.settings.proxy, ctx.peer, forwarded_for).len;
    sanitizeLogBytes(head.client_buf[0..head.client_len]);
    if (headerValue(req, "user-agent")) |ua| {
        const n = @min(ua.len, head.user_agent_buf.len);
        @memcpy(head.user_agent_buf[0..n], ua[0..n]);
        head.user_agent = head.user_agent_buf[0..n];
    }
    head.https = trusted_proxy and forwardedIsHttps(forwarded_proto, forwarded);
    const proxy_headers = hasProxyHeaders(forwarded_for, forwarded_host, forwarded_proto, forwarded);
    const target = head.target();
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    var access = Access{};
    defer logAccess(ctx, &head, access);

    // These header checks close the ways a BROWSER can be steered across the
    // boundary. DNS rebinding reaches us under the attacker's Host; a
    // cross-site or cross-port POST carries a mismatched Origin or
    // Sec-Fetch-Site. Same-origin requests, curl, and the installed PWA pass.
    const settings = ctx.settings;
    const host = headerValue(req, "host");
    if (!hostAllowed(settings.hosts, host)) {
        try reply(req, &access, "forbidden: unrecognized Host\n", .{ .status = .forbidden });
        return;
    }
    const local = isLocal(ctx.peer, host, proxy_headers);
    const origin_hdr = headerValue(req, "origin");
    const fetch_site = headerValue(req, "sec-fetch-site");
    if (req.head.method == .POST and (!originMatchesRequest(settings.hosts, host, origin_hdr, local, head.https) or !secFetchSiteAllowed(fetch_site))) {
        try reply(req, &access, "forbidden: cross-origin request\n", .{ .status = .forbidden });
        return;
    }

    // Assistants outside Marlin hold a bearer token instead of a device
    // cookie, from anywhere, loopback included (mcp_server.zig).
    if (std.mem.eql(u8, path, mcp_server.path)) {
        try serveMcp(ctx, req, &access);
        return;
    }

    // Loopback asking directly for itself is trusted, as it always was.
    // Anything addressed to a public name — or carrying reverse-proxy
    // forwarding headers from a misconfigured local proxy — is remote and
    // must be paired.
    var token_buf: [pairing.token_len]u8 = undefined;
    const auth_device = if (local) null else knownDevice(ctx, &token_buf, headerValue(req, "cookie"), headerValue(req, "authorization"));
    const device: ?[]const u8 = if (auth_device) |d| d.token else null;
    const device_id: ?u32 = if (auth_device) |d| d.id else null;
    const paired = local or device != null;
    if (!paired and !publicRoute(req.head.method, path)) {
        try reply(req, &access,
            \\{"err":{"code":"unpaired","msg":"pair this device first"}}
        , .{ .status = .forbidden, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        return;
    }

    if (std.mem.eql(u8, target, "/connection")) {
        const body = try std.json.Stringify.valueAlloc(ctx.gpa, .{
            .host = if (settings.hosts.len > 0) settings.hosts[0] else null,
            .push_enabled = settings.push_enabled,
            .paired = paired,
            // For ~/… paths in the status line, as the TUI shows them; only
            // a paired device learns the account's home directory.
            .home = if (paired) ctx.environ.get("HOME") else null,
            // For the empty-session card, as the terminal shows it.
            .version = if (paired) build_options.version else null,
        }, .{});
        defer ctx.gpa.free(body);
        // Each visit renews a paired device's cookie, so it never lapses
        // while the phone is in use. Remote paired cookies always carry Secure.
        var cookie_buf: [256]u8 = undefined;
        const renew: []const std.http.Header = if (device) |token| &.{.{ .name = "set-cookie", .value = deviceCookie(&cookie_buf, token, head.https or !local) }} else &.{};
        var headers: [3]std.http.Header = .{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "cache-control", .value = "no-store" }, undefined };
        if (renew.len == 1) headers[2] = renew[0];
        try reply(req, &access, body, .{ .extra_headers = headers[0 .. 2 + renew.len] });
    } else if (std.mem.eql(u8, path, "/pair") and req.head.method == .POST) {
        try servePair(ctx, req, &head, local, &access);
    } else if (std.mem.eql(u8, target, "/sw.js")) {
        try reply(req, &access, service_worker, .{ .extra_headers = &.{ .{ .name = "content-type", .value = "text/javascript" }, .{ .name = "cache-control", .value = "no-cache" } } });
    } else if (std.mem.eql(u8, path, "/transcribe") and req.head.method == .POST) {
        try serveTranscribe(ctx, req, &access);
    } else if (std.mem.startsWith(u8, path, "/push/")) {
        try servePush(ctx, req, path, device_id, &access);
    } else if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        try reply(req, &access, html, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "content-security-policy", .value = webui_csp },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        } });
    } else if (findWebuiAsset(path)) |asset| {
        try reply(req, &access, asset.body, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = asset.content_type },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        } });
    } else if (std.mem.eql(u8, target, "/manifest.webmanifest")) {
        try reply(req, &access, manifest, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "application/manifest+json" },
        } });
    } else if (std.mem.eql(u8, target, "/icon-180.png")) {
        try reply(req, &access, icon_180, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "image/png" },
        } });
    } else if (std.mem.eql(u8, target, "/icon-512.jpg")) {
        try reply(req, &access, icon_512, .{ .extra_headers = &.{
            .{ .name = "content-type", .value = "image/jpeg" },
        } });
    } else if (std.mem.startsWith(u8, target, "/events")) {
        setSocketTimeout(ctx.stream.socket.handle, 0);
        try serveEvents(ctx, req, target, device, &access);
        // An event stream has no length: only closing the connection tells
        // the client it ended (a revoked device, a daemon that went away).
        return error.StreamEnded;
    } else if (std.mem.eql(u8, path, "/shell")) {
        try serveShell(ctx, req, target, host, local, head.https, device, &access);
        // The connection was the shell's WebSocket; nothing follows it.
        return error.StreamEnded;
    } else if (std.mem.startsWith(u8, target, "/history")) {
        try serveHistory(ctx, req, target, &access);
        return error.StreamEnded;
    } else if (std.mem.eql(u8, path, "/blob") and (req.head.method == .GET or req.head.method == .HEAD)) {
        try serveBlob(ctx, req, target, &access);
    } else if (std.mem.eql(u8, target, "/send") and req.head.method == .POST) {
        try serveSend(ctx, req, &access);
    } else {
        try reply(req, &access, "not found\n", .{ .status = .not_found });
    }
}

/// What an unpaired device may load: the app shell (so it can show the
/// pairing screen), /connection (so it knows to), and /pair itself.
pub fn publicRoute(method: std.http.Method, path: []const u8) bool {
    if (method == .POST) return std.mem.eql(u8, path, "/pair");
    if (method != .GET and method != .HEAD) return false;
    if (findWebuiAsset(path) != null) return true;
    const routes = [_][]const u8{ "/", "/index.html", "/manifest.webmanifest", "/icon-180.png", "/icon-512.jpg", "/sw.js", "/connection" };
    for (routes) |route| {
        if (std.mem.eql(u8, path, route)) return true;
    }
    return false;
}

const AuthDevice = struct { token: []const u8, id: u32 };

/// The device token + id from either an Authorization: Bearer header (native
/// clients storing the token in Keychain) or the paired device cookie, copied
/// into `buf`; null otherwise.
fn knownDevice(ctx: *ConnCtx, buf: *[pairing.token_len]u8, cookie_header: ?[]const u8, auth_header: ?[]const u8) ?AuthDevice {
    const root = ctx.settings.pairing_root orelse return null;
    const token = deviceTokenFromHeaders(cookie_header, auth_header) orelse return null;
    if (token.len != pairing.token_len) return null;
    const id = (pairing.verifyId(ctx.gpa, ctx.io, root, token) catch null) orelse return null;
    @memcpy(buf, token);
    return .{ .token = buf, .id = id };
}

pub fn deviceTokenFromHeaders(cookie_header: ?[]const u8, auth_header: ?[]const u8) ?[]const u8 {
    if (auth_header) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len > "Bearer ".len and std.ascii.eqlIgnoreCase(trimmed[0.."Bearer ".len], "Bearer ")) {
            const token = std.mem.trim(u8, trimmed["Bearer ".len..], " \t");
            if (token.len > 0) return token;
        }
    }
    return cookieValue(cookie_header, pairing.cookie_name);
}

pub fn deviceCookie(buf: []u8, token: []const u8, secure: bool) []const u8 {
    return std.fmt.bufPrint(buf, "{s}={s}; Path=/; Max-Age={d}; HttpOnly; SameSite=Lax{s}", .{
        pairing.cookie_name,
        token,
        pairing.cookie_max_age_s,
        if (secure) "; Secure" else "",
    }) catch unreachable;
}

/// POST /pair {"code":"123456"}: trade the code /web shows for a device
/// cookie. A wrong guess counts against the code (pairing.max_failures).
fn servePair(ctx: *ConnCtx, req: *std.http.Server.Request, head: *const Head, local: bool, access: *Access) !void {
    const json_header = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};
    const root = ctx.settings.pairing_root orelse {
        try reply(req, access,
            \\{"err":{"code":"pairing","msg":"pairing needs a state directory on the Marlin host"}}
        , .{ .status = .service_unavailable, .extra_headers = &json_header });
        return;
    };
    var body_buf: [256]u8 = undefined;
    const body_reader = try req.readerExpectContinue(&body_buf);
    const body = body_reader.allocRemaining(ctx.gpa, .limited(body_buf.len)) catch {
        try reply(req, access, "body too large\n", .{ .status = .payload_too_large, .keep_alive = false });
        return error.BodyTooLarge;
    };
    defer ctx.gpa.free(body);
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const attempt = std.json.parseFromSliceLeaky(struct { code: []const u8 }, arena_state.allocator(), body, .{ .ignore_unknown_fields = true }) catch {
        try reply(req, access,
            \\{"err":{"code":"bad_msg","msg":"expected {\"code\":\"...\"}"}}
        , .{ .status = .bad_request, .extra_headers = &json_header });
        return;
    };

    const name = pairing.deviceName(if (head.user_agent.len > 0) head.user_agent else null);
    const now_ms = Io.Timestamp.now(ctx.io, .real).toMilliseconds();
    const redeemed = blk: {
        ctx.settings.pair_mutex.lockUncancelable(ctx.io);
        defer ctx.settings.pair_mutex.unlock(ctx.io);
        break :blk pairing.redeem(ctx.gpa, ctx.io, root, attempt.code, name, now_ms) catch |err| {
            std.log.err("pairing failed: {t}", .{err});
            try reply(req, access,
                \\{"err":{"code":"pairing","msg":"could not save the pairing; see /web on the Marlin host"}}
            , .{ .status = .internal_server_error, .extra_headers = &json_header });
            return;
        };
    };
    const device = redeemed orelse {
        std.log.warn("pairing attempt from {s} rejected", .{head.client()});
        try reply(req, access,
            \\{"err":{"code":"bad_code","msg":"wrong or expired code — press p in /web for a new one"}}
        , .{ .status = .forbidden, .extra_headers = &json_header });
        return;
    };
    std.log.info("paired {s} #{d} from {s}", .{ name, device.id, head.client() });
    const pair_body = try std.json.Stringify.valueAlloc(ctx.gpa, .{
        .paired = true,
        .token = @as([]const u8, &device.token),
    }, .{});
    defer ctx.gpa.free(pair_body);
    var cookie_buf: [256]u8 = undefined;
    try reply(req, access, pair_body, .{ .extra_headers = &.{
        json_header[0],
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "set-cookie", .value = deviceCookie(&cookie_buf, &device.token, head.https or !local) },
    } });
}

/// POST /mcp: one JSON-RPC message for Marlin's MCP server. The token is
/// checked first; a subscriptions/listen keeps the connection as an event
/// stream (and so ends it, like /events).
fn serveMcp(ctx: *ConnCtx, req: *std.http.Server.Request, access: *Access) !void {
    const json_header: std.http.Header = .{ .name = "content-type", .value = "application/json" };
    if (req.head.method != .POST) {
        // No GET stream: 2026-07-28 listens with subscriptions/listen, and
        // older clients may do without (their spec allows the 405).
        try reply(req, access, "", .{ .status = .method_not_allowed, .extra_headers = &.{.{ .name = "allow", .value = "POST" }} });
        return;
    }
    // Reading the body reuses the header buffer: copy what is needed first.
    var token_buf: [mcp_tokens.token_len]u8 = undefined;
    var token_len: usize = 0;
    var had_token = false;
    if (headerValue(req, "authorization")) |auth| {
        if (auth.len > 7 and std.ascii.eqlIgnoreCase(auth[0..7], "bearer ")) {
            had_token = true;
            const token = std.mem.trim(u8, auth[7..], " ");
            if (token.len == token_buf.len) {
                @memcpy(&token_buf, token);
                token_len = token.len;
            }
        }
    }
    var version_buf: [32]u8 = undefined;
    var method_buf: [64]u8 = undefined;
    var name_buf: [1024]u8 = undefined;
    const version_header = copyHeader(&version_buf, headerValue(req, "mcp-protocol-version"));
    const method_header = copyHeader(&method_buf, headerValue(req, "mcp-method"));
    const name_header = copyHeader(&name_buf, headerValue(req, "mcp-name"));

    const root = ctx.settings.pairing_root orelse {
        try reply(req, access, "MCP tokens need a state directory on the Marlin host\n", .{ .status = .service_unavailable });
        return;
    };
    const token = token_buf[0..token_len];
    const grant = (mcp_tokens.verify(ctx.gpa, ctx.io, root, token) catch null) orelse {
        // RFC 6750: name the scheme; say the token is bad when there was one.
        try reply(req, access, "a valid Marlin MCP token is required (marlin mcp token new <name>)\n", .{
            .status = .unauthorized,
            .extra_headers = &.{.{ .name = "www-authenticate", .value = if (had_token) "Bearer realm=\"marlin\", error=\"invalid_token\"" else "Bearer realm=\"marlin\"" }},
        });
        return;
    };

    var body_buf: [64 * 1024]u8 = undefined;
    const body_reader = try req.readerExpectContinue(&body_buf);
    const body = body_reader.allocRemaining(ctx.gpa, .limited(mcp_server.max_body_bytes)) catch {
        try reply(req, access, "body too large\n", .{ .status = .payload_too_large, .keep_alive = false });
        return error.BodyTooLarge;
    };
    defer ctx.gpa.free(body);
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mcp_ctx: McpCallCtx = .{ .conn_ctx = ctx, .root = root, .token = token };
    const response = try mcp_server.handle(arena, .{
        .body = body,
        .version_header = version_header,
        .method_header = method_header,
        .name_header = name_header,
        .grant = .{ .name = grant.name(), .read = grant.read, .act = grant.act },
    }, .{ .ctx = &mcp_ctx, .call = mcpCallTool });

    if (response.listen) |listen| {
        setSocketTimeout(ctx.stream.socket.handle, 0);
        try serveMcpListen(ctx, req, access, root, token, response.body, listen);
        return error.StreamEnded;
    }
    const status: std.http.Status = @fromBackingInt(@intCast(response.status));
    if (response.status == 202) {
        try reply(req, access, "", .{ .status = .accepted });
    } else if (response.insufficient_scope) |scope| {
        try reply(req, access, response.body, .{ .status = status, .extra_headers = &.{
            json_header,
            .{ .name = "www-authenticate", .value = switch (scope) {
                .read => "Bearer realm=\"marlin\", error=\"insufficient_scope\", scope=\"read\"",
                .act => "Bearer realm=\"marlin\", error=\"insufficient_scope\", scope=\"act\"",
            } },
        } });
    } else {
        try reply(req, access, response.body, .{ .status = status, .extra_headers = &.{ json_header, .{ .name = "cache-control", .value = "no-store" } } });
    }
}

fn copyHeader(buf: []u8, value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    if (v.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

const McpCallCtx = struct {
    conn_ctx: *ConnCtx,
    root: []const u8,
    token: []const u8,
};

/// One tool call, on its own daemon connection for as long as it takes
/// (wait_for_session answers when the other session's turn ends). Re-verifies
/// the MCP bearer token after returning so a revoked token cannot receive the
/// final reply of a parked wait_for_session call.
fn mcpCallTool(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, caller: []const u8, name: []const u8, args_json: []const u8) ?mcp_server.ToolResult {
    const call_ctx: *const McpCallCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const ctx = call_ctx.conn_ctx;
    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch return null;
    defer conn.deinit();
    conn.send(.{ .agent_tool = .{ .request_id = 1, .sid = 0, .caller = caller, .name = name, .args_json = args_json } }) catch return null;
    const result = conn.recvUntil(arena, .agent_tool_result) catch return null;
    if ((mcp_tokens.verify(ctx.gpa, ctx.io, call_ctx.root, call_ctx.token) catch null) == null) {
        return .{ .text = "error: MCP token revoked", .ok = false };
    }
    return .{ .text = result.output, .ok = result.status == .ok };
}

/// subscriptions/listen: the acknowledgement, then one resources/updated
/// each time the attention log grows. Ends when the client goes, the token
/// is revoked, or the daemon goes away, with the closing result in the last
/// two cases.
fn serveMcpListen(ctx: *ConnCtx, req: *std.http.Server.Request, access: *Access, root: []const u8, token: []const u8, ack: []const u8, listen: mcp_server.Listen) !void {
    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch {
        try reply(req, access, "cannot reach daemon\n", .{ .status = .bad_gateway });
        return;
    };
    defer conn.deinit();
    try conn.send(.{ .attention_watch = .{} });

    var stream_buf: [1024]u8 = undefined;
    var response = try req.respondStreaming(&stream_buf, .{ .respond_options = .{
        .transfer_encoding = .none,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "x-accel-buffering", .value = "no" },
        },
    } });
    access.* = .{ .status = .ok, .bytes = 0 };
    const Event = struct {
        fn send(r: *std.http.BodyWriter, a: *Access, data: []const u8) !void {
            try r.writer.writeAll("data: ");
            try r.writer.writeAll(data);
            try r.writer.writeAll("\n\n");
            // Both flushes: the body buffer, then the protocol output.
            try r.writer.flush();
            try r.flush();
            a.bytes += data.len + 8;
        }
    };
    Event.send(&response, access, ack) catch return;
    const updated = listen.updated orelse {
        Event.send(&response, access, listen.end) catch {};
        return;
    };
    while (true) {
        const line = conn.readLine() catch break;
        defer ctx.gpa.free(line);
        if (std.mem.startsWith(u8, line, "{\"attention\":")) {
            Event.send(&response, access, updated) catch return;
        } else if (std.mem.startsWith(u8, line, "{\"mcp_tokens_changed\":")) {
            const still = (mcp_tokens.verify(ctx.gpa, ctx.io, root, token) catch null) != null;
            if (!still) break;
        }
    }
    Event.send(&response, access, listen.end) catch {};
}

/// POST /transcribe: body is one recorded clip (any container ffmpeg reads);
/// replies {"text": "..."} from the daemon host's /voice engine. [voice] is
/// read per request, so running /voice setup needs no restart.
fn serveTranscribe(ctx: *ConnCtx, req: *std.http.Server.Request, access: *Access) !void {
    const json_header = [_]std.http.Header{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "cache-control", .value = "no-store" } };
    var body_buf: [64 * 1024]u8 = undefined;
    const reader = try req.readerExpectContinue(&body_buf);
    const audio = reader.allocRemaining(ctx.gpa, .limited(max_clip_bytes)) catch {
        try reply(req, access,
            \\{"err":{"code":"too_large","msg":"that recording is too long"}}
        , .{ .status = .payload_too_large, .keep_alive = false, .extra_headers = &json_header });
        return error.BodyTooLarge;
    };
    defer ctx.gpa.free(audio);
    ctx.settings.transcribe_mutex.lockUncancelable(ctx.io);
    defer ctx.settings.transcribe_mutex.unlock(ctx.io);
    var loaded = config.load(ctx.gpa, ctx.io, ctx.environ) catch {
        try reply(req, access,
            \\{"err":{"code":"config","msg":"cannot read Marlin's config"}}
        , .{ .status = .internal_server_error, .extra_headers = &json_header });
        return;
    };
    defer loaded.deinit();
    const rt = voice_transcribe.runtime(ctx.gpa, ctx.io, ctx.environ, loaded.value) catch {
        // Name the machine: from another one, `/voice setup` in a terminal
        // attached with --remote sets this one up too.
        var host_buf: [256]u8 = @splat(0);
        const host = if (gethostname(&host_buf, host_buf.len) == 0) std.mem.sliceTo(&host_buf, 0) else "this Mac";
        const msg = try std.fmt.allocPrint(ctx.gpa, "voice isn't set up on {s}: run /voice setup in Marlin there, or in a terminal attached to it with --remote", .{host});
        defer ctx.gpa.free(msg);
        const body = try std.json.Stringify.valueAlloc(ctx.gpa, .{ .err = .{ .code = "voice_setup", .msg = msg } }, .{});
        defer ctx.gpa.free(body);
        try reply(req, access, body, .{ .status = .conflict, .extra_headers = &json_header });
        return;
    };
    defer ctx.gpa.free(rt.ffmpeg);
    const text = voice_transcribe.transcribe(ctx.gpa, ctx.io, ctx.environ, rt, audio) catch |err| {
        std.log.warn("dictation failed: {t}", .{err});
        try reply(req, access,
            \\{"err":{"code":"transcribe","msg":"transcription failed; see /web on the Mac"}}
        , .{ .status = .internal_server_error, .extra_headers = &json_header });
        return;
    };
    defer ctx.gpa.free(text);
    const body = try std.json.Stringify.valueAlloc(ctx.gpa, .{ .text = text }, .{});
    defer ctx.gpa.free(body);
    try reply(req, access, body, .{ .extra_headers = &json_header });
}

fn servePush(ctx: *ConnCtx, req: *std.http.Server.Request, path: []const u8, device_id: ?u32, access: *Access) !void {
    if (!ctx.settings.push_enabled) {
        try reply(req, access, "phone push is disabled", .{ .status = .not_found });
        return;
    }
    const action: []const u8 = if (std.mem.eql(u8, path, "/push/info") and req.head.method == .GET) "info" else if (std.mem.eql(u8, path, "/push/subscribe") and req.head.method == .POST) "subscribe" else if (std.mem.eql(u8, path, "/push/unsubscribe") and req.head.method == .POST) "unsubscribe" else {
        try reply(req, access, "not found", .{ .status = .not_found });
        return;
    };
    var input: []const u8 = "";
    defer if (input.len != 0) ctx.gpa.free(input);
    if (req.head.method == .POST) {
        var buf: [8192]u8 = undefined;
        const reader = try req.readerExpectContinue(&buf);
        input = reader.allocRemaining(ctx.gpa, .limited(buf.len)) catch {
            try reply(req, access, "subscription too large", .{ .status = .payload_too_large, .keep_alive = false });
            return error.BodyTooLarge;
        };
    }
    var tagged_input: ?[]u8 = null;
    defer if (tagged_input) |b| ctx.gpa.free(b);
    const helper_input = if (std.mem.eql(u8, action, "subscribe") and device_id != null) blk: {
        var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena_state.deinit();
        const parsed = std.json.parseFromSliceLeaky(struct {
            endpoint: []const u8,
            keys: struct { auth: []const u8 = "", p256dh: []const u8 = "" },
        }, arena_state.allocator(), input, .{ .ignore_unknown_fields = true }) catch break :blk input;
        tagged_input = std.json.Stringify.valueAlloc(ctx.gpa, .{
            .endpoint = parsed.endpoint,
            .keys = parsed.keys,
            .device_id = device_id.?,
        }, .{}) catch break :blk input;
        break :blk tagged_input.?;
    } else input;
    const result = mobile_push.run(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe, action, helper_input) catch {
        try reply(req, access, "phone push unavailable; check the subscription", .{ .status = .service_unavailable });
        return;
    };
    defer ctx.gpa.free(result);
    try reply(req, access, result, .{ .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "cache-control", .value = "no-store" } } });
}

/// Forward one client message and return the daemon's first reply line.
fn serveSend(ctx: *ConnCtx, req: *std.http.Server.Request, access: *Access) !void {
    const json_header = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json" },
    };
    if (!isJsonContentType(headerValue(req, "content-type"))) {
        try reply(req, access,
            \\{"err":{"code":"bad_content_type","msg":"POST /send requires Content-Type: application/json"}}
        , .{ .status = .unsupported_media_type, .keep_alive = false, .extra_headers = &json_header });
        return error.BodyTooLarge;
    }

    var body_buf: [64 * 1024]u8 = undefined;
    const body_reader = try req.readerExpectContinue(&body_buf);
    const line = body_reader.allocRemaining(ctx.gpa, .limited(max_send_bytes)) catch {
        try reply(req, access, "body too large\n", .{ .status = .payload_too_large, .keep_alive = false });
        return error.BodyTooLarge;
    };
    defer ctx.gpa.free(line);
    const trimmed = std.mem.trim(u8, line, " \t\r\n");

    // Reject anything that is not a well-formed ClientMsg before it can
    // reach the daemon.
    {
        var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena_state.deinit();
        const msg = proto.decode(proto.ClientMsg, arena_state.allocator(), trimmed) catch {
            try reply(req, access,
                \\{"err":{"code":"bad_msg","msg":"not a valid client message"}}
            , .{ .status = .bad_request, .extra_headers = &json_header });
            return;
        };
        if (!allowedOverWeb(msg)) {
            try reply(req, access,
                \\{"err":{"code":"forbidden","msg":"this message is not available over the web bridge"}}
            , .{ .status = .forbidden, .extra_headers = &json_header });
            return;
        }
    }

    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch {
        try reply(req, access,
            \\{"err":{"code":"daemon","msg":"cannot reach daemon"}}
        , .{ .status = .bad_gateway, .extra_headers = &json_header });
        return;
    };
    defer conn.deinit();

    try conn.writer.writeAll(trimmed);
    try conn.writer.writeAll("\n");
    try conn.writer.flush();
    const daemon_reply = conn.readLine() catch {
        try reply(req, access,
            \\{"err":{"code":"daemon","msg":"daemon closed the connection"}}
        , .{ .status = .bad_gateway, .extra_headers = &json_header });
        return;
    };
    defer ctx.gpa.free(daemon_reply);
    try reply(req, access, daemon_reply, .{ .extra_headers = &json_header });
}

/// Exactly `len` lowercase hex digits.
fn lowerHex(text: []const u8, len: usize) bool {
    if (text.len != len) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A blob's hash as the store writes it: lowercase SHA-256 hex.
pub fn validBlobHash(hash: []const u8) bool {
    return lowerHex(hash, 64);
}

/// A handover token as the daemon issues it (handover.newToken).
pub fn validHandoverToken(token: []const u8) bool {
    return lowerHex(token, 32);
}

/// One stored image by hash, as raw bytes the browser decodes itself. Only
/// images: other blobs (full tool output) stay behind /send. Content-
/// addressed, so the browser may keep it forever.
fn serveBlob(ctx: *ConnCtx, req: *std.http.Server.Request, target: []const u8, access: *Access) !void {
    const hash = queryValue(target, "hash") orelse "";
    if (!validBlobHash(hash)) {
        try reply(req, access, "missing or bad hash\n", .{ .status = .bad_request });
        return;
    }
    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch {
        try reply(req, access, "cannot reach daemon\n", .{ .status = .bad_gateway });
        return;
    };
    defer conn.deinit();
    const request: proto.ClientMsg = .{ .blob_get = .{ .hash = hash } };
    const line = try proto.encode(ctx.gpa, request);
    defer ctx.gpa.free(line);
    try conn.writer.writeAll(line);
    try conn.writer.flush();
    const daemon_reply = conn.readLine() catch {
        try reply(req, access, "daemon closed the connection\n", .{ .status = .bad_gateway });
        return;
    };
    defer ctx.gpa.free(daemon_reply);
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const msg = proto.decode(proto.DaemonMsg, arena_state.allocator(), daemon_reply) catch {
        try reply(req, access, "unreadable daemon reply\n", .{ .status = .bad_gateway });
        return;
    };
    const bytes = switch (msg) {
        .blob_result => |blob| blob.bytes,
        else => {
            try reply(req, access, "not found\n", .{ .status = .not_found });
            return;
        },
    };
    const mime = media.detectMime(bytes) orelse {
        try reply(req, access, "not an image\n", .{ .status = .not_found });
        return;
    };
    try reply(req, access, bytes, .{ .extra_headers = &.{
        .{ .name = "content-type", .value = mime },
        .{ .name = "cache-control", .value = "private, max-age=31536000, immutable" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    } });
}

/// Dedicated daemon connection per SSE stream; ends when either side closes.
/// `device` is the paired device's token (null for loopback); the stream
/// ends as soon as that device is unpaired.
fn serveEvents(ctx: *ConnCtx, req: *std.http.Server.Request, target: []const u8, device: ?[]const u8, access: *Access) !void {
    const sid = sidFromQuery(target) orelse {
        try reply(req, access, "missing or bad sid\n", .{ .status = .bad_request });
        return;
    };

    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch {
        try reply(req, access, "cannot reach daemon\n", .{ .status = .bad_gateway });
        return;
    };
    defer conn.deinit();

    var sub_buf: [96]u8 = undefined;
    const sub_line = std.fmt.bufPrint(
        &sub_buf,
        "{{\"sub\":{{\"sid\":{d},\"tail_limit\":512}}}}\n",
        .{sid},
    ) catch unreachable;
    try conn.writer.writeAll("{\"session_watch\":{\"incremental\":true}}\n");
    try conn.writer.writeAll(sub_line);
    if (conn.handover) {
        // The page follows a restart: daemon_handover reaches it like any
        // line, and it comes back with the token (`&handover=`).
        try conn.writer.writeAll("{\"handover_watch\":{}}\n");
        if (queryValue(target, "handover")) |token| if (validHandoverToken(token)) {
            const line = try proto.encode(ctx.gpa, proto.ClientMsg{ .handover_arrived = .{ .token = token } });
            defer ctx.gpa.free(line);
            try conn.writer.writeAll(line);
        };
    }
    try conn.writer.flush();

    var stream_buf: [1024]u8 = undefined;
    var response = try req.respondStreaming(&stream_buf, .{ .respond_options = .{
        .transfer_encoding = .none,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } });

    access.* = .{ .status = .ok, .bytes = 0 };
    while (true) {
        const line = conn.readLine() catch break;
        defer ctx.gpa.free(line);
        const body = std.mem.trimEnd(u8, line, "\r\n");
        if (std.mem.startsWith(u8, body, "{\"web_devices_changed\":")) {
            const token = device orelse continue;
            const root = ctx.settings.pairing_root orelse break;
            if (pairing.verify(ctx.gpa, ctx.io, root, token) catch false) continue;
            break;
        }
        response.writer.writeAll("data: ") catch break;
        response.writer.writeAll(body) catch break;
        response.writer.writeAll("\n\n") catch break;
        // Two-stage flush, both required: BodyWriter buffers its own bytes
        // (writer.flush drains them into the protocol output), and
        // BodyWriter.flush pushes the protocol output to the socket —
        // it does NOT drain the body buffer itself (see endUnflushed).
        response.writer.flush() catch break;
        response.flush() catch break;
        access.bytes += body.len + 8; // "data: " + "\n\n"
    }
}

/// One bounded older-history page as SSE. Unlike /events this stream ends at
/// replay_done; the browser opens it only when the user asks for more.
/// A live shell for a paired phone (see web_shell.zig). Never for an
/// unpaired browser, loopback included: a shell is the whole account.
fn serveShell(
    ctx: *ConnCtx,
    req: *std.http.Server.Request,
    target: []const u8,
    host: ?[]const u8,
    local: bool,
    https: bool,
    device: ?[]const u8,
    access: *Access,
) !void {
    if (device == null) {
        try reply(req, access,
            \\{"err":{"code":"unpaired","msg":"shells are for paired devices"}}
        , .{ .status = .forbidden, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        return;
    }
    // A WebSocket handshake is a GET any page can start: refuse other sites
    // and other ports on the same host.
    if (!originMatchesRequest(ctx.settings.hosts, host, headerValue(req, "origin"), local, https) or !secFetchSiteAllowed(headerValue(req, "sec-fetch-site"))) {
        try reply(req, access, "forbidden: cross-origin request\n", .{ .status = .forbidden });
        return;
    }
    const key = switch (req.upgradeRequested()) {
        .websocket => |k| k orelse "",
        else => "",
    };
    if (key.len == 0) {
        try reply(req, access, "a WebSocket upgrade is required\n", .{ .status = .bad_request });
        return;
    }
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const params = web_shell.parseQuery(arena_state.allocator(), target) catch {
        try reply(req, access, "need shell_id or sid, and cols and rows\n", .{ .status = .bad_request });
        return;
    };
    var ws = try req.respondWebSocket(.{ .key = key });
    try ws.output.flush();
    setSocketTimeout(ctx.stream.socket.handle, 0);
    access.* = .{ .status = .switching_protocols, .bytes = 0 };
    const device_guard: ?web_shell.DeviceGuard = if (ctx.settings.pairing_root) |root|
        .{ .root = root, .token = device.? }
    else
        null;
    try web_shell.serve(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe, ctx.stream, &ws, params, device_guard);
}

fn serveHistory(ctx: *ConnCtx, req: *std.http.Server.Request, target: []const u8, access: *Access) !void {
    const sid = queryU64(target, "sid") orelse {
        try reply(req, access, "missing or bad sid\n", .{ .status = .bad_request });
        return;
    };
    const before = queryU64(target, "before") orelse {
        try reply(req, access, "missing or bad before seq\n", .{ .status = .bad_request });
        return;
    };
    const conn = attach.connect(ctx.gpa, ctx.io, ctx.environ, ctx.self_exe) catch {
        try reply(req, access, "cannot reach daemon\n", .{ .status = .bad_gateway });
        return;
    };
    defer conn.deinit();

    var sub_buf: [144]u8 = undefined;
    const sub_line = std.fmt.bufPrint(
        &sub_buf,
        "{{\"sub\":{{\"sid\":{d},\"tail_limit\":512,\"before_seq\":{d}}}}}\n",
        .{ sid, before },
    ) catch unreachable;
    try conn.writer.writeAll(sub_line);
    try conn.writer.flush();

    var stream_buf: [1024]u8 = undefined;
    var response = try req.respondStreaming(&stream_buf, .{ .respond_options = .{
        .transfer_encoding = .none,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/event-stream" },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    } });
    access.* = .{ .status = .ok, .bytes = 0 };
    while (true) {
        const line = conn.readLine() catch break;
        defer ctx.gpa.free(line);
        const body = std.mem.trimEnd(u8, line, "\r\n");
        response.writer.writeAll("data: ") catch break;
        response.writer.writeAll(body) catch break;
        response.writer.writeAll("\n\n") catch break;
        response.writer.flush() catch break;
        response.flush() catch break;
        access.bytes += body.len + 8; // "data: " + "\n\n"
        if (std.mem.startsWith(u8, body, "{\"replay_done\":")) break;
    }
}

/// Extract `sid=<u64>` from a request target's query string.
pub fn sidFromQuery(target: []const u8) ?u64 {
    return queryU64(target, "sid");
}

/// First value of one request header (case-insensitive name).
fn headerValue(req: *const std.http.Server.Request, name: []const u8) ?[]const u8 {
    var it = req.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// The name part of a Host header: port and trailing dot stripped.
fn hostName(raw: []const u8) []const u8 {
    if (raw.len > 0 and raw[0] == '[') {
        if (std.mem.indexOfScalar(u8, raw, ']')) |close| return raw[0 .. close + 1];
    }
    return std.mem.trimEnd(u8, raw[0 .. std.mem.lastIndexOfScalar(u8, raw, ':') orelse raw.len], ".");
}

fn isLoopbackName(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]");
}

/// A Host header is ours when it names loopback or one of `[web] hosts`
/// (any port, case- and trailing-dot tolerant). Absent/foreign Hosts — the
/// shape of a DNS-rebinding request — are rejected. A `hosts` entry may
/// carry the proxy's port ("name:8443") so the advertised URL is right; only
/// the name is matched.
pub fn hostAllowed(hosts: []const []const u8, host_header: ?[]const u8) bool {
    const host = hostName(host_header orelse return false);
    if (isLoopbackName(host)) return true;
    for (hosts) |allowed| {
        if (std.ascii.eqlIgnoreCase(host, hostName(allowed))) return true;
    }
    return false;
}

/// Split a Host/authority string into normalized host (trailing dot stripped)
/// and explicit port (if any). IPv6 literals keep their brackets.
fn splitAuthority(raw: []const u8) struct { host: []const u8, port: ?[]const u8 } {
    if (raw.len > 0 and raw[0] == '[') {
        if (std.mem.indexOfScalar(u8, raw, ']')) |close| {
            const host = raw[0 .. close + 1];
            const rest = raw[close + 1 ..];
            const port = if (rest.len > 1 and rest[0] == ':') rest[1..] else null;
            return .{ .host = host, .port = port };
        }
    }
    if (std.mem.lastIndexOfScalar(u8, raw, ':')) |colon| {
        return .{ .host = std.mem.trimEnd(u8, raw[0..colon], "."), .port = raw[colon + 1 ..] };
    }
    return .{ .host = std.mem.trimEnd(u8, raw, "."), .port = null };
}

fn effectivePort(port: ?[]const u8, is_https: bool) []const u8 {
    return port orelse if (is_https) "443" else "80";
}

/// True when `Origin` matches the request's exact scheme, host, and port.
/// Prevents localhost cross-port CSRF (e.g. `http://localhost:3000` posting to
/// `http://127.0.0.1:8377`) and same-host cross-port CSWSH (`:8443` → `:443`).
pub fn originMatchesRequest(
    hosts: []const []const u8,
    host_header: ?[]const u8,
    origin_header: ?[]const u8,
    local: bool,
    https: bool,
) bool {
    const origin = origin_header orelse return true;
    const origin_https = if (std.mem.startsWith(u8, origin, "https://"))
        true
    else if (std.mem.startsWith(u8, origin, "http://"))
        false
    else
        return false;
    const origin_rest = origin[if (origin_https) "https://".len else "http://".len..];
    // Reject paths/userinfo/whitespace inside Origin authority.
    if (std.mem.indexOfAny(u8, origin_rest, "/?#@ \t\r\n") != null) return false;
    if (!hostAllowed(hosts, origin_rest)) return false;

    // Direct loopback serves plain HTTP only; proxied HTTPS requires https://.
    if (local and origin_https) return false;
    if (https and !origin_https) return false;

    const req_host = host_header orelse return false;
    const o = splitAuthority(origin_rest);
    const h = splitAuthority(req_host);
    if (!std.ascii.eqlIgnoreCase(o.host, h.host)) return false;
    return std.mem.eql(u8, effectivePort(o.port, origin_https), effectivePort(h.port, origin_https));
}

/// Reject browser-flagged cross-site / same-site-different-origin requests.
/// Absent (curl, older browsers) or `same-origin` / `none` pass.
pub fn secFetchSiteAllowed(header: ?[]const u8) bool {
    const val = header orelse return true;
    return std.ascii.eqlIgnoreCase(val, "same-origin") or std.ascii.eqlIgnoreCase(val, "none");
}

pub fn isJsonContentType(header: ?[]const u8) bool {
    const val = header orelse return false;
    const semi = std.mem.indexOfScalar(u8, val, ';') orelse val.len;
    const media_type = std.mem.trim(u8, val[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media_type, "application/json");
}

/// True when either `X-Forwarded-Proto: https` or RFC 7239 `Forwarded: ...proto=https`
/// indicates TLS termination at the trusted proxy.
pub fn forwardedIsHttps(forwarded_proto: ?[]const u8, forwarded: ?[]const u8) bool {
    if (forwarded_proto) |proto_name| {
        const first = std.mem.trim(u8, proto_name[0 .. std.mem.indexOfScalar(u8, proto_name, ',') orelse proto_name.len], " \t");
        if (std.ascii.eqlIgnoreCase(first, "https")) return true;
    }
    if (forwarded) |fwd| {
        const first = fwd[0 .. std.mem.indexOfScalar(u8, fwd, ',') orelse fwd.len];
        var parts = std.mem.splitScalar(u8, first, ';');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, trimmed[0..eq], " \t"), "proto")) continue;
            const val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t\"");
            if (std.ascii.eqlIgnoreCase(val, "https")) return true;
        }
    }
    return false;
}

/// Backwards-compatible name check helper retained for unit tests.
pub fn originAllowed(hosts: []const []const u8, origin_header: ?[]const u8) bool {
    const origin = origin_header orelse return true;
    const rest = if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else
        return false;
    if (std.mem.indexOfAny(u8, rest, "/?#@ \t\r\n") != null) return false;
    return hostAllowed(hosts, rest);
}

/// True when a request carries standard reverse-proxy forwarding headers.
/// Used to prevent a local proxy that rewrote `Host: localhost` from being
/// mistaken for a direct loopback browser.
pub fn hasProxyHeaders(
    forwarded_for: ?[]const u8,
    forwarded_host: ?[]const u8,
    forwarded_proto: ?[]const u8,
    forwarded: ?[]const u8,
) bool {
    return forwarded_for != null or forwarded_host != null or forwarded_proto != null or forwarded != null;
}

/// The local machine: a direct loopback peer asking for a loopback name, with
/// no reverse-proxy forwarding headers. All three halves matter — a LAN peer
/// can claim `Host: localhost`, a local proxy forwards for a remote phone
/// under a public Host, and a misconfigured local proxy can even rewrite
/// `Host: localhost` while attaching X-Forwarded-*.
pub fn isLocal(peer: Io.net.IpAddress, host_header: ?[]const u8, proxy_headers: bool) bool {
    if (proxy_headers) return false;
    return isLoopback(peer) and isLoopbackName(hostName(host_header orelse return false));
}

/// IPv4 bytes of an address, unwrapping IPv4-mapped IPv6 (a dual-stack
/// listener sees v4 peers as ::ffff:a.b.c.d).
fn ip4Bytes(addr: Io.net.IpAddress) ?[4]u8 {
    return switch (addr) {
        .ip4 => |a| a.bytes,
        .ip6 => |a| if (std.mem.eql(u8, a.bytes[0..12], &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) a.bytes[12..16].* else null,
    };
}

const ip4_unspecified = [4]u8{ 0, 0, 0, 0 };
const ip6_unspecified = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
const ip6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

pub fn isUnspecified(addr: Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| std.mem.eql(u8, &a.bytes, &ip4_unspecified),
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &ip6_unspecified),
    };
}

pub fn isLoopback(addr: Io.net.IpAddress) bool {
    if (ip4Bytes(addr)) |bytes| return bytes[0] == 127;
    return switch (addr) {
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &ip6_loopback),
        .ip4 => unreachable,
    };
}

pub fn allLoopback(addrs: []const Io.net.IpAddress) bool {
    for (addrs) |addr| if (!isLoopback(addr)) return false;
    return true;
}

pub const ParseListenResult = union(enum) {
    ok: []Io.net.IpAddress,
    empty,
    invalid: []const u8,
};

/// Parse and deduplicate `[web] listen` IP entries at `port`.
pub fn parseListenAddrs(gpa: std.mem.Allocator, raw: []const []const u8, port: u16) !ParseListenResult {
    if (raw.len == 0) return .empty;
    var out: std.ArrayList(Io.net.IpAddress) = .empty;
    errdefer out.deinit(gpa);
    for (raw) |entry| {
        const addr = Io.net.IpAddress.parse(entry, port) catch {
            out.deinit(gpa);
            return .{ .invalid = entry };
        };
        var duplicate = false;
        for (out.items) |existing| {
            if (sameHost(existing, addr)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try out.append(gpa, addr);
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

fn localBrowserAddr(addrs: []const Io.net.IpAddress) ?Io.net.IpAddress {
    for (addrs) |addr| {
        if (isLoopback(addr)) return addr;
    }
    for (addrs) |addr| {
        if (isUnspecified(addr)) {
            return switch (addr) {
                .ip4 => Io.net.IpAddress.parse("127.0.0.1", addr.getPort()) catch unreachable,
                .ip6 => Io.net.IpAddress.parse("::1", addr.getPort()) catch unreachable,
            };
        }
    }
    return null;
}

fn writeAddrList(w: *Io.Writer, addrs: []const Io.net.IpAddress) !void {
    for (addrs, 0..) |addr, idx| {
        if (idx > 0) try w.writeAll(", ");
        try w.print("{f}", .{addr});
    }
}

/// Format the startup log line ("marlin web ui on ..."). Wildcards (`0.0.0.0`
/// and `::`) are never emitted as clickable browser URLs: when bound to a
/// wildcard or multiple addresses, the clickable URL is loopback (or the first
/// configured public host if loopback isn't bound) and the actual bound
/// sockets follow in parentheses.
pub fn formatStartupLine(buf: []u8, addrs: []const Io.net.IpAddress, hosts: []const []const u8) []const u8 {
    var w: Io.Writer = .fixed(buf);
    if (localBrowserAddr(addrs)) |local| {
        w.print("marlin web ui on http://{f}/", .{local}) catch return w.buffered();
        const exact_single = addrs.len == 1 and sameHost(addrs[0], local);
        if (!exact_single) {
            w.writeAll(" (listening on ") catch return w.buffered();
            writeAddrList(&w, addrs) catch return w.buffered();
            w.writeAll(")") catch return w.buffered();
        }
    } else if (hosts.len > 0) {
        w.print("marlin web ui on https://{s}/ (listening on ", .{hosts[0]}) catch return w.buffered();
        writeAddrList(&w, addrs) catch return w.buffered();
        w.writeAll(")") catch return w.buffered();
    } else {
        w.writeAll("marlin web ui on ") catch return w.buffered();
        writeAddrList(&w, addrs) catch return w.buffered();
    }
    return w.buffered();
}

/// Same host, any port.
pub fn sameHost(a: Io.net.IpAddress, b: Io.net.IpAddress) bool {
    if (ip4Bytes(a)) |x| {
        const y = ip4Bytes(b) orelse return false;
        return std.mem.eql(u8, &x, &y);
    }
    if (ip4Bytes(b) != null) return false;
    return std.mem.eql(u8, &a.ip6.bytes, &b.ip6.bytes);
}

/// Loopback always connects; with `[web] proxy` set, it is the only other
/// peer that may.
pub fn peerAllowed(proxy: ?Io.net.IpAddress, peer: Io.net.IpAddress) bool {
    if (isLoopback(peer)) return true;
    const only = proxy orelse return true;
    return sameHost(only, peer);
}

/// The client to name in the access log: the peer's address, or the first
/// X-Forwarded-For entry when the peer is the configured proxy (only it is
/// trusted to say who it forwards for).
pub fn clientAddress(buf: []u8, proxy: ?Io.net.IpAddress, peer: Io.net.IpAddress, forwarded_for: ?[]const u8) []const u8 {
    if (proxy) |p| if (sameHost(p, peer)) if (forwarded_for) |list| {
        const first = std.mem.trim(u8, list[0 .. std.mem.indexOfScalar(u8, list, ',') orelse list.len], " \t");
        if (first.len > 0 and first.len <= buf.len) {
            @memcpy(buf[0..first.len], first);
            return buf[0..first.len];
        }
    };
    if (ip4Bytes(peer)) |b| return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch buf[0..0];
    var w: Io.Writer = .fixed(buf);
    peer.format(&w) catch return buf[0..0];
    // "[addr]:port" → "addr"
    const text = w.buffered();
    const end = std.mem.indexOfScalar(u8, text, ']') orelse return text;
    return text[1..end];
}

/// One cookie's value from a Cookie header ("a=1; b=2").
pub fn cookieValue(header: ?[]const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, header orelse return null, ';');
    while (it.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..eq], name)) return trimmed[eq + 1 ..];
    }
    return null;
}

pub fn queryValue(target: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

pub fn queryU64(target: []const u8, name: []const u8) ?u64 {
    const value = queryValue(target, name) orelse return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}
