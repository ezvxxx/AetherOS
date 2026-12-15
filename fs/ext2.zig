//! ext2 driver for 1-4 KiB blocks, directory entries, regular files,
//! directories, and direct through double-indirect block addressing.
const std = @import("std");
const ata = @import("../drivers/ata.zig");
const panic_handler = @import("../system/panic.zig");
pub const Entry = struct { name: [255]u8 = @splat(0), name_len: u8 = 0, size: u64 = 0, first_cluster: u32 = 0, attributes: u8 = 0 };
const Block = [4096]u8;
var mounted = false;
var device: u8 = 0;
var blocks: u32 = 0;
var inodes: u32 = 0;
var free_blocks: u32 = 0;
var free_inodes: u32 = 0;
var blocks_per_group: u32 = 0;
var inodes_per_group: u32 = 0;
var group_count: u32 = 0;
var inode_size: u16 = 128;
var block_bitmap: u32 = 0;
var inode_bitmap: u32 = 0;
var inode_table: u32 = 0;
var block_size: u32 = 1024;
var partition_lba: u32 = 0;
var first_data_block: u32 = 1;
var has_filetype = false;
var is_ext3 = false;
var journal_inode_number: u32 = 0;
var journal_external = false;
var journal_device: u8 = 0;
var journal_base_lba: u32 = 0;
var journal_device_blocks: u32 = 0;
var root_journal_uuid: [16]u8 = @splat(0);
var journal_first: u32 = 0;
var journal_maxlen: u32 = 0;
var journal_sequence: u32 = 1;
var journal_compat: u32 = 0;
var journal_uuid: [16]u8 = @splat(0);
var tx_depth: u32 = 0;
var tx_failed = false;
var tx_count: usize = 0;
const max_tx_blocks = 64;
var tx_blocks: [max_tx_blocks]u32 = undefined;
var tx_images: [max_tx_blocks]Block = undefined;
const JournalImage = struct { target: u32, sequence: u32, data: Block };
const max_replay_images = 256;
var replay_images: [max_replay_images]JournalImage = undefined;
const Revoke = struct { target: u32, sequence: u32 };
var revokes: [2048]Revoke = undefined;
var revoke_count: usize = 0;
pub var last_write_error: u8 = 0;
pub var last_write_block: u32 = 0;

