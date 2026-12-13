//! Modern VirtIO PCI GPU 2D scanout. Rendering remains in the CPU canvas;
//! resources, transfer and flush are submitted through the device control queue.
const pci = @import("pci.zig");
const vm = @import("../memory/vm.zig");
const s = @import("../system/state.zig");
const trace = @import("../system/panic.zig").trace;
const Desc = extern struct { address: u64 = 0, length: u32 = 0, flags: u16 = 0, next: u16 = 0 };
var desc: [8]Desc align(4096) = @splat(.{});
var avail: [12]u16 align(4096) = @splat(0);
var used: [20]u32 align(4096) = @splat(0);
var request: [128]u32 align(64) = @splat(0);
var response: [512]u32 align(64) = @splat(0);
var backing: [32 * 1024 * 1024]u8 align(4096) = undefined;
var common: u64 = 0;
var notify: u64 = 0;
var active = false;
var virgl_feature = false;
var context_ready = false;
var submitted: u16 = 0;
var completed: u16 = 0;
var fence: u64 = 0;
var scanout: u32 = 0;
fn ptr(comptime T: type, address: u64) *volatile T {
    return @ptrFromInt(address);
}
fn readCfg(d: pci.Device, o: u8) u32 {
    return pci.readConfig(d.bus, d.slot, d.function, o);
}
fn cfgByte(d: pci.Device, o: u8) u8 {
    return @truncate(readCfg(d, o) >> @as(u5, @intCast((o & 3) * 8)));
}
fn command(kind: u32, length: u32, expected: u32) bool {
    request[0] = kind;
    request[1] = 1;
    fence +%= 1;
    request[2] = @truncate(fence);
    request[3] = @truncate(fence >> 32);
    @memset(&response, 0);
    desc[0] = .{ .address = @intFromPtr(&request), .length = length, .flags = 1, .next = 1 };
    desc[1] = .{ .address = @intFromPtr(&response), .length = @sizeOf(@TypeOf(response)), .flags = 2 };
    avail[2 + submitted % 8] = 0;
    submitted +%= 1;
    @atomicStore(u16, &avail[1], submitted, .release);
    ptr(u16, notify).* = 0;
    for (0..10_000_000) |_| {
        const index_ptr: *volatile u16 = @ptrFromInt(@intFromPtr(&used) + 2);
        if (index_ptr.* != completed) {
            asm volatile ("lfence" ::: .{ .memory = true });
            completed +%= 1;
            const header: *volatile [4]u32 = @ptrCast(&response);
            return header[0] == expected and header[2] == @as(u32, @truncate(fence));
        }
        asm volatile ("pause");
    }
    trace("virtio-gpu: control queue timeout");
    return false;
}
pub fn init() bool {
    const device = blk: {
        for (pci.devices()) |d| if (d.vendor_id == 0x1af4 and d.device_id == 0x1050) break :blk d;
        return false;
    };
    var cap = cfgByte(device, 0x34) & 0xfc;
    var notify_multiplier: u32 = 0;
    var notify_base: u64 = 0;
    for (0..48) |_| {
        if (cap < 0x40 or cap > 0xec) break;
        const next = cfgByte(device, cap + 1) & 0xfc;
        if (cfgByte(device, cap) == 9 and cfgByte(device, cap + 2) >= 16) {
            const kind = cfgByte(device, cap + 3);
            if (kind == 1 or kind == 2) {
                const bar = cfgByte(device, cap + 4);
                const offset = readCfg(device, cap + 8);
                const length = readCfg(device, cap + 12);
                const base = pci.barAddress(device, bar);
                if (base != 0 and length >= @as(u32, if (kind == 1) 56 else 2) and length <= 1024 * 1024) {
                    const mapping = vm.mapMmio(base + offset, length) orelse return false;
                    if (kind == 1) common = @intFromPtr(mapping) else {
                        notify_base = @intFromPtr(mapping);
                        if (cap <= 0xe8 and cfgByte(device, cap + 2) >= 20) notify_multiplier = readCfg(device, cap + 16);
                    }
                }
            }
        }
        cap = next;
    }
    if (common == 0 or notify_base == 0) return false;
    pci.enableMemoryAndBusMaster(device);
    ptr(u8, common + 20).* = 0;
    for (0..1_000_000) |_| {
        if (ptr(u8, common + 20).* == 0) break;
        asm volatile ("pause");
    } else return false;
    ptr(u8, common + 20).* = 3;
    ptr(u32, common).* = 0;
    virgl_feature = (ptr(u32, common + 4).* & 1) != 0;
    ptr(u32, common).* = 1;
    if ((ptr(u32, common + 4).* & 1) == 0) return false;
    ptr(u32, common + 8).* = 0;
    ptr(u32, common + 12).* = if (virgl_feature) 1 else 0;
    ptr(u32, common + 8).* = 1;
    ptr(u32, common + 12).* = 1;
    ptr(u8, common + 20).* = 11;
    if ((ptr(u8, common + 20).* & 8) == 0) return false;
    ptr(u16, common + 22).* = 0;
    if (ptr(u16, common + 24).* < 8) return false;
    ptr(u16, common + 24).* = 8;
    ptr(u16, common + 26).* = 0xffff;
    avail[0] = 1; // Poll the used ring; suppress queue interrupts.
    ptr(u64, common + 32).* = @intFromPtr(&desc);
    ptr(u64, common + 40).* = @intFromPtr(&avail);
    ptr(u64, common + 48).* = @intFromPtr(&used);
    notify = notify_base + @as(u64, ptr(u16, common + 30).*) * notify_multiplier;
    ptr(u16, common + 28).* = 1;
    ptr(u8, common + 20).* = 15;
    @memset(&request, 0);
    if (!command(0x100, 24, 0x1101)) return false;
    var found = false;
    for (0..16) |i| {
        if (response[6 + i * 6 + 4] != 0) {
            scanout = @intCast(i);
            found = true;
            break;
        }
    }
    if (!found) return false;
    const length = s.fb.pitch * s.fb.height;
    if (length == 0 or length > backing.len or s.fb.pitch % 4 != 0) return false;
    @memset(&request, 0);
    request[6] = 1;
    request[7] = if (s.fb.red_mask_shift == 16) 2 else if (s.fb.red_mask_shift == 0) 134 else return false;
    request[8] = @intCast(s.fb.pitch / 4);
    request[9] = @intCast(s.fb.height);
    if (!command(0x101, 40, 0x1100)) return false;
    @memset(&request, 0);
    request[6] = 1;
    request[7] = 1;
    const address = @intFromPtr(&backing);
    request[8] = @truncate(address);
    request[9] = @truncate(address >> 32);
    request[10] = @intCast(length);
    if (!command(0x106, 48, 0x1100)) return false;
    const original: [*]const u8 = @ptrCast(s.fb.address orelse return false);
    @memcpy(backing[0..@intCast(length)], original[0..@intCast(length)]);
    @memset(&request, 0);
    request[8] = @intCast(s.fb.width);
    request[9] = @intCast(s.fb.height);
    request[10] = scanout;
    request[11] = 1;
    if (!command(0x103, 48, 0x1100)) return false;
    s.fb.address = @ptrCast(&backing);
    active = true;
    flush(0, 0, s.fb.width, s.fb.height);
    if (virgl_feature) {
        @memset(&request, 0);
        request[4] = 1; // 3D context ID.
        request[6] = 8; // Debug name length.
        const name: [*]u8 = @ptrCast(&request);
        @memcpy(name[32..40], "AetherOS");
        context_ready = command(0x200, 96, 0x1100);
        trace(if (context_ready) "virtio-gpu: VirGL context created" else "virtio-gpu: VirGL context creation failed");
    }
    trace("virtio-gpu: 2D scanout active");
    return active;
}
pub fn flush(x: u64, y: u64, width: u64, height: u64) void {
    if (!active or x >= s.fb.width or y >= s.fb.height) return;
    const w = @min(width, s.fb.width - x);
    const h = @min(height, s.fb.height - y);
    if (w == 0 or h == 0) return;
    @memset(&request, 0);
    request[6] = @intCast(x);
    request[7] = @intCast(y);
    request[8] = @intCast(w);
    request[9] = @intCast(h);
    const offset = y * s.fb.pitch + x * 4;
    request[10] = @truncate(offset);
    request[11] = @truncate(offset >> 32);
    request[12] = 1;
    if (!command(0x105, 56, 0x1100)) {
        active = false;
        trace("virtio-gpu: transfer failed");
        return;
    }
    @memset(&request, 0);
    request[6] = @intCast(x);
    request[7] = @intCast(y);
    request[8] = @intCast(w);
    request[9] = @intCast(h);
    request[10] = 1;
    if (!command(0x104, 48, 0x1100)) {
        active = false;
        trace("virtio-gpu: flush failed");
    }
}
pub fn isActive() bool {
    return active;
}
pub fn hasVirglContext() bool { return context_ready; }
