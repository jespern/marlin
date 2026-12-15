//! Scripted OpenAI-compatible fake provider (docs/ARCHITECTURE.md §11).
//!
//! A tiny localhost HTTP/1.1 server that replays a scenario file: an ordered
//! list of steps, each matching the expected request and scripting the
//! response (SSE stream or HTTP error). The binary under test is the REAL
//! marlin binary pointed here through a private endpoint override. No mocks
//! live inside marlin itself — we fake the network peer, nothing else.
//!
//! Contract with the runner (src/testing/e2e_runner.zig):
//!   - args: [--port N] [--repeat-last | --cycles N] [--default-scenario <path>] [<scenario.json>]
//!   - requests an exclusive port from the OS and prints "PORT <n>\n" on stdout
//!     when listening, then serves the script once or --cycles times.
//!     An explicit port supports the manual local/testing developer model;
//!     --repeat-last keeps replaying the final step until interrupted.
//!   - each request is validated against the step's `expect_contains`
//!     substrings; mismatch → prints "FAIL ..." and exits 3.
//!   - exits 0 after the last step; exits 2 on internal errors.
//!
//! Scenario JSON:
//!   {
//!     "steps": [
//!       {
//!         "expect_contains": ["\"model\":\"testing\"", "hello"],
//!         "status": 200,                  // default 200
//!         "sse": ["{...chunk json...}", "[DONE]"],   // for status 200
//!         "body": "{\"error\":...}",      // for error statuses
//!         "delay_ms_between_events": 0
//!       }
//!     ]
//!   }

const std = @import("std");
const Io = std.Io;

pub const Step = struct {
    expect_contains: []const []const u8 = &.{},
    expect_not_contains: []const []const u8 = &.{},
    status: u16 = 200,
    sse: []const []const u8 = &.{},
    body: []const u8 = "",
    delay_ms_between_events: u32 = 0,
    /// Hold the stream after this many events until the runner writes one
    /// byte. This lets a client finish steering before the next delta.
    pause_after_events: ?usize = null,
    /// Signal request receipt with <gate>.ready, then wait for <gate>.release.
    /// Paths are relative to the scenario's isolated working directory.
    gate: ?[]const u8 = null,
    /// Cancelled requests close the connection instead of receiving a response.
    expect_disconnect: bool = false,
};

pub const Scenario = struct {
    steps: []const Step,
};

const Args = struct {
    scenario_path: []const u8,
    port: ?u16 = null,
    repeat_last: bool = false,
    cycles: ?u32 = null,
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const cli = parseArgs(args) orelse {
        std.log.err("usage: marlin-fakeprov [--port N] [--repeat-last | --cycles N] <scenario.json>", .{});
        return 2;
    };

    // Load scenario.
    const scenario_bytes = Io.Dir.cwd().readFileAlloc(io, cli.scenario_path, arena, .limited(4 * 1024 * 1024)) catch |e| {
        std.log.err("cannot read scenario '{s}': {t}", .{ cli.scenario_path, e });
        return 2;
    };
    const scenario = std.json.parseFromSliceLeaky(Scenario, arena, scenario_bytes, .{
        .ignore_unknown_fields = true,
    }) catch |e| {
        std.log.err("bad scenario json: {t}", .{e});
        return 2;
    };

    if (scenario.steps.len == 0 and cli.repeat_last) {
        std.log.err("--repeat-last requires at least one scenario step", .{});
        return 2;
    }

    // SO_REUSEPORT can route a test's requests to a different fixture.
    // Ask the kernel for an exclusive ephemeral port in automated runs.
    const addr = Io.net.IpAddress.parse("127.0.0.1", cli.port orelse 0) catch unreachable;
    var server = addr.listen(io, .{ .reuse_address = cli.port != null }) catch |e| {
        std.log.err("cannot listen on 127.0.0.1:{d}: {t}", .{ cli.port orelse 0, e });
        return 2;
    };
    defer server.deinit(io);
    try stdoutPrint(io, "PORT {d}\n", .{server.socket.address.getPort()});

    // Serve each scripted step sequentially; manual mode can keep replaying
    // the final response after the script is exhausted.
    const total = try std.math.mul(usize, scenario.steps.len, cli.cycles orelse 1);
    var step_idx: usize = 0;
    while (step_idx < total or cli.repeat_last) : (step_idx += 1) {
        const script_idx = if (step_idx < total) step_idx % scenario.steps.len else scenario.steps.len - 1;
        const step = scenario.steps[script_idx];
        var stream = server.accept(io) catch |e| {
            std.log.err("accept failed: {t}", .{e});
            return 2;
        };
        defer stream.close(io);

        const req = readRequest(gpa, io, &stream) catch |e| {
            std.log.err("step {d}: bad request: {t}", .{ step_idx, e });
            return 2;
        };
        defer gpa.free(req.body);

        // Validate expectations against the request body.
        for (step.expect_contains) |needle| {
            if (std.mem.indexOf(u8, req.body, needle) == null) {
                try stdoutPrint(io, "FAIL step {d}: request body missing {f}\nBODY: {s}\n", .{
                    script_idx, std.json.fmt(needle, .{}), req.body[0..@min(req.body.len, 4000)],
                });
                return 3;
            }
        }
        for (step.expect_not_contains) |needle| {
            if (std.mem.indexOf(u8, req.body, needle) != null) {
                try stdoutPrint(io, "FAIL step {d}: request body unexpectedly contains {f}\nBODY: {s}\n", .{
                    script_idx, std.json.fmt(needle, .{}), req.body[0..@min(req.body.len, 4000)],
                });
                return 3;
            }
        }

        if (step.gate) |gate| {
            const ready = try std.fmt.allocPrint(arena, "{s}.ready", .{gate});
            const release = try std.fmt.allocPrint(arena, "{s}.release", .{gate});
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = ready, .data = "" });
            const deadline = Io.Timestamp.now(io, .awake).nanoseconds + 30 * std.time.ns_per_s;
            while (true) {
                if (Io.Dir.cwd().access(io, release, .{})) |_| break else |err| {
                    if (err != error.FileNotFound) return err;
                }
                if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline) return error.ScenarioGateTimedOut;
                sleepMs(io, 10);
            }
        }

        if (step.expect_disconnect) {
            var byte: [1]u8 = undefined;
            var buffers = [_][]u8{&byte};
            const n = stream.read(io, &buffers) catch |err| switch (err) {
                error.ConnectionResetByPeer => continue,
                else => return err,
            };
            if (n != 0) return error.ExpectedDisconnect;
            continue;
        }

        // Respond.
        var wbuf: [8192]u8 = undefined;
        var writer = Io.net.Stream.Writer.init(stream, io, &wbuf);
        const w = &writer.interface;

        if (step.status == 200 and step.body.len > 0) {
            // Plain JSON response (e.g. the /models catalog).
            try w.print(
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                .{ step.body.len, step.body },
            );
            try w.flush();
        } else if (step.status == 200) {
            try w.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n");
            try w.flush();
            for (step.sse, 1..) |event_data, sent| {
                try w.print("data: {s}\n\n", .{event_data});
                try w.flush();
                if (step.pause_after_events == sent) {
                    var byte: [1]u8 = undefined;
                    if (try Io.File.stdin().readStreaming(io, &.{&byte}) != 1) return error.MissingStreamRelease;
                }
                if (step.delay_ms_between_events > 0) {
                    sleepMs(io, step.delay_ms_between_events);
                }
            }
        } else {
            try w.print(
                "HTTP/1.1 {d} Error\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                .{ step.status, step.body.len, step.body },
            );
            try w.flush();
        }
    }
    return 0;
}

