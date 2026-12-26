const s = @import("../system/state.zig");
const std = @import("std");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");

pub const capacity = 16;
pub const Item = struct { data: [2048]u8 = @splat(0), len: usize = 0, pinned: bool = false };
var items: [capacity]Item = @splat(.{});
var used: usize = 0;
pub var selected: usize = 0;
pub var page: usize = 0;
pub fn count() usize {
    return used;
}
pub fn get(i: usize) ?Item {
    return if (i < used) items[i] else null;
}
pub fn record(data: []const u8) void {
    if (data.len == 0) return;
    var item = Item{ .len = @min(data.len, 2048) };
    @memcpy(item.data[0..item.len], data[0..item.len]);
    for (items[0..used], 0..) |old, i| {
        if (std.mem.eql(u8, old.data[0..old.len], item.data[0..item.len])) {
            item.pinned = old.pinned;
            var j = i;
            while (j > 0) : (j -= 1) items[j] = items[j - 1];
            items[0] = item;
            selected = 0;
            page = 0;
            return;
        }
    }
    var pos = used;
    if (used == capacity) {
        while (pos > 0 and items[pos - 1].pinned) pos -= 1;
        if (pos == 0) return;
        pos -= 1;
    } else used += 1;
    while (pos > 0) : (pos -= 1) items[pos] = items[pos - 1];
    items[0] = item;
    selected = 0;
    page = 0;
}
pub fn choose(i: usize) void {
    const item = get(i) orelse return;
    s.clipboard_len = item.len;
    @memcpy(s.clipboard[0..item.len], item.data[0..item.len]);
    selected = i;
}
pub fn pin(i: usize) void {
    if (i < used) items[i].pinned = !items[i].pinned;
}
pub fn remove(i: usize) void {
    if (i >= used) return;
    var j = i;
    while (j + 1 < used) : (j += 1) items[j] = items[j + 1];
    used -= 1;
    items[used] = .{};
    selected = 0;
    page = 0;
}
pub fn draw(win: s.Window) void {
    const ink = if (s.dark_theme) canvas.color(240, 240, 244) else canvas.color(30, 32, 38);
    const card = if (s.dark_theme) canvas.color(48, 50, 56) else canvas.color(230, 232, 237);
    const x = win.x;
    const y = win.y;
    font.drawText(x + 18, y + 42, "Clipboard history", 2, ink);
    font.drawText(x + 18, y + 68, "Select an item to copy it back", 1, ink);
    for (0..4) |row| {
        const i = page * 4 + row;
        const item = get(i) orelse break;
        const yy = y + 90 + @as(u64, @intCast(row)) * 64;
        canvas.fillRoundedRect(x + 16, yy, win.w -| 32, 56, 8, card);
        font.drawText(x + 26, yy + 10, item.data[0..@min(item.len, 60)], 1, ink);
        font.drawText(x + 26, yy + 29, if (item.pinned) "Pinned" else "Text", 1, ink);
        font.drawText(x + win.w -| 130, yy + 29, "Pin", 1, ink);
        font.drawText(x + win.w -| 70, yy + 29, "Delete", 1, ink);
    }
    if (used == 0) font.drawText(x + 18, y + 110, "No copied text yet", 1, ink);
    if (page > 0) font.drawText(x + 18, y + win.h -| 24, "Previous", 1, ink);
    if ((page + 1) * 4 < used) font.drawText(x + win.w -| 56, y + win.h -| 24, "Next", 1, ink);
}
pub fn click(win: s.Window, x: u64, y: u64) void {
    if (y >= win.h -| 32) {
        if (x < win.w / 2) page -|= 1 else if ((page + 1) * 4 < used) {
            page += 1;
        }
        return;
    }
    if (y < 90 or y >= 346) return;
    const i = page * 4 + @as(usize, @intCast((y - 90) / 64));
    if (x >= win.w -| 70) remove(i) else if (x >= win.w -| 130) pin(i) else choose(i);
}
