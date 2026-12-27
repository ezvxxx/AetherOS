//! Small round-robin scheduler for isolated ring-3 processes.
//! The first user ABI provides write, yield, and exit system calls.
const gdt = @import("../arch/gdt.zig");
const pmm = @import("../memory/pmm.zig");
const vm = @import("../memory/vm.zig");
const system = @import("../system/state.zig");
const posix_fs = @import("posix_fs.zig");

const page_size: u64 = pmm.page_size;
const user_code: u64 = 0x0000008000000000;
const user_limit: u64 = 0x0000010000000000;
const user_stack: u64 = user_limit - page_size;
const user_stack_top: u64 = user_stack + page_size;
const kernel_stack_size = 65536;
const process_capacity = 4;
const batch_capacity = process_capacity;
const demo_count = 2;
const max_elf_pages = 256;
const max_elf_segments = 16;

const UserRegion = struct { start: u64, end: u64, readable: bool, writable: bool = false };

const Message = struct {
    sender: u32 = 0,
    len: u8 = 0,
    data: [64]u8 = @splat(0),
};

const ProcessState = enum { free, ready, running, exited };

const SyscallFrame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

const MappedPage = struct { virtual: u64, physical: u64 };

const Process = struct {
    pid: u32 = 0,
    state: ProcessState = .free,
    root: u64 = 0,
    code_page: u64 = 0,
    stack_page: u64 = 0,
    code_mapped: bool = false,
    stack_mapped: bool = false,
    regions: [max_elf_segments + 1]UserRegion = undefined,
    region_count: usize = 0,
    kernel_stack: [kernel_stack_size]u8 align(16) = @splat(0),
    frame: ?*SyscallFrame = null,
    name: [16]u8 = @splat(0),
    name_len: usize = 0,
    syscall_count: u32 = 0,
    yield_count: u32 = 0,
    exit_code: u64 = 0,
    deadline_reached: bool = false,
    ipc_enabled: bool = false,
    capabilities: u32 = 0,
    limits: Limits = .{},
    output_used: usize = 0,
    started_tick: u64 = 0,
    fx: [512]u8 align(16) = @splat(0),
    fx_ready: bool = false,
    preemptions: u64 = 0,
    inbox: [8]Message = @splat(.{}),
    inbox_len: usize = 0,
    descriptors: posix_fs.Table = .{},
};

var processes: [process_capacity]Process = @splat(.{});
var batch: [batch_capacity]usize = @splat(0);
var batch_count: usize = 0;
var current_slot: usize = 0;
var kernel_root: u64 = 0;
var next_pid: u32 = 1;
var output: [512]u8 = @splat(0);
var output_len: usize = 0;
var process_list_buffer: [512]u8 = @splat(0);
var process_list_len: usize = 0;
pub var last_fault_vector: u64 = 0;
pub var last_fault_address: u64 = 0;
pub var user_fault_count: u64 = 0;

pub const Capability = struct {
    pub const output: u32 = 1 << 0;
    pub const scheduling: u32 = 1 << 1;
    pub const identity: u32 = 1 << 2;
    pub const clock: u32 = 1 << 3;
    pub const ipc: u32 = 1 << 4;
    pub const fs_read: u32 = 1 << 5;
    pub const fs_write: u32 = 1 << 6;
    pub const all: u32 = Capability.output | scheduling | identity | clock | ipc | fs_read | fs_write;
};

pub const Limits = struct {
    pages: usize = max_elf_pages,
    syscalls: u32 = 100_000,
    output_bytes: usize = 512,
    wall_ticks: u64 = 1000, // PIT ticks, approximately 10 seconds.
};

pub const Launch = struct {
    name: []const u8,
    image: []const u8,
    capabilities: u32 = Capability.output | Capability.scheduling | Capability.identity | Capability.clock | Capability.fs_read,
    limits: Limits = .{},
};

pub const Syscall = struct {
    pub const write: u64 = 1;
    pub const yield: u64 = 2;
    pub const exit: u64 = 3;
    pub const get_pid: u64 = 4;
    pub const uptime_ticks: u64 = 5;
    // send(pid, user_ptr, length); receive(user_ptr, capacity, sender_ptr)
    pub const ipc_send: u64 = 6;
    pub const ipc_receive: u64 = 7;
};

/// The syscall return stub restores this kernel continuation when a batch exits.
pub export var aether_user_kernel_rsp: u64 = 0;
extern fn aether_enter_user(rip: u64, rsp: u64, fx: [*]const u8) callconv(.c) void;
extern fn aether_clean_fx(destination: [*]u8) callconv(.c) void;

const user_code_template = [_]u8{
    0xb8, 2, 0, 0, 0, // mov eax, SYS_YIELD
    0xcd, 0x80, // int 0x80
    0xb8, 1, 0, 0, 0, // mov eax, SYS_WRITE
    0x48, 0x8d, 0x3d, 0, 0, 0, 0, // lea rdi, [rip + message]
    0xbe, 0, 0, 0, 0, // mov esi, message length
    0xcd, 0x80, // int 0x80
    0xb8, 5, 0, 0, 0, // mov eax, SYS_UPTIME
    0xcd, 0x80,
    0xb8, 4, 0, 0, 0, // mov eax, SYS_GETPID
    0xcd, 0x80,
    0x48, 0x89, 0xc7, // mov rdi, rax (exit status = PID)
    0xb8, 3, 0, 0, 0, // mov eax, SYS_EXIT
    0xcd, 0x80, // int 0x80
    0xeb, 0xfe, // unreachable safety loop
};
const user_message_offset: usize = 64;

fn stackTop(process: *Process) u64 {
    const raw = @intFromPtr(&process.kernel_stack) + process.kernel_stack.len;
    return raw & ~@as(u64, 15);
}