fn parseArgs(args: []const [:0]const u8) ?Args {
    var parsed = Args{ .scenario_path = "" };
    // `zig build fake-model` passes its bundled fixture here; a scenario
    // given after `--` takes precedence.
    var default_path: []const u8 = "";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len or parsed.port != null) return null;
            parsed.port = std.fmt.parseInt(u16, args[i], 10) catch return null;
            if (parsed.port.? == 0) return null;
        } else if (std.mem.eql(u8, arg, "--cycles")) {
            i += 1;
            if (i >= args.len or parsed.cycles != null or parsed.repeat_last) return null;
            parsed.cycles = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (parsed.cycles == 0) return null;
        } else if (std.mem.eql(u8, arg, "--repeat-last")) {
            if (parsed.repeat_last or parsed.cycles != null) return null;
            parsed.repeat_last = true;
        } else if (std.mem.eql(u8, arg, "--default-scenario")) {
            i += 1;
            if (i >= args.len or default_path.len > 0) return null;
            default_path = args[i];
        } else if (parsed.scenario_path.len == 0) {
            parsed.scenario_path = arg;
        } else {
            return null;
        }
    }
    if (parsed.scenario_path.len == 0) parsed.scenario_path = default_path;
    return if (parsed.scenario_path.len > 0) parsed else null;
}

const Request = struct { body: []u8 };

/// Minimal HTTP/1.1 request reader: headers until CRLFCRLF, then
/// Content-Length bytes of body.
fn readRequest(gpa: std.mem.Allocator, io: Io, stream: *Io.net.Stream) !Request {
    var rbuf: [64 * 1024]u8 = undefined;
    var reader = Io.net.Stream.Reader.init(stream.*, io, &rbuf);
    const r = &reader.interface;

    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    // Read until blank line.
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch return error.BadRequest;
        try head.appendSlice(gpa, line);
        if (head.items.len > 256 * 1024) return error.HeadersTooLarge;
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) break;
    }

    // Content-Length (case-insensitive scan).
    var content_length: usize = 0;
    var it = std.mem.splitScalar(u8, head.items, '\n');
    while (it.next()) |line| {
        const l = std.mem.trimEnd(u8, line, "\r");
        if (l.len > 15 and std.ascii.eqlIgnoreCase(l[0..15], "content-length:")) {
            const v = std.mem.trim(u8, l[15..], " \t");
            content_length = std.fmt.parseInt(usize, v, 10) catch 0;
        }
    }
    if (content_length > 32 * 1024 * 1024) return error.BodyTooLarge;

    const body = try gpa.alloc(u8, content_length);
    errdefer gpa.free(body);
    var got: usize = 0;
    while (got < content_length) {
        const chunk = r.take(@min(content_length - got, 4096)) catch return error.BadRequest;
        @memcpy(body[got .. got + chunk.len], chunk);
        got += chunk.len;
    }
    return .{ .body = body };
}

fn sleepMs(io: Io, ms: u32) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn stdoutPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}
