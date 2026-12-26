//! AetherLang compiler, standard-library resolver and safe app bytecode runtime.
const std = @import("std");
const clipboard_history = @import("clipboard_history.zig");
const canvas = @import("../graphics/canvas.zig");
const bmp = @import("../graphics/bmp.zig");
const font = @import("../graphics/font.zig");
const state = @import("../system/state.zig");
const fat32 = @import("../fs/storage.zig");
const pmm = @import("../memory/pmm.zig");
const notifications = @import("../system/notifications.zig");
const smp = @import("../arch/smp.zig");
const usb = @import("../drivers/usb.zig");
const wifi = @import("../drivers/wifi.zig");
const rtc = @import("../drivers/rtc.zig");

pub const max_artifact = 4096;
pub const system_info_image = @embedFile("builtin/system_info.ath");
pub const users_image = @embedFile("builtin/users.ath");
pub const network_status_image = @embedFile("builtin/network_status.ath");
pub const about_image = @embedFile("builtin/about.ath");
pub const settings_image = @embedFile("builtin/settings.ath");
pub const StudioExample = enum(u8) { hello, files, state_events };
pub fn studioExampleSource(example: StudioExample) []const u8 {
    return switch (example) {
        .hello => @embedFile("../examples/aetherlang/hello.aeth"),
        .files => @embedFile("../examples/aetherlang/file_workspace.aeth"),
        .state_events => @embedFile("../examples/aetherlang/state_events.aeth"),
    };
}
pub fn studioExampleFilename(example: StudioExample) []const u8 {
    return switch (example) {
        .hello => "hello.aeth",
        .files => "file_workspace.aeth",
        .state_events => "state_events.aeth",
    };
}
pub const format_version: u8 = 2;
pub const api_version: u8 = 3;
pub const package_header_v2: usize = 57;
pub const permission_fs_read: u32 = 1 << 0;
pub const permission_fs_write: u32 = 1 << 1;
pub const permission_notify: u32 = 1 << 2;
pub const permission_clipboard: u32 = 1 << 3;
pub const permission_app_launch: u32 = 1 << 4;
pub const permission_theme: u32 = 1 << 5;
pub const permission_background: u32 = 1 << 6;
pub const permission_fs_manage: u32 = permission_fs_write | permission_fs_read;
pub const key_shift: u8 = 1 << 0;
pub const key_ctrl: u8 = 1 << 1;
pub const key_alt: u8 = 1 << 2;
pub const key_extended: u8 = 1 << 3;
pub const key_released: u8 = 1 << 4;
pub const key_caps_lock: u8 = 1 << 5;
pub const key_num_lock: u8 = 1 << 6;
pub const PackageInfo = struct {
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    version: [3]u8 = .{ 1, 0, 0 },
    icon_color: u32 = 0x315fbd,
    permissions: u32 = 0,
    window_width: u16 = 640,
    window_height: u16 = 440,
    api: u8 = api_version,
    redraw_on_event: bool = false,
};
pub const RuntimeAction = union(enum) { none, launch: []const u8 };
pub var artifact: [max_artifact]u8 = @splat(0);
pub var artifact_len: usize = 0;
pub var status: [96]u8 = @splat(0);
pub var status_len: usize = 0;
pub var preview_enabled = false;
pub const task_capacity = 8;
pub const TaskInfo = struct { pid: u32, package: PackageInfo, paused: bool, background: bool };
const max_task_timers = 4;
const TaskTimer = struct {
    active: bool = false,
    kind: enum { notify, add_state } = .notify,
    interval_ticks: u64 = 0,
    next_tick: u64 = 0,
    message: [120]u8 = @splat(0),
    message_len: u8 = 0,
    state_slot: u8 = 0,
    state_delta: u32 = 0,
};
const AppTask = struct {
    active: bool = false,
    pid: u32 = 0,
    package: PackageInfo = .{},
    artifact: [max_artifact]u8 = @splat(0),
    artifact_len: usize = 0,
    buttons: [16]Widget = @splat(.{}),
    button_count: usize = 0,
    fields: [8]InputField = @splat(.{}),
    field_count: usize = 0,
    focused_field: ?u8 = null,
    paused: bool = false,
    cwd: u32 = 2,
    cwd_stack: [16]u32 = @splat(2),
    cwd_depth: u8 = 0,
    variables: [16]u32 = @splat(0),
    timers: [max_task_timers]TaskTimer = @splat(.{}),
    timer_count: usize = 0,
};
var app_tasks: [task_capacity]AppTask = @splat(.{});
var background_tick: u64 = 0;
var background_fired: [task_capacity][max_task_timers]bool = @splat(@splat(false));
var next_task_pid: u32 = 1000;
var active_task_pid: ?u32 = null;
var file_cache: [1024]u8 = @splat(0);
var file_cache_name: [64]u8 = @splat(0);
var file_cache_name_len: usize = 0;
var file_cache_directory: u32 = 0;
var file_cache_attempted = false;
var file_cache_found = false;
var file_cache_len: usize = 0;
var package_meta = PackageInfo{};
var compile_error_line: usize = 0;
pub var compile_diagnostic_active = false;
var compile_required_permissions: u32 = 0;

const Op = enum(u8) {
    clear = 1,
    rect = 2,
    text = 3,
    line = 4,
    circle = 5,
    outline = 6,
    system_info = 7,
    network_info = 8,
    clock = 9,
    file_list = 10,
    file_text = 11,
    rounded_rect = 12,
    memory_info = 13,
    device_info = 14,
    account_info = 15,
    button = 16,
    click_notify = 17,
    click_launch = 18,
    click_file_write = 19,
    text_field = 20,
    click_copy = 21,
    click_theme = 22,
    click_file_delete = 23,
    click_field_write = 24,
    timer_notify = 25,
    click_mkdir = 26,
    click_rename = 27,
    click_chdir = 28,
    click_fields_write = 29,
    state_number = 30,
    state_set_click = 31,
    state_add_click = 32,
    state_init = 33,
    branch_state = 34,
    key_state = 35,
    timer_state_add = 36,
    click_wallpaper_mode = 37,
    click_desktop_icon_size = 38,
    click_dock_size = 39,
    click_desktop_spacing = 40,
    click_clock_format = 41,
    click_cursor_size = 42,
};

const Widget = struct { id: u8 = 0, x: u16 = 0, y: u16 = 0, w: u16 = 0, h: u16 = 0 };
const InputField = struct {
    active: bool = false,
    id: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,
    placeholder: [48]u8 = @splat(0),
    placeholder_len: u8 = 0,
    value: [96]u8 = @splat(0),
    value_len: u8 = 0,
};

const Import = struct {
    active: bool = false,
    alias: [24]u8 = @splat(0),
    alias_len: u8 = 0,
    module: [24]u8 = @splat(0),
    module_len: u8 = 0,
};
const Constant = struct {
    active: bool = false,
    namespace: [24]u8 = @splat(0),
    namespace_len: u8 = 0,
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    is_string: bool = false,
    number: u32 = 0,
    string: [128]u8 = @splat(0),
    string_len: u8 = 0,
};
const Mutable = struct {
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    initial: u32 = 0,
};
const ResolvedCall = struct { canonical: []const u8, method: []const u8 };
const import_capacity = 12;
const constant_capacity = 96;
const mutable_capacity = 16;
var imports: [import_capacity]Import = @splat(.{});
var import_count: usize = 0;
var constants: [constant_capacity]Constant = @splat(.{});
var constant_count: usize = 0;
var mutables: [mutable_capacity]Mutable = @splat(.{});
var mutable_count: usize = 0;
var expanded_source: [8192]u8 = @splat(0);
var expanded_len: usize = 0;
var library_buffer: [2048]u8 = undefined;

fn setStatus(message: []const u8) void {
    status = @splat(0);
    status_len = @min(message.len, status.len);
    @memcpy(status[0..status_len], message[0..status_len]);
    compile_error_line = 0;
    compile_diagnostic_active = false;
}

fn setCompileError(line: usize, message: []const u8) void {
    compile_error_line = line;
    const formatted = std.fmt.bufPrint(&status, "Compile error at line {d}: {s}", .{ line, message }) catch {
        setStatus("Compile error; diagnostic was too long");
        compile_diagnostic_active = true;
        compile_error_line = line;
        return;
    };
    status_len = formatted.len;
    compile_diagnostic_active = true;
}

pub fn diagnosticLine() usize {
    return compile_error_line;
}

pub fn setStudioStatus(message: []const u8) void {
    setStatus(message);
}

pub const CompletionItem = struct { label: []const u8, insert_text: []const u8, detail: []const u8 };
pub const CompletionList = struct {
    items: [8]CompletionItem = undefined,
    count: usize = 0,
    replace_start: usize = 0,
    replace_end: usize = 0,
};

const CompletionDefinition = CompletionItem;
const ui_completions = [_]CompletionDefinition{
    .{ .label = "panel", .insert_text = "panel(", .detail = "panel(x, y, w, h, color) — draw a panel" },
    .{ .label = "roundedPanel", .insert_text = "roundedPanel(", .detail = "roundedPanel(x, y, w, h, radius, color)" },
    .{ .label = "label", .insert_text = "label(", .detail = "label(x, y, color, text) — draw text" },
    .{ .label = "border", .insert_text = "border(", .detail = "border(x, y, w, h, color)" },
    .{ .label = "divider", .insert_text = "divider(", .detail = "divider(x1, y1, x2, y2, color)" },
    .{ .label = "circle", .insert_text = "circle(", .detail = "circle(cx, cy, radius, color)" },
    .{ .label = "button", .insert_text = "button(", .detail = "button(id, x, y, w, h, color, label)" },
    .{ .label = "textField", .insert_text = "textField(", .detail = "textField(id, x, y, w, h, placeholder)" },
    .{ .label = "notifyOnClick", .insert_text = "notifyOnClick(", .detail = "notifyOnClick(buttonId, message)" },
    .{ .label = "launchOnClick", .insert_text = "launchOnClick(", .detail = "launchOnClick(buttonId, appName)" },
    .{ .label = "copyOnClick", .insert_text = "copyOnClick(", .detail = "copyOnClick(buttonId, text)" },
    .{ .label = "themeOnClick", .insert_text = "themeOnClick(", .detail = "themeOnClick(buttonId, \"dark\" or \"light\")" },
    .{ .label = "wallpaperModeOnClick", .insert_text = "wallpaperModeOnClick(", .detail = "wallpaperModeOnClick(buttonId, \"fill\" or \"stretch\")" },
    .{ .label = "desktopIconSizeOnClick", .insert_text = "desktopIconSizeOnClick(", .detail = "desktopIconSizeOnClick(buttonId, 32, 44, or 56)" },
    .{ .label = "dockSizeOnClick", .insert_text = "dockSizeOnClick(", .detail = "dockSizeOnClick(buttonId, 80, 100, or 120)" },
    .{ .label = "desktopSpacingOnClick", .insert_text = "desktopSpacingOnClick(", .detail = "desktopSpacingOnClick(buttonId, 0, 1, or 2)" },
    .{ .label = "clockFormatOnClick", .insert_text = "clockFormatOnClick(", .detail = "clockFormatOnClick(buttonId, 0 for 12-hour or 1 for 24-hour)" },
    .{ .label = "cursorSizeOnClick", .insert_text = "cursorSizeOnClick(", .detail = "cursorSizeOnClick(buttonId, 29, 34, or 39)" },
    .{ .label = "every", .insert_text = "every(", .detail = "every(milliseconds, message) — repeating notification" },
};
const os_completions = [_]CompletionDefinition{
    .{ .label = "info", .insert_text = "info(", .detail = "info(x, y, color) — system details" },
    .{ .label = "network", .insert_text = "network(", .detail = "network(x, y, color) — network status" },
    .{ .label = "clock", .insert_text = "clock(", .detail = "clock(x, y, color) — time and date" },
    .{ .label = "memory", .insert_text = "memory(", .detail = "memory(x, y, color) — memory usage" },
    .{ .label = "devices", .insert_text = "devices(", .detail = "devices(x, y, color) — detected hardware" },
    .{ .label = "account", .insert_text = "account(", .detail = "account(x, y, color) — current user" },
    .{ .label = "every", .insert_text = "every(", .detail = "every(milliseconds, message) — repeating notification" },
};
const fs_completions = [_]CompletionDefinition{
    .{ .label = "list", .insert_text = "list(", .detail = "list(x, y, color) — list current directory" },
    .{ .label = "readText", .insert_text = "readText(", .detail = "readText(x, y, color, filename)" },
    .{ .label = "writeOnClick", .insert_text = "writeOnClick(", .detail = "writeOnClick(buttonId, filename, text)" },
    .{ .label = "writeInputOnClick", .insert_text = "writeInputOnClick(", .detail = "Save a text field to a file" },
    .{ .label = "writeFieldsOnClick", .insert_text = "writeFieldsOnClick(", .detail = "Save one input field using another as filename" },
    .{ .label = "deleteOnClick", .insert_text = "deleteOnClick(", .detail = "Delete a file after a button click" },
    .{ .label = "makeDirectoryOnClick", .insert_text = "makeDirectoryOnClick(", .detail = "Create a folder after a button click" },
    .{ .label = "renameOnClick", .insert_text = "renameOnClick(", .detail = "Rename a file or folder after a click" },
    .{ .label = "changeDirectoryOnClick", .insert_text = "changeDirectoryOnClick(", .detail = "Change the task's current directory" },
};
const graphics_completions = [_]CompletionDefinition{
    .{ .label = "clear", .insert_text = "clear(", .detail = "clear(color) — fill the app background" },
    .{ .label = "rect", .insert_text = "rect(", .detail = "rect(x, y, w, h, color)" },
    .{ .label = "outline", .insert_text = "outline(", .detail = "outline(x, y, w, h, color)" },
    .{ .label = "line", .insert_text = "line(", .detail = "line(x1, y1, x2, y2, color)" },
    .{ .label = "circle", .insert_text = "circle(", .detail = "circle(cx, cy, radius, color)" },
    .{ .label = "text", .insert_text = "text(", .detail = "text(x, y, color, content)" },
};
const state_completions = [_]CompletionDefinition{
    .{ .label = "number", .insert_text = "number(", .detail = "number(x, y, color, variable)" },
    .{ .label = "setOnClick", .insert_text = "setOnClick(", .detail = "Set a state variable when a button is clicked" },
    .{ .label = "addOnClick", .insert_text = "addOnClick(", .detail = "Add to state when a button is clicked" },
    .{ .label = "setOnKey", .insert_text = "setOnKey(", .detail = "Set state when a scan code and flags match" },
    .{ .label = "addOnKey", .insert_text = "addOnKey(", .detail = "Add to state when a key event matches" },
    .{ .label = "addEvery", .insert_text = "addEvery(", .detail = "addEvery(ms, variable, delta) — timed state update" },
};
const keyword_completions = [_]CompletionDefinition{
    .{ .label = "app", .insert_text = "app \"\"", .detail = "Declare the app's display name" },
    .{ .label = "const", .insert_text = "const ", .detail = "Declare an immutable value or imported module" },
    .{ .label = "var", .insert_text = "var ", .detail = "Declare mutable app state" },
    .{ .label = "if", .insert_text = "if ", .detail = "Conditionally draw when a state value matches" },
    .{ .label = "repeat", .insert_text = "repeat ", .detail = "Repeat a block 1 to 32 times at build time" },
    .{ .label = "version", .insert_text = "version \"1.0.0\"", .detail = "Set the app version" },
    .{ .label = "window", .insert_text = "window ", .detail = "Set content width and height" },
    .{ .label = "permissions", .insert_text = "permissions ", .detail = "Declare app capabilities" },
};

