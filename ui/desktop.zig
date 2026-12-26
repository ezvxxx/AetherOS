const std = @import("std");
const s = @import("../system/state.zig");
const canvas = @import("../graphics/canvas.zig");
const smp = @import("../arch/smp.zig");
const virtio_gpu = @import("../drivers/virtio_gpu.zig");
const font = @import("../graphics/font.zig");
const fat32 = @import("../fs/storage.zig");
const pmm = @import("../memory/pmm.zig");
const vm = @import("../memory/vm.zig");
const editor = @import("../shell/editor.zig");
const browser = @import("browser.zig");
const acpi = @import("../drivers/acpi.zig");
const bmp = @import("../graphics/bmp.zig");
const image_loader = @import("../graphics/image.zig");
const viewer = @import("../graphics/viewer.zig");
const media = @import("../graphics/media.zig");
const game = @import("game.zig");
const notifications = @import("../system/notifications.zig");
const usb = @import("../drivers/usb.zig");
const audio = @import("../drivers/audio.zig");
const wifi = @import("../drivers/wifi.zig");
const aetherlang = @import("../apps/aetherlang.zig");
const media_player = @import("../apps/media_player.zig");
const zip_tool = @import("../apps/zip_tool.zig");
const search = @import("../apps/search.zig");
const brand = @import("../graphics/brand.zig");
const calculator = @import("../apps/calculator.zig");
const packages = @import("../apps/package_manager.zig");
const package_ui = @import("../apps/package_manager_ui.zig");
const clipboard = @import("../apps/clipboard_history.zig");
const disk_manager = @import("../apps/disk_manager.zig");

pub var start_search: [40]u8 = @splat(0);
pub var start_search_len: usize = 0;
const menu_apps = [_]s.App{ .terminal, .files, .settings, .editor, .system, .browser, .image_viewer, .game, .accounts, .aether_studio, .media_player, .zip_tool, .task_manager, .network_status, .about, .calculator, .package_manager, .disk_manager };

const Shortcut = struct { app: s.App, x: u64, y: u64, name: [32]u8 = @splat(0), name_len: u8 = 0 };
const shortcut_capacity = 12;
const desktop_origin_x: u64 = 24;
const desktop_origin_y: u64 = 32;
const desktop_item_width: u64 = 96;

fn desktopCellWidth() u64 {
    return switch (s.desktop_spacing) { 1 => 104, 2 => 128, else => 112 };
}

fn desktopCellHeight() u64 {
    return switch (s.desktop_spacing) { 1 => 88, 2 => 112, else => 96 };
}

const DesktopMenu = enum { none, background, shortcut, desktop_file, explorer_entry, explorer_background, app_picker };
const app_task_first_slot = 16;
var task_manager_selection: ?usize = null;
var quick_settings_open = false;
var notification_center_open = false;
var notification_page: usize = 0;
var previous_volume: u8 = 50;
const notification_page_size: usize = 4;
var volume_slider_dragging = false;
var studio_examples_open = false;
var studio_completion_selected: usize = 0;
var studio_completion_dismissed = false;
var studio_completion_dismissed_cursor: usize = 0;
var studio_completion_dismissed_len: usize = 0;
var studio_completion_forced = false;
var studio_completion_forced_cursor: usize = 0;
var studio_completion_forced_len: usize = 0;
var studio_completion_last_cursor: usize = 0;
var studio_completion_last_len: usize = 0;
var studio_completion_has_snapshot = false;
var shortcuts: [shortcut_capacity]Shortcut = undefined;
var shortcut_count: usize = 0;
var desktop_files: [32]fat32.Entry = undefined;
var desktop_file_count: usize = 0;
const DesktopFilePosition = struct { x: u64 = 0, y: u64 = 0 };
var desktop_file_positions: [32]DesktopFilePosition = @splat(.{});
var dragging_file: ?usize = null;
var menu_file: usize = 0;
var desktop_menu: DesktopMenu = .none;
var menu_x: u64 = 0;
var desktop_menu_y: u64 = 0;
var menu_shortcut: usize = 0;
var dragging_shortcut: ?usize = null;
var shortcut_dragged = false;
var shortcut_press_x: u64 = 0;
var shortcut_press_y: u64 = 0;
var shortcut_origin_x: u64 = 0;
var shortcut_origin_y: u64 = 0;
var selected_shortcut: ?usize = null;
var last_shortcut_click: ?usize = null;
var last_shortcut_click_tick: u64 = 0;
var pending_shortcut_x: u64 = desktop_origin_x;
var pending_shortcut_y: u64 = desktop_origin_y;
var pending_file_click: ?usize = null;
var renaming_shortcut: ?usize = null;
var rename_buffer: [255]u8 = @splat(0);
var rename_len: usize = 0;
var renaming_file = false;
var explorer_target: fat32.Entry = .{};
var explorer_target_directory: u32 = 2;
var explorer_drag_entry: ?fat32.Entry = null;
var explorer_drag_directory: u32 = 0;
var explorer_drag_source_window: usize = 0;
var explorer_drag_press_x: u64 = 0;
var explorer_drag_press_y: u64 = 0;
var explorer_dragged = false;
var selected_explorer_entry: ?fat32.Entry = null;
var selected_explorer_directory: u32 = 0;
var last_explorer_click: ?fat32.Entry = null;
var last_explorer_click_directory: u32 = 0;
var last_explorer_click_tick: u64 = 0;
const ClipboardEntry = struct { entry: fat32.Entry, directory: u32, cut: bool };
var file_clipboard: ?ClipboardEntry = null;
var properties_entry: ?fat32.Entry = null;
var properties_open = false;

const copy_depth_limit = 8;
var copy_scratch: [copy_depth_limit][256]fat32.Entry = undefined;

pub fn pasteClipboardInto(directory: u32) bool {
    const pending = file_clipboard orelse {
        notifications.show("Clipboard is empty");
        return false;
    };
    if (pending.cut and pending.directory == directory) {
        file_clipboard = null;
        notifications.show("Item is already in this folder");
        return false;
    }
    var target_name: [255]u8 = @splat(0);
    const target = if (pending.cut) pending.entry.name[0..pending.entry.name_len] else uniqueCopyName(directory, pending.entry.name[0..pending.entry.name_len], &target_name) orelse {
        notifications.show("Could not create a copy name");
        return false;
    };
    if (!copyEntry(pending.directory, directory, pending.entry, target, 0)) {
        notifications.show("Copy failed; check available disk space");
        return false;
    }
    if (pending.cut) {
        if (!fat32.deleteEntryAt(pending.directory, pending.entry.name[0..pending.entry.name_len])) {
            notifications.show("Copied, but could not remove the original");
            return false;
        }
        file_clipboard = null;
    }
    notifications.show(if (pending.cut) "Item moved" else "Item copied");
    refreshFileViews();
    return true;
}

pub fn copyExplorerSelection(cut: bool) void {
    if (explorer_target.name_len == 0) {
        notifications.show("Right-click an item first");
        return;
    }
    file_clipboard = .{ .entry = explorer_target, .directory = explorer_target_directory, .cut = cut };
    notifications.show(if (cut) "Item ready to move" else "Item copied to clipboard");
}

fn uniqueCopyName(directory: u32, original: []const u8, output: *[255]u8) ?[]const u8 {
    var entries: [256]fat32.Entry = undefined;
    const count = fat32.listDirectory(directory, &entries);
    var suffix: u32 = 1;
    while (suffix < 1000) : (suffix += 1) {
        const candidate = std.fmt.bufPrint(output, "Copy ({d}) {s}", .{ suffix, original }) catch return null;
        var exists = false;
        for (entries[0..count]) |entry| if (std.ascii.eqlIgnoreCase(entry.name[0..entry.name_len], candidate)) {
            exists = true;
            break;
        };
        if (!exists) return candidate;
    }
    return null;
}

fn copyEntry(source_directory: u32, destination_directory: u32, entry: fat32.Entry, destination_name: []const u8, depth: usize) bool {
    if (depth >= copy_depth_limit) return false;
    if ((entry.attributes & 0x10) != 0) {
        if (!fat32.makeDirectory(destination_directory, destination_name)) return false;
        const source_child = fat32.changeDirectory(source_directory, entry.name[0..entry.name_len]) orelse return false;
        const destination_child = fat32.changeDirectory(destination_directory, destination_name) orelse return false;
        const count = fat32.listDirectory(source_child, &copy_scratch[depth]);
        for (copy_scratch[depth][0..count]) |child| {
            if (std.mem.eql(u8, child.name[0..child.name_len], ".") or std.mem.eql(u8, child.name[0..child.name_len], "..")) continue;
            if (!copyEntry(source_child, destination_child, child, child.name[0..child.name_len], depth + 1)) return false;
        }
        return true;
    }
    const size: usize = @intCast(entry.size);
    if (size == 0) return fat32.writeFileAt(destination_directory, destination_name, "");
    const page_count = (size + pmm.page_size - 1) / pmm.page_size;
    const buffer = vm.allocatePages(page_count) orelse return false;
    defer for (0..page_count) |page| vm.freePage(@intFromPtr(buffer) + @as(u64, @intCast(page)) * pmm.page_size);
    const data = buffer[0..size];
    const read_size = fat32.readFileAt(source_directory, entry.name[0..entry.name_len], data) orelse return false;
    if (read_size != size) return false;
    return fat32.writeFileAt(destination_directory, destination_name, data);
}

fn openProperties(entry: fat32.Entry) void {
    properties_entry = entry;
    properties_open = true;
    desktop_menu = .none;
}

fn refreshFileViews() void {
    s.fs_entry_count = fat32.listDirectory(s.fs_current_directory, &s.fs_entries);
    if (search.query_len != 0) search.execute(s.fs_current_directory);
    if (!fat32.usbSelected()) refreshDesktopFiles();
}

fn resetMountedFilesystemView(mounted: bool) void {
    s.fs_mounted = mounted;
    s.fs_current_directory = if (mounted) fat32.rootCluster() else 2;
    s.fs_current_path = @splat(0);
    s.fs_current_path[0] = '/';
    s.fs_current_path_len = 1;
    s.fs_entry_count = if (mounted) fat32.listDirectory(s.fs_current_directory, &s.fs_entries) else 0;
    s.scroll_offset = 0;
    search.reset();
    if (mounted and !fat32.usbSelected()) refreshDesktopFiles();
}

pub fn usbStorageRemoved() void {
    const restored = fat32.mountPrimary();
    resetMountedFilesystemView(restored);
    notifications.show(if (restored) "USB removed; returned to system disk" else "USB removed; no disk is available");
}

pub fn ejectUsbStorage() void {
    if (!usb.storageReady()) {
        notifications.show("No USB storage device is connected");
        return;
    }
    if (fat32.primaryDevice() == 2) {
        notifications.show("Cannot eject the disk AetherOS is running from");
        return;
    }
    if (fat32.usbSelected()) {
        if (!usb.flushStorage()) {
            notifications.show("Could not flush USB drive; eject cancelled");
            return;
        }
        if (!fat32.mountPrimary()) {
            notifications.show("Could not switch back to the system disk");
            return;
        }
        resetMountedFilesystemView(true);
    }
    if (!usb.ejectStorage()) {
        notifications.show("USB eject failed; the device is still active");
        return;
    }
    notifications.show("USB drive safely ejected");
}

fn selectFilesystemVolume(use_usb: bool) void {
    if (use_usb) {
        if (!usb.storageReady()) {
            notifications.show("No USB storage device is connected");
            return;
        }
        if (!fat32.mountUsb()) {
            _ = fat32.mountPrimary();
            notifications.show("USB drive has no supported filesystem");
            return;
        }
    } else {
        if (fat32.usbSelected()) _ = usb.flushStorage();
        if (!fat32.mountPrimary()) {
            notifications.show("System disk is unavailable");
            return;
        }
    }
    resetMountedFilesystemView(true);
    notifications.show(if (use_usb) "USB drive opened" else "System disk opened");
}

fn refreshDesktopFiles() void {
    desktop_file_count = if (s.desktop_directory_ready) fat32.listDirectory(s.desktop_directory_cluster, &desktop_files) else 0;
    var saved: [9 + 32 * 67]u8 = @splat(0);
    const saved_len = fat32.readFileAt(fat32.rootCluster(), "AETHPOS.DAT", &saved) orelse 0;
    const has_saved = saved_len >= 9 and std.mem.eql(u8, saved[0..8], "AETHPOS1");
    const saved_count: usize = if (has_saved) @min(@as(usize, saved[8]), 32) else 0;
    for (desktop_files[0..desktop_file_count], 0..) |entry, index| {
        var found = false;
        if (has_saved) {
            var cursor: usize = 9;
            for (0..saved_count) |_| {
                if (cursor + 67 > saved_len) break;
                const name_len: usize = @min(@as(usize, saved[cursor]), 64);
                const column = saved[cursor + 65];
                const row = saved[cursor + 66];
                if (name_len == entry.name_len and std.mem.eql(u8, entry.name[0..entry.name_len], saved[cursor + 1 ..][0..name_len])) {
                    const pos = snapToGrid(desktop_origin_x + @as(u64, column) * desktopCellWidth(), desktop_origin_y + @as(u64, row) * desktopCellHeight(), false);
                    if (!filePositionTaken(pos.x, pos.y, index)) {
                        desktop_file_positions[index] = .{ .x = pos.x, .y = pos.y };
                        found = true;
                    }
                }
                cursor += 67;
            }
        }
        if (!found) {
            const max_x = s.fb.width -| desktop_item_width;
            const max_y = s.fb.height -| 132;
            const columns = (max_x -| desktop_origin_x) / desktopCellWidth() + 1;
            const rows = (max_y -| desktop_origin_y) / desktopCellHeight() + 1;
            outer: for (0..@as(usize, @intCast(rows))) |row| {
                for (0..@as(usize, @intCast(columns))) |column| {
                    const x = desktop_origin_x + @as(u64, @intCast(column)) * desktopCellWidth();
                    const y = desktop_origin_y + @as(u64, @intCast(row)) * desktopCellHeight();
                    if (!shortcutCellOccupied(x, y, null) and !filePositionTaken(x, y, index)) {
                        desktop_file_positions[index] = .{ .x = x, .y = y };
                        break :outer;
                    }
                }
            }
        }
    }
}

fn filePositionTaken(x: u64, y: u64, except: usize) bool {
    for (0..@min(desktop_file_count, except)) |i| {
        if (desktop_file_positions[i].x == x and desktop_file_positions[i].y == y) return true;
    }
    return false;
}

fn saveDesktopFilePositions() void {
    if (!s.fs_mounted) return;
    var data: [9 + 32 * 67]u8 = @splat(0);
    @memcpy(data[0..8], "AETHPOS1");
    data[8] = @intCast(desktop_file_count);
    var cursor: usize = 9;
    for (desktop_files[0..desktop_file_count], 0..) |entry, i| {
        data[cursor] = entry.name_len;
        @memcpy(data[cursor + 1 ..][0..entry.name_len], entry.name[0..entry.name_len]);
        data[cursor + 65] = @intCast((desktop_file_positions[i].x -| desktop_origin_x) / desktopCellWidth());
        data[cursor + 66] = @intCast((desktop_file_positions[i].y -| desktop_origin_y) / desktopCellHeight());
        cursor += 67;
    }
    _ = fat32.writeFileAt(fat32.rootCluster(), "AETHPOS.DAT", data[0..cursor]);
}

pub fn init() void {
    if (!s.fs_mounted) return;
    var data: [9 + shortcut_capacity * 36]u8 = @splat(0);
    const length = fat32.readFileAt(fat32.rootCluster(), "AETHDESK.DAT", &data) orelse 0;
    if (length < 9) {
        refreshDesktopFiles();
        return;
    }
    const version_two = std.mem.eql(u8, data[0..8], "AETHDSK2");
    if (!version_two and !std.mem.eql(u8, data[0..8], "AETHDSK1")) return;
    const count = @min(@as(usize, data[8]), shortcut_capacity);
    var cursor: usize = 9;
    var finder_label_migrated = false;
    for (0..count) |_| {
        if (cursor + (if (version_two) @as(usize, 4) else 3) > length) break;
        var app_id = data[cursor];
        const column = data[cursor + 1];
        const row = data[cursor + 2];
        var name_len: usize = 0;
        var name: [32]u8 = @splat(0);
        if (version_two) {
            name_len = @min(@as(usize, data[cursor + 3]), name.len);
            if (cursor + 4 + name_len > length) break;
            @memcpy(name[0..name_len], data[cursor + 4 ..][0..name_len]);
            cursor += 4 + name_len;
        } else cursor += 3;
        if (name_len == 6 and std.mem.eql(u8, name[0..name_len], "Finder")) {
            app_id = @backingInt(s.App.files);
            name = @splat(0);
            @memcpy(name[0..5], "Files");
            name_len = 5;
            finder_label_migrated = true;
        }
        var app: ?s.App = null;
        for (menu_apps) |candidate| if (@backingInt(candidate) == app_id) {
            app = candidate;
            break;
        };
        if (app == null) continue;
        const pos = snapToGrid(desktop_origin_x + @as(u64, column) * desktopCellWidth(), desktop_origin_y + @as(u64, row) * desktopCellHeight(), false);
        const available = availableGridPosition(pos.x, pos.y, null) orelse continue;
        shortcuts[shortcut_count] = .{ .app = app.?, .x = available.x, .y = available.y, .name = name, .name_len = @intCast(name_len) };
        shortcut_count += 1;
    }
    if (finder_label_migrated) saveShortcuts();
    refreshDesktopFiles();
}

fn saveShortcuts() void {
    if (!s.fs_mounted) return;
    var data: [9 + shortcut_capacity * 36]u8 = @splat(0);
    @memcpy(data[0..8], "AETHDSK2");
    data[8] = @intCast(shortcut_count);
    var length: usize = 9;
    for (shortcuts[0..shortcut_count]) |item| {
        const offset = length;
        data[offset] = @backingInt(item.app);
        data[offset + 1] = @intCast((item.x -| desktop_origin_x) / desktopCellWidth());
        data[offset + 2] = @intCast((item.y -| desktop_origin_y) / desktopCellHeight());
        data[offset + 3] = item.name_len;
        @memcpy(data[offset + 4 ..][0..item.name_len], item.name[0..item.name_len]);
        length += 4 + item.name_len;
    }
    _ = fat32.writeFileAt(fat32.rootCluster(), "AETHDESK.DAT", data[0..length]);
}

fn snapToGrid(x: u64, y: u64, nearest: bool) Shortcut {
    const max_x = s.fb.width -| desktop_item_width;
    const max_y = s.fb.height -| 132;
    const rel_x = x -| desktop_origin_x;
    const rel_y = y -| desktop_origin_y;
    var column = if (nearest) (rel_x + desktopCellWidth() / 2) / desktopCellWidth() else rel_x / desktopCellWidth();
    var row = if (nearest) (rel_y + desktopCellHeight() / 2) / desktopCellHeight() else rel_y / desktopCellHeight();
    column = @min(column, (max_x -| desktop_origin_x) / desktopCellWidth());
    row = @min(row, (max_y -| desktop_origin_y) / desktopCellHeight());
    return .{ .app = .none, .x = @min(desktop_origin_x + column * desktopCellWidth(), max_x), .y = @min(desktop_origin_y + row * desktopCellHeight(), max_y) };
}

fn shortcutCellOccupied(x: u64, y: u64, except: ?usize) bool {
    for (shortcuts[0..shortcut_count], 0..) |item, i| {
        if (except != null and except.? == i) continue;
        if (item.x == x and item.y == y) return true;
    }
    return false;
}

fn desktopFilePosition(wanted_index: usize) ?Shortcut {
    if (!s.desktop_directory_ready or wanted_index >= desktop_file_count) return null;
    return .{ .app = .none, .x = desktop_file_positions[wanted_index].x, .y = desktop_file_positions[wanted_index].y };
}

fn gridCellOccupied(x: u64, y: u64, except: ?usize) bool {
    if (shortcutCellOccupied(x, y, except)) return true;
    for (0..desktop_file_count) |i| {
        if (desktopFilePosition(i)) |position| if (position.x == x and position.y == y) return true;
    }
    return false;
}

fn availableGridPosition(preferred_x: u64, preferred_y: u64, except: ?usize) ?Shortcut {
    const preferred = snapToGrid(preferred_x, preferred_y, false);
    if (!gridCellOccupied(preferred.x, preferred.y, except)) return preferred;
    const max_x = s.fb.width -| desktop_item_width;
    const max_y = s.fb.height -| 132;
    const columns = (max_x -| desktop_origin_x) / desktopCellWidth() + 1;
    const rows = (max_y -| desktop_origin_y) / desktopCellHeight() + 1;
    for (0..@as(usize, @intCast(rows))) |row| {
        for (0..@as(usize, @intCast(columns))) |column| {
            const x = desktop_origin_x + @as(u64, @intCast(column)) * desktopCellWidth();
            const y = desktop_origin_y + @as(u64, @intCast(row)) * desktopCellHeight();
            if (!gridCellOccupied(x, y, except)) return .{ .app = .none, .x = x, .y = y };
        }
    }
    return null;
}

fn shortcutAt(x: u64, y: u64) ?usize {
    for (0..shortcut_count) |i| {
        const item = shortcuts[i];
        if (x >= item.x and x < item.x + desktop_item_width and y >= item.y and y < item.y + 76) return i;
    }
    return null;
}

fn desktopFileAt(x: u64, y: u64) ?usize {
    for (0..desktop_file_count) |i| {
        const pos = desktopFilePosition(i) orelse continue;
        if (x >= pos.x and x < pos.x + desktop_item_width and y >= pos.y and y < pos.y + 76) return i;
    }
    return null;
}

fn addShortcut(app: s.App, x: u64, y: u64) void {
    if (shortcut_count >= shortcut_capacity) {
        notifications.show("Desktop is full");
        return;
    }
    for (shortcuts[0..shortcut_count]) |item| if (item.app == app) {
        notifications.show("That shortcut is already on the desktop");
        return;
    };
    if (gridCellOccupied(x, y, null)) {
        notifications.show("That desktop grid cell is occupied");
        return;
    }
    shortcuts[shortcut_count] = .{ .app = app, .x = x, .y = y };
    shortcut_count += 1;
    saveShortcuts();
}

fn openShortcut(index: usize) void {
    if (index < shortcut_count) launchApp(shortcuts[index].app);
}

pub fn beginShortcutRename(index: usize) void {
    if (index >= shortcut_count) return;
    renaming_shortcut = index;
    renaming_file = false;
    rename_buffer = @splat(0);
    const current = if (shortcuts[index].name_len != 0) shortcuts[index].name[0..shortcuts[index].name_len] else appTitle(shortcuts[index].app);
    rename_len = @min(current.len, rename_buffer.len);
    @memcpy(rename_buffer[0..rename_len], current[0..rename_len]);
    desktop_menu = .none;
}

fn beginFileRename(entry: fat32.Entry, directory: u32) void {
    renaming_shortcut = null;
    renaming_file = true;
    explorer_target = entry;
    explorer_target_directory = directory;
    rename_buffer = @splat(0);
    rename_len = @min(@as(usize, entry.name_len), rename_buffer.len);
    @memcpy(rename_buffer[0..rename_len], entry.name[0..rename_len]);
    desktop_menu = .none;
}

fn isRenamingEntry(entry: fat32.Entry, directory: u32) bool {
    return renaming_file and explorer_target_directory == directory and explorer_target.name_len == entry.name_len and
        std.mem.eql(u8, explorer_target.name[0..explorer_target.name_len], entry.name[0..entry.name_len]);
}

pub fn shortcutRenameActive() bool {
    return renaming_shortcut != null or renaming_file;
}

pub fn appendShortcutRename(ch: u8) void {
    if (!shortcutRenameActive() or ch < 0x20 or rename_len >= (if (renaming_file) @as(usize, 255) else 32)) return;
    rename_buffer[rename_len] = ch;
    rename_len += 1;
}

