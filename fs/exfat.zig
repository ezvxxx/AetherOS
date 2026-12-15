//! Native exFAT volume driver: boot-region validation, allocation bitmap,
//! compressed up-case table, UTF-16 file sets, FAT/no-FAT chains, and updates.
const ata = @import("../drivers/ata.zig");
const font = @import("../graphics/font.zig");
const std = @import("std");
pub const Entry = @import("ext2.zig").Entry;

const max_clusters: u32 = 0xfffffff5;
const max_directories = 2048;
const max_name_units = 255;
pub const root_handle: u32 = 1;

const Volume = struct {
    mounted: bool = false,
    device: u8 = 0,
    partition_lba: u64 = 0,
    volume_sectors: u64 = 0,
    sector_size: u32 = 512,
    sector_factor: u32 = 1,
    fat_offset: u32 = 0,
    fat_length: u32 = 0,
    heap_offset: u32 = 0,
    cluster_count: u32 = 0,
    sectors_per_cluster: u32 = 1,
    cluster_bytes: u32 = 512,
    root_cluster: u32 = 2,
    fat_count: u8 = 1,
    active_fat: u8 = 0,
    bitmap_cluster: u32 = 0,
    bitmap_length: u64 = 0,
    upcase_cluster: u32 = 0,
    upcase_length: u64 = 0,
    next_free_hint: u32 = 2,
};
const Directory = struct {
    first_cluster: u32,
    no_fat_chain: bool,
    data_length: u64,
    parent: u32,
    parent_slot: u32 = 0,
    parent_set_count: u8 = 0,
};
const Name = struct { units: [max_name_units]u16 = @splat(0), len: usize = 0 };
const Record = struct {
    entry: Entry = .{},
    name: Name = .{},
    first_cluster: u32 = 0,
    valid_length: u64 = 0,
    data_length: u64 = 0,
    no_fat_chain: bool = false,
    attributes: u16 = 0,
    slot: u32 = 0,
    set_count: u8 = 0,
};
const Slot = struct { dir_handle: u32, index: u32 };

var volume = Volume{};
var directories: [max_directories]Directory = undefined;
var directory_count: usize = 0;
var upcase_table: [65536]u16 = undefined;

fn get16(b: []const u8, o: usize) u16 { return @as(u16, b[o]) | (@as(u16, b[o + 1]) << 8); }
fn get32(b: []const u8, o: usize) u32 { return @as(u32, b[o]) | (@as(u32, b[o + 1]) << 8) | (@as(u32, b[o + 2]) << 16) | (@as(u32, b[o + 3]) << 24); }
fn get64(b: []const u8, o: usize) u64 { return @as(u64, get32(b, o)) | (@as(u64, get32(b, o + 4)) << 32); }
fn put16(b: []u8, o: usize, v: u16) void { b[o] = @truncate(v); b[o + 1] = @truncate(v >> 8); }
fn put32(b: []u8, o: usize, v: u32) void { b[o] = @truncate(v); b[o + 1] = @truncate(v >> 8); b[o + 2] = @truncate(v >> 16); b[o + 3] = @truncate(v >> 24); }
fn put64(b: []u8, o: usize, v: u64) void { put32(b, o, @truncate(v)); put32(b, o + 4, @truncate(v >> 32)); }
fn checksumAdd(sum: u32, byte: u8) u32 { return std.math.rotr(u32, sum, 1) +% byte; }

fn readFsSector(device: u8, lba512: u64, factor: u32, out: *[4096]u8) bool {
    var part: [512]u8 = undefined;
    for (0..factor) |i| {
        if (!ata.readSector(device, lba512 + i, &part)) return false;
        @memcpy(out[i * 512 ..][0..512], &part);
    }
    return true;
}
fn readVolumeSector(relative: u64, out: *[4096]u8) bool {
    return readFsSector(volume.device, volume.partition_lba + relative * volume.sector_factor, volume.sector_factor, out);
}
fn writeVolumeSector(relative: u64, input: *const [4096]u8) bool {
    for (0..volume.sector_factor) |i| {
        const part: *const [512]u8 = @ptrCast(input[i * 512 ..][0..512].ptr);
        if (!ata.writeSector(volume.device, volume.partition_lba + relative * volume.sector_factor + i, part)) return false;
    }
    return true;
}

pub fn mountDevice(device: u8) bool {
    volume = .{};
    directory_count = 0;
    if (device > 2) return false;
    var sector: [512]u8 = undefined;
    if (!ata.readSector(device, 0, &sector)) return false;
    if (tryMount(device, 0, 0)) return true;
    if (sector[510] != 0x55 or sector[511] != 0xaa) return false;
    for (0..4) |i| {
        const off = 446 + i * 16;
        const kind = sector[off + 4];
        if (kind != 0x07 and kind != 0x0c) continue;
        const start = get32(&sector, off + 8);
        const size = get32(&sector, off + 12);
        if (start == 0 or size == 0) continue;
        if (tryMount(device, start, size)) return true;
    }
    volume = .{};
    return false;
}

