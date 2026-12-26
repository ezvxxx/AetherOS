const canvas = @import("canvas.zig");

pub const Icon = enum(usize) { wifi, wifi_off, volume, volume_muted, notification, ethernet, battery };
const side: usize = 64;
const bytes: [7 * side * side * 4]u8 = @embedFile("../assets/system-icons/icons.rgba")[0 .. 7 * side * side * 4].*;

/// Draw the SVG's antialiased coverage using a theme foreground color.
pub fn draw(icon: Icon, x: u64, y: u64, size: u64, color: u32) void {
    if (size == 0) return;
    const offset = @intFromEnum(icon) * side * side * 4;
    for (0..size) |dy| {
        for (0..size) |dx| {
            const sx = @min(side - 1, dx * side / size);
            const sy = @min(side - 1, dy * side / size);
            const alpha = bytes[offset + (sy * side + sx) * 4];
            if (alpha >= 192) {
                canvas.putPixel(x + dx, y + dy, color);
            } else if (alpha != 0) {
                // The canvas alpha helper accepts coverage in the range 0..64.
                canvas.fillRectAlpha(x + dx, y + dy, 1, 1, color, @intCast((@as(u16, alpha) + 3) / 4));
            }
        }
    }
}

