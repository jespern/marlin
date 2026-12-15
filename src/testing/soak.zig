//! Resource probes for isolated daemons. Take snapshots only at turn
//! boundaries. Watch the original shell across reparenting at handover.
const std = @import("std");
const os = @import("builtin").os.tag;
const linux = std.os.linux;
const Io = std.Io;
const Pid = std.posix.pid_t;
const Allocator = std.mem.Allocator;

pub const History = enum { growing, fixed };

pub const Options = struct {
    cycles: u32 = 100,
    every: u32 = 10,
    seed: u64 = 1,
    history: History = .growing,

    pub fn parse(args: []const [:0]const u8) !Options {
        var opt: Options = .{};
        if (args.len > 0) opt.cycles = try std.fmt.parseInt(u32, args[0], 10);
        if (args.len > 1) opt.every = try std.fmt.parseInt(u32, args[1], 10);
        if (args.len > 2) opt.seed = try std.fmt.parseInt(u64, args[2], 0);
        if (args.len > 3) opt.history = std.meta.stringToEnum(History, args[3]) orelse return error.ExpectedGrowingOrFixed;
        if (args.len > 4 or opt.cycles == 0 or opt.every == 0) return error.ExpectedCyclesIntervalSeedHistory;
        return opt;
    }
};

pub const ExitWatch = struct {
    fd: std.posix.fd_t,

    pub fn init(pid: Pid) !ExitWatch {
        if (os == .macos) {
            const fd = std.c.kqueue();
            if (fd < 0) return error.ExitWatchUnavailable;
            errdefer _ = std.c.close(fd);
            const change = [1]std.c.Kevent{.{
                .ident = @intCast(pid),
                .filter = std.c.EVFILT.PROC,
                .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                .fflags = std.c.NOTE.EXIT,
                .data = 0,
                .udata = 0,
            }};
            var none: [1]std.c.Kevent = undefined;
            if (std.c.kevent(fd, &change, 1, &none, 0, null) < 0) return error.ExitWatchUnavailable;
            return .{ .fd = fd };
        }
        if (os == .linux) {
            const fd = linux.pidfd_open(pid, 0);
            if (linux.errno(fd) != .SUCCESS) return error.ExitWatchUnavailable;
            return .{ .fd = @intCast(fd) };
        }
        return error.UnsupportedSoakPlatform;
    }

    pub fn deinit(self: ExitWatch) void {
        _ = std.c.close(self.fd);
    }

    pub fn wait(self: ExitWatch) !void {
        if (os == .macos) {
            const timeout: std.c.timespec = .{ .sec = 5, .nsec = 0 };
            var event: [1]std.c.Kevent = undefined;
            const n = std.c.kevent(self.fd, &event, 0, &event, 1, &timeout);
            if (n == 0) return error.ProcessSurvived;
            if (n != 1 or event[0].fflags & std.c.NOTE.EXIT == 0) return error.ExitWatchFailed;
        } else if (os == .linux) {
            var fds = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            const n = linux.poll(&fds, 1, 5000);
            if (n == 0) return error.ProcessSurvived;
            if (n != 1 or fds[0].revents & linux.POLL.IN == 0) return error.ExitWatchFailed;
        } else return error.UnsupportedSoakPlatform;
    }
};

