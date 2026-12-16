//! AetherOS identity marks used by the boot splash and desktop dock.
const image = @import("image.zig");
const media = @import("media.zig");
const canvas = @import("canvas.zig");
const s = @import("../system/state.zig");

const logo_bytes = @embedFile("../assets/aetheros-logo.png");
var logo: ?media.Picture = null;
var spinner_ticks: u8 = 0;
var spinner_frame: usize = 0;

const SpinnerDirection = struct { x: i16, y: i16 };
const spinner_directions = [_]SpinnerDirection{
    .{ .x = 1024, .y = 0 }, .{ .x = 1019, .y = 100 }, .{ .x = 1004, .y = 200 }, .{ .x = 980, .y = 297 },
    .{ .x = 946, .y = 392 }, .{ .x = 903, .y = 483 }, .{ .x = 851, .y = 569 }, .{ .x = 792, .y = 650 },
    .{ .x = 724, .y = 724 }, .{ .x = 650, .y = 792 }, .{ .x = 569, .y = 851 }, .{ .x = 483, .y = 903 },
    .{ .x = 392, .y = 946 }, .{ .x = 297, .y = 980 }, .{ .x = 200, .y = 1004 }, .{ .x = 100, .y = 1019 },
    .{ .x = 0, .y = 1024 }, .{ .x = -100, .y = 1019 }, .{ .x = -200, .y = 1004 }, .{ .x = -297, .y = 980 },
    .{ .x = -392, .y = 946 }, .{ .x = -483, .y = 903 }, .{ .x = -569, .y = 851 }, .{ .x = -650, .y = 792 },
    .{ .x = -724, .y = 724 }, .{ .x = -792, .y = 650 }, .{ .x = -851, .y = 569 }, .{ .x = -903, .y = 483 },
    .{ .x = -946, .y = 392 }, .{ .x = -980, .y = 297 }, .{ .x = -1004, .y = 200 }, .{ .x = -1019, .y = 100 },
    .{ .x = -1024, .y = 0 }, .{ .x = -1019, .y = -100 }, .{ .x = -1004, .y = -200 }, .{ .x = -980, .y = -297 },
    .{ .x = -946, .y = -392 }, .{ .x = -903, .y = -483 }, .{ .x = -851, .y = -569 }, .{ .x = -792, .y = -650 },
    .{ .x = -724, .y = -724 }, .{ .x = -650, .y = -792 }, .{ .x = -569, .y = -851 }, .{ .x = -483, .y = -903 },
    .{ .x = -392, .y = -946 }, .{ .x = -297, .y = -980 }, .{ .x = -200, .y = -1004 }, .{ .x = -100, .y = -1019 },
    .{ .x = 0, .y = -1024 }, .{ .x = 100, .y = -1019 }, .{ .x = 200, .y = -1004 }, .{ .x = 297, .y = -980 },
    .{ .x = 392, .y = -946 }, .{ .x = 483, .y = -903 }, .{ .x = 569, .y = -851 }, .{ .x = 650, .y = -792 },
    .{ .x = 724, .y = -724 }, .{ .x = 792, .y = -650 }, .{ .x = 851, .y = -569 }, .{ .x = 903, .y = -483 },
    .{ .x = 946, .y = -392 }, .{ .x = 980, .y = -297 }, .{ .x = 1004, .y = -200 }, .{ .x = 1019, .y = -100 },
};
const spinner_arc_steps: usize = 18;

fn sampleOnSpinnerArc(x: i64, y: i64, phase: usize) bool {
    const outer_radius: i64 = 23 * 8;
    const inner_radius: i64 = 18 * 8;
    const radius_sq = x * x + y * y;
    const start = spinner_directions[phase % spinner_directions.len];
    const end = spinner_directions[(phase + spinner_arc_steps) % spinner_directions.len];
    const in_arc = radius_sq >= inner_radius * inner_radius and radius_sq <= outer_radius * outer_radius and
        @as(i64, start.x) * y - @as(i64, start.y) * x >= 0 and
        x * @as(i64, end.y) - y * @as(i64, end.x) >= 0;
    if (in_arc) return true;

    const cap_radius: i64 = 3 * 8;
    const start_x = @divTrunc(@as(i64, start.x) * 160, 1024);
    const start_y = @divTrunc(@as(i64, start.y) * 160, 1024);
    const end_x = @divTrunc(@as(i64, end.x) * 160, 1024);
    const end_y = @divTrunc(@as(i64, end.y) * 160, 1024);
    const start_dx = x - start_x;
    const start_dy = y - start_y;
    const end_dx = x - end_x;
    const end_dy = y - end_y;
    return start_dx * start_dx + start_dy * start_dy <= cap_radius * cap_radius or
        end_dx * end_dx + end_dy * end_dy <= cap_radius * cap_radius;
}

fn arcCoverage(dx: i64, dy: i64, phase: usize) u8 {
    var covered: u8 = 0;
    var sy: i64 = 0;
    while (sy < 8) : (sy += 1) {
        var sx: i64 = 0;
        while (sx < 8) : (sx += 1) {
            const sample_x = dx * 8 + sx * 2 - 7;
            const sample_y = dy * 8 + sy * 2 - 7;
            if (sampleOnSpinnerArc(sample_x, sample_y, phase)) covered += 1;
        }
    }
    return covered;
}

pub fn init() void {
    if (logo == null) logo = image.decode(logo_bytes);
}

fn unpack(pixel: u32, size: u8, shift: u8) u8 {
    if (size == 0) return 0;
    const max_value: u32 = (@as(u32, 1) << @intCast(size)) - 1;
    return @intCast((((pixel >> @intCast(shift)) & max_value) * 255 + max_value / 2) / max_value);
}