fn bootChecksumValid(device: u8, start: u64, sector_size: u32) bool {
    const factor = sector_size / 512;
    var sum: u32 = 0;
    var sector: [4096]u8 = undefined;
    for (0..11) |s| {
        if (!readFsSector(device, start + s * factor, factor, &sector)) return false;
        for (sector[0..sector_size], 0..) |byte, i| {
            if (s == 0 and (i == 106 or i == 107 or i == 112)) continue;
            sum = checksumAdd(sum, byte);
        }
    }
    if (!readFsSector(device, start + 11 * factor, factor, &sector)) return false;
    for (0..sector_size / 4) |i| if (get32(&sector, i * 4) != sum) return false;
    return true;
}

fn tryMount(device: u8, start: u64, partition_sectors: u64) bool {
    var first_sector: [512]u8 = undefined;
    if (!ata.readSector(device, start, &first_sector)) return false;
    if (first_sector[108] < 9 or first_sector[108] > 12) return false;
    const sector_size: u32 = @as(u32, 1) << @as(u5, @intCast(first_sector[108]));
    const factor = sector_size / 512;
    var boot: [4096]u8 = undefined;
    if (!readFsSector(device, start, factor, &boot)) return false;
    // The exFAT boot signature remains at byte offsets 510..511 even when
    // the logical sector is larger than 512 bytes.
    const main_signature_ok = boot[510] == 0x55 and boot[511] == 0xaa and std.mem.eql(u8, boot[3..11], "EXFAT   ");
    if (!main_signature_ok or !bootChecksumValid(device, start, sector_size)) {
        if (!readFsSector(device, start + 12 * factor, factor, &boot) or boot[510] != 0x55 or boot[511] != 0xaa or !std.mem.eql(u8, boot[3..11], "EXFAT   ") or !bootChecksumValid(device, start + 12 * factor, sector_size)) return false;
    }
    if (boot[109] > 25 - first_sector[108]) return false;
    const volume_length = get64(&boot, 72);
    const fat_offset = get32(&boot, 80);
    const fat_length = get32(&boot, 84);
    const heap_offset = get32(&boot, 88);
    const clusters = get32(&boot, 92);
    const root = get32(&boot, 96);
    const fats = boot[110];
    const flags = get16(&boot, 106);
    const spc: u32 = @as(u32, 1) << @as(u5, @intCast(boot[109]));
    if (volume_length == 0 or (partition_sectors != 0 and volume_length * factor > partition_sectors) or fat_offset < 24 or fat_length == 0 or heap_offset <= fat_offset or clusters == 0 or clusters > max_clusters or root < 2 or root >= clusters + 2 or (fats != 1 and fats != 2)) return false;
    if (@as(u64, heap_offset) + @as(u64, clusters) * spc > volume_length or @as(u64, fat_offset) + @as(u64, fat_length) * fats > heap_offset) return false;
    const active: u8 = if (fats == 2 and (flags & 1) != 0) 1 else 0;
    volume = .{
        .mounted = true, .device = device, .partition_lba = start, .volume_sectors = volume_length,
        .sector_size = sector_size, .sector_factor = factor,
        .fat_offset = fat_offset, .fat_length = fat_length, .heap_offset = heap_offset,
        .cluster_count = clusters, .sectors_per_cluster = spc, .cluster_bytes = spc * sector_size,
        .root_cluster = root, .fat_count = fats, .active_fat = active,
    };
    directory_count = 1;
    directories[0] = .{ .first_cluster = root, .no_fat_chain = false, .data_length = 0, .parent = root_handle };
    if (!locateSystemFiles() or !loadUpcaseTable()) { volume = .{}; directory_count = 0; return false; }
    return true;
}

pub fn isMounted() bool { return volume.mounted; }
pub fn rootCluster() u32 { return root_handle; }

