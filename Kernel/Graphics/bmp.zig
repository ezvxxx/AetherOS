//! Safe decoder and renderer for uncompressed 24-bit and 32-bit BMP images.
const std = @import("std");
const s = @import("../System/state.zig");
const canvas = @import("canvas.zig");
const vm = @import("../Memory/vm.zig");
const fat32 = @import("../Fs/storage.zig");
const wallpaper_image = @import("image.zig");

pub const wallpaper = @embedFile("../Assets/wallpaper.bmp");
const Image = struct { width: usize, height: usize, top_down: bool, bpp: usize, offset: usize, stride: usize };
var wallpaper_cache: ?[*]u32 = null;
var wallpaper_width: usize = 0;
var wallpaper_height: usize = 0;
pub var wallpaper_stretch = false;
var cached_wallpaper_stretch: ?bool = null;
var cached_wallpaper_generation: ?u32 = null;
var blurred_wallpaper: ?[*]u32 = null;
var blurred_width: usize = 0;
var blurred_height: usize = 0;
var blurred_pages: usize = 0;
var blurred_wallpaper_stretch: ?bool = null;
var blurred_generation: u32 = 0;
var loaded_image: ?[*]u8 = null;
var loaded_image_len: usize = 0;
var loaded_image_pages: usize = 0;
var loaded_name: [64]u8 = @splat(0);
var loaded_name_len: usize = 0;
var fit_cache: ?[*]u32 = null;
var fit_cache_pages: usize = 0;
var fit_cache_width: usize = 0;
var fit_cache_height: usize = 0;
var fit_cache_data: usize = 0;
var fit_cache_len: usize = 0;
var fit_cache_cover = false;

fn u16le(data: []const u8, i: usize) u16 { return @as(u16, data[i]) | (@as(u16, data[i + 1]) << 8); }
fn u32le(data: []const u8, i: usize) u32 {
    return @as(u32, data[i]) | (@as(u32, data[i + 1]) << 8) | (@as(u32, data[i + 2]) << 16) | (@as(u32, data[i + 3]) << 24);
}
fn i32le(data: []const u8, i: usize) i32 { return @bitCast(u32le(data, i)); }

pub fn parse(data: []const u8) ?Image {
    if (data.len < 54 or data[0] != 'B' or data[1] != 'M') return null;
    const offset: usize = u32le(data, 10);
    const dib: usize = u32le(data, 14);
    if (dib < 40 or dib > data.len - 14 or offset < 14 + dib or offset > data.len) return null;
    const width_i = i32le(data, 18);
    const height_i = i32le(data, 22);
    if (width_i <= 0 or height_i == 0 or height_i == std.math.minInt(i32) or u16le(data, 26) != 1 or u32le(data, 30) != 0) return null;
    const bits = u16le(data, 28);
    if (bits != 24 and bits != 32) return null;
    const width: usize = @intCast(width_i);
    const abs_height: usize = @intCast(if (height_i < 0) -height_i else height_i);
    const bytes_per_pixel: usize = bits / 8;
    const row_raw = std.math.mul(usize, width, bytes_per_pixel) catch return null;
    const stride = (std.math.add(usize, row_raw, 3) catch return null) & ~@as(usize, 3);
    const pixel_bytes = std.math.mul(usize, stride, abs_height) catch return null;
    if (pixel_bytes > data.len - offset) return null;
    return .{ .width = width, .height = abs_height, .top_down = height_i < 0, .bpp = bytes_per_pixel, .offset = offset, .stride = stride };
}

