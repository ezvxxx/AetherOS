//! Translucent surface materials composited over whatever is beneath them.
//! Acrylic and mica blur the live framebuffer region (downsampled for speed)
//! and blend a tint over it; cards and sunken fills blend over the screen
//! directly. All shapes support rounded corners and respect the canvas clip.
const std = @import("std");
const s = @import("../System/state.zig");
const canvas = @import("../Graphics/canvas.zig");
const vm = @import("../Memory/vm.zig");

pub const Tone = enum { acrylic, mica, card, card_hover, sunken };

const Tint = struct { r: u8, g: u8, b: u8, alpha: u16 };

fn toneTint(tone: Tone, dark: bool) Tint {
    return switch (tone) {
        .acrylic => if (dark) .{ .r = 0x26, .g = 0x26, .b = 0x2A, .alpha = 184 } else .{ .r = 0xFA, .g = 0xFA, .b = 0xFA, .alpha = 178 },
        .mica => if (dark) .{ .r = 0x20, .g = 0x20, .b = 0x20, .alpha = 219 } else .{ .r = 0xF3, .g = 0xF3, .b = 0xF3, .alpha = 217 },
        .card => if (dark) .{ .r = 255, .g = 255, .b = 255, .alpha = 13 } else .{ .r = 255, .g = 255, .b = 255, .alpha = 178 },
        .card_hover => if (dark) .{ .r = 255, .g = 255, .b = 255, .alpha = 20 } else .{ .r = 255, .g = 255, .b = 255, .alpha = 190 },
        .sunken => if (dark) .{ .r = 0, .g = 0, .b = 0, .alpha = 56 } else .{ .r = 0, .g = 0, .b = 0, .alpha = 20 },
    };
}

fn unpack(pixel: u32, size: u8, shift: u8) u8 {
    if (size == 0) return 0;
    const max_value: u32 = (@as(u32, 1) << @intCast(size)) - 1;
    const value = (pixel >> @intCast(shift)) & max_value;
    return @intCast((value * 255 + max_value / 2) / max_value);
}