fn completionCharacter(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

fn importedModule(source: []const u8, alias: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "pub const ")) line = line[4..];
        if (!std.mem.startsWith(u8, line, "const ")) continue;
        line = std.mem.trim(u8, line[6..], " \t");
        const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const left = std.mem.trim(u8, line[0..equal], " \t");
        const colon = std.mem.indexOfScalar(u8, left, ':');
        const name = std.mem.trim(u8, if (colon) |index| left[0..index] else left, " \t");
        if (!std.mem.eql(u8, name, alias)) continue;
        const import_at = std.mem.indexOf(u8, line[equal + 1 ..], "@import(") orelse continue;
        const expression = line[equal + 1 + import_at + 8 ..];
        const quote_start = std.mem.indexOfScalar(u8, expression, '"') orelse continue;
        const quote_end = std.mem.indexOfScalar(u8, expression[quote_start + 1 ..], '"') orelse continue;
        return expression[quote_start + 1 .. quote_start + 1 + quote_end];
    }
    return null;
}

fn appendCompletions(list: *CompletionList, prefix: []const u8, definitions: []const CompletionDefinition) void {
    for (definitions) |item| {
        if (list.count == list.items.len) return;
        if (std.mem.startsWith(u8, item.label, prefix)) {
            list.items[list.count] = item;
            list.count += 1;
        }
    }
}

/// Return bounded, context-aware SDK and language completions for the Studio editor.
pub fn completions(source: []const u8, cursor_in: usize, force: bool) CompletionList {
    const cursor = @min(cursor_in, source.len);
    var list = CompletionList{ .replace_start = cursor, .replace_end = cursor };
    var word_start = cursor;
    while (word_start > 0 and completionCharacter(source[word_start - 1])) : (word_start -= 1) {}
    var word_end = cursor;
    while (word_end < source.len and completionCharacter(source[word_end])) : (word_end += 1) {}
    list.replace_start = word_start;
    list.replace_end = word_end;
    const prefix = source[word_start..cursor];

    if (word_start > 0 and source[word_start - 1] == '.') {
        var qualifier_start = word_start - 1;
        while (qualifier_start > 0 and (completionCharacter(source[qualifier_start - 1]) or source[qualifier_start - 1] == '.')) : (qualifier_start -= 1) {}
        const qualifier = source[qualifier_start .. word_start - 1];
        const last_dot = std.mem.lastIndexOfScalar(u8, qualifier, '.') orelse qualifier.len;
        const alias = qualifier[0..last_dot];
        var module = if (alias.len == 0) importedModule(source, qualifier) else importedModule(source, alias);
        if (module) |module_name| {
            if (std.mem.eql(u8, module_name, "std")) {
                const nested_start = if (last_dot < qualifier.len) last_dot + 1 else last_dot;
                const nested = qualifier[nested_start..];
                if (nested.len == 0) {
                    const modules = [_]CompletionDefinition{
                        .{ .label = "ui", .insert_text = "ui.", .detail = "User interface API" },
                        .{ .label = "os", .insert_text = "os.", .detail = "Operating system services" },
                        .{ .label = "fs", .insert_text = "fs.", .detail = "App-scoped filesystem" },
                        .{ .label = "graphics", .insert_text = "graphics.", .detail = "Drawing primitives" },
                        .{ .label = "state", .insert_text = "state.", .detail = "Mutable state and event handlers" },
                    };
                    appendCompletions(&list, prefix, &modules);
                    return list;
                }
                module = nested;
            }
            if (std.mem.eql(u8, module.?, "ui")) appendCompletions(&list, prefix, &ui_completions) else if (std.mem.eql(u8, module.?, "os")) appendCompletions(&list, prefix, &os_completions) else if (std.mem.eql(u8, module.?, "fs")) appendCompletions(&list, prefix, &fs_completions) else if (std.mem.eql(u8, module.?, "graphics")) appendCompletions(&list, prefix, &graphics_completions) else if (std.mem.eql(u8, module.?, "state")) appendCompletions(&list, prefix, &state_completions);
            return list;
        }
        return list;
    }

    if (prefix.len == 0 and !force) return list;
    appendCompletions(&list, prefix, &keyword_completions);
    return list;
}

const DirectiveResult = enum { not_directive, ok, invalid };

fn packageDirective(raw_line: []const u8) DirectiveResult {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (std.mem.startsWith(u8, line, "app ")) {
        const first_quote = std.mem.indexOfScalar(u8, line, '"') orelse return .invalid;
        const rest = line[first_quote + 1 ..];
        const last_quote = std.mem.indexOfScalar(u8, rest, '"') orelse return .invalid;
        const name = rest[0..last_quote];
        if (name.len == 0 or name.len > package_meta.name.len) return .invalid;
        package_meta.name = @splat(0);
        package_meta.name_len = @intCast(name.len);
        @memcpy(package_meta.name[0..name.len], name);
        return .ok;
    }
    if (std.mem.startsWith(u8, line, "version ")) {
        const token = std.mem.trim(u8, line[8..], " \t\"");
        var parts = std.mem.splitScalar(u8, token, '.');
        for (0..3) |i| {
            const part = parts.next() orelse return .invalid;
            package_meta.version[i] = std.fmt.parseInt(u8, part, 10) catch return .invalid;
        }
        if (parts.next() != null) return .invalid;
        return .ok;
    }
    if (std.mem.startsWith(u8, line, "icon ")) {
        package_meta.icon_color = number(line[5..], 0xffffff) orelse return .invalid;
        return .ok;
    }
    if (std.mem.startsWith(u8, line, "permissions ")) {
        package_meta.permissions = number(line[12..], 0x7f) orelse return .invalid;
        return .ok;
    }
    if (std.mem.eql(u8, line, "background true")) {
        package_meta.permissions |= permission_background;
        return .ok;
    }
    if (std.mem.eql(u8, line, "background false")) {
        package_meta.permissions &= ~permission_background;
        return .ok;
    }
    if (std.mem.startsWith(u8, line, "window ")) {
        var values = std.mem.tokenizeScalar(u8, line[7..], ' ');
        const width = number(values.next() orelse return .invalid, 4096) orelse return .invalid;
        const height = number(values.next() orelse return .invalid, 4096) orelse return .invalid;
        if (values.next() != null or width < 240 or height < 160) return .invalid;
        package_meta.window_width = @intCast(width);
        package_meta.window_height = @intCast(height);
        return .ok;
    }
    if (std.mem.eql(u8, line, "redraw on_event")) {
        package_meta.redraw_on_event = true;
        return .ok;
    }
    if (std.mem.eql(u8, line, "redraw always")) {
        package_meta.redraw_on_event = false;
        return .ok;
    }
    if (std.mem.startsWith(u8, line, "version") or std.mem.startsWith(u8, line, "icon") or std.mem.startsWith(u8, line, "permissions") or std.mem.startsWith(u8, line, "background") or std.mem.startsWith(u8, line, "window") or std.mem.startsWith(u8, line, "redraw")) return .invalid;
    return .not_directive;
}

fn put16(value: u16) void {
    artifact[artifact_len] = @truncate(value);
    artifact[artifact_len + 1] = @truncate(value >> 8);
    artifact_len += 2;
}

fn put32(value: u32) void {
    for (0..4) |i| artifact[artifact_len + i] = @truncate(value >> @as(u5, @intCast(i * 8)));
    artifact_len += 4;
}

fn write16At(output: []u8, offset: usize, value: u16) void {
    output[offset] = @truncate(value);
    output[offset + 1] = @truncate(value >> 8);
}

fn write32At(output: []u8, offset: usize, value: u32) void {
    for (0..4) |i| output[offset + i] = @truncate(value >> @as(u5, @intCast(i * 8)));
}

fn resetDeclarations() void {
    imports = @splat(.{});
    import_count = 0;
    constants = @splat(.{});
    constant_count = 0;
    mutables = @splat(.{});
    mutable_count = 0;
}

fn findMutable(name: []const u8) ?u8 {
    for (mutables[0..mutable_count], 0..) |item, index| {
        if (item.name_len == name.len and std.mem.eql(u8, item.name[0..item.name_len], name)) return @intCast(index);
    }
    return null;
}

fn addMutable(raw_line: []const u8) bool {
    var line = std.mem.trim(u8, raw_line, " \t\r");
    if (!std.mem.startsWith(u8, line, "var ")) return true;
    line = std.mem.trim(u8, line[4..], " \t");
    if (line.len != 0 and line[line.len - 1] == ';') line = std.mem.trim(u8, line[0 .. line.len - 1], " \t");
    const equal = std.mem.indexOfScalar(u8, line, '=') orelse return false;
    const left = std.mem.trim(u8, line[0..equal], " \t");
    const expression = std.mem.trim(u8, line[equal + 1 ..], " \t");
    const colon = std.mem.indexOfScalar(u8, left, ':');
    const name = std.mem.trim(u8, if (colon) |index| left[0..index] else left, " \t");
    if (!validIdentifier(name) or name.len > 31 or mutable_count == mutables.len or findMutable(name) != null or lookupConstant(name) != null) return false;
    if (colon) |index| {
        const type_name = std.mem.trim(u8, left[index + 1 ..], " \t");
        if (!std.mem.eql(u8, type_name, "u32") and !std.mem.eql(u8, type_name, "u16") and !std.mem.eql(u8, type_name, "u8") and !std.mem.eql(u8, type_name, "bool")) return false;
    }
    const initial: u32 = if (std.mem.eql(u8, expression, "true")) 1 else if (std.mem.eql(u8, expression, "false")) 0 else number(expression, std.math.maxInt(u32)) orelse return false;
    if (colon) |index| {
        const type_name = std.mem.trim(u8, left[index + 1 ..], " \t");
        const maximum: u32 = if (std.mem.eql(u8, type_name, "u8")) 0xff else if (std.mem.eql(u8, type_name, "u16")) 0xffff else std.math.maxInt(u32);
        if (initial > maximum) return false;
    }
    mutables[mutable_count].name_len = @intCast(name.len);
    @memcpy(mutables[mutable_count].name[0..name.len], name);
    mutables[mutable_count].initial = initial;
    mutable_count += 1;
    return true;
}

fn variableSlot(token: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, token, " \t");
    if (std.fmt.parseInt(u8, trimmed, 0)) |slot| {
        if (slot < mutable_count) return slot;
    } else |_| {}
    return findMutable(trimmed);
}

fn expandRepeatBlocks(input: []const u8, output: []u8, output_len: *usize, depth: u8) bool {
    if (depth > 4) return false;
    var cursor: usize = 0;
    while (cursor < input.len) {
        const line_start = cursor;
        const relative_end = std.mem.indexOfScalar(u8, input[cursor..], '\n') orelse input.len - cursor;
        const line_end = cursor + relative_end;
        const raw_line = input[line_start..line_end];
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "repeat ")) {
            var pieces = std.mem.tokenizeScalar(u8, trimmed[7..], ' ');
            const count = std.fmt.parseInt(u8, pieces.next() orelse return false, 10) catch return false;
            if (count == 0 or count > 32 or !std.mem.eql(u8, pieces.next() orelse return false, "{") or pieces.next() != null) return false;
            const body_start = if (line_end < input.len) line_end + 1 else return false;
            var scan = body_start;
            var brace_depth: usize = 1;
            var body_end: ?usize = null;
            var after_block: ?usize = null;
            while (scan < input.len) {
                const next_start = scan;
                const next_relative_end = std.mem.indexOfScalar(u8, input[scan..], '\n') orelse input.len - scan;
                const next_end = scan + next_relative_end;
                const block_line = std.mem.trim(u8, input[next_start..next_end], " \t\r");
                if (std.mem.endsWith(u8, block_line, "{")) brace_depth += 1;
                if (std.mem.startsWith(u8, block_line, "}")) {
                    brace_depth -= 1;
                    if (brace_depth == 0) {
                        body_end = next_start;
                        after_block = if (next_end < input.len) next_end + 1 else next_end;
                        break;
                    }
                }
                scan = if (next_end < input.len) next_end + 1 else next_end;
            }
            const end = body_end orelse return false;
            const after = after_block orelse return false;
            for (0..count) |_| if (!expandRepeatBlocks(input[body_start..end], output, output_len, depth + 1)) return false;
            cursor = after;
            continue;
        }
        if (output_len.* + raw_line.len + 1 > output.len) return false;
        @memcpy(output[output_len.* .. output_len.* + raw_line.len], raw_line);
        output_len.* += raw_line.len;
        output[output_len.*] = '\n';
        output_len.* += 1;
        cursor = if (line_end < input.len) line_end + 1 else input.len;
    }
    return true;
}

fn expandSource(source: []const u8) ?[]const u8 {
    expanded_source = @splat(0);
    expanded_len = 0;
    if (!expandRepeatBlocks(source, &expanded_source, &expanded_len, 0)) return null;
    return expanded_source[0..expanded_len];
}

fn validIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > 31) return false;
    for (name, 0..) |ch, index| {
        const letter = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
        if (index == 0 and !letter) return false;
        if (index != 0 and !letter and !(ch >= '0' and ch <= '9')) return false;
    }
    return true;
}

fn findImport(alias: []const u8) ?*const Import {
    for (imports[0..import_count]) |*item| {
        if (std.mem.eql(u8, item.alias[0..item.alias_len], alias)) return item;
    }
    return null;
}

fn addImport(alias: []const u8, module: []const u8) bool {
    if (alias.len > 23 or module.len > 23 or !validIdentifier(alias) or !validIdentifier(module) or import_count == imports.len or findImport(alias) != null) return false;
    imports[import_count] = .{ .active = true, .alias_len = @intCast(alias.len), .module_len = @intCast(module.len) };
    @memcpy(imports[import_count].alias[0..alias.len], alias);
    @memcpy(imports[import_count].module[0..module.len], module);
    import_count += 1;
    return true;
}