pub fn loadFromDisk(name: []const u8, directory: u32) bool {
    if (!s.fs_mounted or name.len == 0 or name.len > 63) return false;
    var entries: [32]fat32.Entry = undefined;
    const entry_count = fat32.listDirectory(directory, &entries);
    var size: usize = 0;
    var found = false;
    for (entries[0..entry_count]) |entry| {
        if (entry.name_len != name.len) continue;
        var equal = true;
        for (name, 0..) |ch, i| {
            const a = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
            const b0 = entry.name[i];
            const b = if (b0 >= 'a' and b0 <= 'z') b0 - 32 else b0;
            if (a != b) { equal = false; break; }
        }
        if (equal and (entry.attributes & 0x10) == 0) { size = entry.size; found = true; break; }
    }
    if (!found or size < 54 or size > 32 * 1024 * 1024) return false;
    const pages = (size + 4095) / 4096;
    const buffer = vm.allocatePages(pages) orelse return false;
    const bytes_read = fat32.readFileAt(directory, name, buffer[0..size]) orelse {
        for (0..pages) |i| vm.freePage(@intFromPtr(buffer) + @as(u64, @intCast(i)) * 4096);
        return false;
    };
    if (bytes_read != size or parse(buffer[0..size]) == null) {
        for (0..pages) |i| vm.freePage(@intFromPtr(buffer) + @as(u64, @intCast(i)) * 4096);
        return false;
    }
    if (loaded_image) |old| for (0..loaded_image_pages) |i| vm.freePage(@intFromPtr(old) + @as(u64, @intCast(i)) * 4096);
    loaded_image = buffer;
    loaded_image_len = size;
    loaded_image_pages = pages;
    loaded_name = @splat(0);
    loaded_name_len = name.len;
    @memcpy(loaded_name[0..name.len], name);
    return true;
}

pub fn currentImage() []const u8 { return if (loaded_image) |ptr| ptr[0..loaded_image_len] else wallpaper; }
pub fn currentName() []const u8 { return if (loaded_image != null) loaded_name[0..loaded_name_len] else "wallpaper.bmp"; }

pub fn setWallpaperMode(mode: u8) bool {
    if (mode > 1) return false;
    wallpaper_stretch = mode == 1;
    return true;
}

fn pixel(data: []const u8, image: Image, x: usize, y: usize) u32 {
    const source_y = if (image.top_down) y else image.height - 1 - y;
    const at = image.offset + source_y * image.stride + x * image.bpp;
    return canvas.color(data[at + 2], data[at + 1], data[at]);
}

fn drawPictureWallpaper(cache: [*]u32, width: usize, height: usize, picture: wallpaper_image.Decoded, stretch: bool) void {
    const image_width = picture.width;
    const image_height = picture.height;
    if (image_width == 0 or image_height == 0) return;
    var draw_width = width;
    var draw_height = height;
    var crop_x: usize = 0;
    var crop_y: usize = 0;
    if (!stretch) {
        const scale = @max(@as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(image_width)), @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(image_height)));
        draw_width = @intFromFloat(@as(f64, @floatFromInt(image_width)) * scale);
        draw_height = @intFromFloat(@as(f64, @floatFromInt(image_height)) * scale);
        crop_x = (draw_width -| width) / 2;
        crop_y = (draw_height -| height) / 2;
    }
    const base: [3]u32 = if (s.dark_theme) .{ 18, 20, 24 } else .{ 248, 248, 248 };
    for (0..height) |y| {
        const sy = if (stretch) y * image_height / height else (y + crop_y) * image_height / draw_height;
        for (0..width) |x| {
            const sx = if (stretch) x * image_width / width else (x + crop_x) * image_width / draw_width;
            const source = picture.pixels[@min(image_height - 1, sy) * image_width + @min(image_width - 1, sx)];
            const alpha = source & 0xff;
            const inverse = 255 - alpha;
            const red = (((source >> 24) & 0xff) * alpha + base[0] * inverse + 127) / 255;
            const green = (((source >> 16) & 0xff) * alpha + base[1] * inverse + 127) / 255;
            const blue = (((source >> 8) & 0xff) * alpha + base[2] * inverse + 127) / 255;
            cache[y * width + x] = canvas.color(@intCast(red), @intCast(green), @intCast(blue));
        }
    }
}

