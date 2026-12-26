const std = @import("std");
const s = @import("../system/state.zig");
const fs = @import("../fs/storage.zig");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");
const packages = @import("package_manager.zig");
pub var selected: usize = 0;
pub var page: usize = 0;
var entries: [64]fs.Entry = undefined;
var count: usize = 0;
var loaded = false;
var confirm_delete = false;
pub const Action = union(enum) { none, run: []const u8, removed, failed };
pub fn refresh() void {
    count = packages.list(&entries);
    loaded = true;
    if (selected >= count) selected = 0;
    if (page * 5 >= count) page = 0;
}
pub fn draw(win: s.Window) void {
    if (!loaded) refresh();
    const ink = if (s.dark_theme) canvas.color(240, 240, 244) else canvas.color(30, 32, 38);
    const card = if (s.dark_theme) canvas.color(48, 50, 56) else canvas.color(230, 232, 237);
    const active = if (s.dark_theme) canvas.color(48, 88, 90) else canvas.color(170, 220, 216);
    const x = win.x;
    const y = win.y;
    font.drawText(x + 18, y + 42, "Package Manager", 2, ink);
    font.drawText(x + 18, y + 68, "Installed .ath applications", 1, ink);
    for (0..5) |row| {
        const i = page * 5 + row;
        if (i >= count) break;
        const yy = y + 92 + @as(u64, @intCast(row)) * 52;
        canvas.fillRoundedRect(x + 16, yy, win.w -| 32, 46, 8, if (i == selected) active else card);
        font.drawText(x + 28, yy + 16, entries[i].name[0..entries[i].name_len], 1, ink);
    }
    if (count == 0) font.drawText(x + 18, y + 110, "No installed packages", 1, ink);
    const by = y + win.h -| 64;
    for ([_][]const u8{ "Run", "Uninstall", "Refresh" }, 0..) |label, i| {
        const xx = x + 16 + @as(u64, @intCast(i)) * 108;
        canvas.fillRoundedRect(xx, by, 100, 36, 8, card);
        font.drawTextCentered(xx, by, 100, 36, label, 1, ink);
    }
    if (confirm_delete) font.drawText(x + 350, by + 12, "Click Uninstall again to confirm", 1, ink);
    if (page > 0) font.drawText(x + 18, by -| 22, "Previous", 1, ink);
    if ((page + 1) * 5 < count) font.drawText(x + 110, by -| 22, "Next", 1, ink);
}
pub fn click(win: s.Window, x: u64, y: u64) Action {
    if (!loaded) refresh();
    if (y >= 92 and y < 352) {
        const i = page * 5 + @as(usize, @intCast((y - 92) / 52));
        if (i < count) {
            selected = i;
            confirm_delete = false;
        }
    }
    if (y >= win.h -| 86 and y < win.h -| 64) {
        if (x < 100) page -|= 1 else if (x >= 100 and x < 180 and (page + 1) * 5 < count) {
            page += 1;
        }
        confirm_delete = false;
        return .none;
    }
    if (y < win.h -| 64 or y >= win.h -| 28) return .none;
    if (x >= 232 and x < 332) {
        refresh();
        confirm_delete = false;
        return .none;
    }
    if (selected >= count) return .none;
    const name = entries[selected].name[0..entries[selected].name_len];
    if (x >= 16 and x < 116) return .{ .run = name };
    if (x >= 124 and x < 224) {
        if (!confirm_delete) {
            confirm_delete = true;
            return .none;
        }
        confirm_delete = false;
        const ok = packages.remove(name);
        refresh();
        return if (ok) .removed else .failed;
    }
    return .none;
}