fn hasConstant(namespace: []const u8, name: []const u8) bool {
    for (constants[0..constant_count]) |*item| {
        if (item.namespace_len == namespace.len and item.name_len == name.len and
            std.mem.eql(u8, item.namespace[0..item.namespace_len], namespace) and
            std.mem.eql(u8, item.name[0..item.name_len], name)) return true;
    }
    return false;
}

fn lookupConstant(name: []const u8) ?*const Constant {
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const namespace = if (dot) |index| name[0..index] else "";
    const value_name = if (dot) |index| name[index + 1 ..] else name;
    if (std.mem.indexOfScalar(u8, value_name, '.') != null) return null;
    for (constants[0..constant_count]) |*item| {
        if (item.namespace_len == namespace.len and item.name_len == value_name.len and
            std.mem.eql(u8, item.namespace[0..item.namespace_len], namespace) and
            std.mem.eql(u8, item.name[0..item.name_len], value_name)) return item;
    }
    return null;
}

fn addConstant(namespace: []const u8, name: []const u8, expression: []const u8) bool {
    if (!validIdentifier(name) or namespace.len > 23 or constant_count == constants.len or hasConstant(namespace, name)) return false;
    const value = std.mem.trim(u8, expression, " \t");
    var item = Constant{ .active = true, .namespace_len = @intCast(namespace.len), .name_len = @intCast(name.len) };
    if (namespace.len != 0) @memcpy(item.namespace[0..namespace.len], namespace);
    @memcpy(item.name[0..name.len], name);
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        const content = value[1 .. value.len - 1];
        if (content.len > item.string.len) return false;
        item.is_string = true;
        item.string_len = @intCast(content.len);
        @memcpy(item.string[0..content.len], content);
    } else {
        item.number = number(value, std.math.maxInt(u32)) orelse return false;
    }
    constants[constant_count] = item;
    constant_count += 1;
    return true;
}

const DeclResult = enum { not_declaration, ok, invalid };

fn collectDeclaration(raw_line: []const u8, namespace: []const u8) DeclResult {
    var line = std.mem.trim(u8, raw_line, " \t\r");
    if (std.mem.startsWith(u8, line, "pub const ")) line = line[4..];
    if (!std.mem.startsWith(u8, line, "const ")) return .not_declaration;
    line = std.mem.trim(u8, line[6..], " \t");
    if (line.len != 0 and line[line.len - 1] == ';') line = std.mem.trim(u8, line[0 .. line.len - 1], " \t");
    const equal = std.mem.indexOfScalar(u8, line, '=') orelse return .invalid;
    const left = std.mem.trim(u8, line[0..equal], " \t");
    const expression = std.mem.trim(u8, line[equal + 1 ..], " \t");
    const colon = std.mem.indexOfScalar(u8, left, ':');
    const name = std.mem.trim(u8, if (colon) |index| left[0..index] else left, " \t");
    if (!validIdentifier(name) or expression.len == 0) return .invalid;

    if (std.mem.startsWith(u8, expression, "@import(")) {
        if (namespace.len != 0 or expression.len < 12 or expression[expression.len - 1] != ')') return .invalid;
        const argument = std.mem.trim(u8, expression[8 .. expression.len - 1], " \t");
        if (argument.len < 3 or argument[0] != '"' or argument[argument.len - 1] != '"') return .invalid;
        const module = argument[1 .. argument.len - 1];
        if (!addImport(name, module)) return .invalid;
        if (isBuiltinModule(module)) return .ok;

        var filename: [40]u8 = undefined;
        const lib_name = std.fmt.bufPrint(&filename, "{s}.alib", .{module}) catch return .invalid;
        const length = fat32.readFileAt(state.fs_current_directory, lib_name, &library_buffer) orelse return .invalid;
        var library_lines = std.mem.splitScalar(u8, library_buffer[0..length], '\n');
        while (library_lines.next()) |library_line| {
            const trimmed = std.mem.trim(u8, library_line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '/' or std.mem.startsWith(u8, trimmed, "app ") or std.mem.startsWith(u8, trimmed, "fn ")) continue;
            if (collectDeclaration(trimmed, name) != .ok) return .invalid;
        }
        return .ok;
    }
    return if (addConstant(namespace, name, expression)) .ok else .invalid;
}

fn isBuiltinModule(module: []const u8) bool {
    return std.mem.eql(u8, module, "std") or std.mem.eql(u8, module, "ui") or std.mem.eql(u8, module, "os") or std.mem.eql(u8, module, "fs") or std.mem.eql(u8, module, "graphics") or std.mem.eql(u8, module, "state");
}

fn number(token: []const u8, maximum: u32) ?u32 {
    const trimmed = std.mem.trim(u8, token, " \t");
    const value = std.fmt.parseInt(u32, trimmed, 0) catch {
        const item = lookupConstant(trimmed) orelse return null;
        if (item.is_string) return null;
        return if (item.number <= maximum) item.number else null;
    };
    if (value > maximum) return null;
    return value;
}

fn stringValue(token: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, token, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') return trimmed[1 .. trimmed.len - 1];
    const item = lookupConstant(trimmed) orelse return null;
    if (!item.is_string) return null;
    return item.string[0..item.string_len];
}

fn emitSystemCall(line: []const u8, name: []const u8, op: Op, output: *[8][]const u8) bool {
    const count = arguments(line, name, output) orelse return false;
    if (count != 3) return false;
    const x = number(output[0], 4096) orelse return false;
    const y = number(output[1], 4096) orelse return false;
    const color = number(output[2], 0xffffff) orelse return false;
    if (artifact_len + 9 > artifact.len) return false;
    artifact[artifact_len] = @intFromEnum(op);
    artifact_len += 1;
    put16(@intCast(x));
    put16(@intCast(y));
    put32(color);
    if (op == .file_list) compile_required_permissions |= permission_fs_read;
    return true;
}

fn arguments(line: []const u8, name: []const u8, output: *[8][]const u8) ?usize {
    const start = std.mem.indexOf(u8, line, name) orelse return null;
    var i = start + name.len;
    while (i < line.len and line[i] != '(') : (i += 1) {}
    if (i == line.len) return null;
    i += 1;
    var count: usize = 0;
    var token_start = i;
    var in_string = false;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (ch == '"' and (i == 0 or line[i - 1] != '\\')) in_string = !in_string;
        if (!in_string and (ch == ',' or ch == ')')) {
            if (count >= output.len) return null;
            output[count] = std.mem.trim(u8, line[token_start..i], " \t");
            count += 1;
            if (ch == ')') return count;
            token_start = i + 1;
        }
    }
    return null;
}

fn mapApi(module: []const u8, method: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, module, "ui")) {
        if (std.mem.eql(u8, method, "panel")) return "rect";
        if (std.mem.eql(u8, method, "roundedPanel") or std.mem.eql(u8, method, "roundRect")) return "rounded_rect";
        if (std.mem.eql(u8, method, "label")) return "text";
        if (std.mem.eql(u8, method, "border")) return "outline";
        if (std.mem.eql(u8, method, "divider")) return "line";
        if (std.mem.eql(u8, method, "circle")) return "circle";
        if (std.mem.eql(u8, method, "button")) return "button";
        if (std.mem.eql(u8, method, "textField")) return "text_field";
        if (std.mem.eql(u8, method, "notifyOnClick")) return "click_notify";
        if (std.mem.eql(u8, method, "launchOnClick")) return "click_launch";
        if (std.mem.eql(u8, method, "copyOnClick")) return "click_copy";
        if (std.mem.eql(u8, method, "themeOnClick")) return "click_theme";
        if (std.mem.eql(u8, method, "wallpaperModeOnClick")) return "click_wallpaper_mode";
        if (std.mem.eql(u8, method, "desktopIconSizeOnClick")) return "click_desktop_icon_size";
        if (std.mem.eql(u8, method, "dockSizeOnClick")) return "click_dock_size";
        if (std.mem.eql(u8, method, "desktopSpacingOnClick")) return "click_desktop_spacing";
        if (std.mem.eql(u8, method, "clockFormatOnClick")) return "click_clock_format";
        if (std.mem.eql(u8, method, "cursorSizeOnClick")) return "click_cursor_size";
        if (std.mem.eql(u8, method, "every") or std.mem.eql(u8, method, "repeat")) return "timer_notify";
    } else if (std.mem.eql(u8, module, "os")) {
        if (std.mem.eql(u8, method, "info") or std.mem.eql(u8, method, "systemInfo")) return "sys_info";
        if (std.mem.eql(u8, method, "network") or std.mem.eql(u8, method, "networkInfo")) return "network_info";
        if (std.mem.eql(u8, method, "clock")) return "clock";
        if (std.mem.eql(u8, method, "memory")) return "memory_info";
        if (std.mem.eql(u8, method, "devices") or std.mem.eql(u8, method, "hardware")) return "device_info";
        if (std.mem.eql(u8, method, "account")) return "account_info";
        if (std.mem.eql(u8, method, "copyOnClick")) return "click_copy";
        if (std.mem.eql(u8, method, "notifyOnClick")) return "click_notify";
        if (std.mem.eql(u8, method, "launchOnClick")) return "click_launch";
        if (std.mem.eql(u8, method, "themeOnClick")) return "click_theme";
        if (std.mem.eql(u8, method, "every") or std.mem.eql(u8, method, "repeat")) return "timer_notify";
    } else if (std.mem.eql(u8, module, "fs")) {
        if (std.mem.eql(u8, method, "list") or std.mem.eql(u8, method, "listDirectory")) return "file_list";
        if (std.mem.eql(u8, method, "readText")) return "file_text";
        if (std.mem.eql(u8, method, "writeOnClick")) return "click_file_write";
        if (std.mem.eql(u8, method, "deleteOnClick")) return "click_file_delete";
        if (std.mem.eql(u8, method, "writeInputOnClick")) return "click_field_write";
        if (std.mem.eql(u8, method, "writeFieldsOnClick") or std.mem.eql(u8, method, "writeNamedInputOnClick")) return "click_fields_write";
        if (std.mem.eql(u8, method, "makeDirectoryOnClick") or std.mem.eql(u8, method, "mkdirOnClick")) return "click_mkdir";
        if (std.mem.eql(u8, method, "renameOnClick")) return "click_rename";
        if (std.mem.eql(u8, method, "changeDirectoryOnClick") or std.mem.eql(u8, method, "cdOnClick")) return "click_chdir";
    } else if (std.mem.eql(u8, module, "state")) {
        if (std.mem.eql(u8, method, "number")) return "state_number";
        if (std.mem.eql(u8, method, "setOnClick")) return "state_set_click";
        if (std.mem.eql(u8, method, "addOnClick")) return "state_add_click";
        if (std.mem.eql(u8, method, "setOnKey")) return "key_state_set";
        if (std.mem.eql(u8, method, "addOnKey")) return "key_state_add";
        if (std.mem.eql(u8, method, "addEvery")) return "timer_state_add";
    } else if (std.mem.eql(u8, module, "graphics")) {
        if (std.mem.eql(u8, method, "clear")) return "clear";
        if (std.mem.eql(u8, method, "rect")) return "rect";
        if (std.mem.eql(u8, method, "outline")) return "outline";
        if (std.mem.eql(u8, method, "line")) return "line";
        if (std.mem.eql(u8, method, "circle")) return "circle";
        if (std.mem.eql(u8, method, "text")) return "text";
    } else if (std.mem.eql(u8, module, "std")) {
        if (std.mem.eql(u8, method, "info")) return "sys_info";
        if (std.mem.eql(u8, method, "network")) return "network_info";
        if (std.mem.eql(u8, method, "clock")) return "clock";
        if (std.mem.eql(u8, method, "fileList")) return "file_list";
        if (std.mem.eql(u8, method, "readText")) return "file_text";
    }
    return null;
}

fn resolveCall(line: []const u8) ?ResolvedCall {
    const paren = std.mem.indexOfScalar(u8, line, '(') orelse return null;
    const path = std.mem.trim(u8, line[0..paren], " \t");
    var parts: [3][]const u8 = undefined;
    var part_count: usize = 0;
    var path_parts = std.mem.splitScalar(u8, path, '.');
    while (path_parts.next()) |part| {
        if (part_count == parts.len) return null;
        parts[part_count] = part;
        part_count += 1;
    }
    if (part_count == 1) return .{ .canonical = parts[0], .method = parts[0] };
    if (part_count < 2) return null;
    const imported = findImport(parts[0]) orelse return null;
    const module = imported.module[0..imported.module_len];
    const method = parts[part_count - 1];
    if (part_count == 2) return .{ .canonical = mapApi(module, method) orelse return null, .method = method };
    if (part_count == 3 and std.mem.eql(u8, module, "std"))
        return .{ .canonical = mapApi(parts[1], method) orelse return null, .method = method };
    return null;
}