fn fatEntry(cluster: u32) ?u32 {
    if (!volume.mounted or cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    const base = volume.fat_offset + @as(u64, volume.active_fat) * volume.fat_length;
    const offset = @as(u64, cluster) * 4;
    var sec: [4096]u8 = undefined;
    if (!readVolumeSector(base + offset / volume.sector_size, &sec)) return null;
    return get32(&sec, @intCast(offset % volume.sector_size));
}
fn setFatEntry(cluster: u32, value: u32) bool {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return false;
    const base = volume.fat_offset + @as(u64, volume.active_fat) * volume.fat_length;
    const offset = @as(u64, cluster) * 4;
    var sec: [4096]u8 = undefined;
    if (!readVolumeSector(base + offset / volume.sector_size, &sec)) return false;
    put32(&sec, @intCast(offset % volume.sector_size), value);
    return writeVolumeSector(base + offset / volume.sector_size, &sec);
}
fn nextCluster(cluster: u32) ?u32 {
    const value = fatEntry(cluster) orelse return null;
    if (value >= 0xfffffff8 or value < 2 or value >= volume.cluster_count + 2) return null;
    return value;
}
fn clusterLba(cluster: u32) ?u64 {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    return volume.heap_offset + @as(u64, cluster - 2) * volume.sectors_per_cluster;
}
fn clusterAt(first: u32, no_fat: bool, index: u32) ?u32 {
    if (first < 2 or first >= volume.cluster_count + 2 or index >= volume.cluster_count) return null;
    if (no_fat) {
        const result = @as(u64, first) + index;
        if (result >= @as(u64, volume.cluster_count) + 2) return null;
        return @intCast(result);
    }
    var c = first;
    var n: u32 = 0;
    while (n < index) : (n += 1) c = nextCluster(c) orelse return null;
    return c;
}
fn readDataAt(first: u32, no_fat: bool, offset: u64, out: []u8) bool {
    if (out.len == 0) return true;
    const cluster_index: u32 = @intCast(offset / volume.cluster_bytes);
    var cluster = clusterAt(first, no_fat, cluster_index) orelse return false;
    var within: u32 = @intCast(offset % volume.cluster_bytes);
    var done: usize = 0;
    while (done < out.len) {
        const sector_index = within / volume.sector_size;
        const sector_offset: usize = @intCast(within % volume.sector_size);
        var sec: [4096]u8 = undefined;
        if (!readVolumeSector((clusterLba(cluster) orelse return false) + sector_index, &sec)) return false;
        const amount = @min(out.len - done, volume.sector_size - sector_offset);
        @memcpy(out[done..][0..amount], sec[sector_offset..][0..amount]);
        done += amount;
        within += @intCast(amount);
        if (within == volume.cluster_bytes and done < out.len) {
            cluster = if (no_fat) cluster + 1 else nextCluster(cluster) orelse return false;
            within = 0;
        }
    }
    return true;
}
fn writeDataAt(first: u32, no_fat: bool, offset: u64, data: []const u8) bool {
    if (data.len == 0) return true;
    const cluster_index: u32 = @intCast(offset / volume.cluster_bytes);
    var cluster = clusterAt(first, no_fat, cluster_index) orelse return false;
    var within: u32 = @intCast(offset % volume.cluster_bytes);
    var done: usize = 0;
    while (done < data.len) {
        const sector_index = within / volume.sector_size;
        const sector_offset: usize = @intCast(within % volume.sector_size);
        var sec: [4096]u8 = undefined;
        const relative = (clusterLba(cluster) orelse return false) + sector_index;
        if (!readVolumeSector(relative, &sec)) return false;
        const amount = @min(data.len - done, volume.sector_size - sector_offset);
        @memcpy(sec[sector_offset..][0..amount], data[done..][0..amount]);
        if (!writeVolumeSector(relative, &sec)) return false;
        done += amount;
        within += @intCast(amount);
        if (within == volume.cluster_bytes and done < data.len) {
            cluster = if (no_fat) cluster + 1 else nextCluster(cluster) orelse return false;
            within = 0;
        }
    }
    return true;
}

fn locateSystemFiles() bool {
    var bitmap_found = false;
    var upcase_found = false;
    var slot_index: u32 = 0;
    var raw: [32]u8 = undefined;
    while (slot_index < volume.cluster_count * (volume.cluster_bytes / 32)) : (slot_index += 1) {
        if (!readDataAt(volume.root_cluster, false, @as(u64, slot_index) * 32, &raw)) return false;
        const kind = raw[0];
        if (kind == 0) break;
        if (kind == 0x81 and raw[1] == volume.active_fat) {
            volume.bitmap_cluster = get32(&raw, 20);
            volume.bitmap_length = get64(&raw, 24);
            bitmap_found = volume.bitmap_cluster >= 2 and volume.bitmap_length >= (volume.cluster_count + 7) / 8;
        } else if (kind == 0x82) {
            volume.upcase_cluster = get32(&raw, 20);
            volume.upcase_length = get64(&raw, 24);
            expected_upcase_checksum = get32(&raw, 4);
            upcase_found = volume.upcase_cluster >= 2 and volume.upcase_length >= 2 and volume.upcase_length <= 262144;
        }
        if (bitmap_found and upcase_found) return true;
    }
    return bitmap_found and upcase_found;
}

var expected_upcase_checksum: u32 = 0;
fn loadUpcaseTable() bool {
    var sum: u32 = 0;
    var output_index: usize = 0;
    var offset: u64 = 0;
    var run_marker = false;
    var chunk: [512]u8 = undefined;
    while (offset < volume.upcase_length) {
        const amount: usize = @intCast(@min(512, volume.upcase_length - offset));
        if (!readDataAt(volume.upcase_cluster, false, offset, chunk[0..amount])) return false;
        for (chunk[0..amount]) |byte| sum = checksumAdd(sum, byte);
        var i: usize = 0;
        while (i + 1 < amount) : (i += 2) {
            const word = get16(chunk[0..amount], i);
            if (run_marker) {
                if (word == 0 or output_index + word > upcase_table.len) return false;
                var j: usize = 0;
                while (j < word) : (j += 1) { upcase_table[output_index] = @intCast(output_index); output_index += 1; }
                run_marker = false;
            } else if (word == 0xffff) {
                run_marker = true;
            } else {
                if (output_index >= upcase_table.len) return false;
                upcase_table[output_index] = word;
                output_index += 1;
            }
        }
        if ((amount & 1) != 0) return false;
        offset += amount;
    }
    return !run_marker and output_index == upcase_table.len and sum == expected_upcase_checksum;
}

fn bitmapBit(cluster: u32) ?bool {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    const byte_offset: u64 = (cluster - 2) / 8;
    var byte: [1]u8 = undefined;
    if (!readDataAt(volume.bitmap_cluster, false, byte_offset, &byte)) return null;
    return (byte[0] & (@as(u8, 1) << @as(u3, @intCast((cluster - 2) & 7)))) != 0;
}
fn setBitmapBit(cluster: u32, used: bool) bool {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return false;
    const byte_offset: u64 = (cluster - 2) / 8;
    var byte: [1]u8 = undefined;
    if (!readDataAt(volume.bitmap_cluster, false, byte_offset, &byte)) return false;
    const mask = @as(u8, 1) << @as(u3, @intCast((cluster - 2) & 7));
    if (used) byte[0] |= mask else byte[0] &= ~mask;
    return writeDataAt(volume.bitmap_cluster, false, byte_offset, &byte);
}

fn allocCluster(previous: u32) ?u32 {
    var candidate = if (volume.next_free_hint >= 2 and volume.next_free_hint < volume.cluster_count + 2) volume.next_free_hint else 2;
    var checked: u32 = 0;
    while (checked < volume.cluster_count) : (checked += 1) {
        if (!(bitmapBit(candidate) orelse return null)) {
            if (!setBitmapBit(candidate, true)) return null;
            if (!setFatEntry(candidate, 0xffffffff)) {
                _ = setBitmapBit(candidate, false);
                return null;
            }
            var zeros: [4096]u8 = @splat(0);
            const cluster_start = clusterLba(candidate) orelse {
                _ = setFatEntry(candidate, 0);
                _ = setBitmapBit(candidate, false);
                return null;
            };
            for (0..volume.sectors_per_cluster) |i| {
                if (!writeVolumeSector(cluster_start + i, &zeros)) {
                    _ = setFatEntry(candidate, 0);
                    _ = setBitmapBit(candidate, false);
                    return null;
                }
            }
            if (previous >= 2 and !setFatEntry(previous, candidate)) {
                _ = setFatEntry(candidate, 0);
                _ = setBitmapBit(candidate, false);
                return null;
            }
            volume.next_free_hint = if (candidate + 1 < volume.cluster_count + 2) candidate + 1 else 2;
            return candidate;
        }
        candidate += 1;
        if (candidate >= volume.cluster_count + 2) candidate = 2;
    }
    return null;
}
fn freeChain(first: u32, no_fat: bool, data_length: u64) void {
    var c = first;
    var count: u32 = 0;
    const contiguous_count: u32 = @intCast((data_length + volume.cluster_bytes - 1) / volume.cluster_bytes);
    while (c >= 2 and c < volume.cluster_count + 2 and count < volume.cluster_count) : (count += 1) {
        const next = if (no_fat) c + 1 else nextCluster(c) orelse 0;
        _ = setBitmapBit(c, false);
        _ = setFatEntry(c, 0);
        volume.next_free_hint = @min(volume.next_free_hint, c);
        if (no_fat) {
            if (count + 1 >= contiguous_count) break;
        } else if (next == 0) break;
        c = next;
    }
}
fn allocDataChain(data: []const u8) ?u32 {
    if (data.len == 0) return 0;
    const needed: usize = (data.len + volume.cluster_bytes - 1) / volume.cluster_bytes;
    if (needed > volume.cluster_count) return null;
    var first: u32 = 0;
    var previous: u32 = 0;
    var i: usize = 0;
    while (i < needed) : (i += 1) {
        const c = allocCluster(previous) orelse { if (first >= 2) freeChain(first, false, @as(u64, i) * volume.cluster_bytes); return null; };
        if (first == 0) first = c;
        previous = c;
    }
    if (!writeDataAt(first, false, 0, data)) { freeChain(first, false, @as(u64, needed) * volume.cluster_bytes); return null; }
    return first;
}

fn directoryFor(handle: u32) ?*Directory {
    if (handle == 0 or handle > directory_count) return null;
    return &directories[handle - 1];
}
fn registerDirectory(first: u32, no_fat: bool, length: u64, parent: u32, parent_slot: u32, parent_count: u8) ?u32 {
    for (directories[0..directory_count], 0..) |dir, i| {
        if (dir.first_cluster == first and dir.no_fat_chain == no_fat) return @intCast(i + 1);
    }
    if (directory_count == directories.len) return null;
    directories[directory_count] = .{ .first_cluster = first, .no_fat_chain = no_fat, .data_length = length, .parent = parent, .parent_slot = parent_slot, .parent_set_count = parent_count };
    directory_count += 1;
    return @intCast(directory_count);
}
fn dirReadSlot(handle: u32, index: u32, out: *[32]u8) bool {
    const dir = directoryFor(handle) orelse return false;
    if (handle != root_handle and @as(u64, index + 1) * 32 > dir.data_length) return false;
    return readDataAt(dir.first_cluster, dir.no_fat_chain, @as(u64, index) * 32, out);
}
fn dirWriteSlot(handle: u32, index: u32, value: *const [32]u8) bool {
    const dir = directoryFor(handle) orelse return false;
    if (@as(u64, index + 1) * 32 > dir.data_length and handle != root_handle) return false;
    return writeDataAt(dir.first_cluster, dir.no_fat_chain, @as(u64, index) * 32, value);
}

fn utf8ToUtf16(text: []const u8, out: *Name) bool {
    out.* = .{};
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = font.decodeUtf8(text[offset..]);
        const cp = decoded.codepoint;
        if (cp == 0 or cp < 0x20 or cp == '/' or cp == '\\' or cp == ':' or cp == '*' or cp == '?' or cp == '"' or cp == '<' or cp == '>' or cp == '|') return false;
        offset += decoded.length;
        if (cp < 0x10000) {
            if (out.len >= out.units.len) return false;
            out.units[out.len] = @intCast(cp);
            out.len += 1;
        } else {
            if (out.len + 2 > out.units.len) return false;
            const adjusted = cp - 0x10000;
            out.units[out.len] = @intCast(0xd800 + (adjusted >> 10));
            out.units[out.len + 1] = @intCast(0xdc00 + (adjusted & 0x3ff));
            out.len += 2;
        }
    }
    return out.len > 0 and out.units[out.len - 1] != ' ' and out.units[out.len - 1] != '.';
}
fn utf16ToUtf8(units: []const u16, out: *Entry) bool {
    var n: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        var cp: u21 = units[i];
        if (cp >= 0xd800 and cp <= 0xdbff and i + 1 < units.len and units[i + 1] >= 0xdc00 and units[i + 1] <= 0xdfff) {
            cp = 0x10000 + ((cp - 0xd800) << 10) + (units[i + 1] - 0xdc00);
            i += 1;
        } else if (cp >= 0xd800 and cp <= 0xdfff) return false;
        const encoded = font.encodeUtf8(cp);
        if (n + encoded.length > out.name.len) return false;
        @memcpy(out.name[n..][0..encoded.length], encoded.bytes[0..encoded.length]);
        n += encoded.length;
        i += 1;
    }
    out.name_len = @intCast(n);
    return true;
}
fn namesEqual(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (upcase_table[x] != upcase_table[y]) return false;
    return true;
}
fn nameHash(name: []const u16) u16 {
    var sum: u16 = 0;
    for (name) |unit| {
        const upper = upcase_table[unit];
        sum = std.math.rotr(u16, sum, 1) +% @as(u8, @truncate(upper));
        sum = std.math.rotr(u16, sum, 1) +% @as(u8, @truncate(upper >> 8));
    }
    return sum;
}

