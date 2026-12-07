//! Hidden "wired" easter-egg screensaver (`/animate wired`, `/lain`, `/wired`).
//!
//! Midnight-navy sky, silhouetted utility poles with swaying catenary power
//! lines, racing signal pulses, crimson shadow static, CRT scanlines, and the
//! `marlin` → `lain` letter-drop/swap cycle (`m` and `r` dim out while `l`
//! slides in front of `a`). Ships both a Kitty pixel framebuffer renderer and
//! a native cell renderer for terminals without graphics.

const std = @import("std");
const vaxis = @import("vaxis");
const effect = @import("effect.zig");

pub const transmissions = [_][]const u8{
    "present day. present time.",
    "no matter where you go, everyone's connected.",
    "protocol 7 · carrier detected",
    "close the world, open the next",
};

/// Phase of the `marlin` <-> `lain` wordmark cycle (period = 240 frames @ 30fps = 8s).
pub const WordmarkState = struct {
    /// 0.0 = `m` and `r` fully visible; 1.0 = dimmed out.
    drop_mr: f32,
    /// 0.0 = `m a r l i n` layout; 1.0 = `l a i n` layout (`l` slid past `a`).
    lain_blend: f32,
    /// 0..1 intensity of a chromatic glitch burst.
    glitch: f32,
    transmission_idx: usize,
};

pub fn wordmarkState(frame: u64) WordmarkState {
    const period: u64 = 240;
    const f: f32 = @floatFromInt(frame % period);
    const tx_idx: usize = @intCast((frame / period) % transmissions.len);

    // 0..70: hold "marlin"
    // 70..95: flicker and dim out 'm' and 'r'
    // 95..120: slide 'l' before 'a' and tighten into "lain"
    // 120..195: hold "lain"
    // 195..220: glide back to "marlin" positions
    // 220..240: fade 'm' and 'r' back in
    var drop_mr: f32 = 0.0;
    var lain_blend: f32 = 0.0;
    if (f < 70.0) {
        drop_mr = 0.0;
        lain_blend = 0.0;
    } else if (f < 95.0) {
        drop_mr = smoothstep((f - 70.0) / 25.0);
        lain_blend = 0.0;
    } else if (f < 120.0) {
        drop_mr = 1.0;
        lain_blend = smoothstep((f - 95.0) / 25.0);
    } else if (f < 195.0) {
        drop_mr = 1.0;
        lain_blend = 1.0;
    } else if (f < 220.0) {
        drop_mr = 1.0;
        lain_blend = 1.0 - smoothstep((f - 195.0) / 25.0);
    } else {
        drop_mr = 1.0 - smoothstep((f - 220.0) / 20.0);
        lain_blend = 0.0;
    }

    // Brief CRT glitch bursts right around the transitions and once mid-hold.
    const glitch: f32 = if ((f >= 68.0 and f <= 74.0) or (f >= 118.0 and f <= 122.0) or (f >= 193.0 and f <= 198.0))
        0.85
    else if (effect.hash(frame / 3) % 73 == 0)
        0.45
    else
        0.0;

    return .{
        .drop_mr = drop_mr,
        .lain_blend = lain_blend,
        .glitch = glitch,
        .transmission_idx = tx_idx,
    };
}