fn emitLine(raw_line: []const u8) bool {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0 or line[0] == '/' or line[0] == '}' or line[0] == '{' or std.mem.startsWith(u8, line, "app ") or std.mem.startsWith(u8, line, "version ") or std.mem.startsWith(u8, line, "icon ") or std.mem.startsWith(u8, line, "permissions ") or std.mem.startsWith(u8, line, "window ") or std.mem.startsWith(u8, line, "redraw ") or std.mem.startsWith(u8, line, "fn ") or std.mem.startsWith(u8, line, "const ") or std.mem.startsWith(u8, line, "pub const ")) return true;
    const call = resolveCall(line) orelse return false;
    const operation = call.canonical;
    const method = call.method;
    var args: [8][]const u8 = undefined;
    if (std.mem.eql(u8, operation, "state_number")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 4) return false;
        const x = number(args[0], 4096) orelse return false;
        const y = number(args[1], 4096) orelse return false;
        const color = number(args[2], 0xffffff) orelse return false;
        const slot = variableSlot(args[3]) orelse return false;
        if (artifact_len + 10 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.state_number);
        artifact_len += 1;
        put16(@intCast(x));
        put16(@intCast(y));
        put32(color);
        artifact[artifact_len] = slot;
        artifact_len += 1;
        return true;
    }
    if (std.mem.eql(u8, operation, "state_set_click") or std.mem.eql(u8, operation, "state_add_click")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const button_id = number(args[0], 255) orelse return false;
        const slot = variableSlot(args[1]) orelse return false;
        const value = number(args[2], std.math.maxInt(u32)) orelse return false;
        if (artifact_len + 7 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(if (std.mem.eql(u8, operation, "state_set_click")) Op.state_set_click else Op.state_add_click);
        artifact[artifact_len + 1] = @intCast(button_id);
        artifact[artifact_len + 2] = slot;
        artifact_len += 3;
        put32(value);
        return true;
    }
    if (std.mem.eql(u8, operation, "key_state_set") or std.mem.eql(u8, operation, "key_state_add")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 6) return false;
        const scan = number(args[0], 255) orelse return false;
        const scan_mask = number(args[1], 255) orelse return false;
        const flag_mask = number(args[2], 127) orelse return false;
        const flag_value = number(args[3], 127) orelse return false;
        if (flag_value & ~flag_mask != 0) return false;
        const slot = variableSlot(args[4]) orelse return false;
        const value = number(args[5], std.math.maxInt(u32)) orelse return false;
        if (artifact_len + 10 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.key_state);
        artifact[artifact_len + 1] = @intCast(scan);
        artifact[artifact_len + 2] = @intCast(scan_mask);
        artifact[artifact_len + 3] = @intCast(flag_mask);
        artifact[artifact_len + 4] = @intCast(flag_value);
        artifact[artifact_len + 5] = slot;
        artifact[artifact_len + 6] = @intFromBool(std.mem.eql(u8, operation, "key_state_add"));
        artifact_len += 7;
        put32(value);
        return true;
    }
    if (std.mem.eql(u8, operation, "timer_state_add")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const interval = number(args[0], 86_400_000) orelse return false;
        if (interval < 100 or interval > 86_400_000) return false;
        const slot = variableSlot(args[1]) orelse return false;
        const delta = number(args[2], std.math.maxInt(u32)) orelse return false;
        if (artifact_len + 10 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.timer_state_add);
        artifact_len += 1;
        put32(interval);
        artifact[artifact_len] = slot;
        artifact_len += 1;
        put32(delta);
        compile_required_permissions |= permission_background;
        return true;
    }
    if (std.mem.eql(u8, operation, "timer_notify")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const interval_ms = number(args[0], 86_400_000) orelse return false;
        const message = stringValue(args[1]) orelse return false;
        if (interval_ms < 1000 or message.len == 0 or message.len > 120 or artifact_len + message.len + 6 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.timer_notify);
        artifact_len += 1;
        put32(interval_ms);
        artifact[artifact_len] = @intCast(message.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..message.len], message);
        artifact_len += message.len;
        compile_required_permissions |= permission_background | permission_notify;
        return true;
    }
    if (std.mem.eql(u8, operation, "clear")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 1) return false;
        const color = number(args[0], 0xffffff) orelse return false;
        if (artifact_len + 5 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.clear);
        artifact_len += 1;
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "rect")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 5) return false;
        var values: [4]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i], 4096) orelse return false);
        const color = number(args[4], 0xffffff) orelse return false;
        if (artifact_len + 13 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.rect);
        artifact_len += 1;
        for (values) |value| put16(value);
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "outline")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 5) return false;
        var values: [4]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i], 4096) orelse return false);
        const color = number(args[4], 0xffffff) orelse return false;
        if (artifact_len + 13 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.outline);
        artifact_len += 1;
        for (values) |value| put16(value);
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "line")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 5) return false;
        var values: [4]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i], 4096) orelse return false);
        const color = number(args[4], 0xffffff) orelse return false;
        if (artifact_len + 13 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.line);
        artifact_len += 1;
        for (values) |value| put16(value);
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "circle")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 4) return false;
        const cx = number(args[0], 4096) orelse return false;
        const cy = number(args[1], 4096) orelse return false;
        const radius = number(args[2], 512) orelse return false;
        const color = number(args[3], 0xffffff) orelse return false;
        if (artifact_len + 11 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.circle);
        artifact_len += 1;
        put16(@intCast(cx));
        put16(@intCast(cy));
        put16(@intCast(radius));
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "rounded_rect")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 6) return false;
        var values: [5]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i], 4096) orelse return false);
        values[4] = @intCast(number(args[4], 128) orelse return false);
        const color = number(args[5], 0xffffff) orelse return false;
        if (artifact_len + 15 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.rounded_rect);
        artifact_len += 1;
        for (values) |value| put16(value);
        put32(color);
        return true;
    }
    if (std.mem.eql(u8, operation, "button")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 7) return false;
        const id = number(args[0], 255) orelse return false;
        var values: [4]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i + 1], 4096) orelse return false);
        if (values[2] == 0 or values[3] == 0) return false;
        const color = number(args[5], 0xffffff) orelse return false;
        const label = stringValue(args[6]) orelse return false;
        if (label.len == 0 or label.len > 80 or artifact_len + label.len + 16 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.button);
        artifact_len += 1;
        artifact[artifact_len] = @intCast(id);
        artifact_len += 1;
        for (values) |value| put16(value);
        put32(color);
        artifact[artifact_len] = @intCast(label.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..label.len], label);
        artifact_len += label.len;
        return true;
    }
    if (std.mem.eql(u8, operation, "text_field")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 6) return false;
        const id = number(args[0], 255) orelse return false;
        var values: [4]u16 = undefined;
        for (0..4) |i| values[i] = @intCast(number(args[i + 1], 4096) orelse return false);
        if (values[2] < 20 or values[3] < 12) return false;
        const placeholder = stringValue(args[5]) orelse return false;
        if (placeholder.len > 48 or artifact_len + placeholder.len + 12 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.text_field);
        artifact_len += 1;
        artifact[artifact_len] = @intCast(id);
        artifact_len += 1;
        for (values) |value| put16(value);
        artifact[artifact_len] = @intCast(placeholder.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..placeholder.len], placeholder);
        artifact_len += placeholder.len;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_notify") or std.mem.eql(u8, operation, "click_launch") or std.mem.eql(u8, operation, "click_copy")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const value = stringValue(args[1]) orelse return false;
        if (value.len == 0 or value.len > 120 or artifact_len + value.len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(if (std.mem.eql(u8, operation, "click_notify")) Op.click_notify else if (std.mem.eql(u8, operation, "click_launch")) Op.click_launch else Op.click_copy);
        artifact_len += 1;
        artifact[artifact_len] = @intCast(id);
        artifact[artifact_len + 1] = @intCast(value.len);
        artifact_len += 2;
        @memcpy(artifact[artifact_len..][0..value.len], value);
        artifact_len += value.len;
        compile_required_permissions |= if (std.mem.eql(u8, operation, "click_notify")) permission_notify else if (std.mem.eql(u8, operation, "click_launch")) permission_app_launch else permission_clipboard;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_theme")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const theme = stringValue(args[1]) orelse return false;
        if (!std.mem.eql(u8, theme, "light") and !std.mem.eql(u8, theme, "dark")) return false;
        if (artifact_len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_theme);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intFromBool(std.mem.eql(u8, theme, "dark"));
        artifact_len += 3;
        compile_required_permissions |= permission_theme;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_wallpaper_mode")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const mode = stringValue(args[1]) orelse return false;
        if (!std.mem.eql(u8, mode, "fill") and !std.mem.eql(u8, mode, "stretch")) return false;
        if (artifact_len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_wallpaper_mode);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intFromBool(std.mem.eql(u8, mode, "stretch"));
        artifact_len += 3;
        compile_required_permissions |= permission_theme;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_desktop_icon_size")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const size = number(args[1], 64) orelse return false;
        if (size != 32 and size != 44 and size != 56) return false;
        if (artifact_len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_desktop_icon_size);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(size);
        artifact_len += 3;
        compile_required_permissions |= permission_theme;
        return true;
    }
    const setting_op: ?Op = if (std.mem.eql(u8, operation, "click_dock_size")) .click_dock_size else if (std.mem.eql(u8, operation, "click_desktop_spacing")) .click_desktop_spacing else if (std.mem.eql(u8, operation, "click_clock_format")) .click_clock_format else if (std.mem.eql(u8, operation, "click_cursor_size")) .click_cursor_size else null;
    if (setting_op) |op| {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const value = number(args[1], 255) orelse return false;
        const valid = switch (op) {
            .click_dock_size => value == 80 or value == 100 or value == 120,
            .click_desktop_spacing, .click_clock_format => value <= 2 and (op != .click_clock_format or value <= 1),
            .click_cursor_size => value == 29 or value == 34 or value == 39,
            else => false,
        };
        if (!valid or artifact_len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(op);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(value);
        artifact_len += 3;
        compile_required_permissions |= permission_theme;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_file_write")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const id = number(args[0], 255) orelse return false;
        const filename = stringValue(args[1]) orelse return false;
        const contents = stringValue(args[2]) orelse return false;
        if (filename.len == 0 or filename.len > 63 or contents.len > 512 or artifact_len + filename.len + contents.len + 6 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_file_write);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(filename.len);
        artifact_len += 3;
        @memcpy(artifact[artifact_len..][0..filename.len], filename);
        artifact_len += filename.len;
        put16(@intCast(contents.len));
        @memcpy(artifact[artifact_len..][0..contents.len], contents);
        artifact_len += contents.len;
        compile_required_permissions |= permission_fs_write;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_file_delete")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const filename = stringValue(args[1]) orelse return false;
        if (filename.len == 0 or filename.len > 63 or artifact_len + filename.len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_file_delete);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(filename.len);
        artifact_len += 3;
        @memcpy(artifact[artifact_len..][0..filename.len], filename);
        artifact_len += filename.len;
        compile_required_permissions |= permission_fs_write;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_field_write")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const button_id = number(args[0], 255) orelse return false;
        const field_id = number(args[1], 255) orelse return false;
        const filename = stringValue(args[2]) orelse return false;
        if (filename.len == 0 or filename.len > 63 or artifact_len + filename.len + 4 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_field_write);
        artifact[artifact_len + 1] = @intCast(button_id);
        artifact[artifact_len + 2] = @intCast(field_id);
        artifact[artifact_len + 3] = @intCast(filename.len);
        artifact_len += 4;
        @memcpy(artifact[artifact_len..][0..filename.len], filename);
        artifact_len += filename.len;
        compile_required_permissions |= permission_fs_write;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_mkdir") or std.mem.eql(u8, operation, "click_chdir")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 2) return false;
        const id = number(args[0], 255) orelse return false;
        const name = stringValue(args[1]) orelse return false;
        if (name.len == 0 or name.len > 63 or artifact_len + name.len + 3 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(if (std.mem.eql(u8, operation, "click_mkdir")) Op.click_mkdir else Op.click_chdir);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(name.len);
        artifact_len += 3;
        @memcpy(artifact[artifact_len..][0..name.len], name);
        artifact_len += name.len;
        compile_required_permissions |= if (std.mem.eql(u8, operation, "click_mkdir")) permission_fs_write else permission_fs_read;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_rename")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const id = number(args[0], 255) orelse return false;
        const old_name = stringValue(args[1]) orelse return false;
        const new_name = stringValue(args[2]) orelse return false;
        if (old_name.len == 0 or old_name.len > 63 or new_name.len == 0 or new_name.len > 63 or artifact_len + old_name.len + new_name.len + 4 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_rename);
        artifact[artifact_len + 1] = @intCast(id);
        artifact[artifact_len + 2] = @intCast(old_name.len);
        artifact_len += 3;
        @memcpy(artifact[artifact_len..][0..old_name.len], old_name);
        artifact_len += old_name.len;
        artifact[artifact_len] = @intCast(new_name.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..new_name.len], new_name);
        artifact_len += new_name.len;
        compile_required_permissions |= permission_fs_write;
        return true;
    }
    if (std.mem.eql(u8, operation, "click_fields_write")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 3) return false;
        const button_id = number(args[0], 255) orelse return false;
        const name_field_id = number(args[1], 255) orelse return false;
        const content_field_id = number(args[2], 255) orelse return false;
        if (name_field_id == content_field_id or artifact_len + 4 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.click_fields_write);
        artifact[artifact_len + 1] = @intCast(button_id);
        artifact[artifact_len + 2] = @intCast(name_field_id);
        artifact[artifact_len + 3] = @intCast(content_field_id);
        artifact_len += 4;
        compile_required_permissions |= permission_fs_write;
        return true;
    }
    if (std.mem.eql(u8, operation, "memory_info")) return emitSystemCall(line, method, .memory_info, &args);
    if (std.mem.eql(u8, operation, "device_info")) return emitSystemCall(line, method, .device_info, &args);
    if (std.mem.eql(u8, operation, "account_info")) return emitSystemCall(line, method, .account_info, &args);
    if (std.mem.eql(u8, operation, "sys_info")) return emitSystemCall(line, method, .system_info, &args);
    if (std.mem.eql(u8, operation, "network_info")) return emitSystemCall(line, method, .network_info, &args);
    if (std.mem.eql(u8, operation, "clock")) return emitSystemCall(line, method, .clock, &args);
    if (std.mem.eql(u8, operation, "file_list")) return emitSystemCall(line, method, .file_list, &args);
    if (std.mem.eql(u8, operation, "file_text")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 4) return false;
        const x = number(args[0], 4096) orelse return false;
        const y = number(args[1], 4096) orelse return false;
        const color = number(args[2], 0xffffff) orelse return false;
        const name = stringValue(args[3]) orelse return false;
        if (name.len == 0 or name.len > 63 or artifact_len + name.len + 10 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.file_text);
        artifact_len += 1;
        put16(@intCast(x));
        put16(@intCast(y));
        put32(color);
        artifact[artifact_len] = @intCast(name.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..name.len], name);
        artifact_len += name.len;
        compile_required_permissions |= permission_fs_read;
        return true;
    }
    if (std.mem.eql(u8, operation, "text")) {
        const count = arguments(line, method, &args) orelse return false;
        if (count != 4) return false;
        const x = number(args[0], 4096) orelse return false;
        const y = number(args[1], 4096) orelse return false;
        const color = number(args[2], 0xffffff) orelse return false;
        const content = stringValue(args[3]) orelse return false;
        if (content.len > 120 or artifact_len + content.len + 10 > artifact.len) return false;
        artifact[artifact_len] = @intFromEnum(Op.text);
        artifact_len += 1;
        put16(@intCast(x));
        put16(@intCast(y));
        put32(color);
        artifact[artifact_len] = @intCast(content.len);
        artifact_len += 1;
        @memcpy(artifact[artifact_len..][0..content.len], content);
        artifact_len += content.len;
        return true;
    }
    return false;
}

