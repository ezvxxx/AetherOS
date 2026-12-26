const std = @import("std");
const s = @import("../system/state.zig");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");
const ata = @import("../drivers/ata.zig");
const sata = @import("../drivers/sata.zig");
const usb = @import("../drivers/usb.zig");
const fs = @import("../fs/storage.zig");

const Partition = struct { start: u64 = 0, sectors: u64 = 0, kind: u8 = 0 };
const Disk = struct { present: bool = false, parts: [16]Partition = @splat(.{}), gpt: bool = false };
var disks: [3]Disk = @splat(.{});
pub var selected: usize = 0;
var scanned = false;
var page: usize = 0;
fn le32(b: []const u8, i: usize) u32 {
    return @as(u32, b[i]) | (@as(u32, b[i + 1]) << 8) | (@as(u32, b[i + 2]) << 16) | (@as(u32, b[i + 3]) << 24);
}
fn le64(b: []const u8, i: usize) u64 {
    return @as(u64, le32(b, i)) | (@as(u64, le32(b, i + 4)) << 32);
}
fn readGpt(device: u8, disk: *Disk) void {
    var header: [512]u8 = undefined;
    if (!ata.readSector(device, 1, &header) or !std.mem.eql(u8, header[0..8], "EFI PART")) return;
    const table = le64(&header, 72);
    const count = @min(le32(&header, 80), 16);
    const stride = le32(&header, 84);
    if (stride < 128 or stride > 512 or 512 % stride != 0 or table > 0xffff_ffff) return;
    var sector: [512]u8 = undefined;
    for (0..count) |i| {
        const offset = @as(u64, @intCast(i)) * stride;
        if (!ata.readSector(device, table + offset / 512, &sector)) break;
        const off: usize = @intCast(offset % 512);
        var empty = true;
        for (sector[off .. off + 16]) |byte| if (byte != 0) {
            empty = false;
            break;
        };
        if (empty) continue;
        const first = le64(&sector, off + 32);
        const last = le64(&sector, off + 40);
        if (last < first or last == std.math.maxInt(u64)) continue;
        disk.parts[i] = .{ .start = first, .sectors = last - first + 1, .kind = 0xff };
    }
}
pub fn refresh() void {
    disks = @splat(.{});
    for (0..3) |i| {
        if (i == 2 and !usb.storageReady()) continue;
        var sector: [512]u8 = undefined;
        if (!ata.readSector(@intCast(i), 0, &sector)) continue;
        disks[i].present = true;
        if (sector[510] == 0x55 and sector[511] == 0xaa) {
            for (0..4) |j| {
                const off = 446 + j * 16;
                const kind = sector[off + 4];
                if (kind == 0) continue;
                disks[i].parts[j] = .{ .start = le32(&sector, off + 8), .sectors = le32(&sector, off + 12), .kind = kind };
                if (kind == 0xee) disks[i].gpt = true;
            }
            if (disks[i].gpt) {
                disks[i].parts = @splat(.{});
                readGpt(@intCast(i), &disks[i]);
            }
        }
    }
    scanned = true;
}
pub fn reset() void {
    scanned = false;
    page = 0;
}
pub fn click(win: s.Window, x: u64, y: u64) void {
    if (y >= win.h -| 44 and y < win.h) {
        if (x < 120) page -|= 1 else if (x >= 160 and page < 3) {
            page += 1;
        }
        return;
    }
    if (y >= 76 and y < 118) {
        if (x >= 16 and x < 316) {
            selected = @min(@as(usize, 2), @as(usize, @intCast((x - 16) / 100)));
            page = 0;
        }
    } else if (y >= 38 and y < 70 and x >= 16 and x < 140) refresh();
}
pub fn draw(win: s.Window) void {
    if (!scanned) refresh();
    const ink = if (s.dark_theme) canvas.color(240, 240, 244) else canvas.color(30, 32, 38);
    const card = if (s.dark_theme) canvas.color(48, 50, 56) else canvas.color(230, 232, 237);
    const active = if (s.dark_theme) canvas.color(48, 88, 90) else canvas.color(170, 220, 216);
    const x = win.x;
    const y = win.y;
    canvas.fillRoundedRect(x + 16, y + 38, 120, 30, 7, card);
    font.drawTextCentered(x + 16, y + 38, 120, 30, "Refresh", 1, ink);
    for (0..3) |i| {
        const tx = x + 16 + @as(u64, @intCast(i)) * 100;
        canvas.fillRoundedRect(tx, y + 76, 94, 40, 8, if (i == selected) active else card);
        const label = ([_][]const u8{ "Disk 0", "Disk 1", "USB" })[i];
        font.drawTextCentered(tx, y + 76, 94, 40, label, 1, ink);
    }
    if (!disks[selected].present) {
        font.drawText(x + 18, y + 136, "No readable device detected", 1, ink);
        return;
    }
    var buf: [96]u8 = undefined;
    const mounted = fs.mountedDevice() == selected;
    const status = std.fmt.bufPrint(&buf, "{s}  |  {s}", .{ if (disks[selected].gpt) "GPT" else "MBR / raw", if (mounted) @tagName(fs.mountedKind()) else "Not mounted" }) catch "Device detected";
    font.drawText(x + 18, y + 136, status, 1, ink);
    if (selected == 2) {
        const capacity = std.fmt.bufPrint(&buf, "USB capacity: {d} MiB", .{usb.storageCapacityBytes() / 1048576}) catch "USB";
        font.drawText(x + 18, y + 156, capacity, 1, ink);
    } else if (sata.portNumber(@intCast(selected))) |port| {
        const label = std.fmt.bufPrint(&buf, "AHCI port {d}", .{port}) catch "AHCI";
        font.drawText(x + 18, y + 156, label, 1, ink);
    }
    var row: u64 = 0;
    var total: usize = 0;
    for (disks[selected].parts) |part| {
        if (part.sectors != 0) total += 1;
    }
    if (page * 3 >= total) page = 0;
    var ordinal: usize = 0;
    for (disks[selected].parts) |part| {
        if (part.sectors == 0) continue;
        defer ordinal += 1;
        if (ordinal < page * 3 or ordinal >= (page + 1) * 3) continue;
        const yy = y + 192 + row * 46;
        if (yy + 40 > y + win.h -| 44) break;
        canvas.fillRoundedRect(x + 16, yy, win.w -| 32, 40, 8, card);
        const label = std.fmt.bufPrint(&buf, "{s}   LBA {d}   {d} MiB", .{ if (disks[selected].gpt) "GPT partition" else "MBR partition", part.start, part.sectors / 2048 }) catch "Partition";
        font.drawText(x + 26, yy + 13, label, 1, ink);
        row += 1;
    }
    if (total == 0) font.drawText(x + 18, y + 192, "No partition entries found (raw volume possible)", 1, ink);
    if (page > 0) font.drawText(x + 18, y + win.h -| 32, "Previous", 1, ink);
    if ((page + 1) * 3 < total) font.drawText(x + 170, y + win.h -| 32, "Next", 1, ink);
}