fn smoothstep(t: f32) f32 {
    const x = std.math.clamp(t, 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

// ------------------------------------------------------------------ pixel --

const WireSpec = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    sag: f32,
    phase: f32,
    pulse_speed: f32,
};

const wires = [_]WireSpec{
    // Main upper cables from left foreground pole to right pole
    .{ .x0 = -0.05, .y0 = 0.14, .x1 = 0.17, .y1 = 0.18, .sag = 0.04, .phase = 0.2, .pulse_speed = 0.011 },
    .{ .x0 = 0.17, .y0 = 0.18, .x1 = 0.84, .y1 = 0.25, .sag = 0.11, .phase = 0.9, .pulse_speed = 0.0085 },
    .{ .x0 = 0.17, .y0 = 0.24, .x1 = 0.84, .y1 = 0.30, .sag = 0.13, .phase = 1.7, .pulse_speed = -0.0072 },
    .{ .x0 = 0.17, .y0 = 0.31, .x1 = 0.84, .y1 = 0.36, .sag = 0.15, .phase = 2.6, .pulse_speed = 0.0098 },
    // Lower feeder & continuation off right edge
    .{ .x0 = -0.04, .y0 = 0.28, .x1 = 0.17, .y1 = 0.31, .sag = 0.05, .phase = 3.4, .pulse_speed = 0.013 },
    .{ .x0 = 0.84, .y0 = 0.25, .x1 = 1.06, .y1 = 0.21, .sag = 0.04, .phase = 4.1, .pulse_speed = 0.012 },
    .{ .x0 = 0.84, .y0 = 0.36, .x1 = 1.06, .y1 = 0.41, .sag = 0.06, .phase = 5.0, .pulse_speed = -0.010 },
};

/// Render one RGB framebuffer of the Wired scene (720×405 envelope).
pub fn render(rgb: []u8, width: u16, height: u16, frame: u64, seed: u64) void {
    const w: usize = width;
    const h: usize = height;
    if (w == 0 or h == 0 or rgb.len < w * h * 3) return;
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const t: f32 = @as(f32, @floatFromInt(frame)) / 30.0;
    const wm = wordmarkState(frame);
    const flicker_mul: f32 = 0.96 + 0.04 * @sin(t * 17.0) * @cos(t * 7.3);

    // 1. Midnight-navy sky gradient + atmospheric horizon glow + CRT scanlines + vignette.
    for (0..h) |y| {
        const yf = @as(f32, @floatFromInt(y)) / hf;
        const horizon_band = @exp(-((yf - 0.76) * (yf - 0.76)) * 22.0);
        const scanline: f32 = if ((y & 1) == 1) 0.84 else 1.0;
        const ground = yf > 0.80;

        for (0..w) |x| {
            const xf = @as(f32, @floatFromInt(x)) / wf;
            const dx = (xf - 0.5) * 1.45;
            const dy = (yf - 0.48) * 1.25;
            const vig = std.math.clamp(1.0 - (dx * dx + dy * dy) * 0.42, 0.35, 1.0);

            var r: f32 = 6.0 + yf * 12.0 + horizon_band * 16.0;
            var g: f32 = 12.0 + yf * 24.0 + horizon_band * 30.0;
            var b: f32 = 24.0 + yf * 44.0 + horizon_band * 56.0;

            if (ground) {
                // Dark rooftop / asphalt silhouette band with crimson Lain shadow static.
                const depth = std.math.clamp((yf - 0.80) / 0.20, 0.0, 1.0);
                r = 5.0 + depth * 4.0;
                g = 7.0 + depth * 5.0;
                b = 14.0 + depth * 9.0;
                const cell_hash = effect.hash((x / 2) *% 73856093 ^ (y / 2) *% 19349663 ^ (frame / 2) *% 83492791 ^ seed);
                if (cell_hash % 19 == 0) {
                    const spot: f32 = @as(f32, @floatFromInt((cell_hash >> 8) & 0xff)) / 255.0;
                    r += 95.0 * spot;
                    g += 12.0 * spot;
                    b += 26.0 * spot;
                }
            }

            const mul = scanline * vig * flicker_mul;
            const idx = (y * w + x) * 3;
            rgb[idx] = clampByte(r * mul);
            rgb[idx + 1] = clampByte(g * mul);
            rgb[idx + 2] = clampByte(b * mul);
        }
    }

    // 2. Distant horizon building silhouettes.
    drawBuildings(rgb, w, h, seed);

    // 3. Utility poles in perspective (left foreground, right midground, far background).
    drawPole(rgb, w, h, 0.17, 0.06, 0.022, 0.14, true, frame, seed);
    drawPole(rgb, w, h, 0.84, 0.17, 0.014, 0.095, false, frame, seed);
    drawPole(rgb, w, h, 0.56, 0.52, 0.006, 0.04, false, frame, seed);

    // 4. Swaying catenary power lines + luminous packet pulses racing along them.
    for (wires, 0..) |wire, wi| {
        drawCatenaryWire(rgb, w, h, wire, t, frame, wi);
    }

    // 5. Centered `marlin` -> `lain` bitmap wordmark + transmission subtitle.
    drawPixelWordmark(rgb, w, h, wm, frame);
    drawPixelTransmission(rgb, w, h, transmissions[wm.transmission_idx], wm.glitch);

    // 6. Occasional horizontal CRT glitch tear band.
    if (wm.glitch > 0.1) {
        const band_h: usize = @max(h / 45, 2);
        const band_y: usize = @intCast(effect.hash(frame *% 31337 ^ seed) % @max(h -| band_h, 1));
        const shift: i32 = if ((effect.hash(frame) & 1) == 0) 5 else -5;
        applyGlitchBand(rgb, w, h, band_y, @min(band_y + band_h, h), shift);
    }
}

fn drawBuildings(rgb: []u8, w: usize, h: usize, seed: u64) void {
    const base_y: usize = h * 80 / 100;
    var x: usize = 0;
    var i: u64 = 0;
    while (x < w) : (i += 1) {
        const hv = effect.hash(i *% 2654435761 ^ seed);
        const bw: usize = @max(w / 28, @as(usize, @intCast(hv % @max(w / 14, 4))) + w / 36);
        const bh: usize = @as(usize, @intCast((hv >> 12) % @max(h / 10, 4))) + h / 32;
        const top_y = base_y -| bh;
        fillRect(rgb, w, h, x, top_y, @min(x + bw, w), base_y, .{ 5, 9, 17 });
        // Occasional warm window lit in a distant room.
        if ((hv & 7) == 0 and bw > 8 and bh > 8) {
            const wx = x + bw / 3;
            const wy = top_y + bh / 3;
            fillRect(rgb, w, h, wx, wy, @min(wx + 2, w), @min(wy + 3, h), .{ 120, 92, 54 });
        }
        x += bw + 1;
    }
}

fn drawPole(
    rgb: []u8,
    w: usize,
    h: usize,
    x_norm: f32,
    top_norm: f32,
    thick_norm: f32,
    arm_norm: f32,
    foreground: bool,
    frame: u64,
    seed: u64,
) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const cx: usize = @intFromFloat(std.math.clamp(x_norm * wf, 0.0, wf - 1.0));
    const top_y: usize = @intFromFloat(std.math.clamp(top_norm * hf, 0.0, hf - 1.0));
    const half_w: usize = @max(@as(usize, @intFromFloat(thick_norm * wf * 0.5)), 1);
    const arm_half: usize = @max(@as(usize, @intFromFloat(arm_norm * wf * 0.5)), 3);

    // Main vertical shaft (subtle rim highlight on its inner edge).
    const x0 = cx -| half_w;
    const x1 = @min(cx + half_w + 1, w);
    fillRect(rgb, w, h, x0, top_y, x1, h, .{ 4, 7, 13 });
    if (x1 < w) fillRect(rgb, w, h, x1 - 1, top_y, x1, h, .{ 22, 38, 62 });

    // Crossarms with ceramic insulators.
    const arm_offsets = [_]f32{ 0.10, 0.17, 0.24 };
    const arm_count: usize = if (foreground) 3 else 2;
    for (arm_offsets[0..arm_count]) |off| {
        const ay: usize = @intFromFloat(std.math.clamp((top_norm + off) * hf, 0.0, hf - 2.0));
        const ax0 = cx -| arm_half;
        const ax1 = @min(cx + arm_half, w);
        const arm_h: usize = if (foreground) 3 else 2;
        fillRect(rgb, w, h, ax0, ay, ax1, @min(ay + arm_h, h), .{ 4, 7, 13 });
        // Insulator pins along the crossarm.
        const pins: usize = if (foreground) 4 else 2;
        for (0..pins) |p| {
            const frac = (@as(f32, @floatFromInt(p)) + 0.5) / @as(f32, @floatFromInt(pins));
            const px: usize = ax0 + @as(usize, @intFromFloat(frac * @as(f32, @floatFromInt(ax1 -| ax0))));
            fillRect(rgb, w, h, px -| 1, ay -| 2, @min(px + 1, w), ay, .{ 36, 56, 86 });
        }
    }

    // Foreground transformer drum with a faint pulsing red shadow speckle.
    if (foreground) {
        const ty = @min(top_y + h * 29 / 100, h -| 1);
        const th = @max(h / 12, 8);
        const tw = @max(half_w * 4, 6);
        const tx0 = x1;
        const tx1 = @min(tx0 + tw, w);
        fillRect(rgb, w, h, tx0, ty, tx1, @min(ty + th, h), .{ 5, 8, 15 });
        const pulse = effect.hash((frame / 4) ^ seed) % 7 == 0;
        if (pulse and tx0 + 2 < tx1 and ty + 2 < h) {
            setPixel(rgb, w, h, tx0 + 1, ty + 2, .{ 190, 42, 62 });
        }
    }
}