/// Compile AetherLang source to a compact, versioned .ath bytecode app.
pub fn compile(source: []const u8) bool {
    active_task_pid = null;
    resetFileCache();
    resetDeclarations();
    artifact = @splat(0);
    package_meta = .{};
    compile_required_permissions = 0;
    compile_error_line = 0;
    const expanded = expandSource(source) orelse {
        setCompileError(0, "repeat expansion exceeds the bounded source limit");
        artifact_len = 0;
        return false;
    };

    var declarations = std.mem.splitScalar(u8, expanded, '\n');
    var line_number: usize = 0;
    while (declarations.next()) |raw_line| {
        line_number += 1;
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (collectDeclaration(trimmed, "") == .invalid) {
            setCompileError(line_number, "invalid const or import");
            artifact_len = 0;
            return false;
        }
    }

    var variable_lines = std.mem.splitScalar(u8, expanded, '\n');
    line_number = 0;
    while (variable_lines.next()) |raw_line| {
        line_number += 1;
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "var ") and !addMutable(trimmed)) {
            setCompileError(line_number, "invalid or duplicate app state variable");
            artifact_len = 0;
            return false;
        }
    }

    var metadata = std.mem.splitScalar(u8, expanded, '\n');
    line_number = 0;
    while (metadata.next()) |raw_line| {
        line_number += 1;
        if (packageDirective(raw_line) == .invalid) {
            setCompileError(line_number, "invalid app metadata");
            artifact_len = 0;
            return false;
        }
    }
    if (package_meta.name_len == 0) {
        const fallback = "Aether App";
        @memcpy(package_meta.name[0..fallback.len], fallback);
        package_meta.name_len = fallback.len;
    }
    artifact_len = package_header_v2;
    artifact[0..3].* = .{ 'A', 'T', 'H' };
    artifact[3] = format_version;

    var instructions: u16 = 0;
    for (mutables[0..mutable_count], 0..) |item, slot| {
        if (artifact_len + 7 > artifact.len) {
            setCompileError(0, "compiled app exceeds the 4 KiB package limit");
            artifact_len = 0;
            return false;
        }
        artifact[artifact_len] = @intFromEnum(Op.state_init);
        artifact[artifact_len + 1] = @intCast(slot);
        artifact_len += 2;
        put32(item.initial);
        instructions += 1;
    }
    var branch_patch: [16]usize = undefined;
    var branch_body_start: [16]u16 = undefined;
    var branch_depth: usize = 0;
    var lines = std.mem.splitScalar(u8, expanded, '\n');
    line_number = 0;
    while (lines.next()) |line| {
        line_number += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "const ") or std.mem.startsWith(u8, trimmed, "pub const ") or std.mem.startsWith(u8, trimmed, "var ")) continue;
        if (std.mem.startsWith(u8, trimmed, "if ") and std.mem.endsWith(u8, trimmed, "{")) {
            if (branch_depth == branch_patch.len) {
                setCompileError(line_number, "conditional nesting is limited to 16");
                artifact_len = 0;
                return false;
            }
            const condition = std.mem.trim(u8, trimmed[3 .. trimmed.len - 1], " \t");
            const equality = std.mem.indexOf(u8, condition, "==");
            const inequality = std.mem.indexOf(u8, condition, "!=");
            const operator = equality orelse inequality orelse {
                setCompileError(line_number, "condition must compare a state variable with == or !=");
                artifact_len = 0;
                return false;
            };
            const left = std.mem.trim(u8, condition[0..operator], " \t");
            const right = std.mem.trim(u8, condition[operator + 2 ..], " \t");
            const slot = variableSlot(left) orelse {
                setCompileError(line_number, "condition uses an unknown state variable");
                artifact_len = 0;
                return false;
            };
            const expected = number(right, std.math.maxInt(u32)) orelse {
                setCompileError(line_number, "condition value must be an integer");
                artifact_len = 0;
                return false;
            };
            if (artifact_len + 8 > artifact.len) {
                setCompileError(line_number, "compiled app exceeds the 4 KiB package limit");
                artifact_len = 0;
                return false;
            }
            artifact[artifact_len] = @intFromEnum(Op.branch_state);
            artifact[artifact_len + 1] = slot;
            artifact[artifact_len + 2] = @intFromBool(inequality != null);
            artifact_len += 3;
            put32(expected);
            branch_patch[branch_depth] = artifact_len;
            branch_body_start[branch_depth] = instructions + 1;
            artifact[artifact_len] = 0;
            artifact_len += 1;
            branch_depth += 1;
            instructions += 1;
            continue;
        }
        if (std.mem.eql(u8, trimmed, "}")) {
            if (branch_depth != 0) {
                branch_depth -= 1;
                const skipped = instructions - branch_body_start[branch_depth];
                if (skipped > 255) {
                    setCompileError(line_number, "conditional body exceeds 255 SDK instructions");
                    artifact_len = 0;
                    return false;
                }
                artifact[branch_patch[branch_depth]] = @intCast(skipped);
            }
            continue;
        }
        if (trimmed.len == 0 or trimmed[trimmed.len - 1] == '{' or trimmed[trimmed.len - 1] == ';' or trimmed[0] == '}') {
            if (trimmed.len == 0 or trimmed[0] == '}' or std.mem.startsWith(u8, trimmed, "app ") or std.mem.startsWith(u8, trimmed, "version ") or std.mem.startsWith(u8, trimmed, "icon ") or std.mem.startsWith(u8, trimmed, "permissions ") or std.mem.startsWith(u8, trimmed, "background ") or std.mem.startsWith(u8, trimmed, "window ") or std.mem.startsWith(u8, trimmed, "redraw ") or std.mem.startsWith(u8, trimmed, "fn ")) continue;
            if (!emitLine(trimmed)) {
                setCompileError(line_number, "check SDK call name and arguments");
                artifact_len = 0;
                return false;
            }
        } else if (!emitLine(trimmed)) {
            setCompileError(line_number, "unknown AetherLang statement");
            artifact_len = 0;
            return false;
        }
        if (trimmed.len != 0 and trimmed[0] != '/' and trimmed[0] != '}' and trimmed[0] != '{' and !std.mem.startsWith(u8, trimmed, "app ") and !std.mem.startsWith(u8, trimmed, "version ") and !std.mem.startsWith(u8, trimmed, "icon ") and !std.mem.startsWith(u8, trimmed, "permissions ") and !std.mem.startsWith(u8, trimmed, "background ") and !std.mem.startsWith(u8, trimmed, "window ") and !std.mem.startsWith(u8, trimmed, "redraw ") and !std.mem.startsWith(u8, trimmed, "fn ")) instructions += 1;
    }
    if (branch_depth != 0) {
        setCompileError(line_number, "conditional block is missing a closing brace");
        artifact_len = 0;
        return false;
    }
    if (instructions == 0 or instructions > 255) {
        setCompileError(line_number, "app needs 1 to 255 SDK calls");
        artifact_len = 0;
        return false;
    }
    package_meta.permissions |= compile_required_permissions;
    write16At(&artifact, 4, @intCast(artifact_len - package_header_v2));
    artifact[6] = @intCast(instructions);
    artifact[7] = package_meta.name_len;
    @memcpy(artifact[8..40], &package_meta.name);
    @memcpy(artifact[40..43], &package_meta.version);
    write32At(&artifact, 43, package_meta.icon_color);
    write32At(&artifact, 47, package_meta.permissions);
    write16At(&artifact, 51, package_meta.window_width);
    write16At(&artifact, 53, package_meta.window_height);
    artifact[55] = package_meta.api;
    artifact[56] = @intFromBool(package_meta.redraw_on_event);
    preview_enabled = false;
    setStatus("Build successful: .ath app is ready");
    return true;
}

const ImageLayout = struct { package: PackageInfo, code_start: usize, instruction_count: usize };

fn instructionEnd(image: []const u8, pos: usize, end: usize) ?usize {
    if (pos >= end) return null;
    const op = image[pos];
    const body = pos + 1;
    const body_size: usize = switch (op) {
        1 => 4,
        2, 4, 6 => 12,
        3, 11 => blk: {
            if (body + 9 > end) return null;
            const length: usize = image[body + 8];
            if ((op == 11 and (length == 0 or length > 63)) or (op == 3 and length > 120)) return null;
            break :blk 9 + length;
        },
        5 => 10,
        7...10, 13...15 => 8,
        12 => 14,
        16 => blk: {
            if (body + 14 > end) return null;
            const length: usize = image[body + 13];
            if (length == 0 or length > 80) return null;
            break :blk 14 + length;
        },
        17, 18, 21 => blk: {
            if (body + 2 > end) return null;
            const length: usize = image[body + 1];
            if (length == 0 or length > 120) return null;
            break :blk 2 + length;
        },
        19 => blk: {
            if (body + 3 > end) return null;
            const name_len: usize = image[body + 1];
            if (name_len == 0 or name_len > 63 or body + 3 + name_len > end) return null;
            const data_len: usize = get16(image, body + 2 + name_len);
            if (data_len > 512) return null;
            break :blk 4 + name_len + data_len;
        },
        20 => blk: {
            if (body + 10 > end) return null;
            const length: usize = image[body + 9];
            if (length > 48) return null;
            break :blk 10 + length;
        },
        22 => 2,
        23 => blk: {
            if (body + 2 > end) return null;
            const length: usize = image[body + 1];
            if (length == 0 or length > 63) return null;
            break :blk 2 + length;
        },
        24 => blk: {
            if (body + 3 > end) return null;
            const length: usize = image[body + 2];
            if (length == 0 or length > 63) return null;
            break :blk 3 + length;
        },
        25 => blk: {
            if (body + 5 > end) return null;
            const interval_ms = get32(image, body);
            const length: usize = image[body + 4];
            if (interval_ms < 1000 or interval_ms > 86_400_000 or length == 0 or length > 120) return null;
            break :blk 5 + length;
        },
        26, 28 => blk: {
            if (body + 2 > end) return null;
            const length: usize = image[body + 1];
            if (length == 0 or length > 63) return null;
            break :blk 2 + length;
        },
        27 => blk: {
            if (body + 3 > end) return null;
            const old_len: usize = image[body + 1];
            if (old_len == 0 or old_len > 63 or body + 2 + old_len >= end) return null;
            const new_len: usize = image[body + 2 + old_len];
            if (new_len == 0 or new_len > 63) return null;
            break :blk 3 + old_len + new_len;
        },
        29 => 3,
        30 => 9,
        31, 32 => 6,
        33 => 5,
        34 => 7,
        35 => 10,
        36 => 9,
        37...42 => 2,
        else => return null,
    };
    if (body + body_size > end) return null;
    return body + body_size;
}

fn imageLayout(image: []const u8) ?ImageLayout {
    if (image.len < 5 or image.len > max_artifact or !std.mem.eql(u8, image[0..3], "ATH")) return null;
    var package = PackageInfo{};
    var code_start: usize = 5;
    var instruction_count: usize = 0;
    var code_end = image.len;
    if (image[3] == 1) {
        instruction_count = image[4];
    } else if (image[3] == format_version) {
        if (image.len < package_header_v2) return null;
        const code_length = get16(image, 4);
        instruction_count = image[6];
        const name_len: usize = image[7];
        if (name_len == 0 or name_len > package.name.len or image[55] == 0 or image[55] > api_version or image[56] > 1) return null;
        package.name_len = @intCast(name_len);
        @memcpy(package.name[0..name_len], image[8 .. 8 + name_len]);
        @memcpy(&package.version, image[40..43]);
        package.icon_color = get32(image, 43);
        package.permissions = get32(image, 47);
        package.window_width = get16(image, 51);
        package.window_height = get16(image, 53);
        package.api = image[55];
        package.redraw_on_event = image[56] != 0;
        if (package.window_width < 240 or package.window_height < 160 or package.window_width > 4096 or package.window_height > 4096 or package.permissions & ~@as(u32, 0x7f) != 0) return null;
        code_start = package_header_v2;
        code_end = code_start + code_length;
        if (code_end != image.len) return null;
    } else return null;
    if (instruction_count == 0 or code_start > code_end) return null;
    var pos = code_start;
    var required_permissions: u32 = 0;
    for (0..instruction_count, 0..) |_, instruction_index| {
        if (pos >= code_end) return null;
        const op = image[pos];
        const next = instructionEnd(image, pos, code_end) orelse return null;
        if (image[3] == 1 and op == @intFromEnum(Op.timer_notify)) return null;
        const package_api: u8 = if (image[3] == 1) 1 else package.api;
        if (package_api < 2 and op >= @intFromEnum(Op.click_mkdir)) return null;
        if (package_api < 3 and op >= @intFromEnum(Op.state_number)) return null;
        if (op == 10 or op == 11) required_permissions |= permission_fs_read;
        if (op == 17) required_permissions |= permission_notify;
        if (op == 18) required_permissions |= permission_app_launch;
        if (op == 19 or op == 23 or op == 24 or op == 26 or op == 27 or op == 29) required_permissions |= permission_fs_write;
        if (op == 28) required_permissions |= permission_fs_read;
        if (op == 21) required_permissions |= permission_clipboard;
        if (op == 22) required_permissions |= permission_theme;
        if (op >= @intFromEnum(Op.click_wallpaper_mode) and op <= @intFromEnum(Op.click_cursor_size)) required_permissions |= permission_theme;
        if (op == @intFromEnum(Op.click_wallpaper_mode) and image[pos + 2] > 1) return null;
        if (op == @intFromEnum(Op.click_desktop_icon_size) and image[pos + 2] != 32 and image[pos + 2] != 44 and image[pos + 2] != 56) return null;
        if (op == @intFromEnum(Op.click_dock_size) and image[pos + 2] != 80 and image[pos + 2] != 100 and image[pos + 2] != 120) return null;
        if (op == @intFromEnum(Op.click_desktop_spacing) and image[pos + 2] > 2) return null;
        if (op == @intFromEnum(Op.click_clock_format) and image[pos + 2] > 1) return null;
        if (op == @intFromEnum(Op.click_cursor_size) and image[pos + 2] != 29 and image[pos + 2] != 34 and image[pos + 2] != 39) return null;
        if (op == 25) required_permissions |= permission_background | permission_notify;
        if (op == @intFromEnum(Op.timer_state_add)) required_permissions |= permission_background;
        if (op == @intFromEnum(Op.branch_state)) {
            if (image[pos + 1] >= mutable_capacity or image[pos + 2] > 1) return null;
            const skip = image[pos + 7];
            if (@as(usize, skip) > instruction_count - instruction_index - 1) return null;
        }
        if (op == @intFromEnum(Op.state_init) and image[pos + 1] >= mutable_capacity) return null;
        if ((op == @intFromEnum(Op.state_set_click) or op == @intFromEnum(Op.state_add_click)) and image[pos + 2] >= mutable_capacity) return null;
        if (op == @intFromEnum(Op.key_state) and (image[pos + 5] >= mutable_capacity or image[pos + 6] > 1 or image[pos + 4] & ~image[pos + 3] != 0)) return null;
        if (op == @intFromEnum(Op.timer_state_add) and image[pos + 5] >= mutable_capacity) return null;
        pos = next;
    }
    if (pos != code_end) return null;
    if (image[3] == format_version and package.permissions & required_permissions != required_permissions) return null;
    return .{ .package = package, .code_start = code_start, .instruction_count = instruction_count };
}

