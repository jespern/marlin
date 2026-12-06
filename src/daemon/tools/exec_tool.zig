//! Exec tools: config-declared executables as tools (docs/ARCHITECTURE.md §7).
//! marlin passes args as JSON on stdin; stdout is the result. A shell script
//! is a tool. Extensibility at process boundaries.

const std = @import("std");
const Io = std.Io;

const block = @import("../../core/block.zig");
const process_io = @import("../process_io.zig");

pub const max_output_bytes: usize = 4 * 1024 * 1024;

pub const Result = struct {
    output: []const u8,
    output_owned: bool = true,
    status: block.ToolStatus,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        if (self.output_owned) gpa.free(self.output);
    }
};

/// Run a config-declared executable. `argv` is never interpreted by a shell;
/// users who want shell syntax opt into it explicitly with `sh -c` in config.
/// The repaired JSON argument object is the complete stdin payload.
pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    args_json: []const u8,
    cwd: []const u8,
    child_environ: ?*const std.process.Environ.Map,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
) Result {
    if (argv.len == 0) return failure(gpa, "exec tool has no command", .{});
    const result = process_io.run(gpa, io, .{
        .argv = argv,
        .stdin = args_json,
        .cwd = .{ .path = cwd },
        .environ_map = child_environ,
        .stdout_limit = max_output_bytes,
        .stderr_limit = 256 * 1024,
        .timeout_ms = timeout_ms,
        .cancel = cancel,
    }) catch |err| {
        if (err == error.Cancelled) return .{
            .output = "exec tool interrupted by user",
            .output_owned = false,
            .status = .interrupted,
        };
        return failure(gpa, "exec tool failed: {t}", .{err});
    };
    defer result.deinit(gpa);

    const exit_code: i64 = switch (result.term) {
        .exited => |code| code,
        .signal => |signal| -@as(i64, @backingInt(signal)),
        else => -1,
    };
    const output: []u8 = if (result.stderr.len == 0)
        gpa.dupe(u8, result.stdout) catch
            return .{ .output = "error: out of memory", .output_owned = false, .status = .err }
    else
        std.fmt.allocPrint(gpa, "{s}{s}[stderr]\n{s}", .{
            result.stdout,
            if (result.stdout.len > 0) "\n" else "",
            result.stderr,
        }) catch
            return .{ .output = "error: out of memory", .output_owned = false, .status = .err };
    if (result.timed_out) {
        const noted = std.fmt.allocPrint(gpa, "{s}\n[exec tool timed out after {d}ms; partial output above]", .{ output, timeout_ms }) catch
            return .{ .output = output, .status = .err };
        gpa.free(output);
        return .{ .output = noted, .status = .err };
    }
    if (exit_code == 0) return .{ .output = output, .status = .ok };

    const with_code = std.fmt.allocPrint(gpa, "{s}\n[exit code: {d}]", .{ output, exit_code }) catch
        return .{ .output = output, .status = .err };
    gpa.free(output);
    return .{ .output = with_code, .status = .err };
}

fn failure(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(gpa, "error: " ++ fmt, args) catch
        return .{ .output = "error: exec tool failed (out of memory)", .output_owned = false, .status = .err };
    return .{ .output = text, .status = .err };
}
