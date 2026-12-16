//! Load macOS system frameworks only in processes that use them. In
//! particular, a keeper needs none of the graphics, audio or power APIs.
const std = @import("std");

pub fn Framework(comptime name: []const u8, comptime Bindings: type) type {
    return struct {
        var once: std.c.dispatch.once_t = .init;
        var ready = false;
        pub var symbols: Bindings = undefined;

        /// Call at feature entry, before using any symbol. dispatch_once
        /// publishes the complete table even for concurrent screenshots.
        pub fn load() bool {
            std.c.dispatch.once_f(&once, null, bind);
            return ready;
        }

        fn bind(_: ?*anyopaque) callconv(.c) void {
            var lib = std.DynLib.openZ("/System/Library/Frameworks/" ++ name ++ ".framework/" ++ name) catch return;
            inline for (@typeInfo(Bindings).@"struct".field_names) |field| {
                @field(symbols, field) = lib.lookup(@FieldType(Bindings, field), field) orelse {
                    lib.close();
                    return;
                };
            }
            // Function pointers and framework constants live for the process.
            ready = true;
        }
    };
}
