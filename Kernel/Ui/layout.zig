//! Box-based layout engine for the native web reader (phase 1).
//! Lays out a DOM tree with the CSS box model: nested block boxes with
//! margin/border/padding, inline text flow with word wrapping, inline
//! images, list markers and link hit testing. Tables, flexbox, grid,
//! floats and positioning arrive in later phases.
const std = @import("std");
const canvas = @import("../Graphics/canvas.zig");
const font = @import("../Graphics/font.zig");
const media = @import("../Graphics/media.zig");
const fallback = @import("../Graphics/web_glyphs.zig");
const css = @import("css.zig");
const html = @import("html.zig");
const dom = @import("dom.zig");

pub const max_url = 320;

pub const Resources = struct {
    resolve: *const fn ([]const u8, *[max_url]u8) ?usize,
    script: *const fn ([]const u8) ?[]const u8,
    stylesheet: *const fn ([]const u8) ?[]const u8,
    image: *const fn ([]const u8) ?media.Picture,
};

const eql = std.ascii.eqlIgnoreCase;

const RunStyle = struct {
    color: u24 = 0,
    has_color: bool = false,
    background: u24 = 0,
    has_background: bool = false,
    font_pixels: u8 = 10,
    flags: u8 = 0, // bold=1 italic=2 underline=4 line_through=8 overline=16
    letter_spacing: i8 = 0,
};

const TextRun = struct {
    start: u32 = 0,
    len: u16 = 0,
    width: u16 = 0,
    x: u16 = 0,
    y: u32 = 0,
    style: RunStyle = .{},
    link: u8 = 0,
};

const max_runs = 4096;
var runs: [max_runs]TextRun = @splat(.{});
var run_count: usize = 0;
var text_pool: [128 * 1024]u8 = undefined;
var text_len: usize = 0;

const PlacedImage = struct {
    picture: media.Picture,
    x: u16 = 0,
    y: u32 = 0,
    w: u16 = 0,
    h: u16 = 0,
    link: u8 = 0,
};
var images: [16]?media.Picture = @splat(null);
var placements: [64]PlacedImage = undefined;
var placement_count: usize = 0;

var link_urls: [48][max_url]u8 = @splat(@splat(0));
var link_url_lens: [48]u8 = @splat(0);
var link_count: usize = 0;

var content_height: u32 = 0;
var page_scroll: u32 = 0;
var page_background: ?u24 = null;
var document_dark = false;
var viewport_height: u16 = 0;
pub var page_title: [128]u8 = @splat(0);
pub var page_title_len: usize = 0;

pub fn clear() void {
    for (&images) |*image| {
        if (image.*) |picture| media.release(picture);
        image.* = null;
    }
    run_count = 0;
    text_len = 0;
    placement_count = 0;
    link_count = 0;
    content_height = 0;
    page_scroll = 0;
    page_background = null;
    page_title_len = 0;
    dom.reset();
}

pub fn hasPage() bool {
    return content_height != 0;
}

fn cssColor(value: u24) u32 {
    return canvas.color(@truncate(value >> 16), @truncate(value >> 8), @truncate(value));
}

fn fontSize(style: *const css.Computed) u8 {
    if (style.font_pixels != 0) return style.font_pixels;
    const scale = style.font_scale;
    return if (scale <= 1) 10 else @as(u8, @min(scale, 4)) * 8;
}

fn glyphAdvance(ch: u21, style: *const css.Computed) u16 {
    const size = fontSize(style);
    const measured: i32 = if (fallback.find(ch)) |entry|
        fallback.advance(entry, size)
    else
        font.glyphAdvanceSized(ch, size, @max(1, style.font_scale));
    const spacing = @as(i32, style.letter_spacing) + if (ch == ' ') @as(i32, style.word_spacing) else 0;
    return @intCast(@max(1, measured + spacing));
}

fn measure(bytes: []const u8, style: *const css.Computed) u16 {
    var width: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const decoded = font.decodeUtf8(bytes[i..]);
        width += glyphAdvance(decoded.codepoint, style);
        i += decoded.length;
    }
    return @intCast(@min(width, 65535));
}

fn lineHeightOf(style: *const css.Computed) u32 {
    return @max(@as(u32, style.line_height), @as(u32, fontSize(style)) + 4);
}

