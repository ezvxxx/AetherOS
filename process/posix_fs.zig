//! Bounded regular-file descriptors for the AetherOS POSIX ABI.
const std = @import("std");
const fs = @import("../fs/storage.zig");
pub const max_file = 64 * 1024;
pub const max_path = 256;
pub const fd_count = 16;
pub const Error = error{ NoDevice, NoEntry, Exists, IsDirectory, NotDirectory, BadFd, Invalid, TooLarge, Io, TooMany, Access };
const File = struct {
    used: bool = false,
    parent: u32 = 0,
    name: [255]u8 = @splat(0),
    len: usize = 0,
    offset: usize = 0,
    readable: bool = false,
    writable: bool = false,
    append: bool = false,
};
pub const Table = struct {
    files: [fd_count]File = @splat(.{}),
    standard_open: [3]bool = @splat(true),
};
// Filesystem drivers currently read and replace whole files. Access is
// serialized by the interrupt gate on the boot CPU.
var scratch: [max_file]u8 = undefined;
var entries_scratch: [64]fs.Entry = undefined;

fn lookup(parent: u32, name: []const u8) ?fs.Entry {
    const count = fs.listDirectory(parent, &entries_scratch);
    for (entries_scratch[0..count]) |entry| {
        if (std.mem.eql(u8, entry.name[0..entry.name_len], name)) return entry;
    }
    return null;
}

fn resolve(path: []const u8) Error!struct { parent: u32, name: []const u8 } {
    if (!fs.isMounted()) return error.NoDevice;
    if (path.len == 0 or path.len >= max_path) return error.Invalid;
    var parts: [32][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (count != 0) count -= 1;
            continue;
        }
        if (count == parts.len or part.len > 255) return error.Invalid;
        parts[count] = part;
        count += 1;
    }
    if (count == 0) return error.IsDirectory;
    var dir = fs.rootCluster();
    for (parts[0 .. count - 1]) |part| {
        const entry = lookup(dir, part) orelse return error.NoEntry;
        if ((entry.attributes & 0x10) == 0) return error.NotDirectory;
        dir = fs.changeDirectory(dir, part) orelse return error.Io;
    }
    return .{ .parent = dir, .name = parts[count - 1] };
}

pub fn remove(path: []const u8, directory: bool) Error!void {
    const target = try resolve(path);
    const entry = lookup(target.parent, target.name) orelse return error.NoEntry;
    const is_dir = (entry.attributes & 0x10) != 0;
    if (is_dir != directory) return if (is_dir) error.IsDirectory else error.NotDirectory;
    if (is_dir) {
        const child = fs.changeDirectory(target.parent, target.name) orelse return error.Io;
        const count = fs.listDirectory(child, &entries_scratch);
        if (count == entries_scratch.len) return error.Access;
        for (entries_scratch[0..count]) |item| {
            const name = item.name[0..item.name_len];
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) return error.Access;
        }
    }
    if (!fs.deleteEntryAt(target.parent, target.name)) return error.Io;
}
pub fn mkdir(path: []const u8) Error!void {
    const target = try resolve(path);
    if (lookup(target.parent, target.name) != null) return error.Exists;
    if (!fs.makeDirectory(target.parent, target.name)) return error.Io;
}
pub fn rename(old: []const u8, new: []const u8) Error!void {
    const source = try resolve(old);
    const target = try resolve(new);
    if (source.parent != target.parent) return error.Invalid;
    if (lookup(source.parent, source.name) == null) return error.NoEntry;
    if (std.mem.eql(u8, source.name, target.name)) return;
    if (lookup(target.parent, target.name) != null) return error.Exists;
    if (!fs.renameAt(source.parent, source.name, target.name)) return error.Io;
}

pub fn open(table: *Table, path: []const u8, flags: u64, allow_write: bool) Error!usize {
    // Linux x86-64 O_RDONLY/WRONLY/RDWR, CREAT, EXCL, TRUNC, APPEND.
    const supported: u64 = 3 | 0x40 | 0x80 | 0x200 | 0x400;
    if ((flags & ~supported) != 0 or (flags & 3) == 3) return error.Invalid;
    const writable = (flags & 3) != 0;
    const readable = (flags & 3) != 1;
    if ((writable or (flags & (0x40 | 0x200 | 0x400)) != 0) and !allow_write) return error.Access;
    if (!writable and (flags & 0x200) != 0) return error.Invalid;
    var fd: usize = 3;
    while (fd < fd_count and table.files[fd].used) : (fd += 1) {}
    if (fd == fd_count) return error.TooMany;
    const target = try resolve(path);
    const existing = lookup(target.parent, target.name);
    if (existing) |entry| {
        if ((flags & 0xc0) == 0xc0) return error.Exists;
        if ((entry.attributes & 0x10) != 0) return error.IsDirectory;
        if ((flags & 0x200) != 0 and !fs.writeFileAt(target.parent, target.name, "")) return error.Io;
    } else {
        if ((flags & 0x40) == 0) return error.NoEntry;
        if (!fs.writeFileAt(target.parent, target.name, "")) return error.Io;
    }
    var file = File{ .used = true, .parent = target.parent, .len = target.name.len,
        .readable = readable, .writable = writable, .append = (flags & 0x400) != 0 };
    @memcpy(file.name[0..file.len], target.name);
    table.files[fd] = file;
    return fd;
}

fn get(table: *Table, fd: u64) Error!*File {
    if (fd < 3 or fd >= fd_count or !table.files[@intCast(fd)].used) return error.BadFd;
    return &table.files[@intCast(fd)];
}
fn load(file: *File) Error!usize {
    const name = file.name[0..file.len];
    const entry = lookup(file.parent, name) orelse return error.NoEntry;
    if (entry.size > max_file) return error.TooLarge;
    const size: usize = @intCast(entry.size);
    const actual = fs.readFileAt(file.parent, name, &scratch) orelse return error.Io;
    if (actual != size) return error.Io;
    return size;
}
pub fn close(table: *Table, fd: u64) Error!void {
    const file = try get(table, fd);
    file.* = .{};
}
pub fn read(table: *Table, fd: u64, dest: []u8) Error!usize {
    const file = try get(table, fd);
    if (!file.readable) return error.BadFd;
    const size = try load(file);
    if (file.offset >= size) return 0;
    const amount = @min(dest.len, size - file.offset);
    @memcpy(dest[0..amount], scratch[file.offset..][0..amount]);
    file.offset += amount;
    return amount;
}
pub fn write(table: *Table, fd: u64, data: []const u8) Error!usize {
    const file = try get(table, fd);
    if (!file.writable) return error.BadFd;
    const size = try load(file);
    const offset = if (file.append) size else file.offset;
    if (offset > max_file or data.len > max_file - offset) return error.TooLarge;
    if (offset > size) @memset(scratch[size..offset], 0);
    @memcpy(scratch[offset..][0..data.len], data);
    const end = @max(size, offset + data.len);
    if (!fs.writeFileAt(file.parent, file.name[0..file.len], scratch[0..end])) return error.Io;
    file.offset = offset + data.len;
    return data.len;
}
pub fn seek(table: *Table, fd: u64, displacement: i64, whence: u64) Error!usize {
    const file = try get(table, fd);
    const base: usize = switch (whence) { 0 => 0, 1 => file.offset, 2 => try load(file), else => return error.Invalid };
    const result = @as(i128, @intCast(base)) + displacement;
    if (result < 0 or result > max_file) return error.Invalid;
    file.offset = @intCast(result);
    return file.offset;
}