fn get16(b: []const u8, o: usize) u16 { return @as(u16,b[o]) | (@as(u16,b[o+1])<<8); }
fn get32(b: []const u8, o: usize) u32 { return @as(u32,b[o]) | (@as(u32,b[o+1])<<8) | (@as(u32,b[o+2])<<16) | (@as(u32,b[o+3])<<24); }
fn put16(b: []u8, o: usize, v: u16) void { b[o]=@truncate(v); b[o+1]=@truncate(v>>8); }
fn put32(b: []u8, o: usize, v: u32) void { b[o]=@truncate(v); b[o+1]=@truncate(v>>8); b[o+2]=@truncate(v>>16); b[o+3]=@truncate(v>>24); }
fn getBe16(b: []const u8, o: usize) u16 { return (@as(u16,b[o])<<8)|b[o+1]; }
fn getBe32(b: []const u8, o: usize) u32 { return (@as(u32,b[o])<<24)|(@as(u32,b[o+1])<<16)|(@as(u32,b[o+2])<<8)|b[o+3]; }
fn putBe16(b: []u8, o: usize, v: u16) void { b[o]=@truncate(v>>8); b[o+1]=@truncate(v); }
fn putBe32(b: []u8, o: usize, v: u32) void { b[o]=@truncate(v>>24); b[o+1]=@truncate(v>>16); b[o+2]=@truncate(v>>8); b[o+3]=@truncate(v); }
fn descriptorStart() u32 { return if (block_size == 1024) 2 else 1; }
fn groupDescriptor(group: u32, out: *[32]u8) bool {
    if (group >= group_count) return false;
    const byte_offset = group * 32;
    var b: Block = undefined;
    if (!readBlock(descriptorStart() + byte_offset / block_size, &b)) return false;
    const off: usize = @intCast(byte_offset % block_size);
    @memcpy(out, b[off..][0..32]);
    return true;
}
fn setGroupDescriptor(group: u32, desc: *const [32]u8) bool {
    if (group >= group_count) return false;
    const byte_offset = group * 32;
    const gd_block = descriptorStart() + byte_offset / block_size;
    var b: Block = undefined;
    if (!readBlock(gd_block, &b)) return false;
    const off: usize = @intCast(byte_offset % block_size);
    @memcpy(b[off..][0..32], desc);
    return writeBlock(gd_block, &b);
}
fn gptCrc32Update(crc_in: u32, bytes: []const u8) u32 {
    var crc = crc_in;
    for (bytes) |byte| {
        crc ^= byte;
        for (0..8) |_| crc = if ((crc & 1) != 0) (crc >> 1) ^ 0xedb88320 else crc >> 1;
    }
    return crc;
}
const PartitionTable = struct { gpt: bool, count: u32, entries_lba: u32 = 0, entry_size: u32 = 0 };
fn partitionTable(d: u8) ?PartitionTable {
    var mbr: [512]u8 = undefined;
    if (!ata.readSector(d, 0, &mbr) or mbr[510] != 0x55 or mbr[511] != 0xaa) return null;
    var protective = false;
    for (0..4) |i| if (mbr[446 + i * 16 + 4] == 0xee) { protective = true; };
    if (!protective) return .{ .gpt = false, .count = 4 };

    var header: [512]u8 = undefined;
    if (!ata.readSector(d, 1, &header) or !std.mem.eql(u8, header[0..8], "EFI PART")) return null;
    const header_size = get32(&header, 12);
    if (header_size < 92 or header_size > header.len) return null;
    const expected_header_crc = get32(&header, 16);
    put32(&header, 16, 0);
    if (~gptCrc32Update(0xffffffff, header[0..header_size]) != expected_header_crc) return null;
    const entries_lba64 = @as(u64, get32(&header, 72)) | (@as(u64, get32(&header, 76)) << 32);
    const entry_count = get32(&header, 80);
    const entry_size = get32(&header, 84);
    if (entries_lba64 > std.math.maxInt(u32) or entry_count == 0 or entry_count > 128 or entry_size < 128 or entry_size > 512 or (entry_size & 7) != 0) return null;
    const table_bytes = @as(u64, entry_count) * entry_size;
    var crc: u32 = 0xffffffff;
    var remaining = table_bytes;
    var lba = entries_lba64;
    var sector: [512]u8 = undefined;
    while (remaining != 0) {
        if (!ata.readSector(d, lba, &sector)) return null;
        const n: usize = @intCast(@min(remaining, 512));
        crc = gptCrc32Update(crc, sector[0..n]);
        remaining -= n;
        lba += 1;
    }
    if (~crc != get32(&header, 88)) return null;
    return .{ .gpt = true, .count = entry_count, .entries_lba = @intCast(entries_lba64), .entry_size = entry_size };
}
fn partitionStart(d: u8, table: PartitionTable, index: u32) ?u32 {
    if (index >= table.count) return null;
    if (!table.gpt) {
        var mbr: [512]u8 = undefined;
        if (!ata.readSector(d, 0, &mbr)) return null;
        const off = 446 + @as(usize, index) * 16;
        if (mbr[off + 4] != 0x83) return null;
        const start = get32(&mbr, off + 8);
        return if (start == 0) null else start;
    }
    const byte_offset = @as(u64, index) * table.entry_size;
    var entry: [512]u8 = @splat(0);
    var first: [512]u8 = undefined;
    const lba = @as(u64, table.entries_lba) + byte_offset / 512;
    if (!ata.readSector(d, lba, &first)) return null;
    const offset: usize = @intCast(byte_offset % 512);
    const first_count = @min(512 - offset, table.entry_size);
    @memcpy(entry[0..first_count], first[offset..][0..first_count]);
    if (first_count < table.entry_size) {
        var second: [512]u8 = undefined;
        if (!ata.readSector(d, lba + 1, &second)) return null;
        @memcpy(entry[first_count..][0 .. table.entry_size - first_count], second[0 .. table.entry_size - first_count]);
    }
    const linux_fs_guid = [_]u8{ 0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4 };
    if (!std.mem.eql(u8, entry[0..16], &linux_fs_guid)) return null;
    const first_lba = @as(u64, get32(&entry, 32)) | (@as(u64, get32(&entry, 36)) << 32);
    const last_lba = @as(u64, get32(&entry, 40)) | (@as(u64, get32(&entry, 44)) << 32);
    if (first_lba == 0 or first_lba > last_lba or first_lba > std.math.maxInt(u32)) return null;
    return @intCast(first_lba);
}
fn rawReadBlock(block: u32, out: *Block) bool {
    if (block >= blocks) return false;
    var sector: [512]u8 = undefined;
    var offset: usize = 0;
    while (offset < block_size) : (offset += 512) {
        if (!ata.readSector(device, partition_lba + block * (block_size / 512) + @as(u32, @intCast(offset / 512)), &sector)) return false;
        @memcpy(out[offset..][0..512], &sector);
    }
    return true;
}
fn rawWriteBlock(block: u32, data: *const Block) bool {
    if (block >= blocks) return false;
    var sector: [512]u8 = undefined;
    var offset: usize = 0;
    while (offset < block_size) : (offset += 512) {
        @memcpy(&sector, data[offset..][0..512]);
        if (!ata.writeSector(device, partition_lba + block * (block_size / 512) + @as(u32, @intCast(offset / 512)), &sector)) return false;
    }
    return true;
}
fn readBlock(block: u32, out: *Block) bool {
    if (is_ext3 and tx_depth != 0) for (0..tx_count) |i| {
        if (tx_blocks[i] == block) { out.* = tx_images[i]; return true; }
    };
    return rawReadBlock(block, out);
}
fn writeBlock(block: u32, data: *const Block) bool {
    if (is_ext3 and tx_depth != 0) {
        for (0..tx_count) |i| if (tx_blocks[i] == block) { tx_images[i] = data.*; return true; };
        if (tx_count == tx_blocks.len) { tx_failed = true; return false; }
        tx_blocks[tx_count] = block;
        tx_images[tx_count] = data.*;
        tx_count += 1;
        return true;
    }
    return rawWriteBlock(block, data);
}
fn writeFileDataBlock(block: u32, data: *const Block) bool { return rawWriteBlock(block, data); }
pub fn isMounted() bool { return mounted; }
pub fn mount() bool { for (0..3) |d| if (mountDevice(@intCast(d))) return true; return false; }
pub fn mountDevice(d: u8) bool {
    return mountDeviceMode(d, false);
}
pub fn mountExt3Device(d: u8) bool { return mountDeviceMode(d, true); }
fn mountDeviceMode(d: u8, want_ext3: bool) bool {
    mounted=false; is_ext3=false; journal_external=false; partition_lba=0; if (d>2) return false;
    var first: [1024]u8 = undefined;
    if (!ata.readSector(d, 2, first[0..512]) or !ata.readSector(d, 3, first[512..1024])) return false;
    if (get16(&first, 56) != 0xef53) {
        const table = partitionTable(d) orelse return false;
        var found = false;
        for (0..table.count) |part| {
            partition_lba = partitionStart(d, table, @intCast(part)) orelse continue;
            if (!ata.readSector(d, @as(u64, partition_lba) + 2, first[0..512]) or !ata.readSector(d, @as(u64, partition_lba) + 3, first[512..1024])) continue;
            if (get16(&first, 56) == 0xef53) { found = true; break; }
        }
        if (!found) return false;
    } else partition_lba = 0;
    const log = get32(&first, 24);
    const has_journal = (get32(&first, 92) & 0x4) != 0;
    if (want_ext3 != has_journal) return false;
    const incompat_features = get32(&first, 96);
    const supported_incompat: u32 = if (want_ext3) 0x6 else 0x2;
    if ((incompat_features & ~supported_incompat) != 0) return false;
    const journal_dev = get32(&first, 228);
    const journal_inum = get32(&first, 224);
    if (want_ext3 and ((journal_inum == 0) == (journal_dev == 0))) return false;
    if (log > 2) return false;
    block_size = @as(u32, 1024) << @intCast(log);
    blocks = get32(&first, 4); inodes = get32(&first, 0); free_blocks = get32(&first, 12); free_inodes = get32(&first, 16); first_data_block = get32(&first, 20);
    has_filetype = (get32(&first, 96) & 2) != 0;
    blocks_per_group = get32(&first, 32); inodes_per_group = get32(&first, 40); inode_size = if (get16(&first, 88) >= 128) get16(&first, 88) else 128;
    if (blocks < 32 or blocks_per_group == 0 or inodes_per_group == 0 or inode_size > 256 or blocks_per_group > block_size * 8) return false;
    const block_groups = (blocks - first_data_block + blocks_per_group - 1) / blocks_per_group;
    const inode_groups = (inodes + inodes_per_group - 1) / inodes_per_group;
    group_count = @max(block_groups, inode_groups);
    device = d; mounted = true; is_ext3 = want_ext3;
    journal_inode_number = journal_inum;
    @memcpy(&root_journal_uuid, first[208..224]);
    if (is_ext3 and journal_inode_number == 0) {
        const ext_journal = findExternalJournal(d, &root_journal_uuid) orelse { panic_handler.trace("ext3: external journal device not found"); mounted = false; return false; };
        journal_external = true;
        journal_device = ext_journal.device;
        journal_base_lba = ext_journal.journal_lba;
        journal_device_blocks = ext_journal.blocks;
    }
    var gd: Block = undefined;
    if (!readBlock(descriptorStart(), &gd)) { mounted = false; return false; }
    block_bitmap = get32(&gd, 0); inode_bitmap = get32(&gd, 4); inode_table = get32(&gd, 8);
    if (is_ext3 and !initializeJournal()) { panic_handler.trace("ext3: journal initialization failed"); mounted = false; is_ext3 = false; return false; }
    return true;
}
pub fn rootCluster() u32 { return 2; }
fn inode(inum: u32, out: *[256]u8) bool {
    if (!mounted or inum==0 or inum>inodes) return false;
    const group=(inum-1)/inodes_per_group; const idx=(inum-1)%inodes_per_group;
    var gd: [32]u8 = undefined; if (!groupDescriptor(group, &gd)) return false;
    const table = get32(&gd, 8);
    var b: Block=undefined; if (!readBlock(table+(idx*@as(u32,inode_size))/block_size,&b)) return false;
    const off: usize=@intCast((idx*@as(u32,inode_size))%block_size);
    @memset(out,0); @memcpy(out[0..inode_size],b[off..][0..inode_size]); return true;
}
fn saveInode(inum:u32, data:*const [256]u8) bool {
    if (!mounted or inum==0 or inum>inodes) return false;
    const group=(inum-1)/inodes_per_group; const idx=(inum-1)%inodes_per_group;
    var gd: [32]u8 = undefined; if (!groupDescriptor(group, &gd)) return false;
    const table = get32(&gd, 8); var b:Block=undefined;
    if (!readBlock(table+(idx*@as(u32,inode_size))/block_size,&b)) return false;
    const off:usize=@intCast((idx*@as(u32,inode_size))%block_size); @memcpy(b[off..][0..inode_size],data[0..inode_size]);
    return writeBlock(table+(idx*@as(u32,inode_size))/block_size,&b);
}
fn inodeFileSize(ino: *const [256]u8) u64 {
    const low: u64 = get32(ino, 4);
    const mode = get16(ino, 0) & 0xf000;
    return if (mode == 0x8000) low | (@as(u64, get32(ino, 108)) << 32) else low;
}
fn dataBlock(ino:*const [256]u8, logical:u32) ?u32 {
    if (logical<12) { const n=get32(ino,40+@as(usize,logical)*4); return if(n==0)null else n; }
    const ptrs=block_size/4;
    if(logical<12+ptrs){const indirect=get32(ino,88);if(indirect==0)return null;var b:Block=undefined;if(!readBlock(indirect,&b))return null;const n=get32(&b,@as(usize,logical-12)*4);return if(n==0)null else n;}
    const double_end = 12 + ptrs + ptrs * ptrs;
    if (logical < double_end) {
        const double=get32(ino,92);if(double==0)return null;var first:Block=undefined;if(!readBlock(double,&first))return null;
        const rel=logical-12-ptrs;const leaf=get32(&first,@as(usize,rel/ptrs)*4);if(leaf==0)return null;var second:Block=undefined;if(!readBlock(leaf,&second))return null;const n=get32(&second,@as(usize,rel%ptrs)*4);return if(n==0)null else n;
    }
    const triple_rel = logical - double_end;
    const triple_capacity = ptrs * ptrs * ptrs;
    if (triple_rel >= triple_capacity) return null;
    const triple = get32(ino, 96); if (triple == 0) return null;
    var top: Block = undefined; if (!readBlock(triple, &top)) return null;
    const middle_index = triple_rel / (ptrs * ptrs);
    const middle = get32(&top, @as(usize, middle_index) * 4); if (middle == 0) return null;
    var mid: Block = undefined; if (!readBlock(middle, &mid)) return null;
    const leaf_index = (triple_rel / ptrs) % ptrs;
    const leaf = get32(&mid, @as(usize, leaf_index) * 4); if (leaf == 0) return null;
    var leaves: Block = undefined; if (!readBlock(leaf, &leaves)) return null;
    const n = get32(&leaves, @as(usize, triple_rel % ptrs) * 4);
    return if (n == 0) null else n;
}
fn setDataBlock(ino: *[256]u8, logical: u32, value: u32) bool {
    if (logical < 12) { put32(ino, 40 + @as(usize, logical) * 4, value); return true; }
    const ptrs = block_size / 4;
    if (logical < 12 + ptrs) {
        var table = get32(ino, 88);
        if (table == 0) { table = allocBlock() orelse return false; put32(ino, 88, table); put32(ino, 28, get32(ino, 28) + block_size / 512); const zero: Block = @splat(0); if (!writeBlock(table, &zero)) return false; }
        var b: Block = undefined; if (!readBlock(table, &b)) return false; put32(&b, @as(usize, logical - 12) * 4, value); return writeBlock(table, &b);
    }
    const double_end = 12 + ptrs + ptrs * ptrs;
    if (logical < double_end) {
        var double = get32(ino, 92);
        if (double == 0) { double = allocBlock() orelse return false; put32(ino, 92, double); put32(ino, 28, get32(ino, 28) + block_size / 512); const zero: Block = @splat(0); if (!writeBlock(double, &zero)) return false; }
        var first: Block = undefined; if (!readBlock(double, &first)) return false;
        const rel = logical - 12 - ptrs; const leaf_index = rel / ptrs;
        var leaf = get32(&first, @as(usize, leaf_index) * 4);
        if (leaf == 0) { leaf = allocBlock() orelse return false; put32(&first, @as(usize, leaf_index) * 4, leaf); if (!writeBlock(double, &first)) return false; put32(ino, 28, get32(ino, 28) + block_size / 512); const zero: Block = @splat(0); if (!writeBlock(leaf, &zero)) return false; }
        var second: Block = undefined; if (!readBlock(leaf, &second)) return false; put32(&second, @as(usize, rel % ptrs) * 4, value); return writeBlock(leaf, &second);
    }
    const rel = logical - double_end;
    if (rel >= ptrs * ptrs * ptrs) return false;
    const zero: Block = @splat(0);
    var triple = get32(ino, 96);
    if (triple == 0) { triple = allocBlock() orelse return false; put32(ino, 96, triple); put32(ino, 28, get32(ino, 28) + block_size / 512); if (!writeBlock(triple, &zero)) return false; }
    var top: Block = undefined; if (!readBlock(triple, &top)) return false;
    const middle_index = rel / (ptrs * ptrs);
    var middle = get32(&top, @as(usize, middle_index) * 4);
    if (middle == 0) { middle = allocBlock() orelse return false; put32(&top, @as(usize, middle_index) * 4, middle); if (!writeBlock(triple, &top)) return false; put32(ino, 28, get32(ino, 28) + block_size / 512); if (!writeBlock(middle, &zero)) return false; }
    var mid: Block = undefined; if (!readBlock(middle, &mid)) return false;
    const leaf_index = (rel / ptrs) % ptrs;
    var leaf = get32(&mid, @as(usize, leaf_index) * 4);
    if (leaf == 0) { leaf = allocBlock() orelse return false; put32(&mid, @as(usize, leaf_index) * 4, leaf); if (!writeBlock(middle, &mid)) return false; put32(ino, 28, get32(ino, 28) + block_size / 512); if (!writeBlock(leaf, &zero)) return false; }
    var leaves: Block = undefined; if (!readBlock(leaf, &leaves)) return false;
    put32(&leaves, @as(usize, rel % ptrs) * 4, value);
    return writeBlock(leaf, &leaves);
}