fn drawCatenaryWire(rgb: []u8, w: usize, h: usize, wire: WireSpec, t: f32, frame: u64, wi: usize) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const sway = @sin(t * 1.15 + wire.phase) * 0.008;
    const steps: usize = @max(w, 160);
    // Signal packet position along [0, 1] with dark quiet gaps between packets.
    const raw_phase = @mod(@as(f32, @floatFromInt(frame)) * wire.pulse_speed + @as(f32, @floatFromInt(wi)) * 0.37, 2.4);
    const pulse_u: f32 = if (raw_phase < 0.0) raw_phase + 2.4 else raw_phase;

    for (0..steps) |s| {
        const u = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps - 1));
        const x_norm = wire.x0 + (wire.x1 - wire.x0) * u;
        const droop = (wire.sag + sway) * 4.0 * u * (1.0 - u);
        const y_norm = wire.y0 + (wire.y1 - wire.y0) * u + droop;
        const px_f = x_norm * wf;
        const py_f = y_norm * hf;
        if (px_f < 0.0 or px_f >= wf or py_f < 0.0 or py_f >= hf) continue;
        const px: usize = @intFromFloat(px_f);
        const py: usize = @intFromFloat(py_f);

        // Dark silhouette wire core.
        blendPixel(rgb, w, h, px, py, .{ 4, 8, 16 }, 0.85);
        if (py + 1 < h) blendPixel(rgb, w, h, px, py + 1, .{ 18, 34, 58 }, 0.35);

        // Racing Wired packet glow along the catenary.
        const dist = @abs(u - pulse_u);
        if (dist < 0.055) {
            const glow = (1.0 - dist / 0.055);
            const g2 = glow * glow;
            const col: [3]u8 = if ((wi & 1) == 0) .{ 127, 214, 194 } else .{ 105, 165, 240 };
            addPixel(rgb, w, h, px, py, col, g2 * 0.95);
            if (py > 0) addPixel(rgb, w, h, px, py - 1, col, g2 * 0.45);
            if (py + 1 < h) addPixel(rgb, w, h, px, py + 1, col, g2 * 0.45);
        }
    }
}

