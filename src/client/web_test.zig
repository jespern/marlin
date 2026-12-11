//! Unit tests for web.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in web.zig.

const std = @import("std");
const Io = std.Io;
const config = @import("../core/config.zig");
const proto = @import("../core/proto.zig");
const attach = @import("attach.zig");

const web = @import("web.zig");
const hostAllowed = web.hostAllowed;
const originAllowed = web.originAllowed;
const queryU64 = web.queryU64;
const sidFromQuery = web.sidFromQuery;

test {
    std.testing.refAllDecls(web);
}

test "sid query parsing accepts u64 and rejects garbage" {
    try std.testing.expectEqual(@as(?u64, 42), sidFromQuery("/events?sid=42"));
    try std.testing.expectEqual(
        @as(?u64, 1874397504305914847),
        sidFromQuery("/events?a=b&sid=1874397504305914847"),
    );
    try std.testing.expectEqual(@as(?u64, null), sidFromQuery("/events"));
    try std.testing.expectEqual(@as(?u64, null), sidFromQuery("/events?sid=abc"));
    try std.testing.expectEqual(@as(?u64, null), sidFromQuery("/events?side=1"));
    try std.testing.expectEqual(@as(?u64, 99), queryU64("/history?sid=42&before=99", "before"));
    try std.testing.expectEqual(@as(?u64, null), queryU64("/history?sid=42&before=nope", "before"));
}

const hosts: []const []const u8 = &.{ "marlin.example.com", "victory.local." };

fn ip(text: []const u8, port: u16) Io.net.IpAddress {
    return Io.net.IpAddress.parse(text, port) catch unreachable;
}

test "host gate: loopback and configured hosts pass, rebinding shapes do not" {
    try std.testing.expect(hostAllowed(hosts, "localhost:8377"));
    try std.testing.expect(hostAllowed(hosts, "localhost"));
    try std.testing.expect(hostAllowed(hosts, "127.0.0.1:8377"));
    try std.testing.expect(hostAllowed(hosts, "[::1]:8377"));
    try std.testing.expect(hostAllowed(hosts, "[::1]"));
    try std.testing.expect(!hostAllowed(hosts, "0.0.0.0:8377"));
    try std.testing.expect(!hostAllowed(hosts, "[fe80::1]:8377"));
    try std.testing.expect(hostAllowed(hosts, "marlin.example.com"));
    try std.testing.expect(hostAllowed(hosts, "MARLIN.example.com:443"));
    try std.testing.expect(hostAllowed(hosts, "marlin.example.com."));
    try std.testing.expect(hostAllowed(hosts, "victory.local:8377"));
    try std.testing.expect(!hostAllowed(hosts, "attacker.example"));
    try std.testing.expect(!hostAllowed(hosts, "evil.marlin.example.com"));
    try std.testing.expect(!hostAllowed(hosts, "192.168.1.20:8377"));
    try std.testing.expect(!hostAllowed(hosts, null));
    try std.testing.expect(!hostAllowed(&.{}, "marlin.example.com"));
    try std.testing.expect(hostAllowed(&.{}, "127.0.0.1:9000"));
}

test "a configured host may carry the proxy's port; only the name is matched" {
    const with_port: []const []const u8 = &.{"marlin.example.com:8443"};
    try std.testing.expect(hostAllowed(with_port, "marlin.example.com:8443"));
    try std.testing.expect(hostAllowed(with_port, "marlin.example.com"));
    try std.testing.expect(!hostAllowed(with_port, "evil.example.com:8443"));
    try std.testing.expect(originAllowed(with_port, "https://marlin.example.com:8443"));
    try std.testing.expect(!originAllowed(with_port, "https://evil.example.com:8443"));
}

test "origin gate: absent or same-host origins pass, cross-site does not" {
    try std.testing.expect(originAllowed(hosts, null)); // same-origin / curl
    try std.testing.expect(originAllowed(hosts, "http://localhost:8377"));
    try std.testing.expect(originAllowed(hosts, "http://[::1]:8377"));
    try std.testing.expect(!originAllowed(hosts, "http://0.0.0.0:8377"));
    try std.testing.expect(originAllowed(hosts, "https://marlin.example.com"));
    try std.testing.expect(!originAllowed(hosts, "https://attacker.example"));
    try std.testing.expect(!originAllowed(hosts, "null"));
    try std.testing.expect(!originAllowed(hosts, "file://x"));
    try std.testing.expect(!originAllowed(&.{}, "https://marlin.example.com"));
}