fn setName(process: *Process, name: []const u8) void {
    @memset(&process.name, 0);
    process.name_len = @min(name.len, process.name.len);
    @memcpy(process.name[0..process.name_len], name[0..process.name_len]);
}

fn cleanupProcess(process: *Process) void {
    if (process.root != 0) vm.destroyAddressSpace(process.root);
    if (process.code_page != 0 and !process.code_mapped) pmm.freePage(process.code_page);
    if (process.stack_page != 0 and !process.stack_mapped) pmm.freePage(process.stack_page);
    process.root = 0;
    process.code_page = 0;
    process.stack_page = 0;
    process.code_mapped = false;
    process.stack_mapped = false;
    process.frame = null;
    process.region_count = 0;
}

fn discardProcess(process: *Process) void {
    cleanupProcess(process);
    process.state = .free;
    process.pid = 0;
}

fn readLe16(bytes: []const u8, offset: usize) u16 {
    return @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8);
}

fn readLe32(bytes: []const u8, offset: usize) u32 {
    return @as(u32, bytes[offset]) | (@as(u32, bytes[offset + 1]) << 8) |
        (@as(u32, bytes[offset + 2]) << 16) | (@as(u32, bytes[offset + 3]) << 24);
}

fn readLe64(bytes: []const u8, offset: usize) u64 {
    return @as(u64, readLe32(bytes, offset)) | (@as(u64, readLe32(bytes, offset + 4)) << 32);
}

fn findMappedPage(pages: []const MappedPage, virtual: u64) ?u64 {
    for (pages) |page| if (page.virtual == virtual) return page.physical;
    return null;
}

fn initializeUserFrame(process: *Process, entry: u64, stack_pointer: u64) void {
    const frame_address = stackTop(process) - @sizeOf(SyscallFrame);
    const frame: *SyscallFrame = @ptrFromInt(frame_address);
    frame.* = .{
        .r15 = 0, .r14 = 0, .r13 = 0, .r12 = 0, .r11 = 0, .r10 = 0, .r9 = 0, .r8 = 0,
        .rbp = 0, .rdi = 0, .rsi = 0, .rdx = 0, .rcx = 0, .rbx = 0, .rax = 0,
        .rip = entry, .cs = gdt.user_code_selector, .rflags = 0x202,
        .rsp = stack_pointer, .ss = gdt.user_data_selector,
    };
    process.frame = frame;
}

/// Load a bounded, statically linked ELF64 x86-64 executable into its own
/// address space. Dynamic linking, relocations and interpreters are unsupported.
fn loadElfProcess(process: *Process, pid: u32, name: []const u8, image: []const u8, limits: Limits) bool {
    process.* = .{};
    aether_clean_fx(&process.fx);
    process.fx_ready = true;
    process.limits = limits;
    process.pid = pid;
    process.state = .ready;
    setName(process, name);
    if (image.len < 64 or !@import("std").mem.eql(u8, image[0..4], "\x7fELF") or
        image[4] != 2 or image[5] != 1 or image[6] != 1 or
        readLe16(image, 16) != 2 or readLe16(image, 18) != 62 or readLe32(image, 20) != 1 or
        readLe16(image, 52) != 64 or readLe16(image, 54) != 56)
        return false;

    const entry = readLe64(image, 24);
    const ph_offset = readLe64(image, 32);
    const ph_count: usize = readLe16(image, 56);
    if (ph_count == 0 or ph_count > max_elf_segments) return false;
    const table_length: u64 = @as(u64, @intCast(ph_count)) * 56;
    const image_length: u64 = @intCast(image.len);
    if (ph_offset > image_length or table_length > image_length - ph_offset) return false;
    const table_start: usize = @intCast(ph_offset);

    process.root = vm.createAddressSpace() orelse return false;
    var mapped_pages: [max_elf_pages]MappedPage = undefined;
    var mapped_count: usize = 0;
    var saw_load_segment = false;
    var entry_is_executable = false;
    const user_image_limit = user_stack - 16 * page_size;

    for (0..ph_count) |index| {
        const ph = table_start + index * 56;
        const kind = readLe32(image, ph);
        if (kind == 2 or kind == 3 or kind == 7) { // No PT_DYNAMIC, PT_INTERP, or PT_TLS.
            cleanupProcess(process);
            return false;
        }
        if (kind != 1) continue; // PT_LOAD only.
        const flags = readLe32(image, ph + 4);
        const file_offset = readLe64(image, ph + 8);
        const virtual = readLe64(image, ph + 16);
        const file_size = readLe64(image, ph + 32);
        const memory_size = readLe64(image, ph + 40);
        if (memory_size == 0) continue;
        if ((flags & 4) == 0 or file_size > memory_size or file_offset > image_length or file_size > image_length - file_offset) {
            cleanupProcess(process);
            return false;
        }
        if (virtual < user_code or virtual >= user_image_limit or memory_size > user_image_limit - virtual) {
            cleanupProcess(process);
            return false;
        }
        const segment_end = virtual + memory_size;
        const page_start = virtual & ~(page_size - 1);
        const page_end = (segment_end + (page_size - 1)) & ~(page_size - 1);
        if (page_end < segment_end) {
            cleanupProcess(process);
            return false;
        }
        const writable = (flags & 2) != 0;
        const executable = (flags & 1) != 0;
        // Keep user mappings W^X: executable pages cannot also be writable.
        if (writable and executable) {
            cleanupProcess(process);
            return false;
        }
        if (process.region_count >= max_elf_segments) {
            cleanupProcess(process);
            return false;
        }
        process.regions[process.region_count] = .{ .start = virtual, .end = segment_end, .readable = true, .writable = writable };
        process.region_count += 1;

        var page_virtual = page_start;
        while (page_virtual < page_end) : (page_virtual += page_size) {
            if (mapped_count + 1 >= @min(max_elf_pages, limits.pages) or findMappedPage(mapped_pages[0..mapped_count], page_virtual) != null) {
                cleanupProcess(process);
                return false;
            }
            const physical = pmm.allocatePage() orelse {
                cleanupProcess(process);
                return false;
            };
            const page: [*]u8 = @ptrFromInt(vm.physicalToVirtual(physical));
            @memset(page[0..@intCast(page_size)], 0);
            if (!vm.mapUserPagePermissions(process.root, page_virtual, physical, writable, executable)) {
                pmm.freePage(physical);
                cleanupProcess(process);
                return false;
            }
            mapped_pages[mapped_count] = .{ .virtual = page_virtual, .physical = physical };
            mapped_count += 1;
        }

        var copied: u64 = 0;
        while (copied < file_size) {
            const destination_virtual = virtual + copied;
            const destination_page = destination_virtual & ~(page_size - 1);
            const page_offset: usize = @intCast(destination_virtual - destination_page);
            const amount: usize = @intCast(@min(page_size - @as(u64, @intCast(page_offset)), file_size - copied));
            const physical = findMappedPage(mapped_pages[0..mapped_count], destination_page) orelse {
                cleanupProcess(process);
                return false;
            };
            const destination: [*]u8 = @ptrFromInt(vm.physicalToVirtual(physical));
            const source_offset: usize = @intCast(file_offset + copied);
            @memcpy(destination[page_offset..][0..amount], image[source_offset..][0..amount]);
            copied += amount;
        }
        saw_load_segment = true;
        if (executable and entry >= virtual and entry < segment_end) entry_is_executable = true;
    }

    if (!saw_load_segment or !entry_is_executable) {
        cleanupProcess(process);
        return false;
    }
    const stack_physical = pmm.allocatePage() orelse {
        cleanupProcess(process);
        return false;
    };
    const stack: [*]u8 = @ptrFromInt(vm.physicalToVirtual(stack_physical));
    @memset(stack[0..@intCast(page_size)], 0);
    if (!vm.mapUserPagePermissions(process.root, user_stack, stack_physical, true, false)) {
        pmm.freePage(stack_physical);
        cleanupProcess(process);
        return false;
    }
    process.regions[process.region_count] = .{ .start = user_stack, .end = user_stack_top, .readable = true, .writable = true };
    process.region_count += 1;
    initializeUserFrame(process, entry, user_stack_top - 16);
    return true;
}