fn compactStyle(style: *const css.Computed) RunStyle {
    var flags: u8 = 0;
    if (style.bold) flags |= 1;
    if (style.italic) flags |= 2;
    if (style.underline) flags |= 4;
    if (style.line_through) flags |= 8;
    if (style.overline) flags |= 16;
    return .{
        .color = style.color orelse 0,
        .has_color = style.color != null,
        .background = style.background orelse 0,
        .has_background = style.background != null,
        .font_pixels = fontSize(style),
        .flags = flags,
        .letter_spacing = style.letter_spacing,
    };
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0c;
}

fn isBlockElement(name: []const u8) bool {
    return eql(name, "address") or eql(name, "article") or eql(name, "aside") or
        eql(name, "blockquote") or eql(name, "body") or eql(name, "caption") or
        eql(name, "dd") or eql(name, "details") or eql(name, "dialog") or
        eql(name, "div") or eql(name, "dl") or eql(name, "dt") or
        eql(name, "fieldset") or eql(name, "figcaption") or eql(name, "figure") or
        eql(name, "footer") or eql(name, "form") or eql(name, "h1") or
        eql(name, "h2") or eql(name, "h3") or eql(name, "h4") or
        eql(name, "h5") or eql(name, "h6") or eql(name, "header") or
        eql(name, "hr") or eql(name, "li") or eql(name, "main") or
        eql(name, "nav") or eql(name, "ol") or eql(name, "p") or
        eql(name, "pre") or eql(name, "section") or eql(name, "summary") or
        eql(name, "html") or eql(name, "table") or eql(name, "tbody") or eql(name, "thead") or
        eql(name, "tfoot") or eql(name, "tr") or eql(name, "ul") or eql(name, "center") or
        eql(name, "fieldset") or eql(name, "legend");
}

fn isBlock(node: *const dom.Node) bool {
    return node.style.block orelse isBlockElement(node.tag);
}

const Ctx = struct {
    sheet: *const css.Sheet,
    resources: Resources,
    dark: bool,
    ol_counters: [16]u16 = @splat(0),
    ol_depth: usize = 0,
};

const Flow = struct {
    base_x: u16,
    x: u16,
    y: u32,
    right: u16,
    line_height: u32 = 14,
    line_width: u16 = 0,
    prev_space: bool = true,
    pre: bool = false,
};

fn flushLine(flow: *Flow) void {
    if (flow.line_width != 0) {
        flow.y += flow.line_height;
        flow.line_width = 0;
        flow.x = flow.base_x;
        flow.line_height = 14;
        flow.prev_space = true;
    }
}

fn lineBreak(flow: *Flow) void {
    flow.y += flow.line_height;
    flow.line_width = 0;
    flow.x = flow.base_x;
    flow.line_height = 14;
    flow.prev_space = true;
}

fn emitRun(flow: *Flow, abs_start: u32, len: u16, width: u16, style: *const css.Computed, link_id: u8) void {
    if (run_count >= max_runs or len == 0) return;
    runs[run_count] = .{
        .start = abs_start,
        .len = len,
        .width = width,
        .x = flow.x,
        .y = flow.y,
        .style = compactStyle(style),
        .link = link_id,
    };
    run_count += 1;
    flow.x +|= width;
    flow.line_width +|= width;
    flow.line_height = @max(flow.line_height, lineHeightOf(style));
}

fn emitRunAt(x: u16, y: u32, bytes: []const u8, abs_start: u32, style: *const css.Computed, link_id: u8) void {
    if (run_count >= max_runs) return;
    const width = measure(bytes, style);
    runs[run_count] = .{
        .start = abs_start,
        .len = @intCast(bytes.len),
        .width = width,
        .x = x,
        .y = y,
        .style = compactStyle(style),
        .link = link_id,
    };
    run_count += 1;
}