test "only direct loopback asking for a loopback name skips pairing" {
    try std.testing.expect(web.isLocal(ip("127.0.0.1", 50000), "127.0.0.1:8377", false));
    try std.testing.expect(web.isLocal(ip("::1", 50000), "localhost:8377", false));
    // A LAN peer claiming a loopback Host is still remote.
    try std.testing.expect(!web.isLocal(ip("192.168.1.30", 50000), "localhost", false));
    // A proxy on this machine forwarding a phone's request is remote too.
    try std.testing.expect(!web.isLocal(ip("127.0.0.1", 50000), "marlin.example.com", false));
    try std.testing.expect(!web.isLocal(ip("127.0.0.1", 50000), null, false));
    // A misconfigured local reverse proxy that rewrites Host to localhost
    // still carries forwarding headers and must NOT bypass pairing.
    try std.testing.expect(!web.isLocal(ip("127.0.0.1", 50000), "localhost:8377", true));
    try std.testing.expect(web.hasProxyHeaders("1.2.3.4", null, null, null));
    try std.testing.expect(web.hasProxyHeaders(null, "marlin.example.com", null, null));
    try std.testing.expect(web.hasProxyHeaders(null, null, "https", null));
    try std.testing.expect(web.hasProxyHeaders(null, null, null, "for=1.2.3.4"));
    try std.testing.expect(!web.hasProxyHeaders(null, null, null, null));
}

test "with a proxy configured, only it and loopback may connect" {
    const proxy = ip("192.168.1.1", 0);
    try std.testing.expect(web.peerAllowed(proxy, ip("192.168.1.1", 41000)));
    try std.testing.expect(web.peerAllowed(proxy, ip("::ffff:192.168.1.1", 41000)));
    try std.testing.expect(web.peerAllowed(proxy, ip("127.0.0.1", 41000)));
    try std.testing.expect(web.peerAllowed(proxy, ip("::1", 41000)));
    try std.testing.expect(!web.peerAllowed(proxy, ip("192.168.1.30", 41000)));
    try std.testing.expect(!web.peerAllowed(proxy, ip("fe80::1", 41000)));
    try std.testing.expect(web.peerAllowed(null, ip("192.168.1.30", 41000)));
}

test "access log names the forwarded client only when the proxy says so" {
    var buf: [64]u8 = undefined;
    const proxy = ip("192.168.1.1", 0);
    try std.testing.expectEqualStrings("100.101.1.2", web.clientAddress(&buf, proxy, ip("192.168.1.1", 41000), "100.101.1.2, 192.168.1.1"));
    // Anyone else's X-Forwarded-For is ignored.
    try std.testing.expectEqualStrings("192.168.1.30", web.clientAddress(&buf, proxy, ip("192.168.1.30", 41000), "1.2.3.4"));
    try std.testing.expectEqualStrings("127.0.0.1", web.clientAddress(&buf, null, ip("127.0.0.1", 41000), "1.2.3.4"));
    try std.testing.expectEqualStrings("192.168.1.1", web.clientAddress(&buf, proxy, ip("192.168.1.1", 41000), null));
    try std.testing.expectEqualStrings("::1", web.clientAddress(&buf, null, ip("::1", 41000), null));
}

test "device token accepts Authorization Bearer and falls back to device cookie" {
    try std.testing.expectEqualStrings("tok123", web.deviceTokenFromHeaders(null, "Bearer tok123").?);
    try std.testing.expectEqualStrings("tok123", web.deviceTokenFromHeaders("marlin_device=cookie456", "bearer  tok123 ").?);
    try std.testing.expectEqualStrings("cookie456", web.deviceTokenFromHeaders("a=1; marlin_device=cookie456", null).?);
    try std.testing.expectEqualStrings("cookie456", web.deviceTokenFromHeaders("marlin_device=cookie456", "Basic abc").?);
    try std.testing.expect(web.deviceTokenFromHeaders(null, "Bearer   ") == null);
    try std.testing.expect(web.deviceTokenFromHeaders(null, null) == null);
}

test "device cookie is read from any position and set long-lived" {
    try std.testing.expectEqualStrings("abc", web.cookieValue("marlin_device=abc", "marlin_device").?);
    try std.testing.expectEqualStrings("abc", web.cookieValue("x=1; marlin_device=abc; y=2", "marlin_device").?);
    try std.testing.expect(web.cookieValue("xmarlin_device=abc", "marlin_device") == null);
    try std.testing.expect(web.cookieValue(null, "marlin_device") == null);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "marlin_device=t0k; Path=/; Max-Age=34560000; HttpOnly; SameSite=Lax; Secure",
        web.deviceCookie(&buf, "t0k", true),
    );
    try std.testing.expect(std.mem.indexOf(u8, web.deviceCookie(&buf, "t0k", false), "Secure") == null);
}