fn makeProcess(process: *Process, pid: u32, name: []const u8, message: []const u8) bool {
    process.* = .{};
    aether_clean_fx(&process.fx);
    process.fx_ready = true;
    process.pid = pid;
    process.ipc_enabled = true;
    process.capabilities = Capability.all;
    process.state = .ready;
    setName(process, name);

    process.root = vm.createAddressSpace() orelse return false;
    process.code_page = pmm.allocatePage() orelse {
        cleanupProcess(process);
        return false;
    };
    process.stack_page = pmm.allocatePage() orelse {
        cleanupProcess(process);
        return false;
    };

    if (!vm.mapUserPagePermissions(process.root, user_code, process.code_page, false, true)) {
        cleanupProcess(process);
        return false;
    }
    process.code_mapped = true;
    if (!vm.mapUserPagePermissions(process.root, user_stack, process.stack_page, true, false)) {
        cleanupProcess(process);
        return false;
    }
    process.stack_mapped = true;
    process.regions[0] = .{ .start = user_code, .end = user_code + page_size, .readable = true };
    process.regions[1] = .{ .start = user_stack, .end = user_stack_top, .readable = true, .writable = true };
    process.region_count = 2;

    const code: [*]u8 = @ptrFromInt(vm.physicalToVirtual(process.code_page));
    const stack: [*]u8 = @ptrFromInt(vm.physicalToVirtual(process.stack_page));
    @memset(code[0..page_size], 0);
    @memset(stack[0..page_size], 0);
    var program = user_code_template;
    const displacement: u32 = @intCast(user_message_offset - 19); // RIP after the LEA.
    program[15] = @truncate(displacement);
    program[16] = @truncate(displacement >> 8);
    program[17] = @truncate(displacement >> 16);
    program[18] = @truncate(displacement >> 24);
    const message_length: u32 = @intCast(@min(message.len, 256));
    program[20] = @truncate(message_length);
    program[21] = @truncate(message_length >> 8);
    program[22] = @truncate(message_length >> 16);
    program[23] = @truncate(message_length >> 24);
    @memcpy(code[0..program.len], &program);
    @memcpy(code[user_message_offset .. user_message_offset + message_length], message[0..message_length]);

    const frame_address = stackTop(process) - @sizeOf(SyscallFrame);
    const frame: *SyscallFrame = @ptrFromInt(frame_address);
    frame.* = .{
        .r15 = 0,
        .r14 = 0,
        .r13 = 0,
        .r12 = 0,
        .r11 = 0,
        .r10 = 0,
        .r9 = 0,
        .r8 = 0,
        .rbp = 0,
        .rdi = 0,
        .rsi = 0,
        .rdx = 0,
        .rcx = 0,
        .rbx = 0,
        .rax = 0,
        .rip = user_code,
        .cs = gdt.user_code_selector,
        .rflags = 0x202,
        .rsp = user_stack_top - 16,
        .ss = gdt.user_data_selector,
    };
    process.frame = frame;
    return true;
}

fn appendOutput(bytes: []const u8) usize {
    const amount = @min(bytes.len, output.len - output_len);
    if (amount != 0) {
        @memcpy(output[output_len .. output_len + amount], bytes[0..amount]);
        output_len += amount;
    }
    return amount;
}

fn validUserRead(pointer: u64, length: u64) bool {
    if (length > page_size or pointer > user_limit or length > user_limit - pointer) return false;
    for (processes[current_slot].regions[0..processes[current_slot].region_count]) |region| {
        if (region.readable and pointer >= region.start and pointer <= region.end and length <= region.end - pointer) return true;
    }
    return false;
}