pub fn inspectPackage(image: []const u8) ?PackageInfo {
    const layout = imageLayout(image) orelse return null;
    return layout.package;
}

/// Activate an .ath file from storage. Runtime drawing is memory-safe and bounded.
pub fn activateArtifact(length: usize) bool {
    if (length > artifact.len or imageLayout(artifact[0..length]) == null) {
        preview_enabled = false;
        setStatus("Invalid or unsupported .ath application");
        return false;
    }
    resetFileCache();
    active_task_pid = null;
    artifact_len = length;
    preview_enabled = true;
    setStatus("");
    return true;
}

/// Create an independent managed AetherLang app task with its own bytecode image.
pub fn startTask(name: []const u8, image: []const u8) ?u32 {
    const layout = imageLayout(image) orelse return null;
    const slot = for (app_tasks, 0..) |task, index| {
        if (!task.active) break index;
    } else return null;
    const pid = next_task_pid;
    next_task_pid +%= 1;
    if (next_task_pid < 1000) next_task_pid = 1000;
    var task = AppTask{ .active = true, .pid = pid, .package = layout.package, .artifact_len = image.len };
    task.cwd = state.fs_current_directory;
    task.cwd_stack[0] = task.cwd;
    if (task.package.name_len == 0) {
        task.package.name_len = @intCast(@min(name.len, task.package.name.len));
        @memcpy(task.package.name[0..task.package.name_len], name[0..task.package.name_len]);
    }
    @memcpy(task.artifact[0..image.len], image);
    var pos = layout.code_start;
    var timer_slot: usize = 0;
    while (pos < image.len) {
        const op = image[pos];
        const next = instructionEnd(image, pos, image.len) orelse return null;
        if (op == @intFromEnum(Op.state_init)) {
            const body = pos + 1;
            const state_slot = image[body];
            if (state_slot >= task.variables.len) return null;
            task.variables[state_slot] = get32(image, body + 1);
        } else if (op == @intFromEnum(Op.timer_notify) or op == @intFromEnum(Op.timer_state_add)) {
            if (timer_slot == max_task_timers) return null;
            const body = pos + 1;
            const interval_ms = get32(image, body);
            const interval_ticks = @max(@as(u64, 1), (@as(u64, interval_ms) * 100 + 999) / 1000);
            task.timers[timer_slot].active = true;
            task.timers[timer_slot].interval_ticks = interval_ticks;
            task.timers[timer_slot].next_tick = state.uptime() + interval_ticks;
            if (op == @intFromEnum(Op.timer_notify)) {
                const message_len: usize = image[body + 4];
                task.timers[timer_slot].kind = .notify;
                task.timers[timer_slot].message_len = @intCast(message_len);
                @memcpy(task.timers[timer_slot].message[0..message_len], image[body + 5 .. body + 5 + message_len]);
            } else {
                task.timers[timer_slot].kind = .add_state;
                task.timers[timer_slot].state_slot = image[body + 4];
                task.timers[timer_slot].state_delta = get32(image, body + 5);
            }
            task.timer_count += 1;
            timer_slot += 1;
        }
        pos = next;
    }
    app_tasks[slot] = task;
    return pid;
}

pub fn taskInfo(index: usize) ?TaskInfo {
    if (index >= app_tasks.len or !app_tasks[index].active) return null;
    const task = app_tasks[index];
    return .{ .pid = task.pid, .package = task.package, .paused = task.paused, .background = task.timer_count != 0 };
}

pub fn taskInfoByPid(pid: u32) ?TaskInfo {
    for (app_tasks) |task| if (task.active and task.pid == pid) return .{ .pid = task.pid, .package = task.package, .paused = task.paused, .background = task.timer_count != 0 };
    return null;
}

pub fn taskCount() usize {
    var count: usize = 0;
    for (app_tasks) |task| if (task.active) { count += 1; };
    return count;
}

pub fn terminateTask(pid: u32) bool {
    for (&app_tasks) |*task| if (task.active and task.pid == pid) {
        task.active = false;
        task.artifact_len = 0;
        task.timers = @splat(.{});
        task.timer_count = 0;
        if (active_task_pid == pid) active_task_pid = null;
        return true;
    };
    return false;
}

pub fn setTaskPaused(pid: u32, paused: bool) bool {
    for (&app_tasks) |*task| if (task.active and task.pid == pid) {
        if (task.paused and !paused) {
            const now = state.uptime();
            for (task.timers[0..task.timer_count]) |*timer| timer.next_tick = now + timer.interval_ticks;
        }
        task.paused = paused;
        return true;
    };
    return false;
}

/// Run bounded periodic notifications for active background tasks.
pub fn pollBackgroundTasks() bool {
    var has_timers = false;
    for (app_tasks) |task| if (task.active and !task.paused and task.timer_count != 0) { has_timers = true; break; };
    if (!has_timers) return false;
    background_tick = state.uptime();
    background_fired = @splat(@splat(false));
    smp.runIndependent(app_tasks.len, updateBackgroundTask);
    var fired = false;
    for (&app_tasks, 0..) |*task, task_index| {
        for (task.timers[0..task.timer_count], 0..) |*timer, timer_index| {
            if (!background_fired[task_index][timer_index]) continue;
            if (timer.kind == .notify) notifications.show(timer.message[0..timer.message_len]);
            fired = true;
        }
    }
    return fired;
}

fn updateBackgroundTask(task_index: usize) void {
    const task = &app_tasks[task_index];
    if (!task.active or task.paused or task.timer_count == 0) return;
    for (task.timers[0..task.timer_count], 0..) |*timer, timer_index| {
        if (!timer.active or background_tick < timer.next_tick) continue;
        timer.next_tick = background_tick + timer.interval_ticks;
        if (timer.kind == .add_state and timer.state_slot < task.variables.len)
            task.variables[timer.state_slot] +|= timer.state_delta;
        background_fired[task_index][timer_index] = true;
    }
}

pub fn drawTask(pid: u32, x: u64, y: u64, width: u64, height: u64) bool {
    for (&app_tasks) |*task| if (task.active and task.pid == pid) {
        if (active_task_pid != pid) {
            artifact = task.artifact;
            artifact_len = task.artifact_len;
            preview_enabled = true;
            active_task_pid = pid;
            resetFileCache();
        }
        task.button_count = 0;
        task.field_count = 0;
        const saved_directory = state.fs_current_directory;
        state.fs_current_directory = task.cwd;
        drawPreview(x, y, width, height);
        task.cwd = state.fs_current_directory;
        state.fs_current_directory = saved_directory;
        return true;
    };
    return false;
}

pub fn dispatchMouse(pid: u32, x: u16, y: u16) ?RuntimeAction {
    var task: ?*AppTask = null;
    for (&app_tasks) |*candidate| if (candidate.active and candidate.pid == pid) {
        task = candidate;
        break;
    };
    const app = task orelse return null;
    for (app.fields) |field| if (field.active and @as(u32, x) >= field.x and @as(u32, y) >= field.y and @as(u32, x) < @as(u32, field.x) + field.w and @as(u32, y) < @as(u32, field.y) + field.h) {
        app.focused_field = field.id;
        return .none;
    };
    app.focused_field = null;
    for (app.buttons[0..app.button_count]) |button| {
        if (@as(u32, x) >= button.x and @as(u32, y) >= button.y and @as(u32, x) < @as(u32, button.x) + button.w and @as(u32, y) < @as(u32, button.y) + button.h)
            return dispatchButton(app, button.id);
    }
    return null;
}

pub fn dispatchKey(pid: u32, ascii: u8, scan: u8) bool {
    var task: ?*AppTask = null;
    for (&app_tasks) |*candidate| if (candidate.active and candidate.pid == pid) {
        task = candidate;
        break;
    };
    const app = task orelse return false;
    const focused_id = app.focused_field orelse return false;
    for (&app.fields) |*field| if (field.active and field.id == focused_id) {
        if (scan == 0x01) {
            app.focused_field = null;
            return true;
        }
        if (scan == 0x0e) {
            if (field.value_len != 0) {
                field.value_len -= 1;
                field.value[field.value_len] = 0;
            }
            return true;
        }
        if (scan == 0x1c) return true;
        if (ascii >= 32 and ascii < 127 and field.value_len < field.value.len) {
            field.value[field.value_len] = ascii;
            field.value_len += 1;
            return true;
        }
        return ascii != 0;
    };
    return false;
}

/// Dispatch a full PS/2-style key event to app state handlers. `flags` carries
/// modifiers and key-up/extended information; system-reserved shortcuts are
/// still handled by the desktop before application actions are dispatched.
pub fn dispatchKeyEvent(pid: u32, scan: u8, flags: u8) bool {
    var task: ?*AppTask = null;
    for (&app_tasks) |*candidate| if (candidate.active and candidate.pid == pid) {
        task = candidate;
        break;
    };
    const app = task orelse return false;
    const layout = imageLayout(app.artifact[0..app.artifact_len]) orelse return false;
    var pos = layout.code_start;
    var remaining = layout.instruction_count;
    var changed = false;
    while (remaining != 0 and pos < app.artifact_len) : (remaining -= 1) {
        const op = app.artifact[pos];
        const next = instructionEnd(app.artifact[0..app.artifact_len], pos, app.artifact_len) orelse return changed;
        if (op == @intFromEnum(Op.key_state)) {
            const body = pos + 1;
            const scan_value = app.artifact[body];
            const scan_mask = app.artifact[body + 1];
            const flag_mask = app.artifact[body + 2];
            const flag_value = app.artifact[body + 3];
            const slot = app.artifact[body + 4];
            const action = app.artifact[body + 5];
            const value = get32(app.artifact[0..app.artifact_len], body + 6);
            if (slot < app.variables.len and scan & scan_mask == scan_value & scan_mask and flags & flag_mask == flag_value) {
                if (action == 0) app.variables[slot] = value else app.variables[slot] +|= value;
                changed = true;
            }
        }
        pos = next;
    }
    return changed;
}

fn hasPermission(task: *const AppTask, permission: u32) bool {
    if (task.package.permissions & permission == permission) return true;
    notifications.show("App is missing the required permission");
    return false;
}

fn validLeafName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| if (ch == '/' or ch == '\\' or ch == 0) return false;
    return true;
}

fn dispatchButton(task: *AppTask, id: u8) RuntimeAction {
    const layout = imageLayout(task.artifact[0..task.artifact_len]) orelse return .none;
    var pos = layout.code_start;
    while (pos < task.artifact_len) {
        const op = task.artifact[pos];
        const next = instructionEnd(task.artifact[0..task.artifact_len], pos, task.artifact_len) orelse return .none;
        const body = pos + 1;
        if (op == @intFromEnum(Op.click_notify) or op == @intFromEnum(Op.click_launch) or op == @intFromEnum(Op.click_copy)) {
            const event_id = task.artifact[body];
            const length: usize = task.artifact[body + 1];
            const value = task.artifact[body + 2 .. body + 2 + length];
            if (event_id == id) {
                if (op == @intFromEnum(Op.click_notify)) {
                    if (hasPermission(task, permission_notify)) notifications.show(value);
                } else if (op == @intFromEnum(Op.click_copy)) {
                    if (hasPermission(task, permission_clipboard)) {
                        state.clipboard = @splat(0);
                        state.clipboard_len = @min(value.len, state.clipboard.len);
                        @memcpy(state.clipboard[0..state.clipboard_len], value[0..state.clipboard_len]);
                        clipboard_history.record(state.clipboard[0..state.clipboard_len]);
                        notifications.show("Copied to clipboard");
                    }
                } else if (hasPermission(task, permission_app_launch)) return .{ .launch = value };
            }
        } else if (op == @intFromEnum(Op.click_theme) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) state.dark_theme = task.artifact[body + 1] != 0;
        } else if (op == @intFromEnum(Op.click_wallpaper_mode) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) _ = bmp.setWallpaperMode(task.artifact[body + 1]);
        } else if (op == @intFromEnum(Op.click_desktop_icon_size) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) state.desktop_icon_size = task.artifact[body + 1];
        } else if (op == @intFromEnum(Op.click_dock_size) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) state.dock_scale_percent = task.artifact[body + 1];
        } else if (op == @intFromEnum(Op.click_desktop_spacing) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) state.desktop_spacing = task.artifact[body + 1];
        } else if (op == @intFromEnum(Op.click_clock_format) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) rtc.setClock24Hour(task.artifact[body + 1] != 0);
        } else if (op == @intFromEnum(Op.click_cursor_size) and task.artifact[body] == id) {
            if (hasPermission(task, permission_theme)) state.cursor_size = task.artifact[body + 1];
        } else if ((op == @intFromEnum(Op.state_set_click) or op == @intFromEnum(Op.state_add_click)) and task.artifact[body] == id) {
            const slot = task.artifact[body + 1];
            const value = get32(task.artifact[0..task.artifact_len], body + 2);
            if (slot < task.variables.len) {
                if (op == @intFromEnum(Op.state_set_click)) task.variables[slot] = value else task.variables[slot] +|= value;
            }
        } else if (op == @intFromEnum(Op.click_file_write) and task.artifact[body] == id) {
            if (hasPermission(task, permission_fs_write)) {
                const name_len: usize = task.artifact[body + 1];
                const name = task.artifact[body + 2 .. body + 2 + name_len];
                const length_pos = body + 2 + name_len;
                const data_len: usize = get16(&task.artifact, length_pos);
                const data = task.artifact[length_pos + 2 .. length_pos + 2 + data_len];
                if (state.fs_mounted and validLeafName(name) and fat32.writeFileAt(task.cwd, name, data)) notifications.show("File saved") else notifications.show("Could not create file");
            }
        } else if (op == @intFromEnum(Op.click_file_delete) and task.artifact[body] == id) {
            if (hasPermission(task, permission_fs_write)) {
                const name_len: usize = task.artifact[body + 1];
                const name = task.artifact[body + 2 .. body + 2 + name_len];
                if (state.fs_mounted and validLeafName(name) and fat32.deleteEntryAt(task.cwd, name)) notifications.show("File deleted") else notifications.show("Could not delete file");
            }
        } else if (op == @intFromEnum(Op.click_field_write) and task.artifact[body] == id) {
            if (hasPermission(task, permission_fs_write)) {
                const field_id = task.artifact[body + 1];
                const name_len: usize = task.artifact[body + 2];
                const name = task.artifact[body + 3 .. body + 3 + name_len];
                for (task.fields) |field| if (field.active and field.id == field_id) {
                    if (state.fs_mounted and validLeafName(name) and fat32.writeFileAt(task.cwd, name, field.value[0..field.value_len])) notifications.show("File saved") else notifications.show("Could not save file");
                    break;
                };
            }
        } else if (op == @intFromEnum(Op.click_mkdir) and task.artifact[body] == id) {
            const name_len: usize = task.artifact[body + 1];
            const name = task.artifact[body + 2 .. body + 2 + name_len];
            if (hasPermission(task, permission_fs_write)) {
                if (state.fs_mounted and validLeafName(name) and fat32.makeDirectory(task.cwd, name)) notifications.show("Folder created") else notifications.show("Could not create folder");
            }
        } else if (op == @intFromEnum(Op.click_rename) and task.artifact[body] == id) {
            const old_len: usize = task.artifact[body + 1];
            const old_name = task.artifact[body + 2 .. body + 2 + old_len];
            const new_len_pos = body + 2 + old_len;
            const new_len: usize = task.artifact[new_len_pos];
            const new_name = task.artifact[new_len_pos + 1 .. new_len_pos + 1 + new_len];
            if (hasPermission(task, permission_fs_write)) {
                if (state.fs_mounted and validLeafName(old_name) and validLeafName(new_name) and fat32.renameAt(task.cwd, old_name, new_name)) notifications.show("Entry renamed") else notifications.show("Could not rename entry");
            }
        } else if (op == @intFromEnum(Op.click_chdir) and task.artifact[body] == id) {
            const name_len: usize = task.artifact[body + 1];
            const name = task.artifact[body + 2 .. body + 2 + name_len];
            if (hasPermission(task, permission_fs_read)) {
                if (std.mem.eql(u8, name, "..")) {
                    if (task.cwd_depth != 0) {
                        task.cwd_depth -= 1;
                        task.cwd = task.cwd_stack[task.cwd_depth];
                    }
                } else if (state.fs_mounted and validLeafName(name)) {
                    if (fat32.changeDirectory(task.cwd, name)) |next_cwd| {
                        if (@as(usize, task.cwd_depth) < task.cwd_stack.len - 1) {
                            task.cwd_stack[task.cwd_depth] = task.cwd;
                            task.cwd_depth += 1;
                            task.cwd = next_cwd;
                        } else notifications.show("Directory nesting limit reached");
                    } else notifications.show("Directory not found");
                }
            }
        } else if (op == @intFromEnum(Op.click_fields_write) and task.artifact[body] == id) {
            const name_field_id = task.artifact[body + 1];
            const content_field_id = task.artifact[body + 2];
            var filename: ?[]const u8 = null;
            var contents: ?[]const u8 = null;
            for (task.fields) |field| if (field.active) {
                if (field.id == name_field_id) filename = field.value[0..field.value_len];
                if (field.id == content_field_id) contents = field.value[0..field.value_len];
            };
            if (hasPermission(task, permission_fs_write)) {
                if (state.fs_mounted and filename != null and contents != null and validLeafName(filename.?) and fat32.writeFileAt(task.cwd, filename.?, contents.?)) notifications.show("File saved") else notifications.show("Enter a valid name and text");
            }
        }
        pos = next;
    }
    return .none;
}

