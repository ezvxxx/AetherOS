const std = @import("std");
const s = @import("../system/state.zig");
const canvas = @import("../graphics/canvas.zig");
const font = @import("../graphics/font.zig");

const Mode = enum { standard, scientific, units };
const Op = enum { add, sub, mul, div, power };
const Category = enum { length, mass, temperature };
var mode: Mode = .standard;
var category: Category = .length;
var value: f64 = 0;
var stored: f64 = 0;
var pending: ?Op = null;
var fresh = true;
var failed = false;
var degrees = true;
var reverse_units = false;

pub fn reset() void {
    mode = .standard;
    category = .length;
    value = 0;
    stored = 0;
    pending = null;
    fresh = true;
    failed = false;
    decimal_scale = null;
    degrees = true;
    reverse_units = false;
}

fn apply(a: f64, b: f64, op: Op) f64 {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => if (b == 0) std.math.nan(f64) else a / b,
        .power => std.math.pow(f64, a, b),
    };
}
fn check() void {
    if (!std.math.isFinite(value)) { failed = true; value = 0; }
}
fn digit(d: u8) void {
    if (fresh or failed) { value = 0; fresh = false; failed = false; }
    value = value * 10 + @as(f64, @floatFromInt(d));
    check();
}
var decimal_scale: ?f64 = null;
fn decimal() void {
    if (fresh or failed) { value = 0; fresh = false; failed = false; }
    if (decimal_scale == null) decimal_scale = 0.1;
}
fn numberDigit(d: u8) void {
    if (decimal_scale) |scale| {
        value += @as(f64, @floatFromInt(d)) * scale;
        decimal_scale = scale * 0.1;
        fresh = false;
        check();
    } else digit(d);
}
fn operation(op: Op) void {
    if (pending) |previous| {
        if (!fresh) { value = apply(stored, value, previous); check(); }
    }
    stored = value;
    pending = op;
    fresh = true;
    decimal_scale = null;
}
fn equals() void {
    if (pending) |op| { value = apply(stored, value, op); check(); }
    pending = null;
    fresh = true;
    decimal_scale = null;
}
fn unary(command: []const u8) void {
    if (std.mem.eql(u8, command, "+/-")) value = -value
    else if (std.mem.eql(u8, command, "%")) value /= 100
    else if (std.mem.eql(u8, command, "sqrt")) value = @sqrt(value)
    else if (std.mem.eql(u8, command, "x^2")) value *= value
    else if (std.mem.eql(u8, command, "1/x")) value = if (value == 0) std.math.nan(f64) else 1 / value
    else if (std.mem.eql(u8, command, "pi")) value = std.math.pi
    else if (std.mem.eql(u8, command, "e")) value = std.math.e
    else if (std.mem.eql(u8, command, "ln")) value = @log(value)
    else if (std.mem.eql(u8, command, "log")) value = @log10(value)
    else {
        const angle = if (degrees) value * (std.math.pi / 180.0) else value;
        if (std.mem.eql(u8, command, "sin")) value = @sin(angle)
        else if (std.mem.eql(u8, command, "cos")) value = @cos(angle)
        else if (std.mem.eql(u8, command, "tan")) value = @tan(angle);
    }
    check();
    fresh = true;
    decimal_scale = null;
}
fn action(label: []const u8) void {
    if (label.len == 1 and label[0] >= '0' and label[0] <= '9') return numberDigit(label[0] - '0');
    if (std.mem.eql(u8, label, ".")) return decimal();
    if (std.mem.eql(u8, label, "C")) { resetValue(); return; }
    if (std.mem.eql(u8, label, "=")) return equals();
    if (std.mem.eql(u8, label, "+")) return operation(.add);
    if (std.mem.eql(u8, label, "-")) return operation(.sub);
    if (std.mem.eql(u8, label, "*")) return operation(.mul);
    if (std.mem.eql(u8, label, "/")) return operation(.div);
    if (std.mem.eql(u8, label, "x^y")) return operation(.power);
    unary(label);
}
fn resetValue() void {
    value = 0; stored = 0; pending = null; fresh = true; failed = false; decimal_scale = null;
}
pub fn key(ch: u8) bool {
    if (mode == .units and ch != 'c' and ch != 'C') {
        if (ch >= '0' and ch <= '9') { numberDigit(ch - '0'); return true; }
        if (ch == '.') { decimal(); return true; }
        return false;
    }
    if ((ch >= '0' and ch <= '9') or ch == '.' or ch == '+' or ch == '-' or ch == '*' or ch == '/' or ch == '=') {
        action(&[_]u8{ch}); return true;
    }
    if (ch == '\n' or ch == '\r') { equals(); return true; }
    if (ch == 'c' or ch == 'C') { resetValue(); return true; }
    if (ch == 8) {
        if (!fresh) { value = @trunc(value / 10); decimal_scale = null; }
        return true;
    }
    return false;
}