fn validUserWrite(pointer: u64, length: u64) bool {
    if (length > page_size or pointer > user_limit or length > user_limit - pointer) return false;
    for (processes[current_slot].regions[0..processes[current_slot].region_count]) |region| {
        if (region.writable and pointer >= region.start and pointer <= region.end and length <= region.end - pointer) return true;
    }
    return false;
}

const denied: u64 = 0xffffffffffffffff;
const would_block: u64 = 0xfffffffffffffffe;

fn sendMessage(process: *Process, pid: u64, pointer: u64, length: u64) u64 {
    if (!process.ipc_enabled or length == 0 or length > 64 or !validUserRead(pointer, length)) return denied;
    for (processes[0..]) |*target| {
        if (target.pid != pid or target.state == .free or target.state == .exited or !target.ipc_enabled) continue;
        // IPC is restricted to processes in the currently executing batch.
        var in_batch = false;
        for (batch[0..batch_count]) |slot| {
            if (&processes[slot] == target) in_batch = true;
        }
        if (!in_batch) return denied;
        if (target.inbox_len == target.inbox.len) return would_block;
        const source: [*]const u8 = @ptrFromInt(pointer);
        var message = Message{ .sender = process.pid, .len = @intCast(length) };
        @memcpy(message.data[0..@intCast(length)], source[0..@intCast(length)]);
        target.inbox[target.inbox_len] = message;
        target.inbox_len += 1;
        return length;
    }
    return denied;
}

fn receiveMessage(process: *Process, pointer: u64, capacity: u64, sender_ptr: u64) u64 {
    if (!process.ipc_enabled) return denied;
    if (process.inbox_len == 0) return would_block;
    const message = process.inbox[0];
    if (capacity < message.len or !validUserWrite(pointer, message.len)) return denied;
    if (sender_ptr != 0 and !validUserWrite(sender_ptr, 4)) return denied;
    const dest: [*]u8 = @ptrFromInt(pointer);
    @memcpy(dest[0..message.len], message.data[0..message.len]);
    if (sender_ptr != 0) {
        const sender: *align(1) u32 = @ptrFromInt(sender_ptr);
        sender.* = message.sender;
    }
    var i: usize = 1;
    while (i < process.inbox_len) : (i += 1) process.inbox[i - 1] = process.inbox[i];
    process.inbox_len -= 1;
    process.inbox[process.inbox_len] = .{};
    return message.len;
}

fn nextRunnable(after_slot: usize) ?usize {
    var step: usize = 1;
    while (step <= batch_count) : (step += 1) {
        const start_position = for (batch[0..batch_count], 0..) |slot, position| {
            if (slot == after_slot) break position;
        } else 0;
        const position = (start_position + step) % batch_count;
        const candidate = batch[position];
        if (processes[candidate].state == .ready and expired(&processes[candidate])) stopExpired(&processes[candidate]);
        if (processes[candidate].state == .ready or processes[candidate].state == .running) return candidate;
    }
    return null;
}

fn switchTo(slot: usize) ?*SyscallFrame {
    const process = &processes[slot];
    const frame = process.frame orelse return null;
    current_slot = slot;
    process.state = .running;
    vm.switchAddressSpace(process.root);
    gdt.setKernelStack(stackTop(process));
    return frame;
}

fn expired(process: *const Process) bool {
    return system.uptime() -| process.started_tick >= process.limits.wall_ticks;
}

fn stopExpired(process: *Process) void {
    process.exit_code = denied;
    process.deadline_reached = true;
    process.state = .exited;
}

fn interruptsEnabled() bool {
    const flags = asm volatile ("pushfq; popq %[flags]"
        : [flags] "=r" (-> u64),
    );
    return (flags & 0x200) != 0;
}

/// Called only with interrupts disabled. Kernel-mode IRQs never switch stacks.
/// The IRQ stub supplies a complete register frame and aligned FXSAVE area.
pub fn onTimer(raw_frame: usize, fx: [*]u8) usize {
    if (batch_count == 0) return raw_frame;
    const frame: *SyscallFrame = @ptrFromInt(raw_frame);
    if ((frame.cs & 3) != 3) return raw_frame;
    const process = &processes[current_slot];
    process.frame = frame;
    @memcpy(&process.fx, fx[0..512]);
    process.fx_ready = true;
    process.preemptions +%= 1;
    if (expired(process)) stopExpired(process) else process.state = .ready;
    if (nextRunnable(current_slot)) |next| {
        if (switchTo(next)) |next_frame| {
            const selected = &processes[next];
            if (selected.fx_ready) @memcpy(fx[0..512], &selected.fx);
            return @intFromPtr(next_frame);
        }
    }
    if (process.state != .exited) {
        process.state = .running;
        return raw_frame;
    }
    // Return to the saved kernel continuation through the IRQ stub.
    vm.switchAddressSpace(kernel_root);
    return 0;
}

