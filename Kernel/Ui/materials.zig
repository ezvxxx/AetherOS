//! Translucent surface materials composited over the cached blurred wallpaper.
//! Acrylic and mica blend a tint over the blur; cards and sunken fills blend
//! over whatever is already on screen. All shapes support rounded corners and
//! respect the active canvas clip.
const std = @import("std");
const s = @import("../System/state.zig");
const canvas = @import("../Graphics/canvas.zig");
const bmp = @import("../Graphics/bmp.zig");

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

/// Fills a rounded rectangle with a translucent material. Acrylic and mica
/// composite over the blurred wallpaper; cards and sunken over the screen.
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

    const blurred = switch (tone) {
        .acrylic, .mica => bmp.blurredCache(),
        else => null,
    };
    const stride: usize = @intCast(s.fb.pitch / 4);
    var py = top;
    while (py < bottom) : (py += 1) {
        var px = left;
        while (px < right) : (px += 1) {
            if (!roundedContains(px, py, x, y, w, h, r)) continue;
            const destination = s.pixels[@as(usize, @intCast(py)) * stride + @as(usize, @intCast(px))];
            const source = if (blurred) |cache|
                (if (px < cache.width and py < cache.height) cache.pixels[@as(usize, @intCast(py)) * cache.width + @as(usize, @intCast(px))] else destination)
            else
                destination;
            const red = blendChannel(tint.r, unpack(source, s.fb.red_mask_size, s.fb.red_mask_shift), tint.alpha);
            const green = blendChannel(tint.g, unpack(source, s.fb.green_mask_size, s.fb.green_mask_shift), tint.alpha);
            const blue = blendChannel(tint.b, unpack(source, s.fb.blue_mask_size, s.fb.blue_mask_shift), tint.alpha);
            s.pixels[@as(usize, @intCast(py)) * stride + @as(usize, @intCast(px))] = canvas.color(red, green, blue);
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