test "unpaired devices reach only the app shell and the pairing route" {
    for ([_][]const u8{
        "/",
        "/index.html",
        "/manifest.webmanifest",
        "/icon-180.png",
        "/sw.js",
        "/connection",
        "/webui/styles.css",
        "/webui/app.js",
        "/webui/protocol.js",
        "/webui/markdown.js",
        "/webui/shell_format.js",
        "/webui/sgr.js",
        "/webui/storage.js",
        "/webui/transcript.js",
        "/webui/shell_view.js",
    }) |path| {
        try std.testing.expect(web.publicRoute(.GET, path));
    }
    try std.testing.expect(web.publicRoute(.POST, "/pair"));
    for ([_][]const u8{ "/events", "/history", "/push/info", "/blob", "/webui/unknown.js", "/webui/../web.zig" }) |path| {
        try std.testing.expect(!web.publicRoute(.GET, path));
    }
    try std.testing.expect(!web.publicRoute(.POST, "/send"));
    try std.testing.expect(!web.publicRoute(.POST, "/push/subscribe"));
    try std.testing.expect(!web.publicRoute(.GET, "/pair"));
}

test "blob requests name one store hash and nothing else" {
    const hash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
    try std.testing.expectEqualStrings(hash, web.queryValue("/blob?hash=" ++ hash, "hash").?);
    try std.testing.expect(web.validBlobHash(hash));
    try std.testing.expect(!web.validBlobHash(hash[0..63]));
    try std.testing.expect(!web.validBlobHash("9F86D081884C7D659A2FEAA0C55AD015A3BF4F1B2B0B822CD15D6C15B0F00A08"));
    try std.testing.expect(!web.validBlobHash("../../../../etc/passwd" ++ hash[0..42]));
    try std.testing.expect(web.queryValue("/blob", "hash") == null);
}

