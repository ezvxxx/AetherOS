const s = @import("../system/state.zig");
const vm = @import("../memory/vm.zig");
const smp = @import("../arch/smp.zig");
const gpu = @import("../drivers/virtio_gpu.zig");
const svg = @import("svg.zig");
const media = @import("media.zig");
var cursor_dark_image: ?media.Picture = null;
var cursor_light_image: ?media.Picture = null;
var cursor_drawn = false;
var cursor_x: u64 = 0;
var cursor_y: u64 = 0;
var cursor_drawn_size: u64 = 34;
pub const Clip = struct { left: u64, top: u64, right: u64, bottom: u64 };
var clip: ?Clip = null;

pub fn setClip(x: u64, y: u64, w: u64, h: u64) void {
    clip = .{ .left = x, .top = y, .right = @min(x +| w, s.fb.width), .bottom = @min(y +| h, s.fb.height) };
}
pub fn clearClip() void { clip = null; }
pub fn clipBounds() Clip { return clip orelse .{ .left = 0, .top = 0, .right = s.fb.width, .bottom = s.fb.height }; }
pub fn inClip(x: u64, y: u64) bool {
    const bounds = clipBounds();
    return x >= bounds.left and x < bounds.right and y >= bounds.top and y < bounds.bottom;
}

/// Allocate an off-screen frame so complex UI drawing is never shown midway.
pub fn initBackbuffer() bool {
    const bytes = s.fb.pitch * s.fb.height;
    if (bytes == 0 or bytes > 128 * 1024 * 1024) return false;
    const pages: usize = @intCast((bytes + 4095) / 4096);
    const memory = vm.allocatePages(pages) orelse return false;
    const aligned: [*]align(4) u8 = @alignCast(memory);
    s.framebuffer_backbuffer = @ptrCast(aligned);
    s.pixels = @ptrCast(aligned);
    s.framebuffer_backbuffer_active = true;
    return true;
}

pub fn hasBackbuffer() bool {
    return s.framebuffer_backbuffer != null;
}

pub fn presentFrame() void {
    const source = s.framebuffer_backbuffer orelse {
        drawMouseCursor();
        return;
    };
    const destination: [*]u32 = @ptrCast(@alignCast(s.fb.address orelse return));
    const pixel_count: usize = @intCast((s.fb.pitch * s.fb.height) / 4);
    smp.copy(@as([*]u8, @ptrCast(destination))[0 .. pixel_count * 4], @as([*]const u8, @ptrCast(source))[0 .. pixel_count * 4]);
    cursor_drawn = false;
    presentCursor();
    gpu.flush(0, 0, s.fb.width, s.fb.height);
}

/// Compare the composed backbuffer with the displayed frame in horizontal
/// bands. One transfer per changed band avoids a full-screen VirtIO upload
/// when a window, notification, or clock occupies only part of the screen.
pub fn presentChangedFrame() void {
    const source = s.framebuffer_backbuffer orelse { presentFrame(); return; };
    const destination: [*]const u32 = @ptrCast(@alignCast(s.fb.address orelse return));
    const stride: usize = @intCast(s.fb.pitch / 4);
    const width: usize = @intCast(s.fb.width);
    const height: usize = @intCast(s.fb.height);
    var top: usize = 0;
    while (top < height) : (top += 32) {
        const bottom = @min(top + 32, height);
        var left = width;
        var right: usize = 0;
        for (top..bottom) |y| {
            const row = y * stride;
            var x: usize = 0;
            while (x < width) : (x += 1) {
                if (source[row + x] != destination[row + x]) {
                    left = @min(left, x);
                    right = @max(right, x + 1);
                }
            }
        }
        if (right > left) presentRegion(@intCast(left), @intCast(top), @intCast(right - left), @intCast(bottom - top));
    }
    if (!cursor_drawn or cursor_x != s.mouse_x or cursor_y != s.mouse_y) presentCursor();
}

