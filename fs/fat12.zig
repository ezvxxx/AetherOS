//! Native FAT12 directory, long-name, and read/write support over ATA sectors.
const ata = @import("../drivers/ata.zig");
const std = @import("std");
pub const Entry = @import("ext2.zig").Entry;

const Volume = struct {
    mounted: bool = false,
    device: u8 = 0,
    start_lba: u32 = 0,
    total_sectors: u32 = 0,
    sectors_per_cluster: u8 = 0,
    fat_count: u8 = 0,
    fat_start: u32 = 0,
    fat_sectors: u32 = 0,
    root_start: u32 = 0,
    root_sectors: u32 = 0,
    data_start: u32 = 0,
    cluster_count: u32 = 0,
    next_free_hint: u32 = 2,
};
var volume = Volume{};
pub const root_handle: u32 = 1;

fn u16le(b: []const u8, i: usize) u16 { return @as(u16, b[i]) | (@as(u16, b[i + 1]) << 8); }
fn u32le(b: []const u8, i: usize) u32 { return @as(u32, b[i]) | (@as(u32, b[i + 1]) << 8) | (@as(u32, b[i + 2]) << 16) | (@as(u32, b[i + 3]) << 24); }
fn put16(b: []u8, i: usize, v: u16) void { b[i] = @truncate(v); b[i + 1] = @truncate(v >> 8); }
fn put32(b: []u8, i: usize, v: u32) void { b[i] = @truncate(v); b[i + 1] = @truncate(v >> 8); b[i + 2] = @truncate(v >> 16); b[i + 3] = @truncate(v >> 24); }
fn equal(a: []const u8, b: []const u8) bool { return a.len == b.len and std.mem.eql(u8, a, b); }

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
        if (kind != 0x01 and kind != 0x11) continue;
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
    // FAT12 is selected by its standards-defined cluster-count range.
    if (clusters == 0 or clusters >= 4085) return false;
    const required_fat_bytes = ((clusters + 2) * 3 + 1) / 2;
    if (@as(u32, fat_sectors) * 512 < required_fat_bytes) return false;
    volume = .{
        .mounted = true, .device = device, .start_lba = start, .total_sectors = total,
        .sectors_per_cluster = spc, .fat_count = fats, .fat_start = start + reserved, .fat_sectors = fat_sectors,
        .root_start = start + root_rel, .root_sectors = root_secs, .data_start = start + data_rel,
        .cluster_count = clusters,
    };
    return true;
}

pub fn isMounted() bool { return volume.mounted; }
pub fn rootCluster() u32 { return root_handle; }

