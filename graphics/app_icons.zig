const s = @import("../system/state.zig");
const media = @import("media.zig");

// Generated from assets/app-icons by tools/build-app-icons.py.
// Each pixel is stored as a little-endian RGBA u32.
const count = 20;
const side = 64;
const bytes: [count * side * side * 4]u8 align(4) = @embedFile("../assets/app-icons/icons.rgba")[0 .. count * side * side * 4].*;
const names = [_]s.App{
    .files, .settings, .terminal, .editor, .system, .browser,
    .image_viewer, .game, .accounts, .aether_studio, .aether_runtime,
    .media_player, .zip_tool, .task_manager, .network_status, .about,
    .calculator, .package_manager, .clipboard_history, .disk_manager,
};

pub fn draw(app: s.App, x: u64, y: u64, size: u64) void {
    for (names, 0..) |name, index| {
        if (name != app) continue;
        const picture = media.Picture{
            .pixels = @ptrCast(@alignCast(@constCast(&bytes[index * side * side * 4]))),
            .width = side,
            .height = side,
            .pages = 0,
        };
        media.drawScaled(picture, x, y, size, size);
        return;
    }
}