fn dispatch(frame: *SyscallFrame) usize {
    const process = &processes[current_slot];
    process.frame = frame;
    if (expired(process) or process.syscall_count >= process.limits.syscalls) {
        process.deadline_reached = expired(process);
        process.exit_code = 0xffffffffffffffff;
        process.state = .exited;
        if (nextRunnable(current_slot)) |next| {
            if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
        }
        vm.switchAddressSpace(kernel_root);
        return 0;
    }
    process.syscall_count += 1;
    const required: u32 = switch (frame.rax) {
        Syscall.write => Capability.output,
        Syscall.yield => Capability.scheduling,
        Syscall.get_pid => Capability.identity,
        Syscall.uptime_ticks => Capability.clock,
        Syscall.ipc_send, Syscall.ipc_receive => Capability.ipc,
        Syscall.exit => 0,
        else => { frame.rax = denied; return @intFromPtr(frame); },
    };
    if ((process.capabilities & required) != required) {
        frame.rax = denied;
        return @intFromPtr(frame);
    }
    switch (frame.rax) {
        Syscall.write => { // write(user_ptr, length), limited to mapped user pages.
            const start = frame.rdi;
            const length = frame.rsi;
            if (length > process.limits.output_bytes -| process.output_used or !validUserRead(start, length)) {
                frame.rax = @as(u64, 0xffffffffffffffff);
            } else {
                const source: [*]const u8 = @ptrFromInt(start);
                frame.rax = appendOutput(source[0..@intCast(length)]);
                process.output_used += @intCast(frame.rax);
            }
            return @intFromPtr(frame);
        },
        Syscall.yield => {
            process.yield_count +%= 1;
            process.state = .ready;
            if (nextRunnable(current_slot)) |next| {
                if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
            }
            process.state = .running;
            return @intFromPtr(frame);
        },
        Syscall.exit => {
            process.exit_code = frame.rdi;
            process.state = .exited;
            if (nextRunnable(current_slot)) |next| {
                if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
            }
            vm.switchAddressSpace(kernel_root);
            return 0; // Assembly restores the kernel continuation and returns to runDemo.
        },
        Syscall.get_pid => {
            frame.rax = process.pid;
            return @intFromPtr(frame);
        },
        Syscall.ipc_send => {
            frame.rax = sendMessage(process, frame.rdi, frame.rsi, frame.rdx);
            return @intFromPtr(frame);
        },
        Syscall.ipc_receive => {
            frame.rax = receiveMessage(process, frame.rdi, frame.rsi, frame.rdx);
            return @intFromPtr(frame);
        },
        Syscall.uptime_ticks => {
            frame.rax = system.uptime();
            return @intFromPtr(frame);
        },
        else => {
            frame.rax = 0xffffffffffffffff;
            return @intFromPtr(frame);
        },
    }
}

pub export fn aether_syscall_schedule(frame: *SyscallFrame, fx: [*]u8) callconv(.c) usize {
    if (batch_count == 0) return 0;
    const old_slot = current_slot;
    @memcpy(&processes[old_slot].fx, fx[0..512]);
    processes[old_slot].fx_ready = true;
    const result = dispatch(frame);
    if (result != 0 and current_slot != old_slot and processes[current_slot].fx_ready)
        @memcpy(fx[0..512], &processes[current_slot].fx);
    return result;
}

// Linux x86-64 syscall numbers, entered through int 0x81. Negative errno
// values are returned directly in RAX. The native int 0x80 ABI is unchanged.
fn errno(code: u64) u64 {
    return 0 -% code;
}

fn fileError(err: posix_fs.Error) u64 {
    return errno(switch (err) {
        error.NoDevice => 19, error.NoEntry => 2, error.Exists => 17,
        error.IsDirectory => 21, error.NotDirectory => 20, error.BadFd => 9,
        error.Invalid => 22, error.TooLarge => 27, error.Io => 5,
        error.TooMany => 24, error.Access => 13,
    });
}

fn copyPath(pointer: u64, path: *[posix_fs.max_path]u8) ?[]const u8 {
    var len: usize = 0;
    while (len < path.len) : (len += 1) {
        const address = @addWithOverflow(pointer, @as(u64, @intCast(len)));
        if (address[1] != 0 or !validUserRead(address[0], 1)) return null;
        const byte: *const u8 = @ptrFromInt(address[0]);
        path[len] = byte.*;
        if (path[len] == 0) return path[0..len];
    }
    return null;
}

fn posixOpen(process: *Process, pointer: u64, flags: u64) u64 {
    if ((process.capabilities & Capability.fs_read) == 0) return errno(13);
    var path: [posix_fs.max_path]u8 = undefined;
    const name = copyPath(pointer, &path) orelse return errno(14);
    return posix_fs.open(&process.descriptors, name, flags,
        (process.capabilities & Capability.fs_write) != 0) catch |err| return fileError(err);
}