pub fn presentRegion(x: u64, y: u64, width: u64, height: u64) void {
    const source = s.framebuffer_backbuffer orelse return;
    const destination: [*]u32 = @ptrCast(@alignCast(s.fb.address orelse return));
    if (x >= s.fb.width or y >= s.fb.height or width == 0 or height == 0) return;
    const right = @min(x +| width, s.fb.width);
    const bottom = @min(y +| height, s.fb.height);
    const stride: usize = @intCast(s.fb.pitch / 4);
    const left_i: usize = @intCast(x);
    const copy_width: usize = @intCast(right - x);
    var row = y;
    while (row < bottom) : (row += 1) {
        const offset = @as(usize, @intCast(row)) * stride + left_i;
        @memcpy(destination[offset .. offset + copy_width], source[offset .. offset + copy_width]);
    }
    if (cursor_drawn and cursor_x < right and cursor_x +| cursor_drawn_size > x and cursor_y < bottom and cursor_y +| cursor_drawn_size > y) {
        cursor_drawn = false;
        presentCursor();
    }
    gpu.flush(x, y, width, height);
}

/// Update only the small cursor rectangle. Pointer motion no longer redraws or
/// copies the entire desktop frame.
pub fn presentCursor() void {
    const source = s.framebuffer_backbuffer orelse {
        drawMouseCursor();
        return;
    };
    const destination: [*]u32 = @ptrCast(@alignCast(s.fb.address orelse return));
    const stride: usize = @intCast(s.fb.pitch / 4);
    if (cursor_drawn) {
        const left = cursor_x;
        const top = cursor_y;
        var row: u64 = top;
        while (row < @min(top +| cursor_drawn_size, s.fb.height)) : (row += 1) {
            var col: u64 = left;
            while (col < @min(left +| cursor_drawn_size, s.fb.width)) : (col += 1) {
                const index = @as(usize, @intCast(row)) * stride + @as(usize, @intCast(col));
                destination[index] = source[index];
            }
        }
        gpu.flush(left, top, cursor_drawn_size, cursor_drawn_size);
    }
    const saved_pixels = s.pixels;
    s.pixels = destination;
    drawMouseCursor();
    s.pixels = saved_pixels;
    cursor_x = s.mouse_x;
    cursor_y = s.mouse_y;
    cursor_drawn_size = cursorSize();
    cursor_drawn = true;
    gpu.flush(cursor_x, cursor_y, cursor_drawn_size, cursor_drawn_size);
}

pub fn component(value: u8, size: u8, shift: u8) u32 {
    if (size == 0) return 0;
    const max_value: u32 = (@as(u32, 1) << @intCast(size)) - 1;
    const scaled = (@as(u32, value) * max_value + 127) / 255;
    return scaled << @intCast(shift);
}

pub fn color(r: u8, g: u8, b: u8) u32 {
    return component(r, s.fb.red_mask_size, s.fb.red_mask_shift) |
        component(g, s.fb.green_mask_size, s.fb.green_mask_shift) |
        component(b, s.fb.blue_mask_size, s.fb.blue_mask_shift);
}

pub fn putPixel(x: u64, y: u64, value: u32) void {
    if (x >= s.fb.width or y >= s.fb.height or !inClip(x, y)) return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    s.pixels[@as(usize, @intCast(y)) * stride + @as(usize, @intCast(x))] = value;
}

pub fn fillRect(x: u64, y: u64, w: u64, h: u64, value: u32) void {
    if (x >= s.fb.width or y >= s.fb.height or w == 0 or h == 0) return;
    const bounds = clipBounds();
    const left = @max(x, bounds.left);
    const top = @max(y, bounds.top);
    const right = @min(x +| w, bounds.right);
    const bottom = @min(y +| h, bounds.bottom);
    if (left >= right or top >= bottom) return;
    const clipped_w = right - left;
    const clipped_h = bottom - top;
    const stride: usize = @intCast(s.fb.pitch / 4);
    const start: usize = @as(usize, @intCast(top)) * stride + @as(usize, @intCast(left));
    const row_width: usize = @intCast(clipped_w);
    var row: u64 = 0;
    while (row < clipped_h) : (row += 1) {
        const row_start = start + @as(usize, @intCast(row)) * stride;
        @memset(s.pixels[row_start .. row_start + row_width], value);
    }
}

fn roundedInset(row: u64, radius: u64) u64 {
    if (radius == 0 or row >= radius) return 0;
    const dy = radius - row;
    const square = radius * radius - dy * dy;
    var extent: u64 = 0;
    while ((extent + 1) * (extent + 1) <= square) : (extent += 1) {}
    return radius - extent;
}