/// Decodes raw text (entities + UTF-8 + case transform) into the text pool
/// and lays it out with whitespace collapsing and word wrapping.
fn addText(flow: *Flow, raw: []const u8, style: *const css.Computed, link_id: u8) void {
    const pool_start = text_len;
    var i: usize = 0;
    while (i < raw.len and text_len < text_pool.len - 8) {
        var ch: u21 = raw[i];
        var len: usize = 1;
        if (raw[i] == '&') {
            if (html.decodeEntity(raw, i)) |entity| {
                ch = entity.ch;
                len = entity.consumed;
            }
        } else if (raw[i] >= 0x80) {
            const decoded = font.decodeUtf8(raw[i..]);
            ch = decoded.codepoint;
            len = decoded.length;
        }
        if (ch < 0x80) switch (style.text_transform) {
            .uppercase => ch = std.ascii.toUpper(@intCast(ch)),
            .lowercase => ch = std.ascii.toLower(@intCast(ch)),
            else => {},
        };
        var encoded: [4]u8 = undefined;
        const enc = font.encodeUtf8(ch);
        @memcpy(encoded[0..enc.length], enc.bytes[0..enc.length]);
        @memcpy(text_pool[text_len..][0..enc.length], encoded[0..enc.length]);
        text_len += enc.length;
        i += len;
    }
    layoutDecoded(flow, pool_start, style, link_id);
}

fn layoutDecoded(flow: *Flow, pool_start: usize, style: *const css.Computed, link_id: u8) void {
    const text = text_pool[pool_start..text_len];
    var pos: usize = 0;
    var capitalize_next = true;
    while (pos < text.len) {
        const ch = text[pos];
        if (isSpace(ch)) {
            if (flow.pre) {
                if (ch == '\n' or ch == '\r') {
                    lineBreak(flow);
                } else {
                    const abs: u32 = @intCast(pool_start + pos);
                    emitRun(flow, abs, 1, glyphAdvance(ch, style), style, link_id);
                }
                pos += 1;
                continue;
            }
            if (flow.line_width != 0 and !flow.prev_space) {
                const abs: u32 = @intCast(pool_start + pos);
                emitRun(flow, abs, 1, glyphAdvance(' ', style), style, link_id);
            }
            flow.prev_space = true;
            capitalize_next = true;
            pos += 1;
            continue;
        }
        flow.prev_space = false;
        var end = pos;
        while (end < text.len and !isSpace(text[end])) end += 1;
        var word = text[pos..end];
        if (capitalize_next and style.text_transform == .capitalize and word.len != 0 and word[0] < 0x80) {
            word[0] = std.ascii.toUpper(word[0]);
        }
        capitalize_next = false;
        layoutWord(flow, pool_start + pos, word, style, link_id);
        pos = end;
    }
}

fn layoutWord(flow: *Flow, abs_start: usize, word: []const u8, style: *const css.Computed, link_id: u8) void {
    const available = flow.right -| flow.base_x;
    const width = measure(word, style);
    if (!flow.pre and flow.line_width != 0 and flow.line_width + width > available) flushLine(flow);
    if (flow.pre or width <= available or flow.line_width != 0) {
        emitRun(flow, @intCast(abs_start), @intCast(word.len), width, style, link_id);
        return;
    }
    // Word longer than a full line: break it by characters.
    var offset: usize = 0;
    while (offset < word.len) {
        var end = offset;
        var w: u32 = 0;
        while (end < word.len) {
            const decoded = font.decodeUtf8(word[end..]);
            const advance = glyphAdvance(decoded.codepoint, style);
            if (w + advance > available and end != offset) break;
            w += advance;
            end += decoded.length;
            if (w >= available) break;
        }
        if (end == offset) end = offset + 1;
        emitRun(flow, @intCast(abs_start + offset), @intCast(end - offset), @intCast(w), style, link_id);
        offset = end;
        if (offset < word.len) flushLine(flow);
    }
}

fn storeImage(picture: media.Picture) ?u8 {
    for (&images, 0..) |*image, image_index| {
        if (image.* == null) {
            image.* = picture;
            return @intCast(image_index);
        }
    }
    media.release(picture);
    return null;
}

fn imageSource(attrs: []const u8) ?[]const u8 {
    if (html.attribute(attrs, "src")) |source| return source;
    const srcset = html.attribute(attrs, "srcset") orelse return null;
    const candidate_end = std.mem.indexOfScalar(u8, srcset, ',') orelse srcset.len;
    const candidate = std.mem.trim(u8, srcset[0..candidate_end], " \t\r\n");
    const url_end = std.mem.indexOfAny(u8, candidate, " \t\r\n") orelse candidate.len;
    return if (url_end == 0) null else candidate[0..url_end];
}

