//! Filesystem selector. ext2 is preferred, with native FAT32 retained for
//! existing IDE images and FAT32 USB media.
const fat32 = @import("fat32.zig");
const fat16 = @import("fat16.zig");
const fat12 = @import("fat12.zig");
const exfat = @import("exfat.zig");
const ext3 = @import("ext3.zig");
const ext2 = @import("ext2.zig");
const apfs = @import("apfs.zig");
pub const Entry = fat32.Entry;
pub const Kind = enum { none, apfs, ext3, ext2, exfat, fat32, fat16, fat12 };
var active: Kind = .none;
var active_device: u8 = 0xff;
var primary_device: u8 = 0xff;
pub fn mountedKind() Kind { return active; }
pub fn mountedDevice() u8 { return active_device; }
pub fn primaryDevice() u8 { return primary_device; }
pub fn usbSelected() bool { return active_device == 2; }
pub fn isMounted() bool { return active != .none; }
pub fn mount() bool {
    active = .none;
    active_device = 0xff;
    primary_device = 0xff;
    // Prefer APFS, then ext2, then FAT32, while recording which physical disk
    // supplied the system volume so removable media can be switched safely.
    for (0..3) |device| if (apfs.mountDevice(@intCast(device))) { active = .apfs; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (ext3.mountDevice(@intCast(device))) { active = .ext3; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (ext2.mountDevice(@intCast(device))) { active = .ext2; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (exfat.mountDevice(@intCast(device))) { active = .exfat; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (fat32.mountDevice(@intCast(device))) { active = .fat32; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (fat16.mountDevice(@intCast(device))) { active = .fat16; active_device = @intCast(device); primary_device = active_device; return true; };
    for (0..3) |device| if (fat12.mountDevice(@intCast(device))) { active = .fat12; active_device = @intCast(device); primary_device = active_device; return true; };
    return false;
}
pub fn mountDevice(device: u8) bool {
    active = .none;
    active_device = 0xff;
    if (apfs.mountDevice(device)) { active = .apfs; active_device = device; return true; }
    if (ext3.mountDevice(device)) { active = .ext3; active_device = device; return true; }
    if (ext2.mountDevice(device)) { active = .ext2; active_device = device; return true; }
    if (exfat.mountDevice(device)) { active = .exfat; active_device = device; return true; }
    if (fat32.mountDevice(device)) { active = .fat32; active_device = device; return true; }
    if (fat16.mountDevice(device)) { active = .fat16; active_device = device; return true; }
    if (fat12.mountDevice(device)) { active = .fat12; active_device = device; return true; }
    return false;
}
pub fn mountPrimary() bool {
    if (primary_device > 2) return mount();
    return mountDevice(primary_device);
}
pub fn mountUsb() bool { return mountDevice(2); }
pub fn rootCluster() u32 { return if (active == .apfs) apfs.rootCluster() else if (active == .ext3) ext3.rootCluster() else if (active == .ext2) ext2.rootCluster() else if (active == .exfat) exfat.rootCluster() else if (active == .fat16) fat16.rootCluster() else if (active == .fat12) fat12.rootCluster() else fat32.rootCluster(); }
pub fn listRoot(out: []Entry) usize { return listDirectory(rootCluster(), out); }
pub fn listDirectory(dir: u32, out: []Entry) usize { return if (active == .apfs) apfs.listDirectory(dir, out) else if (active == .ext3) ext3.listDirectory(dir, out) else if (active == .ext2) ext2.listDirectory(dir, out) else if (active == .exfat) exfat.listDirectory(dir, out) else if (active == .fat16) fat16.listDirectory(dir, out) else if (active == .fat12) fat12.listDirectory(dir, out) else if (active == .fat32) fat32.listDirectory(dir, out) else 0; }
pub fn readFile(name: []const u8, out: []u8) ?usize { return readFileAt(rootCluster(), name, out); }
pub fn readFileAt(dir: u32, name: []const u8, out: []u8) ?usize { return if (active == .apfs) apfs.readFileAt(dir, name, out) else if (active == .ext3) ext3.readFileAt(dir, name, out) else if (active == .ext2) ext2.readFileAt(dir, name, out) else if (active == .exfat) exfat.readFileAt(dir, name, out) else if (active == .fat16) fat16.readFileAt(dir, name, out) else if (active == .fat12) fat12.readFileAt(dir, name, out) else if (active == .fat32) fat32.readFileAt(dir, name, out) else null; }
pub fn writeFile(name: []const u8, data: []const u8) bool { return writeFileAt(rootCluster(), name, data); }
pub fn writeFileAt(dir: u32, name: []const u8, data: []const u8) bool { return if (active == .apfs) apfs.writeFileAt(dir, name, data) else if (active == .ext3) ext3.writeFileAt(dir, name, data) else if (active == .ext2) ext2.writeFileAt(dir, name, data) else if (active == .exfat) exfat.writeFileAt(dir, name, data) else if (active == .fat16) fat16.writeFileAt(dir, name, data) else if (active == .fat12) fat12.writeFileAt(dir, name, data) else if (active == .fat32) fat32.writeFileAt(dir, name, data) else false; }
pub fn deleteFile(name: []const u8) bool { return deleteFileAt(rootCluster(), name); }
pub fn deleteFileAt(dir: u32, name: []const u8) bool { return if (active == .apfs) apfs.deleteFileAt(dir, name) else if (active == .ext3) ext3.deleteFileAt(dir, name) else if (active == .ext2) ext2.deleteFileAt(dir, name) else if (active == .exfat) exfat.deleteFileAt(dir, name) else if (active == .fat16) fat16.deleteFileAt(dir, name) else if (active == .fat12) fat12.deleteFileAt(dir, name) else if (active == .fat32) fat32.deleteFileAt(dir, name) else false; }
pub fn deleteEntryAt(dir: u32, name: []const u8) bool { return if (active == .apfs) apfs.deleteEntryAt(dir, name) else if (active == .ext3) ext3.deleteEntryAt(dir, name) else if (active == .ext2) ext2.deleteEntryAt(dir, name) else if (active == .exfat) exfat.deleteEntryAt(dir, name) else if (active == .fat16) fat16.deleteEntryAt(dir, name) else if (active == .fat12) fat12.deleteEntryAt(dir, name) else if (active == .fat32) fat32.deleteEntryAt(dir, name) else false; }
pub fn renameAt(dir: u32, old: []const u8, new: []const u8) bool { return if (active == .apfs) apfs.renameAt(dir, old, new) else if (active == .ext3) ext3.renameAt(dir, old, new) else if (active == .ext2) ext2.renameAt(dir, old, new) else if (active == .exfat) exfat.renameAt(dir, old, new) else if (active == .fat16) fat16.renameAt(dir, old, new) else if (active == .fat12) fat12.renameAt(dir, old, new) else if (active == .fat32) fat32.renameAt(dir, old, new) else false; }
pub fn changeDirectory(dir: u32, name: []const u8) ?u32 { return if (active == .apfs) apfs.changeDirectory(dir, name) else if (active == .ext3) ext3.changeDirectory(dir, name) else if (active == .ext2) ext2.changeDirectory(dir, name) else if (active == .exfat) exfat.changeDirectory(dir, name) else if (active == .fat16) fat16.changeDirectory(dir, name) else if (active == .fat12) fat12.changeDirectory(dir, name) else if (active == .fat32) fat32.changeDirectory(dir, name) else null; }
pub fn makeDirectory(dir: u32, name: []const u8) bool { return if (active == .apfs) apfs.makeDirectory(dir, name) else if (active == .ext3) ext3.makeDirectory(dir, name) else if (active == .ext2) ext2.makeDirectory(dir, name) else if (active == .exfat) exfat.makeDirectory(dir, name) else if (active == .fat16) fat16.makeDirectory(dir, name) else if (active == .fat12) fat12.makeDirectory(dir, name) else if (active == .fat32) fat32.makeDirectory(dir, name) else false; }