/// Draw a centered, aspect-preserving image; `cover` fills the rectangle by cropping.
pub fn drawFit(data: []const u8, x: u64, y: u64, w: u64, h: u64, cover: bool) bool {
    const image = parse(data) orelse return false;
    if (w == 0 or h == 0) return false;
    const width: usize = @intCast(w);
    const height: usize = @intCast(h);
    const pointer = @intFromPtr(data.ptr);
    if (fit_cache == null or fit_cache_width != width or fit_cache_height != height or fit_cache_data != pointer or fit_cache_len != data.len or fit_cache_cover != cover) {
        if (fit_cache) |old| for (0..fit_cache_pages) |i| vm.freePage(@intFromPtr(old) + @as(u64, @intCast(i)) * 4096);
        fit_cache = null;
        fit_cache_pages = 0;
        const count = std.math.mul(usize, width, height) catch return false;
        const bytes = std.math.mul(usize, count, @sizeOf(u32)) catch return false;
        if (bytes > 64 * 1024 * 1024) return false;
        const pages = (bytes + 4095) / 4096;
        const memory = vm.allocatePages(pages) orelse return false;
        const cache: [*]u32 = @ptrCast(@alignCast(memory));
        @memset(cache[0..count], canvas.color(10, 12, 18));
        renderFit(cache, width, height, data, image, cover);
        fit_cache = cache;
        fit_cache_pages = pages;
        fit_cache_width = width;
        fit_cache_height = height;
        fit_cache_data = pointer;
        fit_cache_len = data.len;
        fit_cache_cover = cover;
    }
    const cache = fit_cache orelse return false;
    const stride: usize = @intCast(s.fb.pitch / 4);
    const left: usize = @intCast(x);
    const top: usize = @intCast(y);
    const bounds = canvas.clipBounds();
    const copy_left = @max(left, @as(usize, @intCast(bounds.left)));
    const copy_right = @min(left + width, @as(usize, @intCast(bounds.right)));
    if (copy_left >= copy_right) return true;
    for (0..height) |row| {
        const screen_y = top + row;
        if (screen_y < bounds.top or screen_y >= bounds.bottom) continue;
        const start = screen_y * stride + copy_left;
        const source = row * width + copy_left - left;
        @memcpy(s.pixels[start .. start + copy_right - copy_left], cache[source .. source + copy_right - copy_left]);
    }
    return true;
}

fn renderFit(cache: [*]u32, width: usize, height: usize, data: []const u8, image: Image, cover: bool) void {
    const sx = @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(image.width));
    const sy = @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(image.height));
    const scale = if (cover) @max(sx, sy) else @min(sx, sy);
    const dw: u64 = @max(@as(u64, 1), @as(u64, @intFromFloat(@as(f64, @floatFromInt(image.width)) * scale)));
    const dh: u64 = @max(@as(u64, 1), @as(u64, @intFromFloat(@as(f64, @floatFromInt(image.height)) * scale)));
    const dx = (@as(u64, @intCast(width)) -| dw) / 2;
    const dy = (@as(u64, @intCast(height)) -| dh) / 2;
    const left: u64 = if (cover) 0 else dx;
    const top: u64 = if (cover) 0 else dy;
    const right = @min(@as(u64, @intCast(width)), dx + dw);
    const bottom = @min(@as(u64, @intCast(height)), dy + dh);
    var py = top;
    while (py < bottom) : (py += 1) {
        const iy: usize = @intCast(@min(image.height - 1, ((py -| dy) * image.height) / dh));
        var px = left;
        while (px < right) : (px += 1) {
            const ix: usize = @intCast(@min(image.width - 1, ((px -| dx) * image.width) / dw));
            cache[@as(usize, @intCast(py)) * width + @as(usize, @intCast(px))] = pixel(data, image, ix, iy);
        }
    }
}

