//! AetherOS web engine. Fetching and navigation are supplied by the browser app.
//! Rendering is delegated to the box-based layout engine (ui/layout.zig),
//! which lays out a DOM tree with the CSS box model (phase 1: nested
//! block/inline layout; tables, flexbox and positioning come later).
const std = @import("std");
const layout = @import("layout.zig");
const html = @import("html.zig");
const dom_fragments = @import("dom_fragments.zig");

pub const max_url = layout.max_url;
pub const Resources = layout.Resources;

pub var page_title: [128]u8 = @splat(0);
pub var page_title_len: usize = 0;

pub fn clear() void {
    layout.clear();
    page_title = @splat(0);
    page_title_len = 0;
}

pub fn hasPage() bool {
    return layout.hasPage();
}

pub fn renderPlain(input: []const u8, columns: usize) void {
    layout.renderPlain(input, @intCast(@min(columns * 6, 65535)), false);
}

pub fn renderHtml(source: []const u8, columns: usize, viewport_height: u16, dark: bool, resources: Resources) usize {
    const expansion = dom_fragments.apply(source, resources.script);
    layout.render(expansion.markup, @intCast(@min(columns * 6, 65535)), viewport_height, dark, resources);
    page_title = layout.page_title;
    page_title_len = layout.page_title_len;
    return expansion.applied;
}

pub fn scroll(lines: i32, height: u64) void {
    layout.scroll(lines, height);
}

pub fn draw(x: u64, y: u64, width: u64, height: u64, dark: bool) void {
    layout.draw(x, y, width, height, dark);
}

pub fn linkAt(x: u64, y: u64, width: u64, height: u64) ?[]const u8 {
    return layout.linkAt(x, y, width, height);
}

pub fn htmlEntity(input: []const u8, start: usize) ?html.Entity {
    return html.decodeEntity(input, start);
}
