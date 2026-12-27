//! DOM tree builder for the native web reader layout engine (phase 1).
//! Builds a bounded tree from the HTML tokenizer; tag, attribute and text
//! slices reference the source markup, which stays alive for the render.
const std = @import("std");
const html = @import("html.zig");
const css = @import("css.zig");

pub const max_nodes = 2048;
pub const nil = std.math.maxInt(u16);

pub const Kind = enum { element, text };

pub const Node = struct {
    kind: Kind = .element,
    tag: []const u8 = "",
    attrs: []const u8 = "",
    text: []const u8 = "",
    parent: u16 = nil,
    first_child: u16 = nil,
    next_sibling: u16 = nil,
    style: css.Computed = .{},
    // Layout results, filled by the layout engine.
    box_x: u16 = 0,
    box_y: u32 = 0,
    box_w: u16 = 0,
    box_h: u32 = 0,
    laid_out: bool = false,
};

var nodes: [max_nodes]Node = @splat(.{});
var count: usize = 0;

pub fn reset() void {
    count = 0;
}

pub fn nodeCount() usize {
    return count;
}

pub fn get(index: u16) *Node {
    return &nodes[index];
}

pub fn root() u16 {
    return 0;
}

fn allocNode() ?u16 {
    if (count >= max_nodes) return null;
    const index: u16 = @intCast(count);
    nodes[count] = .{};
    count += 1;
    return index;
}

fn appendChild(parent: u16, child: u16) void {
    if (nodes[parent].first_child == nil) {
        nodes[parent].first_child = child;
    } else {
        var last = nodes[parent].first_child;
        while (nodes[last].next_sibling != nil) last = nodes[last].next_sibling;
        nodes[last].next_sibling = child;
    }
    nodes[child].parent = parent;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Tags that implicitly close an open element of the same (or covered) kind.
fn closesOpen(open_tag: []const u8, new_tag: []const u8) bool {
    if (eql(open_tag, new_tag)) {
        for ([_][]const u8{ "p", "li", "dt", "dd", "tr", "td", "th", "option" }) |tag| {
            if (eql(open_tag, tag)) return true;
        }
    }
    if ((eql(new_tag, "td") or eql(new_tag, "th")) and (eql(open_tag, "td") or eql(open_tag, "th"))) return true;
    if (eql(new_tag, "tr") and (eql(open_tag, "tr") or eql(open_tag, "td") or eql(open_tag, "th"))) return true;
    return false;
}

/// Builds the document tree. Returns the document root index (always 0).
/// The source markup must outlive the tree; nodes reference it by slice.
pub fn build(source: []const u8) u16 {
    reset();
    const root_index = allocNode() orelse return nil;
    nodes[root_index].tag = "";
    var stack: [64]u16 = undefined;
    var depth: usize = 1;
    stack[0] = root_index;
    var tokens: html.Tokenizer = .{ .input = source };
    while (tokens.next()) |token| {
        switch (token) {
            .text => |text| {
                if (text.len == 0) continue;
                const node = allocNode() orelse break;
                nodes[node].kind = .text;
                nodes[node].text = text;
                appendChild(stack[depth - 1], node);
            },
            .tag => |tag| {
                const name = tag.name;
                if (tag.closing) {
                    var i = depth;
                    while (i > 1) {
                        i -= 1;
                        if (eql(nodes[stack[i]].tag, name)) {
                            depth = i;
                            break;
                        }
                    }
                    continue;
                }
                if (eql(name, "script") or eql(name, "style") or eql(name, "head")) {
                    if (!tag.self_closing and !html.isVoid(name)) tokens.skipElement(name);
                    continue;
                }
                if (eql(name, "title")) {
                    _ = tokens.rawText(name);
                    continue;
                }
                if (eql(name, "textarea")) {
                    const content = tokens.rawText(name);
                    const node = allocNode() orelse break;
                    nodes[node].tag = name;
                    nodes[node].attrs = tag.attributes;
                    appendChild(stack[depth - 1], node);
                    if (content.len != 0) {
                        const text_node = allocNode() orelse break;
                        nodes[text_node].kind = .text;
                        nodes[text_node].text = content;
                        appendChild(node, text_node);
                    }
                    continue;
                }
                // Implicit end tags: close an open element this tag replaces.
                while (depth > 1 and closesOpen(nodes[stack[depth - 1]].tag, name)) depth -= 1;
                const node = allocNode() orelse break;
                nodes[node].tag = name;
                nodes[node].attrs = tag.attributes;
                appendChild(stack[depth - 1], node);
                const void_element = html.isVoid(name) or tag.self_closing;
                if (!void_element and depth < stack.len) {
                    stack[depth] = node;
                    depth += 1;
                }
            },
        }
    }
    return root_index;
}