/// Decode and scale the built-in BMP once; normal desktop frames only copy rows.
pub fn drawWallpaper() void {
    const w: usize = @intCast(s.fb.width);
    const h: usize = @intCast(s.fb.height);
    if (w == 0 or h == 0 or w > 8192 or h > 8192) return;
    if (wallpaper_cache == null or wallpaper_width != w or wallpaper_height != h) {
        const count = std.math.mul(usize, w, h) catch return;
        const bytes = std.math.mul(usize, count, @sizeOf(u32)) catch return;
        if (bytes > 128 * 1024 * 1024) return;
        const mem = vm.allocatePages((bytes + 4095) / 4096) orelse return;
        const cache: [*]u32 = @ptrCast(@alignCast(mem));
        wallpaper_cache = cache;
        wallpaper_width = w;
        wallpaper_height = h;
        cached_wallpaper_stretch = null;
    }
    const wallpaper_generation = wallpaper_image.desktopWallpaperGeneration();
    if (cached_wallpaper_stretch == null or cached_wallpaper_stretch.? != wallpaper_stretch or cached_wallpaper_generation == null or cached_wallpaper_generation.? != wallpaper_generation) {
        const cache = wallpaper_cache.?;
        if (wallpaper_image.desktopWallpaper() orelse wallpaper_image.defaultDesktopWallpaper()) |chosen| {
            drawPictureWallpaper(cache, w, h, chosen, wallpaper_stretch);
        } else {
            const source = parse(wallpaper) orelse return;
            if (wallpaper_stretch) {
                for (0..h) |py| {
                    const iy = @min(source.height - 1, py * source.height / h);
                    for (0..w) |px| {
                        const ix = @min(source.width - 1, px * source.width / w);
                        cache[py * w + px] = pixel(wallpaper, source, ix, iy);
                    }
                }
            } else {
                const scale = @max(@as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(source.width)), @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(source.height)));
                const dw: usize = @intFromFloat(@as(f64, @floatFromInt(source.width)) * scale);
                const dh: usize = @intFromFloat(@as(f64, @floatFromInt(source.height)) * scale);
                const crop_x = (dw -| w) / 2;
                const crop_y = (dh -| h) / 2;
                for (0..h) |py| {
                    const iy = @min(source.height - 1, ((py + crop_y) * source.height) / dh);
                    for (0..w) |px| {
                        const ix = @min(source.width - 1, ((px + crop_x) * source.width) / dw);
                        cache[py * w + px] = pixel(wallpaper, source, ix, iy);
                    }
                }
            }
        }
        cached_wallpaper_stretch = wallpaper_stretch;
        cached_wallpaper_generation = wallpaper_generation;
    }
    const cache = wallpaper_cache orelse return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    const bounds = canvas.clipBounds();
    const left: usize = @intCast(bounds.left);
    const right: usize = @intCast(bounds.right);
    for (@as(usize, @intCast(bounds.top))..@as(usize, @intCast(bounds.bottom))) |row| {
        @memcpy(s.pixels[row * stride + left .. row * stride + right], cache[row * w + left .. row * w + right]);
    }
}