fn posixDispatch(frame: *SyscallFrame) usize {
    const process = &processes[current_slot];
    process.frame = frame;
    if (expired(process) or process.syscall_count >= process.limits.syscalls) {
        process.deadline_reached = expired(process);
        process.exit_code = denied;
        process.state = .exited;
        if (nextRunnable(current_slot)) |next| {
            if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
        }
        vm.switchAddressSpace(kernel_root);
        return 0;
    }
    process.syscall_count += 1;
    const number = frame.rax;
    switch (number) {
        60, 231 => { // exit / exit_group (one thread per process)
            process.exit_code = frame.rdi & 255;
            process.state = .exited;
            if (nextRunnable(current_slot)) |next| {
                if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
            }
            vm.switchAddressSpace(kernel_root);
            return 0;
        },
        39, 186 => { // getpid / gettid
            frame.rax = if ((process.capabilities & Capability.identity) != 0) process.pid else errno(13);
        },
        110 => { // getppid: the synchronous launcher has no user parent
            frame.rax = if ((process.capabilities & Capability.identity) != 0) 0 else errno(13);
        },
        228 => { // clock_gettime(CLOCK_MONOTONIC, timespec)
            if ((process.capabilities & Capability.clock) == 0) frame.rax = errno(13)
            else if (frame.rdi != 1) frame.rax = errno(22)
            else if (!validUserWrite(frame.rsi, 16)) frame.rax = errno(14)
            else {
                const ticks = system.uptime();
                const ts: *align(1) [2]u64 = @ptrFromInt(frame.rsi);
                ts[0] = ticks / 100;
                ts[1] = (ticks % 100) * 10_000_000;
                frame.rax = 0;
            }
        },
        24 => { // sched_yield
            if ((process.capabilities & Capability.scheduling) == 0) {
                frame.rax = errno(13);
            } else {
                frame.rax = 0;
                process.yield_count +%= 1;
                process.state = .ready;
                if (nextRunnable(current_slot)) |next| {
                    if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
                }
                process.state = .running;
            }
        },
        2 => { // open(path, flags, mode); mode reserved
            frame.rax = posixOpen(process, frame.rdi, frame.rsi);
        },
        3 => { // close
            const fd = frame.rdi;
            if (fd < 3) {
                if (!process.descriptors.standard_open[@intCast(fd)]) frame.rax = errno(9)
                else { process.descriptors.standard_open[@intCast(fd)] = false; frame.rax = 0; }
            } else {
                posix_fs.close(&process.descriptors, fd) catch |err| {
                    frame.rax = fileError(err);
                    return @intFromPtr(frame);
                };
                frame.rax = 0;
            }
        },
        0, 1 => { // read / write
            const fd = frame.rdi;
            const ptr = frame.rsi;
            const len = frame.rdx;
            if (fd >= posix_fs.fd_count or (fd >= 3 and !process.descriptors.files[@intCast(fd)].used)) {
                frame.rax = errno(9);
            } else if (fd < 3 and !process.descriptors.standard_open[@intCast(fd)]) {
                frame.rax = errno(9);
            } else if (number == 0 and fd != 0 and fd < 3 or number == 1 and fd == 0) {
                frame.rax = errno(9);
            } else if (len == 0) {
                frame.rax = 0;
            } else if (number == 0 and !validUserWrite(ptr, len) or number == 1 and !validUserRead(ptr, len)) {
                frame.rax = errno(14);
            } else if (number == 0 and fd == 0) {
                frame.rax = 0; // stdin is an EOF stream until terminal input is connected
            } else if (number == 1 and fd <= 2) {
                if ((process.capabilities & Capability.output) == 0) frame.rax = errno(13)
                else if (len > process.limits.output_bytes -| process.output_used or len > output.len - output_len) frame.rax = errno(28)
                else {
                    const source: [*]const u8 = @ptrFromInt(ptr);
                    frame.rax = appendOutput(source[0..@intCast(len)]);
                    process.output_used += @intCast(frame.rax);
                }
            } else if (number == 0) {
                if ((process.capabilities & Capability.fs_read) == 0) frame.rax = errno(13)
                else {
                    const dest: [*]u8 = @ptrFromInt(ptr);
                    frame.rax = posix_fs.read(&process.descriptors, fd, dest[0..@intCast(len)]) catch |err| fileError(err);
                }
            } else {
                if ((process.capabilities & Capability.fs_write) == 0) frame.rax = errno(13)
                else {
                    const source: [*]const u8 = @ptrFromInt(ptr);
                    frame.rax = posix_fs.write(&process.descriptors, fd, source[0..@intCast(len)]) catch |err| fileError(err);
                }
            }
        },
        8 => { // lseek
            frame.rax = posix_fs.seek(&process.descriptors, frame.rdi, @bitCast(frame.rsi), frame.rdx) catch |err| fileError(err);
        },
        82, 83, 84, 87 => { // rename, mkdir, rmdir, unlink
            if ((process.capabilities & Capability.fs_write) == 0) {
                frame.rax = errno(13);
                return @intFromPtr(frame);
            }
            var first: [posix_fs.max_path]u8 = undefined;
            const path = copyPath(frame.rdi, &first) orelse {
                frame.rax = errno(14);
                return @intFromPtr(frame);
            };
            if (number == 82) {
                var second: [posix_fs.max_path]u8 = undefined;
                const destination = copyPath(frame.rsi, &second) orelse {
                    frame.rax = errno(14);
                    return @intFromPtr(frame);
                };
                posix_fs.rename(path, destination) catch |err| {
                    frame.rax = fileError(err);
                    return @intFromPtr(frame);
                };
            } else {
                if (number == 83) posix_fs.mkdir(path) catch |err| {
                    frame.rax = fileError(err);
                    return @intFromPtr(frame);
                } else posix_fs.remove(path, number == 84) catch |err| {
                    frame.rax = fileError(err);
                    return @intFromPtr(frame);
                };
            }
            frame.rax = 0;
        },
        else => frame.rax = errno(38), // ENOSYS
    }
    return @intFromPtr(frame);
}

pub export fn aether_posix_schedule(frame: *SyscallFrame, fx: [*]u8) callconv(.c) usize {
    if (batch_count == 0) return 0;
    const old_slot = current_slot;
    @memcpy(&processes[old_slot].fx, fx[0..512]);
    processes[old_slot].fx_ready = true;
    const result = posixDispatch(frame);
    if (result != 0 and current_slot != old_slot and processes[current_slot].fx_ready)
        @memcpy(fx[0..512], &processes[current_slot].fx);
    return result;
}

pub export fn aether_syscall_dispatch(frame: *SyscallFrame) callconv(.c) usize {
    return dispatch(frame);
}

pub export fn aether_load_current_fx(fx: [*]u8) callconv(.c) void {
    if (batch_count != 0 and processes[current_slot].fx_ready)
        @memcpy(fx[0..512], &processes[current_slot].fx);
}

pub export fn aether_user_exception(
    vector: u64,
    error_code: u64,
    instruction_pointer: u64,
    code_segment: u64,
    flags: u64,
    cr2: u64,
) callconv(.c) usize {
    last_fault_vector = vector;
    _ = error_code;
    _ = instruction_pointer;
    _ = code_segment;
    _ = flags;
    last_fault_address = cr2;
    user_fault_count +%= 1;
    processes[current_slot].state = .exited;
    _ = appendOutput("user process faulted and was stopped\n");
    if (nextRunnable(current_slot)) |next| {
        if (switchTo(next)) |next_frame| return @intFromPtr(next_frame);
    }
    vm.switchAddressSpace(kernel_root);
    return 0;
}

fn freeSlot() ?usize {
    for (processes, 0..) |process, index| if (process.state == .free or process.state == .exited) return index;
    return null;
}