fn resetFileCache() void {
    file_cache = @splat(0);
    file_cache_name = @splat(0);
    file_cache_name_len = 0;
    file_cache_directory = 0;
    file_cache_attempted = false;
    file_cache_found = false;
    file_cache_len = 0;
}

fn get16(data: []const u8, offset: usize) u16 {
    return @as(u16, data[offset]) | (@as(u16, data[offset + 1]) << 8);
}

fn get32(data: []const u8, offset: usize) u32 {
    return @as(u32, data[offset]) | (@as(u32, data[offset + 1]) << 8) | (@as(u32, data[offset + 2]) << 16) | (@as(u32, data[offset + 3]) << 24);
}

/// Run the validated drawing bytecode into a bounded preview rectangle.
pub fn drawPreview(x: u64, y: u64, width: u64, height: u64) void {
    if (!preview_enabled) return;
    const layout = imageLayout(artifact[0..artifact_len]) orelse return;
    canvas.fillRect(x, y, width, height, themedSurface(0xffffff));
    var pos = layout.code_start;
    var remaining = layout.instruction_count;
    while (remaining != 0 and pos < artifact_len) : (remaining -= 1) {
        const op = artifact[pos];
        pos += 1;
        switch (op) {
            @intFromEnum(Op.state_init) => pos += 5,
            @intFromEnum(Op.branch_state) => {
                if (pos + 7 > artifact_len) return;
                const slot = artifact[pos];
                const unequal = artifact[pos + 1] != 0;
                const expected = get32(&artifact, pos + 2);
                const skip: usize = artifact[pos + 6];
                pos += 7;
                const actual = stateValue(slot);
                const matches = if (unequal) actual != expected else actual == expected;
                if (!matches) {
                    var skipped = skip;
                    while (skipped != 0) : (skipped -= 1) {
                        const next = instructionEnd(&artifact, pos, artifact_len) orelse return;
                        pos = next;
                        remaining -= 1;
                    }
                }
            },
            @intFromEnum(Op.state_number) => {
                if (pos + 9 > artifact_len) return;
                const tx = get16(&artifact, pos);
                const ty = get16(&artifact, pos + 2);
                const color = themedText(get32(&artifact, pos + 4));
                const slot = artifact[pos + 8];
                drawNumber(x, y, width, height, tx, ty, color, stateValue(slot));
                pos += 9;
            },
            @intFromEnum(Op.state_set_click), @intFromEnum(Op.state_add_click) => pos += 6,
            @intFromEnum(Op.click_wallpaper_mode), @intFromEnum(Op.click_desktop_icon_size), @intFromEnum(Op.click_dock_size), @intFromEnum(Op.click_desktop_spacing), @intFromEnum(Op.click_clock_format), @intFromEnum(Op.click_cursor_size) => pos += 2,
            @intFromEnum(Op.timer_state_add) => pos += 9,
            @intFromEnum(Op.key_state) => pos += 10,
            @intFromEnum(Op.clear) => {
                if (pos + 4 > artifact_len) return;
                canvas.fillRect(x, y, width, height, themedSurface(get32(&artifact, pos)));
                pos += 4;
            },
            @intFromEnum(Op.rect) => {
                if (pos + 12 > artifact_len) return;
                const rx = get16(&artifact, pos);
                const ry = get16(&artifact, pos + 2);
                const rw = get16(&artifact, pos + 4);
                const rh = get16(&artifact, pos + 6);
                const color = themedSurface(get32(&artifact, pos + 8));
                if (rx < width and ry < height) canvas.fillRect(x + rx, y + ry, @min(@as(u64, rw), width - rx), @min(@as(u64, rh), height - ry), color);
                pos += 12;
            },
            @intFromEnum(Op.outline) => {
                if (pos + 12 > artifact_len) return;
                const rx = get16(&artifact, pos);
                const ry = get16(&artifact, pos + 2);
                const rw = get16(&artifact, pos + 4);
                const rh = get16(&artifact, pos + 6);
                const color = themedSurface(get32(&artifact, pos + 8));
                drawOutline(x, y, width, height, rx, ry, rw, rh, color);
                pos += 12;
            },
            @intFromEnum(Op.line) => {
                if (pos + 12 > artifact_len) return;
                const x0 = get16(&artifact, pos);
                const y0 = get16(&artifact, pos + 2);
                const x1 = get16(&artifact, pos + 4);
                const y1 = get16(&artifact, pos + 6);
                const color = themedSurface(get32(&artifact, pos + 8));
                drawLine(x, y, width, height, x0, y0, x1, y1, color);
                pos += 12;
            },
            @intFromEnum(Op.circle) => {
                if (pos + 10 > artifact_len) return;
                const cx = get16(&artifact, pos);
                const cy = get16(&artifact, pos + 2);
                const radius = get16(&artifact, pos + 4);
                const color = themedSurface(get32(&artifact, pos + 6));
                drawCircle(x, y, width, height, cx, cy, radius, color);
                pos += 10;
            },
            @intFromEnum(Op.rounded_rect) => {
                if (pos + 14 > artifact_len) return;
                const rx = get16(&artifact, pos);
                const ry = get16(&artifact, pos + 2);
                const rw = get16(&artifact, pos + 4);
                const rh = get16(&artifact, pos + 6);
                const radius = get16(&artifact, pos + 8);
                const color = themedSurface(get32(&artifact, pos + 10));
                if (rx < width and ry < height) {
                    const draw_w = @min(@as(u64, rw), width - rx);
                    const draw_h = @min(@as(u64, rh), height - ry);
                    const corner = @min(@as(u64, radius), @min(draw_w, draw_h) / 2);
                    canvas.fillRoundedRect(x + rx, y + ry, draw_w, draw_h, corner, color);
                    if (draw_w >= 64 and draw_h >= 28) canvas.fillRoundedTopRectAlpha(x + rx + 1, y + ry + 1, draw_w -| 2, @min(@as(u64, 12), draw_h -| 2), corner -| 1, canvas.color(225, 238, 255), if (state.dark_theme) 5 else 8);
                }
                pos += 14;
            },
            @intFromEnum(Op.button) => {
                if (pos + 14 > artifact_len) return;
                const id = artifact[pos];
                const bx = get16(&artifact, pos + 1);
                const by = get16(&artifact, pos + 3);
                const bw = get16(&artifact, pos + 5);
                const bh = get16(&artifact, pos + 7);
                const color = themedSurface(get32(&artifact, pos + 9));
                const length: usize = artifact[pos + 13];
                pos += 14;
                if (pos + length > artifact_len) return;
                drawButton(x, y, width, height, id, bx, by, bw, bh, color, artifact[pos .. pos + length]);
                pos += length;
            },
            @intFromEnum(Op.text_field) => {
                if (pos + 10 > artifact_len) return;
                const id = artifact[pos];
                const fx = get16(&artifact, pos + 1);
                const fy = get16(&artifact, pos + 3);
                const fw = get16(&artifact, pos + 5);
                const fh = get16(&artifact, pos + 7);
                const length: usize = artifact[pos + 9];
                pos += 10;
                if (pos + length > artifact_len) return;
                drawTextField(x, y, width, height, id, fx, fy, fw, fh, artifact[pos .. pos + length]);
                pos += length;
            },
            @intFromEnum(Op.system_info), @intFromEnum(Op.network_info), @intFromEnum(Op.clock), @intFromEnum(Op.file_list), @intFromEnum(Op.memory_info), @intFromEnum(Op.device_info), @intFromEnum(Op.account_info) => {
                if (pos + 8 > artifact_len) return;
                const tx = get16(&artifact, pos);
                const ty = get16(&artifact, pos + 2);
                const color = themedText(get32(&artifact, pos + 4));
                switch (op) {
                    @intFromEnum(Op.system_info) => drawSystemInfo(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.network_info) => drawNetworkInfo(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.clock) => drawClock(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.file_list) => drawFileList(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.memory_info) => drawMemoryInfo(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.device_info) => drawDeviceInfo(x, y, width, height, tx, ty, color),
                    @intFromEnum(Op.account_info) => drawAccountInfo(x, y, width, height, tx, ty, color),
                    else => {},
                }
                pos += 8;
            },
            @intFromEnum(Op.file_text) => {
                if (pos + 9 > artifact_len) return;
                const tx = get16(&artifact, pos);
                const ty = get16(&artifact, pos + 2);
                const color = themedText(get32(&artifact, pos + 4));
                const name_len: usize = artifact[pos + 8];
                pos += 9;
                if (name_len == 0 or name_len > 63 or pos + name_len > artifact_len) return;
                drawFileText(x, y, width, height, tx, ty, color, artifact[pos .. pos + name_len]);
                pos += name_len;
            },
            @intFromEnum(Op.text) => {
                if (pos + 9 > artifact_len) return;
                const tx = get16(&artifact, pos);
                const ty = get16(&artifact, pos + 2);
                const color = themedText(get32(&artifact, pos + 4));
                const length: usize = artifact[pos + 8];
                pos += 9;
                if (pos + length > artifact_len) return;
                if (tx < width and ty < height) font.drawText(x + tx, y + ty, artifact[pos .. pos + length], 1, color);
                pos += length;
            },
            else => return,
        }
    }
}

fn drawOutline(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, rx: u16, ry: u16, rw: u16, rh: u16, color: u32) void {
    const left: u64 = rx;
    const top: u64 = ry;
    const width: u64 = rw;
    const height: u64 = rh;
    if (width == 0 or height == 0 or left >= clip_w or top >= clip_h) return;
    canvas.fillRect(origin_x + left, origin_y + top, @min(width, clip_w - left), 1, color);
    if (height > 1 and top + height - 1 < clip_h) canvas.fillRect(origin_x + left, origin_y + top + height - 1, @min(width, clip_w - left), 1, color);
    if (height > 2) {
        const inner_h = @min(height - 2, clip_h -| top -| 1);
        canvas.fillRect(origin_x + left, origin_y + top + 1, 1, inner_h, color);
        if (width > 1 and left + width - 1 < clip_w) canvas.fillRect(origin_x + left + width - 1, origin_y + top + 1, 1, inner_h, color);
    }
}

fn drawLine(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, start_x: u16, start_y: u16, end_x: u16, end_y: u16, color: u32) void {
    var x0: i64 = start_x;
    var y0: i64 = start_y;
    const x1: i64 = end_x;
    const y1: i64 = end_y;
    const dx = @as(i64, @intCast(@abs(x1 - x0)));
    const sx: i64 = if (x0 < x1) 1 else -1;
    const dy = -@as(i64, @intCast(@abs(y1 - y0)));
    const sy: i64 = if (y0 < y1) 1 else -1;
    var err = dx + dy;
    while (true) {
        if (x0 >= 0 and y0 >= 0 and @as(u64, @intCast(x0)) < clip_w and @as(u64, @intCast(y0)) < clip_h)
            canvas.putPixel(origin_x + @as(u64, @intCast(x0)), origin_y + @as(u64, @intCast(y0)), color);
        if (x0 == x1 and y0 == y1) break;
        const twice = err * 2;
        if (twice >= dy) {
            err += dy;
            x0 += sx;
        }
        if (twice <= dx) {
            err += dx;
            y0 += sy;
        }
    }
}