fn drawPixelWordmark(rgb: []u8, w: usize, h: usize, wm: WordmarkState, frame: u64) void {
    // 6 letters: m(0), a(1), r(2), l(3), i(4), n(5).
    // In `marlin` slots are [0, 1, 2, 3, 4, 5].
    // In `lain` slots are: l->1, a->2, i->3, n->4 (centered symmetrically!), while m and r fade out.
    const letters = [6]u8{ 'm', 'a', 'r', 'l', 'i', 'n' };
    const start_slot = [6]f32{ 0.0, 1.0, 2.0, 3.0, 4.0, 5.0 };
    const end_slot = [6]f32{ 0.0, 2.0, 2.0, 1.0, 3.0, 4.0 };

    const scale: usize = @max(@min(w / 84, h / 48), 2);
    const glyph_w: usize = 5 * scale;
    const glyph_h: usize = 7 * scale;
    const step_x: f32 = @floatFromInt(glyph_w + 3 * scale);
    const total_w: f32 = step_x * 5.0 + @as(f32, @floatFromInt(glyph_w));
    const origin_x: f32 = (@as(f32, @floatFromInt(w)) - total_w) * 0.5;
    const origin_y: usize = (h * 46 / 100) -| (glyph_h / 2);

    for (letters, 0..) |ch, idx| {
        const is_mr = (idx == 0 or idx == 2);
        const alpha: f32 = if (is_mr) (1.0 - wm.drop_mr) else 1.0;
        if (alpha <= 0.03) continue;

        const slot = start_slot[idx] + (end_slot[idx] - start_slot[idx]) * wm.lain_blend;
        var lx_f = origin_x + slot * step_x;
        // Subtle vertical arc as 'l' passes 'a'.
        var ly_off: i32 = 0;
        if (idx == 3 and wm.lain_blend > 0.0 and wm.lain_blend < 1.0) {
            ly_off = -@as(i32, @intFromFloat(@sin(wm.lain_blend * std.math.pi) * @as(f32, @floatFromInt(scale * 3))));
        } else if (idx == 1 and wm.lain_blend > 0.0 and wm.lain_blend < 1.0) {
            ly_off = @as(i32, @intFromFloat(@sin(wm.lain_blend * std.math.pi) * @as(f32, @floatFromInt(scale * 2))));
        }
        if (wm.glitch > 0.1 and (effect.hash(frame ^ idx) & 3) == 0) {
            lx_f += if ((idx & 1) == 0) 3.0 else -3.0;
        }
        const lx: i32 = @intFromFloat(lx_f);
        const ly: i32 = @as(i32, @intCast(origin_y)) + ly_off;

        // Chromatic fringe (cobalt left, cyan or crimson right).
        const fringe_off: i32 = @intCast(@max(scale / 2, 1));
        const right_col: [3]u8 = if (is_mr and wm.drop_mr > 0.1) .{ 215, 48, 72 } else .{ 127, 214, 194 };
        drawBitmapGlyph(rgb, w, h, ch, lx - fringe_off, ly, scale, .{ 77, 136, 214 }, alpha * 0.65);
        drawBitmapGlyph(rgb, w, h, ch, lx + fringe_off, ly, scale, right_col, alpha * 0.55);

        // Main warm phosphor glyph.
        const main_col: [3]u8 = if (is_mr and wm.drop_mr > 0.25) .{ 195, 72, 86 } else .{ 239, 233, 222 };
        drawBitmapGlyph(rgb, w, h, ch, lx, ly, scale, main_col, alpha);
    }
}