fn putTestInteger(bytes: []u8, offset: usize, value: u64, size: usize) void {
    for (0..size) |i| bytes[offset + i] = @truncate(value >> @as(u6, @intCast(i * 8)));
}

/// Build a static ELF64 image with one read/execute PT_LOAD segment.
fn testElf(busy: bool) [256]u8 {
    var image: [256]u8 = @splat(0);
    @memcpy(image[0..7], "\x7fELF\x02\x01\x01");
    putTestInteger(&image, 16, 2, 2);
    putTestInteger(&image, 18, 62, 2);
    putTestInteger(&image, 20, 1, 4);
    putTestInteger(&image, 24, user_code, 8);
    putTestInteger(&image, 32, 64, 8);
    putTestInteger(&image, 52, 64, 2);
    putTestInteger(&image, 54, 56, 2);
    putTestInteger(&image, 56, 1, 2);
    putTestInteger(&image, 64, 1, 4);
    putTestInteger(&image, 68, 5, 4);
    putTestInteger(&image, 72, 128, 8);
    putTestInteger(&image, 80, user_code, 8);
    putTestInteger(&image, 96, 128, 8);
    putTestInteger(&image, 104, 128, 8);
    putTestInteger(&image, 112, 1, 8);
    if (busy) {
        image[128] = 0xeb;
        image[129] = 0xfe;
    } else {
        const program = [_]u8{ 0xb8,1,0,0,0, 0x48,0x8d,0x3d,0x34,0,0,0,
            0xbe,12,0,0,0, 0xcd,0x80, 0x48,0x89,0xc7, 0xb8,3,0,0,0, 0xcd,0x80 };
        @memcpy(image[128..][0..program.len], &program);
        @memcpy(image[192..204], "witness ran\n");
    }
    return image;
}

/// Exercise the ELF loader and timer without a cooperative yield in the spinner.
pub fn runPreemptionTest() []const u8 {
    if (!gdt.isReady() or batch_count != 0) return "Scheduler test unavailable";
    if (!interruptsEnabled()) return "Scheduler test requires interrupts";
    output_len = 0;
    kernel_root = vm.currentRoot();
    defer {
        vm.switchAddressSpace(kernel_root);
        for (batch[0..batch_count]) |slot| discardProcess(&processes[slot]);
        batch_count = 0;
    }
    for (0..2) |i| {
        const slot = freeSlot() orelse return "No test process slot";
        const pid = next_pid;
        next_pid +%= 1;
        const image = testElf(i == 0);
        if (!loadElfProcess(&processes[slot], pid, if (i == 0) "spinner" else "witness", &image, .{})) {
            discardProcess(&processes[slot]);
            return "Could not create test process";
        }
        batch[batch_count] = slot;
        batch_count += 1;
        const proc = &processes[slot];
        proc.capabilities = Capability.output;
        proc.started_tick = system.uptime();
        proc.limits.wall_ticks = if (i == 0) 30 else 200;
    }
    const first = batch[0];
    current_slot = first;
    processes[first].state = .running;
    const frame = processes[first].frame orelse return "Missing test frame";
    vm.switchAddressSpace(processes[first].root);
    gdt.setKernelStack(stackTop(&processes[first]));
    aether_enter_user(frame.rip, frame.rsp, &processes[first].fx);
    if (!interruptsEnabled()) return "FAIL: kernel interrupts were not restored";
    const resumed_tick = system.uptime();
    while (system.uptime() -% resumed_tick < 2) asm volatile ("hlt");
    vm.switchAddressSpace(kernel_root);
    const spinner = &processes[batch[0]];
    const witness = &processes[batch[1]];
    const saw_witness = @import("std").mem.indexOf(u8, output[0..output_len], "witness ran") != null;
    if (spinner.preemptions != 0 and spinner.exit_code == denied and saw_witness and witness.exit_code == 12)
        return "PASS: busy loop preempted, witness ran, deadline enforced";
    var diagnostic: [256]u8 = undefined;
    const detail = @import("std").fmt.bufPrint(&diagnostic, "schedtest: preemptions={d} spinner_exit={d} witness_exit={d} faults={d} vector={d} output={s}", .{
        spinner.preemptions, spinner.exit_code, witness.exit_code, user_fault_count, last_fault_vector, output[0..output_len],
    }) catch "schedtest diagnostic overflow";
    @import("../system/panic.zig").trace(detail);
    return "FAIL: preemption or deadline test";
}

/// Start a small two-process ring-3 demonstration and return its captured output.
pub fn runDemo() ?[]const u8 {
    if (!gdt.isReady() or !batchCapacityAvailable()) return null;
    output_len = 0;
    kernel_root = vm.currentRoot();
    batch_count = 0;
    const message_a = "user process A: isolated ring 3\n";
    const message_b = "user process B: isolated ring 3\n";
    const messages = [_][]const u8{ message_a, message_b };
    const names = [_][]const u8{ "demo-a", "demo-b" };

    for (0..demo_count) |index| {
        const slot = freeSlot() orelse break;
        const pid = next_pid;
        next_pid +%= 1;
        if (!makeProcess(&processes[slot], pid, names[index], messages[index])) {
            discardProcess(&processes[slot]);
            for (batch[0..batch_count]) |created| discardProcess(&processes[created]);
            batch_count = 0;
            return null;
        }
        batch[index] = slot;
        batch_count += 1;
    }
    if (batch_count != demo_count) {
        for (batch[0..batch_count]) |created| discardProcess(&processes[created]);
        batch_count = 0;
        return null;
    }

    for (batch[0..batch_count]) |slot| processes[slot].started_tick = system.uptime();
    const first = batch[0];
    const initial_frame = processes[first].frame orelse return null;
    for (batch[0..batch_count]) |slot| processes[slot].started_tick = system.uptime();
    current_slot = first;
    processes[first].state = .running;
    vm.switchAddressSpace(processes[first].root);
    gdt.setKernelStack(stackTop(&processes[first]));
    aether_enter_user(initial_frame.rip, initial_frame.rsp, &processes[first].fx);

    vm.switchAddressSpace(kernel_root);
    for (batch[0..batch_count]) |slot| cleanupProcess(&processes[slot]);
    batch_count = 0;
    if (output_len == 0) return "User processes exited without output";
    return output[0..output_len];
}

