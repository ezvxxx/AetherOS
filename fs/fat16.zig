//! Native read-only FAT16 volume support for IDE and USB block devices.
//! FAT16 is mounted alongside FAT32; writes are intentionally routed only to
//! filesystems with a writable driver.
const ata = @import("../drivers/ata.zig");
pub const Entry = @import("ext2.zig").Entry;

const Volume = struct {
    mounted: bool = false,
    device: u8 = 0,
    start_lba: u32 = 0,
    total_sectors: u32 = 0,
    sectors_per_cluster: u8 = 0,
    fat_start: u32 = 0,
    fat_sectors: u32 = 0,
    root_start: u32 = 0,
    root_sectors: u32 = 0,
    data_start: u32 = 0,
    cluster_count: u32 = 0,
};
var volume = Volume{};
pub const root_handle: u32 = 1;

fn u16le(b: []const u8, i: usize) u16 { return @as(u16, b[i]) | (@as(u16, b[i + 1]) << 8); }
fn u32le(b: []const u8, i: usize) u32 { return @as(u32, b[i]) | (@as(u32, b[i + 1]) << 8) | (@as(u32, b[i + 2]) << 16) | (@as(u32, b[i + 3]) << 24); }
fn equal(a: []const u8, b: []const u8) bool { return a.len == b.len and @import("std").mem.eql(u8, a, b); }

pub fn mountDevice(device: u8) bool {
    volume = .{};
    if (device > 2) return false;
    var sector: [512]u8 = undefined;
    if (!ata.readSector(device, 0, &sector)) return false;
    if (tryMount(device, 0, 0, &sector)) return true;
    if (sector[510] != 0x55 or sector[511] != 0xaa) return false;
    for (0..4) |i| {
        const p = 446 + i * 16;
        const kind = sector[p + 4];
        if (kind != 0x04 and kind != 0x06 and kind != 0x0e and kind != 0x14 and kind != 0x16 and kind != 0x1e) continue;
        const start = u32le(&sector, p + 8);
        const count = u32le(&sector, p + 12);
        if (start == 0 or count == 0 or !ata.readSector(device, start, &sector)) continue;
        if (tryMount(device, start, count, &sector)) return true;
    }
    volume = .{};
    return false;
}

fn tryMount(device: u8, start: u32, partition_sectors: u32, b: *const [512]u8) bool {
    if (b[510] != 0x55 or b[511] != 0xaa or u16le(b, 11) != 512) return false;
    const spc = b[13];
    const reserved = u16le(b, 14);
    const fats = b[16];
    const root_entries = u16le(b, 17);
    const total16 = u16le(b, 19);
    const fat_sectors = u16le(b, 22);
    const total = if (total16 != 0) @as(u32, total16) else u32le(b, 32);
    if (spc == 0 or spc > 128 or (spc & (spc - 1)) != 0 or reserved == 0 or fats == 0 or fats > 2 or root_entries == 0 or fat_sectors == 0 or total == 0) return false;
    if (partition_sectors != 0 and total > partition_sectors) return false;
    const root_secs = (@as(u32, root_entries) * 32 + 511) / 512;
    const root_rel = @as(u32, reserved) + @as(u32, fats) * fat_sectors;
    const data_rel = root_rel + root_secs;
    if (data_rel >= total) return false;
    const clusters = (total - data_rel) / spc;
    // FAT16 is selected by the cluster count, never by the optional text label.
    if (clusters < 4085 or clusters >= 65525) return false;
    volume = .{
        .mounted = true, .device = device, .start_lba = start, .total_sectors = total,
        .sectors_per_cluster = spc, .fat_start = start + reserved, .fat_sectors = fat_sectors,
        .root_start = start + root_rel, .root_sectors = root_secs, .data_start = start + data_rel,
        .cluster_count = clusters,
    };
    return true;
}

pub fn isMounted() bool { return volume.mounted; }
pub fn rootCluster() u32 { return root_handle; }