fn drawPixelTransmission(rgb: []u8, w: usize, h: usize, text: []const u8, glitch: f32) void {
    const scale: usize = if (w >= 480) 2 else 1;
    const step = 6 * scale;
    const total = text.len * step;
    if (total + 8 >= w) return;
    const start_x: i32 = @intCast((w - total) / 2);
    const y: i32 = @intCast(h * 62 / 100);
    const col: [3]u8 = if (glitch > 0.5) .{ 200, 74, 92 } else .{ 148, 178, 210 };
    for (text, 0..) |ch, i| {
        const x = start_x + @as(i32, @intCast(i * step));
        drawBitmapGlyph(rgb, w, h, std.ascii.toLower(ch), x, y, scale, col, 0.85);
    }
}

fn applyGlitchBand(rgb: []u8, w: usize, h: usize, y0: usize, y1: usize, shift: i32) void {
    for (y0..@min(y1, h)) |y| {
        for (0..w) |x| {
            const sx: usize = @intCast(std.math.clamp(@as(i32, @intCast(x)) + shift, 0, @as(i32, @intCast(w - 1))));
            const dst = (y * w + x) * 3;
            const src = (y * w + sx) * 3;
            rgb[dst] = @min(@as(u16, rgb[src]) + 28, 255);
            rgb[dst + 2] = @min(@as(u16, rgb[dst + 2]) + 18, 255);
        }
    }
}

fn drawBitmapGlyph(rgb: []u8, w: usize, h: usize, ch: u8, x0: i32, y0: i32, scale: usize, col: [3]u8, alpha: f32) void {
    const rows = glyph5x7(ch);
    for (rows, 0..) |bits, gy| {
        for (0..5) |gx| {
            if ((bits & (@as(u5, 1) << @intCast(4 - gx))) == 0) continue;
            for (0..scale) |sy| {
                const py = y0 + @as(i32, @intCast(gy * scale + sy));
                if (py < 0 or py >= @as(i32, @intCast(h))) continue;
                for (0..scale) |sx| {
                    const px = x0 + @as(i32, @intCast(gx * scale + sx));
                    if (px < 0 or px >= @as(i32, @intCast(w))) continue;
                    blendPixel(rgb, w, h, @intCast(px), @intCast(py), col, alpha);
                }
            }
        }
    }
}