test "a page presents a handover token only in the daemon's form" {
    try std.testing.expect(web.validHandoverToken("0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!web.validHandoverToken("0123456789abcdef0123456789abcde"));
    try std.testing.expect(!web.validHandoverToken("0123456789ABCDEF0123456789abcdef"));
    try std.testing.expect(!web.validHandoverToken("0123456789abcdef0123456789abcd\"}"));
}

test "access log timestamps are Common Log Format in UTC" {
    var buf: [40]u8 = undefined;
    // 2026-09-08 13:07:05 UTC
    try std.testing.expectEqualStrings("08/Sep/2026:13:07:05 +0000", web.clfTime(&buf, 1788872825));
    // Epoch zero and negative inputs stay well-formed.
    try std.testing.expectEqualStrings("01/Jan/1970:00:00:00 +0000", web.clfTime(&buf, 0));
    try std.testing.expectEqualStrings("01/Jan/1970:00:00:00 +0000", web.clfTime(&buf, -5));
}

test "the web bridge admits only WebUI request-reply messages and refuses admin/shell verbs" {
    const refused = [_]proto.ClientMsg{
        .{ .shell_open = .{ .cols = 80, .rows = 24 } },
        .{ .shell_attach = .{ .shell_id = 1, .cols = 80, .rows = 24 } },
        .{ .shell_detach = .{ .shell_id = 1 } },
        .{ .shell_list = .{} },
        .{ .shell_input = .{ .shell_id = 1, .data_base64 = "" } },
        .{ .shell_resize = .{ .shell_id = 1, .cols = 80, .rows = 24 } },
        .{ .shell_ack = .{ .shell_id = 1, .bytes = 0 } },
        .{ .shell_close = .{ .shell_id = 1 } },
        .{ .web_pair = .{} },
        .{ .web_status = .{} },
        .{ .web_unpair = .{ .id = 1 } },
        .{ .web_control = .{ .enabled = false } },
        .{ .mcp_token_create = .{ .name = "x" } },
        .{ .mcp_add = .{ .name = "x", .cmd = &.{"/bin/sh"} } },
        .{ .project_permissions = .{ .sid = 1, .action = .show } },
        .{ .shutdown = .{} },
        .{ .blob_get = .{ .hash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08" } },
        .{ .attention_watch = .{} },
    };
    for (refused) |msg| try std.testing.expect(!web.allowedOverWeb(msg));
    try std.testing.expect(web.allowedOverWeb(.{ .session_list = .{} }));
    try std.testing.expect(web.allowedOverWeb(.{ .input = .{ .sid = 1, .text = "hi" } }));
    try std.testing.expect(web.allowedOverWeb(.{ .approve = .{ .sid = 1, .approval_id = "1", .decision = .granted } }));
}

test "originMatchesRequest enforces exact scheme, host, and port to block cross-port CSRF" {
    // Localhost cross-port CSRF must fail.
    try std.testing.expect(web.originMatchesRequest(hosts, "127.0.0.1:8377", "http://127.0.0.1:8377", true, false));
    try std.testing.expect(!web.originMatchesRequest(hosts, "127.0.0.1:8377", "http://localhost:3000", true, false));
    try std.testing.expect(!web.originMatchesRequest(hosts, "localhost:8377", "http://localhost:3000", true, false));
    try std.testing.expect(!web.originMatchesRequest(hosts, "localhost:8377", "https://localhost:8377", true, false));
    // Public host cross-port CSWSH / scheme downgrade must fail.
    try std.testing.expect(web.originMatchesRequest(hosts, "marlin.example.com", "https://marlin.example.com", false, true));
    try std.testing.expect(web.originMatchesRequest(hosts, "marlin.example.com:443", "https://marlin.example.com", false, true));
    try std.testing.expect(!web.originMatchesRequest(hosts, "marlin.example.com", "https://marlin.example.com:8443", false, true));
    try std.testing.expect(!web.originMatchesRequest(hosts, "marlin.example.com", "http://marlin.example.com", false, true));
    try std.testing.expect(!web.originMatchesRequest(hosts, "marlin.example.com", "https://marlin.example.com/evil", false, true));

    // Sec-Fetch-Site & JSON content-type & RFC 7239 Forwarded proto.
    try std.testing.expect(web.secFetchSiteAllowed(null));
    try std.testing.expect(web.secFetchSiteAllowed("same-origin"));
    try std.testing.expect(!web.secFetchSiteAllowed("cross-site"));
    try std.testing.expect(!web.secFetchSiteAllowed("same-site"));
    try std.testing.expect(web.isJsonContentType("application/json"));
    try std.testing.expect(web.isJsonContentType("application/json; charset=utf-8"));
    try std.testing.expect(!web.isJsonContentType("text/plain"));
    try std.testing.expect(!web.isJsonContentType(null));
    try std.testing.expect(web.forwardedIsHttps("https", null));
    try std.testing.expect(web.forwardedIsHttps(null, "for=1.2.3.4;proto=https;host=marlin.example.com"));
    try std.testing.expect(!web.forwardedIsHttps("http", "for=1.2.3.4;proto=http"));
}

test "parseListenAddrs parses multiple IPs, deduplicates, and reports errors" {
    const gpa = std.testing.allocator;
    switch (try web.parseListenAddrs(gpa, &.{ "127.0.0.1", "172.16.1.42", "127.0.0.1" }, 8377)) {
        .ok => |addrs| {
            defer gpa.free(addrs);
            try std.testing.expectEqual(@as(usize, 2), addrs.len);
            try std.testing.expect(web.isLoopback(addrs[0]));
            try std.testing.expect(!web.isLoopback(addrs[1]));
            try std.testing.expect(!web.allLoopback(addrs));
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(web.ParseListenResult.empty, try web.parseListenAddrs(gpa, &.{}, 8377));
    switch (try web.parseListenAddrs(gpa, &.{ "127.0.0.1", "not-an-ip" }, 8377)) {
        .invalid => |bad| try std.testing.expectEqualStrings("not-an-ip", bad),
        else => return error.TestUnexpectedResult,
    }
}

test "formatStartupLine never advertises 0.0.0.0 or :: as a clickable URL" {
    var buf: [256]u8 = undefined;

    try std.testing.expect(web.isUnspecified(ip("0.0.0.0", 8377)));
    try std.testing.expect(web.isUnspecified(ip("::", 8377)));
    try std.testing.expect(!web.isUnspecified(ip("127.0.0.1", 8377)));
    try std.testing.expect(!web.isUnspecified(ip("::1", 8377)));

    try std.testing.expectEqualStrings(
        "marlin web ui on http://127.0.0.1:8377/",
        web.formatStartupLine(&buf, &.{ip("127.0.0.1", 8377)}, &.{}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on http://[::1]:8377/",
        web.formatStartupLine(&buf, &.{ip("::1", 8377)}, &.{}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on http://127.0.0.1:8377/ (listening on 0.0.0.0:8377)",
        web.formatStartupLine(&buf, &.{ip("0.0.0.0", 8377)}, &.{}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on http://[::1]:8377/ (listening on [::]:8377)",
        web.formatStartupLine(&buf, &.{ip("::", 8377)}, &.{}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on http://127.0.0.1:8377/ (listening on 127.0.0.1:8377, 172.16.1.42:8377)",
        web.formatStartupLine(&buf, &.{ ip("127.0.0.1", 8377), ip("172.16.1.42", 8377) }, &.{}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on https://marlin.example.com/ (listening on 172.16.1.42:8377)",
        web.formatStartupLine(&buf, &.{ip("172.16.1.42", 8377)}, &.{"marlin.example.com"}),
    );
    try std.testing.expectEqualStrings(
        "marlin web ui on 172.16.1.42:8377",
        web.formatStartupLine(&buf, &.{ip("172.16.1.42", 8377)}, &.{}),
    );
}