fn scanRecord(handle: u32, name: []const u16) ?Record {
    var slot: u32 = 0;
    var first: [32]u8 = undefined;
    const dir = directoryFor(handle) orelse return null;
    const max_slots: u64 = if (handle == root_handle) @as(u64, volume.cluster_count) * (volume.cluster_bytes / 32) else @min(@as(u64, volume.cluster_count) * (volume.cluster_bytes / 32), dir.data_length / 32);
    while (slot < max_slots) : (slot += 1) {
        if (!dirReadSlot(handle, slot, &first)) return null;
        if (first[0] == 0) return null;
        if (first[0] != 0x85) continue;
        const secondary = first[1];
        const set_count: u32 = @as(u32, secondary) + 1;
        if (secondary < 2 or set_count > 19 or slot + set_count > max_slots) continue;
        var set: [19][32]u8 = undefined;
        set[0] = first;
        var valid = true;
        var i: u32 = 1;
        while (i < set_count) : (i += 1) if (!dirReadSlot(handle, slot + i, &set[i])) { valid = false; break; };
        if (!valid or set[1][0] != 0xc0 or set[1][3] == 0 or set[1][3] > max_name_units) continue;
        var check: u16 = 0;
        for (0..set_count) |ei| for (set[ei], 0..) |byte, bi| {
            if (ei == 0 and (bi == 2 or bi == 3)) continue;
            check = std.math.rotr(u16, check, 1) +% byte;
        };
        if (check != get16(&set[0], 2)) continue;
        var record = Record{
            .first_cluster = get32(&set[1], 20),
            .valid_length = get64(&set[1], 8),
            .data_length = get64(&set[1], 24),
            .no_fat_chain = (set[1][1] & 2) != 0,
            .attributes = get16(&set[0], 4),
            .slot = slot,
            .set_count = @intCast(set_count),
        };
        var name_pos: usize = 0;
        for (2..set_count) |ei| {
            if (set[ei][0] != 0xc1) continue;
            for (0..15) |j| {
                if (name_pos >= set[1][3]) break;
                record.name.units[name_pos] = get16(&set[ei], 2 + j * 2);
                name_pos += 1;
            }
        }
        record.name.len = name_pos;
        if (name_pos != set[1][3] or !namesEqual(record.name.units[0..name_pos], name)) continue;
        record.entry.size = record.data_length;
        record.entry.attributes = if ((record.attributes & 0x10) != 0) 0x10 else 0x20;
        if (!utf16ToUtf8(record.name.units[0..record.name.len], &record.entry)) continue;
        return record;
    }
    return null;
}