extern "c" fn proc_pidinfo(pid: Pid, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
extern "c" fn proc_listchildpids(pid: Pid, buffer: *anyopaque, size: c_int) c_int;

// Linux procfs can report a zero file size for nonempty process data.
// Read into a bounded buffer and reject a truncated snapshot.
fn readProcFile(dir: Io.Dir, io: Io, name: []const u8, buffer: []u8) ![]const u8 {
    const data = try dir.readFile(io, name, buffer);
    if (data.len == buffer.len) return error.StreamTooLong;
    return data;
}

pub fn childPids(arena: Allocator, io: Io, pid: Pid) ![]const Pid {
    if (os == .macos) {
        const ids = try arena.alloc(Pid, 128);
        const n = proc_listchildpids(pid, ids.ptr, @intCast(ids.len * @sizeOf(Pid)));
        if (n < 0 or n >= ids.len) return error.ChildListUnavailable;
        return ids[0..@intCast(n)];
    }
    if (os == .linux) {
        // Linux reports children under the particular thread that spawned them.
        var ids: std.ArrayList(Pid) = .empty;
        const leader = try std.fmt.allocPrint(arena, "{d}", .{pid});
        const path = try std.fmt.allocPrint(arena, "/proc/{s}/task", .{leader});
        var tasks = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer tasks.close(io);
        var buffer: [65536 + 1]u8 = undefined;
        var it = tasks.iterate();
        while (try it.next(io)) |task| {
            const name = try std.fmt.allocPrint(arena, "{s}/children", .{task.name});
            const data = readProcFile(tasks, io, name, &buffer) catch |err| {
                if (err == error.FileNotFound and !std.mem.eql(u8, task.name, leader)) continue;
                return err;
            };
            var fields = std.mem.tokenizeAny(u8, data, " \n");
            while (fields.next()) |field| try ids.append(arena, try std.fmt.parseInt(Pid, field, 10));
        }
        return ids.items;
    }
    return error.UnsupportedSoakPlatform;
}

pub const Sample = struct {
    rss_kib: u64,
    descriptors: usize,
    children: usize,

    pub fn read(arena: Allocator, io: Io, pid: Pid) !Sample {
        const child_count = (try childPids(arena, io, pid)).len;
        if (os == .macos) {
            // sys/proc_info.h: PROC_PIDTASKINFO starts with virtual and
            // resident byte counts. PROC_PIDLISTFDS returns 8 bytes per fd.
            var task: [12]u64 = undefined;
            if (proc_pidinfo(pid, 4, 0, &task, @sizeOf(@TypeOf(task))) != @sizeOf(@TypeOf(task))) return error.MemoryUnavailable;
            var files: [4096]u64 = undefined;
            const bytes = proc_pidinfo(pid, 1, 0, &files, @sizeOf(@TypeOf(files)));
            if (bytes <= 0 or bytes >= @sizeOf(@TypeOf(files)) or @rem(bytes, 8) != 0) return error.DescriptorCountUnavailable;
            return .{ .children = child_count, .rss_kib = task[1] / 1024, .descriptors = @as(usize, @intCast(bytes)) / 8 };
        }
        if (os == .linux) {
            const path = try std.fmt.allocPrint(arena, "/proc/{d}", .{pid});
            var proc = try Io.Dir.cwd().openDir(io, path, .{});
            defer proc.close(io);
            var files = try proc.openDir(io, "fd", .{ .iterate = true });
            defer files.close(io);
            var count: usize = 0;
            var it = files.iterate();
            while (try it.next(io)) |_| count += 1;
            var buffer: [65536 + 1]u8 = undefined;
            const data = try readProcFile(proc, io, "status", &buffer);
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "VmRSS:")) continue;
                var fields = std.mem.tokenizeAny(u8, line[6..], " \t");
                const size = fields.next() orelse return error.MemoryUnavailable;
                return .{ .children = child_count, .rss_kib = try std.fmt.parseInt(u64, size, 10), .descriptors = count };
            }
            return error.MemoryUnavailable;
        }
        return error.UnsupportedSoakPlatform;
    }
};

/// Process user + kernel CPU time. Linux accounts in clock ticks, so use
/// sufficiently long idle windows before interpreting a zero delta.
pub fn cpuTimeNs(io: Io, pid: Pid) !u64 {
    if (os == .macos) {
        var task: [12]u64 = undefined;
        if (proc_pidinfo(pid, 4, 0, &task, @sizeOf(@TypeOf(task))) != @sizeOf(@TypeOf(task))) return error.CpuTimeUnavailable;
        var base: std.c.mach_timebase_info_data = undefined;
        if (std.c.mach_timebase_info(&base) != 0 or base.denom == 0) return error.CpuTimeUnavailable;
        return @intCast(@as(u128, task[2] + task[3]) * base.numer / base.denom);
    }
    if (os == .linux) {
        var path: [64]u8 = undefined;
        var buf: [4096]u8 = undefined;
        const data = try readProcFile(Io.Dir.cwd(), io, try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}), &buf);
        // comm (field 2) can contain spaces or parentheses.
        const end = std.mem.lastIndexOfScalar(u8, data, ')') orelse return error.CpuTimeUnavailable;
        var fields = std.mem.tokenizeScalar(u8, data[end + 1 ..], ' ');
        for (3..14) |_| _ = fields.next() orelse return error.CpuTimeUnavailable;
        const user = try std.fmt.parseInt(u64, fields.next() orelse return error.CpuTimeUnavailable, 10);
        const system = try std.fmt.parseInt(u64, fields.next() orelse return error.CpuTimeUnavailable, 10);
        // The runner links libc, so libc startup owns the auxiliary vector.
        // Zig's internal linux.getauxval sees no entries in this build.
        const hz = std.c.getauxval(std.elf.AT.CLKTCK);
        if (hz == 0) return error.CpuTimeUnavailable;
        return @intCast(@as(u128, user + system) * std.time.ns_per_s / hz);
    }
    return error.UnsupportedSoakPlatform;
}
