//! ext3 filesystem entry points. ext3 shares ext2 inode/block structures while
//! ext2.zig provides the JBD journal recovery and transaction layer.
const ext = @import("ext2.zig");
pub const Entry = ext.Entry;
pub const rootCluster = ext.rootCluster;
pub const isMounted = ext.isMounted;
pub fn mountDevice(device: u8) bool { return ext.mountExt3Device(device); }
pub fn listRoot(out: []Entry) usize { return ext.listRoot(out); }
pub fn listDirectory(dir: u32, out: []Entry) usize { return ext.listDirectory(dir, out); }
pub fn readFile(name: []const u8, out: []u8) ?usize { return ext.readFile(name, out); }
pub fn readFileAt(dir: u32, name: []const u8, out: []u8) ?usize { return ext.readFileAt(dir, name, out); }
pub fn writeFile(name: []const u8, data: []const u8) bool { return ext.writeFile(name, data); }
pub fn writeFileAt(dir: u32, name: []const u8, data: []const u8) bool { return ext.writeFileAt(dir, name, data); }
pub fn deleteFile(name: []const u8) bool { return ext.deleteFile(name); }
pub fn deleteFileAt(dir: u32, name: []const u8) bool { return ext.deleteFileAt(dir, name); }
pub fn deleteEntryAt(dir: u32, name: []const u8) bool { return ext.deleteEntryAt(dir, name); }
pub fn renameAt(dir: u32, old: []const u8, new: []const u8) bool { return ext.renameAt(dir, old, new); }
pub fn changeDirectory(dir: u32, name: []const u8) ?u32 { return ext.changeDirectory(dir, name); }
pub fn makeDirectory(dir: u32, name: []const u8) bool { return ext.makeDirectory(dir, name); }