const standard = [_][]const u8{ "C", "+/-", "%", "/", "7", "8", "9", "*", "4", "5", "6", "-", "1", "2", "3", "+", "0", ".", "=" };
const scientific = [_][]const u8{ "sin", "cos", "tan", "sqrt", "ln", "log", "x^2", "x^y", "pi", "e", "1/x", "%"};
const Layout = struct { x: u64, y: u64, w: u64, h: u64 };
fn keyLayout(i: usize) Layout {
    const col = i % 4;
    const row = i / 4;
    return .{ .x = 16 + @as(u64, @intCast(col)) * 76, .y = 106 + @as(u64, @intCast(row)) * 48, .w = 70, .h = 42 };
}
fn sciLayout(i: usize) Layout {
    return .{ .x = 328 + @as(u64, @intCast(i % 3)) * 64, .y = 106 + @as(u64, @intCast(i / 3)) * 48, .w = 58, .h = 42 };
}
fn hit(b: Layout, x: u64, y: u64) bool { return x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h; }
pub fn click(x: u64, y: u64) void {
    if (y >= 38 and y < 70) {
        if (x >= 16 and x < 122) mode = .standard
        else if (x >= 128 and x < 234) mode = .scientific
        else if (x >= 240 and x < 346) mode = .units;
        resetValue(); return;
    }
    if (mode == .units) {
        if (y >= 150 and y < 190) {
            if (x < 112) category = .length else if (x < 214) category = .mass else category = .temperature;
            reverse_units = false; resetValue();
        } else if (y >= 220 and y < 268) reverse_units = !reverse_units
        else if (y >= 280 and y < 320 and x < 120) resetValue();
        return;
    }
    if (mode == .scientific and x >= 328 and y >= 304 and y < 346) { degrees = !degrees; return; }
    for (standard, 0..) |label, i| if (hit(keyLayout(i), x, y)) { action(label); return; };
    if (mode == .scientific) for (scientific, 0..) |label, i| if (hit(sciLayout(i), x, y)) { action(label); return; };
}
fn formatValue(buf: []u8, n: f64) []const u8 {
    if (!std.math.isFinite(n)) return "Error";
    return std.fmt.bufPrint(buf, "{d:.8}", .{n}) catch "Overflow";
}
fn converted() f64 {
    return switch (category) {
        .length => if (reverse_units) value / 1000 else value * 1000,
        .mass => if (reverse_units) value / 1000 else value * 1000,
        .temperature => if (reverse_units) (value - 32) * 5 / 9 else value * 9 / 5 + 32,
    };
}
pub fn draw(win: s.Window) void {
    const ink = if (s.dark_theme) canvas.color(242, 243, 246) else canvas.color(30, 32, 38);
    const surface = if (s.dark_theme) canvas.color(47, 49, 55) else canvas.color(230, 232, 237);
    const accent = if (s.dark_theme) canvas.color(43, 102, 103) else canvas.color(167, 221, 215);
    const x = win.x; const y = win.y;
    const tabs = [_][]const u8{ "Standard", "Scientific", "Units" };
    const modes = [_]Mode{ .standard, .scientific, .units };
    for (tabs, 0..) |label, i| {
        const tx = x + 16 + @as(u64, @intCast(i)) * 112;
        canvas.fillRoundedRect(tx, y + 38, 106, 30, 7, if (mode == modes[i]) accent else surface);
        font.drawTextCentered(tx, y + 38, 106, 30, label, 1, ink);
    }
    var buf: [64]u8 = undefined;
    const display = if (failed) "Error" else formatValue(&buf, value);
    font.drawText(x + 20, y + 80, display, 2, ink);
    if (mode == .units) {
        const cats = [_][]const u8{ "Length", "Mass", "Temperature" };
        const kinds = [_]Category{ .length, .mass, .temperature };
        for (cats, 0..) |label, i| {
            const tx = x + 16 + @as(u64, @intCast(i)) * 102;
            canvas.fillRoundedRect(tx, y + 150, 96, 38, 7, if (category == kinds[i]) accent else surface);
            font.drawTextCentered(tx, y + 150, 96, 38, label, 1, ink);
        }
        const from = switch (category) { .length => if (reverse_units) "Meters" else "Kilometers", .mass => if (reverse_units) "Grams" else "Kilograms", .temperature => if (reverse_units) "Fahrenheit" else "Celsius" };
        const to = switch (category) { .length => if (reverse_units) "Kilometers" else "Meters", .mass => if (reverse_units) "Kilograms" else "Grams", .temperature => if (reverse_units) "Celsius" else "Fahrenheit" };
        font.drawText(x + 20, y + 204, from, 1, ink);
        canvas.fillRoundedRect(x + 16, y + 220, 110, 42, 8, surface);
        font.drawTextCentered(x + 16, y + 220, 110, 42, "Swap", 1, ink);
        font.drawText(x + 20, y + 276, to, 1, ink);
        var out: [64]u8 = undefined;
        font.drawText(x + 20, y + 294, formatValue(&out, converted()), 2, ink);
        canvas.fillRoundedRect(x + 16, y + 330, 110, 38, 8, surface);
        font.drawTextCentered(x + 16, y + 330, 110, 38, "Clear", 1, ink);
        return;
    }
    for (standard, 0..) |label, i| drawKey(x, y, keyLayout(i), label, if (i < 4 or i == 7 or i == 11 or i == 15 or i == 18) accent else surface, ink);
    if (mode == .scientific) {
        for (scientific, 0..) |label, i| drawKey(x, y, sciLayout(i), label, surface, ink);
        canvas.fillRoundedRect(x + 328, y + 304, 186, 42, 7, accent);
        font.drawTextCentered(x + 328, y + 304, 186, 42, if (degrees) "Degrees" else "Radians", 1, ink);
    }
}
fn drawKey(x: u64, y: u64, b: Layout, label: []const u8, bg: u32, ink: u32) void {
    canvas.fillRoundedRect(x + b.x, y + b.y, b.w, b.h, 8, bg);
    font.drawTextCentered(x + b.x, y + b.y, b.w, b.h, label, 1, ink);
}