pub fn listDirectory(handle: u32, output: []Entry) usize {
    const dir = directoryFor(handle) orelse return 0;
    var count: usize = 0;
    const max_slots: u64 = if (handle == root_handle) @as(u64, volume.cluster_count) * (volume.cluster_bytes / 32) else @min(@as(u64, volume.cluster_count) * (volume.cluster_bytes / 32), dir.data_length / 32);
    var slot: u32 = 0;
    var raw: [32]u8 = undefined;
    while (slot < max_slots and count < output.len) : (slot += 1) {
        if (!dirReadSlot(handle, slot, &raw) or raw[0] == 0) break;
        if (raw[0] != 0x85 or raw[1] < 2 or raw[1] > 18) continue;
        const n = raw[1] + 1;
        var names: [max_name_units]u16 = @splat(0);
        var name_count: usize = 0;
        var set: [19][32]u8 = undefined;
        set[0] = raw;
        var good = true;
        var j: u32 = 1;
        while (j < n) : (j += 1) if (!dirReadSlot(handle, slot + j, &set[j])) { good = false; break; };
        if (!good or set[1][0] != 0xc0 or set[1][3] == 0 or set[1][3] > max_name_units) continue;
        var sum: u16 = 0;
        for (0..n) |ei| for (set[ei], 0..) |byte, bi| {
            if (ei == 0 and (bi == 2 or bi == 3)) continue;
            sum = std.math.rotr(u16, sum, 1) +% byte;
        };
        if (sum != get16(&set[0], 2)) continue;
        for (2..n) |ei| if (set[ei][0] == 0xc1) {
            for (0..15) |k| { if (name_count >= set[1][3]) break; names[name_count] = get16(&set[ei], 2 + k * 2); name_count += 1; }
        };
        if (name_count != set[1][3]) continue;
        var e = Entry{ .size = get64(&set[1], 24), .attributes = if ((get16(&set[0], 4) & 0x10) != 0) 0x10 else 0x20 };
        if (!utf16ToUtf8(names[0..name_count], &e)) continue;
        if ((e.attributes & 0x10) != 0) {
            const child = registerDirectory(get32(&set[1], 20), (set[1][1] & 2) != 0, get64(&set[1], 24), handle, slot, n) orelse continue;
            e.first_cluster = child;
        } else e.first_cluster = get32(&set[1], 20);
        output[count] = e;
        count += 1;
        slot += n - 1;
    }
    return count;
}
pub fn listRoot(output: []Entry) usize { return listDirectory(root_handle, output); }