/// Compact 5×7 bitmap font covering lowercase ASCII + punctuation used by transmissions.
fn glyph5x7(ch: u8) [7]u5 {
    return switch (ch) {
        'a' => .{ 0b00000, 0b00000, 0b01110, 0b00001, 0b01111, 0b10001, 0b01111 },
        'b' => .{ 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b11110 },
        'c' => .{ 0b00000, 0b00000, 0b01111, 0b10000, 0b10000, 0b10000, 0b01111 },
        'd' => .{ 0b00001, 0b00001, 0b01111, 0b10001, 0b10001, 0b10001, 0b01111 },
        'e' => .{ 0b00000, 0b00000, 0b01110, 0b10001, 0b11111, 0b10000, 0b01111 },
        'f' => .{ 0b00110, 0b01001, 0b01000, 0b11100, 0b01000, 0b01000, 0b01000 },
        'g' => .{ 0b00000, 0b00000, 0b01111, 0b10001, 0b01111, 0b00001, 0b01110 },
        'h' => .{ 0b10000, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b10001 },
        'i' => .{ 0b00100, 0b00000, 0b01100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'k' => .{ 0b10000, 0b10000, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010 },
        'l' => .{ 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'm' => .{ 0b00000, 0b00000, 0b11010, 0b10101, 0b10101, 0b10101, 0b10001 },
        'n' => .{ 0b00000, 0b00000, 0b11110, 0b10001, 0b10001, 0b10001, 0b10001 },
        'o' => .{ 0b00000, 0b00000, 0b01110, 0b10001, 0b10001, 0b10001, 0b01110 },
        'p' => .{ 0b00000, 0b00000, 0b11110, 0b10001, 0b11110, 0b10000, 0b10000 },
        'r' => .{ 0b00000, 0b00000, 0b10110, 0b11001, 0b10000, 0b10000, 0b10000 },
        's' => .{ 0b00000, 0b00000, 0b01111, 0b10000, 0b01110, 0b00001, 0b11110 },
        't' => .{ 0b01000, 0b01000, 0b11100, 0b01000, 0b01000, 0b01001, 0b00110 },
        'u' => .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b10001, 0b10001, 0b01111 },
        'v' => .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'w' => .{ 0b00000, 0b00000, 0b10001, 0b10101, 0b10101, 0b10101, 0b01010 },
        'x' => .{ 0b00000, 0b00000, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001 },
        'y' => .{ 0b00000, 0b00000, 0b10001, 0b10001, 0b01111, 0b00001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '.' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 },
        ',' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00100, 0b00100, 0b01000 },
        '\'' => .{ 0b00100, 0b00100, 0b01000, 0b00000, 0b00000, 0b00000, 0b00000 },
        0xc2, 0xb7 => .{ 0b00000, 0b00000, 0b00000, 0b00100, 0b00000, 0b00000, 0b00000 },
        else => .{ 0, 0, 0, 0, 0, 0, 0 },
    };
}

fn fillRect(rgb: []u8, w: usize, h: usize, x0: usize, y0: usize, x1: usize, y1: usize, col: [3]u8) void {
    const ye = @min(y1, h);
    const xe = @min(x1, w);
    if (y0 >= ye or x0 >= xe) return;
    for (y0..ye) |y| {
        for (x0..xe) |x| {
            const idx = (y * w + x) * 3;
            rgb[idx] = col[0];
            rgb[idx + 1] = col[1];
            rgb[idx + 2] = col[2];
        }
    }
}

fn setPixel(rgb: []u8, w: usize, h: usize, x: usize, y: usize, col: [3]u8) void {
    if (x >= w or y >= h) return;
    const idx = (y * w + x) * 3;
    rgb[idx] = col[0];
    rgb[idx + 1] = col[1];
    rgb[idx + 2] = col[2];
}

fn blendPixel(rgb: []u8, w: usize, h: usize, x: usize, y: usize, col: [3]u8, alpha: f32) void {
    if (x >= w or y >= h) return;
    const a = std.math.clamp(alpha, 0.0, 1.0);
    const inv = 1.0 - a;
    const idx = (y * w + x) * 3;
    rgb[idx] = clampByte(@as(f32, @floatFromInt(rgb[idx])) * inv + @as(f32, @floatFromInt(col[0])) * a);
    rgb[idx + 1] = clampByte(@as(f32, @floatFromInt(rgb[idx + 1])) * inv + @as(f32, @floatFromInt(col[1])) * a);
    rgb[idx + 2] = clampByte(@as(f32, @floatFromInt(rgb[idx + 2])) * inv + @as(f32, @floatFromInt(col[2])) * a);
}