fn layoutImage(ctx: *Ctx, node: *const dom.Node, flow: *Flow, style: *const css.Computed, link_id: u8) void {
    const src = imageSource(node.attrs) orelse return;
    const maybe_picture = ctx.resources.image(src);
    if (maybe_picture == null) {
        const alt = html.attribute(node.attrs, "alt") orelse "[image]";
        addText(flow, alt, style, link_id);
        return;
    }
    const picture = maybe_picture.?;
    const available = flow.right -| flow.base_x;
    var w: usize = picture.width;
    var h: usize = picture.height;
    const attr_w = htmlPixelSize(node.attrs, "width");
    const attr_h = htmlPixelSize(node.attrs, "height");
    if (attr_w) |aw| w = aw else if (attr_h) |ah| w = @as(usize, ah) * picture.width / @max(1, picture.height);
    if (attr_h) |ah| h = ah else if (attr_w) |aw| h = @as(usize, aw) * picture.height / @max(1, picture.width);
    if (w > available) {
        h = @as(usize, h) * available / @max(1, w);
        w = available;
    }
    if (h == 0) h = 1;
    if (w == 0) w = 1;
    if (flow.line_width != 0 and flow.line_width + w > available) flushLine(flow);
    const image_id = storeImage(picture) orelse return;
    if (placement_count < placements.len) {
        placements[placement_count] = .{
            .picture = images[image_id].?,
            .x = flow.x,
            .y = flow.y,
            .w = @intCast(w),
            .h = @intCast(h),
            .link = link_id,
        };
        placement_count += 1;
    }
    flow.x +|= @intCast(w);
    flow.line_width +|= @intCast(w);
    flow.line_height = @max(flow.line_height, @as(u32, @intCast(h)));
}

fn htmlPixelSize(attrs: []const u8, name: []const u8) ?u16 {
    const raw = html.attribute(attrs, name) orelse return null;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0 or value.len > 5) return null;
    const parsed = std.fmt.parseInt(u16, value, 10) catch return null;
    return if (parsed == 0) null else @min(parsed, 4096);
}

fn layoutInline(ctx: *Ctx, index: u16, flow: *Flow, parent_style: *const css.Computed, inherited_link: u8) void {
    const node = dom.get(index);
    if (node.kind == .text) {
        addText(flow, node.text, parent_style, inherited_link);
        return;
    }
    const style = &node.style;
    if (eql(node.tag, "br")) {
        lineBreak(flow);
        return;
    }
    if (eql(node.tag, "img")) {
        layoutImage(ctx, node, flow, style, inherited_link);
        return;
    }
    if (eql(node.tag, "input")) {
        layoutInput(node, flow, style);
        return;
    }
    if (eql(node.tag, "iframe") or eql(node.tag, "video") or eql(node.tag, "audio") or eql(node.tag, "canvas")) {
        const label = if (eql(node.tag, "iframe")) "[Embedded frame]" else if (eql(node.tag, "video")) "[Video player]" else if (eql(node.tag, "audio")) "[Audio player]" else "[Canvas]";
        addText(flow, label, style, inherited_link);
        return;
    }
    var link_id = inherited_link;
    if (eql(node.tag, "a")) {
        if (html.attribute(node.attrs, "href")) |href| {
            var url: [max_url]u8 = undefined;
            if (ctx.resources.resolve(href, &url)) |len| {
                if (link_count < link_urls.len) {
                    @memcpy(link_urls[link_count][0..len], url[0..len]);
                    link_url_lens[link_count] = @intCast(len);
                    link_id = @intCast(link_count + 1);
                    link_count += 1;
                }
            }
        }
    }
    var child = node.first_child;
    while (child != dom.nil) {
        const c = dom.get(child);
        if (!c.style.hidden) {
            if (c.kind == .element and isBlock(c)) {
                flushLine(flow);
                const h = layoutBlock(ctx, child, flow.base_x, flow.y, flow.right -| flow.base_x);
                flow.y += h;
                flow.x = flow.base_x;
                flow.line_width = 0;
                flow.line_height = 14;
                flow.prev_space = true;
            } else {
                layoutInline(ctx, child, flow, style, link_id);
            }
        }
        child = c.next_sibling;
    }
}

