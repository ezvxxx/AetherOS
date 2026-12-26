const std = @import("std");
const s = @import("../system/state.zig");
const fs = @import("../fs/storage.zig");
const lang = @import("aetherlang.zig");
const notifications = @import("../system/notifications.zig");

pub fn directory(create: bool) ?u32 {
    if (!s.fs_mounted) return null;
    const home = fs.changeDirectory(fs.rootCluster(), "home") orelse return null;
    var n: usize = 0;
    while (n < s.account_name.len and s.account_name[n] != 0) : (n += 1) {}
    const account = fs.changeDirectory(home, s.account_name[0..n]) orelse return null;
    if (fs.changeDirectory(account, "Applications")) |dir| return dir;
    if (!create or !fs.makeDirectory(account, "Applications")) return null;
    return fs.changeDirectory(account, "Applications");
}
pub fn list(out: []fs.Entry) usize {
    const dir = directory(false) orelse return 0;
    var entries: [64]fs.Entry = undefined;
    const count = fs.listDirectory(dir, &entries);
    var n: usize = 0;
    for (entries[0..count]) |item| {
        const name = item.name[0..item.name_len];
        if ((item.attributes & 0x10) == 0 and name.len >= 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".ath") and n < out.len) {
            out[n] = item;
            n += 1;
        }
    }
    return n;
}
pub fn install(source: u32, name: []const u8) bool {
    const len = fs.readFileAt(source, name, &lang.artifact) orelse return false;
    if (lang.inspectPackage(lang.artifact[0..len]) == null) return false;
    const dir = directory(true) orelse return false;
    return fs.writeFileAt(dir, name, lang.artifact[0..len]);
}
pub fn remove(name: []const u8) bool {
    const dir = directory(false) orelse return false;
    return fs.deleteFileAt(dir, name);
}
pub fn run(name: []const u8) ?u32 {
    const dir = directory(false) orelse return null;
    const len = fs.readFileAt(dir, name, &lang.artifact) orelse return null;
    return lang.startTask(name, lang.artifact[0..len]);
}
pub fn report(success: bool, ok: []const u8, fail: []const u8) void {
    notifications.show(if (success) ok else fail);
}