pub fn readFileAt(handle: u32, name: []const u8, output: []u8) ?usize {
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted)) return null;
    const record = scanRecord(handle, wanted.units[0..wanted.len]) orelse return null;
    if ((record.attributes & 0x10) != 0 or record.valid_length > record.data_length) return null;
    const amount: usize = @intCast(@min(output.len, record.valid_length));
    if (amount == 0) return 0;
    if (!readDataAt(record.first_cluster, record.no_fat_chain, 0, output[0..amount])) return null;
    return amount;
}
pub fn readFile(name: []const u8, output: []u8) ?usize { return readFileAt(root_handle, name, output); }

fn updateSetChecksum(handle: u32, slot: u32, count: u8) bool {
    var set: [19][32]u8 = undefined;
    for (0..count) |i| if (!dirReadSlot(handle, slot + @as(u32, @intCast(i)), &set[i])) return false;
    var sum: u16 = 0;
    for (0..count) |ei| for (set[ei], 0..) |byte, bi| {
        if (ei == 0 and (bi == 2 or bi == 3)) continue;
        sum = std.math.rotr(u16, sum, 1) +% byte;
    };
    put16(&set[0], 2, sum);
    for (0..count) |i| if (!dirWriteSlot(handle, slot + @as(u32, @intCast(i)), &set[i])) return false;
    return true;
}
fn makeEntrySet(name: []const u16, attributes: u16, first: u32, valid: u64, length: u64, no_fat: bool, out: *[19][32]u8) ?u8 {
    if (name.len == 0 or name.len > max_name_units) return null;
    const name_entries = (name.len + 14) / 15;
    const count = name_entries + 2;
    if (count > out.len) return null;
    out.* = @splat(@splat(0));
    out[0][0] = 0x85;
    out[0][1] = @intCast(count - 1);
    put16(&out[0], 4, attributes);
    out[1][0] = 0xc0;
    out[1][1] = if (no_fat) 2 else 0;
    out[1][3] = @intCast(name.len);
    put16(&out[1], 4, nameHash(name));
    put64(&out[1], 8, valid);
    put32(&out[1], 20, first);
    put64(&out[1], 24, length);
    for (0..name_entries) |i| {
        out[i + 2][0] = 0xc1;
        for (0..15) |j| {
            const ix = i * 15 + j;
            if (ix < name.len) put16(&out[i + 2], 2 + j * 2, name[ix]);
        }
    }
    var sum: u16 = 0;
    for (0..count) |ei| for (out[ei], 0..) |byte, bi| {
        if (ei == 0 and (bi == 2 or bi == 3)) continue;
        sum = std.math.rotr(u16, sum, 1) +% byte;
    };
    put16(&out[0], 2, sum);
    return @intCast(count);
}