pub fn backspaceShortcutRename() void {
    if (!shortcutRenameActive() or rename_len == 0) return;
    rename_len -= 1;
    rename_buffer[rename_len] = 0;
}

pub fn commitShortcutRename() void {
    if (renaming_file) {
        if (rename_len == explorer_target.name_len and std.mem.eql(u8, rename_buffer[0..rename_len], explorer_target.name[0..explorer_target.name_len])) {
            renaming_file = false;
            rename_len = 0;
            return;
        }
        if (fat32.renameAt(explorer_target_directory, explorer_target.name[0..explorer_target.name_len], rename_buffer[0..rename_len])) {
            renaming_file = false;
            refreshFileViews();
        } else notifications.show("Cannot rename: check the name or an existing item");
        return;
    }
    const index = renaming_shortcut orelse return;
    if (rename_len == 0) {
        notifications.show("Shortcut name cannot be empty");
        return;
    }
    shortcuts[index].name = @splat(0);
    @memcpy(shortcuts[index].name[0..rename_len], rename_buffer[0..rename_len]);
    shortcuts[index].name_len = @intCast(rename_len);
    renaming_shortcut = null;
    saveShortcuts();
}

pub fn cancelShortcutRename() void {
    renaming_shortcut = null;
    renaming_file = false;
    rename_len = 0;
}

fn openDesktopFile(index: usize) void {
    if (index >= desktop_file_count) return;
    const entry = desktop_files[index];
    const name = entry.name[0..entry.name_len];
    s.fs_current_directory = s.desktop_directory_cluster;
    s.fs_current_path = @splat(0);
    const base = s.account_home[0..nameLen(&s.account_home)];
    const suffix = "/Desktop";
    if (base.len + suffix.len + 1 + (if ((entry.attributes & 0x10) != 0) name.len else 0) <= s.fs_current_path.len) {
        @memcpy(s.fs_current_path[0..base.len], base);
        @memcpy(s.fs_current_path[base.len .. base.len + suffix.len], suffix);
        s.fs_current_path_len = base.len + suffix.len;
        if ((entry.attributes & 0x10) != 0) {
            s.fs_current_path[s.fs_current_path_len] = '/';
            s.fs_current_path_len += 1;
            @memcpy(s.fs_current_path[s.fs_current_path_len..][0..name.len], name);
            s.fs_current_path_len += name.len;
            s.fs_current_directory = entry.first_cluster;
        }
    }
    s.fs_entry_count = fat32.listDirectory(s.fs_current_directory, &s.fs_entries);
    search.reset();
    s.scroll_offset = 0;
    if ((entry.attributes & 0x10) != 0) launchApp(.files) else openFile(name, s.desktop_directory_cluster);
}

fn createDesktopEntry(create_folder: bool) void {
    if (!s.desktop_directory_ready) {
        notifications.show("Desktop folder is unavailable");
        return;
    }
    var entries: [256]fat32.Entry = undefined;
    const count = fat32.listDirectory(s.desktop_directory_cluster, &entries);
    var suffix: u32 = 0;
    while (suffix <= 999) : (suffix += 1) {
        var buffer: [32]u8 = undefined;
        const name = if (suffix == 0)
            (if (create_folder) "New Folder" else "New.txt")
        else if (create_folder)
            (std.fmt.bufPrint(&buffer, "New Folder ({d})", .{suffix}) catch continue)
        else
            (std.fmt.bufPrint(&buffer, "New ({d}).txt", .{suffix}) catch continue);
        var exists = false;
        for (entries[0..count]) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name[0..entry.name_len], name)) {
                exists = true;
                break;
            }
        }
        if (exists) continue;
        const created = if (create_folder)
            fat32.makeDirectory(s.desktop_directory_cluster, name)
        else
            fat32.writeFileAt(s.desktop_directory_cluster, name, "");
        if (created) {
            refreshDesktopFiles();
            return;
        }
        notifications.show(if (create_folder) "Could not create folder on Desktop" else "Could not create file on Desktop");
        return;
    }
    notifications.show("Could not find a free desktop name");
}

fn createFolderIn(directory: u32) void {
    var entries: [256]fat32.Entry = undefined;
    const count = fat32.listDirectory(directory, &entries);
    var suffix: u32 = 0;
    while (suffix < 1000) : (suffix += 1) {
        var buffer: [32]u8 = undefined;
        const name = if (suffix == 0) "New Folder" else std.fmt.bufPrint(&buffer, "New Folder ({d})", .{suffix}) catch continue;
        var exists = false;
        for (entries[0..count]) |entry| if (std.ascii.eqlIgnoreCase(entry.name[0..entry.name_len], name)) {
            exists = true;
            break;
        };
        if (exists) continue;
        if (fat32.makeDirectory(directory, name)) {
            refreshFileViews();
            notifications.show("Folder created");
        } else notifications.show("Could not create folder");
        return;
    }
    notifications.show("Could not find a free folder name");
}

fn isAthFile(entry: fat32.Entry) bool {
    return (entry.attributes & 0x10) == 0 and entry.name_len >= 4 and std.ascii.eqlIgnoreCase(entry.name[entry.name_len - 4 .. entry.name_len], ".ath");
}

fn explorerEntryMenuRows() usize {
    return 6 + @as(usize, @intFromBool(isWallpaperFile(explorer_target))) + @as(usize, @intFromBool(isAthFile(explorer_target)));
}

fn isWallpaperFile(entry: fat32.Entry) bool {
    return (entry.attributes & 0x10) == 0 and image_loader.supportsWallpaperName(entry.name[0..entry.name_len]);
}

fn installAetherApp(entry: fat32.Entry, source_directory: u32) void {
    if (!s.fs_mounted or !isAthFile(entry)) return;
    const name = entry.name[0..entry.name_len];
    if (packages.install(source_directory, name)) {
        package_ui.refresh();
        notifications.show("App installed in Home/Applications");
    } else notifications.show("Could not install this .ath package");
}

pub fn handleMouseRightClick(x: u64, y: u64) void {
    if (y < 28 or y >= s.fb.height -| 68) return;
    var order_index: usize = 0;
    while (order_index < s.windows.len) : (order_index += 1) {
        const index = if (s.active_window >= 0)
            (@as(usize, @intCast(s.active_window)) + s.windows.len - order_index) % s.windows.len
        else
            s.windows.len - 1 - order_index;
        const win = s.windows[index];
        if (!win.open or win.minimized or x < win.x or x >= win.x + win.w or y < win.y or y >= win.y + win.h) continue;
        desktop_menu = .none;
        if (win.app != .files or y < win.y + 78 or y >= win.y + win.h -| 24) return;
        const count = if (search.query_len != 0) search.result_count else s.fs_entry_count;
        const row = filesEntryAt(win, x, y, count) orelse {
            s.active_window = @intCast(index);
            menu_x = @min(x, s.fb.width -| 174);
            desktop_menu_y = @min(y, s.fb.height -| 54);
            desktop_menu = .explorer_background;
            return;
        };
        if (search.query_len != 0) {
            if (row >= search.result_count) {
                s.active_window = @intCast(index);
                menu_x = @min(x, s.fb.width -| 174);
                desktop_menu_y = @min(y, s.fb.height -| 54);
                desktop_menu = .explorer_background;
                return;
            }
            explorer_target = search.results[row].entry;
            explorer_target_directory = search.results[row].parent_cluster;
        } else {
            if (row >= s.fs_entry_count) {
                s.active_window = @intCast(index);
                menu_x = @min(x, s.fb.width -| 174);
                desktop_menu_y = @min(y, s.fb.height -| 54);
                desktop_menu = .explorer_background;
                return;
            }
            explorer_target = s.fs_entries[row];
            explorer_target_directory = s.fs_current_directory;
        }
        s.active_window = @intCast(index);
        menu_x = @min(x, s.fb.width -| 174);
        desktop_menu_y = @min(y, s.fb.height -| @as(u64, @intCast(explorerEntryMenuRows())) * 30);
        desktop_menu = .explorer_entry;
        return;
    }
    refreshDesktopFiles();
    menu_x = @min(x, s.fb.width -| 174);
    desktop_menu_y = @min(y, s.fb.height -| 184);
    if (desktopFileAt(x, y)) |index| {
        menu_file = index;
        desktop_menu = .desktop_file;
    } else if (shortcutAt(x, y)) |index| {
        menu_shortcut = index;
        desktop_menu = .shortcut;
    } else {
        const position = snapToGrid(x, y, false);
        pending_shortcut_x = position.x;
        pending_shortcut_y = position.y;
        desktop_menu = .background;
    }
}

fn filesSidebarWidth(win: s.Window) u64 {
    return @min(@as(u64, 180), @max(@as(u64, 116), win.w / 4));
}

fn filesGridColumns(win: s.Window) usize {
    const usable = win.w -| filesSidebarWidth(win) -| 20;
    return @intCast(@max(@as(u64, 1), usable / 88));
}

fn filesGridCellWidth(win: s.Window) u64 {
    const usable = win.w -| filesSidebarWidth(win) -| 20;
    return @max(@as(u64, 72), usable / filesGridColumns(win));
}

fn filesEntryAt(win: s.Window, x: u64, y: u64, count: usize) ?usize {
    const main_left = win.x + filesSidebarWidth(win);
    const grid_top = win.y + 78;
    if (x < main_left or y < grid_top or y >= win.y + win.h -| 24) return null;
    const cell_w = filesGridCellWidth(win);
    const col: usize = @intCast((x - main_left) / cell_w);
    if (col >= filesGridColumns(win)) return null;
    const row: usize = @intCast((y - grid_top + @as(u64, @intCast(@max(0, s.scroll_offset)))) / 100);
    const index = row * filesGridColumns(win) + col;
    return if (index < count) index else null;
}

pub fn filesScrollMax() i32 {
    if (s.active_window < 0) return 0;
    const win = s.windows[@intCast(s.active_window)];
    if (!win.open or win.app != .files) return 0;
    const count = if (search.query_len != 0) search.result_count else s.fs_entry_count;
    const total_rows = (count + filesGridColumns(win) - 1) / filesGridColumns(win);
    const visible_rows: usize = @intCast(@max(@as(u64, 1), (win.h -| 106) / 100));
    return @intCast((total_rows * 100) -| (visible_rows * 100));
}

fn goFilesHome() void {
    if (!s.fs_mounted) return;
    const root = fat32.rootCluster();
    const home = fat32.changeDirectory(root, "home") orelse return;
    const account = s.account_name[0..nameLen(&s.account_name)];
    const account_dir = fat32.changeDirectory(home, account) orelse home;
    s.fs_current_directory = account_dir;
    s.fs_current_path = @splat(0);
    const path_len = if (account_dir == home) @as(usize, 5) else @min(6 + account.len, s.fs_current_path.len);
    @memcpy(s.fs_current_path[0..5], "/home");
    if (account_dir != home and path_len > 6) {
        s.fs_current_path[5] = '/';
        @memcpy(s.fs_current_path[6..path_len], account[0 .. path_len - 6]);
    }
    s.fs_current_path_len = path_len;
    search.reset();
    s.scroll_offset = 0;
    s.fs_entry_count = fat32.listDirectory(account_dir, &s.fs_entries);
}

pub fn handleMouseMove(x: u64, y: u64) void {
    if (volume_slider_dragging) setQuickVolume(x);
    if (explorer_drag_entry != null) {
        if (x > explorer_drag_press_x + 5 or explorer_drag_press_x > x + 5 or y > explorer_drag_press_y + 5 or explorer_drag_press_y > y + 5) explorer_dragged = true;
        if (explorer_dragged) {
            if (findDropTarget(x, y, explorer_drag_source_window)) |target| s.active_window = @intCast(target);
        }
    }
    if (dragging_shortcut) |index| {
        if (index >= shortcut_count) return;
        if (x > shortcut_press_x + 4 or shortcut_press_x > x + 4 or y > shortcut_press_y + 4 or shortcut_press_y > y + 4) shortcut_dragged = true;
        if (shortcut_dragged) {
            shortcuts[index].x = @min(x -| desktop_item_width / 2, s.fb.width -| desktop_item_width);
            shortcuts[index].y = @min(y -| s.desktop_icon_size / 2, s.fb.height -| 132);
        }
    }
    if (dragging_file) |index| {
        if (index >= desktop_file_count) return;
        if (x > shortcut_press_x + 4 or shortcut_press_x > x + 4 or y > shortcut_press_y + 4 or shortcut_press_y > y + 4) shortcut_dragged = true;
        if (shortcut_dragged) {
            desktop_file_positions[index].x = @min(x -| desktop_item_width / 2, s.fb.width -| desktop_item_width);
            desktop_file_positions[index].y = @min(y -| s.desktop_icon_size / 2, s.fb.height -| 132);
        }
    }
}

pub fn isShortcutDragging() bool {
    return ((dragging_shortcut != null or dragging_file != null) and shortcut_dragged) or (explorer_drag_entry != null and explorer_dragged);
}

pub fn handleMouseRelease(x: u64, y: u64) void {
    volume_slider_dragging = false;
    if (explorer_drag_entry) |entry| {
        if (explorer_dragged) {
            if (findDropTarget(x, y, explorer_drag_source_window)) |target| {
                if (!dropFileOnWindow(target, entry, explorer_drag_directory)) notifications.show("This app cannot open that file type");
            } else notifications.show("Drop the file onto an open app window");
            last_explorer_click = null;
        } else {
            selected_explorer_entry = entry;
            selected_explorer_directory = explorer_drag_directory;
            if (last_explorer_click) |previous| {
                if (previous.name_len == entry.name_len and std.mem.eql(u8, previous.name[0..previous.name_len], entry.name[0..entry.name_len]) and last_explorer_click_directory == explorer_drag_directory and s.uptime() -| last_explorer_click_tick <= 60) {
                    openFile(entry.name[0..entry.name_len], explorer_drag_directory);
                    last_explorer_click = null;
                } else {
                    last_explorer_click = entry;
                    last_explorer_click_directory = explorer_drag_directory;
                    last_explorer_click_tick = s.uptime();
                }
            } else {
                last_explorer_click = entry;
                last_explorer_click_directory = explorer_drag_directory;
                last_explorer_click_tick = s.uptime();
            }
        }
        explorer_drag_entry = null;
        explorer_dragged = false;
        return;
    }
    if (dragging_shortcut) |index| {
        if (!shortcut_dragged) {
            const now = s.uptime();
            if (last_shortcut_click != null and last_shortcut_click.? == index and now -| last_shortcut_click_tick <= 60) {
                openShortcut(index);
                last_shortcut_click = null;
            } else {
                selected_shortcut = index;
                last_shortcut_click = index;
                last_shortcut_click_tick = now;
            }
        } else {
            last_shortcut_click = null;
            const position = snapToGrid(shortcuts[index].x, shortcuts[index].y, true);
            if (gridCellOccupied(position.x, position.y, index)) {
                shortcuts[index].x = shortcut_origin_x;
                shortcuts[index].y = shortcut_origin_y;
                notifications.show("That desktop grid cell is occupied");
            } else {
                shortcuts[index].x = position.x;
                shortcuts[index].y = position.y;
                saveShortcuts();
            }
        }
        dragging_shortcut = null;
        shortcut_dragged = false;
        pending_file_click = null;
        return;
    }
    if (dragging_file) |index| {
        if (index < desktop_file_count) {
            if (!shortcut_dragged) {
                const click_id = shortcut_capacity + index;
                const now = s.uptime();
                if (last_shortcut_click != null and last_shortcut_click.? == click_id and now -| last_shortcut_click_tick <= 60) {
                    openDesktopFile(index);
                    last_shortcut_click = null;
                } else {
                    selected_shortcut = click_id;
                    last_shortcut_click = click_id;
                    last_shortcut_click_tick = now;
                }
            } else {
                last_shortcut_click = null;
                const position = snapToGrid(desktop_file_positions[index].x, desktop_file_positions[index].y, true);
                if (shortcutCellOccupied(position.x, position.y, null) or filePositionTaken(position.x, position.y, index)) {
                    desktop_file_positions[index] = .{ .x = shortcut_origin_x, .y = shortcut_origin_y };
                    notifications.show("That desktop grid cell is occupied");
                } else {
                    desktop_file_positions[index] = .{ .x = position.x, .y = position.y };
                    saveDesktopFilePositions();
                }
            }
        }
        dragging_file = null;
        shortcut_dragged = false;
        pending_file_click = null;
        return;
    }
    if (pending_file_click) |index| {
        if (index < desktop_file_count) {
            const click_id = shortcut_capacity + index;
            const now = s.uptime();
            if (last_shortcut_click != null and last_shortcut_click.? == click_id and now -| last_shortcut_click_tick <= 60) {
                openDesktopFile(index);
                last_shortcut_click = null;
            } else {
                selected_shortcut = click_id;
                last_shortcut_click = click_id;
                last_shortcut_click_tick = now;
            }
        }
        pending_file_click = null;
    }
}
pub fn newActiveAppTab() bool {
    if (s.active_window < 0) return false;
    return s.windows[@intCast(s.active_window)].app == .browser and browser.newTab();
}

pub fn cycleActiveAppTab() bool {
    if (s.active_window < 0) return false;
    return s.windows[@intCast(s.active_window)].app == .browser and browser.tabCount() > 1 and browser.switchTab((browser.activeTab() + 1) % browser.tabCount());
}

pub fn closeActiveAppTab() bool {
    if (s.active_window < 0) return false;
    const app = s.windows[@intCast(s.active_window)].app;
    const closed = app == .browser and browser.closeTab(browser.activeTab());
    if (!closed and app == .browser) notifications.show("Keep at least one browser tab open");
    return closed;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn navigateExplorerPath(target_component: ?usize) void {
    if (!s.fs_mounted) return;
    var directory = fat32.rootCluster();
    if (target_component) |target| {
        var component_index: usize = 0;
        var start: usize = 1;
        while (start < s.fs_current_path_len) {
            var end = start;
            while (end < s.fs_current_path_len and s.fs_current_path[end] != '/') : (end += 1) {}
            if (end == start) break;
            directory = fat32.changeDirectory(directory, s.fs_current_path[start..end]) orelse return;
            if (component_index == target) {
                s.fs_current_directory = directory;
                s.fs_current_path_len = end;
                break;
            }
            component_index += 1;
            start = end + 1;
        }
    } else {
        s.fs_current_directory = directory;
        s.fs_current_path = @splat(0);
        s.fs_current_path[0] = '/';
        s.fs_current_path_len = 1;
    }
    search.reset();
    s.scroll_offset = 0;
    s.fs_entry_count = fat32.listDirectory(s.fs_current_directory, &s.fs_entries);
}

fn explorerPathComponentAt(character_index: usize) ?usize {
    if (character_index == 0) return null;
    var component_index: usize = 0;
    var start: usize = 1;
    while (start < s.fs_current_path_len) {
        var end = start;
        while (end < s.fs_current_path_len and s.fs_current_path[end] != '/') : (end += 1) {}
        if (character_index >= start and character_index <= end) return component_index;
        component_index += 1;
        start = end + 1;
    }
    return null;
}

fn appMatches(app: s.App) bool {
    return containsIgnoreCase(appTitle(app), start_search[0..start_search_len]);
}

pub fn startMenuAppend(ch: u8) void {
    if (ch >= 0x20 and start_search_len < start_search.len) {
        start_search[start_search_len] = ch;
        start_search_len += 1;
    }
}

pub fn startMenuBackspace() void {
    if (start_search_len == 0) return;
    start_search_len -= 1;
    start_search[start_search_len] = 0;
}

var clipboard_open = false;

fn clipboardBounds() s.Window {
    const dock = dockLayout();
    const w = @min(@as(u64, 440), s.fb.width -| 16);
    const h = @min(@as(u64, 350), dock.y -| 16);
    return .{ .x = (s.fb.width -| w) / 2, .y = dock.y -| h -| 8, .w = w, .h = h };
}

pub fn toggleClipboardHistory() void {
    clipboard_open = !clipboard_open;
    if (clipboard_open) {
        s.start_menu_open = false;
        s.task_switcher_open = false;
        quick_settings_open = false;
        notification_center_open = false;
        clipboard.page = 0;
        clipboard.selected = 0;
    }
}

pub fn clipboardKey(code: u8, extended: bool) bool {
    if (!clipboard_open) return false;
    if (!extended and code == 0x01) {
        clipboard_open = false;
        return true;
    }
    if (!extended and code == 0x1c) {
        if (clipboard.count() != 0) clipboard.choose(clipboard.selected);
        clipboard_open = false;
        return true;
    }
    if (extended and (code == 0x48 or code == 0x50)) {
        if (clipboard.count() != 0) {
            if (code == 0x48) clipboard.selected -|= 1 else clipboard.selected = @min(clipboard.selected + 1, clipboard.count() - 1);
            clipboard.page = clipboard.selected / 4;
        }
        return true;
    }
    return true;
}

pub fn toggleStartMenu() void {
    clipboard_open = false;
    s.start_menu_open = !s.start_menu_open;
    start_search = @splat(0);
    start_search_len = 0;
}

pub fn startMenuSubmit() void {
    if (start_search_len == 0) return;
    for (menu_apps) |app| if (appMatches(app)) {
        launchApp(app);
        start_search = @splat(0);
        start_search_len = 0;
        return;
    };
}

pub fn appSlot(app: s.App) usize {
    return switch (app) {
        .files => 0,
        .settings => 1,
        .terminal => 2,
        .editor => 3,
        .system => 4,
        .browser => 5,
        .image_viewer => 6,
        .game => 7,
        .accounts => 8,
        .aether_studio => 9,
        .aether_runtime => 10,
        .media_player => 11,
        .zip_tool => 12,
        .task_manager => 13,
        .network_status => 14,
        .about => 15,
        .calculator => 24,
        .package_manager => 25,
        .clipboard_history => 26,
        .disk_manager => 27,
        .none => 0,
    };
}

pub fn appTitle(app: s.App) []const u8 {
    return switch (app) {
        .files => "Files",
        .settings => "Settings",
        .terminal => "Terminal",
        .editor => "Text Editor",
        .system => "System Info",
        .browser => "Browser",
        .image_viewer => "Image Viewer",
        .game => "Aether Dodge",
        .accounts => "Users",
        .aether_studio => "AetherLang Studio",
        .aether_runtime => "Aether App",
        .media_player => "Media Player",
        .zip_tool => "Zip Tool",
        .task_manager => "Task Manager",
        .network_status => "Network Status",
        .about => "About AetherOS",
        .calculator => "Calculator",
        .package_manager => "Package Manager",
        .clipboard_history => "Clipboard History",
        .disk_manager => "Disk Manager",
        .none => "AetherOS",
    };
}

pub fn launchApp(app: s.App) void {
    if (app == .none) return;
    if (app == .clipboard_history) {
        toggleClipboardHistory();
        return;
    }
    if (app == .calculator and !s.windows[appSlot(app)].open) calculator.reset();
    if (app == .settings) {
        launchBuiltinAthApp("Settings", aetherlang.settings_image);
        return;
    }
    if (app == .system) {
        launchBuiltinAthApp("System Info", aetherlang.system_info_image);
        return;
    }
    if (app == .accounts) {
        launchBuiltinAthApp("Users", aetherlang.users_image);
        return;
    }
    if (app == .network_status) {
        launchBuiltinAthApp("Network Status", aetherlang.network_status_image);
        return;
    }
    if (app == .about) {
        launchBuiltinAthApp("About AetherOS", aetherlang.about_image);
        return;
    }
    if (app == .package_manager) package_ui.refresh();
    if (app == .disk_manager) disk_manager.reset();
    const index = appSlot(app);
    const win = &s.windows[index];
    if (win.open and !win.minimized) {
        s.active_window = @intCast(index);
        s.start_menu_open = false;
        return;
    }
    if (app == .editor and s.editor_filename_len == 0) _ = editor.open("new.txt");
    if (app == .aether_studio and (s.editor_filename_len == 0 or s.windows[9].app != .aether_studio)) {
        _ = editor.open("hello.aeth");
        if (s.editor_len == 0) {
            const sample = "app \"Aether System Monitor\"\n\nconst std = @import(\"std\");\nconst ui = @import(\"ui\");\nconst os = @import(\"os\");\nconst fs = @import(\"fs\");\nconst gfx = @import(\"graphics\");\n\nconst background: u32 = 0xf4f6fb;\nconst title = \"AetherOS System Monitor\";\n\nfn draw() void {\n    gfx.clear(background);\n    ui.panel(20, 20, 560, 52, 0x315fbd);\n    ui.border(20, 20, 560, 52, 0x14284b);\n    ui.label(36, 38, 0xffffff, title);\n    ui.circle(548, 46, 16, 0xffffff);\n    ui.divider(36, 82, 564, 82, 0x315fbd);\n    os.clock(32, 100, 0x20242b);\n    os.info(32, 140, 0x20242b);\n    os.network(32, 236, 0x20242b);\n    fs.list(320, 100, 0x20242b);\n    fs.readText(32, 270, 0x20242b, \"README.TXT\");\n}\n";
            @memcpy(s.editor_buffer[0..sample.len], sample);
            s.editor_len = sample.len;
            s.editor_cursor = sample.len;
        }
    }
    if (app == .game) game.reset();
    if (app == .media_player) media_player.refresh();
    if (app == .zip_tool) zip_tool.start(s.fs_current_directory);
    if (app == .files) search.reset();
    const window_w = @min(if (app == .browser or app == .image_viewer or app == .media_player or app == .zip_tool) @as(u64, 860) else if (app == .aether_studio) @as(u64, 980) else 640, s.fb.width -| 24);
    const stage_h = s.fb.height -| 68;
    const window_h = @min(if (app == .browser or app == .image_viewer or app == .media_player or app == .zip_tool) @as(u64, 620) else if (app == .aether_studio) @as(u64, 680) else 440, s.fb.height -| 84);
    const offset = @as(u64, index % 3);
    win.* = .{
        .app = app,
        .x = @max(8, @min((s.fb.width -| window_w) / 2 + offset * 18, s.fb.width -| window_w -| 8)),
        .y = @max(8, @min((stage_h -| window_h) / 2 + offset * 14, stage_h -| window_h -| 8)),
        .w = window_w,
        .h = window_h,
        .open = true,
        .minimized = false,
        .maximized = false,
    };
    if (app == .terminal) {
        s.terminal_line = @splat(0);
        s.terminal_len = 0;
    }
    s.active_window = @intCast(index);
    s.start_menu_open = false;
}

fn launchBuiltinAthApp(name: []const u8, image: []const u8) void {
    for (app_task_first_slot..24) |index| {
        const win = &s.windows[index];
        if (!win.open or win.task_id == 0) continue;
        if (taskName(win.task_id)) |existing_name| {
            if (std.mem.eql(u8, existing_name, name)) {
                win.minimized = false;
                s.active_window = @intCast(index);
                s.start_menu_open = false;
                return;
            }
        }
    }
    const pid = aetherlang.startTask(name, image) orelse {
        notifications.show("Built-in .ath image is invalid or task slots are full");
        return;
    };
    if (!openAetherTaskWindow(pid)) {
        _ = aetherlang.terminateTask(pid);
        notifications.show("No free window slot for AetherLang app");
    }
}

/// Open a compiled AetherLang binary in its own application window.
/// Returns true when the filename belongs to the .ath format.
pub fn launchAetherAppFile(name: []const u8, directory: u32) bool {
    if (name.len < 4 or !std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".ath")) return false;
    const length = fat32.readFileAt(directory, name, &aetherlang.artifact) orelse {
        notifications.show("Could not read this .ath application");
        return true;
    };
    if (!aetherlang.activateArtifact(length)) {
        notifications.show(aetherlang.status[0..aetherlang.status_len]);
        return true;
    }
    const pid = aetherlang.startTask(name, aetherlang.artifact[0..length]) orelse {
        notifications.show("Could not start .ath app: task limit reached");
        return true;
    };
    if (!openAetherTaskWindow(pid)) {
        _ = aetherlang.terminateTask(pid);
        notifications.show("Could not open .ath app window");
    }
    return true;
}