fn blendComponent(source: u32, destination: u32, coverage: u8, size: u8, shift: u8) u32 {
    if (size == 0) return 0;
    const max_value: u32 = (@as(u32, 1) << @intCast(size)) - 1;
    const src = (source >> @intCast(shift)) & max_value;
    const dst = (destination >> @intCast(shift)) & max_value;
    const value = (src * coverage + dst * (64 - coverage) + 32) / 64;
    return value << @intCast(shift);
}

fn blendPixel(x: u64, y: u64, value: u32, coverage: u8) void {
    if (coverage == 0 or x >= s.fb.width or y >= s.fb.height or !inClip(x, y)) return;
    if (coverage >= 64) {
        putPixel(x, y, value);
        return;
    }
    const stride: usize = @intCast(s.fb.pitch / 4);
    const index = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x));
    const destination = s.pixels[index];
    s.pixels[index] = blendComponent(value, destination, coverage, s.fb.red_mask_size, s.fb.red_mask_shift) |
        blendComponent(value, destination, coverage, s.fb.green_mask_size, s.fb.green_mask_shift) |
        blendComponent(value, destination, coverage, s.fb.blue_mask_size, s.fb.blue_mask_shift);
}

fn roundedCornerCoverage(column: u64, row: u64, radius: u64) u8 {
    const sample_offsets = [_]i32{ 1, 3, 5, 7, 9, 11, 13, 15 };
    const radius16: i64 = @intCast(radius * 16);
    const radius_sq = radius16 * radius16;
    var covered: u8 = 0;
    for (sample_offsets) |oy| for (sample_offsets) |ox| {
        const px: i64 = @intCast(column * 16 + @as(u64, @intCast(ox)));
        const py: i64 = @intCast(row * 16 + @as(u64, @intCast(oy)));
        const dx = radius16 - px;
        const dy = radius16 - py;
        if (dx * dx + dy * dy <= radius_sq) covered += 1;
    };
    return covered;
}

/// Fill a rounded rectangle with 8x supersampled corner coverage.
pub fn fillRoundedRect(x: u64, y: u64, w: u64, h: u64, radius: u64, value: u32) void {
    if (w == 0 or h == 0) return;
    const r = @min(radius, @min(w / 2, h / 2));
    if (r == 0) {
        fillRect(x, y, w, h, value);
        return;
    }
    var row: u64 = 0;
    while (row < h) : (row += 1) {
        if (row >= r and row < h -| r) {
            fillRect(x, y + row, w, 1, value);
            continue;
        }
        if (w > r * 2) fillRect(x + r, y + row, w - r * 2, 1, value);
        const corner_row = if (row < r) row else h - 1 - row;
        var column: u64 = 0;
        while (column < r) : (column += 1) {
            const coverage = roundedCornerCoverage(column, corner_row, r);
            blendPixel(x + column, y + row, value, coverage);
            blendPixel(x + w - 1 - column, y + row, value, coverage);
        }
    }
}

/// Blend a translucent rounded panel over the current framebuffer.
/// Coverage is 0..64 to match the antialiased rasterizer.
pub fn fillRoundedRectAlpha(x: u64, y: u64, w: u64, h: u64, radius: u64, value: u32, opacity: u8) void {
    if (w == 0 or h == 0 or opacity == 0) return;
    const alpha = @min(opacity, 64);
    const r = @min(radius, @min(w / 2, h / 2));
    const bounds = clipBounds();
    const left = @max(x, bounds.left);
    const top = @max(y, bounds.top);
    const right = @min(x +| w, bounds.right);
    const bottom = @min(y +| h, bounds.bottom);
    if (left >= right or top >= bottom) return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    var py = top;
    while (py < bottom) : (py += 1) {
        const row = py - y;
        const corner_row = if (row < r) row else if (row >= h -| r) h - 1 - row else r;
        var px = left;
        while (px < right) : (px += 1) {
            const col = px - x;
            const edge: u8 = if (r == 0) 64 else if (col < r and row < r) roundedCornerCoverage(col, corner_row, r) else if (col >= w -| r and row < r) roundedCornerCoverage(w - 1 - col, corner_row, r) else if (col < r and row >= h -| r) roundedCornerCoverage(col, corner_row, r) else if (col >= w -| r and row >= h -| r) roundedCornerCoverage(w - 1 - col, corner_row, r) else 64;
            const coverage: u8 = @intCast((@as(u16, edge) * alpha + 32) / 64);
            const index = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px));
            const destination = s.pixels[index];
            s.pixels[index] = blendComponent(value, destination, coverage, s.fb.red_mask_size, s.fb.red_mask_shift) |
                blendComponent(value, destination, coverage, s.fb.green_mask_size, s.fb.green_mask_shift) |
                blendComponent(value, destination, coverage, s.fb.blue_mask_size, s.fb.blue_mask_shift);
        }
    }
}

