//! Tiny keyboard-controlled dodge game used as an input/animation demo.
const s = @import("../system/state.zig");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");
const gpu = @import("../drivers/virtio_gpu.zig");
const std = @import("std");

var player_x: i32 = 500;
var hazard_x: i32 = 250;
var hazard_y: i32 = 0;
var score: u32 = 0;
var game_over = false;
var last_tick: u64 = 0;
var cube_mode = false;
var cube_angle: f32 = 0;

pub fn reset() void {
    cube_mode = false;
    cube_angle = 0;
    player_x = 500;
    hazard_x = 250;
    hazard_y = 0;
    score = 0;
    game_over = false;
    last_tick = s.uptime();
}

pub fn key(code: u8, extended: bool) void {
    if (!extended and code == 0x2e) { cube_mode = !cube_mode; last_tick = s.uptime(); return; }
    if (cube_mode) return;
    if (game_over and !extended and code == 0x39) {
        reset();
        return;
    }
    if (!extended) return;
    if (code == 0x4b) player_x = @max(60, player_x - 55);
    if (code == 0x4d) player_x = @min(940, player_x + 55);
}

pub fn update() bool {
    if (s.uptime() - last_tick < 3) return false;
    last_tick = s.uptime();
    if (cube_mode) { cube_angle += 0.035; return true; }
    if (game_over) return false;
    hazard_y += 18;
    if (hazard_y >= 920) {
        hazard_y = 0;
        hazard_x = @intCast((score *% 173 +% 97) % 900 + 50);
        score +%= 1;
    }
    if (hazard_y > 790 and hazard_y < 940 and @abs(player_x - hazard_x) < 115) game_over = true;
    return true;
}

pub fn draw(win: s.Window) void {
    if (cube_mode) { drawCube(win); return; }
    const x0 = win.x + 8;
    const y0 = win.y + 38;
    const width = win.w -| 16;
    const height = win.h -| 48;
    const bg = canvas.color(9, 15, 26);
    canvas.fillRect(x0, y0, width, height, bg);
    font.drawText(x0 + 12, y0 + 10, "Arrows: move. C: rotating cube demo.", 1, canvas.color(190, 205, 224));
    font.drawText(x0 + 12, y0 + 28, "Score", 1, canvas.color(103, 211, 255));
    font.drawNumber(x0 + 54, y0 + 28, score, canvas.color(255, 255, 255));
    if (height < 100 or width < 120) return;
    const field_y = y0 + 50;
    const field_h = height -| 62;
    const player_px = x0 + 12 +| (@as(u64, @intCast(player_x)) * (width -| 48)) / 1000;
    const hazard_px = x0 + 12 +| (@as(u64, @intCast(hazard_x)) * (width -| 48)) / 1000;
    const player_y = field_y + field_h -| 20;
    const hazard_py = field_y + (@as(u64, @intCast(hazard_y)) * field_h) / 1000;
    canvas.fillRect(x0 + 8, field_y, width -| 16, field_h, canvas.color(16, 25, 40));
    canvas.fillRect(player_px, player_y, 28, 12, canvas.color(103, 211, 255));
    canvas.fillRect(hazard_px, hazard_py, 30, 16, canvas.color(255, 105, 120));
    if (game_over) {
        canvas.fillRect(x0 + width / 2 -| 90, y0 + height / 2 -| 28, 180, 56, canvas.color(30, 18, 28));
        font.drawText(x0 + width / 2 -| 42, y0 + height / 2 -| 16, "Game over", 1, canvas.color(255, 140, 150));
        font.drawText(x0 + width / 2 -| 72, y0 + height / 2 + 2, "Space to play again", 1, canvas.color(232, 240, 250));
    }
}

const Point = struct { x: f32, y: f32, z: f32 };
const Vertex = struct { x: f32, y: f32, depth: f32 };
const corners = [_]Point{
    .{ .x = -1, .y = -1, .z = -1 }, .{ .x = 1, .y = -1, .z = -1 },
    .{ .x = 1, .y = 1, .z = -1 }, .{ .x = -1, .y = 1, .z = -1 },
    .{ .x = -1, .y = -1, .z = 1 }, .{ .x = 1, .y = -1, .z = 1 },
    .{ .x = 1, .y = 1, .z = 1 }, .{ .x = -1, .y = 1, .z = 1 },
};
const Face = struct { indices: [4]u8, color: [3]u8 };
const faces = [_]Face{
    .{ .indices = .{ 0, 3, 2, 1 }, .color = .{ 87, 183, 244 } },
    .{ .indices = .{ 4, 5, 6, 7 }, .color = .{ 244, 140, 115 } },
    .{ .indices = .{ 0, 4, 7, 3 }, .color = .{ 151, 131, 240 } },
    .{ .indices = .{ 1, 2, 6, 5 }, .color = .{ 118, 216, 161 } },
    .{ .indices = .{ 3, 7, 6, 2 }, .color = .{ 250, 207, 117 } },
    .{ .indices = .{ 0, 1, 5, 4 }, .color = .{ 132, 199, 214 } },
};

