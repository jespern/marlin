//! `marlin _pipe`: stdio ↔ daemon.sock bridge, the far end of Mode B remote
//! attach (docs/ARCHITECTURE.md). A local client's `ssh <host> marlin _pipe`
//! gets a clean NDJSON channel to this box's per-user daemon; the CLIENT
//! performs the hello handshake through the bridge, so the daemon sees an
//! ordinary peer and version skew is rejected end-to-end.
//!
//! Readiness first, then dumbness: a full probe connect (autostart plus its
//! retry patience) runs and is released, and the bridge itself is a plain
//! line copier on a fresh raw connection. Lines are forwarded whole with a
//! flush each, so latency is one NDJSON record, never a partial buffer.

const std = @import("std");
const Io = std.Io;
const proto = @import("../core/proto.zig");
const attach = @import("attach.zig");

pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    self_exe: []const u8,
) !u8 {
    const probe = attach.connect(gpa, io, environ, self_exe) catch |err| {
        std.log.err("_pipe: cannot reach daemon: {t}", .{err});
        return 1;
    };
    probe.deinit();
    const conn = (attach.tryConnect(gpa, io, environ) catch null) orelse {
        std.log.err("_pipe: daemon vanished after readiness probe", .{});
        return 1;
    };
    defer conn.deinit();

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &out_buf);
    var in_buf: [64 * 1024]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(io, &in_buf);

    // daemon → stdout runs in a helper; stdin → daemon in this thread.
    // stdin EOF (client left, ssh tore down) ends the bridge: shutting the
    // daemon socket down releases the helper's blocked read. If instead the
    // DAEMON closes first (it exited, or handed over and is moving its
    // clients), the helper ends the process: while it lives, ssh keeps the
    // channel open and the remote client would wait for an end that never
    // comes.
    var downstream = Downstream{ .gpa = gpa, .conn = conn, .writer = &stdout_writer.interface };
    const thread = std.Thread.spawn(.{}, Downstream.run, .{&downstream}) catch {
        std.log.err("_pipe: cannot start bridge thread", .{});
        return 1;
    };
    const auth_token = attach.readAuthToken(gpa, io, environ);
    defer if (auth_token) |t| gpa.free(t);
    pumpUpstream(gpa, &stdin_reader.interface, conn.writer, auth_token);
    conn.shutdown();
    thread.join();
    return 0;
}

const Downstream = struct {
    gpa: std.mem.Allocator,
    conn: *attach.Conn,
    writer: *std.Io.Writer,

    fn run(self: *Downstream) void {
        pump(self.gpa, self.conn.reader, self.writer);
        std.process.exit(0);
    }
};

/// Forward client → daemon NDJSON, injecting this host's `0600` daemon auth
/// token into the remote client's `hello` handshake (SSH already authenticated
/// the user onto this host).
fn pumpUpstream(gpa: std.mem.Allocator, from: *std.Io.Reader, to: *std.Io.Writer, auth_token: ?[]const u8) void {
    var first = true;
    while (true) {
        const line = proto.readLineAlloc(gpa, from) catch break;
        defer gpa.free(line);
        if (first and auth_token != null) {
            first = false;
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            if (proto.decode(proto.ClientMsg, arena_state.allocator(), line)) |decoded| {
                if (decoded == .hello and decoded.hello.auth_token == null and decoded.hello.bridge_token == null) {
                    var authed = decoded;
                    authed.hello.auth_token = auth_token;
                    if (proto.encode(gpa, authed)) |encoded| {
                        defer gpa.free(encoded);
                        to.writeAll(encoded) catch break;
                        to.flush() catch break;
                        continue;
                    } else |_| {}
                }
            } else |_| {}
        }
        first = false;
        to.writeAll(line) catch break;
        to.writeByte('\n') catch break;
        to.flush() catch break;
    }
}

/// Copy NDJSON records until either side fails. readLineAlloc strips the
/// delimiter, so each record is re-terminated on the way out.
fn pump(gpa: std.mem.Allocator, from: *std.Io.Reader, to: *std.Io.Writer) void {
    while (true) {
        const line = proto.readLineAlloc(gpa, from) catch break;
        defer gpa.free(line);
        to.writeAll(line) catch break;
        to.writeByte('\n') catch break;
        to.flush() catch break;
    }
}