pub fn fillRoundedTopRectAlpha(x: u64, y: u64, w: u64, h: u64, radius: u64, value: u32, opacity: u8) void {
    if (w == 0 or h == 0 or opacity == 0) return;
    const alpha = @min(opacity, 64);
    const r = @min(radius, @min(w / 2, h));
    const bounds = clipBounds();
    const left = @max(x, bounds.left);
    const top = @max(y, bounds.top);
    const right = @min(x +| w, bounds.right);
    const bottom = @min(y +| h, bounds.bottom);
    if (left >= right or top >= bottom) return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    var py = top;
    while (py < bottom) : (py += 1) {
        const row = py - y;
        var px = left;
        while (px < right) : (px += 1) {
            const col = px - x;
            const edge: u8 = if (r != 0 and row < r and col < r) roundedCornerCoverage(col, row, r) else if (r != 0 and row < r and col >= w -| r) roundedCornerCoverage(w - 1 - col, row, r) else 64;
            const coverage: u8 = @intCast((@as(u16, edge) * alpha + 32) / 64);
            const index = @as(usize, @intCast(py)) * stride + @as(usize, @intCast(px));
            const destination = s.pixels[index];
            s.pixels[index] = blendComponent(value, destination, coverage, s.fb.red_mask_size, s.fb.red_mask_shift) |
                blendComponent(value, destination, coverage, s.fb.green_mask_size, s.fb.green_mask_shift) |
                blendComponent(value, destination, coverage, s.fb.blue_mask_size, s.fb.blue_mask_shift);
        }
    }
}

/// Fill a title strip with antialiased top corners and square bottom corners.
pub fn fillRoundedTopRect(x: u64, y: u64, w: u64, h: u64, radius: u64, value: u32) void {
    if (w == 0 or h == 0) return;
    const r = @min(radius, @min(w / 2, h));
    if (r == 0) {
        fillRect(x, y, w, h, value);
        return;
    }
    var row: u64 = 0;
    while (row < h) : (row += 1) {
        if (row >= r) {
            fillRect(x, y + row, w, 1, value);
            continue;
        }
        if (w > r * 2) fillRect(x + r, y + row, w - r * 2, 1, value);
        var column: u64 = 0;
        while (column < r) : (column += 1) {
            const coverage = roundedCornerCoverage(column, row, r);
            blendPixel(x + column, y + row, value, coverage);
            blendPixel(x + w - 1 - column, y + row, value, coverage);
        }
    }
}

pub fn drawMouseCursor() void {
    if (drawSvgCursor()) return;
    const size = cursorSize();
    const outline = if (s.dark_theme) color(255, 255, 255) else color(0, 0, 0);
    const fill = if (s.dark_theme) color(0, 0, 0) else color(255, 255, 255);
    var y: u64 = 0;
    while (y < size) : (y += 1) {
        var x: u64 = 0;
        while (x < size) : (x += 1) {
            const outline_coverage = cursorPolygonCoverage(&cursor_outline, x, y);
            if (outline_coverage != 0) blendPixel(s.mouse_x +| x, s.mouse_y +| y, outline, outline_coverage);
        }
    }
    y = 0;
    while (y < size) : (y += 1) {
        var x: u64 = 0;
        while (x < size) : (x += 1) {
            const fill_coverage = cursorPolygonCoverage(&cursor_fill, x, y);
            if (fill_coverage != 0) blendPixel(s.mouse_x +| x, s.mouse_y +| y, fill, fill_coverage);
        }
    }
}