fn drawCube(win: s.Window) void {
    const left = win.x + 8;
    const top = win.y + 38;
    const width = win.w -| 16;
    const height = win.h -| 48;
    if (width < 80 or height < 80) return;
    canvas.fillRect(left, top, width, height, canvas.color(14, 20, 31));
    font.drawText(left + 14, top + 12, "3D Cube  |  C: Aether Dodge", 1, canvas.color(230, 237, 246));
    font.drawText(left + 14, top + 28, if (gpu.isActive()) "VirtIO GPU scanout" else "GOP / VESA scanout", 1, canvas.color(149, 168, 191));
    const yaw_s = std.math.sin(cube_angle);
    const yaw_c = std.math.cos(cube_angle);
    const pitch_s = std.math.sin(cube_angle * 0.61);
    const pitch_c = std.math.cos(cube_angle * 0.61);
    const scale: f32 = @floatFromInt(@min(width, height));
    var vertices: [8]Vertex = undefined;
    for (corners, 0..) |point, index| {
        const rx = point.x * yaw_c + point.z * yaw_s;
        const rz = point.z * yaw_c - point.x * yaw_s;
        const ry = point.y * pitch_c - rz * pitch_s;
        const depth = point.y * pitch_s + rz * pitch_c + 4.5;
        vertices[index] = .{
            .x = @as(f32, @floatFromInt(left + width / 2)) + rx * scale * 0.63 / depth,
            .y = @as(f32, @floatFromInt(top + height / 2)) - ry * scale * 0.63 / depth,
            .depth = depth,
        };
    }
    var order = [_]usize{ 0, 1, 2, 3, 4, 5 };
    // Painter order is sufficient for a convex cube: far faces first.
    for (0..faces.len) |i| for (i + 1..faces.len) |j| {
        if (faceDepth(vertices, faces[order[j]]) > faceDepth(vertices, faces[order[i]]))
            std.mem.swap(usize, &order[i], &order[j]);
    };
    for (order) |face_index| {
        const face = faces[face_index];
        const a = vertices[face.indices[0]];
        const b = vertices[face.indices[1]];
        const c = vertices[face.indices[2]];
        const d = vertices[face.indices[3]];
        const shade: f32 = 0.68 + 0.32 * @min(1, @abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / (scale * scale * 0.06));
        const color = canvas.color(@intFromFloat(@as(f32, @floatFromInt(face.color[0])) * shade), @intFromFloat(@as(f32, @floatFromInt(face.color[1])) * shade), @intFromFloat(@as(f32, @floatFromInt(face.color[2])) * shade));
        triangle(a, b, c, color, left, top, width, height);
        triangle(a, c, d, color, left, top, width, height);
    }
}

fn faceDepth(vertices: [8]Vertex, face: Face) f32 {
    var total: f32 = 0;
    for (face.indices) |index| total += vertices[index].depth;
    return total;
}

fn edge(a: Vertex, b: Vertex, x: f32, y: f32) f32 {
    return (x - a.x) * (b.y - a.y) - (y - a.y) * (b.x - a.x);
}

fn triangle(a: Vertex, b: Vertex, c: Vertex, color: u32, left: u64, top: u64, width: u64, height: u64) void {
    const area = edge(a, b, c.x, c.y);
    if (@abs(area) < 0.01) return;
    const min_x = @max(@as(i64, @intCast(left)), @as(i64, @intFromFloat(@floor(@min(a.x, @min(b.x, c.x))))));
    const min_y = @max(@as(i64, @intCast(top)), @as(i64, @intFromFloat(@floor(@min(a.y, @min(b.y, c.y))))));
    const max_x = @min(@as(i64, @intCast(left + width - 1)), @as(i64, @intFromFloat(@ceil(@max(a.x, @max(b.x, c.x))))));
    const max_y = @min(@as(i64, @intCast(top + height - 1)), @as(i64, @intFromFloat(@ceil(@max(a.y, @max(b.y, c.y))))));
    if (min_x > max_x or min_y > max_y) return;
    var y = min_y;
    while (y <= max_y) : (y += 1) {
        var x = min_x;
        while (x <= max_x) : (x += 1) {
            const px: f32 = @as(f32, @floatFromInt(x)) + 0.5;
            const py: f32 = @as(f32, @floatFromInt(y)) + 0.5;
            const w0 = edge(a, b, px, py);
            const w1 = edge(b, c, px, py);
            const w2 = edge(c, a, px, py);
            if ((w0 >= 0 and w1 >= 0 and w2 >= 0) or (w0 <= 0 and w1 <= 0 and w2 <= 0)) canvas.putPixel(@intCast(x), @intCast(y), color);
        }
    }
}