fn drawCircle(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, center_x: u16, center_y: u16, radius: u16, color: u32) void {
    var px: i32 = radius;
    var py: i32 = 0;
    var err: i32 = 1 - px;
    const cx: i32 = center_x;
    const cy: i32 = center_y;
    while (px >= py) {
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx + px, cy + py, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx + py, cy + px, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx - py, cy + px, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx - px, cy + py, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx - px, cy - py, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx - py, cy - px, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx + py, cy - px, color);
        plotCirclePoint(origin_x, origin_y, clip_w, clip_h, cx + px, cy - py, color);
        py += 1;
        if (err < 0) {
            err += 2 * py + 1;
        } else {
            px -= 1;
            err += 2 * (py - px) + 1;
        }
    }
}

fn plotCirclePoint(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, px: i32, py: i32, color: u32) void {
    if (px < 0 or py < 0 or @as(u64, @intCast(px)) >= clip_w or @as(u64, @intCast(py)) >= clip_h) return;
    canvas.putPixel(origin_x + @as(u64, @intCast(px)), origin_y + @as(u64, @intCast(py)), color);
}

fn drawApiText(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32, content: []const u8) void {
    const x: u64 = tx;
    const y: u64 = ty;
    if (x >= clip_w or y >= clip_h) return;
    const columns: usize = @intCast((clip_w - x) / 6);
    const visible = @min(content.len, columns);
    if (visible == 0) return;
    font.drawText(origin_x + x, origin_y + y, content[0..visible], 1, color);
}

fn activeTask() ?*AppTask {
    const pid = active_task_pid orelse return null;
    for (&app_tasks) |*task| if (task.active and task.pid == pid) return task;
    return null;
}

fn stateValue(slot: u8) u32 {
    if (slot >= mutable_capacity) return 0;
    if (activeTask()) |task| return task.variables[slot];
    if (slot < mutable_count) return mutables[slot].initial;
    return 0;
}

fn drawNumber(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32, value: u32) void {
    const x: u64 = tx;
    const y: u64 = ty;
    if (x >= clip_w or y >= clip_h) return;
    var buffer: [10]u8 = undefined;
    var length: usize = 0;
    var number_value = value;
    if (number_value == 0) {
        buffer[0] = '0';
        length = 1;
    } else {
        while (number_value != 0 and length < buffer.len) : (length += 1) {
            buffer[length] = @intCast('0' + number_value % 10);
            number_value /= 10;
        }
        std.mem.reverse(u8, buffer[0..length]);
    }
    const visible = @min(length, @as(usize, @intCast((clip_w - x) / 6)));
    if (visible != 0) font.drawText(origin_x + x, origin_y + y, buffer[0..visible], 1, color);
}

fn drawButton(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, id: u8, bx: u16, by: u16, bw: u16, bh: u16, color: u32, label: []const u8) void {
    const left: u64 = bx;
    const top: u64 = by;
    if (left >= clip_w or top >= clip_h) return;
    const width = @min(@as(u64, bw), clip_w - left);
    const height = @min(@as(u64, bh), clip_h - top);
    if (width == 0 or height == 0) return;
    const radius = @min(@as(u64, 8), @min(width, height) / 2);
    canvas.fillRoundedRectAlpha(origin_x + left + 1, origin_y + top + 2, width, height, radius, canvas.color(4, 8, 16), 10);
    canvas.fillRoundedRect(origin_x + left, origin_y + top, width, height, radius, if (state.dark_theme) canvas.color(88, 118, 164) else canvas.color(187, 209, 239));
    canvas.fillRoundedRect(origin_x + left + 1, origin_y + top + 1, width -| 2, height -| 2, radius -| 1, color);
    canvas.fillRoundedTopRectAlpha(origin_x + left + 2, origin_y + top + 2, width -| 4, @min(@as(u64, 10), height -| 2), radius -| 2, canvas.color(255, 255, 255), if (state.dark_theme) 12 else 20);
    const foreground = if (state.dark_theme) canvas.color(255, 255, 255) else canvas.color(24, 30, 40);
    font.drawTextCentered(origin_x + left, origin_y + top, width, height, label[0..@min(label.len, @as(usize, @intCast(width / 6)))], 1, foreground);
    if (activeTask()) |task| {
        if (task.button_count < task.buttons.len) {
            task.buttons[task.button_count] = .{ .id = id, .x = bx, .y = by, .w = bw, .h = bh };
            task.button_count += 1;
        }
    }
}

fn drawTextField(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, id: u8, fx: u16, fy: u16, fw: u16, fh: u16, placeholder: []const u8) void {
    const left: u64 = fx;
    const top: u64 = fy;
    if (left >= clip_w or top >= clip_h) return;
    const width = @min(@as(u64, fw), clip_w - left);
    const height = @min(@as(u64, fh), clip_h - top);
    if (width < 8 or height < 8) return;
    const task = activeTask() orelse return;
    var field: ?*InputField = null;
    for (&task.fields) |*candidate| if (candidate.active and candidate.id == id) {
        field = candidate;
        break;
    };
    if (field == null) {
        for (&task.fields) |*candidate| if (!candidate.active) {
            candidate.* = .{ .active = true, .id = id };
            field = candidate;
            break;
        };
    }
    const input = field orelse return;
    input.x = fx;
    input.y = fy;
    input.w = fw;
    input.h = fh;
    input.placeholder = @splat(0);
    input.placeholder_len = @intCast(@min(placeholder.len, input.placeholder.len));
    @memcpy(input.placeholder[0..input.placeholder_len], placeholder[0..input.placeholder_len]);
    task.field_count += 1;
    const focused = task.focused_field != null and task.focused_field.? == id;
    const border = if (focused) canvas.color(70, 125, 220) else if (state.dark_theme) canvas.color(100, 100, 104) else canvas.color(170, 170, 175);
    canvas.fillRoundedRect(origin_x + left, origin_y + top, width, height, 4, border);
    canvas.fillRoundedRect(origin_x + left + 1, origin_y + top + 1, width -| 2, height -| 2, 3, if (state.dark_theme) canvas.color(25, 25, 27) else canvas.color(255, 255, 255));
    const content = if (input.value_len == 0) input.placeholder[0..input.placeholder_len] else input.value[0..input.value_len];
    const max_chars: usize = @intCast((width -| 12) / 6);
    const start = content.len -| max_chars;
    const ink = if (input.value_len == 0) canvas.color(130, 130, 135) else if (state.dark_theme) canvas.color(240, 240, 240) else canvas.color(30, 30, 30);
    font.drawText(origin_x + left + 6, origin_y + top + (height -| 8) / 2, content[start..], 1, ink);
    if (focused) canvas.fillRect(origin_x + left + 6 + @as(u64, @intCast(content.len - start)) * 6, origin_y + top + 4, 1, height -| 8, ink);
}

fn drawSystemInfo(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    var line: [80]u8 = undefined;
    var row: u64 = ty;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(@min(row, 0xffff)), color, "AetherOS x86-64");
    row += 16;
    const ram = std.fmt.bufPrint(&line, "RAM: {d} MiB total", .{pmm.totalMemoryBytes() / (1024 * 1024)}) catch return;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(@min(row, 0xffff)), color, ram);
    row += 16;
    const display = std.fmt.bufPrint(&line, "Display: {d} x {d}", .{ state.fb.width, state.fb.height }) catch return;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(@min(row, 0xffff)), color, display);
    row += 16;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(@min(row, 0xffff)), color, if (state.boot_is_uefi) "Firmware: UEFI" else "Firmware: BIOS");
    row += 16;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(@min(row, 0xffff)), color, if (state.fs_mounted) "Storage: filesystem ready" else "Storage: no disk");
}

fn drawMemoryInfo(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    var line: [80]u8 = undefined;
    const total = pmm.totalMemoryBytes() / (1024 * 1024);
    const used = pmm.usedMemoryBytes() / (1024 * 1024);
    const first = std.fmt.bufPrint(&line, "Memory: {d} MiB total", .{total}) catch return;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, first);
    const second = std.fmt.bufPrint(&line, "In use: {d} MiB", .{used}) catch return;
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 16, color, second);
}

fn drawDeviceInfo(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    var line: [120]u8 = undefined;
    if (wifi.adapters().len != 0) {
        const adapter = wifi.adapters()[0];
        const summary = std.fmt.bufPrint(&line, "Wi-Fi: {s} adapter detected", .{wifi.vendorName(adapter.vendor_id)}) catch return;
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, summary);
        const id_line = std.fmt.bufPrint(&line, "{s} {X:0>4}:{X:0>4}; scan driver unavailable", .{ @tagName(adapter.transport), adapter.vendor_id, adapter.device_id }) catch return;
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 16, color, id_line);
    } else {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "Wi-Fi: no supported adapter detected");
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 16, color, "Network scanning is unavailable");
    }
    if (usb.controllers().len != 0) {
        const controller = usb.controllers()[0];
        const details = std.fmt.bufPrint(&line, "USB {s} PCI {X}:{X}; {d} connected port(s)", .{ usb.controllerName(controller), controller.vendor_id, controller.device_id, state.usb_connected_ports }) catch return;
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 32, color, details);
    } else {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 32, color, "USB host controller not detected");
    }
    if (usb.storageCapacityBytes() != 0) {
        const capacity_mib = usb.storageCapacityBytes() / (1024 * 1024);
        const port: u16 = @as(u16, usb.storagePort() orelse 0) + 1;
        const storage_line = std.fmt.bufPrint(&line, "USB mass storage: {d} MiB, port {d}", .{ capacity_mib, port }) catch return;
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 48, color, storage_line);
    } else drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 48, color, if (state.usb_connected_ports != 0) "No supported USB storage device" else "No USB storage device connected");
}

fn drawAccountInfo(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    var home_len: usize = 0;
    while (home_len < state.account_home.len and state.account_home[home_len] != 0) : (home_len += 1) {}
    var account_len: usize = 0;
    while (account_len < state.account_name.len and state.account_name[account_len] != 0) : (account_len += 1) {}
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, state.account_name[0..account_len]);
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 16, color, state.account_home[0..home_len]);
}

fn drawNetworkInfo(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    var line: [80]u8 = undefined;
    const message = if (!state.ethernet_present)
        "Ethernet: not detected"
    else if (!state.ethernet_link_up)
        "Ethernet: disconnected"
    else if (!state.network_configured)
        "Network: waiting for DHCP"
    else
        std.fmt.bufPrint(&line, "IPv4: {d}.{d}.{d}.{d}", .{ state.ipv4_address[0], state.ipv4_address[1], state.ipv4_address[2], state.ipv4_address[3] }) catch "IPv4: unavailable";
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, message);
}

fn drawClock(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    if (!state.clock_valid) {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "Clock: unavailable");
        return;
    }
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, state.clock_time[0..state.clock_time_len]);
    drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty +| 14, color, &state.clock_date);
}

fn drawFileList(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32) void {
    if (!state.fs_mounted or !fat32.isMounted()) {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "Storage is unavailable");
        return;
    }
    var entries: [32]fat32.Entry = undefined;
    const count = fat32.listDirectory(state.fs_current_directory, &entries);
    if (count == 0) {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "Folder is empty");
        return;
    }
    for (entries[0..count], 0..) |entry, index| {
        const row = @as(u64, ty) + @as(u64, @intCast(index)) * 14;
        if (row >= clip_h or row > 0xffff) break;
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(row), color, entry.name[0..entry.name_len]);
        if (entry.attributes & 0x10 != 0) {
            const suffix_x: u16 = @intCast(@min(@as(u64, 0xffff), @as(u64, tx) + @as(u64, entry.name_len) * 6));
            drawApiText(origin_x, origin_y, clip_w, clip_h, suffix_x, @intCast(row), color, "/");
        }
    }
}

fn cachedFile(name: []const u8) bool {
    if (file_cache_attempted and file_cache_directory == state.fs_current_directory and file_cache_name_len == name.len and std.mem.eql(u8, file_cache_name[0..file_cache_name_len], name)) return file_cache_found;
    file_cache_attempted = true;
    file_cache_found = false;
    file_cache_len = 0;
    file_cache_directory = state.fs_current_directory;
    file_cache_name = @splat(0);
    file_cache_name_len = name.len;
    @memcpy(file_cache_name[0..name.len], name);
    if (!state.fs_mounted or !fat32.isMounted()) return false;
    if (fat32.readFileAt(state.fs_current_directory, name, &file_cache)) |length| {
        file_cache_len = length;
        file_cache_found = true;
    }
    return file_cache_found;
}

fn drawFileText(origin_x: u64, origin_y: u64, clip_w: u64, clip_h: u64, tx: u16, ty: u16, color: u32, name: []const u8) void {
    if (!cachedFile(name)) {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "File not found in current folder");
        return;
    }
    if (file_cache_len == 0) {
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, ty, color, "(empty file)");
        return;
    }
    var offset: usize = 0;
    var row: u64 = ty;
    while (offset < file_cache_len and row < clip_h and row <= 0xffff) {
        var end = offset;
        while (end < file_cache_len and file_cache[end] != '\n') : (end += 1) {}
        var content = file_cache[offset..end];
        if (content.len != 0 and content[content.len - 1] == '\r') content = content[0 .. content.len - 1];
        drawApiText(origin_x, origin_y, clip_w, clip_h, tx, @intCast(row), color, content);
        row += 14;
        offset = if (end < file_cache_len) end + 1 else end;
    }
}

fn toColor(value: u32) u32 {
    return canvas.color(@truncate(value >> 16), @truncate(value >> 8), @truncate(value));
}

fn themedSurface(value: u32) u32 {
    const red: u8 = @truncate(value >> 16);
    const green: u8 = @truncate(value >> 8);
    const blue: u8 = @truncate(value);
    const low = @min(red, @min(green, blue));
    const high = @max(red, @max(green, blue));
    if (high - low > 28) return toColor(value);
    const level: u16 = (@as(u16, red) + green + blue) / 3;
    if (state.dark_theme and level >= 185) {
        const shade: u8 = @intCast(24 + (255 - level) / 4);
        return canvas.color(shade, shade, shade);
    }
    if (!state.dark_theme and level <= 76) {
        const shade: u8 = @intCast(240 - level / 8);
        return canvas.color(shade, shade, shade);
    }
    return toColor(value);
}

fn themedText(value: u32) u32 {
    const red: u8 = @truncate(value >> 16);
    const green: u8 = @truncate(value >> 8);
    const blue: u8 = @truncate(value);
    const low = @min(red, @min(green, blue));
    const high = @max(red, @max(green, blue));
    if (!state.dark_theme or high - low > 28 or high >= 165) return toColor(value);
    const level: u16 = (@as(u16, red) + green + blue) / 3;
    const shade: u8 = @intCast(238 - level / 3);
    return canvas.color(shade, shade, shade);
}
