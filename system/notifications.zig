//! Small desktop toast queue. Notifications expire after six seconds.
const s = @import("state.zig");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");

var text: [96]u8 = @splat(0);
var text_len: usize = 0;
var expires_at: u64 = 0;

pub const history_capacity = 16;
pub const Entry = struct {
    message: [96]u8 = @splat(0),
    len: usize = 0,
    time: [8]u8 = @splat(0),
    time_len: usize = 0,
    tick: u64 = 0,
};
var history: [history_capacity]Entry = @splat(.{});
var history_head: usize = 0;
var history_len: usize = 0;
var unread: usize = 0;

/// Entries are returned newest first.
pub fn count() usize { return history_len; }
pub fn unreadCount() usize { return unread; }
pub fn markRead() void { unread = 0; }
pub fn entry(index: usize) ?Entry {
    if (index >= history_len) return null;
    return history[(history_head + history_capacity - 1 - index) % history_capacity];
}
pub fn remove(index: usize) void {
    if (index >= history_len) return;
    var i = index;
    while (i + 1 < history_len) : (i += 1) {
        const dst = (history_head + history_capacity - 1 - i) % history_capacity;
        const src = (history_head + history_capacity - 2 - i) % history_capacity;
        history[dst] = history[src];
    }
    history_head = (history_head + history_capacity - 1) % history_capacity;
    history[history_head] = .{};
    history_len -= 1;
    unread = @min(unread, history_len);
}
pub fn clearHistory() void {
    history = @splat(.{});
    history_head = 0;
    history_len = 0;
    unread = 0;
    text_len = 0;
}

pub fn show(message: []const u8) void {
    text_len = @min(message.len, text.len);
    @memset(&text, 0);
    @memcpy(text[0..text_len], message[0..text_len]);
    expires_at = s.uptime() + 600;
    var item = Entry{ .len = text_len, .tick = s.uptime() };
    @memcpy(item.message[0..text_len], text[0..text_len]);
    if (s.clock_valid) {
        item.time_len = @min(s.clock_time_len, item.time.len);
        @memcpy(item.time[0..item.time_len], s.clock_time[0..item.time_len]);
    }
    history[history_head] = item;
    history_head = (history_head + 1) % history_capacity;
    history_len = @min(history_len + 1, history_capacity);
    unread = @min(unread + 1, history_capacity);
}

pub fn update() bool {
    if (text_len == 0 or s.uptime() < expires_at) return false;
    text_len = 0;
    return true;
}

pub fn draw() void {
    if (text_len == 0 or s.uptime() >= expires_at) return;
    const w: u64 = @min(360, s.fb.width -| 24);
    const h: u64 = 76;
    const x = s.fb.width -| w -| 12;
    const y: u64 = 18;
    const edge = if (s.dark_theme) canvas.color(72, 74, 80) else canvas.color(218, 220, 224);
    const panel = if (s.dark_theme) canvas.color(31, 32, 36) else canvas.color(252, 252, 253);
    const ink = if (s.dark_theme) canvas.color(242, 243, 245) else canvas.color(34, 36, 40);
    const muted = if (s.dark_theme) canvas.color(174, 177, 184) else canvas.color(101, 105, 112);
    const accent = if (s.dark_theme) canvas.color(222, 224, 230) else canvas.color(65, 70, 78);

    canvas.fillRoundedRect(x, y, w, h, 10, edge);
    canvas.fillRoundedRect(x + 1, y + 1, w -| 2, h -| 2, 9, panel);
    canvas.fillRoundedRect(x + 14, y + 13, 7, 7, 4, accent);
    font.drawText(x + 29, y + 12, "AetherOS", 1, muted);

    const max_chars: usize = @intCast(@max(@as(u64, 1), (w -| 28) / 6));
    const body = text[0..text_len];
    const split = messageSplit(body, max_chars);
    font.drawText(x + 14, y + 31, body[0..split], 1, ink);
    if (split < body.len) {
        var second_start = split;
        if (body[second_start] == ' ') second_start += 1;
        font.drawText(x + 14, y + 44, body[second_start..@min(body.len, second_start + max_chars)], 1, ink);
    }

    const track_x = x + 14;
    const track_y = y + h -| 5;
    const track_w = w -| 28;
    const remaining = @min(@as(u64, 600), expires_at -| s.uptime());
    const progress_w = track_w * remaining / 600;
    canvas.fillRoundedRect(track_x, track_y, track_w, 2, 1, if (s.dark_theme) canvas.color(55, 57, 62) else canvas.color(232, 233, 236));
    if (progress_w != 0) canvas.fillRoundedRect(track_x, track_y, progress_w, 2, 1, accent);
}

fn messageSplit(message: []const u8, max_chars: usize) usize {
    if (message.len <= max_chars) return message.len;
    var split = max_chars;
    while (split > 0 and message[split] != ' ') : (split -= 1) {}
    return if (split == 0) max_chars else split;
}