fn layoutInput(node: *const dom.Node, flow: *Flow, style: *const css.Computed) void {
    const kind = html.attribute(node.attrs, "type") orelse "text";
    if (eql(kind, "hidden")) return;
    if (eql(kind, "checkbox")) {
        addText(flow, if (html.attribute(node.attrs, "checked") != null) "[x]" else "[ ]", style, 0);
        return;
    }
    if (eql(kind, "radio")) {
        addText(flow, if (html.attribute(node.attrs, "checked") != null) "(*)" else "( )", style, 0);
        return;
    }
    if (eql(kind, "submit") or eql(kind, "reset") or eql(kind, "button")) {
        const label = html.attribute(node.attrs, "value") orelse if (eql(kind, "submit")) "Submit" else if (eql(kind, "reset")) "Reset" else "Button";
        addText(flow, label, style, 0);
        return;
    }
    const value = html.attribute(node.attrs, "value") orelse html.attribute(node.attrs, "placeholder") orelse "________";
    addText(flow, value, style, 0);
}

fn layoutBlock(ctx: *Ctx, index: u16, x: u16, y: u32, avail_w: u16) u32 {
    const node = dom.get(index);
    const st = &node.style;
    if (eql(node.tag, "hr")) {
        node.box_x = x;
        node.box_y = y +| 6;
        node.box_w = avail_w;
        node.box_h = 2;
        node.laid_out = true;
        node.style.background = st.border_color orelse st.color orelse if (ctx.dark) @as(u24, 0x555555) else 0xcccccc;
        node.style.border_width = 0;
        return 14;
    }
    const bw: u16 = st.border_width;
    const max_border_w = avail_w -| st.margin.left -| st.margin.right;
    var border_w = max_border_w;
    if (st.width) |ww| border_w = @min(ww, max_border_w);
    if (st.width_percent) |percent| border_w = @min(@as(u16, @intCast(@as(u32, max_border_w) * percent / 100)), max_border_w);
    if (st.max_width) |mw| border_w = @min(border_w, mw);
    if (st.min_width > border_w) border_w = st.min_width;
    const content_w = border_w -| st.padding.left -| st.padding.right -| bw * 2;
    const auto_margin = if (st.margin_auto) (max_border_w -| border_w) / 2 else 0;
    const border_x = x +| st.margin.left +| auto_margin;
    const is_li = eql(node.tag, "li");
    const indent: u16 = if (is_li) 16 else 0;
    const content_x = border_x +| bw +| st.padding.left +| indent;
    const content_y = y +| st.margin.top +| bw +| st.padding.top;

    // Ordered/unordered list bookkeeping.
    const is_ol = eql(node.tag, "ol");
    const is_list = is_ol or eql(node.tag, "ul");
    if (is_list and ctx.ol_depth < ctx.ol_counters.len) {
        ctx.ol_counters[ctx.ol_depth] = 0;
        ctx.ol_depth += 1;
    }
    if (is_li and ctx.ol_depth != 0) {
        ctx.ol_counters[ctx.ol_depth - 1] +|= 1;
        const parent = dom.get(node.parent);
        if (eql(parent.tag, "ol") and st.list_style == .decimal) {
            var digits: [12]u8 = undefined;
            const marker = std.fmt.bufPrint(&digits, "{d}. ", .{ctx.ol_counters[ctx.ol_depth - 1]}) catch "1. ";
            const abs = text_len;
            @memcpy(text_pool[text_len..][0..marker.len], marker);
            text_len += marker.len;
            emitRunAt(border_x +| 2, content_y, text_pool[abs..text_len], @intCast(abs), st, 0);
        } else if (st.list_style != .none) {
            const marker: []const u8 = switch (st.list_style) {
                .circle => "o ",
                .square => "# ",
                .dash => "- ",
                else => "* ",
            };
            const abs = text_len;
            @memcpy(text_pool[text_len..][0..marker.len], marker);
            text_len += marker.len;
            emitRunAt(border_x +| 2, content_y, text_pool[abs..text_len], @intCast(abs), st, 0);
        }
    }

    const children_h = layoutChildren(ctx, index, content_x, content_y, content_w);
    var inner_h = children_h +| st.padding.top +| st.padding.bottom +| bw * 2;
    if (st.min_height > inner_h) inner_h = st.min_height;
    if (st.height) |hh| inner_h = hh;
    if (st.max_height > 0 and inner_h > st.max_height) inner_h = st.max_height;
    node.box_x = border_x;
    node.box_y = y +| st.margin.top;
    node.box_w = border_w;
    node.box_h = inner_h;
    node.laid_out = true;
    if (is_list and ctx.ol_depth != 0) ctx.ol_depth -= 1;
    return @as(u32, st.margin.top) + inner_h + st.margin.bottom;
}