fn addPixel(rgb: []u8, w: usize, h: usize, x: usize, y: usize, col: [3]u8, scale: f32) void {
    if (x >= w or y >= h) return;
    const idx = (y * w + x) * 3;
    rgb[idx] = clampByte(@as(f32, @floatFromInt(rgb[idx])) + @as(f32, @floatFromInt(col[0])) * scale);
    rgb[idx + 1] = clampByte(@as(f32, @floatFromInt(rgb[idx + 1])) + @as(f32, @floatFromInt(col[1])) * scale);
    rgb[idx + 2] = clampByte(@as(f32, @floatFromInt(rgb[idx + 2])) + @as(f32, @floatFromInt(col[2])) * scale);
}

fn clampByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0.0, 255.0));
}

// ------------------------------------------------------------------- cell --

/// Cell fallback engine for terminals without Kitty graphics.
pub const Engine = struct {
    width: u16 = 0,
    height: u16 = 0,
    frame: u64 = 0,
    seed: u64 = 1,

    pub fn init(_: std.mem.Allocator, seed: u64) Engine {
        return .{ .seed = if (seed == 0) 0x5749_5245_4437 else seed };
    }

    pub fn deinit(self: *Engine) void {
        self.* = undefined;
    }

    pub fn reset(self: *Engine, width: u16, height: u16, seed: u64) !void {
        self.width = width;
        self.height = height;
        self.frame = 0;
        self.seed = if (seed == 0) 0x5749_5245_4437 else seed;
    }

    pub fn resize(self: *Engine, width: u16, height: u16) !void {
        self.width = width;
        self.height = height;
    }

    pub fn tick(self: *Engine) void {
        self.frame +%= 1;
    }

    pub fn draw(self: *const Engine, win: vaxis.Window, mode: effect.DrawMode, opacity: u8) void {
        if (win.width == 0 or win.height == 0 or opacity == 0) return;
        effect.prepare(win, mode);
        win.hideCursor();

        const w: usize = win.width;
        const h: usize = win.height;
        const t: f32 = @as(f32, @floatFromInt(self.frame)) / 30.0;
        const wm = wordmarkState(self.frame);

        // Background midnight-navy fill on full screen, plus crimson shadow static near bottom.
        if (mode == .full_screen) {
            for (0..h) |y| {
                const bg: vaxis.Color = if (y >= h * 4 / 5)
                    .{ .rgb = .{ 0x05, 0x08, 0x10 } }
                else if (y >= h / 2)
                    .{ .rgb = .{ 0x0b, 0x15, 0x26 } }
                else
                    .{ .rgb = .{ 0x07, 0x0e, 0x1b } };
                for (0..w) |x| {
                    win.writeCell(@intCast(x), @intCast(y), .{ .style = .{ .bg = bg } });
                }
            }
        }

        // Utility poles (left + right).
        const pole_left: usize = w * 17 / 100;
        const pole_right: usize = w * 83 / 100;
        const pole_col = effect.scaledColor(.{ 0x2c, 0x45, 0x6b }, opacity);
        for (1..h) |y| {
            if (pole_left < w) effect.writeGlyph(win, @intCast(pole_left), @intCast(y), "┃", pole_col, mode, false, false);
            if (y >= h / 5 and pole_right < w) effect.writeGlyph(win, @intCast(pole_right), @intCast(y), "│", pole_col, mode, false, true);
        }
        // Crossarms.
        for ([_]usize{ h * 18 / 100, h * 28 / 100 }) |ay| {
            if (ay >= h) continue;
            const x0 = pole_left -| 4;
            const x1 = @min(pole_left + 5, w);
            for (x0..x1) |x| {
                const g: []const u8 = if (x == pole_left) "╋" else "━";
                effect.writeGlyph(win, @intCast(x), @intCast(ay), g, pole_col, mode, false, false);
            }
        }

        // Catenary power lines + racing signal pulses.
        const wire_col = effect.scaledColor(.{ 0x3b, 0x64, 0x99 }, opacity);
        const pulse_col = effect.scaledColor(.{ 0x7f, 0xd6, 0xc2 }, opacity);
        for (wires[1..4], 0..) |wire, wi| {
            const sway = @sin(t * 1.1 + wire.phase) * 0.01;
            const raw_p = @mod(@as(f32, @floatFromInt(self.frame)) * wire.pulse_speed + @as(f32, @floatFromInt(wi)) * 0.37, 2.2);
            const pulse_u = if (raw_p < 0.0) raw_p + 2.2 else raw_p;
            for (0..w) |x| {
                const u = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(@max(w - 1, 1)));
                const y_norm = wire.y0 + (wire.y1 - wire.y0) * u + (wire.sag + sway) * 4.0 * u * (1.0 - u);
                const y: usize = @intFromFloat(std.math.clamp(y_norm * @as(f32, @floatFromInt(h)), 0.0, @as(f32, @floatFromInt(h - 1))));
                const near_pulse = @abs(u - pulse_u) < 0.04;
                effect.writeGlyph(
                    win,
                    @intCast(x),
                    @intCast(y),
                    if (near_pulse) "✦" else "─",
                    if (near_pulse) pulse_col else wire_col,
                    mode,
                    near_pulse,
                    !near_pulse,
                );
            }
        }

        // Red shadow static specks near the bottom.
        const red_col = effect.scaledColor(.{ 0xc9, 0x2a, 0x3e }, opacity);
        const ground_y = h * 4 / 5;
        for (ground_y..h) |y| {
            for (0..w) |x| {
                const hv = effect.hash(x *% 73856093 ^ y *% 19349663 ^ (self.frame / 3) *% 83492791 ^ self.seed);
                if (hv % 29 == 0) {
                    effect.writeGlyph(win, @intCast(x), @intCast(y), if ((hv & 1) == 0) "·" else "░", red_col, mode, false, true);
                }
            }
        }

        // Centered `m a r l i n` -> `l a i n` centerpiece + subtitle.
        const center_y: usize = h / 2;
        const letters = [6][]const u8{ "m", "a", "r", "l", "i", "n" };
        const start_slot = [6]f32{ 0.0, 2.0, 4.0, 6.0, 8.0, 10.0 };
        const end_slot = [6]f32{ 0.0, 4.0, 4.0, 2.0, 6.0, 8.0 };
        const origin_x: i32 = @as(i32, @intCast(w / 2)) - 5;
        for (letters, 0..) |ch, idx| {
            const is_mr = (idx == 0 or idx == 2);
            if (is_mr and wm.drop_mr > 0.85) continue;
            const slot = start_slot[idx] + (end_slot[idx] - start_slot[idx]) * wm.lain_blend;
            const cx: i32 = origin_x + @as(i32, @intFromFloat(@round(slot)));
            if (cx < 0 or cx >= @as(i32, @intCast(w))) continue;
            const tint: [3]u8 = if (is_mr and wm.drop_mr > 0.2)
                .{ 0xc9, 0x2a, 0x3e }
            else
                .{ 0xef, 0xe9, 0xde };
            const scaled = effect.scaledColor(tint, if (is_mr) @intFromFloat(@as(f32, @floatFromInt(opacity)) * (1.0 - wm.drop_mr)) else opacity);
            effect.writeGlyph(win, @intCast(cx), @intCast(center_y), ch, scaled, mode, !is_mr, is_mr and wm.drop_mr > 0.4);
        }

        const sub = transmissions[wm.transmission_idx];
        const sub_y = center_y + 2;
        if (sub_y < h and sub.len < w) {
            const sx = (w - sub.len) / 2;
            const sub_col = effect.scaledColor(.{ 0x8b, 0xa8, 0xc8 }, opacity);
            var i: usize = 0;
            var col_i: usize = sx;
            while (i < sub.len and col_i < w) {
                const cp_len = std.unicode.utf8ByteSequenceLength(sub[i]) catch 1;
                const end = @min(i + cp_len, sub.len);
                effect.writeGlyph(win, @intCast(col_i), @intCast(sub_y), sub[i..end], sub_col, mode, false, true);
                i = end;
                col_i += 1;
            }
        }
    }
};