fn runStudioBuild() void {
    if (!aetherlang.compile(s.editor_buffer[0..s.editor_len])) return;
    const package = aetherlang.inspectPackage(aetherlang.artifact[0..aetherlang.artifact_len]) orelse {
        aetherlang.setStudioStatus("Built package failed validation");
        return;
    };
    const name = if (package.name_len == 0) "Aether App" else package.name[0..package.name_len];
    const pid = aetherlang.startTask(name, aetherlang.artifact[0..aetherlang.artifact_len]) orelse {
        aetherlang.setStudioStatus("Could not run app: task limit reached");
        return;
    };
    if (!openAetherTaskWindow(pid)) {
        _ = aetherlang.terminateTask(pid);
        aetherlang.setStudioStatus("Could not open app window");
        return;
    }
    aetherlang.setStudioStatus("Compiled and launched .ath app in its own window");
}

fn loadStudioExample(example: aetherlang.StudioExample) void {
    if (s.editor_dirty and !editor.save()) {
        aetherlang.setStudioStatus("Save the current source before loading an example");
        return;
    }
    const source = aetherlang.studioExampleSource(example);
    const filename = aetherlang.studioExampleFilename(example);
    if (source.len > s.editor_buffer.len or filename.len > s.editor_filename.len) {
        aetherlang.setStudioStatus("Example does not fit the editor buffer");
        return;
    }
    s.editor_buffer = @splat(0);
    @memcpy(s.editor_buffer[0..source.len], source);
    s.editor_len = source.len;
    s.editor_cursor = source.len;
    s.editor_selection = null;
    s.editor_filename = @splat(0);
    @memcpy(s.editor_filename[0..filename.len], filename);
    s.editor_filename_len = filename.len;
    s.editor_directory = s.fs_current_directory;
    s.editor_dirty = true;
    editor.clearHistory();
    studio_examples_open = false;
    aetherlang.setStudioStatus("Example loaded; save it or build and run it");
}

fn studioCompletions() aetherlang.CompletionList {
    if (s.active_window < 0 or s.windows[@intCast(s.active_window)].app != .aether_studio) return .{};
    const cursor = s.editor_cursor;
    const length = s.editor_len;
    if (studio_completion_has_snapshot and (cursor != studio_completion_last_cursor or length != studio_completion_last_len)) {
        studio_completion_selected = 0;
        studio_completion_dismissed = false;
        studio_completion_forced = false;
    }
    studio_completion_last_cursor = cursor;
    studio_completion_last_len = length;
    studio_completion_has_snapshot = true;
    if (studio_completion_dismissed and cursor == studio_completion_dismissed_cursor and length == studio_completion_dismissed_len) return .{};
    const force = studio_completion_forced and cursor == studio_completion_forced_cursor and length == studio_completion_forced_len;
    return aetherlang.completions(s.editor_buffer[0..length], cursor, force);
}

pub fn studioCompletionVisible() bool {
    return studioCompletions().count != 0;
}

pub fn showStudioCompletions() void {
    studio_completion_dismissed = false;
    studio_completion_forced = true;
    studio_completion_forced_cursor = s.editor_cursor;
    studio_completion_forced_len = s.editor_len;
    studio_completion_selected = 0;
}

pub fn dismissStudioCompletions() bool {
    if (studioCompletions().count == 0) return false;
    studio_completion_dismissed = true;
    studio_completion_dismissed_cursor = s.editor_cursor;
    studio_completion_dismissed_len = s.editor_len;
    studio_completion_forced = false;
    return true;
}

pub fn moveStudioCompletion(reverse: bool) bool {
    const list = studioCompletions();
    if (list.count == 0) return false;
    if (reverse) studio_completion_selected = if (studio_completion_selected == 0) list.count - 1 else studio_completion_selected - 1 else studio_completion_selected = (studio_completion_selected + 1) % list.count;
    studio_completion_forced = false;
    return true;
}

pub fn acceptStudioCompletion() bool {
    const list = studioCompletions();
    if (list.count == 0) return false;
    studio_completion_selected = @min(studio_completion_selected, list.count - 1);
    const item = list.items[studio_completion_selected];
    if (!editor.replaceRange(list.replace_start, list.replace_end, item.insert_text)) return false;
    studio_completion_selected = 0;
    studio_completion_dismissed = false;
    studio_completion_forced = false;
    aetherlang.setStudioStatus("");
    return true;
}

const StudioCompletionPlacement = struct { x: u64, y: u64, width: u64, height: u64, row_height: u64 };

fn studioCompletionPlacement(win: s.Window, list: aetherlang.CompletionList) StudioCompletionPlacement {
    const width = @min(@as(u64, 260), win.w / 2 -| 32);
    const row_height: u64 = 24;
    const height = @as(u64, @intCast(list.count)) * row_height + 4;
    const code_x = win.x + 38;
    const code_y = win.y + 72;
    const cell = studioCompletionCursorCell();
    const caret_x = code_x + cell.column * 6;
    const left = win.x + 14;
    const right = win.x + win.w / 2 -| 8;
    const x = @min(@max(caret_x, left), right -| width);
    const desired_y = code_y + cell.row * 10 + 10;
    const bottom_limit = win.y + win.h -| height -| 28;
    return .{ .x = x, .y = @min(desired_y, bottom_limit), .width = width, .height = height, .row_height = row_height };
}

const StudioCursorCell = struct { row: u64 = 0, column: u64 = 0 };

fn studioCompletionCursorCell() StudioCursorCell {
    var cell = StudioCursorCell{};
    for (s.editor_buffer[0..@min(s.editor_cursor, s.editor_len)]) |ch| {
        if (ch == '\n') {
            cell.row += 1;
            cell.column = 0;
        } else cell.column += 1;
    }
    return cell;
}

fn openAetherTaskWindow(pid: u32) bool {
    for (app_task_first_slot..24) |index| {
        const win = &s.windows[index];
        if (win.open and win.task_id == pid) {
            win.minimized = false;
            s.active_window = @intCast(index);
            s.start_menu_open = false;
            return true;
        }
    }
    for (app_task_first_slot..24) |index| {
        if (s.windows[index].open) continue;
        const package = (aetherlang.taskInfoByPid(pid) orelse return false).package;
        const window_w = @min(@as(u64, package.window_width), s.fb.width -| 24);
        const stage_h = s.fb.height -| 68;
        const window_h = @min(@as(u64, package.window_height), s.fb.height -| 84);
        const offset = @as(u64, @intCast(index % 3));
        s.windows[index] = .{
            .app = .aether_runtime,
            .task_id = pid,
            .x = @max(8, @min((s.fb.width -| window_w) / 2 + offset * 18, s.fb.width -| window_w -| 8)),
            .y = @max(8, @min((stage_h -| window_h) / 2 + offset * 14, stage_h -| window_h -| 8)),
            .w = window_w,
            .h = window_h,
            .open = true,
        };
        s.active_window = @intCast(index);
        s.start_menu_open = false;
        return true;
    }
    return false;
}

pub fn toggleMaximize(index: usize) void {
    if (index >= s.windows.len or !s.windows[index].open) return;
    var win = &s.windows[index];
    if (win.maximized) {
        win.maximized = false;
        win.w = @min(540, s.fb.width -| 24);
        win.h = @min(370, s.fb.height -| 84);
        win.x = @max(8, s.fb.width / 2 -| win.w / 2);
        win.y = @max(8, s.fb.height / 2 -| win.h / 2);
    } else {
        win.maximized = true;
        win.x = 8;
        win.y = 8;
        win.w = s.fb.width -| 16;
        win.h = s.fb.height -| 70;
    }
}

pub fn closeActiveWindow() void {
    if (s.active_window < 0) return;
    closeWindow(@intCast(s.active_window));
    s.active_window = -1;
}

fn closeWindow(index: usize) void {
    if (index >= s.windows.len) return;
    const task_id = s.windows[index].task_id;
    if (task_id != 0) _ = aetherlang.terminateTask(task_id);
    s.windows[index].open = false;
    s.windows[index].minimized = false;
    s.windows[index].task_id = 0;
}

pub fn minimizeActiveWindow() void {
    if (s.active_window < 0) return;
    s.windows[@intCast(s.active_window)].minimized = true;
    s.active_window = -1;
}

pub fn focusNextWindow() void {
    var n: usize = 1;
    while (n <= s.windows.len) : (n += 1) {
        const base: usize = if (s.active_window < 0) s.windows.len - 1 else @intCast(s.active_window);
        const index = (base + n) % s.windows.len;
        if (s.windows[index].open and !s.windows[index].minimized) {
            s.active_window = @intCast(index);
            return;
        }
    }
}

pub fn focusPreviousWindow() void {
    var n: usize = 1;
    while (n <= s.windows.len) : (n += 1) {
        const base: usize = if (s.active_window < 0) 0 else @intCast(s.active_window);
        const index = (base + s.windows.len - n) % s.windows.len;
        if (s.windows[index].open and !s.windows[index].minimized) {
            s.active_window = @intCast(index);
            return;
        }
    }
}

pub fn advanceTaskSwitcher(reverse: bool) void {
    const base: usize = if (s.task_switcher_window >= 0)
        @intCast(s.task_switcher_window)
    else if (s.active_window >= 0)
        @intCast(s.active_window)
    else if (reverse)
        0
    else
        s.windows.len - 1;
    var n: usize = 1;
    while (n <= s.windows.len) : (n += 1) {
        const index = if (reverse)
            (base + s.windows.len - (n % s.windows.len)) % s.windows.len
        else
            (base + n) % s.windows.len;
        if (s.windows[index].open) {
            s.task_switcher_window = @intCast(index);
            return;
        }
    }
}

pub fn commitTaskSwitcher() void {
    if (!s.task_switcher_open) return;
    if (s.task_switcher_window >= 0) {
        const index: usize = @intCast(s.task_switcher_window);
        if (s.windows[index].open) {
            s.windows[index].minimized = false;
            s.active_window = @intCast(index);
            s.start_menu_open = false;
        }
    }
    s.task_switcher_open = false;
    s.task_switcher_window = -1;
}

pub fn drawTaskSwitcher() void {
    if (!s.task_switcher_open) return;
    const card_w: u64 = @min(840, s.fb.width -| 8);
    const card_h: u64 = 112;
    const x = if (s.fb.width > card_w) s.fb.width / 2 - card_w / 2 else 4;
    const y = if (s.fb.height > card_h) s.fb.height / 2 - card_h / 2 else 44;
    const panel = if (s.dark_theme) canvas.color(28, 28, 30) else canvas.color(250, 250, 250);
    const tile = if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(238, 238, 238);
    const selected_tile = if (s.dark_theme) canvas.color(72, 72, 74) else canvas.color(220, 220, 220);
    const ink = if (s.dark_theme) canvas.color(245, 245, 245) else canvas.color(28, 28, 28);
    const muted = if (s.dark_theme) canvas.color(165, 165, 165) else canvas.color(105, 105, 105);
    const accent = if (s.dark_theme) canvas.color(205, 205, 205) else canvas.color(55, 55, 55);
    canvas.fillRoundedRect(x, y, @min(card_w, s.fb.width -| x), @min(card_h, s.fb.height -| y), 12, panel);
    font.drawText(x + 14, y + 12, "Switch window", 1, accent);
    for (s.windows, 0..) |win, index| {
        if (!win.open) continue;
        const cell_w = (card_w -| 24) / s.windows.len;
        const tile_w = cell_w -| 6;
        const tile_x = x + 12 + @as(u64, index) * cell_w;
        const selected = s.task_switcher_window == @as(i8, @intCast(index));
        canvas.fillRoundedRect(tile_x, y + 34, tile_w, 60, 7, if (selected) selected_tile else tile);
        if (selected) canvas.fillRoundedRect(tile_x + 8, y + 90, tile_w -| 16, 3, 2, accent);
        drawAppIcon(tile_x + tile_w / 2 -| 12, y + 40, 24, win.app, ink);
        font.drawTextCentered(tile_x + 3, y + 68, tile_w -| 6, 12, appTitle(win.app), 1, ink);
        if (win.minimized) font.drawTextCentered(tile_x + 3, y + 81, tile_w -| 6, 10, "Minimized", 1, muted);
    }
}

pub fn cycleApplicationTab(reverse: bool) void {
    const base: usize = if (s.active_window < 0) (if (reverse) 0 else s.windows.len - 1) else @intCast(s.active_window);
    var n: usize = 1;
    while (n <= s.windows.len) : (n += 1) {
        const index = if (reverse)
            (base + s.windows.len - (n % s.windows.len)) % s.windows.len
        else
            (base + n) % s.windows.len;
        const app: s.App = switch (index) {
            0 => .files,
            1 => .settings,
            2 => .terminal,
            3 => .editor,
            4 => .system,
            5 => .browser,
            6 => .image_viewer,
            7 => .game,
            8 => .accounts,
            9 => .aether_studio,
            10 => .aether_runtime,
            11 => .media_player,
            12 => .zip_tool,
            else => .zip_tool,
        };
        if (s.windows[index].open) {
            s.windows[index].minimized = false;
            s.active_window = @intCast(index);
            s.start_menu_open = false;
        } else {
            launchApp(app);
        }
        return;
    }
}

pub fn moveWindow(index: usize, x: i32, y: i32) void {
    if (index >= s.windows.len) return;
    var win = &s.windows[index];
    if (win.maximized) return;
    const max_x = s.fb.width -| win.w;
    const max_y = s.fb.height -| 56;
    const new_x = x - @as(i32, @intCast(s.drag_x));
    const new_y = y - @as(i32, @intCast(s.drag_y));
    if (win.resizing) {
        const width = @max(320, @min(x - @as(i32, @intCast(win.x)), @as(i32, @intCast(s.fb.width -| win.x))));
        const height = @max(220, @min(y - @as(i32, @intCast(win.y)), @as(i32, @intCast(s.fb.height -| win.y -| 54))));
        win.w = @intCast(width);
        win.h = @intCast(height);
    } else {
        win.x = @intCast(@max(0, @min(new_x, @as(i32, @intCast(max_x)))));
        win.y = @intCast(@max(8, @min(new_y, @as(i32, @intCast(max_y)))));
    }
}

fn openFile(name: []const u8, directory: u32) void {
    if (zip_tool.isZipName(name)) {
        zip_tool.start(directory);
        launchApp(.zip_tool);
        zip_tool.setMode(.preview);
        _ = zip_tool.openArchive(name);
    } else if (media_player.isMediaName(name)) {
        launchApp(.media_player);
        media_player.openFile(directory, name);
    } else if (viewer.supportsName(name)) {
        _ = viewer.loadFromDisk(name, directory);
        launchApp(.image_viewer);
    } else if (!launchAetherAppFile(name, directory) and editor.open(name)) {
        launchApp(.editor);
    }
}

fn findDropTarget(x: u64, y: u64, source_window: usize) ?usize {
    const entry = explorer_drag_entry orelse return null;
    if ((entry.attributes & 0x10) != 0) return null;
    var order: [s.windows.len]usize = undefined;
    for (0..order.len) |i| order[i] = i;
    if (s.active_window >= 0) {
        const active: usize = @intCast(s.active_window);
        for (0..s.windows.len) |offset| order[offset] = (active + 1 + offset) % s.windows.len;
    }
    var offset = order.len;
    while (offset > 0) {
        offset -= 1;
        const index = order[offset];
        if (index == source_window) continue;
        const win = s.windows[index];
        if (!win.open or win.minimized or x < win.x or x >= win.x + win.w or y < win.y or y >= win.y + win.h) continue;
        if (!canAcceptDroppedFile(win.app, entry.name[0..entry.name_len])) continue;
        return index;
    }
    return null;
}

fn canAcceptDroppedFile(app: s.App, name: []const u8) bool {
    return switch (app) {
        .editor => true,
        .image_viewer => viewer.supportsName(name),
        .media_player => media_player.isMediaName(name),
        .zip_tool => zip_tool.isZipName(name),
        else => false,
    };
}

fn dropFileOnWindow(index: usize, entry: fat32.Entry, directory: u32) bool {
    if (index >= s.windows.len) return false;
    const name = entry.name[0..entry.name_len];
    switch (s.windows[index].app) {
        .editor => {
            if (!editor.open(name)) return false;
            launchApp(.editor);
            return true;
        },
        .image_viewer => {
            if (!viewer.supportsName(name) or !viewer.loadFromDisk(name, directory)) return false;
            launchApp(.image_viewer);
            return true;
        },
        .media_player => {
            if (!media_player.isMediaName(name)) return false;
            launchApp(.media_player);
            media_player.openFile(directory, name);
            return true;
        },
        .zip_tool => {
            if (!zip_tool.isZipName(name)) return false;
            launchApp(.zip_tool);
            zip_tool.start(directory);
            zip_tool.setMode(.preview);
            if (!zip_tool.openArchive(name)) return false;
            return true;
        },
        else => return false,
    }
}