fn nextCluster(cluster: u32) ?u32 {
    if (!volume.mounted or cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    const byte_off = cluster * 2;
    var sector: [512]u8 = undefined;
    if (!ata.readSector(volume.device, volume.fat_start + byte_off / 512, &sector)) return null;
    const value = u16le(&sector, @intCast(byte_off % 512));
    if (value >= 0xfff8 or value < 2 or value >= volume.cluster_count + 2) return null;
    return value;
}
fn clusterLba(cluster: u32) ?u32 {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    return volume.data_start + (cluster - 2) * volume.sectors_per_cluster;
}
fn shortName(raw: []const u8, entry: *Entry) void {
    var n: usize = 0;
    var end: usize = 8;
    while (end > 0 and raw[end - 1] == ' ') end -= 1;
    for (raw[0..end]) |c| { entry.name[n] = if (n == 0 and c == 5) 0xe5 else @import("std").ascii.toLower(c); n += 1; }
    end = 11;
    while (end > 8 and raw[end - 1] == ' ') end -= 1;
    if (end > 8) {
        entry.name[n] = '.'; n += 1;
        for (raw[8..end]) |c| { entry.name[n] = @import("std").ascii.toLower(c); n += 1; }
    }
    entry.name_len = @intCast(n);
}
fn checksum(short: []const u8) u8 { var sum: u8 = 0; for (short[0..11]) |v| sum = (sum >> 1) +% (sum << 7) +% v; return sum; }
fn captureLfn(s: []const u8, o: usize, units: *[260]u16, sum: *u8) void {
    const ordinal = s[o] & 0x1f;
    if (ordinal == 0 or ordinal > 20) return;
    if ((s[o] & 0x40) != 0) { units.* = @splat(0xffff); sum.* = s[o + 13]; }
    const base = (@as(usize, ordinal) - 1) * 13;
    for (0..5) |i| units[base + i] = u16le(s, o + 1 + i * 2);
    for (0..6) |i| units[base + 5 + i] = u16le(s, o + 14 + i * 2);
    for (0..2) |i| units[base + 11 + i] = u16le(s, o + 28 + i * 2);
}
fn decodeLfn(units: *const [260]u16, expected: u8, short: []const u8, entry: *Entry) bool {
    if (checksum(short) != expected) return false;
    var n: usize = 0;
    for (units) |u| { if (u == 0 or u == 0xffff) break; if (n == entry.name.len) break; entry.name[n] = if (u >= 0x20 and u < 0x7f) @intCast(u) else '?'; n += 1; }
    if (n == 0) return false;
    entry.name_len = @intCast(n);
    return true;
}
fn nameMatch(entry: *const Entry, name: []const u8) bool {
    if (entry.name_len != name.len) return false;
    for (entry.name[0..entry.name_len], name) |a, b| {
        const al = @import("std").ascii.toLower(a);
        const bl = @import("std").ascii.toLower(b);
        if (al != bl) return false;
    }
    return true;
}

pub fn listDirectory(directory: u32, output: []Entry) usize {
    if (!volume.mounted) return 0;
    var count: usize = 0;
    var cluster = directory;
    var visited: u32 = 0;
    var units: [260]u16 = @splat(0xffff);
    var lfn_sum: u8 = 0;
    while (visited <= volume.cluster_count and count < output.len) : (visited += 1) {
        const is_root = directory == root_handle;
        const base = if (is_root) volume.root_start else clusterLba(cluster) orelse break;
        const sectors: u32 = if (is_root) volume.root_sectors else volume.sectors_per_cluster;
        var end = false;
        for (0..sectors) |si| {
            var sec: [512]u8 = undefined;
            if (!ata.readSector(volume.device, base + @as(u32, @intCast(si)), &sec)) return count;
            var off: usize = 0;
            while (off < 512 and count < output.len) : (off += 32) {
                if (sec[off] == 0) { end = true; break; }
                const attr = sec[off + 11];
                if (attr == 0x0f) { captureLfn(&sec, off, &units, &lfn_sum); continue; }
                if (sec[off] == 0xe5 or (attr & 0x08) != 0) { units = @splat(0xffff); continue; }
                if (sec[off] == '.' and (sec[off + 1] == ' ' or sec[off + 1] == '.')) continue;
                var e = Entry{ .size = u32le(&sec, off + 28), .first_cluster = u16le(&sec, off + 26), .attributes = attr };
                if (!decodeLfn(&units, lfn_sum, sec[off ..][0..11], &e)) shortName(sec[off ..][0..11], &e);
                output[count] = e;
                count += 1;
                units = @splat(0xffff);
            }
            if (end) return count;
        }
        if (is_root) break;
        cluster = nextCluster(cluster) orelse break;
    }
    return count;
}
pub fn listRoot(output: []Entry) usize { return listDirectory(root_handle, output); }

pub fn readFileAt(directory: u32, name: []const u8, output: []u8) ?usize {
    var entries: [256]Entry = undefined;
    const count = listDirectory(directory, &entries);
    var found: ?Entry = null;
    for (entries[0..count]) |e| if (nameMatch(&e, name)) { found = e; break; };
    const e = found orelse return null;
    if ((e.attributes & 0x10) != 0) return null;
    const amount = @min(output.len, e.size);
    if (amount == 0) return 0;
    var cluster = e.first_cluster;
    var done: usize = 0;
    var visited: u32 = 0;
    while (done < amount and visited < volume.cluster_count) : (visited += 1) {
        const base = clusterLba(cluster) orelse return null;
        for (0..volume.sectors_per_cluster) |si| {
            if (done >= amount) break;
            var sec: [512]u8 = undefined;
            if (!ata.readSector(volume.device, base + @as(u32, @intCast(si)), &sec)) return null;
            const n = @min(512, amount - done);
            @memcpy(output[done..][0..n], sec[0..n]);
            done += n;
        }
        if (done < amount) cluster = nextCluster(cluster) orelse return null;
    }
    return if (done == amount) done else null;
}
pub fn readFile(name: []const u8, output: []u8) ?usize { return readFileAt(root_handle, name, output); }
pub fn writeFileAt(_: u32, _: []const u8, _: []const u8) bool { return false; }
pub fn deleteFileAt(_: u32, _: []const u8) bool { return false; }
pub fn deleteEntryAt(_: u32, _: []const u8) bool { return false; }
pub fn renameAt(_: u32, _: []const u8, _: []const u8) bool { return false; }
pub fn changeDirectory(dir: u32, name: []const u8) ?u32 {
    if (equal(name, "..")) {
        if (dir == root_handle) return root_handle;
        const first = clusterLba(dir) orelse return null;
        var sec: [512]u8 = undefined;
        if (!ata.readSector(volume.device, first, &sec)) return null;
        var off: usize = 0;
        while (off < 512) : (off += 32) {
            if (sec[off] == 0) break;
            if (sec[off] == '.' and sec[off + 1] == '.' and sec[off + 11] == 0x10) {
                const parent = u16le(&sec, off + 26);
                return if (parent < 2) root_handle else parent;
            }
        }
        return root_handle;
    }
    var entries: [256]Entry = undefined;
    const count = listDirectory(dir, &entries);
    for (entries[0..count]) |e| if ((e.attributes & 0x10) != 0 and nameMatch(&e, name)) return e.first_cluster;
    return null;
}
pub fn makeDirectory(_: u32, _: []const u8) bool { return false; }