fn drawSvgCursor() bool {
    if (s.dark_theme) {
        if (cursor_dark_image == null) cursor_dark_image = svg.rasterize(@embedFile("../assets/cursor.svg"));
    } else {
        if (cursor_light_image == null) cursor_light_image = svg.rasterize(@embedFile("../assets/cursor-light.svg"));
    }
    const picture = (if (s.dark_theme) cursor_dark_image else cursor_light_image) orelse return false;
    const output_size: usize = @intCast(cursorSize());
    if (picture.width < output_size or picture.height < output_size) return false;
    var y: usize = 0;
    while (y < output_size) : (y += 1) {
        const source_y0 = y * picture.height / output_size;
        const source_y1 = (y + 1) * picture.height / output_size;
        var x: usize = 0;
        while (x < output_size) : (x += 1) {
            const source_x0 = x * picture.width / output_size;
            const source_x1 = (x + 1) * picture.width / output_size;
            var alpha_sum: u32 = 0;
            var red_sum: u32 = 0;
            var green_sum: u32 = 0;
            var blue_sum: u32 = 0;
            var sample_count: u32 = 0;
            var sy = source_y0;
            while (sy < source_y1) : (sy += 1) {
                var sx = source_x0;
                while (sx < source_x1) : (sx += 1) {
                    const pixel = picture.pixels[sy * picture.width + sx];
                    const alpha = pixel & 0xff;
                    alpha_sum += alpha;
                    red_sum += ((pixel >> 24) & 0xff) * alpha;
                    green_sum += ((pixel >> 16) & 0xff) * alpha;
                    blue_sum += ((pixel >> 8) & 0xff) * alpha;
                    sample_count += 1;
                }
            }
            if (alpha_sum == 0) continue;
            const alpha: u8 = @intCast((alpha_sum + sample_count / 2) / sample_count);
            const red: u8 = @intCast(@min(255, (red_sum + alpha_sum / 2) / alpha_sum));
            const green: u8 = @intCast(@min(255, (green_sum + alpha_sum / 2) / alpha_sum));
            const blue: u8 = @intCast(@min(255, (blue_sum + alpha_sum / 2) / alpha_sum));
            const invert: u8 = if (s.dark_theme) 0 else 255;
            const cursor_color = color(red ^ invert, green ^ invert, blue ^ invert);
            const coverage: u8 = @intCast((@as(u32, alpha) * 64 + 127) / 255);
            blendPixel(s.mouse_x +| x, s.mouse_y +| y, cursor_color, coverage);
        }
    }
    return true;
}

fn cursorSize() u64 {
    return switch (s.cursor_size) {
        29, 34, 39 => s.cursor_size,
        else => 34,
    };
}
const CursorPoint = [2]i16;
// Cursor geometry is stored in 1/16-pixel coordinates, then rasterized with
// 8x supersampling to keep the black outline and white interior smooth.
const cursor_outline = [_]CursorPoint{
    .{ 17, 10 }, .{ 29, 8 }, .{ 328, 85 }, .{ 342, 93 },
    .{ 346, 105 }, .{ 341, 117 }, .{ 328, 126 },
    .{ 192, 177 }, .{ 180, 187 }, .{ 172, 201 },
    .{ 117, 360 }, .{ 108, 374 }, .{ 95, 378 },
    .{ 82, 373 }, .{ 74, 360 }, .{ 8, 35 }, .{ 9, 20 },
};
const cursor_fill = [_]CursorPoint{
    .{ 40, 40 }, .{ 302, 107 }, .{ 178, 153 },
    .{ 159, 168 }, .{ 149, 188 }, .{ 98, 337 },
};

fn cursorPointInPolygon(polygon: []const CursorPoint, x: i64, y: i64) bool {
    var inside = false;
    var previous = polygon.len - 1;
    for (polygon, 0..) |point, current| {
        const xi: i64 = point[0];
        const yi: i64 = point[1];
        const xj: i64 = polygon[previous][0];
        const yj: i64 = polygon[previous][1];
        if ((yi > y) != (yj > y)) {
            const intersection = xi + @divTrunc((xj - xi) * (y - yi), yj - yi);
            if (x < intersection) inside = !inside;
        }
        previous = current;
    }
    return inside;
}

fn cursorPolygonCoverage(polygon: []const CursorPoint, pixel_x: u64, pixel_y: u64) u8 {
    var covered: u8 = 0;
    var sample_y: i64 = 0;
    while (sample_y < 8) : (sample_y += 1) {
        var sample_x: i64 = 0;
        while (sample_x < 8) : (sample_x += 1) {
            const x = @as(i64, @intCast(pixel_x)) * 16 + sample_x * 2 + 1;
            const y = @as(i64, @intCast(pixel_y)) * 16 + sample_y * 2 + 1;
            if (cursorPointInPolygon(polygon, x, y)) covered += 1;
        }
    }
    return covered;
}