pub fn handleMousePress(x: u64, y: u64) void {
    if (s.screen_locked) {
        const avatar_y = lockAvatarY();
        if (x >= s.fb.width / 2 -| 110 and x < s.fb.width / 2 + 110 and y >= avatar_y -| 12 and y < avatar_y + 125) unlockScreen();
        return;
    }
    if (clipboard_open) {
        const bounds = clipboardBounds();
        if (x >= bounds.x and x < bounds.x + bounds.w and y >= bounds.y and y < bounds.y + bounds.h) {
            if (clipboard.click(bounds, x - bounds.x, y - bounds.y)) clipboard_open = false;
            return;
        }
        clipboard_open = false;
    }
    if (s.task_switcher_open) {
        const card_w: u64 = @min(840, s.fb.width -| 8);
        const card_h: u64 = 112;
        const switch_x = if (s.fb.width > card_w) s.fb.width / 2 - card_w / 2 else 4;
        const switch_y = if (s.fb.height > card_h) s.fb.height / 2 - card_h / 2 else 44;
        const cell_w = (card_w -| 24) / s.windows.len;
        for (s.windows, 0..) |win, index| {
            if (!win.open) continue;
            const tile_x = switch_x + 12 + @as(u64, @intCast(index)) * cell_w;
            if (x >= tile_x and x < tile_x + cell_w -| 6 and y >= switch_y + 34 and y < switch_y + 94) {
                s.task_switcher_window = @intCast(index);
                commitTaskSwitcher();
                return;
            }
        }
        s.task_switcher_open = false;
        s.task_switcher_window = -1;
    }
    if (zip_tool.passwordPromptActive()) {
        const dialog_x = s.fb.width / 2 -| 160;
        if (y >= 146 and y < 174) {
            if (x >= dialog_x + 170 and x < dialog_x + 308) zip_tool.submitPasswordPrompt() else if (x >= dialog_x + 12 and x < dialog_x + 154) zip_tool.cancelPasswordPrompt();
        }
        return;
    }
    if (properties_open) {
        properties_open = false;
        properties_entry = null;
        return;
    }
    if (renaming_file) return;
    if (notification_center_open) {
        const bounds = notificationCenterBounds();
        if (x >= bounds.x and x < bounds.x + bounds.w and y >= bounds.y and y < bounds.y + bounds.h) {
            const dy = y - bounds.y;
            if (dy >= bounds.h -| 78 and dy < bounds.h -| 38) {
                if (x < bounds.x + bounds.w / 2) {
                    if (audio.volume() == 0) {
                        audio.setVolume(previous_volume);
                    } else {
                        previous_volume = audio.volume();
                        audio.setVolume(0);
                    }
                } else {
                    notification_center_open = false;
                    quick_settings_open = true;
                }
            } else if (dy < 42 and x >= bounds.x + bounds.w -| 90) {
                notifications.clearHistory();
                notification_page = 0;
            } else if (dy >= bounds.h -| 34) {
                if (x < bounds.x + bounds.w / 2) {
                    notification_page -|= 1;
                } else if ((notification_page + 1) * notification_page_size < notifications.count()) {
                    notification_page += 1;
                }
            } else if (dy >= 44 and dy < bounds.h -| 78) {
                const index = notification_page * notification_page_size + @as(usize, @intCast((dy - 44) / 68));
                if (index < notifications.count()) {
                    notifications.remove(index);
                    if (notification_page > 0 and notification_page * notification_page_size >= notifications.count()) notification_page -= 1;
                }
            }
            return;
        }
        if (!(y >= dockLayout().y and x >= taskbarTrayX() + dockMetric(38))) notification_center_open = false;
    }
    if (quick_settings_open) {
        const bounds = quickSettingsBounds();
        if (x >= bounds.x and x < bounds.x + bounds.w and y >= bounds.y and y < bounds.y + bounds.h) {
            const wifi_w = (bounds.w -| 38) * 3 / 5;
            const scan_x = bounds.x + 14 + wifi_w -| 124;
            const scan_y = bounds.y + 48;
            if (x >= scan_x and x < scan_x + 110 and y >= scan_y and y < scan_y + 30) {
                if (usb.startWifiScan()) {
                    notifications.show(wifi.scanResultText(.started));
                } else {
                    notifications.show(if (wifi.scanStatus().scanning) "Wi-Fi scan is already running" else wifi.scanResultText(wifi.scan()));
                }
                return;
            }
            const volume_x = bounds.x + 14 + wifi_w + 12 + 18;
            const slider_y = bounds.y + 94;
            if (x >= volume_x -| 8 and x < bounds.x + bounds.w -| 16 and y >= slider_y -| 8 and y < slider_y + 18) {
                volume_slider_dragging = true;
                setQuickVolume(x);
                return;
            }
            return;
        }
        quick_settings_open = false;
    }
    if (s.start_menu_open) {
        const bounds = startMenuBounds();
        if (x >= bounds.x and x < bounds.x + bounds.w and y >= bounds.y and y < bounds.y + bounds.h) {
            const offset_y = y - bounds.y;
            if (offset_y >= 386 and offset_y < 434) {
                const action = @min(@as(usize, 3), @as(usize, @intCast((x - bounds.x -| 12) / 180)));
                if (action == 0) {
                    s.start_menu_open = false;
                    s.screen_locked = true;
                    return;
                }
                if (action == 1) {
                    s.start_menu_open = false;
                    if (!acpi.sleep()) notifications.show("Sleep is unavailable on this firmware");
                    return;
                }
                if (action == 2) {
                    if (!acpi.canShutdown()) return;
                    s.start_menu_open = false;
                    acpi.shutdown();
                    return;
                }
                s.start_menu_open = false;
                acpi.reboot();
                return;
            }
            if (offset_y >= 76 and offset_y < 376 and x >= bounds.x + 14) {
                const row: usize = @intCast((offset_y - 76) / 60);
                const col: usize = @intCast((x - bounds.x - 14) / 174);
                const target_index = row * 4 + col;
                var filtered_index: usize = 0;
                for (menu_apps) |app| {
                    if (!appMatches(app)) continue;
                    if (filtered_index == target_index) {
                        launchApp(app);
                        start_search = @splat(0);
                        start_search_len = 0;
                        return;
                    }
                    filtered_index += 1;
                }
            }
            return;
        }
        s.start_menu_open = false;
    }

    if (desktop_menu != .none) {
        const menu_w: u64 = 164;
        const row_h: u64 = if (desktop_menu == .app_picker) 24 else 30;
        const rows: usize = switch (desktop_menu) {
            .background => 4,
            .shortcut => 3,
            .explorer_entry => explorerEntryMenuRows(),
            .explorer_background => if (file_clipboard != null) 1 else 0,
            .desktop_file => 6,
            .app_picker => menu_apps.len,
            .none => 0,
        };
        if (x >= menu_x and x < menu_x + menu_w and y >= desktop_menu_y and y < desktop_menu_y + @as(u64, @intCast(rows)) * row_h) {
            const row: usize = @intCast((y - desktop_menu_y) / row_h);
            switch (desktop_menu) {
                .explorer_entry => {
                    if (row == 0) {
                        const target_name = explorer_target.name[0..explorer_target.name_len];
                        if ((explorer_target.attributes & 0x10) != 0) {
                            if (fat32.changeDirectory(explorer_target_directory, target_name)) |next| {
                                s.fs_current_directory = next;
                                if (s.fs_current_path_len > 1 and s.fs_current_path_len < s.fs_current_path.len) {
                                    s.fs_current_path[s.fs_current_path_len] = '/';
                                    s.fs_current_path_len += 1;
                                }
                                const copy_len = @min(target_name.len, s.fs_current_path.len -| s.fs_current_path_len);
                                @memcpy(s.fs_current_path[s.fs_current_path_len..][0..copy_len], target_name[0..copy_len]);
                                s.fs_current_path_len += copy_len;
                                refreshFileViews();
                            }
                        } else openFile(target_name, explorer_target_directory);
                    } else if (row == 1) {
                        beginFileRename(explorer_target, explorer_target_directory);
                    } else if (row == 2 or row == 3) {
                        file_clipboard = .{ .entry = explorer_target, .directory = explorer_target_directory, .cut = row == 2 };
                        notifications.show(if (row == 2) "Item ready to move" else "Item copied to clipboard");
                    } else if (row == 4) {
                        if (!fat32.deleteEntryAt(explorer_target_directory, explorer_target.name[0..explorer_target.name_len])) {
                            notifications.show("Could not delete the file or folder");
                        }
                        refreshFileViews();
                    } else if (row == 5) {
                        openProperties(explorer_target);
                    } else if (isWallpaperFile(explorer_target) and row == 6) {
                        if (image_loader.setDesktopWallpaperFromDisk(explorer_target.name[0..explorer_target.name_len], explorer_target_directory)) {
                            notifications.show("Wallpaper updated");
                        } else notifications.show("Could not set wallpaper");
                    } else if (isAthFile(explorer_target) and row == 6 + @as(usize, @intFromBool(isWallpaperFile(explorer_target)))) {
                        installAetherApp(explorer_target, explorer_target_directory);
                    }
                    desktop_menu = .none;
                },
                .background => {
                    if (row == 0) {
                        desktop_menu = .app_picker;
                        desktop_menu_y = @min(desktop_menu_y, s.fb.height -| 342);
                    } else if (row == 1 or row == 2) {
                        createDesktopEntry(row == 1);
                        desktop_menu = .none;
                    } else {
                        _ = pasteClipboardInto(s.desktop_directory_cluster);
                        desktop_menu = .none;
                    }
                },
                .explorer_background => {
                    _ = pasteClipboardInto(s.fs_current_directory);
                    desktop_menu = .none;
                },
                .shortcut => {
                    if (row == 0) {
                        openShortcut(menu_shortcut);
                        desktop_menu = .none;
                    } else if (row == 1) {
                        beginShortcutRename(menu_shortcut);
                    } else if (menu_shortcut < shortcut_count) {
                        for (menu_shortcut..shortcut_count - 1) |i| shortcuts[i] = shortcuts[i + 1];
                        shortcut_count -= 1;
                        if (selected_shortcut) |selected| {
                            selected_shortcut = if (selected == menu_shortcut) null else if (selected > menu_shortcut) selected - 1 else selected;
                        }
                        last_shortcut_click = null;
                        saveShortcuts();
                        desktop_menu = .none;
                    }
                },
                .app_picker => {
                    if (row < menu_apps.len) addShortcut(menu_apps[row], pending_shortcut_x, pending_shortcut_y);
                    desktop_menu = .none;
                },
                .desktop_file => {
                    if (row == 0) {
                        openDesktopFile(menu_file);
                    } else if (row == 1 and menu_file < desktop_file_count) {
                        beginFileRename(desktop_files[menu_file], s.desktop_directory_cluster);
                    } else if ((row == 2 or row == 3) and menu_file < desktop_file_count) {
                        file_clipboard = .{ .entry = desktop_files[menu_file], .directory = s.desktop_directory_cluster, .cut = row == 2 };
                        notifications.show(if (row == 2) "Item ready to move" else "Item copied to clipboard");
                    } else if (row == 4 and menu_file < desktop_file_count) {
                        const entry = desktop_files[menu_file];
                        if (fat32.deleteEntryAt(s.desktop_directory_cluster, entry.name[0..entry.name_len])) {
                            refreshDesktopFiles();
                            selected_shortcut = null;
                        } else {
                            notifications.show("Could not remove this desktop item");
                        }
                    } else if (row == 5 and menu_file < desktop_file_count) {
                        openProperties(desktop_files[menu_file]);
                    }
                    desktop_menu = .none;
                },
                .none => {},
            }
            return;
        }
        desktop_menu = .none;
    }

    const dock = dockLayout();
    if (y >= dock.y and y < s.fb.height) {
        if (x >= taskbarTrayX()) {
            if (x < taskbarTrayX() + dockMetric(38)) {
                quick_settings_open = !quick_settings_open;
                notification_center_open = false;
            } else {
                notification_center_open = !notification_center_open;
                quick_settings_open = false;
                notification_page = 0;
                if (notification_center_open) notifications.markRead();
            }
            s.start_menu_open = false;
            return;
        }
        const center_x = taskbarCenterX();
        if (x >= center_x and x < center_x + dockMetric(36)) {
            toggleStartMenu();
            return;
        }
        const app_start = taskbarAppsX();
        for (taskbar_apps, 0..) |app, index| {
            const app_x = app_start + @as(u64, @intCast(index)) * dockMetric(44);
            if (x >= app_x and x < app_x + dockMetric(36)) {
                launchApp(app);
                return;
            }
        }
    }

    // Active window is painted last, so check it first when hit-testing.
    var order: [s.windows.len]usize = undefined;
    for (0..order.len) |i| order[i] = i;
    if (s.active_window >= 0) {
        const a: usize = @intCast(s.active_window);
        for (0..s.windows.len) |offset| order[offset] = (a + 1 + offset) % s.windows.len;
    }
    var oi: usize = order.len;
    while (oi > 0) {
        oi -= 1;
        const index = order[oi];
        var win = &s.windows[index];
        if (!win.open or win.minimized) continue;
        if (x < win.x or x >= win.x + win.w or y < win.y or y >= win.y + win.h) continue;
        s.active_window = @intCast(index);
        if (!win.maximized and x >= win.x + win.w -| 16 and y >= win.y + win.h -| 16) {
            win.resizing = true;
            s.dragging = true;
            s.drag_x = x - win.x;
            s.drag_y = y - win.y;
            return;
        }
        if (win.app == .settings and y >= win.y + 78 and y < win.y + 154) {
            s.dark_theme = x >= win.x + win.w / 2;
            return;
        }
        if (win.app == .aether_runtime and win.task_id != 0 and y >= win.y + 30) {
            const local_x: u16 = @intCast(@min(@as(u64, 0xffff), x -| (win.x + 12)));
            const local_y: u16 = @intCast(@min(@as(u64, 0xffff), y -| (win.y + 38)));
            if (aetherlang.dispatchMouse(win.task_id, local_x, local_y)) |action| switch (action) {
                .none => {},
                .launch => launchAppByName(action.launch),
            };
            return;
        }
        if (win.app == .disk_manager and y >= win.y + 38) {
            disk_manager.click(win.*, x -| win.x, y -| win.y);
            return;
        }
        if (win.app == .package_manager and y >= win.y + 38) {
            switch (package_ui.click(win.*, x -| win.x, y -| win.y)) {
                .none => {},
                .removed => notifications.show("Package uninstalled"),
                .failed => notifications.show("Could not uninstall package"),
                .run => |name| {
                    if (packages.run(name)) |pid| {
                        if (!openAetherTaskWindow(pid)) {
                            _ = aetherlang.terminateTask(pid);
                            notifications.show("No free app window");
                        }
                    } else notifications.show("Could not start package");
                },
            }
            return;
        }
        if (win.app == .calculator and y >= win.y + 38) {
            calculator.click(x -| win.x, y -| win.y);
            return;
        }
        if (win.app == .task_manager and y >= win.y + 38) {
            if (y < win.y + 72) {
                if (x >= win.x + 18 and x < win.x + 118) {
                    if (task_manager_selection) |selected| {
                        if (selected < s.windows.len and s.windows[selected].open) {
                            s.windows[selected].minimized = false;
                            s.active_window = @intCast(selected);
                        }
                    }
                } else if (x >= win.x + 126 and x < win.x + 226) {
                    if (task_manager_selection) |selected| {
                        if (selected < s.windows.len and s.windows[selected].open) {
                            const pid = s.windows[selected].task_id;
                            if (pid != 0) {
                                const info = aetherlang.taskInfoByPid(pid);
                                if (info) |task| _ = aetherlang.setTaskPaused(pid, !task.paused);
                            }
                        }
                    }
                } else if (x >= win.x + 234 and x < win.x + 334) {
                    if (task_manager_selection) |selected| {
                        if (selected < s.windows.len and s.windows[selected].open and selected != index) closeWindow(selected);
                        task_manager_selection = null;
                    }
                }
                return;
            }
            if (y >= win.y + 88) {
                const row: usize = @intCast((y - (win.y + 88)) / 22);
                var visible: usize = 0;
                for (s.windows, 0..) |candidate, candidate_index| {
                    if (!candidate.open or candidate_index == index) continue;
                    if (visible == row) {
                        task_manager_selection = candidate_index;
                        return;
                    }
                    visible += 1;
                }
                task_manager_selection = null;
            }
            return;
        }
        if (win.app == .aether_studio) {
            const suggestions = studioCompletions();
            if (suggestions.count != 0) {
                const popup = studioCompletionPlacement(win.*, suggestions);
                if (x >= popup.x and x < popup.x + popup.width and y >= popup.y and y < popup.y + popup.height) {
                    const row: usize = @intCast((y - popup.y) / popup.row_height);
                    if (row < suggestions.count) {
                        studio_completion_selected = row;
                        _ = acceptStudioCompletion();
                    }
                    return;
                }
            }
            const code_x = win.x + 38;
            const code_y = win.y + 72;
            const split_x = win.x + win.w / 2;
            if (x >= win.x + 14 and x < split_x and y >= code_y and y < win.y + win.h -| 30) {
                const target_row: usize = @intCast((y - code_y) / 10);
                const target_column: usize = @intCast((x -| code_x) / 6);
                var source_start: usize = 0;
                var row: usize = 0;
                while (row < target_row and source_start < s.editor_len) : (row += 1) {
                    const newline = std.mem.indexOfScalar(u8, s.editor_buffer[source_start..s.editor_len], '\n') orelse {
                        source_start = s.editor_len;
                        break;
                    };
                    source_start += newline + 1;
                }
                const line_end = if (source_start < s.editor_len) source_start + (std.mem.indexOfScalar(u8, s.editor_buffer[source_start..s.editor_len], '\n') orelse s.editor_len - source_start) else s.editor_len;
                editor.moveCursor(source_start + @min(target_column, line_end -| source_start), false);
                return;
            }
        }
        if (win.app == .aether_studio and studio_examples_open and x >= win.x + 454 and x < win.x + 634 and y >= win.y + 62 and y < win.y + 122) {
            const row: usize = @intCast((y - (win.y + 62)) / 20);
            switch (row) {
                0 => loadStudioExample(.hello),
                1 => loadStudioExample(.files),
                2 => loadStudioExample(.state_events),
                else => {},
            }
            return;
        }
        if (win.app == .aether_studio and y >= win.y + 32 and y < win.y + 62) {
            if (x < win.x + 116) {
                if (editor.save()) aetherlang.setStudioStatus("Source saved") else aetherlang.setStudioStatus("Source save failed");
            } else if (x < win.x + 224) {
                if (aetherlang.compile(s.editor_buffer[0..s.editor_len])) {
                    if (!s.fs_mounted or !fat32.writeFileAt(s.fs_current_directory, "app.ath", aetherlang.artifact[0..aetherlang.artifact_len])) {
                        aetherlang.setStudioStatus("Build succeeded, but app.ath could not be saved");
                    } else aetherlang.setStudioStatus("Built and saved app.ath");
                }
            } else if (x < win.x + 332) {
                if (aetherlang.compile(s.editor_buffer[0..s.editor_len])) {
                    aetherlang.preview_enabled = true;
                    aetherlang.setStudioStatus("Preview updated");
                }
            } else if (x < win.x + 450) {
                runStudioBuild();
            } else if (x >= win.x + 454 and x < win.x + 570) {
                studio_examples_open = !studio_examples_open;
            }
            return;
        }
        if (win.app == .browser and y >= win.y + 30 and (win.maximized or x < win.x + win.w -| 16 or y < win.y + win.h -| 16)) {
            browser.handleMousePress(x, y, win.*);
            return;
        }
        if (win.app == .media_player and y >= win.y + 30) {
            const controls_y = win.y + win.h -| 36;
            if (y >= controls_y and y < controls_y + 26) {
                if (x >= win.x + 18 and x < win.x + 98) media_player.play() else if (x >= win.x + 106 and x < win.x + 186) media_player.stopVideo();
            } else if (x < win.x + 12 + @min(@as(u64, 214), win.w / 3)) {
                media_player.selectAt(y, win.y, win.h);
            }
            return;
        }
        if (win.app == .zip_tool and y >= win.y + 32) {
            const rel_x = x - win.x;
            const rel_y = y - win.y;
            if (rel_y >= 36 and rel_y < 64) {
                if (rel_x < 112) zip_tool.setMode(.preview) else if (rel_x < 216) zip_tool.setMode(.reader) else if (rel_x < 320) zip_tool.setMode(.create);
                return;
            }
            if (zip_tool.mode == .create) {
                if (rel_y >= 66 and rel_y < 96 and rel_x >= 300 and rel_x < 420) {
                    _ = zip_tool.createSelected();
                    return;
                }
                if (rel_y >= 66 and rel_y < 96 and rel_x >= 430 and rel_x < 570) {
                    if (zip_tool.password_enabled) zip_tool.clearCreatePassword() else zip_tool.beginCreatePasswordPrompt();
                    return;
                }
                if (rel_y >= 66 and rel_y < 96 and rel_x < 92) {
                    if (zip_tool.directory_cluster != 2) _ = zip_tool.changeDirectory("..");
                    return;
                }
                if (rel_y >= 120) {
                    const row: usize = @intCast((rel_y - 120 + @as(u64, @intCast(s.scroll_offset))) / 20);
                    if (row < zip_tool.file_count) {
                        const item = zip_tool.files[row];
                        if ((item.attributes & 0x10) != 0) {
                            _ = zip_tool.changeDirectory(item.name[0..item.name_len]);
                        } else zip_tool.selected_files[row] = !zip_tool.selected_files[row];
                    }
                    return;
                }
            } else if (zip_tool.opened_zip_len == 0) {
                if (rel_y >= 66 and rel_y < 96 and rel_x < 92) {
                    if (zip_tool.directory_cluster != 2) _ = zip_tool.changeDirectory("..");
                    return;
                }
                if (rel_y >= 120) {
                    const row: usize = @intCast((rel_y - 120 + @as(u64, @intCast(s.scroll_offset))) / 20);
                    var visible: usize = 0;
                    for (zip_tool.files[0..zip_tool.file_count]) |item| {
                        if ((item.attributes & 0x10) != 0 or !zip_tool.isZipName(item.name[0..item.name_len])) continue;
                        if (visible == row) {
                            _ = zip_tool.openArchive(item.name[0..item.name_len]);
                            return;
                        }
                        visible += 1;
                    }
                }
            } else {
                if (rel_y >= 66 and rel_y < 96) {
                    if (rel_x >= 300 and rel_x < 420 and zip_tool.mode == .reader) _ = zip_tool.extractSelected() else if (rel_x >= 430 and rel_x < 510) zip_tool.closeArchive();
                    return;
                }
                if (rel_y >= 120) {
                    const row: usize = @intCast((rel_y - 120 + @as(u64, @intCast(s.scroll_offset))) / 20);
                    if (row < zip_tool.zip_count) zip_tool.selected_zip_entry = row;
                    return;
                }
            }
            return;
        }
        if (win.app == .files and x >= win.x + 1 and x < win.x + filesSidebarWidth(win.*) and y >= win.y + 32 and y < win.y + win.h -| 24) {
            const local_y = y - win.y;
            if (local_y >= 61 and local_y < 84) {
                goFilesHome();
            } else if (local_y >= 87 and local_y < 110) {
                goFilesHome();
            } else if (local_y >= 132 and local_y < 158) {
                if (usb.storageReady() and fat32.primaryDevice() != 2) {
                    selectFilesystemVolume(!fat32.usbSelected());
                } else navigateExplorerPath(null);
            } else if (local_y >= 158 and local_y < 182 and usb.storageReady() and fat32.primaryDevice() != 2) {
                ejectUsbStorage();
            }
            return;
        }
        if (win.app == .files and y >= win.y + 32 and y < win.y + 74) {
            const sidebar_w = filesSidebarWidth(win.*);
            const search_w = @min(@as(u64, 200), win.w / 3);
            const search_x = win.x + win.w -| 18 -| search_w;
            if (x >= search_x) {
                search.focused = true;
            } else if (x >= win.x + sidebar_w + 12) {
                if (x < win.x + sidebar_w + 64) {
                    goFilesHome();
                } else if (s.fs_current_path_len > 1) {
                    var last_component: ?usize = null;
                    for (s.fs_current_path[0..s.fs_current_path_len], 0..) |ch, char_index| {
                        if (ch == '/' and char_index != 0) last_component = explorerPathComponentAt(char_index + 1);
                    }
                    if (last_component) |component| navigateExplorerPath(component);
                }
            }
            return;
        }
        if (win.app == .files and y >= win.y + 78) {
            const count = if (search.query_len != 0) search.result_count else s.fs_entry_count;
            const item_index = filesEntryAt(win.*, x, y, count);
            if (search.query_len != 0) {
                if (item_index) |result_index| {
                    const result = search.results[result_index];
                    openFile(result.entry.name[0..result.entry.name_len], result.parent_cluster);
                }
                search.focused = false;
                return;
            }
            if (item_index) |entry_index| {
                const entry = s.fs_entries[entry_index];
                const name = entry.name[0..entry.name_len];
                if ((entry.attributes & 0x10) != 0) {
                    if (fat32.changeDirectory(s.fs_current_directory, name)) |next| {
                        search.reset();
                        s.fs_current_directory = next;
                        if (s.fs_current_path_len > 1 and s.fs_current_path_len + name.len + 1 < s.fs_current_path.len) {
                            s.fs_current_path[s.fs_current_path_len] = '/';
                            s.fs_current_path_len += 1;
                        }
                        if (s.fs_current_path_len + name.len < s.fs_current_path.len) {
                            @memcpy(s.fs_current_path[s.fs_current_path_len..][0..name.len], name);
                            s.fs_current_path_len += name.len;
                        }
                        s.scroll_offset = 0;
                        s.fs_entry_count = fat32.listDirectory(next, &s.fs_entries);
                    }
                } else {
                    explorer_drag_entry = entry;
                    explorer_drag_directory = s.fs_current_directory;
                    explorer_drag_source_window = index;
                    explorer_drag_press_x = x;
                    explorer_drag_press_y = y;
                    explorer_dragged = false;
                }
                return;
            }
            search.focused = false;
            return;
        }
        if (y < win.y + 30) {
            const title_x = x - win.x;
            if (title_x >= 8 and title_x < 28) {
                closeWindow(index);
                s.active_window = -1;
            } else if (title_x >= 28 and title_x < 46) {
                win.minimized = true;
                s.active_window = -1;
            } else if (title_x >= 46 and title_x < 64) {
                toggleMaximize(index);
            } else if (!win.maximized) {
                s.dragging = true;
                s.drag_x = x - win.x;
                s.drag_y = y - win.y;
            }
        }
        return;
    }
    if (shortcutAt(x, y)) |shortcut_index| {
        dragging_shortcut = shortcut_index;
        shortcut_dragged = false;
        pending_file_click = null;
        selected_shortcut = shortcut_index;
        shortcut_press_x = x;
        shortcut_press_y = y;
        shortcut_origin_x = shortcuts[shortcut_index].x;
        shortcut_origin_y = shortcuts[shortcut_index].y;
        desktop_menu = .none;
        return;
    }
    if (desktopFileAt(x, y)) |file_index| {
        selected_shortcut = shortcut_capacity + file_index;
        dragging_file = file_index;
        shortcut_dragged = false;
        pending_file_click = file_index;
        shortcut_press_x = x;
        shortcut_press_y = y;
        shortcut_origin_x = desktop_file_positions[file_index].x;
        shortcut_origin_y = desktop_file_positions[file_index].y;
        desktop_menu = .none;
        return;
    }
    selected_shortcut = null;
    last_shortcut_click = null;
    pending_file_click = null;
    desktop_menu = .none;
    refreshDesktopFiles();
}

