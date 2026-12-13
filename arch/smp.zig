//! MADT-discovered xAPIC startup and bounded parallel kernel work.
const acpi = @import("../drivers/acpi.zig");
const vm = @import("../memory/vm.zig");
const trace = @import("../system/panic.zig").trace;
const max_cpus = 16;
extern const ap_trampoline_start: u8;
extern const ap_trampoline_end: u8;
var stacks: [max_cpus][32768]u8 align(16) = undefined;
var online: [max_cpus]u32 = @splat(0);
var jobs: [max_cpus]Job = @splat(.{});
var lapic: u64 = 0;
var count: usize = 1;
var apic_ids: [max_cpus]u8 = @splat(0);
pub export var aether_ap_lapic_eoi: u64 = 0;
const Gate = packed struct { low: u16 = 0, selector: u16 = 0x18, ist: u8 = 0, attributes: u8 = 0x8e, mid: u16 = 0, high: u32 = 0, reserved: u32 = 0 };
var ap_idt: [256]Gate align(16) = @splat(.{});
extern fn aether_ap_wake() callconv(.c) void;
extern fn aether_ap_spurious() callconv(.c) void;
fn gate(address: usize) Gate {
    return .{ .low = @truncate(address), .mid = @truncate(address >> 16), .high = @truncate(address >> 32) };
}
const Job = struct { state: u32 = 0, destination: usize = 0, source: usize = 0, length: usize = 0, callback: ?*const fn (usize) void = null, argument: usize = 0 };
fn reg(offset: u64) *volatile u32 {
    return @ptrFromInt(lapic + offset);
}
fn delay() void {
    for (0..1_000_000) |_| asm volatile ("pause");
}
fn ipi(id: u8, value: u32) bool {
    for (0..1_000_000) |_| {
        if ((reg(0x300).* & 0x1000) == 0) break;
        asm volatile ("pause");
    } else return false;
    reg(0x310).* = @as(u32, id) << 24;
    reg(0x300).* = value;
    return true;
}
fn entry(index: usize) callconv(.c) noreturn {
    const idtr = packed struct { limit: u16, base: u64 }{ .limit = @sizeOf(@TypeOf(ap_idt)) - 1, .base = @intFromPtr(&ap_idt) };
    asm volatile ("lidt (%[idtr])"
        :
        : [idtr] "r" (&idtr),
        : .{ .memory = true });
    reg(0xf0).* = 0x1ff;
    @atomicStore(u32, &online[index], 1, .release);
    while (true) {
        asm volatile ("cli");
        if (@atomicLoad(u32, &jobs[index].state, .acquire) == 1) {
            const job = &jobs[index];
            if (job.callback) |callback| {
                callback(job.argument);
            } else {
                const dst: [*]u8 = @ptrFromInt(job.destination);
                const src: [*]const u8 = @ptrFromInt(job.source);
                @memcpy(dst[0..job.length], src[0..job.length]);
            }
            @atomicStore(u32, &job.state, 0, .release);
        } else asm volatile ("sti; hlt" ::: .{ .memory = true });
    }
}
pub fn init() void {
    const madt = acpi.findTable("APIC") orelse {
        trace("smp: no MADT; single CPU");
        return;
    };
    const bytes: [*]const u8 = @ptrFromInt(madt);
    const len = read32(bytes, 4);
    if (len < 44) return;
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (@as(u32, 1)),
          [sub] "{ecx}" (@as(u32, 0)),
    );
    if ((d & (1 << 9)) == 0) return;
    const bsp: u8 = @truncate(b >> 24);
    lapic = @intFromPtr(vm.mapMmio(read32(bytes, 36), 4096) orelse return);
    aether_ap_lapic_eoi = lapic + 0xb0;
    ap_idt[0xf1] = gate(@intFromPtr(&aether_ap_wake));
    ap_idt[0xff] = gate(@intFromPtr(&aether_ap_spurious));
    reg(0xf0).* = 0x1ff;
    const blob_len = @intFromPtr(&ap_trampoline_end) - @intFromPtr(&ap_trampoline_start);
    if (blob_len > 0xf00 or vm.currentRoot() > 0xffff_ffff) return;
    const target: [*]u8 = @ptrFromInt(0x8000);
    const blob: [*]const u8 = @ptrCast(&ap_trampoline_start);
    @memcpy(target[0..blob_len], blob[0..blob_len]);
    var off: usize = 44;
    while (off + 2 <= len and count < max_cpus) {
        const n = bytes[off + 1];
        if (n < 2 or off + n > len) break;
        if (bytes[off] == 0 and n >= 8 and (read32(bytes, off + 4) & 1) != 0 and bytes[off + 3] != bsp) {
            const id = bytes[off + 3];
            apic_ids[count] = id;
            const mail: *volatile [4]u64 = @ptrFromInt(0x8f00);
            mail.* = .{ vm.currentRoot(), @intFromPtr(&stacks[count]) + 32768, @intFromPtr(&entry), count };
            if (!ipi(id, 0xc500)) break;
            delay();
            if (!ipi(id, 0x8500)) break;
            delay();
            if (!ipi(id, 0x608)) break;
            delay();
            if (@atomicLoad(u32, &online[count], .acquire) == 0) {
                _ = ipi(id, 0x608);
                delay();
            }
            if (@atomicLoad(u32, &online[count], .acquire) == 0) {
                trace("smp: AP startup timed out; stopping startup");
                break;
            }
            count += 1;
        }
        off += n;
    }
    trace(if (count > 1) "smp: secondary CPUs online; parallel graphics copies enabled" else "smp: single CPU online");
}
fn read32(p: [*]const u8, o: usize) u32 {
    return @as(u32, p[o]) | (@as(u32, p[o + 1]) << 8) | (@as(u32, p[o + 2]) << 16) | (@as(u32, p[o + 3]) << 24);
}
pub fn onlineCount() usize {
    return count;
}
pub fn copy(destination: []u8, source: []const u8) void {
    if (count == 1 or source.len < 256 * 1024) {
        @memcpy(destination, source);
        return;
    }
    const chunk = source.len / count;
    for (1..count) |i| {
        jobs[i].callback = null;
        jobs[i].destination = @intFromPtr(destination.ptr) + i * chunk;
        jobs[i].source = @intFromPtr(source.ptr) + i * chunk;
        jobs[i].length = if (i == count - 1) source.len - i * chunk else chunk;
        @atomicStore(u32, &jobs[i].state, 1, .release);
        _ = ipi(apic_ids[i], 0xf1);
    }
    @memcpy(destination[0..chunk], source[0..chunk]);
    for (1..count) |i| {
        while (@atomicLoad(u32, &jobs[i].state, .acquire) != 0) asm volatile ("pause");
    }
}

/// Run independent, bounded kernel jobs on secondary CPUs and join before
/// returning. Callbacks must touch only their own task data and must not call
/// the filesystem, UI, allocator, or shared device drivers.
pub fn runIndependent(length: usize, callback: *const fn (usize) void) void {
    var next: usize = 0;
    while (next < length) {
        const batch_size = @min(length - next, count);
        for (1..batch_size) |i| {
            jobs[i].argument = next + i;
            jobs[i].callback = callback;
            @atomicStore(u32, &jobs[i].state, 1, .release);
            _ = ipi(apic_ids[i], 0xf1);
        }
        callback(next);
        for (1..batch_size) |i| {
            while (@atomicLoad(u32, &jobs[i].state, .acquire) != 0) asm volatile ("pause");
        }
        next += batch_size;
    }
}
