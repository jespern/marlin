//! Images in the transcript: attachments the user sent and images tools
//! returned, drawn inline under their label with Kitty graphics. The client
//! fetches each once from the daemon's blob store (blob_get), keeps it
//! encoded for the terminal, and reserves rows sized from its pixels and the
//! terminal's cell size. Without Kitty graphics only the label shows.

const std = @import("std");
const wuffs = @import("wuffs");
const parzlib = @import("parzlib.zig");
const shell_images = @import("shell_images.zig");

pub const Encoded = shell_images.Encoded;

/// Larger blobs stay a label: on the wire bytes travel as a JSON number
/// array (about 3.5×), and the protocol caps a line at 32 MiB.
pub const max_blob_bytes: u64 = 8 * 1024 * 1024;
/// Decoded images are scaled down to this long side before they are sent;
/// a terminal never shows an inline image larger.
pub const max_side: u32 = 2048;

pub fn isImageMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or std.mem.eql(u8, mime, "image/jpeg");
}

pub const Entry = struct {
    state: enum { fetching, ready, failed },
    image: Encoded = .{ .format = .png, .width = 0, .height = 0, .data = &.{} },
};

pub const Cache = struct {
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            if (entry.value_ptr.image.data.len > 0) gpa.free(entry.value_ptr.image.data);
        }
        self.map.deinit(gpa);
    }

    pub fn get(self: *const Cache, hash: []const u8) ?*const Entry {
        return self.map.getPtr(hash);
    }

    /// Note a needed image; true when the caller must request it now.
    pub fn want(self: *Cache, gpa: std.mem.Allocator, hash: []const u8) bool {
        if (self.map.contains(hash)) return false;
        const key = gpa.dupe(u8, hash) catch return false;
        self.map.put(gpa, key, .{ .state = .fetching }) catch {
            gpa.free(key);
            return false;
        };
        return true;
    }

    pub fn awaiting(self: *const Cache, hash: []const u8) bool {
        const entry = self.map.get(hash) orelse return false;
        return entry.state == .fetching;
    }

    /// A requested image's bytes arrived. True when it is now drawable.
    pub fn deliver(self: *Cache, gpa: std.mem.Allocator, hash: []const u8, bytes: []const u8) bool {
        const entry = self.map.getPtr(hash) orelse return false;
        if (entry.state != .fetching) return false;
        entry.image = encode(gpa, bytes) catch {
            entry.state = .failed;
            return false;
        };
        entry.state = .ready;
        return true;
    }

    /// The daemon could not provide it (expired or missing).
    pub fn fail(self: *Cache, hash: []const u8) void {
        if (self.map.getPtr(hash)) |entry| entry.state = .failed;
    }
};

const png_signature = "\x89PNG\r\n\x1a\n";

/// Cap decoded RGBA allocation for JPEG images so a small decompression bomb
/// (e.g. 32768×32768 solid-color JPEG) cannot OOM-kill the TUI client.
pub const max_jpeg_decode_bytes: usize = 128 * 1024 * 1024;

const LimitedAllocator = struct {
    child: std.mem.Allocator,
    limit: usize,
    used: usize = 0,

    fn allocator(self: *LimitedAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        const next = std.math.add(usize, self.used, len) catch return null;
        if (next > self.limit) return null;
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used = next;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            const next = std.math.add(usize, self.used, delta) catch return false;
            if (next > self.limit) return false;
            if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.used = next;
            return true;
        }
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.used -|= memory.len - new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            const next = std.math.add(usize, self.used, delta) catch return null;
            if (next > self.limit) return null;
            const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.used = next;
            return ptr;
        }
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.used -|= memory.len - new_len;
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.used -|= memory.len;
    }
};

/// PNG goes to the terminal as-is (Kitty decodes it); JPEG is decoded,
/// scaled to `max_side`, and sent as zlib-compressed RGBA.
pub fn encode(gpa: std.mem.Allocator, bytes: []const u8) !Encoded {
    if (bytes.len >= 24 and std.mem.eql(u8, bytes[0..8], png_signature) and std.mem.eql(u8, bytes[12..16], "IHDR")) {
        const width = std.mem.readInt(u32, bytes[16..20], .big);
        const height = std.mem.readInt(u32, bytes[20..24], .big);
        if (width == 0 or height == 0) return error.InvalidImage;
        return .{ .format = .png, .width = width, .height = height, .data = try gpa.dupe(u8, bytes) };
    }
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) {
        var limited: LimitedAllocator = .{ .child = gpa, .limit = max_jpeg_decode_bytes };
        const decode_alloc = limited.allocator();
        const decoded = wuffs.jpeg.decode(decode_alloc, bytes) catch return error.InvalidImage;
        defer decode_alloc.free(decoded.data);
        if (decoded.width == 0 or decoded.height == 0) return error.InvalidImage;
        const scaled = try downscale(gpa, decoded.data, decoded.width, decoded.height, max_side);
        defer if (scaled.pixels.ptr != decoded.data.ptr) gpa.free(scaled.pixels);
        var encoder = parzlib.Encoder.init(gpa, 4);
        defer encoder.deinit();
        const out = try gpa.alloc(u8, scaled.pixels.len + scaled.pixels.len / 8 + 4096);
        errdefer gpa.free(out);
        const compressed = encoder.compress(out, scaled.pixels) orelse return error.InvalidImage;
        const data = try gpa.realloc(out, compressed.len);
        return .{ .format = .rgba_zlib, .width = scaled.width, .height = scaled.height, .data = data };
    }
    return error.UnsupportedImage;
}