/// A soft, darkened copy of the current wallpaper for the lock screen.
/// Two full-resolution box passes avoid block artifacts from downsampling.
/// The cache is generated on demand and shared with acrylic surface drawing.
fn ensureBlurredCache() bool {
    const w: usize = @intCast(s.fb.width);
    const h: usize = @intCast(s.fb.height);
    if (w == 0 or h == 0) return false;
    if (blurred_wallpaper == null or blurred_width != w or blurred_height != h or blurred_wallpaper_stretch == null or blurred_wallpaper_stretch.? != wallpaper_stretch or blurred_generation != wallpaper_image.desktopWallpaperGeneration()) {
        // Populate the sharp wallpaper cache without touching the screen,
        // even when the caller has an active clip region.
        const saved = canvas.clipBounds();
        canvas.setClip(0, 0, 0, 0);
        drawWallpaper();
        canvas.setClip(saved.left, saved.top, saved.right -| saved.left, saved.bottom -| saved.top);
        const original = wallpaper_cache orelse return false;
        const count = std.math.mul(usize, w, h) catch return false;
        const bytes = std.math.mul(usize, count, 4) catch return false;
        if (bytes > 128 * 1024 * 1024) return false;
        const pages = (bytes + 4095) / 4096;
        const temp_memory = vm.allocatePages(pages) orelse return false;
        const output_memory = vm.allocatePages(pages) orelse {
            for (0..pages) |i| vm.freePage(@intFromPtr(temp_memory) + @as(u64, @intCast(i)) * 4096);
            return false;
        };
        const temp: [*]u32 = @ptrCast(@alignCast(temp_memory));
        const output: [*]u32 = @ptrCast(@alignCast(output_memory));
        const radius: usize = 12;
        const divisor: u32 = radius * 2 + 1;
        for (0..h) |y| {
            var sums = [_]u32{ 0, 0, 0 };
            for (0..radius * 2 + 1) |i| {
                const x = @min(w - 1, i -| radius);
                const pixel_value = original[y * w + x];
                inline for (0..3) |channel| sums[channel] += (pixel_value >> @as(u5, @intCast(channel * 8))) & 255;
            }
            for (0..w) |x| {
                temp[y * w + x] = (sums[0] / divisor) | ((sums[1] / divisor) << 8) | ((sums[2] / divisor) << 16);
                const leaving = original[y * w + (x -| radius)];
                const entering = original[y * w + @min(w - 1, x + radius + 1)];
                inline for (0..3) |channel| {
                    const shift: u5 = @intCast(channel * 8);
                    sums[channel] = sums[channel] - ((leaving >> shift) & 255) + ((entering >> shift) & 255);
                }
            }
        }
        for (0..w) |x| {
            var sums = [_]u32{ 0, 0, 0 };
            for (0..radius * 2 + 1) |i| {
                const y = @min(h - 1, i -| radius);
                const pixel_value = temp[y * w + x];
                inline for (0..3) |channel| sums[channel] += (pixel_value >> @as(u5, @intCast(channel * 8))) & 255;
            }
            for (0..h) |y| {
                output[y * w + x] = (sums[0] * 155 / (divisor * 255)) |
                    ((sums[1] * 155 / (divisor * 255)) << 8) |
                    ((sums[2] * 155 / (divisor * 255)) << 16);
                const leaving = temp[(y -| radius) * w + x];
                const entering = temp[@min(h - 1, y + radius + 1) * w + x];
                inline for (0..3) |channel| {
                    const shift: u5 = @intCast(channel * 8);
                    sums[channel] = sums[channel] - ((leaving >> shift) & 255) + ((entering >> shift) & 255);
                }
            }
        }
        for (0..pages) |i| vm.freePage(@intFromPtr(temp_memory) + @as(u64, @intCast(i)) * 4096);
        if (blurred_wallpaper) |previous| for (0..blurred_pages) |i| vm.freePage(@intFromPtr(previous) + @as(u64, @intCast(i)) * 4096);
        blurred_wallpaper = output;
        blurred_width = w;
        blurred_height = h;
        blurred_pages = pages;
        blurred_wallpaper_stretch = wallpaper_stretch;
        blurred_generation = wallpaper_image.desktopWallpaperGeneration();
    }
    return blurred_wallpaper != null;
}

/// The cached blurred wallpaper for custom compositing (acrylic surfaces).
/// Pixels are in framebuffer format, row-major, width×height.
pub const BlurCache = struct { pixels: [*]const u32, width: usize, height: usize };

pub fn blurredCache() ?BlurCache {
    if (!ensureBlurredCache()) return null;
    const cache = blurred_wallpaper orelse return null;
    return .{ .pixels = cache, .width = blurred_width, .height = blurred_height };
}

pub fn drawBlurredWallpaper() void {
    if (!ensureBlurredCache()) return;
    const w: usize = @intCast(s.fb.width);
    const h: usize = @intCast(s.fb.height);
    const cache = blurred_wallpaper orelse return;
    const stride: usize = @intCast(s.fb.pitch / 4);
    for (0..h) |row| @memcpy(s.pixels[row * stride .. row * stride + w], cache[row * w .. row * w + w]);
}