fn launchAppByName(name: []const u8) void {
    for (menu_apps) |candidate| if (std.ascii.eqlIgnoreCase(appTitle(candidate), name)) {
        launchApp(candidate);
        return;
    };
    notifications.show("That app name is not installed");
}

pub fn drawWindow(index: usize) void {
    const win = s.windows[index];
    if (!win.open or win.minimized) return;
    const bounds = canvas.clipBounds();
    if (win.x >= bounds.right or win.y >= bounds.bottom or win.x +| win.w <= bounds.left or win.y +| win.h <= bounds.top) return;
    const is_files = win.app == .files;
    const panel = if (is_files and s.dark_theme) canvas.color(27, 30, 39) else if (s.dark_theme) canvas.color(27, 27, 29) else canvas.color(250, 250, 250);
    const title = if (is_files and s.dark_theme) canvas.color(34, 38, 49) else if (s.dark_theme) (if (s.active_window == @as(i8, @intCast(index))) canvas.color(48, 48, 50) else canvas.color(34, 34, 36)) else (if (s.active_window == @as(i8, @intCast(index))) canvas.color(232, 232, 232) else canvas.color(242, 242, 242));
    const border = if (is_files and s.dark_theme) canvas.color(75, 82, 98) else if (s.dark_theme) canvas.color(78, 78, 80) else canvas.color(205, 205, 205);
    const text = if (s.dark_theme) canvas.color(238, 238, 238) else canvas.color(32, 32, 32);
    const muted = if (s.dark_theme) canvas.color(158, 158, 158) else canvas.color(95, 95, 95);
    const accent = if (s.dark_theme) canvas.color(205, 205, 205) else canvas.color(55, 55, 55);
    canvas.fillRoundedRect(win.x, win.y, win.w, win.h, if (is_files) 10 else 6, border);
    canvas.fillRoundedRect(win.x + 1, win.y + 1, win.w -| 2, win.h -| 2, if (is_files) 9 else 5, panel);
    canvas.fillRoundedTopRect(win.x + 1, win.y + 1, win.w -| 2, 29, if (is_files) 8 else 5, title);
    canvas.fillRoundedRect(win.x + 12, win.y + 9, 12, 12, 6, canvas.color(255, 95, 86));
    canvas.fillRoundedRect(win.x + 30, win.y + 9, 12, 12, 6, canvas.color(255, 189, 46));
    canvas.fillRoundedRect(win.x + 48, win.y + 9, 12, 12, 6, canvas.color(39, 201, 63));
    if (win.app == .editor) {
        const title_x = win.x + 72;
        const title_y = win.y + 11;
        font.drawText(title_x, title_y, "Text Editor (", 1, text);
        const title_capacity: usize = @intCast((win.w -| 164) / 6);
        const name_capacity = @min(s.editor_filename_len, title_capacity -| 16);
        var display_name: [255]u8 = @splat(0);
        for (s.editor_filename[0..name_capacity], 0..) |ch, i| {
            display_name[i] = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        }
        const name_x = title_x + 78;
        font.drawText(name_x, title_y, display_name[0..name_capacity], 1, text);
        const suffix_x = name_x + @as(u64, @intCast(name_capacity)) * 6;
        font.drawText(suffix_x, title_y, ")", 1, text);
        if (s.editor_dirty) font.drawText(suffix_x + 6, title_y, "*", 1, canvas.color(255, 190, 64));
    } else if (win.app == .files) {
        const label = "Files";
        font.drawText(win.x + win.w / 2 -| 12, win.y + 11, label, 1, text);
    } else if (win.app == .browser) {
        font.drawText(win.x + 72, win.y + 11, "Browser", 1, text);
        const document_title = browser.documentTitle();
        if (document_title.len != 0) {
            const capacity: usize = @intCast((win.w -| 180) / 6);
            font.drawText(win.x + 126, win.y + 11, document_title[0..@min(document_title.len, capacity)], 1, muted);
        }
    } else if (win.app == .image_viewer) {
        font.drawText(win.x + 72, win.y + 11, "Image Viewer (", 1, text);
        const name = media.currentName();
        const max_name: usize = @intCast((win.w -| 180) / 6);
        const name_len = @min(name.len, max_name);
        font.drawText(win.x + 162, win.y + 11, name[0..name_len], 1, text);
        font.drawText(win.x + 162 + @as(u64, @intCast(name_len)) * 6, win.y + 11, ")", 1, text);
    } else if (win.app == .aether_runtime and win.task_id != 0) {
        const title_name = taskName(win.task_id) orelse "Aether App";
        const title_label = if (std.mem.endsWith(u8, title_name, ".ath")) title_name[0 .. title_name.len - 4] else title_name;
        const title_x = win.x + 72;
        const title_color = if (aetherlang.taskInfoByPid(win.task_id)) |info| canvas.color(@truncate(info.package.icon_color >> 16), @truncate(info.package.icon_color >> 8), @truncate(info.package.icon_color)) else accent;
        canvas.fillRoundedRect(title_x, win.y + 11, 10, 10, 5, title_color);
        const visible = @min(title_label.len, @as(usize, @intCast((win.w -| 104) / 6)));
        font.drawText(title_x + 16, win.y + 11, title_label[0..visible], 1, text);
    } else {
        font.drawText(win.x + 72, win.y + 11, appTitle(win.app), 1, text);
    }

    const cx = win.x + 18;
    const cy = win.y + 52;
    switch (win.app) {
        .files => {
            const sidebar_w = filesSidebarWidth(win);
            const sidebar_x = win.x + 1;
            const sidebar_y = win.y + 30;
            const sidebar_h = win.h -| 31;
            const sidebar_bg = if (s.dark_theme) canvas.color(23, 25, 32) else canvas.color(241, 243, 247);
            const content_bg = if (s.dark_theme) canvas.color(27, 30, 39) else canvas.color(252, 252, 253);
            const divider = if (s.dark_theme) canvas.color(53, 57, 68) else canvas.color(220, 223, 230);
            const secondary = if (s.dark_theme) canvas.color(147, 155, 171) else canvas.color(112, 119, 132);
            canvas.fillRect(sidebar_x, sidebar_y, sidebar_w, sidebar_h, sidebar_bg);
            canvas.fillRect(sidebar_x + sidebar_w, sidebar_y, 1, sidebar_h, divider);
            canvas.fillRect(sidebar_x + sidebar_w + 1, sidebar_y, win.w -| sidebar_w -| 2, sidebar_h, content_bg);
            font.drawText(win.x + 12, win.y + 46, "FAVORITES", 1, secondary);
            canvas.fillRoundedRect(win.x + 8, win.y + 59, sidebar_w -| 16, 22, 4, if (s.dark_theme) canvas.color(47, 53, 68) else canvas.color(226, 231, 243));
            font.drawText(win.x + 18, win.y + 67, "> Home", 1, text);
            font.drawText(win.x + 18, win.y + 91, "> Recent", 1, text);
            font.drawText(win.x + 12, win.y + 119, "LOCATIONS", 1, secondary);
            if (!usb.storageReady() or fat32.primaryDevice() == 2 or fat32.usbSelected()) canvas.fillRoundedRect(win.x + 8, win.y + 132, sidebar_w -| 16, 22, 4, if (s.dark_theme) canvas.color(47, 53, 68) else canvas.color(226, 231, 243));
            font.drawText(win.x + 18, win.y + 140, if (fat32.usbSelected()) "[] USB Drive" else "[] Aether disk", 1, text);
            if (usb.storageReady() and fat32.primaryDevice() != 2) font.drawText(win.x + 18, win.y + 164, "Eject USB", 1, secondary);

            const main_left = win.x + sidebar_w;
            const breadcrumb_x = main_left + 14;
            const breadcrumb_y = win.y + 47;
            font.drawText(breadcrumb_x, breadcrumb_y, "Home", 1, secondary);
            font.drawText(breadcrumb_x + 31, breadcrumb_y, ">", 1, secondary);
            var leaf_start: usize = 0;
            if (s.fs_current_path_len > 1) {
                var i: usize = 1;
                while (i < s.fs_current_path_len) : (i += 1) {
                    if (s.fs_current_path[i] == '/') leaf_start = i + 1;
                }
            }
            const leaf = if (leaf_start < s.fs_current_path_len) s.fs_current_path[leaf_start..s.fs_current_path_len] else "Home";
            const leaf_len = @min(leaf.len, @as(usize, @intCast((win.w -| sidebar_w -| 250) / 6)));
            font.drawText(breadcrumb_x + 43, breadcrumb_y, leaf[0..leaf_len], 1, text);
            if (usb.storageReady() and fat32.primaryDevice() != 2) font.drawText(main_left + 14, win.y + 62, if (fat32.usbSelected()) "USB Drive" else "Aether disk", 1, secondary);
            const search_w = @min(@as(u64, 200), win.w / 3);
            const search_x = win.x + win.w -| 18 -| search_w;
            const search_y = win.y + 38;
            canvas.fillRoundedRect(search_x, search_y, search_w, 24, 5, if (s.dark_theme) canvas.color(20, 22, 29) else canvas.color(255, 255, 255));
            canvas.fillRoundedRect(search_x, search_y, search_w, 1, 1, divider);
            canvas.fillRoundedRect(search_x, search_y + 23, search_w, 1, 1, divider);
            const query_text = if (search.query_len == 0) "Search" else search.query[0..search.query_len];
            const visible_chars: usize = @intCast((search_w -| 12) / 6);
            const query_start = if (query_text.len > visible_chars) query_text.len - visible_chars else 0;
            font.drawText(search_x + 8, search_y + 8, query_text[query_start..], 1, if (search.query_len == 0) muted else text);
            if (s.fs_mounted) {
                const entry_count = if (search.query_len != 0) search.result_count else s.fs_entry_count;
                const columns = filesGridColumns(win);
                const cell_w = filesGridCellWidth(win);
                const grid_top = win.y + 82;
                const scroll: u64 = @intCast(@max(0, s.scroll_offset));
                for (0..entry_count) |item_index| {
                    const row = item_index / columns;
                    const col = item_index % columns;
                    const tile_x = main_left + 10 + @as(u64, @intCast(col)) * cell_w;
                    const tile_y = grid_top + @as(u64, @intCast(row)) * 100 -| scroll;
                    if (tile_y + 94 < grid_top or tile_y >= win.y + win.h -| 20) continue;
                    const entry = if (search.query_len != 0) search.results[item_index].entry else s.fs_entries[item_index];
                    const parent = if (search.query_len != 0) search.results[item_index].parent_cluster else s.fs_current_directory;
                    const selected = selected_explorer_directory == parent and selected_explorer_entry != null and selected_explorer_entry.?.name_len == entry.name_len and std.mem.eql(u8, selected_explorer_entry.?.name[0..entry.name_len], entry.name[0..entry.name_len]);
                    if (selected) canvas.fillRoundedRect(tile_x + 4, tile_y + 2, cell_w -| 8, 78, 5, if (s.dark_theme) canvas.color(49, 57, 76) else canvas.color(224, 232, 247));
                    if (isRenamingEntry(entry, parent)) {
                        drawInlineRename(tile_x + 2, tile_y + 62, cell_w -| 4, 18, text);
                    } else {
                        if ((entry.attributes & 0x10) != 0) {
                            const folder = canvas.color(226, 185, 91);
                            canvas.fillRoundedRect(tile_x + cell_w / 2 -| 11, tile_y + 24, 34, 15, 2, folder);
                            canvas.fillRoundedRect(tile_x + cell_w / 2 -| 9, tile_y + 20, 15, 7, 2, folder);
                        } else {
                            const name = entry.name[0..entry.name_len];
                            const is_ath = std.mem.endsWith(u8, name, ".ath");
                            const paper = if (is_ath) canvas.color(179, 155, 255) else canvas.color(223, 239, 250);
                            canvas.fillRoundedRect(tile_x + cell_w / 2 -| 9, tile_y + 15, 20, 26, 3, paper);
                            const ink = if (is_ath) canvas.color(96, 72, 170) else canvas.color(83, 143, 177);
                            canvas.fillRect(tile_x + cell_w / 2 -| 5, tile_y + 22, 11, 2, ink);
                            canvas.fillRect(tile_x + cell_w / 2 -| 5, tile_y + 27, 11, 2, ink);
                            canvas.fillRect(tile_x + cell_w / 2 -| 5, tile_y + 32, 8, 2, ink);
                        }
                        const max_name: usize = @intCast(@max(1, (cell_w -| 12) / 6));
                        font.drawText(tile_x + 6, tile_y + 52, entry.name[0..@min(entry.name_len, max_name)], 1, text);
                    }
                }
                if (entry_count == 0) font.drawText(main_left + 18, win.y + 100, if (search.query_len == 0) "This folder is empty" else if (!search.has_searched) "Press Enter to search all files" else search.status, 1, muted);
            } else font.drawText(main_left + 18, win.y + 100, "No disk is mounted", 1, muted);
        },
        .settings => {
            font.drawText(cx, cy, "Personalization", 1, text);
            font.drawText(cx, cy + 24, "Choose your appearance", 1, muted);
            const option_y = cy + 48;
            const option_w = (win.w -| 56) / 2;
            const light_selected = !s.dark_theme;
            const dark_selected = s.dark_theme;
            canvas.fillRect(cx, option_y, option_w, 44, if (light_selected) canvas.color(220, 220, 220) else if (s.dark_theme) canvas.color(42, 42, 44) else canvas.color(238, 238, 238));
            canvas.fillRect(cx + option_w + 8, option_y, option_w, 44, if (dark_selected) canvas.color(72, 72, 74) else if (s.dark_theme) canvas.color(42, 42, 44) else canvas.color(238, 238, 238));
            font.drawText(cx + 14, option_y + 17, "Light", 1, if (light_selected) canvas.color(28, 28, 28) else text);
            font.drawText(cx + option_w + 22, option_y + 17, "Dark", 1, if (dark_selected) canvas.color(255, 255, 255) else text);
            font.drawText(cx, option_y + 62, if (s.dark_theme) "Dark theme is active" else "Light theme is active", 1, muted);
        },
        .terminal => {
            const prompt_color = if (s.dark_theme) canvas.color(205, 205, 205) else canvas.color(55, 55, 55);
            const line_height: u64 = 10;
            const history_rows: usize = @intCast(@max(1, (win.y + win.h -| 34 -| cy) / line_height));
            const total_lines = s.terminal_history_count + 1;
            const visible_end = total_lines -| @min(s.terminal_view_offset, total_lines - 1);
            const first_line = visible_end -| @min(history_rows, visible_end);
            const visible_rows = visible_end - first_line;
            const max_chars: usize = @intCast(@max(1, (win.w -| 36) / 6));
            for (0..visible_rows) |row| {
                const line_index = first_line + row;
                const y = cy + @as(u64, @intCast(row)) * line_height;
                if (line_index == s.terminal_history_count) {
                    font.drawText(cx, y, "aether@os:~$", 1, prompt_color);
                    const input_x = cx + 84;
                    const visible_chars = @min(s.terminal_len, @as(usize, @intCast((win.w -| 126) / 6)));
                    const view_start = if (s.terminal_cursor > visible_chars) s.terminal_cursor - visible_chars else 0;
                    const view_end = @min(s.terminal_len, view_start + visible_chars);
                    var char_index = view_start;
                    while (char_index < view_end) : (char_index += 1) {
                        const selected = if (s.terminal_selection) |anchor|
                            char_index >= @min(anchor, s.terminal_cursor) and char_index < @max(anchor, s.terminal_cursor)
                        else
                            false;
                        const px = input_x + @as(u64, @intCast(char_index - view_start)) * 6;
                        if (selected) canvas.fillRect(px, y -| 2, 6, 10, accent);
                        font.drawText(px, y, s.terminal_line[char_index .. char_index + 1], 1, if (selected) canvas.color(10, 18, 32) else text);
                    }
                    if (s.terminal_cursor >= view_start and s.terminal_cursor <= view_end) {
                        const caret_x = input_x + @as(u64, @intCast(s.terminal_cursor - view_start)) * 6;
                        canvas.fillRect(caret_x, y -| 2, if (s.terminal_insert) 2 else 5, 9, accent);
                    }
                    continue;
                }
                const history_index = (s.terminal_history_head + s.terminal_history.len - s.terminal_history_count + line_index) % s.terminal_history.len;
                const entry = s.terminal_history[history_index];
                if (entry.kind == .command) {
                    font.drawText(cx, y, "aether@os:~$", 1, prompt_color);
                    const text_len = @min(@as(usize, entry.len), max_chars -| 14);
                    font.drawText(cx + 84, y, entry.text[0..text_len], 1, text);
                } else {
                    const ink = switch (entry.kind) {
                        .success => canvas.color(116, 220, 151),
                        .failure => canvas.color(255, 119, 128),
                        else => canvas.color(194, 205, 220),
                    };
                    font.drawText(cx, y, entry.text[0..@min(@as(usize, entry.len), max_chars)], 1, ink);
                }
            }
        },
        .editor => {
            const columns: usize = @intCast(@max(1, (win.w -| 40) / 6));
            const rows: usize = @intCast(@max(1, (win.h -| 64) / 10));
            const editor_y = cy;
            const selection = editor.selectedRange();
            var line: usize = 0;
            var column: usize = 0;
            for (s.editor_buffer[0..s.editor_len], 0..) |ch, char_index| {
                if (line >= rows) break;
                if (ch == '\n' or column >= columns) {
                    line += 1;
                    column = 0;
                    if (ch == '\n') continue;
                }
                if (line < rows) {
                    const px = cx + @as(u64, @intCast(column)) * 6;
                    const py = editor_y + @as(u64, @intCast(line)) * 10;
                    const selected = if (selection) |range| char_index >= range.first and char_index < range.last else false;
                    if (selected) canvas.fillRect(px, py, 6, 8, accent);
                    font.drawText(px, py, &.{ch}, 1, if (selected) canvas.color(10, 18, 32) else text);
                }
                if (char_index < s.editor_cursor) {
                    if (ch == '\n' or column + 1 >= columns) {
                        line += 1;
                        column = 0;
                    } else column += 1;
                } else column += 1;
            }
            canvas.fillRect(cx + @as(u64, @intCast(column)) * 6, editor_y + @as(u64, @intCast(line)) * 10, 2, 8, accent);
        },
        .system => {
            const value_x = cx + 112;
            font.drawText(cx, cy, "Processor", 1, text);
            font.drawTextNumber(value_x, cy, smp.onlineCount(), " CPU(s) online", 0, muted);
            font.drawText(cx, cy + 30, "Graphics", 1, text);
            font.drawText(value_x, cy + 30, if (virtio_gpu.isActive()) "VirtIO GPU 2D" else "VESA / GOP framebuffer", 1, muted);
            font.drawText(cx, cy + 60, "Memory", 1, text);
            font.drawTextNumber(value_x, cy + 60, pmm.totalMemoryBytes() / (1024 * 1024), " MiB RAM", 0, muted);
            font.drawText(cx, cy + 90, "Display", 1, text);
            font.drawTextNumber(value_x, cy + 90, s.fb.width, " x ", s.fb.height, muted);
            font.drawText(cx, cy + 120, "Storage", 1, text);
            font.drawText(value_x, cy + 120, if (s.fs_mounted) "Disk ready" else "No disk detected", 1, muted);
            font.drawText(cx, cy + 150, "Firmware", 1, text);
            font.drawText(value_x, cy + 150, if (s.boot_is_uefi) "UEFI" else "BIOS", 1, muted);
            font.drawText(cx, cy + 180, "Ethernet", 1, text);
            font.drawText(value_x, cy + 180, if (!s.ethernet_present) "Not detected" else if (s.ethernet_link_up) "Connected" else "Cable disconnected", 1, muted);
            font.drawText(cx, cy + 210, "USB", 1, text);
            font.drawTextNumber(value_x, cy + 210, s.usb_controller_count, " controller(s)", 0, muted);
            if (usb.controllers().len != 0) {
                const controller = usb.controllers()[0];
                font.drawText(value_x, cy + 228, usb.controllerName(controller), 1, muted);
                font.drawText(value_x + 36, cy + 228, "PCI ", 1, muted);
                drawHex16(value_x + 60, cy + 228, controller.vendor_id, muted);
                font.drawText(value_x + 84, cy + 228, ":", 1, muted);
                drawHex16(value_x + 90, cy + 228, controller.device_id, muted);
            }
            font.drawText(cx, cy + 258, "Audio", 1, text);
            font.drawText(value_x, cy + 258, audio.description(), 1, muted);
            if (audio.controllers().len != 0) {
                const controller = audio.controllers()[0];
                font.drawText(value_x, cy + 276, audio.controllerName(controller), 1, muted);
                font.drawText(value_x + 36, cy + 276, "PCI ", 1, muted);
                drawHex16(value_x + 60, cy + 276, controller.vendor_id, muted);
                font.drawText(value_x + 84, cy + 276, ":", 1, muted);
                drawHex16(value_x + 90, cy + 276, controller.device_id, muted);
            }
            font.drawText(cx, cy + 306, "Account", 1, text);
            font.drawText(value_x, cy + 306, s.account_name[0..nameLen(&s.account_name)], 1, muted);
            font.drawText(cx, cy + 336, "Memory in use", 1, text);
            font.drawTextNumber(value_x, cy + 336, pmm.usedMemoryBytes() / (1024 * 1024), " MiB / ", pmm.totalMemoryBytes() / (1024 * 1024), muted);
            font.drawText(cx, cy + 366, "Network", 1, text);
            if (s.network_configured) font.drawIPv4(value_x, cy + 366, s.ipv4_address, muted) else font.drawText(value_x, cy + 366, "Waiting for DHCP", 1, muted);
        },
        .browser => browser.draw(win),
        .image_viewer => {
            const view_x = win.x + 8;
            const view_y = win.y + 38;
            const view_w = win.w -| 16;
            const view_h = win.h -| 48;
            canvas.fillRect(view_x, view_y, view_w, view_h, canvas.color(10, 12, 18));
            if (media.current()) |picture| {
                media.drawFit(picture, view_x, view_y, view_w, view_h);
                font.drawText(view_x + 6, win.y + win.h -| 18, media.currentName(), 1, canvas.color(190, 200, 216));
            } else {
                font.drawText(cx, cy, "Unsupported or damaged image", 1, canvas.color(255, 119, 128));
            }
        },
        .media_player => {
            const list_x = win.x + 12;
            const list_y = win.y + 38;
            const list_w = @min(@as(u64, 214), win.w / 3);
            const list_h = win.h -| 82;
            const player_x = list_x + list_w + 8;
            const player_y = list_y;
            const player_w = win.x + win.w -| 12 -| player_x;
            const player_h = list_h;
            canvas.fillRect(list_x, list_y, list_w, list_h, if (s.dark_theme) canvas.color(20, 20, 22) else canvas.color(244, 244, 244));
            canvas.fillRect(player_x, player_y, player_w, player_h, canvas.color(8, 10, 14));
            for (media_player.entries[0..media_player.count], 0..) |entry, i| {
                const row_y = list_y + 10 + @as(u64, @intCast(i)) * 22;
                if (row_y + 18 >= list_y + list_h) break;
                const is_selected = i == media_player.selected;
                if (is_selected) canvas.fillRect(list_x + 4, row_y -| 2, list_w -| 8, 18, if (s.dark_theme) canvas.color(62, 62, 64) else canvas.color(224, 224, 224));
                font.drawText(list_x + 8, row_y, entry.name[0..entry.name_len], 1, if (is_selected) accent else text);
            }
            if (media_player.count == 0) font.drawText(list_x + 8, list_y + 12, "No media files", 1, muted);
            if (player_w > 0 and player_h > 0) media_player.drawVideo(player_x, player_y, player_w, player_h);
            const controls_y = win.y + win.h -| 32;
            canvas.fillRect(win.x + 18, controls_y, 80, 24, if (s.dark_theme) canvas.color(55, 55, 57) else canvas.color(222, 222, 222));
            font.drawTextCentered(win.x + 18, controls_y, 80, 24, "Play", 1, accent);
            canvas.fillRect(win.x + 106, controls_y, 80, 24, if (s.dark_theme) canvas.color(38, 38, 40) else canvas.color(235, 235, 235));
            font.drawTextCentered(win.x + 106, controls_y, 80, 24, "Stop", 1, text);
        },
        .zip_tool => {
            const tab_y = win.y + 36;
            const tabs = [_][]const u8{ "Preview", "Reader", "Create" };
            const modes = [_]zip_tool.Mode{ .preview, .reader, .create };
            for (tabs, 0..) |label, i| {
                const tx = win.x + 12 + @as(u64, @intCast(i)) * 104;
                canvas.fillRoundedRect(tx, tab_y, 96, 24, 5, if (zip_tool.mode == modes[i]) accent else if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
                font.drawTextCentered(tx, tab_y, 96, 24, label, 1, if (zip_tool.mode == modes[i]) canvas.color(255, 255, 255) else text);
            }
            const action_y = win.y + 66;
            if (zip_tool.mode == .create) {
                canvas.fillRect(win.x + 12, action_y, 72, 24, if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
                font.drawTextCentered(win.x + 12, action_y, 72, 24, "Up", 1, text);
                canvas.fillRect(win.x + 300, action_y, 112, 24, accent);
                font.drawTextCentered(win.x + 300, action_y, 112, 24, "Create ZIP", 1, canvas.color(255, 255, 255));
                canvas.fillRect(win.x + 430, action_y, 140, 24, if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
                font.drawTextCentered(win.x + 430, action_y, 140, 24, if (zip_tool.password_enabled) "AES-256: On" else "Set Password", 1, if (zip_tool.password_enabled) accent else text);
                font.drawText(cx, win.y + 98, "Select files in this folder", 1, muted);
                for (zip_tool.files[0..zip_tool.file_count], 0..) |item, i| {
                    const row_y = win.y + 120 + @as(u64, @intCast(i)) * 20 -| @as(u64, @intCast(s.scroll_offset));
                    if (row_y > win.y + win.h -| 34) break;
                    const dir = (item.attributes & 0x10) != 0;
                    font.drawText(cx, row_y, if (dir) "[dir]" else if (zip_tool.selected_files[i]) "[x]" else "[ ]", 1, accent);
                    font.drawText(cx + 36, row_y, item.name[0..item.name_len], 1, text);
                    if (dir) font.drawText(cx + 36 + @as(u64, item.name_len) * 6, row_y, "/", 1, accent);
                }
            } else if (zip_tool.opened_zip_len == 0) {
                canvas.fillRect(win.x + 12, action_y, 72, 24, if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
                font.drawTextCentered(win.x + 12, action_y, 72, 24, "Up", 1, text);
                font.drawText(cx, win.y + 98, "Choose a ZIP archive", 1, muted);
                var row: u64 = 0;
                for (zip_tool.files[0..zip_tool.file_count]) |item| {
                    if ((item.attributes & 0x10) != 0 or !zip_tool.isZipName(item.name[0..item.name_len])) continue;
                    const row_y = win.y + 120 + row * 20 -| @as(u64, @intCast(s.scroll_offset));
                    if (row_y > win.y + win.h -| 34) break;
                    font.drawText(cx, row_y, item.name[0..item.name_len], 1, text);
                    row += 1;
                }
            } else {
                if (zip_tool.mode == .reader) {
                    canvas.fillRect(win.x + 300, action_y, 112, 24, accent);
                    font.drawTextCentered(win.x + 300, action_y, 112, 24, "Extract", 1, canvas.color(255, 255, 255));
                }
                canvas.fillRect(win.x + 430, action_y, 72, 24, if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
                font.drawTextCentered(win.x + 430, action_y, 72, 24, "Close", 1, text);
                font.drawText(cx, win.y + 98, zip_tool.opened_zip[0..zip_tool.opened_zip_len], 1, accent);
                for (zip_tool.zip_entries[0..zip_tool.zip_count], 0..) |entry, i| {
                    const row_y = win.y + 120 + @as(u64, @intCast(i)) * 20 -| @as(u64, @intCast(s.scroll_offset));
                    if (row_y > win.y + win.h -| 34) break;
                    if (zip_tool.selected_zip_entry == i) canvas.fillRect(cx -| 4, row_y -| 2, win.w -| 32, 16, if (s.dark_theme) canvas.color(62, 62, 64) else canvas.color(224, 224, 224));
                    font.drawText(cx, row_y, entry.path[0..entry.path_len], 1, text);
                    font.drawTextNumber(win.x + win.w -| 140, row_y, entry.size, " bytes", 0, muted);
                }
            }
            font.drawText(cx, win.y + win.h -| 22, zip_tool.status, 1, muted);
        },
        .game => game.draw(win),
        .network_status, .about => {},
        .accounts => {
            font.drawText(cx, cy, "Current local account", 1, accent);
            font.drawText(cx, cy + 28, s.account_name[0..nameLen(&s.account_name)], 1, text);
            font.drawText(cx, cy + 56, "Home directory", 1, muted);
            font.drawText(cx, cy + 74, s.account_home[0..nameLen(&s.account_home)], 1, text);
            font.drawText(cx, cy + 112, "Create accounts with: useradd NAME", 1, muted);
            font.drawText(cx, cy + 130, "Switch with: su NAME  |  whoami", 1, muted);
            font.drawText(cx, cy + 166, "Local folders are on the data disk.", 1, muted);
            font.drawText(cx, cy + 194, "This build has no password isolation yet.", 1, canvas.color(255, 190, 64));
        },
        .aether_studio => {
            const button_y = win.y + 36;
            const button_x = [_]u64{ win.x + 12, win.x + 120, win.x + 228, win.x + 336, win.x + 454 };
            const button_w = [_]u64{ 100, 100, 100, 110, 116 };
            const labels = [_][]const u8{ "Save source", "Build .ath", "Preview", "Build & Run", "Examples" };
            for (button_x, 0..) |bx, i| {
                canvas.fillRoundedRect(bx, button_y, button_w[i], 22, 4, if (i == 4 and studio_examples_open) accent else if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(226, 226, 226));
                font.drawText(bx + 8, button_y + 8, labels[i], 1, if (i == 4 and studio_examples_open) canvas.color(255, 255, 255) else accent);
            }
            const split_x = win.x + win.w / 2;
            const code_x = win.x + 38;
            const code_y = win.y + 72;
            canvas.fillRect(win.x + 14, code_y -| 4, win.w / 2 -| 18, win.h -| 108, if (s.dark_theme) canvas.color(15, 15, 15) else canvas.color(255, 255, 255));
            var lines = std.mem.splitScalar(u8, s.editor_buffer[0..s.editor_len], '\n');
            var row: u64 = 0;
            while (lines.next()) |line| : (row += 1) {
                if (code_y + row * 10 >= win.y + win.h -| 30) break;
                const row_y = code_y + row * 10;
                const is_error_line = aetherlang.compile_diagnostic_active and row + 1 == aetherlang.diagnosticLine();
                if (is_error_line) canvas.fillRect(win.x + 14, row_y -| 1, win.w / 2 -| 18, 10, if (s.dark_theme) canvas.color(66, 28, 30) else canvas.color(255, 230, 230));
                var number_buffer: [8]u8 = undefined;
                const number_text = std.fmt.bufPrint(&number_buffer, "{d}", .{row + 1}) catch "";
                font.drawText(win.x + 16, row_y, number_text, 1, if (is_error_line) canvas.color(220, 65, 65) else muted);
                font.drawText(code_x, row_y, line[0..@min(line.len, @as(usize, @intCast((win.w / 2 -| 56) / 6)))], 1, if (is_error_line) canvas.color(220, 65, 65) else text);
            }
            const cursor_cell = studioCompletionCursorCell();
            const caret_x = code_x + cursor_cell.column * 6;
            const caret_y = code_y + cursor_cell.row * 10;
            if (caret_x < split_x -| 4 and caret_y + 8 < win.y + win.h -| 24)
                canvas.fillRect(caret_x, caret_y, 2, 8, accent);
            font.drawText(split_x + 8, win.y + 58, "App preview", 1, muted);
            const preview_x = split_x + 8;
            const preview_y = win.y + 78;
            const preview_w = win.x + win.w -| preview_x -| 14;
            const preview_h = win.y + win.h -| preview_y -| 202;
            canvas.fillRect(preview_x, preview_y, preview_w, preview_h, if (s.dark_theme) canvas.color(12, 12, 12) else canvas.color(236, 236, 236));
            aetherlang.drawPreview(preview_x, preview_y, preview_w, preview_h);
            const sdk_y = preview_y + preview_h + 10;
            canvas.fillRect(preview_x, sdk_y, preview_w, 144, if (s.dark_theme) canvas.color(18, 18, 18) else canvas.color(246, 246, 246));
            font.drawText(preview_x + 8, sdk_y + 7, "AetherLang SDK", 1, accent);
            font.drawText(preview_x + 8, sdk_y + 23, "API 3: ui / os / fs / graphics / state", 1, text);
            font.drawText(preview_x + 8, sdk_y + 39, "UI: label panel button textField roundedPanel", 1, text);
            font.drawText(preview_x + 8, sdk_y + 55, "State: var u32; number; set/add on click or key", 1, text);
            font.drawText(preview_x + 8, sdk_y + 71, "Logic: if value == n { }  ·  repeat 1..32", 1, text);
            font.drawText(preview_x + 8, sdk_y + 87, "OS: info clock devices network  ·  FS: list/read/write", 1, text);
            font.drawText(preview_x + 8, sdk_y + 103, "Use Examples to load working .aeth starter apps", 1, muted);
            font.drawText(preview_x + 8, sdk_y + 119, "Build & Run opens the compiled app in its own window", 1, muted);
            if (aetherlang.status_len != 0) font.drawText(win.x + 14, win.y + win.h -| 19, aetherlang.status[0..aetherlang.status_len], 1, if (aetherlang.compile_diagnostic_active) canvas.color(220, 65, 65) else muted);
            const suggestions = studioCompletions();
            if (s.active_window == @as(i8, @intCast(index)) and suggestions.count != 0) {
                studio_completion_selected = @min(studio_completion_selected, suggestions.count - 1);
                const popup = studioCompletionPlacement(win, suggestions);
                canvas.fillRoundedRect(popup.x, popup.y, popup.width, popup.height, 5, if (s.dark_theme) canvas.color(35, 35, 38) else canvas.color(255, 255, 255));
                for (suggestions.items[0..suggestions.count], 0..) |item, item_index| {
                    const row_y = popup.y + 2 + @as(u64, @intCast(item_index)) * popup.row_height;
                    if (item_index == studio_completion_selected)
                        canvas.fillRoundedRect(popup.x + 2, row_y, popup.width -| 4, popup.row_height, 3, if (s.dark_theme) canvas.color(63, 63, 68) else canvas.color(226, 235, 250));
                    const max_chars: usize = @intCast((popup.width -| 16) / 6);
                    font.drawText(popup.x + 8, row_y + 2, item.label[0..@min(item.label.len, max_chars)], 1, accent);
                    font.drawText(popup.x + 8, row_y + 12, item.detail[0..@min(item.detail.len, max_chars)], 1, muted);
                }
            }
            if (studio_examples_open) {
                const examples_menu_x = win.x + 454;
                const examples_menu_y = win.y + 62;
                canvas.fillRoundedRect(examples_menu_x, examples_menu_y, 180, 60, 5, if (s.dark_theme) canvas.color(38, 38, 40) else canvas.color(255, 255, 255));
                const examples = [_][]const u8{ "Hello AetherOS", "File Workspace", "State and Events" };
                for (examples, 0..) |label, i| font.drawText(examples_menu_x + 10, examples_menu_y + 7 + @as(u64, @intCast(i)) * 20, label, 1, text);
            }
        },
        .aether_runtime => {
            canvas.fillRect(win.x + 8, win.y + 34, win.w -| 16, win.h -| 42, if (s.dark_theme) canvas.color(15, 15, 15) else canvas.color(236, 236, 236));
            const rendered = if (win.task_id != 0)
                aetherlang.drawTask(win.task_id, win.x + 12, win.y + 38, win.w -| 24, win.h -| 50)
            else blk: {
                aetherlang.drawPreview(win.x + 12, win.y + 38, win.w -| 24, win.h -| 50);
                break :blk aetherlang.preview_enabled;
            };
            if (!rendered) font.drawText(cx, cy, "This .ath task has ended", 1, canvas.color(220, 70, 70));
        },
        .calculator => calculator.draw(win),
        .package_manager => package_ui.draw(win),
        .clipboard_history => {},
        .disk_manager => disk_manager.draw(win),
        .task_manager => drawTaskManager(index, win, cx, cy, text, muted, accent),
        .none => {},
    }
    if (!win.maximized and s.active_window == @as(i8, @intCast(index))) {
        const grip = if (s.dark_theme) canvas.color(130, 130, 130) else canvas.color(150, 150, 150);
        for (0..4) |diagonal| {
            for (0..diagonal + 1) |step| {
                const d: u64 = @intCast(diagonal);
                const st: u64 = @intCast(step);
                canvas.putPixel(win.x + win.w -| 3 -| d + st, win.y + win.h -| 2 -| st, grip);
            }
        }
    }
}

fn drawTaskManager(manager_index: usize, win: s.Window, cx: u64, cy: u64, text: u32, muted: u32, accent: u32) void {
    const button_y = win.y + 40;
    canvas.fillRoundedRect(win.x + 18, button_y, 100, 26, 5, if (s.dark_theme) canvas.color(54, 54, 56) else canvas.color(228, 228, 228));
    font.drawTextCentered(win.x + 18, button_y, 100, 26, "Switch To", 1, text);
    const selected_pid: u32 = if (task_manager_selection) |selected| if (selected < s.windows.len) s.windows[selected].task_id else 0 else 0;
    const selected_info = if (selected_pid != 0) aetherlang.taskInfoByPid(selected_pid) else null;
    const pause_label = if (selected_info) |info| if (info.paused) "Resume" else "Pause" else "Pause";
    canvas.fillRoundedRect(win.x + 126, button_y, 100, 26, 5, if (s.dark_theme) canvas.color(54, 54, 56) else canvas.color(228, 228, 228));
    font.drawTextCentered(win.x + 126, button_y, 100, 26, pause_label, 1, text);
    canvas.fillRoundedRect(win.x + 234, button_y, 100, 26, 5, if (s.dark_theme) canvas.color(74, 42, 44) else canvas.color(250, 225, 225));
    font.drawTextCentered(win.x + 234, button_y, 100, 26, "End Task", 1, if (s.dark_theme) canvas.color(255, 150, 150) else canvas.color(160, 40, 40));
    font.drawText(cx, cy + 14, "Application", 1, muted);
    font.drawText(cx + 278, cy + 14, "PID", 1, muted);
    font.drawText(cx + 350, cy + 14, "State", 1, muted);
    font.drawText(cx + 430, cy + 14, "Version", 1, muted);
    var row: usize = 0;
    for (s.windows, 0..) |candidate, candidate_index| {
        if (!candidate.open or candidate_index == manager_index) continue;
        const row_y = win.y + 88 + @as(u64, @intCast(row)) * 22;
        if (row_y + 18 > win.y + win.h -| 14) break;
        const selected = task_manager_selection != null and task_manager_selection.? == candidate_index;
        if (selected) canvas.fillRoundedRect(cx -| 5, row_y -| 3, win.w -| 36, 20, 3, if (s.dark_theme) canvas.color(58, 58, 60) else canvas.color(230, 230, 230));
        if (candidate.task_id != 0) {
            const info = aetherlang.taskInfoByPid(candidate.task_id);
            if (info) |task_info| {
                canvas.fillRoundedRect(cx -| 2, row_y + 1, 8, 8, 4, canvas.color(@truncate(task_info.package.icon_color >> 16), @truncate(task_info.package.icon_color >> 8), @truncate(task_info.package.icon_color)));
                font.drawText(cx + 12, row_y, task_info.package.name[0..task_info.package.name_len], 1, if (selected) accent else text);
                var version: [24]u8 = undefined;
                const version_text = std.fmt.bufPrint(&version, "{d}.{d}.{d}", .{ task_info.package.version[0], task_info.package.version[1], task_info.package.version[2] }) catch "?";
                font.drawText(cx + 430, row_y, version_text, 1, muted);
            } else font.drawText(cx, row_y, "Aether App", 1, text);
            font.drawTextNumber(cx + 278, row_y, candidate.task_id, "", 0, muted);
        } else {
            font.drawText(cx, row_y, appTitle(candidate.app), 1, if (selected) accent else text);
            font.drawText(cx + 278, row_y, "--", 1, muted);
        }
        const task_state: []const u8 = if (candidate.task_id != 0) blk: {
            const info = aetherlang.taskInfoByPid(candidate.task_id) orelse break :blk "Ended";
            break :blk if (info.paused) "Paused" else if (info.background) "Background" else if (candidate.minimized) "Minimized" else "Running";
        } else if (candidate.minimized) "Minimized" else "Running";
        font.drawText(cx + 350, row_y, task_state, 1, muted);
        row += 1;
    }
    if (row == 0) font.drawText(cx, cy + 42, "No other open apps", 1, muted);
    font.drawText(cx, win.y + win.h -| 22, "Background timers run while open; Pause stops them.", 1, muted);
}

fn taskName(pid: u32) ?[]const u8 {
    for (0..aetherlang.task_capacity) |task_index| {
        const info = aetherlang.taskInfo(task_index) orelse continue;
        if (info.pid == pid) return info.package.name[0..info.package.name_len];
    }
    return null;
}

pub fn drawActiveWindow() ?usize {
    if (s.active_window < 0) return null;
    const index: usize = @intCast(s.active_window);
    drawWindow(index);
    return index;
}

pub fn canDrawWindowRegion() bool {
    return !s.screen_locked and !clipboard_open and !s.start_menu_open and !s.task_switcher_open and !quick_settings_open and !notification_center_open and desktop_menu == .none and !s.dragging;
}

pub fn canDrawDragRegion() bool {
    return !s.screen_locked and !clipboard_open and !s.start_menu_open and !s.task_switcher_open and !quick_settings_open and !notification_center_open and desktop_menu == .none;
}

pub fn drawDesktopRegion(x: u64, y: u64, w: u64, h: u64) void {
    canvas.setClip(x, y, w, h);
    drawDesktop();
    canvas.clearClip();
}

pub fn drawWindowRegion(index: usize) void {
    if (index >= s.windows.len) return;
    const win = s.windows[index];
    if (!win.open or win.minimized) return;
    drawDesktopRegion(win.x, win.y, win.w, win.h);
}

pub fn drawDesktop() void {
    if (s.screen_locked) {
        drawLockScreen();
        return;
    }
    const bg = if (s.dark_theme) canvas.color(16, 16, 18) else canvas.color(250, 250, 250);
    canvas.fillRect(0, 0, s.fb.width, s.fb.height, bg);
    bmp.drawWallpaper();
    drawDesktopShortcuts();

    // Windows are painted behind the start menu and dock; active window last.
    var order: [s.windows.len]usize = undefined;
    for (0..order.len) |i| order[i] = i;
    if (s.active_window >= 0) {
        const a: usize = @intCast(s.active_window);
        for (0..s.windows.len) |offset| order[offset] = (a + 1 + offset) % s.windows.len;
    }
    for (order) |index| drawWindow(index);

    drawDesktopMenu();
    drawTaskSwitcher();

    if (explorer_dragged) if (explorer_drag_entry) |entry| {
        const label = entry.name[0..@min(entry.name_len, 40)];
        const ghost_x = @min(s.mouse_x +| 16, s.fb.width -| 252);
        const ghost_y = @min(s.mouse_y +| 12, s.fb.height -| 32);
        canvas.fillRoundedRect(ghost_x, ghost_y, 244, 24, 5, if (s.dark_theme) canvas.color(54, 58, 66) else canvas.color(226, 230, 236));
        font.drawText(ghost_x + 8, ghost_y + 8, label, 1, if (s.dark_theme) canvas.color(245, 245, 245) else canvas.color(32, 36, 44));
    };

    drawDock();
    notifications.draw();
}

fn drawLockScreen() void {
    const white = canvas.color(255, 255, 255);
    const shadow = canvas.color(38, 42, 54);
    bmp.drawBlurredWallpaper();
    var time_len: usize = 0;
    while (time_len < s.clock_time_len and s.clock_time[time_len] != ' ') : (time_len += 1) {}
    const clock = s.clock_time[0..time_len];
    const factor: u64 = if (s.fb.width >= 900) 3 else 2;
    const clock_width = font.largeTextWidth(clock, factor);
    const clock_x = (s.fb.width -| clock_width) / 2;
    const date_y = @max(@as(u64, 28), s.fb.height / 10);
    var date_buffer: [48]u8 = undefined;
    const date = lockDate(&date_buffer);
    font.drawTextCentered(1, date_y + 2, s.fb.width, 24, date, 2, shadow);
    font.drawTextCentered(0, date_y, s.fb.width, 24, date, 2, white);
    const clock_y = date_y + 35;
    font.drawTextLarge(clock_x + 2, clock_y + 3, clock, factor, shadow);
    font.drawTextLarge(clock_x -| 2, clock_y, clock, factor, white);
    font.drawTextLarge(clock_x -| 1, clock_y, clock, factor, white);
    font.drawTextLarge(clock_x, clock_y, clock, factor, white);
    font.drawTextLarge(clock_x + 1, clock_y, clock, factor, white);
    font.drawTextLarge(clock_x + 2, clock_y, clock, factor, white);

    const avatar_y = lockAvatarY();
    const avatar_x = s.fb.width / 2 -| 25;
    canvas.fillRoundedRect(avatar_x, avatar_y, 50, 50, 25, canvas.color(226, 232, 240));
    font.drawTextCentered(avatar_x, avatar_y + 4, 50, 42, "A", 2, canvas.color(59, 70, 91));
    font.drawTextCentered(1, avatar_y + 59, s.fb.width, 18, s.account_name[0..nameLen(&s.account_name)], 1, shadow);
    font.drawTextCentered(0, avatar_y + 57, s.fb.width, 18, s.account_name[0..nameLen(&s.account_name)], 1, white);
    font.drawTextCentered(0, avatar_y + 85, s.fb.width, 16, "Press Enter or click to unlock", 1, white);
}

fn lockAvatarY() u64 {
    return s.fb.height * 76 / 100;
}

fn lockDate(buffer: *[48]u8) []const u8 {
    const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const offsets = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const month = s.clock_month;
    if (month < 1 or month > 12 or s.clock_day < 1) return &s.clock_date;
    var year: i32 = s.clock_year;
    if (month < 3) year -= 1;
    const weekday: usize = @intCast(@mod(year + @divTrunc(year, 4) - @divTrunc(year, 100) + @divTrunc(year, 400) + offsets[month - 1] + s.clock_day, 7));
    return std.fmt.bufPrint(buffer, "{s}, {s} {d}", .{ weekdays[weekday], months[month - 1], s.clock_day }) catch &s.clock_date;
}

pub fn unlockScreen() void {
    s.screen_locked = false;
}

fn drawDesktopShortcuts() void {
    const ink = if (s.dark_theme) canvas.color(242, 242, 242) else canvas.color(34, 34, 34);
    const icon_bg = if (s.dark_theme) canvas.color(54, 54, 56) else canvas.color(224, 224, 224);
    const accent = if (s.dark_theme) canvas.color(220, 220, 220) else canvas.color(55, 55, 55);
    for (desktop_files[0..desktop_file_count], 0..) |entry, index| {
        const position = desktopFilePosition(index) orelse continue;
        const item_id = shortcut_capacity + index;
        const title = entry.name[0..entry.name_len];
        if (selected_shortcut != null and selected_shortcut.? == item_id) {
            canvas.fillRoundedRect(position.x -| 4, position.y -| 4, desktop_item_width + 8, 76, 7, if (s.dark_theme) canvas.color(46, 48, 52) else canvas.color(241, 242, 244));
        }
        const icon_x = position.x + (desktop_item_width - s.desktop_icon_size) / 2;
        canvas.fillRoundedRect(icon_x, position.y, s.desktop_icon_size, s.desktop_icon_size, @min(@as(u64, 10), s.desktop_icon_size / 4), icon_bg);
        if ((entry.attributes & 0x10) != 0) {
            font.drawTextCentered(icon_x, position.y, s.desktop_icon_size, s.desktop_icon_size, "DIR", 1, accent);
        } else {
            var extension_start: usize = 0;
            for (title, 0..) |ch, i| if (ch == '.') {
                extension_start = i + 1;
            };
            const extension = if (extension_start < title.len) title[extension_start..@min(title.len, extension_start + 3)] else title[0..@min(title.len, 3)];
            font.drawTextCentered(icon_x, position.y, s.desktop_icon_size, s.desktop_icon_size, extension, 1, accent);
        }
        if (isRenamingEntry(entry, s.desktop_directory_cluster)) {
            drawInlineRename(position.x -| 4, position.y + s.desktop_icon_size + 6, desktop_item_width + 8, 18, ink);
        } else {
            font.drawTextCentered(position.x, position.y + s.desktop_icon_size + 6, desktop_item_width, 14, title[0..@min(title.len, 16)], 1, ink);
        }
    }
    for (shortcuts[0..shortcut_count], 0..) |item, index| {
        const title = if (item.name_len != 0) item.name[0..item.name_len] else appTitle(item.app);
        if (selected_shortcut != null and selected_shortcut.? == index) {
            canvas.fillRoundedRect(item.x -| 4, item.y -| 4, desktop_item_width + 8, 76, 7, if (s.dark_theme) canvas.color(46, 48, 52) else canvas.color(241, 242, 244));
        }
        drawAppIcon(item.x + (desktop_item_width - s.desktop_icon_size) / 2, item.y, s.desktop_icon_size, item.app, accent);
        font.drawTextCentered(item.x, item.y + s.desktop_icon_size + 6, desktop_item_width, 14, title[0..@min(title.len, 16)], 1, ink);
    }
}

fn drawDesktopMenu() void {
    if (desktop_menu == .none) {
        drawRenameDialog();
        drawPropertiesDialog();
        return;
    }
    const panel = if (s.dark_theme) canvas.color(28, 28, 30) else canvas.color(252, 252, 252);
    const edge = if (s.dark_theme) canvas.color(77, 77, 79) else canvas.color(202, 202, 202);
    const ink = if (s.dark_theme) canvas.color(231, 231, 231) else canvas.color(36, 36, 36);
    const row_h: u64 = if (desktop_menu == .app_picker) 24 else 30;
    const rows: usize = switch (desktop_menu) {
        .background => 4,
        .shortcut => 3,
        .explorer_entry => explorerEntryMenuRows(),
        .explorer_background => if (file_clipboard != null) 1 else 0,
        .desktop_file => 6,
        .app_picker => menu_apps.len,
        .none => 0,
    };
    const height = @as(u64, @intCast(rows)) * row_h;
    canvas.fillRoundedRect(menu_x, desktop_menu_y, 164, height, 8, edge);
    canvas.fillRoundedRect(menu_x + 1, desktop_menu_y + 1, 162, height -| 2, 7, panel);
    switch (desktop_menu) {
        .explorer_entry => {
            const wallpaper = isWallpaperFile(explorer_target);
            const is_app = isAthFile(explorer_target);
            const base_labels = [_][]const u8{ "Open", "Rename", "Cut", "Copy", "Delete", "Properties" };
            var index: usize = 0;
            for (base_labels) |label| {
                font.drawText(menu_x + 10, desktop_menu_y + @as(u64, @intCast(index)) * row_h + 9, label, 1, ink);
                index += 1;
            }
            if (wallpaper) {
                font.drawText(menu_x + 10, desktop_menu_y + @as(u64, @intCast(index)) * row_h + 9, "Set as wallpaper", 1, ink);
                index += 1;
            }
            if (is_app) font.drawText(menu_x + 10, desktop_menu_y + @as(u64, @intCast(index)) * row_h + 9, "Install App", 1, ink);
        },
        .background => {
            font.drawText(menu_x + 10, desktop_menu_y + 9, "New shortcut", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 39, "New folder", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 69, "New file", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 99, "Paste", 1, if (file_clipboard != null) ink else canvas.color(128, 128, 128));
        },
        .explorer_background => font.drawText(menu_x + 10, desktop_menu_y + 9, "Paste", 1, ink),
        .shortcut => {
            font.drawText(menu_x + 10, desktop_menu_y + 9, "Open", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 39, "Rename", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 69, "Remove", 1, ink);
        },
        .desktop_file => {
            font.drawText(menu_x + 10, desktop_menu_y + 9, "Open", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 39, "Rename", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 69, "Cut", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 99, "Copy", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 129, "Delete", 1, ink);
            font.drawText(menu_x + 10, desktop_menu_y + 159, "Properties", 1, ink);
        },
        .app_picker => for (menu_apps, 0..) |app, i| {
            const item_y = desktop_menu_y + @as(u64, @intCast(i)) * row_h;
            drawAppIcon(menu_x + 8, item_y + 2, 20, app, ink);
            font.drawText(menu_x + 36, item_y + 8, appTitle(app), 1, ink);
        },
        .none => {},
    }
    drawRenameDialog();
    drawPropertiesDialog();
    drawZipPasswordDialog();
}

fn drawPropertiesDialog() void {
    if (!properties_open or properties_entry == null) return;
    const entry = properties_entry.?;
    const panel = if (s.dark_theme) canvas.color(28, 28, 30) else canvas.color(252, 252, 252);
    const edge = if (s.dark_theme) canvas.color(77, 77, 79) else canvas.color(202, 202, 202);
    const ink = if (s.dark_theme) canvas.color(231, 231, 231) else canvas.color(36, 36, 36);
    const x = s.fb.width / 2 -| 150;
    const y: u64 = 90;
    canvas.fillRoundedRect(x, y, 300, 140, 9, edge);
    canvas.fillRoundedRect(x + 1, y + 1, 298, 138, 8, panel);
    font.drawText(x + 14, y + 12, "Properties", 1, ink);
    font.drawText(x + 14, y + 38, entry.name[0..entry.name_len], 1, ink);
    font.drawText(x + 14, y + 62, if ((entry.attributes & 0x10) != 0) "Type: Folder" else "Type: File", 1, ink);
    if ((entry.attributes & 0x10) == 0) font.drawTextNumber(x + 14, y + 84, entry.size, " bytes", 0, ink);
    font.drawText(x + 14, y + 116, "Click to close", 1, canvas.color(128, 128, 128));
}

fn drawZipPasswordDialog() void {
    if (!zip_tool.passwordPromptActive()) return;
    const x = s.fb.width / 2 -| 160;
    const y: u64 = 72;
    const panel = if (s.dark_theme) canvas.color(28, 28, 30) else canvas.color(252, 252, 252);
    const edge = if (s.dark_theme) canvas.color(100, 100, 102) else canvas.color(190, 190, 190);
    const ink = if (s.dark_theme) canvas.color(231, 231, 231) else canvas.color(36, 36, 36);
    const muted = if (s.dark_theme) canvas.color(155, 155, 158) else canvas.color(100, 100, 100);
    canvas.fillRoundedRect(x, y, 320, 108, 9, edge);
    canvas.fillRoundedRect(x + 1, y + 1, 318, 106, 8, panel);
    font.drawText(x + 12, y + 12, zip_tool.passwordPromptTitle(), 1, ink);
    canvas.fillRoundedRect(x + 10, y + 36, 300, 28, 5, if (s.dark_theme) canvas.color(16, 16, 16) else canvas.color(255, 255, 255));
    const star_count = @min(zip_tool.passwordPromptLength(), 40);
    for (0..star_count) |i| font.drawText(x + 18 + @as(u64, @intCast(i)) * 6, y + 46, "*", 1, ink);
    canvas.fillRect(x + 12, y + 76, 142, 22, if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(232, 232, 232));
    font.drawTextCentered(x + 12, y + 76, 142, 22, "Cancel (Esc)", 1, muted);
    canvas.fillRect(x + 170, y + 76, 138, 22, canvas.color(53, 112, 230));
    font.drawTextCentered(x + 170, y + 76, 138, 22, "Continue (Enter)", 1, canvas.color(255, 255, 255));
}

fn drawRenameDialog() void {
    if (renaming_file) return;
    const panel = if (s.dark_theme) canvas.color(28, 28, 30) else canvas.color(252, 252, 252);
    const ink = if (s.dark_theme) canvas.color(231, 231, 231) else canvas.color(36, 36, 36);
    if (shortcutRenameActive()) {
        const dialog_x = s.fb.width / 2 -| 160;
        const dialog_y: u64 = 72;
        const dialog_edge = if (s.dark_theme) canvas.color(100, 100, 102) else canvas.color(190, 190, 190);
        canvas.fillRoundedRect(dialog_x, dialog_y, 320, 72, 9, dialog_edge);
        canvas.fillRoundedRect(dialog_x + 1, dialog_y + 1, 318, 70, 8, panel);
        font.drawText(dialog_x + 12, dialog_y + 10, if (renaming_file) "Rename  (Enter saves, Esc cancels)" else "Rename shortcut  (Enter saves, Esc cancels)", 1, ink);
        canvas.fillRoundedRect(dialog_x + 10, dialog_y + 34, 300, 26, 5, if (s.dark_theme) canvas.color(16, 16, 16) else canvas.color(255, 255, 255));
        const visible_start = rename_len -| 44;
        font.drawText(dialog_x + 18, dialog_y + 43, rename_buffer[visible_start..rename_len], 1, ink);
    }
}

fn drawInlineRename(x: u64, y: u64, width: u64, height: u64, ink: u32) void {
    const field = if (s.dark_theme) canvas.color(20, 20, 22) else canvas.color(255, 255, 255);
    const border = if (s.dark_theme) canvas.color(150, 150, 152) else canvas.color(130, 130, 130);
    canvas.fillRoundedRect(x, y, width, height, 3, border);
    canvas.fillRoundedRect(x + 1, y + 1, width -| 2, height -| 2, 2, field);
    const capacity: usize = @intCast((width -| 12) / 6);
    const start = rename_len -| capacity;
    const visible = rename_buffer[start..rename_len];
    font.drawText(x + 5, y + (height -| 8) / 2, visible, 1, ink);
    canvas.fillRect(x + 5 + @as(u64, @intCast(visible.len)) * 6, y + 4, 1, height -| 8, ink);
}

fn nameLen(value: []const u8) usize {
    for (value, 0..) |byte, index| if (byte == 0) return index;
    return value.len;
}

fn drawHex16(x: u64, y: u64, value: u16, ink: u32) void {
    const digits = "0123456789abcdef";
    var i: u4 = 0;
    while (i < 4) : (i += 1) {
        const shift: u4 = @intCast((3 - i) * 4);
        const digit = digits[@intCast((value >> shift) & 0xf)];
        font.drawText(x + @as(u64, i) * 6, y, &.{digit}, 1, ink);
    }
}

fn drawAppIcon(origin_x: u64, origin_y: u64, size: u64, app: s.App, foreground: u32) void {
    const unit = @max(@as(u64, 1), size / 26);
    const x = origin_x + (size -| 26 * unit) / 2;
    const y = origin_y + (size -| 26 * unit) / 2;
    const base = switch (app) {
        .files => canvas.color(48, 132, 224),
        .settings => canvas.color(105, 112, 124),
        .terminal => canvas.color(34, 43, 56),
        .editor => canvas.color(65, 132, 188),
        .system => canvas.color(50, 145, 158),
        .browser => canvas.color(51, 123, 214),
        .image_viewer => canvas.color(130, 93, 191),
        .game => canvas.color(220, 98, 75),
        .accounts => canvas.color(65, 157, 123),
        .aether_studio => canvas.color(135, 89, 191),
        .aether_runtime => canvas.color(224, 149, 54),
        .media_player => canvas.color(205, 77, 119),
        .zip_tool => canvas.color(182, 137, 57),
        .task_manager => canvas.color(73, 116, 156),
        .network_status => canvas.color(53, 143, 158),
        .about => canvas.color(92, 107, 176),
        .calculator, .clipboard_history => canvas.color(75, 133, 130),
        .package_manager => canvas.color(169, 105, 48),
        .disk_manager => canvas.color(69, 103, 148),
        .none => canvas.color(90, 100, 112),
    };
    const light = canvas.color(248, 250, 255);
    const dark = canvas.color(30, 42, 54);
    canvas.fillRoundedRect(origin_x, origin_y, size, size, size / 4, base);
    switch (app) {
        .files => {
            canvas.fillRoundedRect(x + 4 * unit, y + 8 * unit, 18 * unit, 13 * unit, 3 * unit, light);
            canvas.fillRoundedRect(x + 5 * unit, y + 6 * unit, 8 * unit, 5 * unit, 2 * unit, light);
            canvas.fillRoundedRect(x + 4 * unit, y + 11 * unit, 18 * unit, 10 * unit, 2 * unit, canvas.color(255, 218, 100));
        },
        .settings => {
            const mid = x + 13 * unit;
            const mid_y = y + 13 * unit;
            canvas.fillRoundedRect(mid -| 3 * unit, mid_y -| 3 * unit, 6 * unit, 6 * unit, 3 * unit, light);
            canvas.fillRoundedRect(mid -| unit, mid_y -| unit, 2 * unit, 2 * unit, unit, base);
            canvas.fillRect(mid -| unit, y + 3 * unit, 2 * unit, 5 * unit, light);
            canvas.fillRect(mid -| unit, y + 18 * unit, 2 * unit, 5 * unit, light);
            canvas.fillRect(x + 3 * unit, mid_y -| unit, 5 * unit, 2 * unit, light);
            canvas.fillRect(x + 18 * unit, mid_y -| unit, 5 * unit, 2 * unit, light);
            canvas.fillRect(x + 5 * unit, y + 5 * unit, 4 * unit, 2 * unit, light);
            canvas.fillRect(x + 17 * unit, y + 19 * unit, 4 * unit, 2 * unit, light);
        },
        .terminal => {
            canvas.fillRoundedRect(x + 4 * unit, y + 5 * unit, 18 * unit, 16 * unit, 3 * unit, light);
            canvas.fillRoundedRect(x + 6 * unit, y + 7 * unit, 14 * unit, 12 * unit, 2 * unit, dark);
            canvas.fillRect(x + 8 * unit, y + 10 * unit, 2 * unit, unit, light);
            canvas.fillRect(x + 10 * unit, y + 11 * unit, 2 * unit, unit, light);
            canvas.fillRect(x + 8 * unit, y + 12 * unit, 2 * unit, unit, light);
            canvas.fillRect(x + 13 * unit, y + 14 * unit, 4 * unit, unit, canvas.color(105, 220, 150));
        },
        .editor => {
            canvas.fillRoundedRect(x + 6 * unit, y + 3 * unit, 14 * unit, 20 * unit, 2 * unit, light);
            canvas.fillRect(x + 9 * unit, y + 8 * unit, 8 * unit, unit, base);
            canvas.fillRect(x + 9 * unit, y + 12 * unit, 8 * unit, unit, base);
            canvas.fillRect(x + 9 * unit, y + 16 * unit, 6 * unit, unit, base);
            canvas.fillRect(x + 17 * unit, y + 16 * unit, 5 * unit, 2 * unit, canvas.color(255, 210, 90));
        },
        .system => {
            canvas.fillRoundedRect(x + 3 * unit, y + 5 * unit, 20 * unit, 13 * unit, 2 * unit, light);
            canvas.fillRoundedRect(x + 5 * unit, y + 7 * unit, 16 * unit, 9 * unit, 1 * unit, dark);
            canvas.fillRect(x + 12 * unit, y + 18 * unit, 3 * unit, 3 * unit, light);
            canvas.fillRect(x + 8 * unit, y + 21 * unit, 11 * unit, 2 * unit, light);
            canvas.fillRect(x + 7 * unit, y + 12 * unit, 3 * unit, unit, canvas.color(83, 220, 170));
            canvas.fillRect(x + 10 * unit, y + 10 * unit, 3 * unit, unit, canvas.color(83, 220, 170));
            canvas.fillRect(x + 13 * unit, y + 12 * unit, 3 * unit, unit, canvas.color(83, 220, 170));
        },
        .browser => {
            canvas.fillRoundedRect(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, 9 * unit, light);
            canvas.fillRoundedRect(x + 8 * unit, y + 4 * unit, 10 * unit, 18 * unit, 5 * unit, base);
            canvas.fillRect(x + 5 * unit, y + 12 * unit, 16 * unit, unit, light);
            canvas.fillRect(x + 12 * unit, y + 5 * unit, unit, 16 * unit, light);
        },
        .image_viewer => {
            canvas.fillRoundedRect(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, 3 * unit, light);
            canvas.fillRoundedRect(x + 16 * unit, y + 7 * unit, 3 * unit, 3 * unit, 2 * unit, canvas.color(255, 197, 76));
            canvas.fillRect(x + 6 * unit, y + 16 * unit, 4 * unit, 4 * unit, canvas.color(70, 177, 145));
            canvas.fillRect(x + 10 * unit, y + 12 * unit, 4 * unit, 8 * unit, canvas.color(70, 177, 145));
            canvas.fillRect(x + 14 * unit, y + 15 * unit, 6 * unit, 5 * unit, canvas.color(70, 177, 145));
        },
        .game => {
            canvas.fillRoundedRect(x + 4 * unit, y + 9 * unit, 18 * unit, 11 * unit, 5 * unit, light);
            canvas.fillRect(x + 8 * unit, y + 11 * unit, 2 * unit, 7 * unit, base);
            canvas.fillRect(x + 6 * unit, y + 13 * unit, 6 * unit, 2 * unit, base);
            canvas.fillRoundedRect(x + 15 * unit, y + 12 * unit, 2 * unit, 2 * unit, unit, canvas.color(232, 82, 80));
            canvas.fillRoundedRect(x + 18 * unit, y + 15 * unit, 2 * unit, 2 * unit, unit, canvas.color(80, 149, 240));
        },
        .accounts => {
            canvas.fillRoundedRect(x + 10 * unit, y + 4 * unit, 7 * unit, 7 * unit, 4 * unit, light);
            canvas.fillRoundedRect(x + 5 * unit, y + 13 * unit, 17 * unit, 9 * unit, 6 * unit, light);
        },
        .aether_studio => {
            canvas.fillRect(x + 6 * unit, y + 7 * unit, 3 * unit, 2 * unit, light);
            canvas.fillRect(x + 4 * unit, y + 9 * unit, 2 * unit, 8 * unit, light);
            canvas.fillRect(x + 6 * unit, y + 17 * unit, 3 * unit, 2 * unit, light);
            canvas.fillRect(x + 17 * unit, y + 7 * unit, 3 * unit, 2 * unit, light);
            canvas.fillRect(x + 20 * unit, y + 9 * unit, 2 * unit, 8 * unit, light);
            canvas.fillRect(x + 17 * unit, y + 17 * unit, 3 * unit, 2 * unit, light);
            canvas.fillRect(x + 12 * unit, y + 7 * unit, 2 * unit, 12 * unit, canvas.color(255, 220, 110));
        },
        .aether_runtime => {
            canvas.fillRoundedRect(x + 5 * unit, y + 5 * unit, 16 * unit, 16 * unit, 8 * unit, light);
            canvas.fillRect(x + 11 * unit, y + 9 * unit, 2 * unit, 8 * unit, base);
            canvas.fillRect(x + 13 * unit, y + 10 * unit, 2 * unit, 6 * unit, base);
            canvas.fillRect(x + 15 * unit, y + 11 * unit, 2 * unit, 4 * unit, base);
        },
        .media_player => {
            canvas.fillRoundedRect(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, 9 * unit, light);
            canvas.fillRect(x + 11 * unit, y + 8 * unit, 2 * unit, 10 * unit, base);
            canvas.fillRect(x + 13 * unit, y + 10 * unit, 2 * unit, 6 * unit, base);
            canvas.fillRect(x + 15 * unit, y + 12 * unit, 2 * unit, 2 * unit, base);
        },
        .zip_tool => {
            canvas.fillRoundedRect(x + 5 * unit, y + 4 * unit, 16 * unit, 19 * unit, 3 * unit, light);
            canvas.fillRect(x + 12 * unit, y + 5 * unit, 3 * unit, 3 * unit, base);
            canvas.fillRect(x + 12 * unit, y + 9 * unit, 3 * unit, 3 * unit, base);
            canvas.fillRect(x + 12 * unit, y + 13 * unit, 3 * unit, 3 * unit, base);
            canvas.fillRect(x + 10 * unit, y + 18 * unit, 7 * unit, 2 * unit, canvas.color(255, 205, 85));
        },
        .task_manager => {
            canvas.fillRoundedRect(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, 3 * unit, light);
            canvas.fillRect(x + 7 * unit, y + 8 * unit, 12 * unit, 2 * unit, base);
            canvas.fillRect(x + 7 * unit, y + 12 * unit, 8 * unit, 2 * unit, base);
            canvas.fillRect(x + 7 * unit, y + 16 * unit, 10 * unit, 2 * unit, base);
        },
        .network_status => {
            canvas.fillRoundedRect(x + 4 * unit, y + 5 * unit, 18 * unit, 14 * unit, 3 * unit, light);
            canvas.fillRoundedRect(x + 7 * unit, y + 9 * unit, 3 * unit, 3 * unit, unit, base);
            canvas.fillRect(x + 12 * unit, y + 9 * unit, 7 * unit, 2 * unit, base);
            canvas.fillRoundedRect(x + 7 * unit, y + 14 * unit, 3 * unit, 3 * unit, unit, base);
            canvas.fillRect(x + 12 * unit, y + 14 * unit, 7 * unit, 2 * unit, base);
        },
        .about => {
            canvas.fillRoundedRect(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, 9 * unit, light);
            font.drawTextCentered(x + 4 * unit, y + 4 * unit, 18 * unit, 18 * unit, "i", @intCast(unit), base);
        },
        .package_manager => {
            // A cardboard parcel with a folded lid and sealing tape.
            const gold = canvas.color(245, 185, 101);
            const side = canvas.color(205, 139, 67);
            const tape = canvas.color(255, 224, 164);
            canvas.fillRoundedRect(x + 5 * unit, y + 10 * unit, 16 * unit, 12 * unit, 2 * unit, side);
            canvas.fillRect(x + 5 * unit, y + 10 * unit, 10 * unit, 10 * unit, gold);
            for (0..5) |row| {
                const r: u64 = @intCast(row);
                canvas.fillRect(x + (9 - r) * unit, y + (5 + r) * unit, (9 + 2 * r) * unit, unit, gold);
            }
            canvas.fillRect(x + 11 * unit, y + 6 * unit, 3 * unit, 5 * unit, tape);
            canvas.fillRect(x + 11 * unit, y + 11 * unit, 3 * unit, 5 * unit, tape);
            canvas.fillRect(x + 7 * unit, y + 18 * unit, 4 * unit, unit, side);
        },
        .disk_manager => {
            const metal = canvas.color(208, 222, 237);
            const steel = canvas.color(112, 140, 172);
            canvas.fillRoundedRect(x + 5 * unit, y + 4 * unit, 16 * unit, 19 * unit, 3 * unit, metal);
            canvas.fillRoundedRect(x + 8 * unit, y + 6 * unit, 10 * unit, 10 * unit, 5 * unit, steel);
            canvas.fillRoundedRect(x + 11 * unit, y + 9 * unit, 4 * unit, 4 * unit, 2 * unit, light);
            canvas.fillRect(x + 8 * unit, y + 18 * unit, 10 * unit, 2 * unit, dark);
            canvas.fillRoundedRect(x + 16 * unit, y + 18 * unit, 2 * unit, 2 * unit, unit, canvas.color(70, 210, 145));
        },
        .clipboard_history => {
            font.drawTextCentered(x, y, size, size, "C", @intCast(unit), light);
        },
        .calculator => {
            canvas.fillRoundedRect(x + 5 * unit, y + 3 * unit, 16 * unit, 20 * unit, 3 * unit, light);
            canvas.fillRect(x + 8 * unit, y + 6 * unit, 10 * unit, 5 * unit, base);
            for (0..3) |row| for (0..3) |col| {
                canvas.fillRoundedRect(x + 8 * unit + @as(u64, @intCast(col)) * 4 * unit, y + 13 * unit + @as(u64, @intCast(row)) * 3 * unit, 2 * unit, 2 * unit, unit, base);
            };
        },
        .none => font.drawTextCentered(x, y, size, size, "A", 1, foreground),
    }
}

const DockLayout = struct { x: u64, y: u64, w: u64 };
const taskbar_apps = [_]s.App{ .files, .browser, .terminal, .settings, .editor, .image_viewer };

fn dockMetric(value: u64) u64 {
    return (value * @as(u64, s.dock_scale_percent) + 50) / 100;
}

fn dockLayout() DockLayout {
    const height = dockMetric(58);
    return .{ .x = 0, .y = s.fb.height -| height, .w = s.fb.width };
}

fn taskbarCenterX() u64 {
    return dockMetric(18);
}

fn taskbarSearchX() u64 {
    return taskbarCenterX() + dockMetric(44);
}

fn taskbarViewX() u64 {
    return taskbarCenterX() + dockMetric(272);
}

fn taskbarAppsX() u64 {
    return s.fb.width / 2 -| (taskbarAppsWidth() / 2);
}

fn taskbarAppsWidth() u64 {
    return if (taskbar_apps.len == 0) 0 else @as(u64, taskbar_apps.len - 1) * dockMetric(44) + dockMetric(36) + dockMetric(20);
}

fn taskbarTrayX() u64 {
    return s.fb.width -| dockMetric(138);
}

pub fn dockHoverState(x: u64, y: u64) u8 {
    if (s.screen_locked) return 0;
    const dock = dockLayout();
    if (x >= dock.w or y < dock.y or y >= s.fb.height) return 0;
    if (x >= taskbarTrayX()) return 10;
    const center_x = taskbarCenterX();
    if (x >= center_x and x < center_x + dockMetric(36)) return 1;
    const app_start = taskbarAppsX();
    for (0..taskbar_apps.len) |i| {
        const app_x = app_start + @as(u64, @intCast(i)) * dockMetric(44);
        if (x >= app_x and x < app_x + dockMetric(36)) return @intCast(4 + i);
    }
    return 0;
}

pub fn drawDockRegion() void {
    const dock = dockLayout();
    const height = s.fb.height -| dock.y;
    drawDesktopRegion(0, dock.y, dock.w, height);
    canvas.presentRegion(0, dock.y, dock.w, height);
}

pub fn drawDock() void {
    const panel = if (s.dark_theme) canvas.color(25, 27, 31) else canvas.color(248, 248, 250);
    const panel_edge = if (s.dark_theme) canvas.color(104, 108, 114) else canvas.color(199, 200, 205);
    const accent = canvas.color(76, 164, 255);
    const white = if (s.dark_theme) canvas.color(245, 246, 248) else canvas.color(30, 32, 38);
    const muted = if (s.dark_theme) canvas.color(195, 198, 204) else canvas.color(95, 98, 105);
    const dock = dockLayout();
    const dock_y = dock.y;
    const bar_height = s.fb.height -| dock_y;
    // Three independent floating elements. The desktop remains visible between them.
    canvas.fillRoundedRect(dockMetric(6), dock_y + dockMetric(5), dockMetric(62), bar_height -| dockMetric(10), dockMetric(16), panel_edge);
    canvas.fillRoundedRect(dockMetric(7), dock_y + dockMetric(6), dockMetric(60), bar_height -| dockMetric(12), dockMetric(15), panel);

    const center_x = taskbarCenterX();
    const icon_y_center = dock_y + (bar_height -| dockMetric(36)) / 2;
    const start_hovered = s.mouse_x >= center_x and s.mouse_x < center_x + dockMetric(36) and s.mouse_y >= dock_y and s.mouse_y < s.fb.height;
    if (start_hovered or s.start_menu_open) canvas.fillRoundedRect(center_x, icon_y_center, dockMetric(36), dockMetric(36), dockMetric(7), if (s.dark_theme) canvas.color(68, 73, 82) else canvas.color(222, 224, 230));
    brand.drawLogo(center_x + dockMetric(6), icon_y_center + dockMetric(6), dockMetric(24));

    const app_start = taskbarAppsX();
    canvas.fillRoundedRect(app_start -| dockMetric(10), dock_y + dockMetric(4), taskbarAppsWidth(), bar_height -| dockMetric(8), dockMetric(20), panel_edge);
    canvas.fillRoundedRect(app_start -| dockMetric(9), dock_y + dockMetric(5), taskbarAppsWidth() -| dockMetric(2), bar_height -| dockMetric(10), dockMetric(19), panel);
    for (taskbar_apps, 0..) |app, i| {
        const x = app_start + @as(u64, @intCast(i)) * dockMetric(44);
        const slot = appSlot(app);
        const running = s.windows[slot].open and !s.windows[slot].minimized;
        const active = s.active_window == @as(i8, @intCast(slot));
        const hovered = s.mouse_x >= x and s.mouse_x < x + dockMetric(36) and s.mouse_y >= dock_y and s.mouse_y < s.fb.height;
        if (hovered or active) canvas.fillRoundedRect(x, icon_y_center, dockMetric(36), dockMetric(36), dockMetric(7), if (s.dark_theme) canvas.color(68, 73, 82) else canvas.color(222, 224, 230));
        drawAppIcon(x + dockMetric(4), icon_y_center + dockMetric(4), dockMetric(28), app, white);
        if (running) {
            const indicator_w: u64 = if (active) dockMetric(14) else dockMetric(5);
            canvas.fillRoundedRect(x + (dockMetric(36) -| indicator_w) / 2, dock_y + bar_height -| dockMetric(7), indicator_w, dockMetric(2), dockMetric(1), if (active) accent else muted);
        }
        if (hovered) {
            const label = appTitle(app);
            const tip_w = @as(u64, @intCast(label.len)) * 6 + 18;
            const tip_x = @max(@as(u64, 4), @min(x + dockMetric(18) -| tip_w / 2, s.fb.width -| tip_w -| 4));
            canvas.fillRoundedRect(tip_x, dock_y -| dockMetric(28), tip_w, dockMetric(22), dockMetric(6), panel_edge);
            canvas.fillRoundedRect(tip_x + 1, dock_y -| dockMetric(27), tip_w -| 2, dockMetric(20), dockMetric(5), panel);
            font.drawTextCentered(tip_x, dock_y -| dockMetric(23), tip_w, dockMetric(14), label, 1, white);
        }
    }

    const tray_x = taskbarTrayX();
    const tray_y = dock_y + (bar_height -| dockMetric(28)) / 2;
    canvas.fillRoundedRect(tray_x, dock_y + dockMetric(5), dockMetric(130), bar_height -| dockMetric(10), dockMetric(20), panel_edge);
    canvas.fillRoundedRect(tray_x + 1, dock_y + dockMetric(6), dockMetric(128), bar_height -| dockMetric(12), dockMetric(19), panel);
    // Wi-Fi signal, followed by the clock and date.
    const wifi_x = tray_x + dockMetric(12);
    canvas.fillRoundedRect(wifi_x, tray_y + dockMetric(6), dockMetric(18), dockMetric(3), dockMetric(1), white);
    canvas.fillRoundedRect(wifi_x + dockMetric(3), tray_y + dockMetric(11), dockMetric(12), dockMetric(3), dockMetric(1), white);
    canvas.fillRoundedRect(wifi_x + dockMetric(6), tray_y + dockMetric(16), dockMetric(6), dockMetric(3), dockMetric(1), white);
    const clock_x = tray_x + dockMetric(38);
    const clock_w = dockMetric(84);
    const time = s.clock_time[0..@min(s.clock_time_len, s.clock_time.len)];
    font.drawTextCentered(clock_x, tray_y + dockMetric(3), clock_w, dockMetric(10), time, 1, white);
    font.drawTextCentered(clock_x, tray_y + dockMetric(15), clock_w, dockMetric(10), s.clock_date[0..], 1, white);

    if (notifications.unreadCount() != 0) {
        canvas.fillRoundedRect(clock_x + clock_w -| dockMetric(2), dock_y + dockMetric(7), dockMetric(6), dockMetric(6), dockMetric(3), accent);
    }
    if (quick_settings_open) drawQuickSettings();
    if (notification_center_open) drawNotificationCenter();
    if (clipboard_open) clipboard.draw(clipboardBounds());

    if (s.start_menu_open) {
        const bounds = startMenuBounds();
        const start_x = bounds.x;
        const menu_y = bounds.y;
        const menu_outline = if (s.dark_theme) canvas.color(88, 88, 90) else canvas.color(205, 205, 205);
        canvas.fillRoundedRect(start_x, menu_y, bounds.w, bounds.h, 14, menu_outline);
        canvas.fillRoundedRect(start_x + 1, menu_y + 1, bounds.w -| 2, bounds.h -| 2, 13, panel);
        font.drawText(start_x + 18, menu_y + 16, "AetherOS", 1, accent);
        canvas.fillRoundedRect(start_x + 118, menu_y + 10, bounds.w -| 130, 26, 6, if (s.dark_theme) canvas.color(15, 20, 29) else canvas.color(255, 255, 255));
        font.drawText(start_x + 128, menu_y + 19, if (start_search_len == 0) "Search apps" else start_search[0..start_search_len], 1, if (start_search_len == 0) muted else white);
        var filtered_index: usize = 0;
        for (menu_apps) |app| {
            if (!appMatches(app)) continue;
            const col = filtered_index % 4;
            const row = filtered_index / 4;
            const tile_x = start_x + 14 + @as(u64, @intCast(col)) * 174;
            const tile_y = menu_y + 76 + @as(u64, @intCast(row)) * 60;
            const label = appTitle(app);
            canvas.fillRoundedRect(tile_x, tile_y, 164, 52, 8, if (s.dark_theme) canvas.color(40, 45, 57) else canvas.color(237, 240, 246));
            drawAppIcon(tile_x + 10, tile_y + 13, 26, app, white);
            font.drawText(tile_x + 44, tile_y + 22, label, 1, white);
            filtered_index += 1;
        }
        if (filtered_index == 0) font.drawText(start_x + 18, menu_y + 92, "No matching apps", 1, muted);
        const action_y = menu_y + 386;
        const action_labels = [_][]const u8{ "Lock", "Sleep", "Shut down", "Restart" };
        for (action_labels, 0..) |label, i| {
            const action_x = start_x + 12 + @as(u64, @intCast(i)) * 180;
            const enabled = i != 1 or acpi.sleepSupported();
            canvas.fillRoundedRect(action_x, action_y, 168, 42, 8, if (s.dark_theme) canvas.color(40, 45, 57) else canvas.color(237, 240, 246));
            font.drawTextCentered(action_x, action_y + 14, 168, 16, label, 1, if (enabled) white else muted);
        }
    }
}

const NotificationBounds = struct { x: u64, y: u64, w: u64, h: u64 };

fn notificationCenterBounds() NotificationBounds {
    const w = @min(@as(u64, 380), s.fb.width -| 16);
    const dock = dockLayout();
    const h = @min(@as(u64, 398), dock.y -| 16);
    return .{ .x = s.fb.width -| w -| 8, .y = dock.y -| h -| 8, .w = w, .h = h };
}

fn drawNotificationCenter() void {
    const b = notificationCenterBounds();
    const panel = if (s.dark_theme) canvas.color(30, 31, 35) else canvas.color(250, 250, 252);
    const card = if (s.dark_theme) canvas.color(44, 46, 51) else canvas.color(237, 238, 242);
    const edge = if (s.dark_theme) canvas.color(75, 77, 84) else canvas.color(205, 207, 214);
    const ink = if (s.dark_theme) canvas.color(245, 245, 247) else canvas.color(30, 32, 38);
    const muted = if (s.dark_theme) canvas.color(175, 178, 186) else canvas.color(90, 94, 103);
    canvas.fillRoundedRect(b.x, b.y, b.w, b.h, 14, edge);
    canvas.fillRoundedRect(b.x + 1, b.y + 1, b.w -| 2, b.h -| 2, 13, panel);
    font.drawText(b.x + 14, b.y + 15, "Notifications", 1, ink);
    if (notifications.count() != 0) {
        canvas.fillRoundedRect(b.x + b.w -| 84, b.y + 8, 72, 28, 8, card);
        font.drawTextCentered(b.x + b.w -| 84, b.y + 8, 72, 28, "Clear all", 1, ink);
    } else {
        font.drawTextCentered(b.x, b.y + b.h / 2 -| 8, b.w, 16, "No notifications", 1, muted);
    }
    for (0..notification_page_size) |row| {
        const item = notifications.entry(notification_page * notification_page_size + row) orelse break;
        const y = b.y + 44 + @as(u64, @intCast(row)) * 68;
        if (y + 62 > b.y + b.h -| 78) break;
        canvas.fillRoundedRect(b.x + 10, y, b.w -| 20, 62, 9, card);
        font.drawText(b.x + 20, y + 8, "AetherOS", 1, muted);
        if (item.time_len != 0) font.drawText(b.x + 100, y + 8, item.time[0..item.time_len], 1, muted);
        font.drawText(b.x + b.w -| 28, y + 8, "X", 1, muted);
        const body = item.message[0..item.len];
        const chars: usize = @intCast(@max(@as(u64, 1), (b.w -| 40) / 6));
        const first = @min(body.len, chars);
        font.drawText(b.x + 20, y + 26, body[0..first], 1, ink);
        if (first < body.len) font.drawText(b.x + 20, y + 39, body[first..@min(body.len, first + chars)], 1, ink);
    }
    const quick_y = b.y + b.h -| 76;
    const half = (b.w -| 30) / 2;
    canvas.fillRoundedRect(b.x + 10, quick_y, half, 32, 8, card);
    canvas.fillRoundedRect(b.x + 20 + half, quick_y, half, 32, 8, card);
    font.drawTextCentered(b.x + 10, quick_y, half, 32, if (audio.volume() == 0) "Unmute" else "Mute", 1, ink);
    font.drawTextCentered(b.x + 20 + half, quick_y, half, 32, "Network settings", 1, ink);
    const footer = b.y + b.h -| 26;
    if (notification_page > 0) font.drawText(b.x + 16, footer, "Previous", 1, muted);
    if ((notification_page + 1) * notification_page_size < notifications.count()) font.drawText(b.x + b.w -| 46, footer, "Next", 1, muted);
}

const QuickSettingsBounds = struct { x: u64, y: u64, w: u64, h: u64 };

const StartMenuBounds = struct { x: u64, y: u64, w: u64, h: u64 };

fn startMenuBounds() StartMenuBounds {
    const dock = dockLayout();
    const w = @min(@as(u64, 760), s.fb.width -| 16);
    const h: u64 = 444;
    const x: u64 = 8;
    const y = dock.y -| h -| 8;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn quickSettingsBounds() QuickSettingsBounds {
    const w = @min(@as(u64, 680), s.fb.width -| 16);
    const h: u64 = 242 + wifiResultRows() * 18;
    const dock = dockLayout();
    return .{ .x = s.fb.width -| w -| 8, .y = dock.y -| h -| 8, .w = w, .h = h };
}

fn wifiResultRows() u64 {
    return @intCast(@min(wifi.accessPoints().len, 5));
}

fn setQuickVolume(mouse_x: u64) void {
    const bounds = quickSettingsBounds();
    const wifi_w = (bounds.w -| 38) * 3 / 5;
    const left = bounds.x + 14 + wifi_w + 30;
    const width = bounds.w -| 14 -| wifi_w -| 56;
    if (width == 0) return;
    const clamped_x = @max(left, @min(mouse_x, left + width));
    const percent: u8 = @intCast((clamped_x - left) * 100 / width);
    audio.setVolume(percent);
}

fn drawQuickSettings() void {
    const bounds = quickSettingsBounds();
    const panel = if (s.dark_theme) canvas.color(30, 30, 32) else canvas.color(250, 250, 250);
    const card = if (s.dark_theme) canvas.color(43, 43, 45) else canvas.color(237, 237, 237);
    const edge = if (s.dark_theme) canvas.color(82, 82, 84) else canvas.color(205, 205, 205);
    const text = if (s.dark_theme) canvas.color(242, 242, 242) else canvas.color(36, 36, 36);
    const muted = if (s.dark_theme) canvas.color(166, 166, 166) else canvas.color(98, 98, 98);
    const active = if (s.dark_theme) canvas.color(220, 220, 220) else canvas.color(55, 55, 55);
    canvas.fillRoundedRect(bounds.x, bounds.y, bounds.w, bounds.h, 12, edge);
    canvas.fillRoundedRect(bounds.x + 1, bounds.y + 1, bounds.w -| 2, bounds.h -| 2, 11, panel);
    font.drawText(bounds.x + 18, bounds.y + 17, "Quick settings", 1, text);

    const rows = wifiResultRows();
    const wifi_w = (bounds.w -| 38) * 3 / 5;
    const wifi_x = bounds.x + 12;
    const wifi_y = bounds.y + 42;
    const wifi_card_h = bounds.h -| 54;
    const volume_x = wifi_x + wifi_w + 12;
    const volume_w = bounds.w -| (volume_x - bounds.x) -| 12;
    canvas.fillRoundedRect(wifi_x, wifi_y, wifi_w, wifi_card_h, 8, card);
    canvas.fillRoundedRect(volume_x, wifi_y, volume_w, wifi_card_h, 8, card);
    font.drawText(wifi_x + 10, bounds.y + 54, "Wi-Fi", 1, text);
    if (wifi.adapters().len != 0) {
        const device = wifi.adapters()[0];
        var details: [64]u8 = undefined;
        const description = std.fmt.bufPrint(&details, "{s}  {s} {X}:{X}", .{ wifi.vendorName(device.vendor_id), @tagName(device.transport), device.vendor_id, device.device_id }) catch "Adapter detected";
        font.drawText(wifi_x + 10, bounds.y + 75, description, 1, muted);
        const scan = wifi.scanStatus();
        var scan_line: [64]u8 = undefined;
        var name: [32]u8 = @splat(0);
        var name_len: usize = 0;
        const points = wifi.accessPoints();
        if (points.len != 0) {
            const first = points[0];
            if (first.ssid_len == 0) {
                @memcpy(name[0..6], "Hidden");
                name_len = 6;
            } else {
                name_len = first.ssid_len;
                for (first.ssid[0..name_len], 0..) |byte, index| name[index] = if (byte >= 32 and byte <= 126) byte else '?';
            }
        }
        const scan_text = if (scan.scanning)
            std.fmt.bufPrint(&scan_line, "Scanning channel {d}/13", .{scan.channel}) catch "Scanning Wi-Fi"
        else if (scan.failed)
            wifi.ar9271DriverError() orelse "Scan failed; check adapter"
        else if (scan.complete and scan.access_point_count == 0)
            "No networks found"
        else if (scan.complete)
            std.fmt.bufPrint(&scan_line, "{d} found: {s}", .{ scan.access_point_count, name[0..name_len] }) catch "Scan complete"
        else
            wifi.description();
        font.drawText(wifi_x + 10, bounds.y + 92, scan_text, 1, muted);
        for (wifi.accessPoints()[0..@intCast(rows)], 0..) |point, index| {
            var ssid: [32]u8 = @splat(0);
            const row_name_len: usize = if (point.ssid_len == 0) 6 else point.ssid_len;
            if (point.ssid_len == 0) {
                @memcpy(ssid[0..6], "Hidden");
            } else {
                for (point.ssid[0..row_name_len], 0..) |byte, byte_index| {
                    ssid[byte_index] = if (byte >= 32 and byte <= 126) byte else '?';
                }
            }
            var row: [96]u8 = undefined;
            const row_text = std.fmt.bufPrint(&row, "{s}  {d} dBm  {s}", .{ ssid[0..row_name_len], point.rssi_dbm, @tagName(point.security) }) catch "Wi-Fi network";
            font.drawText(wifi_x + 10, bounds.y + 139 + @as(u64, @intCast(index)) * 18, row_text, 1, muted);
        }
    } else {
        font.drawText(wifi_x + 10, bounds.y + 75, "No adapter detected", 1, muted);
        font.drawText(wifi_x + 10, bounds.y + 92, "Nearby network scan unavailable", 1, muted);
    }
    const scan_x = wifi_x + wifi_w -| 124;
    const scan_y = bounds.y + 48;
    canvas.fillRoundedRect(scan_x, scan_y, 110, 26, 6, active);
    font.drawTextCentered(scan_x, scan_y + 5, 110, 16, "Scan networks", 1, if (s.dark_theme) canvas.color(30, 30, 32) else canvas.color(250, 250, 250));

    font.drawText(volume_x + 18, bounds.y + 56, "Volume", 1, text);
    var volume_label: [5]u8 = undefined;
    const volume_text = std.fmt.bufPrint(&volume_label, "{d}%", .{audio.volume()}) catch "--%";
    font.drawText(volume_x + volume_w -| 42, bounds.y + 56, volume_text, 1, muted);
    const slider_x = volume_x + 18;
    const slider_w = volume_w -| 36;
    const slider_y = bounds.y + 98;
    canvas.fillRoundedRect(slider_x, slider_y, slider_w, 5, 2, edge);
    const filled = slider_w * audio.volume() / 100;
    canvas.fillRoundedRect(slider_x, slider_y, filled, 5, 2, active);
    canvas.fillRoundedRect(slider_x +| filled -| 5, slider_y -| 4, 13, 13, 6, active);

    const ethernet = if (!s.ethernet_present) "Ethernet: not detected" else if (!s.ethernet_link_up) "Ethernet: disconnected" else if (s.network_configured) "Ethernet: connected" else "Ethernet: getting address";
    font.drawText(volume_x + 18, bounds.y + 138, ethernet, 1, muted);
}