fn over(source: u8, destination: u8, alpha: u8) u8 {
    const a: u32 = alpha;
    return @intCast((@as(u32, source) * a + @as(u32, destination) * (255 - a) + 127) / 255);
}

/// Draw the logo with colors chosen for the requested background theme.
fn drawLogoForTheme(x: u64, y: u64, size: u64, dark_background: bool) void {
    const picture = logo orelse return;
    if (size == 0 or picture.width == 0 or picture.height == 0) return;
    const width = @min(size, s.fb.width -| x);
    const height = @min(size, s.fb.height -| y);
    if (width == 0 or height == 0) return;
    const source_size: usize = @intCast(size);
    const stride: usize = @intCast(s.fb.pitch / 4);
    for (0..height) |dy| {
        const sy = @min(picture.height - 1, @as(usize, @intCast(dy)) * picture.height / source_size);
        for (0..width) |dx| {
            const sx = @min(picture.width - 1, @as(usize, @intCast(dx)) * picture.width / source_size);
            const source = picture.pixels[sy * picture.width + sx];
            const alpha: u8 = @truncate(source);
            if (alpha == 0) continue;
            const is_mark = (source >> 24) < 80;
            const red: u8 = if (is_mark) (if (dark_background) 229 else 48) else (if (dark_background) 155 else 130);
            const green: u8 = if (is_mark) (if (dark_background) 236 else 60) else (if (dark_background) 180 else 156);
            const blue: u8 = if (is_mark) (if (dark_background) 238 else 66) else (if (dark_background) 190 else 166);
            const index = (@as(usize, @intCast(y + dy)) * stride) + @as(usize, @intCast(x + dx));
            const destination = s.pixels[index];
            s.pixels[index] = canvas.color(
                over(red, unpack(destination, s.fb.red_mask_size, s.fb.red_mask_shift), alpha),
                over(green, unpack(destination, s.fb.green_mask_size, s.fb.green_mask_shift), alpha),
                over(blue, unpack(destination, s.fb.blue_mask_size, s.fb.blue_mask_shift), alpha),
            );
        }
    }
}

pub fn drawLogo(x: u64, y: u64, size: u64) void {
    drawLogoForTheme(x, y, size, s.dark_theme);
}

fn drawSpinnerToBackbuffer(center_x: u64, center_y: u64, phase: usize) void {
    var dy: i64 = -24;
    while (dy <= 24) : (dy += 1) {
        var dx: i64 = -24;
        while (dx <= 24) : (dx += 1) {
            const coverage = arcCoverage(dx, dy, phase);
            if (coverage == 0) continue;
            const pixel_x = @as(i64, @intCast(center_x)) + dx;
            const pixel_y = @as(i64, @intCast(center_y)) + dy;
            if (pixel_x < 0 or pixel_y < 0) continue;
            const intensity: u8 = @intCast((@as(u16, 255) * coverage + 32) / 64);
            canvas.putPixel(@intCast(pixel_x), @intCast(pixel_y), canvas.color(intensity, intensity, intensity));
        }
    }
}

pub fn drawBootSplash() void {
    const background = canvas.color(0, 0, 0);
    canvas.fillRect(0, 0, s.fb.width, s.fb.height, background);
    const logo_size = @min(@as(u64, 160), @min(s.fb.width, s.fb.height) / 3);
    const center_x = s.fb.width / 2;
    const center_y = s.fb.height / 2;
    drawLogoForTheme(center_x -| logo_size / 2, center_y -| 126, logo_size, true);
    drawSpinnerToBackbuffer(center_x, center_y +| 88, spinner_frame);
    canvas.presentFrame();
}

/// The timer draws directly to the firmware framebuffer while boot is in
/// progress, so the logo remains animated even while synchronous drivers start.
pub fn timerTick() void {
    if (!s.boot_splash_visible) return;
    spinner_ticks +%= 1;
    if (spinner_ticks < 2) return;
    spinner_ticks = 0;
    spinner_frame = (spinner_frame + 1) % spinner_directions.len;
    drawHardwareSpinner(spinner_frame);
}

fn drawHardwareSpinner(phase: usize) void {
    const raw = s.fb.address orelse return;
    const pixels: [*]volatile u32 = @ptrCast(@alignCast(raw));
    const stride: usize = @intCast(s.fb.pitch / 4);
    const center_x = s.fb.width / 2;
    const center_y = s.fb.height / 2 +| 88;
    const background = canvas.color(0, 0, 0);
    var row = center_y -| 25;
    while (row < @min(center_y +| 26, s.fb.height)) : (row += 1) {
        var column = center_x -| 25;
        while (column < @min(center_x +| 26, s.fb.width)) : (column += 1) {
            pixels[@as(usize, @intCast(row)) * stride + @as(usize, @intCast(column))] = background;
        }
    }
    var dy: i64 = -24;
    while (dy <= 24) : (dy += 1) {
        var dx: i64 = -24;
        while (dx <= 24) : (dx += 1) {
            const coverage = arcCoverage(dx, dy, phase);
            if (coverage == 0) continue;
            const pixel_x = @as(i64, @intCast(center_x)) + dx;
            const pixel_y = @as(i64, @intCast(center_y)) + dy;
            if (pixel_x < 0 or pixel_y < 0 or pixel_x >= @as(i64, @intCast(s.fb.width)) or pixel_y >= @as(i64, @intCast(s.fb.height))) continue;
            const intensity: u8 = @intCast((@as(u16, 255) * coverage + 32) / 64);
            pixels[@as(usize, @intCast(pixel_y)) * stride + @as(usize, @intCast(pixel_x))] = canvas.color(intensity, intensity, intensity);
        }
    }
}

pub fn finishBootSplash() void {
    s.boot_splash_visible = false;
}