fn layoutChildren(ctx: *Ctx, index: u16, x: u16, y: u32, w: u16) u32 {
    const node = dom.get(index);
    var flow = Flow{
        .base_x = x,
        .x = x,
        .y = y,
        .right = x +| w,
        .pre = node.style.white_space_nowrap,
    };
    var child = node.first_child;
    while (child != dom.nil) {
        const c = dom.get(child);
        if (!c.style.hidden) {
            if (c.kind == .element and isBlock(c)) {
                flushLine(&flow);
                const h = layoutBlock(ctx, child, x, flow.y, w);
                flow.y += h;
                flow.x = x;
                flow.line_width = 0;
                flow.line_height = 14;
                flow.prev_space = true;
            } else {
                layoutInline(ctx, child, &flow, &node.style, 0);
            }
        }
        child = c.next_sibling;
    }
    flushLine(&flow);
    return flow.y - y;
}

const style_scope_max = 32;

const StyleScope = struct {
    ancestors: [style_scope_max]css.Ancestor = undefined,
    len: usize = 0,

    fn push(self: *StyleScope, node: *const dom.Node) void {
        if (node.tag.len == 0 or self.len >= style_scope_max) return;
        self.ancestors[self.len] = .{
            .tag = node.tag,
            .id = html.attribute(node.attrs, "id") orelse "",
            .classes = html.attribute(node.attrs, "class") orelse "",
            .attrs = node.attrs,
            .is_root = std.ascii.eqlIgnoreCase(node.tag, "html"),
        };
        self.len += 1;
    }
};

const SiblingInfo = struct {
    child_index: usize = 1,
    type_index: usize = 1,
    sibling_count: usize = 1,
    prev: ?css.Ancestor = null,
};

fn siblingInfo(index: u16) SiblingInfo {
    var info = SiblingInfo{};
    const node = dom.get(index);
    if (node.parent == dom.nil) return info;
    const parent = dom.get(node.parent);
    var count: usize = 0;
    var type_count: usize = 0;
    var prev: ?css.Ancestor = null;
    var child = parent.first_child;
    while (child != dom.nil) : (child = dom.get(child).next_sibling) {
        const sib = dom.get(child);
        if (sib.kind != .element) continue;
        count += 1;
        if (std.ascii.eqlIgnoreCase(sib.tag, node.tag)) type_count += 1;
        if (child == index) {
            info.child_index = count;
            info.type_index = @max(type_count, 1);
            info.prev = prev;
        }
        prev = .{
            .tag = sib.tag,
            .id = html.attribute(sib.attrs, "id") orelse "",
            .classes = html.attribute(sib.attrs, "class") orelse "",
            .attrs = sib.attrs,
        };
    }
    info.sibling_count = @max(count, 1);
    return info;
}

fn computeStyles(sheet: *const css.Sheet, index: u16, parent_style: css.Computed, scope: *StyleScope, width: u16, height: u16) void {
    const node = dom.get(index);
    if (node.kind == .text) return;
    const id = html.attribute(node.attrs, "id") orelse "";
    const classes = html.attribute(node.attrs, "class") orelse "";
    const inline_style = html.attribute(node.attrs, "style") orelse "";
    const info = siblingInfo(index);
    const ctx = css.MatchContext{
        .tag = node.tag,
        .id = id,
        .classes = classes,
        .attrs = node.attrs,
        .child_index = info.child_index,
        .type_index = info.type_index,
        .sibling_count = info.sibling_count,
        .prev = info.prev,
        .ancestors = scope.ancestors[0..scope.len],
        .is_root = std.ascii.eqlIgnoreCase(node.tag, "html"),
    };
    node.style = sheet.compute(parent_style, &ctx, inline_style, width, height);
    if (html.attribute(node.attrs, "hidden") != null) node.style.hidden = true;
    const old_len = scope.len;
    scope.push(node);
    defer scope.len = old_len;
    var child = node.first_child;
    while (child != dom.nil) : (child = dom.get(child).next_sibling) {
        computeStyles(sheet, child, node.style, scope, width, height);
    }
}