const jbd_magic: u32 = 0xc03b3998;
const jbd_descriptor: u32 = 1;
const jbd_commit: u32 = 2;
const jbd_revoke: u32 = 5;
const jbd_revoke_feature: u32 = 1;
const jbd_tag_escape: u16 = 1;
const jbd_tag_same_uuid: u16 = 2;
const jbd_tag_deleted: u16 = 4;
const jbd_tag_last: u16 = 8;
const jbd_checksum_feature: u32 = 1;
fn journalNext(index: u32) u32 { return if (index + 1 >= journal_maxlen) journal_first else index + 1; }
fn journalCrc32(crc_in: u32, bytes: []const u8) u32 {
    var crc = crc_in;
    for (bytes) |byte| {
        crc ^= @as(u32, byte) << 24;
        for (0..8) |_| crc = if ((crc & 0x80000000) != 0) (crc << 1) ^ 0x04c11db7 else crc << 1;
    }
    return crc;
}
fn journalCrc32Block(crc: u32, data: *const Block) u32 { return journalCrc32(crc, data[0..block_size]); }
fn journalBlockAt(ino: *const [256]u8, index: u32) ?u32 { return dataBlock(ino, index); }
fn journalRead(ino: *const [256]u8, index: u32, out: *Block) bool {
    if (journal_external) return rawReadExternalJournal(index, out);
    const home = journalBlockAt(ino, index) orelse return false;
    return rawReadBlock(home, out);
}
fn journalWrite(ino: *const [256]u8, index: u32, data: *const Block) bool {
    if (journal_external) return rawWriteExternalJournal(index, data);
    const home = journalBlockAt(ino, index) orelse return false;
    return rawWriteBlock(home, data);
}
fn flushJournal() bool { return ata.flushCache(if (journal_external) journal_device else device); }
const ExternalJournal = struct { device: u8, journal_lba: u32, blocks: u32 };
fn readCandidateSuper(d: u8, base_lba: u32, out: *[1024]u8) bool {
    return ata.readSector(d, base_lba + 2, out[0..512]) and ata.readSector(d, base_lba + 3, out[512..1024]);
}
fn findJournalOnPartition(d: u8, base_lba: u32, uuid: *const [16]u8) ?ExternalJournal {
    if (d == device and base_lba == partition_lba) return null;
    var sb: [1024]u8 = undefined;
    if (!readCandidateSuper(d, base_lba, &sb) or get16(&sb, 56) != 0xef53) return null;
    if ((get32(&sb, 96) & 0x8) == 0 or !std.mem.eql(u8, sb[104..120], uuid)) return null;
    const log = get32(&sb, 24);
    if (log > 2 or (@as(u32, 1024) << @intCast(log)) != block_size) return null;
    const fs_blocks = get32(&sb, 4);
    const journal_super_block = (2048 + block_size - 1) / block_size;
    const journal_lba = base_lba + journal_super_block * (block_size / 512);
    if (journal_lba < base_lba or journal_super_block >= fs_blocks) return null;
    return .{ .device = d, .journal_lba = journal_lba, .blocks = fs_blocks - journal_super_block };
}
fn findExternalJournal(root_device: u8, uuid: *const [16]u8) ?ExternalJournal {
    for (0..3) |device_idx| {
        const d: u8 = @intCast(device_idx);
        if (findJournalOnPartition(d, 0, uuid)) |journal| return journal;
        const table = partitionTable(d) orelse continue;
        for (0..table.count) |part| {
            const base = partitionStart(d, table, @intCast(part)) orelse continue;
            if (d == root_device and base == partition_lba) continue;
            if (findJournalOnPartition(d, base, uuid)) |journal| return journal;
        }
    }
    return null;
}
fn rawReadExternalJournal(index: u32, out: *Block) bool {
    if (index >= journal_device_blocks) return false;
    var offset: usize = 0;
    var sector: [512]u8 = undefined;
    while (offset < block_size) : (offset += 512) {
        const lba = @as(u64, journal_base_lba) + @as(u64, index) * (block_size / 512) + offset / 512;
        if (!ata.readSector(journal_device, lba, &sector)) return false;
        @memcpy(out[offset..][0..512], &sector);
    }
    return true;
}
fn rawWriteExternalJournal(index: u32, data: *const Block) bool {
    if (index >= journal_device_blocks) return false;
    var offset: usize = 0;
    var sector: [512]u8 = undefined;
    while (offset < block_size) : (offset += 512) {
        @memcpy(&sector, data[offset..][0..512]);
        const lba = @as(u64, journal_base_lba) + @as(u64, index) * (block_size / 512) + offset / 512;
        if (!ata.writeSector(journal_device, lba, &sector)) return false;
    }
    return true;
}
fn clearRecoveryFlag() bool {
    const sb_block: u32 = if (block_size == 1024) 1 else 0;
    const sb_off: usize = if (block_size == 1024) 0 else 1024;
    var sb: Block = undefined;
    if (!rawReadBlock(sb_block, &sb)) return false;
    const current = get32(&sb, sb_off + 96);
    if ((current & 0x4) == 0) return true;
    const incompat = current & ~@as(u32, 0x4);
    put32(&sb, sb_off + 96, incompat);
    return rawWriteBlock(sb_block, &sb) and ata.flushCache(device);
}
fn setRecoveryFlag() bool {
    const sb_block: u32 = if (block_size == 1024) 1 else 0;
    const sb_off: usize = if (block_size == 1024) 0 else 1024;
    var sb: Block = undefined;
    if (!rawReadBlock(sb_block, &sb)) { panic_handler.trace("ext3: cannot read recovery superblock"); return false; }
    put32(&sb, sb_off + 96, get32(&sb, sb_off + 96) | 0x4);
    if (!rawWriteBlock(sb_block, &sb)) { panic_handler.trace("ext3: cannot write recovery superblock"); return false; }
    if (!ata.flushCache(device)) { panic_handler.trace("ext3: cannot flush recovery superblock"); return false; }
    for (0..tx_count) |i| if (tx_blocks[i] == sb_block) put32(&tx_images[i], sb_off + 96, get32(&tx_images[i], sb_off + 96) | 0x4);
    return true;
}
fn initializeJournal() bool {
    var journal_ino: [256]u8 = undefined;
    if (!journal_external and (journal_inode_number == 0 or !inode(journal_inode_number, &journal_ino))) return false;
    var js: Block = undefined;
    if (!journalRead(&journal_ino, 0, &js)) { panic_handler.trace("ext3: journal superblock read failed"); return false; }
    if (getBe32(&js, 0) != jbd_magic or (getBe32(&js, 4) != 3 and getBe32(&js, 4) != 4)) { panic_handler.trace("ext3: invalid journal superblock"); return false; }
    if (getBe32(&js, 12) != block_size) { panic_handler.trace("ext3: journal block size mismatch"); return false; }
    journal_maxlen = getBe32(&js, 16);
    journal_first = getBe32(&js, 20);
    journal_sequence = getBe32(&js, 24);
    const log_start = getBe32(&js, 28);
    const compat = getBe32(&js, 36);
    const incompat = getBe32(&js, 40);
    const ro_compat = getBe32(&js, 44);
    const journal_blocks = if (journal_external) journal_device_blocks else get32(&journal_ino, 4) / block_size;
    if (journal_first < 1 or journal_maxlen <= journal_first + 2 or journal_maxlen > journal_blocks) { panic_handler.trace("ext3: journal range is invalid"); return false; }
    if ((incompat & ~@as(u32, jbd_revoke_feature)) != 0 or (compat & ~@as(u32, jbd_checksum_feature)) != 0 or ro_compat != 0) { panic_handler.trace("ext3: unsupported journal features"); return false; }
    journal_compat = compat;
    @memcpy(&journal_uuid, js[48..64]);
    if (!std.mem.eql(u8, &journal_uuid, &root_journal_uuid)) { panic_handler.trace("ext3: journal UUID mismatch"); return false; }
    if (log_start != 0 and !replayJournal(&journal_ino, &js, log_start)) { panic_handler.trace("ext3: journal replay failed"); return false; }
    if (!clearRecoveryFlag()) { panic_handler.trace("ext3: recovery flag update failed"); return false; }
    return true;
}
fn addRevoke(target: u32, sequence: u32) void {
    for (0..revoke_count) |i| if (revokes[i].target == target) {
        if (sequence >= revokes[i].sequence) revokes[i].sequence = sequence;
        return;
    };
    if (revoke_count < revokes.len) { revokes[revoke_count] = .{ .target = target, .sequence = sequence }; revoke_count += 1; }
}
fn wasRevoked(target: u32, sequence: u32) bool {
    for (revokes[0..revoke_count]) |revoke| if (revoke.target == target and revoke.sequence >= sequence) return true;
    return false;
}
fn saveReplayImage(target: u32, sequence: u32, data: *const Block) bool {
    for (0..replay_count) |i| if (replay_images[i].target == target) { replay_images[i].data = data.*; replay_images[i].sequence = sequence; return true; };
    if (replay_count == replay_images.len or target >= blocks) return false;
    replay_images[replay_count] = .{ .target = target, .sequence = sequence, .data = data.* };
    replay_count += 1;
    return true;
}
var replay_count: usize = 0;
fn replayJournal(ino: *const [256]u8, js: *Block, start: u32) bool {
    if (start < journal_first or start >= journal_maxlen) return false;
    revoke_count = 0;
    var cursor = start;
    var sequence = journal_sequence;
    var transactions: u32 = 0;
    while (transactions < journal_maxlen) : (transactions += 1) {
        const transaction_start_count = replay_count;
        var pending_revokes: [256]u32 = undefined;
        var pending_revoke_count: usize = 0;
        var committed = false;
        var transaction_checksum: u32 = 0xffffffff;
        var transaction_blocks: u32 = 0;
        while (transaction_blocks < journal_maxlen) : (transaction_blocks += 1) {
            var rec: Block = undefined;
            if (!journalRead(ino, cursor, &rec)) return false;
            if (getBe32(&rec, 0) != jbd_magic or getBe32(&rec, 8) != sequence) break;
            const kind = getBe32(&rec, 4);
            if (kind == jbd_commit) {
                committed = journal_compat == 0 or (rec[12] == 1 and rec[13] == 4 and getBe32(&rec, 16) == transaction_checksum);
                cursor = journalNext(cursor);
                break;
            }
            if ((journal_compat & jbd_checksum_feature) != 0) transaction_checksum = journalCrc32Block(transaction_checksum, &rec);
            cursor = journalNext(cursor);
            if (kind == jbd_descriptor) {
                var off: usize = 12;
                while (off + 8 <= block_size) {
                    const target = getBe32(&rec, off);
                    const flags = getBe16(&rec, off + 6);
                    off += 8;
                    if ((flags & jbd_tag_same_uuid) == 0) {
                        if (off + journal_uuid.len > block_size or !std.mem.eql(u8, rec[off..][0..journal_uuid.len], &journal_uuid)) return false;
                        off += journal_uuid.len;
                    }
                    if ((flags & jbd_tag_deleted) == 0) {
                        var image: Block = undefined;
                        if (!journalRead(ino, cursor, &image)) return false;
                        cursor = journalNext(cursor);
                        if ((journal_compat & jbd_checksum_feature) != 0) transaction_checksum = journalCrc32Block(transaction_checksum, &image);
                        if ((flags & jbd_tag_escape) != 0) putBe32(&image, 0, jbd_magic);
                        if (!saveReplayImage(target, sequence, &image)) return false;
                    }
                    if ((flags & jbd_tag_last) != 0) break;
                }
            } else if (kind == jbd_revoke) {
                const used = getBe32(&rec, 12);
                if (used < 16 or used > block_size or ((used - 16) & 3) != 0) return false;
                var off: usize = 16;
                while (off + 4 <= used) : (off += 4) {
                    if (pending_revoke_count == pending_revokes.len) return false;
                    pending_revokes[pending_revoke_count] = getBe32(&rec, off);
                    pending_revoke_count += 1;
                }
            } else return false;
        }
        if (!committed) { replay_count = transaction_start_count; break; }
        for (pending_revokes[0..pending_revoke_count]) |target| addRevoke(target, sequence);
        sequence +%= 1;
    }
    for (replay_images[0..replay_count]) |*image| if (!wasRevoked(image.target, image.sequence) and !rawWriteBlock(image.target, &image.data)) return false;
    if (!ata.flushCache(device)) return false;
    journal_sequence = sequence;
    putBe32(js, 24, sequence);
    putBe32(js, 28, 0);
    if (!journalWrite(ino, 0, js) or !flushJournal()) return false;
    return true;
}
fn beginTransaction() bool {
    if (!is_ext3) return true;
    if (tx_depth == 0) { tx_count = 0; tx_failed = false; }
    tx_depth += 1;
    return true;
}
fn rollbackTransaction() void {
    tx_count = 0;
    tx_failed = false;
    const sb_block: u32 = if (block_size == 1024) 1 else 0;
    const sb_off: usize = if (block_size == 1024) 0 else 1024;
    var sb: Block = undefined;
    if (rawReadBlock(sb_block, &sb)) { free_blocks = get32(&sb, sb_off + 12); free_inodes = get32(&sb, sb_off + 16); }
    const gd_block: u32 = if (block_size == 1024) 2 else 1;
    var gd: Block = undefined;
    if (rawReadBlock(gd_block, &gd)) { block_bitmap = get32(&gd, 0); inode_bitmap = get32(&gd, 4); inode_table = get32(&gd, 8); }
}
fn commitTransaction() bool {
    if (tx_count == 0) return true;
    if (tx_count + 2 >= journal_maxlen - journal_first or tx_count > (block_size - 20) / 8) { last_write_error = 6; return false; }
    var journal_ino: [256]u8 = undefined;
    if (!ata.flushCache(device)) { last_write_error = 19; return false; }
    if (!setRecoveryFlag()) { last_write_error = 20; return false; }
    if (!journal_external and !inode(journal_inode_number, &journal_ino)) { last_write_error = 8; return false; }
    var js: Block = undefined;
    if (!journalRead(&journal_ino, 0, &js)) { last_write_error = 9; return false; }
    const sequence = getBe32(&js, 24);
    putBe32(&js, 28, journal_first);
    if (!journalWrite(&journal_ino, 0, &js) or !flushJournal()) { last_write_error = 10; return false; }
    var desc: Block = @splat(0);
    putBe32(&desc, 0, jbd_magic); putBe32(&desc, 4, jbd_descriptor); putBe32(&desc, 8, sequence);
    for (0..tx_count) |i| {
        const off = 12 + i * 8;
        putBe32(&desc, off, tx_blocks[i]);
        const flags: u16 = jbd_tag_same_uuid | if (i + 1 == tx_count) jbd_tag_last else 0;
        putBe16(&desc, off + 6, flags);
    }
    var position = journal_first;
    if (!journalWrite(&journal_ino, position, &desc)) { last_write_error = 11; return false; }
    var transaction_checksum: u32 = 0xffffffff;
    if ((journal_compat & jbd_checksum_feature) != 0) transaction_checksum = journalCrc32Block(transaction_checksum, &desc);
    position = journalNext(position);
    for (0..tx_count) |i| {
        var image = tx_images[i];
        if (getBe32(&image, 0) == jbd_magic) putBe32(&image, 0, 0);
        if (!journalWrite(&journal_ino, position, &image)) { last_write_error = 12; return false; }
        if ((journal_compat & jbd_checksum_feature) != 0) transaction_checksum = journalCrc32Block(transaction_checksum, &image);
        position = journalNext(position);
    }
    if (!flushJournal()) { last_write_error = 13; return false; }
    var commit: Block = @splat(0);
    putBe32(&commit, 0, jbd_magic); putBe32(&commit, 4, jbd_commit); putBe32(&commit, 8, sequence);
    if ((journal_compat & jbd_checksum_feature) != 0) { commit[12] = 1; commit[13] = 4; putBe32(&commit, 16, transaction_checksum); }
    if (!journalWrite(&journal_ino, position, &commit) or !flushJournal()) { last_write_error = 14; return false; }
    for (0..tx_count) |i| if (!rawWriteBlock(tx_blocks[i], &tx_images[i])) { last_write_error = 15; return false; };
    if (!ata.flushCache(device)) { last_write_error = 16; return false; }
    putBe32(&js, 24, sequence +% 1); putBe32(&js, 28, 0);
    if (!journalWrite(&journal_ino, 0, &js) or !flushJournal()) { last_write_error = 17; return false; }
    if (!clearRecoveryFlag()) { last_write_error = 18; return false; }
    journal_sequence = sequence +% 1;
    tx_count = 0;
    return true;
}
fn endTransaction(success: bool) bool {
    if (!is_ext3) return success;
    if (!success) panic_handler.trace("ext3: metadata operation staging failed");
    if (!success) tx_failed = true;
    if (tx_depth == 0) return false;
    tx_depth -= 1;
    if (tx_depth != 0) return success and !tx_failed;
    if (tx_failed) { rollbackTransaction(); return false; }
    if (!commitTransaction()) {
        panic_handler.trace("ext3: journal commit failed");
        var message: [40]u8 = undefined;
        panic_handler.trace(std.fmt.bufPrint(&message, "ext3 commit stage {d}", .{last_write_error}) catch "ext3 commit stage unknown");
        rollbackTransaction();
        return false;
    }
    return true;
}
fn updateSuperCounters() bool {
    const sb_block: u32 = if (block_size == 1024) 1 else 0;
    const sb_off: usize = if (block_size == 1024) 0 else 1024;
    var sb: Block = undefined;
    if (!readBlock(sb_block, &sb)) return false;
    put32(&sb, sb_off + 12, free_blocks);
    put32(&sb, sb_off + 16, free_inodes);
    return writeBlock(sb_block, &sb);
}
fn enableLargeFileFeature() bool {
    const sb_block: u32 = if (block_size == 1024) 1 else 0;
    const sb_off: usize = if (block_size == 1024) 0 else 1024;
    var sb: Block = undefined;
    if (!readBlock(sb_block, &sb)) return false;
    const feature_offset = sb_off + 100;
    const features = get32(&sb, feature_offset);
    if ((features & 2) != 0) return true;
    put32(&sb, feature_offset, features | 2);
    return writeBlock(sb_block, &sb);
}
fn allocBlock() ?u32 {
    if (free_blocks == 0) return null;
    for (0..group_count) |group_idx| {
        const group: u32 = @intCast(group_idx);
        var gd: [32]u8 = undefined;
        if (!groupDescriptor(group, &gd) or get16(&gd, 12) == 0) continue;
        const bitmap_block = get32(&gd, 0);
        var map: Block = undefined;
        if (!readBlock(bitmap_block, &map)) return null;
        const group_start = first_data_block + group * blocks_per_group;
        if (group_start >= blocks) continue;
        const group_blocks = @min(blocks - group_start, blocks_per_group);
        for (0..group_blocks) |bit| {
            const mask = @as(u8, 1) << @as(u3, @intCast(bit % 8));
            if ((map[bit / 8] & mask) != 0) continue;
            map[bit / 8] |= mask;
            if (!writeBlock(bitmap_block, &map)) return null;
            free_blocks -= 1;
            put16(&gd, 12, get16(&gd, 12) - 1);
            if (!setGroupDescriptor(group, &gd) or !updateSuperCounters()) return null;
            return group_start + @as(u32, @intCast(bit));
        }
    }
    return null;
}
fn allocInode() ?u32 {
    if (free_inodes == 0) return null;
    for (0..group_count) |group_idx| {
        const group: u32 = @intCast(group_idx);
        var gd: [32]u8 = undefined;
        if (!groupDescriptor(group, &gd) or get16(&gd, 14) == 0) continue;
        const bitmap_block = get32(&gd, 4);
        var map: Block = undefined;
        if (!readBlock(bitmap_block, &map)) return null;
        if (group * inodes_per_group >= inodes) continue;
        const group_inodes = @min(inodes - group * inodes_per_group, inodes_per_group);
        for (0..group_inodes) |bit| {
            const mask = @as(u8, 1) << @as(u3, @intCast(bit % 8));
            if ((map[bit / 8] & mask) != 0) continue;
            map[bit / 8] |= mask;
            if (!writeBlock(bitmap_block, &map)) return null;
            free_inodes -= 1;
            put16(&gd, 14, get16(&gd, 14) - 1);
            if (!setGroupDescriptor(group, &gd) or !updateSuperCounters()) return null;
            return group * inodes_per_group + @as(u32, @intCast(bit)) + 1;
        }
    }
    return null;
}
fn find(parent:u32,name:[]const u8) ?u32 {
    var ino:[256]u8=undefined; if(!inode(parent,&ino))return null; const size=get32(&ino,4); var pos:u32=0;
    while(pos<size){const blk=dataBlock(&ino,pos/block_size) orelse return null; var b:Block=undefined;if(!readBlock(blk,&b))return null;
        var off:usize=@intCast(pos%block_size); while(off+8<=block_size and pos<size){const nlen:u8=if(has_filetype)b[off+6] else @truncate(get16(&b,off+6));const rec=get16(&b,off+4); if(rec<8 or off+rec>block_size)return null;
            if(get32(&b,off)!=0 and nlen>0 and nlen<=rec-8 and nlen==name.len and stdEql(b[off+8..][0..nlen],name))return get32(&b,off);
            off+=rec; pos+=rec; if(off==block_size)break;
        }
    } return null;
}
fn stdEql(a:[]const u8,b:[]const u8)bool { if(a.len!=b.len)return false; for(a,b)|x,y|if(x!=y)return false; return true; }
fn nameBytes(entry:*Entry, name:[]const u8) void { const n=@min(name.len,64); @memcpy(entry.name[0..n],name[0..n]); entry.name_len=@intCast(n); }
pub fn listDirectory(dir:u32,out:[]Entry)usize {
    var ino:[256]u8=undefined;if(!inode(dir,&ino))return 0;const size=get32(&ino,4);var pos:u32=0;var count:usize=0;
    while(pos<size and count<out.len){const blk=dataBlock(&ino,pos/block_size) orelse break;var b:Block=undefined;if(!readBlock(blk,&b))break;var off:usize=@intCast(pos%block_size);
        while(off+8<=block_size and pos<size and count<out.len){const rec=get16(&b,off+4);const nl:u8=if(has_filetype)b[off+6] else @truncate(get16(&b,off+6));if(rec<8 or off+rec>block_size) return count;
            if(get32(&b,off)!=0 and nl>0 and nl<=rec-8 and !(nl==1 and b[off+8]=='.') and !(nl==2 and b[off+8]=='.' and b[off+9]=='.')){
                var child:[256]u8=undefined;const childno=get32(&b,off);if(inode(childno,&child)){out[count]=.{.first_cluster=childno,.size=inodeFileSize(&child),.attributes=if((get16(&child,0)&0xf000)==0x4000)0x10 else 0};nameBytes(&out[count],b[off+8..][0..nl]);count+=1;}}
            off+=rec;pos+=rec;if(off==block_size)break;
        }
    } return count;
}
pub fn listRoot(out:[]Entry)usize{return listDirectory(2,out);}
pub fn readFile(name:[]const u8,out:[]u8)?usize{return readFileAt(2,name,out);}
pub fn readFileAt(dir:u32,name:[]const u8,out:[]u8)?usize {
    const ino_no=find(dir,name) orelse return null;var ino:[256]u8=undefined;if(!inode(ino_no,&ino))return null;
    const size64=inodeFileSize(&ino);if(size64>out.len)return null;const size:usize=@intCast(size64);
    if ((get16(&ino, 0) & 0xf000) == 0xa000 and get32(&ino, 28) == 0 and size <= 60) { @memcpy(out[0..size], ino[40..][0..size]); return size; }
    var copied:usize=0;
    while(copied<size){const blk=dataBlock(&ino,@intCast(copied/block_size)) orelse return null;var b:Block=undefined;if(!readBlock(blk,&b))return null;const n=@min(block_size,size-copied);@memcpy(out[copied..][0..n],b[0..n]);copied+=n;}return size;
}
fn abortWrite(inum: u32, ino: *[256]u8, is_new: bool) bool {
    if (is_new) {
        _ = releaseInode(inum, ino);
    } else if (releaseDataBlocks(ino)) {
        _ = saveInode(inum, ino);
    }
    return false;
}
fn appendEntry(parent:u32,name:[]const u8,child:u32,kind:u8)bool {
    if(name.len==0 or name.len>255 or find(parent,name)!=null)return false;var p:[256]u8=undefined;if(!inode(parent,&p))return false;
    // Indexed ext3 directories store valid linear-directory blocks alongside
    // their htree index blocks. Clearing the index flag makes all blocks
    // available to the generic linear reader and writer without losing names.
    if ((get32(&p, 32) & 0x1000) != 0) { put32(&p, 32, get32(&p, 32) & ~@as(u32, 0x1000)); if (!saveInode(parent, &p)) return false; }
    const need:usize=(8+name.len+3)&~@as(usize,3);const size=get32(&p,4);var pos:u32=0;
    while(pos<size){const bi=pos/block_size;const blk=dataBlock(&p,bi) orelse break;var b:Block=undefined;if(!readBlock(blk,&b))return false;var off:usize=@intCast(pos%block_size);
        while(off+8<=block_size){const rec=get16(&b,off+4);if(rec<8 or off+rec>block_size)return false;const existing_need=(8+b[off+6]+3)&~@as(usize,3);
            if(get32(&b,off)==0 and rec>=need or rec>=existing_need+need){const available:usize=if(get32(&b,off)==0)rec else rec-existing_need;const dest=if(get32(&b,off)==0)off else off+existing_need;const slot=@min(available,block_size-dest);if(slot<need)break;
                if(get32(&b,off)!=0)put16(&b,off+4,@intCast(existing_need));put32(&b,dest,child);put16(&b,dest+4,@intCast(slot));b[dest+6]=@intCast(name.len);b[dest+7]=if(has_filetype)kind else 0;@memcpy(b[dest+8..][0..name.len],name);return writeBlock(blk,&b);}
            off+=rec;pos+=rec;if(off==block_size)break;
        }
    }
    const bi=(size+block_size-1)/block_size;const blk=dataBlock(&p,bi) orelse allocBlock() orelse return false;
    if(bi>=12+block_size/4)return false;if(bi>=12){var ptr=get32(&p,88);if(ptr==0){ptr=allocBlock() orelse return false;put32(&p,88,ptr);put32(&p,28,get32(&p,28)+block_size/512);if(!saveInode(parent,&p))return false;}var ib:Block=undefined;if(!readBlock(ptr,&ib))return false;put32(&ib,@as(usize,bi-12)*4,blk);if(!writeBlock(ptr,&ib))return false;}else put32(&p,40+@as(usize,bi)*4,blk);
    var b:Block=@splat(0);put32(&b,0,child);put16(&b,4,@intCast(block_size));b[6]=@intCast(name.len);b[7]=if(has_filetype)kind else 0;@memcpy(b[8..][0..name.len],name);if(!writeBlock(blk,&b))return false;
    put32(&p,4,(bi+1)*block_size);put32(&p,28,get32(&p,28)+block_size/512);return saveInode(parent,&p);
}
pub fn writeFile(name:[]const u8,data:[]const u8)bool{return writeFileAt(2,name,data);}
pub fn writeFileAt(dir: u32, name: []const u8, data: []const u8) bool {
    if (!beginTransaction()) return false;
    const result = writeFileAtImpl(dir, name, data);
    return endTransaction(result);
}
fn writeFileAtImpl(dir:u32,name:[]const u8,data:[]const u8)bool {
    last_write_error = 0; last_write_block = 0;
    const ptrs=block_size/4;
    const max_blocks: u64 = 12 + ptrs + @as(u64, ptrs) * ptrs + @as(u64, ptrs) * ptrs * ptrs;
    const max_bytes = max_blocks * block_size;
    if(name.len==0 or name.len>255 or @as(u64, data.len)>max_bytes)return false;
    const existing = find(dir, name);
    const no = existing orelse allocInode() orelse return false;
    var ino:[256]u8=undefined;
    var old_inode: [256]u8 = undefined;
    var preserve_old_data = false;
    if (existing == null) {
        @memset(&ino,0);put16(&ino,0,0x81a4);put16(&ino,26,1);
        if (!saveInode(no, &ino)) { last_write_error = 4; return abortWrite(no, &ino, true); }
    } else {
        if (!inode(no, &ino) or (get16(&ino, 0) & 0xf000) != 0x8000) { last_write_error = 4; return false; }
        if (is_ext3) {
            old_inode = ino;
            @memset(ino[40..88], 0);
            put32(&ino, 88, 0);
            put32(&ino, 92, 0);
            put32(&ino, 4, 0);
            put32(&ino, 28, 0);
            preserve_old_data = true;
        } else if (!releaseDataBlocks(&ino) or !saveInode(no, &ino)) { last_write_error = 4; return false; }
    }
    if (existing == null or !is_ext3) { if(!inode(no,&ino))return false; }
    const needed=(data.len+block_size-1)/block_size;if(needed>12+block_size/4+block_size/4*block_size/4+block_size/4*block_size/4*block_size/4)return abortWrite(no, &ino, existing == null);
    for(0..needed)|i|{const logical:u32=@intCast(i);const prior=dataBlock(&ino,logical);const blk=prior orelse allocBlock() orelse { last_write_error=1;last_write_block=logical;return abortWrite(no, &ino, existing == null); };if(prior==null and !setDataBlock(&ino,logical,blk)){last_write_error=2;last_write_block=logical;_=freeBlock(blk);return abortWrite(no, &ino, existing == null);}
        var b:Block=@splat(0);const start=i*block_size;const n=@min(block_size,data.len-start);@memcpy(b[0..n],data[start..][0..n]);if(!writeFileDataBlock(blk,&b)){last_write_error=3;last_write_block=logical;return abortWrite(no, &ino, existing == null);}}
    put32(&ino,4,@truncate(data.len));put32(&ino,108,@truncate(@as(u64, data.len)>>32));put32(&ino,28,get32(&ino,28)+@as(u32,@intCast(needed*(block_size/512))));
    if (preserve_old_data) { var old_copy = old_inode; if (!releaseDataBlocks(&old_copy)) { last_write_error = 1; return abortWrite(no, &ino, false); } }
    if (@as(u64, data.len) > 0x7fffffff and !enableLargeFileFeature()) { last_write_error = 4; return abortWrite(no, &ino, existing == null); }
    if (!saveInode(no, &ino)) { last_write_error=4;return abortWrite(no, &ino, existing == null); }
    if (existing == null and !appendEntry(dir, name, no, 1)) {
        last_write_error = 5;
        return abortWrite(no, &ino, true);
    }
    _ = ata.flushCache(device);
    return true;
}
pub fn makeDirectory(parent: u32, name: []const u8) bool {
    if (!beginTransaction()) return false;
    const result = makeDirectoryImpl(parent, name);
    return endTransaction(result);
}
fn makeDirectoryImpl(parent:u32,name:[]const u8)bool {
    if(name.len==0 or name.len>255 or find(parent,name)!=null)return false;const n=allocInode() orelse return false;const blk=allocBlock() orelse return false;
    var ino:[256]u8=@splat(0);put16(&ino,0,0x41ed);put32(&ino,4,block_size);put32(&ino,28,block_size/512);put32(&ino,40,blk);put16(&ino,26,2);if(!saveInode(n,&ino))return false;
    var b:Block=@splat(0);put32(&b,0,n);put16(&b,4,12);b[6]=1;b[7]=if(has_filetype)2 else 0;b[8]='.';put32(&b,12,parent);put16(&b,16,@intCast(block_size-12));b[18]=2;b[19]=if(has_filetype)2 else 0;b[20]='.';b[21]='.';if(!writeBlock(blk,&b))return false;
    if (!appendEntry(parent,name,n,2)) return false;
    var p: [256]u8 = undefined; if (inode(parent, &p)) { put16(&p, 26, get16(&p, 26) + 1); _ = saveInode(parent, &p); }
    _ = ata.flushCache(device);
    return true;
}
pub fn changeDirectory(parent:u32,name:[]const u8)?u32 {const n=find(parent,name) orelse return null;var ino:[256]u8=undefined;if(!inode(n,&ino) or (get16(&ino,0)&0xf000)!=0x4000)return null;return n;}
pub fn deleteFile(name:[]const u8)bool{return deleteFileAt(2,name);}
pub fn deleteFileAt(parent:u32,name:[]const u8)bool{return deleteEntryAt(parent,name);}
fn freeBlock(block: u32) bool {
    if (block < first_data_block) return false;
    const group = (block - first_data_block) / blocks_per_group;
    const bit = (block - first_data_block) % blocks_per_group;
    var gd: [32]u8 = undefined; if (!groupDescriptor(group, &gd)) return false;
    const bitmap_block = get32(&gd, 0);
    var map: Block = undefined; if (!readBlock(bitmap_block, &map)) return false;
    const mask = @as(u8, 1) << @as(u3, @intCast(bit % 8));
    if ((map[bit / 8] & mask) == 0) return true;
    map[bit / 8] &= ~mask;
    if (!writeBlock(bitmap_block, &map)) return false;
    free_blocks += 1;
    put16(&gd, 12, get16(&gd, 12) + 1);
    return setGroupDescriptor(group, &gd) and updateSuperCounters();
}
fn releaseInode(inum: u32, ino: *const [256]u8) bool {
    var copy = ino.*;
    if (!releaseDataBlocks(&copy)) return false;
    put16(&copy, 26, 0); put32(&copy, 20, 0);
    if (!saveInode(inum, &copy)) return false;
    const group = (inum - 1) / inodes_per_group;
    const bit = (inum - 1) % inodes_per_group;
    var gd: [32]u8 = undefined; if (!groupDescriptor(group, &gd)) return false;
    const bitmap_block = get32(&gd, 4);
    var bitmap: Block = undefined; if (!readBlock(bitmap_block, &bitmap)) return false;
    const mask = @as(u8, 1) << @as(u3, @intCast(bit % 8));
    if ((bitmap[bit / 8] & mask) == 0) return true;
    bitmap[bit / 8] &= ~mask;
    if (!writeBlock(bitmap_block, &bitmap)) return false;
    free_inodes += 1;
    put16(&gd, 14, get16(&gd, 14) + 1);
    return setGroupDescriptor(group, &gd) and updateSuperCounters();
}
fn releaseDataBlocks(ino: *[256]u8) bool {
    for (0..12) |index| { const block = get32(ino, 40 + index * 4); if (block != 0 and !freeBlock(block)) return false; put32(ino, 40 + index * 4, 0); }
    const single = get32(ino, 88);
    if (single != 0) {
        var table: Block = undefined; if (!readBlock(single, &table)) return false;
        for (0..block_size / 4) |index| { const block = get32(&table, index * 4); if (block != 0 and !freeBlock(block)) return false; }
        if (!freeBlock(single)) return false; put32(ino, 88, 0);
    }
    const double = get32(ino, 92);
    if (double != 0) {
        var table: Block = undefined; if (!readBlock(double, &table)) return false;
        for (0..block_size / 4) |index| {
            const leaf = get32(&table, index * 4);
            if (leaf != 0) {
                var leaves: Block = undefined; if (!readBlock(leaf, &leaves)) return false;
                for (0..block_size / 4) |ptr_index| { const block = get32(&leaves, ptr_index * 4); if (block != 0 and !freeBlock(block)) return false; }
                if (!freeBlock(leaf)) return false;
            }
        }
        if (!freeBlock(double)) return false; put32(ino, 92, 0);
    }
    const triple = get32(ino, 96);
    if (triple != 0) {
        var top: Block = undefined; if (!readBlock(triple, &top)) return false;
        for (0..block_size / 4) |top_index| {
            const middle = get32(&top, top_index * 4);
            if (middle == 0) continue;
            var mid: Block = undefined; if (!readBlock(middle, &mid)) return false;
            for (0..block_size / 4) |mid_index| {
                const leaf = get32(&mid, mid_index * 4);
                if (leaf == 0) continue;
                var leaves: Block = undefined; if (!readBlock(leaf, &leaves)) return false;
                for (0..block_size / 4) |data_index| {
                    const block = get32(&leaves, data_index * 4);
                    if (block != 0 and !freeBlock(block)) return false;
                }
                if (!freeBlock(leaf)) return false;
            }
            if (!freeBlock(middle)) return false;
        }
        if (!freeBlock(triple)) return false;
        put32(ino, 96, 0);
    }
    put32(ino, 4, 0); put32(ino, 28, 0);
    return true;
}
fn unlinkDirectoryReference(parent: u32, name: []const u8, expected_inode: u32) bool {
    var p: [256]u8 = undefined; if (!inode(parent, &p)) return false;
    const size = get32(&p, 4); var pos: u32 = 0;
    while (pos < size) {
        const blk = dataBlock(&p, pos / block_size) orelse return false; var b: Block = undefined; if (!readBlock(blk, &b)) return false;
        var off: usize = @intCast(pos % block_size);
        while (off + 8 <= block_size) {
            const rec = get16(&b, off + 4); const nl: u8 = if (has_filetype) b[off + 6] else @truncate(get16(&b, off + 6));
            if (rec < 8 or off + rec > block_size) return false;
            if (get32(&b, off) == expected_inode and nl == name.len and stdEql(b[off + 8 ..][0..nl], name)) { put32(&b, off, 0); return writeBlock(blk, &b); }
            off += rec; pos += rec; if (off == block_size) break;
        }
    }
    return false;
}
pub fn deleteEntryAt(parent: u32, name: []const u8) bool {
    const no = find(parent, name) orelse return false;
    var target: [256]u8 = undefined;
    if (!inode(no, &target)) return false;
    if ((get16(&target, 0) & 0xf000) == 0x4000) {
        // Commit child removals independently so a directory with many files
        // never exceeds the bounded JBD transaction cache.
        while (true) {
            var children: [1]Entry = @splat(.{});
            if (listDirectory(no, &children) == 0) break;
            if (!deleteEntryAt(no, children[0].name[0..children[0].name_len])) return false;
        }
    }
    if (!beginTransaction()) return false;
    const result = deleteEntryAtImpl(parent, name);
    return endTransaction(result);
}
fn deleteEntryAtImpl(parent:u32,name:[]const u8)bool {
    const no=find(parent,name) orelse return false;var target:[256]u8=undefined;if(!inode(no,&target))return false;
    if (!unlinkDirectoryReference(parent, name, no)) return false;
    const is_directory = (get16(&target, 0) & 0xf000) == 0x4000;
    if (!is_directory and get16(&target, 26) > 1) {
        put16(&target, 26, get16(&target, 26) - 1);
        if (!saveInode(no, &target)) return false;
        _ = ata.flushCache(device);
        return true;
    }
    if (is_directory) {
        var p: [256]u8 = undefined;
        if (inode(parent, &p) and get16(&p, 26) > 0) { put16(&p, 26, get16(&p, 26) - 1); _ = saveInode(parent, &p); }
    }
    const released = releaseInode(no, &target);
    _ = ata.flushCache(device);
    return released;
}
pub fn renameAt(parent: u32, old: []const u8, new: []const u8) bool {
    if (!beginTransaction()) return false;
    const result = renameAtImpl(parent, old, new);
    return endTransaction(result);
}
fn renameAtImpl(parent:u32,old:[]const u8,new:[]const u8)bool {const no=find(parent,old) orelse return false;var ino:[256]u8=undefined;if(!inode(no,&ino))return false;const typ:u8=if((get16(&ino,0)&0xf000)==0x4000)2 else 1;if(!appendEntry(parent,new,no,typ))return false;const renamed=unlinkDirectoryReference(parent,old,no);_=ata.flushCache(device);return renamed;}