fn packRGB(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

fn blendChannel(tint: u8, source: u8, alpha: u16) u8 {
    const inverse: u16 = 255 - alpha;
    return @intCast((@as(u16, tint) * alpha + @as(u16, source) * inverse + 127) / 255);
}

fn roundedContains(px: u64, py: u64, x: u64, y: u64, w: u64, h: u64, radius: u64) bool {
    if (px < x or px >= x + w or py < y or py >= y + h) return false;
    if (radius == 0) return true;
    const right = x + w - 1;
    const bottom = y + h - 1;
    const qx = if (px < x + radius) x + radius - px else if (px > right - radius) px - (right - radius) else 0;
    const qy = if (py < y + radius) y + radius - py else if (py > bottom - radius) py - (bottom - radius) else 0;
    if (qx == 0 or qy == 0) return true;
    return qx * qx + qy * qy <= radius * radius;
}

fn clampRadius(w: u64, h: u64, radius: u64) u64 {
    return @min(radius, @min(w / 2, h / 2));
}

const downscale = 4;
const blur_radius = 2;

const LiveBlur = struct {
    memory: [*]u8,
    pixels: [*]const u32,
    width: usize,
    height: usize,
    pages: usize,
};

/// Blurs the current framebuffer region into a low-resolution buffer.
/// Pixels are packed 0xRRGGBB; the second half of the buffer holds the blur.
fn buildLiveBlur(left: u64, top: u64, right: u64, bottom: u64) ?LiveBlur {
    const lw: usize = @max(1, @as(usize, @intCast((right - left) / downscale)));
    const lh: usize = @max(1, @as(usize, @intCast((bottom - top) / downscale)));
    const count = lw * lh;
    if (count == 0 or count > 256 * 1024) return null;
    const pages = (count * 2 * @sizeOf(u32) + 4095) / 4096;
    const memory = vm.allocatePages(pages) orelse return null;
    const buf: [*]u32 = @ptrCast(@alignCast(memory));
    const src = buf[0..count];
    const dst = buf[count..][0..count];
    const stride: usize = @intCast(s.fb.pitch / 4);

    // Downsample: average each downscale×downscale block of screen pixels.
    for (0..lh) |ly| {
        for (0..lw) |lx| {
            var sums = [_]u32{ 0, 0, 0 };
            var samples: u32 = 0;
            for (0..downscale) |dy| {
                const py: usize = @intCast(@min(bottom - 1, top + @as(u64, @intCast(ly * downscale + dy))));
                for (0..downscale) |dx| {
                    const px: usize = @intCast(@min(right - 1, left + @as(u64, @intCast(lx * downscale + dx))));
                    const pixel = s.pixels[py * stride + px];
                    sums[0] += unpack(pixel, s.fb.red_mask_size, s.fb.red_mask_shift);
                    sums[1] += unpack(pixel, s.fb.green_mask_size, s.fb.green_mask_shift);
                    sums[2] += unpack(pixel, s.fb.blue_mask_size, s.fb.blue_mask_shift);
                    samples += 1;
                }
            }
            src[ly * lw + lx] = packRGB(@intCast(sums[0] / samples), @intCast(sums[1] / samples), @intCast(sums[2] / samples));
        }
    }

    // Square box blur at low resolution, coordinates clamped to the region.
    for (0..lh) |ly| {
        for (0..lw) |lx| {
            var sums = [_]u32{ 0, 0, 0 };
            var samples: u32 = 0;
            var dy: i64 = -blur_radius;
            while (dy <= blur_radius) : (dy += 1) {
                const sy: usize = @intCast(@max(0, @min(@as(i64, @intCast(lh - 1)), @as(i64, @intCast(ly)) + dy)));
                var dx: i64 = -blur_radius;
                while (dx <= blur_radius) : (dx += 1) {
                    const sx: usize = @intCast(@max(0, @min(@as(i64, @intCast(lw - 1)), @as(i64, @intCast(lx)) + dx)));
                    const pixel = src[sy * lw + sx];
                    sums[0] += pixel & 0xff;
                    sums[1] += (pixel >> 8) & 0xff;
                    sums[2] += (pixel >> 16) & 0xff;
                    samples += 1;
                }
            }
            dst[ly * lw + lx] = packRGB(@intCast(sums[0] / samples), @intCast(sums[1] / samples), @intCast(sums[2] / samples));
        }
    }
    return .{ .memory = memory, .pixels = dst.ptr, .width = lw, .height = lh, .pages = pages };
}

/// Fills a rounded rectangle with a translucent material. Acrylic and mica
/// blur the live content beneath; cards and sunken blend over the screen.
pub fn fillSurface(x: u64, y: u64, w: u64, h: u64, radius: u64, tone: Tone, dark: bool) void {
    if (w == 0 or h == 0 or x >= s.fb.width or y >= s.fb.height) return;
    const r = clampRadius(w, h, radius);
    const tint = toneTint(tone, dark);
    const bounds = canvas.clipBounds();
    const left = @max(x, bounds.left);
    const top = @max(y, bounds.top);
    const right = @min(x + w, @min(bounds.right, s.fb.width));
    const bottom = @min(y + h, @min(bounds.bottom, s.fb.height));
    if (left >= right or top >= bottom) return;

    const wants_blur = tone == .acrylic or tone == .mica;
    const blur = if (wants_blur) buildLiveBlur(left, top, right, bottom) else null;
    defer if (blur) |lb| {
        for (0..lb.pages) |i| vm.freePage(@intFromPtr(lb.memory) + @as(u64, @intCast(i)) * 4096);
    };

    const stride: usize = @intCast(s.fb.pitch / 4);
    var py = top;
    while (py < bottom) : (py += 1) {
        var px = left;
        while (px < right) : (px += 1) {
            if (!roundedContains(px, py, x, y, w, h, r)) continue;
            const index = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px));
            const destination = s.pixels[index];
            var sr: u8 = undefined;
            var sg: u8 = undefined;
            var sb: u8 = undefined;
            if (blur) |lb| {
                const lx: usize = @min(lb.width - 1, @as(usize, @intCast((px - left) / downscale)));
                const ly: usize = @min(lb.height - 1, @as(usize, @intCast((py - top) / downscale)));
                const pixel = lb.pixels[ly * lb.width + lx];
                sr = @intCast(pixel & 0xff);
                sg = @intCast((pixel >> 8) & 0xff);
                sb = @intCast((pixel >> 16) & 0xff);
            } else {
                sr = unpack(destination, s.fb.red_mask_size, s.fb.red_mask_shift);
                sg = unpack(destination, s.fb.green_mask_size, s.fb.green_mask_shift);
                sb = unpack(destination, s.fb.blue_mask_size, s.fb.blue_mask_shift);
            }
            s.pixels[index] = canvas.color(
                blendChannel(tint.r, sr, tint.alpha),
                blendChannel(tint.g, sg, tint.alpha),
                blendChannel(tint.b, sb, tint.alpha),
            );
        }
    }
}

/// Draws a 1px subtle stroke ring around a rounded rectangle.
pub fn outline(x: u64, y: u64, w: u64, h: u64, radius: u64, dark: bool) void {
    if (w < 2 or h < 2 or x >= s.fb.width or y >= s.fb.height) return;
    const r = clampRadius(w, h, radius);
    const tick: u8 = if (dark) 255 else 0;
    const alpha: u16 = if (dark) 20 else 15;
    const bounds = canvas.clipBounds();
    const left = @max(x, bounds.left);
    const top = @max(y, bounds.top);
    const right = @min(x + w, @min(bounds.right, s.fb.width));
    const bottom = @min(y + h, @min(bounds.bottom, s.fb.height));
    if (left >= right or top >= bottom) return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    const inner_r = if (r > 0) r - 1 else 0;
    var py = top;
    while (py < bottom) : (py += 1) {
        var px = left;
        while (px < right) : (px += 1) {
            if (!roundedContains(px, py, x, y, w, h, r)) continue;
            if (roundedContains(px, py, x + 1, y + 1, w - 2, h - 2, inner_r)) continue;
            const index = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px));
            const destination = s.pixels[index];
            s.pixels[index] = canvas.color(
                blendChannel(tick, unpack(destination, s.fb.red_mask_size, s.fb.red_mask_shift), alpha),
                blendChannel(tick, unpack(destination, s.fb.green_mask_size, s.fb.green_mask_shift), alpha),
                blendChannel(tick, unpack(destination, s.fb.blue_mask_size, s.fb.blue_mask_shift), alpha),
            );
        }
    }
}