/// Load and run one static ELF64 program synchronously in ring 3.
/// Programs may use the write/yield/exit/get_pid/uptime_ticks int 0x80 ABI.
pub fn runElf(name: []const u8, image: []const u8) []const u8 {
    return runElfWithIpc(name, image, false);
}

pub fn runElfWithIpc(name: []const u8, image: []const u8, allow_ipc: bool) []const u8 {
    var launch = Launch{ .name = name, .image = image };
    if (allow_ipc) launch.capabilities |= Capability.ipc;
    return runElfBatch(&.{launch});
}

/// Launch static ELF64 images together. Each process has its own address space,
/// capability mask, page budget, syscall budget and output budget.
pub fn runElfBatch(launches: []const Launch) []const u8 {
    if (!gdt.isReady() or batch_count != 0) return "ELF runner is busy or unavailable";
    if (launches.len == 0 or launches.len > batch_capacity) return "Invalid ELF batch size";
    for (launches) |launch| {
        if (launch.capabilities & ~Capability.all != 0 or launch.limits.pages < 2 or
            launch.limits.pages > max_elf_pages or launch.limits.syscalls == 0 or
            launch.limits.output_bytes > output.len or launch.limits.wall_ticks == 0) return "Invalid capabilities or resource limits";
    }
    output_len = 0;
    kernel_root = vm.currentRoot();
    defer {
        vm.switchAddressSpace(kernel_root);
        for (batch[0..batch_count]) |slot| discardProcess(&processes[slot]);
        batch_count = 0;
    }
    for (launches) |launch| {
        const slot = freeSlot() orelse return "No process slot is available";
        const pid = next_pid;
        next_pid +%= 1;
        if (!loadElfProcess(&processes[slot], pid, launch.name, launch.image, launch.limits)) {
            discardProcess(&processes[slot]);
            return "Could not load ELF within resource limits";
        }
        processes[slot].capabilities = launch.capabilities;
        processes[slot].ipc_enabled = (launch.capabilities & Capability.ipc) != 0;
        batch[batch_count] = slot;
        batch_count += 1;
    }
    const first = batch[0];
    const frame = processes[first].frame orelse return "ELF process has no entry frame";
    for (batch[0..batch_count]) |slot| processes[slot].started_tick = system.uptime();
    current_slot = first;
    processes[first].state = .running;
    vm.switchAddressSpace(processes[first].root);
    gdt.setKernelStack(stackTop(&processes[first]));
    aether_enter_user(frame.rip, frame.rsp, &processes[first].fx);
    for (batch[0..batch_count]) |slot| {
        if (processes[slot].deadline_reached) return "Process stopped: wall-clock deadline reached";
    }
    if (output_len == 0) return "ELF batch exited (no output)";
    return output[0..output_len];
}

fn batchCapacityAvailable() bool {
    var free_count: usize = 0;
    for (processes) |process| if (process.state == .free or process.state == .exited) { free_count += 1; };
    return free_count >= batch_capacity;
}

fn appendListText(text: []const u8) void {
    const amount = @min(text.len, process_list_buffer.len - process_list_len);
    @memcpy(process_list_buffer[process_list_len .. process_list_len + amount], text[0..amount]);
    process_list_len += amount;
}

fn appendPid(pid: u32) void {
    var digits: [10]u8 = undefined;
    var count: usize = 0;
    var value = pid;
    while (value != 0) : (value /= 10) {
        digits[count] = @intCast(value % 10 + '0');
        count += 1;
    }
    if (count == 0) {
        appendListText("0");
    } else while (count != 0) {
        count -= 1;
        appendListText(digits[count .. count + 1]);
    }
}

fn appendUnsigned(value_in: u64) void {
    var digits: [20]u8 = undefined;
    var count: usize = 0;
    var value = value_in;
    while (value != 0) : (value /= 10) {
        digits[count] = @intCast(value % 10 + '0');
        count += 1;
    }
    if (count == 0) {
        appendListText("0");
    } else while (count != 0) {
        count -= 1;
        appendListText(digits[count .. count + 1]);
    }
}

pub fn list() []const u8 {
    @memset(&process_list_buffer, 0);
    process_list_len = 0;
    var found = false;
    for (processes) |process| {
        if (process.state == .free) continue;
        found = true;
        appendListText("PID ");
        appendPid(process.pid);
        appendListText("  ");
        appendListText(process.name[0..process.name_len]);
        appendListText(switch (process.state) {
            .free => " free\n",
            .ready => " ready\n",
            .running => " running\n",
            .exited => " exited\n",
        });
        appendListText("  syscalls=");
        appendUnsigned(process.syscall_count);
        appendListText(" yields=");
        appendUnsigned(process.yield_count);
        appendListText(" exit=");
        appendUnsigned(process.exit_code);
        appendListText("\n");
    }
    if (user_fault_count != 0) {
        appendListText("Last user fault vector=");
        appendUnsigned(last_fault_vector);
        appendListText(" address=0x");
        var digits: [16]u8 = undefined;
        var count: usize = 0;
        var value = last_fault_address;
        const hex = "0123456789abcdef";
        while (value != 0) : (value >>= 4) {
            digits[count] = hex[@intCast(value & 0xf)];
            count += 1;
        }
        if (count == 0) {
            appendListText("0");
        } else while (count != 0) {
            count -= 1;
            appendListText(digits[count .. count + 1]);
        }
        appendListText("\n");
    }
    return if (found) process_list_buffer[0..process_list_len] else "No user processes have run";
}