fn collectMetadata(source: []const u8, sheet: *css.Sheet, width: u16, height: u16, resources: Resources) void {
    var tokens: html.Tokenizer = .{ .input = source };
    var external_sheets: usize = 0;
    while (tokens.next()) |token| {
        if (token != .tag or token.tag.closing) continue;
        const tag = token.tag;
        if (html.isRawText(tag.name)) {
            const content = tokens.rawText(tag.name);
            if (eql(tag.name, "style")) {
                sheet.parse(content, width, height);
            } else if (eql(tag.name, "title") and page_title_len == 0) {
                const title = std.mem.trim(u8, content, " \t\r\n");
                page_title_len = @min(title.len, page_title.len);
                for (title[0..page_title_len], 0..) |ch, index| page_title[index] = if (ch < 0x80) ch else '?';
            }
        } else if (eql(tag.name, "link") and external_sheets < 4) {
            const rel = html.attribute(tag.attributes, "rel") orelse continue;
            if (!eql(rel, "stylesheet")) continue;
            const href = html.attribute(tag.attributes, "href") orelse continue;
            external_sheets += 1;
            if (resources.stylesheet(href)) |sheet_source| sheet.parse(sheet_source, width, height);
        }
    }
}

/// Stylesheet storage lives in bss: a full rule sheet is far larger than
/// a typical app stack.
var page_sheet: css.Sheet = .{};

pub fn render(source: []const u8, width_px: u16, height_px: u16, dark: bool, resources: Resources) void {
    clear();
    document_dark = dark;
    viewport_height = height_px;
    page_sheet.dark = dark;
    page_sheet.count = 0;
    page_sheet.var_count = 0;
    collectMetadata(source, &page_sheet, width_px, height_px, resources);
    const root = dom.build(source);
    var scope = StyleScope{};
    computeStyles(&page_sheet, root, .{}, &scope, width_px, height_px);
    var ctx = Ctx{ .sheet = &page_sheet, .resources = resources, .dark = dark };
    var body = root;
    var child = dom.get(root).first_child;
    while (child != dom.nil) : (child = dom.get(child).next_sibling) {
        const c = dom.get(child);
        if (c.kind == .element and eql(c.tag, "body")) {
            body = child;
            break;
        }
        // Common case: <html><body>, so also look one level deeper.
        if (c.kind == .element) {
            var grand = c.first_child;
            while (grand != dom.nil) : (grand = dom.get(grand).next_sibling) {
                const g = dom.get(grand);
                if (g.kind == .element and eql(g.tag, "body")) {
                    body = grand;
                    break;
                }
            }
            if (body != root) break;
        }
    }
    if (body != root) {
        page_background = dom.get(body).style.background;
        content_height = layoutBlock(&ctx, body, 0, 0, width_px);
    } else {
        page_background = dom.get(root).style.background;
        content_height = layoutChildren(&ctx, root, 0, 0, width_px);
    }
    clampScroll(height_px);
}

pub fn renderPlain(input: []const u8, width_px: u16, dark: bool) void {
    clear();
    document_dark = dark;
    viewport_height = 0;
    var flow = Flow{ .base_x = 0, .x = 0, .y = 0, .right = width_px };
    const style = css.Computed{};
    addText(&flow, input, &style, 0);
    flushLine(&flow);
    content_height = flow.y;
}

fn clampScroll(height: u64) void {
    const max_scroll = content_height -| @as(u32, @intCast(height));
    page_scroll = @min(page_scroll, max_scroll);
}

pub fn scroll(lines: i32, height: u64) void {
    const delta: i64 = @as(i64, lines) * 16;
    if (delta >= 0) {
        page_scroll +|= @intCast(delta);
    } else {
        page_scroll -|= @intCast(-delta);
    }
    clampScroll(height);
}

fn screenY(page_y: u32, oy: u64, vh: u64) ?u64 {
    if (page_y < page_scroll or page_y >= @as(u32, @intCast(page_scroll)) +| @as(u32, @intCast(vh))) return null;
    return oy + (page_y - page_scroll);
}