fn writeEntrySet(handle: u32, name: []const u16, attributes: u16, first: u32, valid: u64, length: u64, no_fat: bool) ?struct { slot: u32, count: u8 } {
    var set: [19][32]u8 = undefined;
    const count = makeEntrySet(name, attributes, first, valid, length, no_fat, &set) orelse return null;
    var slots: [19]Slot = undefined;
    if (!findFreeSlots(handle, count, &slots)) return null;
    for (0..count) |i| if (!dirWriteSlot(handle, slots[i].index, &set[i])) return null;
    return .{ .slot = slots[0].index, .count = count };
}

fn findFreeSlots(handle: u32, needed: u8, output: []Slot) bool {
    if (needed == 0 or needed > output.len) return false;
    const dir = directoryFor(handle) orelse return false;
    var index: u32 = 0;
    var free_count: usize = 0;
    const slots_per_cluster = volume.cluster_bytes / 32;
    var max_slots: u64 = if (handle == root_handle) slots_per_cluster else dir.data_length / 32;
    while (@as(u64, index) < max_slots) {
        var raw: [32]u8 = undefined;
        if (!dirReadSlot(handle, index, &raw)) return false;
        if (raw[0] == 0 or (raw[0] & 0x80) == 0) {
            output[free_count] = .{ .dir_handle = handle, .index = index };
            free_count += 1;
            if (free_count == needed) return true;
        } else free_count = 0;
        index += 1;
        if (index % slots_per_cluster != 0) continue;
        const chain_index = index / slots_per_cluster - 1;
        const last_cluster = clusterAt(dir.first_cluster, dir.no_fat_chain, chain_index) orelse return false;
        const needs_extension = if (handle == root_handle)
            nextCluster(last_cluster) == null
        else
            @as(u64, index) * 32 >= dir.data_length;
        if (needs_extension) {
            if (handle != root_handle and dir.no_fat_chain and !convertDirectoryToFat(handle)) return false;
            _ = allocCluster(last_cluster) orelse return false;
            if (handle != root_handle) {
                directories[handle - 1].data_length += volume.cluster_bytes;
                if (!syncDirectoryMetadata(handle)) return false;
            }
            max_slots += slots_per_cluster;
        } else if (handle == root_handle) {
            max_slots += slots_per_cluster;
        }
    }
    return false;
}

fn convertDirectoryToFat(handle: u32) bool {
    const dir = directoryFor(handle) orelse return false;
    if (!dir.no_fat_chain) return true;
    const cluster_total: u32 = @intCast((dir.data_length + volume.cluster_bytes - 1) / volume.cluster_bytes);
    var i: u32 = 0;
    while (i < cluster_total) : (i += 1) {
        const c = dir.first_cluster + i;
        const next = if (i + 1 == cluster_total) 0xffffffff else c + 1;
        if (!setFatEntry(c, next)) return false;
    }
    directories[handle - 1].no_fat_chain = false;
    return syncDirectoryMetadata(handle);
}
fn syncDirectoryMetadata(handle: u32) bool {
    if (handle == root_handle) return true;
    const dir = directoryFor(handle) orelse return false;
    if (dir.parent_set_count < 2) return false;
    var stream: [32]u8 = undefined;
    if (!dirReadSlot(dir.parent, dir.parent_slot + 1, &stream)) return false;
    stream[1] = if (dir.no_fat_chain) stream[1] | 2 else stream[1] & ~@as(u8, 2);
    put64(&stream, 8, dir.data_length);
    put64(&stream, 24, dir.data_length);
    if (!dirWriteSlot(dir.parent, dir.parent_slot + 1, &stream)) return false;
    return updateSetChecksum(dir.parent, dir.parent_slot, dir.parent_set_count);
}

