const std = @import("std");
const soak = @import("soak.zig");

test "the libc-linked benchmark can sample process CPU time" {
    const os = @import("builtin").os.tag;
    if (os != .linux and os != .macos) return error.SkipZigTest;
    const pid = std.c.getpid();
    const before = try soak.cpuTimeNs(std.testing.io, pid);
    const after = try soak.cpuTimeNs(std.testing.io, pid);
    // Both samples may be in the same accounting tick.
    try std.testing.expect(after >= before);
}