fn fatValue(cluster: u32) ?u16 {
    if (!volume.mounted or cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    const byte_off = cluster + cluster / 2;
    var first: [512]u8 = undefined;
    if (!ata.readSector(volume.device, volume.fat_start + byte_off / 512, &first)) return null;
    const offset: usize = @intCast(byte_off % 512);
    const low = first[offset];
    var high: u8 = undefined;
    if (offset == 511) {
        var second: [512]u8 = undefined;
        if (!ata.readSector(volume.device, volume.fat_start + byte_off / 512 + 1, &second)) return null;
        high = second[0];
    } else high = first[offset + 1];
    const value: u16 = if ((cluster & 1) == 0) @as(u16, low) | (@as(u16, high & 0x0f) << 8) else @as(u16, low >> 4) | (@as(u16, high) << 4);
    return value;
}
fn nextCluster(cluster: u32) ?u32 {
    const value = fatValue(cluster) orelse return null;
    if (value >= 0x0ff8 or value < 2 or @as(u32, value) >= volume.cluster_count + 2) return null;
    return value;
}
fn setFatEntry(cluster: u32, value: u16) bool {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return false;
    const byte_off = cluster + cluster / 2;
    for (0..volume.fat_count) |copy| {
        const fat_base = volume.fat_start + @as(u32, @intCast(copy)) * volume.fat_sectors;
        const lba = fat_base + byte_off / 512;
        const offset: usize = @intCast(byte_off % 512);
        var first: [512]u8 = undefined;
        if (!ata.readSector(volume.device, lba, &first)) return false;
        var second: [512]u8 = undefined;
        const crosses = offset == 511;
        if (crosses) {
            if (!ata.readSector(volume.device, lba + 1, &second)) return false;
        }
        const old_low = first[offset];
        const old_high = if (crosses) second[0] else first[offset + 1];
        const v = value & 0x0fff;
        if ((cluster & 1) == 0) {
            first[offset] = @truncate(v);
            if (crosses) second[0] = (old_high & 0xf0) | @as(u8, @truncate(v >> 8)) else first[offset + 1] = (old_high & 0xf0) | @as(u8, @truncate(v >> 8));
        } else {
            first[offset] = (old_low & 0x0f) | @as(u8, @truncate(v << 4));
            if (crosses) second[0] = @truncate(v >> 4) else first[offset + 1] = @truncate(v >> 4);
        }
        if (!ata.writeSector(volume.device, lba, &first)) return false;
        if (crosses and !ata.writeSector(volume.device, lba + 1, &second)) return false;
    }
    return true;
}
fn clusterLba(cluster: u32) ?u32 {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    return volume.data_start + (cluster - 2) * volume.sectors_per_cluster;
}
fn shortName(raw: []const u8, entry: *Entry) void {
    var n: usize = 0;
    var end: usize = 8;
    while (end > 0 and raw[end - 1] == ' ') end -= 1;
    for (raw[0..end]) |c| { entry.name[n] = if (n == 0 and c == 5) 0xe5 else std.ascii.toLower(c); n += 1; }
    end = 11;
    while (end > 8 and raw[end - 1] == ' ') end -= 1;
    if (end > 8) {
        entry.name[n] = '.'; n += 1;
        for (raw[8..end]) |c| { entry.name[n] = std.ascii.toLower(c); n += 1; }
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
        const al = std.ascii.toLower(a);
        const bl = std.ascii.toLower(b);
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
const Slot = struct { lba: u32, offset: usize };
const Found = struct { entry: Entry, lba: u32, offset: usize, short: [11]u8, long_slots: [20]Slot = undefined, long_count: usize = 0 };

fn findRecord(directory: u32, name: []const u8) ?Found {
    if (!volume.mounted) return null;
    var cluster = directory;
    var visited: u32 = 0;
    var units: [260]u16 = @splat(0xffff);
    var lfn_sum: u8 = 0;
    var pending: [20]Slot = undefined;
    var pending_count: usize = 0;
    while (visited <= volume.cluster_count) : (visited += 1) {
        const root = directory == root_handle;
        const base = if (root) volume.root_start else clusterLba(cluster) orelse return null;
        const sectors: u32 = if (root) volume.root_sectors else volume.sectors_per_cluster;
        for (0..sectors) |si| {
            const lba = base + @as(u32, @intCast(si));
            var sec: [512]u8 = undefined;
            if (!ata.readSector(volume.device, lba, &sec)) return null;
            var off: usize = 0;
            while (off < 512) : (off += 32) {
                if (sec[off] == 0) return null;
                const attr = sec[off + 11];
                if (attr == 0x0f) {
                    captureLfn(&sec, off, &units, &lfn_sum);
                    if (pending_count < pending.len) { pending[pending_count] = .{ .lba = lba, .offset = off }; pending_count += 1; }
                    continue;
                }
                if (sec[off] == 0xe5 or (attr & 0x08) != 0) { units = @splat(0xffff); pending_count = 0; continue; }
                var entry = Entry{ .size = u32le(&sec, off + 28), .first_cluster = u16le(&sec, off + 26), .attributes = attr };
                if (!decodeLfn(&units, lfn_sum, sec[off ..][0..11], &entry)) shortName(sec[off ..][0..11], &entry);
                units = @splat(0xffff);
                if (nameMatch(&entry, name)) {
                    var result = Found{ .entry = entry, .lba = lba, .offset = off, .short = sec[off ..][0..11].*, .long_count = pending_count };
                    @memcpy(result.long_slots[0..pending_count], pending[0..pending_count]);
                    return result;
                }
                pending_count = 0;
            }
        }
        if (root) return null;
        cluster = nextCluster(cluster) orelse return null;
    }
    return null;
}

fn findFreeSlots(directory: u32, needed: usize, slots: []Slot) bool {
    if (needed == 0 or needed > slots.len) return false;
    var cluster = directory;
    var visited: u32 = 0;
    var found: usize = 0;
    while (visited <= volume.cluster_count) : (visited += 1) {
        const root = directory == root_handle;
        const base = if (root) volume.root_start else clusterLba(cluster) orelse return false;
        const sectors: u32 = if (root) volume.root_sectors else volume.sectors_per_cluster;
        for (0..sectors) |si| {
            const lba = base + @as(u32, @intCast(si));
            var sec: [512]u8 = undefined;
            if (!ata.readSector(volume.device, lba, &sec)) return false;
            var off: usize = 0;
            while (off < 512) : (off += 32) {
                if (sec[off] == 0 or sec[off] == 0xe5) {
                    slots[found] = .{ .lba = lba, .offset = off };
                    found += 1;
                    if (found == needed) return true;
                } else found = 0;
            }
        }
        if (root) return false;
        if (nextCluster(cluster)) |next| {
            cluster = next;
        } else {
            const extra = allocateCluster(cluster) orelse return false;
            cluster = extra;
        }
    }
    return false;
}

fn validFilename(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |ch| if (ch < 0x20 or ch > 0x7e or std.mem.indexOfScalar(u8, "\\/:*?\"<>|", ch) != null) return false;
    return true;
}
fn makeAlias(name: []const u8, out: *[11]u8) bool {
    out.* = @splat(' ');
    var dot: ?usize = null;
    for (name, 0..) |ch, i| if (ch == '.') { dot = i; };
    const end = dot orelse name.len;
    var n: usize = 0;
    for (name[0..end]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') continue;
        if (n == 6) break;
        out[n] = std.ascii.toUpper(c);
        n += 1;
    }
    if (n == 0) return false;
    out[n] = '~'; out[n + 1] = '1';
    if (dot) |d| {
        var e: usize = 0;
        for (name[d + 1 ..]) |c| {
            if (!std.ascii.isAlphanumeric(c)) continue;
            if (e == 3) break;
            out[8 + e] = std.ascii.toUpper(c);
            e += 1;
        }
    }
    return true;
}
fn writeLfn(slot: Slot, name: []const u8, ordinal: u8, count: u8, sum: u8) bool {
    var sec: [512]u8 = undefined;
    if (!ata.readSector(volume.device, slot.lba, &sec)) return false;
    const o = slot.offset;
    @memset(sec[o .. o + 32], 0);
    sec[o] = ordinal | (if (ordinal == count) @as(u8, 0x40) else 0);
    sec[o + 11] = 0x0f;
    sec[o + 13] = sum;
    for (0..13) |i| {
        const ix = (@as(usize, ordinal) - 1) * 13 + i;
        const ch: u16 = if (ix < name.len) name[ix] else if (ix == name.len) 0 else 0xffff;
        const at: usize = if (i < 5) 1 + 2 * i else if (i < 11) 14 + 2 * (i - 5) else 28 + 2 * (i - 11);
        put16(&sec, o + at, ch);
    }
    return ata.writeSector(volume.device, slot.lba, &sec);
}
fn shortChecksum(name: *const [11]u8) u8 { var sum: u8 = 0; for (name) |v| sum = (sum >> 1) +% (sum << 7) +% v; return sum; }
fn findFreeCluster() ?u32 {
    var c = if (volume.next_free_hint >= 2 and volume.next_free_hint < volume.cluster_count + 2) volume.next_free_hint else 2;
    var checked: u32 = 0;
    while (checked < volume.cluster_count) : (checked += 1) {
        if ((fatValue(c) orelse return null) == 0) return c;
        c += 1;
        if (c >= volume.cluster_count + 2) c = 2;
    }
    return null;
}
fn allocateCluster(previous: u32) ?u32 {
    const c = findFreeCluster() orelse return null;
    if (!setFatEntry(c, 0x0fff)) return null;
    const first = clusterLba(c) orelse { _ = setFatEntry(c, 0); return null; };
    var zero: [512]u8 = @splat(0);
    for (0..volume.sectors_per_cluster) |si| if (!ata.writeSector(volume.device, first + @as(u32, @intCast(si)), &zero)) { _ = setFatEntry(c, 0); return null; };
    if (previous >= 2 and !setFatEntry(previous, @intCast(c))) { _ = setFatEntry(c, 0); return null; }
    volume.next_free_hint = if (c + 1 < volume.cluster_count + 2) c + 1 else 2;
    return c;
}
fn freeChain(first: u32) void {
    var c = first;
    var visited: u32 = 0;
    while (c >= 2 and c < volume.cluster_count + 2 and visited < volume.cluster_count) : (visited += 1) {
        const next = nextCluster(c);
        _ = setFatEntry(c, 0);
        if (c < volume.next_free_hint) volume.next_free_hint = c;
        c = next orelse break;
    }
}
fn writeDataChain(data: []const u8) ?u32 {
    if (data.len == 0) return 0;
    var first: u32 = 0;
    var prev: u32 = 0;
    var done: usize = 0;
    while (done < data.len) {
        const c = allocateCluster(prev) orelse { if (first >= 2) freeChain(first); return null; };
        if (first == 0) first = c;
        prev = c;
        const base = clusterLba(c) orelse { freeChain(first); return null; };
        for (0..volume.sectors_per_cluster) |si| {
            if (done >= data.len) break;
            var sec: [512]u8 = @splat(0);
            const n = @min(512, data.len - done);
            @memcpy(sec[0..n], data[done..][0..n]);
            if (!ata.writeSector(volume.device, base + @as(u32, @intCast(si)), &sec)) { freeChain(first); return null; }
            done += n;
        }
    }
    return first;
}
fn writeEntry(slot: Slot, short: *const [11]u8, first: u32, size: usize, attributes: u8) bool {
    var sec: [512]u8 = undefined;
    if (!ata.readSector(volume.device, slot.lba, &sec)) return false;
    const o = slot.offset;
    @memcpy(sec[o .. o + 11], short);
    sec[o + 11] = attributes;
    sec[o + 12] = 0;
    put16(&sec, o + 20, 0);
    put16(&sec, o + 26, @truncate(first));
    put32(&sec, o + 28, @intCast(size));
    return ata.writeSector(volume.device, slot.lba, &sec);
}

fn aliasExists(directory: u32, alias: *const [11]u8) bool {
    var cluster = directory;
    var visited: u32 = 0;
    while (visited <= volume.cluster_count) : (visited += 1) {
        const root = directory == root_handle;
        const base = if (root) volume.root_start else clusterLba(cluster) orelse return true;
        const sectors: u32 = if (root) volume.root_sectors else volume.sectors_per_cluster;
        for (0..sectors) |si| {
            var sec: [512]u8 = undefined;
            if (!ata.readSector(volume.device, base + @as(u32, @intCast(si)), &sec)) return true;
            var off: usize = 0;
            while (off < 512) : (off += 32) {
                if (sec[off] == 0) break;
                if (sec[off] != 0xe5 and sec[off + 11] != 0x0f and std.mem.eql(u8, sec[off .. off + 11], alias)) return true;
            }
        }
        if (root) return false;
        cluster = nextCluster(cluster) orelse return false;
    }
    return true;
}

fn uniqueAlias(directory: u32, name: []const u8, alias: *[11]u8) bool {
    if (!makeAlias(name, alias)) return false;
    var suffix: u8 = 1;
    while (aliasExists(directory, alias)) {
        if (suffix >= 9) return false;
        suffix += 1;
        var tilde: usize = 0;
        while (tilde < 8 and alias[tilde] != '~') : (tilde += 1) {}
        if (tilde >= 7) return false;
        alias[tilde + 1] = '0' + suffix;
    }
    return true;
}

fn createNamedEntry(directory: u32, name: []const u8, first: u32, size: usize, attributes: u8) bool {
    if (!validFilename(name) or findRecord(directory, name) != null) return false;
    var alias: [11]u8 = undefined;
    if (!uniqueAlias(directory, name, &alias)) return false;
    const lfn_count = (name.len + 12) / 13;
    var slots: [21]Slot = undefined;
    if (!findFreeSlots(directory, lfn_count + 1, &slots)) return false;
    const sum = shortChecksum(&alias);
    var i: usize = 0;
    while (i < lfn_count) : (i += 1) {
        if (!writeLfn(slots[i], name, @intCast(lfn_count - i), @intCast(lfn_count), sum)) return false;
    }
    return writeEntry(slots[lfn_count], &alias, first, size, attributes);
}

pub fn writeFileAt(directory: u32, name: []const u8, data: []const u8) bool {
    if (!volume.mounted or !validFilename(name) or data.len > std.math.maxInt(u32)) return false;
    const previous = findRecord(directory, name);
    if (previous) |old| if ((old.entry.attributes & 0x10) != 0) return false;
    const first = writeDataChain(data) orelse return false;
    if (previous) |old| {
        var sec: [512]u8 = undefined;
        if (!ata.readSector(volume.device, old.lba, &sec)) { if (first >= 2) freeChain(first); return false; }
        put16(&sec, old.offset + 26, @truncate(first));
        put32(&sec, old.offset + 28, @intCast(data.len));
        if (!ata.writeSector(volume.device, old.lba, &sec)) { if (first >= 2) freeChain(first); return false; }
        if (old.entry.first_cluster >= 2) freeChain(old.entry.first_cluster);
        return true;
    }
    if (createNamedEntry(directory, name, first, data.len, 0x20)) return true;
    if (first >= 2) freeChain(first);
    return false;
}

fn markDeleted(slot: Slot) bool {
    var sec: [512]u8 = undefined;
    if (!ata.readSector(volume.device, slot.lba, &sec)) return false;
    sec[slot.offset] = 0xe5;
    return ata.writeSector(volume.device, slot.lba, &sec);
}
fn removeRecord(found: Found, free_data: bool) bool {
    for (found.long_slots[0..found.long_count]) |slot| if (!markDeleted(slot)) return false;
    if (!markDeleted(.{ .lba = found.lba, .offset = found.offset })) return false;
    if (free_data and found.entry.first_cluster >= 2) freeChain(found.entry.first_cluster);
    return true;
}
pub fn deleteFileAt(directory: u32, name: []const u8) bool {
    const found = findRecord(directory, name) orelse return false;
    if ((found.entry.attributes & 0x10) != 0 or !volume.mounted) return false;
    return removeRecord(found, true);
}
pub fn deleteEntryAt(directory: u32, name: []const u8) bool { return deleteRecursive(directory, name, 0); }
fn deleteRecursive(directory: u32, name: []const u8, depth: usize) bool {
    if (!volume.mounted or depth >= 32 or equal(name, ".") or equal(name, "..")) return false;
    const found = findRecord(directory, name) orelse return false;
    if ((found.entry.attributes & 0x10) != 0) {
        const child = found.entry.first_cluster;
        if (child < 2 or child == directory or child >= volume.cluster_count + 2) return false;
        var removed: u32 = 0;
        while (true) : (removed += 1) {
            var first: [1]Entry = undefined;
            if (listDirectory(child, &first) == 0) break;
            if (removed >= volume.cluster_count or !deleteRecursive(child, first[0].name[0..first[0].name_len], depth + 1)) return false;
        }
    }
    if (!removeRecord(found, false)) return false;
    if (found.entry.first_cluster >= 2) freeChain(found.entry.first_cluster);
    return true;
}
pub fn renameAt(directory: u32, old_name: []const u8, new_name: []const u8) bool {
    if (!volume.mounted or !validFilename(new_name) or equal(old_name, ".") or equal(old_name, "..")) return false;
    const old = findRecord(directory, old_name) orelse return false;
    if (equal(old_name, new_name)) return true;
    if (findRecord(directory, new_name) != null) return false;
    if (!createNamedEntry(directory, new_name, old.entry.first_cluster, @intCast(old.entry.size), old.entry.attributes)) return false;
    // The new record is durable before removing the old directory entry. Keep
    // its cluster chain intact because the renamed record now owns it.
    return removeRecord(old, false);
}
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
pub fn makeDirectory(parent: u32, name: []const u8) bool {
    if (!volume.mounted or !validFilename(name) or findRecord(parent, name) != null) return false;
    const cluster = allocateCluster(0) orelse return false;
    const first = clusterLba(cluster) orelse { freeChain(cluster); return false; };
    var sec: [512]u8 = @splat(0);
    @memset(sec[0..11], ' ');
    sec[0] = '.';
    sec[11] = 0x10;
    put16(&sec, 26, @truncate(cluster));
    @memset(sec[32..43], ' ');
    sec[32] = '.';
    sec[33] = '.';
    sec[43] = 0x10;
    put16(&sec, 58, if (parent == root_handle) 0 else @truncate(parent));
    if (!ata.writeSector(volume.device, first, &sec)) { freeChain(cluster); return false; }
    if (!createNamedEntry(parent, name, cluster, 0, 0x10)) { freeChain(cluster); return false; }
    return true;
}