fn drawBoxes(index: u16, ox: u64, oy: u64, vh: u64) void {
    const node = dom.get(index);
    if (node.kind == .element and node.laid_out and node.box_h != 0) {
        if (node.box_y + node.box_h >= page_scroll and node.box_y < @as(u32, @intCast(page_scroll)) +| @as(u32, @intCast(vh))) {
            if (screenY(node.box_y, oy, vh)) |sy| {
                const st = &node.style;
                const bw = st.border_width;
                if (st.background) |bg| {
                    const radius = st.border_radius -| bw;
                    canvas.fillRoundedRect(ox + node.box_x + bw, sy + bw, node.box_w -| bw * 2, node.box_h -| bw * 2, radius, cssColor(bg));
                }
                if (bw != 0) {
                    const bc = cssColor(st.border_color orelse if (document_dark) @as(u24, 0x555555) else 0xcccccc);
                    canvas.fillRect(ox + node.box_x, sy, node.box_w, bw, bc);
                    canvas.fillRect(ox + node.box_x, sy + node.box_h -| bw, node.box_w, bw, bc);
                    canvas.fillRect(ox + node.box_x, sy + bw, bw, node.box_h -| bw * 2, bc);
                    canvas.fillRect(ox + node.box_x + node.box_w -| bw, sy + bw, bw, node.box_h -| bw * 2, bc);
                }
            }
        }
    }
    var child = node.first_child;
    while (child != dom.nil) {
        drawBoxes(child, ox, oy, vh);
        child = dom.get(child).next_sibling;
    }
}

fn drawRun(run: *const TextRun, ox: u64, oy: u64, vh: u64, normal_ink: u24) void {
    const sy = screenY(run.y, oy, vh) orelse return;
    const sx = ox + run.x;
    const text = text_pool[run.start..][0..run.len];
    const ink = cssColor(if (run.style.has_color) run.style.color else normal_ink);
    const flags = run.style.flags;
    if (run.style.has_background) {
        canvas.fillRect(sx, sy, run.width, run.style.font_pixels + 2, cssColor(run.style.background));
    }
    if (flags & 2 != 0) {
        font.drawTextItalicSized(sx, sy, text, 1, run.style.font_pixels, ink);
    } else {
        font.drawTextSized(sx, sy, text, 1, run.style.font_pixels, ink);
    }
    if (flags & 1 != 0) font.drawTextSized(sx + 1, sy, text, 1, run.style.font_pixels, ink);
    if (flags & 4 != 0) canvas.fillRect(sx, sy + run.style.font_pixels + 1, run.width, 1, ink);
    if (flags & 8 != 0) canvas.fillRect(sx, sy + run.style.font_pixels / 2, run.width, 1, ink);
    if (flags & 16 != 0) canvas.fillRect(sx, sy, run.width, 1, ink);
}

pub fn draw(x: u64, y: u64, width: u64, height: u64, dark: bool) void {
    const page_dark = document_dark or dark;
    const normal_ink: u24 = if (page_dark) 0xebebeb else 0x202020;
    clampScroll(height);
    canvas.setClip(x, y, width, height);
    const background = page_background orelse if (page_dark) @as(u24, 0x222222) else 0xffffff;
    canvas.fillRect(x, y, width, height, cssColor(background));
    if (dom.nodeCount() != 0) drawBoxes(dom.root(), x, y, height);
    for (runs[0..run_count]) |*run| drawRun(run, x, y, height, normal_ink);
    for (placements[0..placement_count]) |*placed| {
        const sy = screenY(placed.y, y, height) orelse continue;
        media.drawScaled(placed.picture, x + placed.x, sy, placed.w, placed.h);
    }
    canvas.clearClip();
}

pub fn linkAt(x: u64, y: u64, width: u64, height: u64) ?[]const u8 {
    if (x >= width or y >= height) return null;
    const page_x: u16 = @intCast(x);
    const page_y = page_scroll + @as(u32, @intCast(y));
    for (runs[0..run_count]) |*run| {
        const run_h: u32 = run.style.font_pixels + 4;
        if (page_y >= run.y and page_y < run.y + run_h and page_x >= run.x and page_x < run.x + run.width) {
            if (run.link != 0) {
                const id = run.link - 1;
                return link_urls[id][0..link_url_lens[id]];
            }
            return null;
        }
    }
    for (placements[0..placement_count]) |*placed| {
        if (page_y >= placed.y and page_y < placed.y + placed.h and page_x >= placed.x and page_x < placed.x + placed.w) {
            if (placed.link != 0) {
                const id = placed.link - 1;
                return link_urls[id][0..link_url_lens[id]];
            }
            return null;
        }
    }
    return null;
}
