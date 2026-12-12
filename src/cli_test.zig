//! Unit tests for cli.zig. Tests live beside the module they cover
//! (docs/TESTING.md); anything they reach into is `pub` in cli.zig.

const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const attach = @import("client/attach.zig");
const cc_approve = @import("client/cc_approve.zig");
const daemon = @import("daemon/daemon.zig");
const headless = @import("client/headless.zig");
const pipe = @import("client/pipe.zig");
const remote_rebuild = @import("client/remote_rebuild.zig");
const top = @import("client/top.zig");
const landlock = @import("daemon/landlock.zig");
const permissions = @import("daemon/permissions.zig");
const sandbox = @import("daemon/sandbox.zig");
const tui = @import("client/tui.zig");
const web = @import("client/web.zig");

const cli = @import("cli.zig");
const Command = cli.Command;
const parseAttachArgs = cli.parseAttachArgs;

test {
    std.testing.refAllDecls(cli);
}

test "attach option parsing accepts a handle and session file in either order" {
    const args = [_][:0]const u8{ "63df", "--session-file", "/tmp/marlin-session" };
    const options = try parseAttachArgs(&args);
    try std.testing.expectEqualStrings("63df", options.handle.?);
    try std.testing.expectEqualStrings("/tmp/marlin-session", options.session_file.?);

    const reversed = [_][:0]const u8{ "--session-file", "/tmp/marlin-session", "63df" };
    const reversed_options = try parseAttachArgs(&reversed);
    try std.testing.expectEqualStrings("63df", reversed_options.handle.?);
    try std.testing.expectEqualStrings("/tmp/marlin-session", reversed_options.session_file.?);
}

test "attach option parsing permits session-file without an explicit handle" {
    const args = [_][:0]const u8{ "--session-file", "/tmp/marlin-session" };
    const options = try parseAttachArgs(&args);
    try std.testing.expectEqual(@as(?[:0]const u8, null), options.handle);
    try std.testing.expectEqualStrings("/tmp/marlin-session", options.session_file.?);
}

test "attach option parsing rejects malformed arguments" {
    const missing_path = [_][:0]const u8{"--session-file"};
    try std.testing.expectError(error.InvalidAttachArgs, parseAttachArgs(&missing_path));
    const duplicate = [_][:0]const u8{ "--session-file", "one", "--session-file", "two" };
    try std.testing.expectError(error.InvalidAttachArgs, parseAttachArgs(&duplicate));
    const extra_handle = [_][:0]const u8{ "63df", "beef" };
    try std.testing.expectError(error.InvalidAttachArgs, parseAttachArgs(&extra_handle));
    const unknown = [_][:0]const u8{"--wat"};
    try std.testing.expectError(error.InvalidAttachArgs, parseAttachArgs(&unknown));
}

test "command parse" {
    try std.testing.expectEqual(Command.run, Command.parse("run").?);
    try std.testing.expectEqual(Command.top, Command.parse("top").?);
    try std.testing.expectEqual(Command.watch, Command.parse("watch").?);
    try std.testing.expectEqual(Command.archive, Command.parse("archive").?);
    try std.testing.expectEqual(Command.unarchive, Command.parse("unarchive").?);
    try std.testing.expectEqual(Command.shutdown, Command.parse("shutdown").?);
    try std.testing.expectEqual(Command.gc, Command.parse("gc").?);
    try std.testing.expectEqual(Command.diagnostics, Command.parse("diagnostics").?);
    try std.testing.expectEqual(Command.resolve_host, Command.parse("resolve_host").?);
    try std.testing.expectEqual(@as(?Command, null), Command.parse("bogus"));
}