pub const Scaled = struct { pixels: []const u8, width: u32, height: u32 };

/// Box-average RGBA down so the long side is at most `limit`.
pub fn downscale(gpa: std.mem.Allocator, rgba: []const u8, width: u32, height: u32, limit: u32) !Scaled {
    if (width == 0 or height == 0) return error.InvalidImage;
    const expected_len = std.math.mul(usize, std.math.mul(usize, width, height) catch return error.InvalidImage, 4) catch return error.InvalidImage;
    if (rgba.len < expected_len) return error.InvalidImage;
    const long = @max(width, height);
    if (long <= limit) return .{ .pixels = rgba, .width = width, .height = height };
    const factor = (long + limit - 1) / limit;
    const out_w = @max(1, width / factor);
    const out_h = @max(1, height / factor);
    const out = try gpa.alloc(u8, @as(usize, out_w) * out_h * 4);
    for (0..out_h) |oy| for (0..out_w) |ox| {
        var sum: [4]u32 = .{ 0, 0, 0, 0 };
        var count: u32 = 0;
        const y0 = oy * factor;
        const y1 = @min(y0 + factor, height);
        const x0 = ox * factor;
        const x1 = @min(x0 + factor, width);
        for (y0..y1) |sy| for (x0..x1) |sx| {
            const i = (sy * width + sx) * 4;
            for (0..4) |c| sum[c] += rgba[i + c];
            count += 1;
        };
        const o = (oy * out_w + ox) * 4;
        const denom = @max(count, 1);
        for (0..4) |c| out[o + c] = @intCast(sum[c] / denom);
    };
    return .{ .pixels = out, .width = out_w, .height = out_h };
}

pub const Cells = struct { cols: u16, rows: u16 };

const Scale = struct {
    axis: enum { native, width, height } = .native,
    num: u64 = 1,
    den: u64 = 1,

    fn within(width: u32, height: u32, cw: u32, ch: u32, bounds: Cells) Scale {
        const w: u64 = cw *| @as(u32, bounds.cols);
        const h: u64 = ch *| @as(u32, bounds.rows);
        if (width <= w and height <= h) return .{};
        if (width * h >= height * w) return .{ .axis = .width, .num = w, .den = width };
        return .{ .axis = .height, .num = h, .den = height };
    }

    fn cells(self: Scale, pixels: u32, cell: u32) u16 {
        const scaled = @max(1, (pixels * self.num + self.den / 2) / self.den);
        return @intCast((scaled + cell - 1) / cell);
    }

    fn sourceY(self: Scale, row: u16, ch: u32, height: u32) u32 {
        const pixels = ch *| @as(u32, row);
        return @intCast(@min(height, (pixels * self.den + self.num / 2) / self.num));
    }
};

/// The cell box an image takes: never wider than `max_cols` or taller than
/// `max_rows`, never upscaled, aspect kept. Unknown cell size assumes 8×16.
pub fn fit(width: u32, height: u32, cell_w: u32, cell_h: u32, max_cols: u16, max_rows: u16) Cells {
    const cw = if (cell_w > 0) cell_w else 8;
    const ch = if (cell_h > 0) cell_h else 16;
    if (width == 0 or height == 0 or max_cols == 0 or max_rows == 0) return .{ .cols = 0, .rows = 0 };
    const scale = Scale.within(width, height, cw, ch, .{ .cols = max_cols, .rows = max_rows });
    return .{ .cols = scale.cells(width, cw), .rows = scale.cells(height, ch) };
}

pub const Placement = struct { cols: u16, rows: u16, source: shell_images.Rect };

/// A partially filled last row reserves a whole cell in layout. Give Kitty
/// only the limiting axis so it doesn't stretch the image into that space.
/// Map scroll boundaries back through the same pixel scale used for layout.
pub fn placement(image: *const Encoded, cell_w: u32, cell_h: u32, cells: Cells, top: u16, shown: u16) Placement {
    const cw = if (cell_w > 0) cell_w else 8;
    const ch = if (cell_h > 0) cell_h else 16;
    const scale = Scale.within(image.width, image.height, cw, ch, cells);
    const y = scale.sourceY(top, ch, image.height);
    const end = if (top + shown >= cells.rows) image.height else scale.sourceY(top + shown, ch, image.height);
    return .{
        .cols = if (scale.axis == .width) cells.cols else 0,
        .rows = if (scale.axis == .height) shown else 0,
        .source = .{ .x = 0, .y = y, .width = image.width, .height = end - y },
    };
}