pub fn writeFileAt(handle: u32, name: []const u8, data: []const u8) bool {
    if (!volume.mounted) return false;
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted)) return false;
    const found = scanRecord(handle, wanted.units[0..wanted.len]);
    if (found) |old| {
        if ((old.attributes & 0x10) != 0) return false;
        const first = allocDataChain(data) orelse return false;
        var set: [19][32]u8 = undefined;
        const count = makeEntrySet(old.name.units[0..old.name.len], old.attributes, first, data.len, data.len, false, &set) orelse { if (first >= 2) freeChain(first, false, data.len); return false; };
        if (count != old.set_count) { if (first >= 2) freeChain(first, false, data.len); return false; }
        for (0..count) |i| if (!dirWriteSlot(handle, old.slot + @as(u32, @intCast(i)), &set[i])) { if (first >= 2) freeChain(first, false, data.len); return false; };
        if (old.first_cluster >= 2) freeChain(old.first_cluster, old.no_fat_chain, old.data_length);
        return true;
    }
    const first = allocDataChain(data) orelse return false;
    if (writeEntrySet(handle, wanted.units[0..wanted.len], 0x20, first, data.len, data.len, false) != null) return true;
    if (first >= 2) freeChain(first, false, data.len);
    return false;
}
pub fn writeFile(name: []const u8, data: []const u8) bool { return writeFileAt(root_handle, name, data); }

fn markRecordDeleted(handle: u32, record: Record) bool {
    var i: u32 = 0;
    while (i < record.set_count) : (i += 1) {
        var raw: [32]u8 = undefined;
        if (!dirReadSlot(handle, record.slot + i, &raw)) return false;
        raw[0] &= 0x7f;
        if (!dirWriteSlot(handle, record.slot + i, &raw)) return false;
    }
    return true;
}

pub fn deleteFileAt(handle: u32, name: []const u8) bool {
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted)) return false;
    const record = scanRecord(handle, wanted.units[0..wanted.len]) orelse return false;
    if ((record.attributes & 0x10) != 0) return false;
    if (!markRecordDeleted(handle, record)) return false;
    if (record.first_cluster >= 2) freeChain(record.first_cluster, record.no_fat_chain, record.data_length);
    return true;
}
pub fn deleteFile(name: []const u8) bool { return deleteFileAt(root_handle, name); }

pub fn deleteEntryAt(handle: u32, name: []const u8) bool { return deleteEntryRecursive(handle, name, 0); }
fn deleteEntryRecursive(handle: u32, name: []const u8, depth: usize) bool {
    if (depth >= 64) return false;
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted)) return false;
    const record = scanRecord(handle, wanted.units[0..wanted.len]) orelse return false;
    if ((record.attributes & 0x10) != 0) {
        const child = registerDirectory(record.first_cluster, record.no_fat_chain, record.data_length, handle, record.slot, record.set_count) orelse return false;
        var removed: u32 = 0;
        while (true) : (removed += 1) {
            var entries: [1]Entry = undefined;
            if (listDirectory(child, &entries) == 0) break;
            if (removed >= volume.cluster_count or !deleteEntryRecursive(child, entries[0].name[0..entries[0].name_len], depth + 1)) return false;
        }
    }
    if (!markRecordDeleted(handle, record)) return false;
    if (record.first_cluster >= 2) freeChain(record.first_cluster, record.no_fat_chain, record.data_length);
    return true;
}

pub fn renameAt(handle: u32, old_name: []const u8, new_name: []const u8) bool {
    var old_utf: Name = .{};
    var new_utf: Name = .{};
    if (!utf8ToUtf16(old_name, &old_utf) or !utf8ToUtf16(new_name, &new_utf)) return false;
    const old = scanRecord(handle, old_utf.units[0..old_utf.len]) orelse return false;
    if (namesEqual(old.name.units[0..old.name.len], new_utf.units[0..new_utf.len])) return true;
    if (scanRecord(handle, new_utf.units[0..new_utf.len]) != null) return false;
    const new = writeEntrySet(handle, new_utf.units[0..new_utf.len], old.attributes, old.first_cluster, old.valid_length, old.data_length, old.no_fat_chain) orelse return false;
    if (!markRecordDeleted(handle, old)) {
        var tmp = old;
        tmp.slot = new.slot;
        tmp.set_count = new.count;
        _ = markRecordDeleted(handle, tmp);
        return false;
    }
    return true;
}

pub fn changeDirectory(handle: u32, name: []const u8) ?u32 {
    const dir = directoryFor(handle) orelse return null;
    if (std.mem.eql(u8, name, "..")) return dir.parent;
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return handle;
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted)) return null;
    const record = scanRecord(handle, wanted.units[0..wanted.len]) orelse return null;
    if ((record.attributes & 0x10) == 0) return null;
    return registerDirectory(record.first_cluster, record.no_fat_chain, record.data_length, handle, record.slot, record.set_count);
}

pub fn makeDirectory(handle: u32, name: []const u8) bool {
    var wanted: Name = .{};
    if (!utf8ToUtf16(name, &wanted) or scanRecord(handle, wanted.units[0..wanted.len]) != null) return false;
    const cluster = allocCluster(0) orelse return false;
    const directory_length: u64 = volume.cluster_bytes;
    const set = writeEntrySet(handle, wanted.units[0..wanted.len], 0x10, cluster, directory_length, directory_length, false) orelse {
        freeChain(cluster, false, directory_length);
        return false;
    };
    _ = registerDirectory(cluster, false, directory_length, handle, set.slot, set.count) orelse return false;
    return true;
}
