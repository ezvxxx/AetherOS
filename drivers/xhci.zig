//! Small polling xHCI host path for one USB Mass Storage BOT device.
//! DMA objects are static kernel objects in the low, identity-mapped image.
const std = @import("std");
const io = @import("../arch/io.zig");
const pci = @import("pci.zig");
const wifi = @import("wifi.zig");
const ar9271_ini = @import("ar9271_initvals.zig");
const vm = @import("../memory/vm.zig");
const kernel_state = @import("../system/state.zig");

const Trb = extern struct { parameter: u64 = 0, status: u32 = 0, control: u32 = 0 };
const HtcMessageInfo = struct { id: u16, body_len: usize };
const trb_count = 256;
const max_ports = 64;
const max_endpoint_contexts = 32;
const event_count = 256;
const ctx_words = 16;
const timeout_polls = 20_000_000;
const ar9271_agc_control = 0x9860;
const ar9271_agc_nf = 0x0000_0002;
const ar9271_agc_enable_nf = 0x0000_8000;
const ar9271_agc_no_update_nf = 0x0002_0000;
const ar9271_agc_cal = 0x0000_0001;
const ar9271_agc_filter_cal = 0x0001_0000;
const ar9271_cl_cal_enable = 0x0000_0002;
const ar9271_parallel_cal_enable = 0x0000_0001;
const ar9271_turbo_dyn2040 = 0x0000_0004;
const ar9271_adc_off_pwdadc = 0x0000_8000;
const ar9271_pd_cal_enable = 0x0040_0000;

var ready = false;
var storage_ready = false;
var mmio: u64 = 0;
var cap_length: u8 = 0;
var doorbell_offset: u32 = 0;
var runtime_offset: u32 = 0;
var max_slots: u8 = 0;
var max_usb_ports: u8 = 0;
var context_dwords: usize = 8;
var command_ring: [trb_count]Trb align(64) = @splat(.{});
var event_ring: [event_count]Trb align(64) = @splat(.{});
var deferred_events: [event_count]Trb = @splat(.{});
var deferred_event_count: usize = 0;
var event_segment: extern struct { address: u64, size: u16, reserved: u16 = 0, reserved2: u32 = 0 } align(64) = .{ .address = 0, .size = event_count };
var dcbaa: [256]u64 align(64) = @splat(0);
var input_context: [ctx_words * 33]u32 align(64) = @splat(0);
var output_context: [ctx_words * 33]u32 align(64) = @splat(0);
var ep0_ring: [trb_count]Trb align(64) = @splat(.{});
var bulk_in_ring: [trb_count]Trb align(64) = @splat(.{});
var bulk_out_ring: [trb_count]Trb align(64) = @splat(.{});
var radio_intr_in_ring: [trb_count]Trb align(64) = @splat(.{});
var radio_intr_out_ring: [trb_count]Trb align(64) = @splat(.{});
var radio_data_in_ring: [trb_count]Trb align(64) = @splat(.{});
var radio_intr_in_index: usize = 0;
var radio_intr_in_cycle: u1 = 1;
var radio_intr_out_index: usize = 0;
var radio_intr_out_cycle: u1 = 1;
var radio_data_in_index: usize = 0;
var radio_data_in_cycle: u1 = 1;
var radio_data_in_outstanding = false;
var radio_data_in_failed = false;
var radio_buffer: [4096]u8 align(64) = @splat(0);
var radio_data_buffer: [4096]u8 align(64) = @splat(0);
var htc_tx_buffer: [512]u8 align(64) = @splat(0);
var radio_control_ep: u8 = 0;
var radio_beacon_ep: u8 = 0;
var radio_cab_ep: u8 = 0;
var radio_uapsd_ep: u8 = 0;
var radio_management_ep: u8 = 0;
var radio_data_be_ep: u8 = 0;
var radio_data_bk_ep: u8 = 0;
var radio_data_vi_ep: u8 = 0;
var radio_data_vo_ep: u8 = 0;
var radio_wmi_seq_no: u16 = 0;
var control_buffer: [4096]u8 align(64) = @splat(0);
var bulk_buffer: [4096]u8 align(64) = @splat(0);
var command_index: usize = 0;
var command_cycle: u1 = 1;
var event_index: usize = 0;
var event_cycle: u1 = 1;
var ep0_index: usize = 0;
var ep0_cycle: u1 = 1;
var bulk_in_index: usize = 0;
var bulk_in_cycle: u1 = 1;
var bulk_out_index: usize = 0;
var bulk_out_cycle: u1 = 1;
var slot_id: u8 = 0;
var ep0_packet: u16 = 8;
var mass_in_ep: u8 = 0;
var mass_out_ep: u8 = 0;
var mass_in_packet: u16 = 512;
var mass_out_packet: u16 = 512;
var configuration_value: u8 = 0;
var storage_blocks: u32 = 0;
var storage_port: u8 = 0xff;
var ar9271_ready = false;
var ar9271_radio_initialized = false;
var ar9271_port: u8 = 0xff;
var ar9271_scan_active = false;
var ar9271_scan_channel: u8 = 0;
var ar9271_scan_deadline: u64 = 0;
var attempted_ports: u64 = 0;
var diagnostic: []const u8 = "xHCI is not initialized";
var tag: u32 = 1;
var bot_check_condition = false;
var bulk_stage: enum { cbw, data, csw } = .cbw;

fn mmio32(offset: u64) *volatile u32 {
    return @ptrFromInt(mmio + offset);
}
fn read32(offset: u64) u32 {
    return mmio32(offset).*;
}
fn write32(offset: u64, value: u32) void {
    mmio32(offset).* = value;
}
fn read64(offset: u64) u64 {
    const low: u64 = read32(offset);
    const high: u64 = read32(offset + 4);
    return low | (high << 32);
}
fn write64(offset: u64, value: u64) void {
    write32(offset, @truncate(value));
    write32(offset + 4, @truncate(value >> 32));
}

fn cfgRead(device: pci.Device, offset: u8) u32 {
    const address = 0x8000_0000 | (@as(u32, device.bus) << 16) | (@as(u32, device.slot) << 11) |
        (@as(u32, device.function) << 8) | (@as(u32, offset) & 0xfc);
    io.out32(0x0cf8, address);
    return io.in32(0x0cfc);
}
fn cfgWrite(device: pci.Device, offset: u8, value: u32) void {
    const address = 0x8000_0000 | (@as(u32, device.bus) << 16) | (@as(u32, device.slot) << 11) |
        (@as(u32, device.function) << 8) | (@as(u32, offset) & 0xfc);
    io.out32(0x0cf8, address);
    io.out32(0x0cfc, value);
}

fn contextWord(context: *[ctx_words * 33]u32, context_index: usize, dword: usize) *u32 {
    return &context[context_index * context_dwords + dword];
}
fn setTrb(trb: *Trb, parameter: u64, status: u32, control: u32) void {
    trb.* = .{ .parameter = parameter, .status = status, .control = control };
}

fn popHardwareEvent() ?Trb {
    const event_ptr: *volatile Trb = @ptrFromInt(@intFromPtr(&event_ring[event_index]));
    if ((event_ptr.control & 1) != event_cycle) return null;
    const event = event_ptr.*;
    event_index += 1;
    if (event_index == event_ring.len) {
        event_index = 0;
        event_cycle ^= 1;
    }
    write64(runtime_offset + 0x38, @intFromPtr(&event_ring[event_index]) | 8);
    return event;
}

fn deferEvent(event: Trb) bool {
    if (deferred_event_count == deferred_events.len) return false;
    deferred_events[deferred_event_count] = event;
    deferred_event_count += 1;
    return true;
}

fn removeDeferred(index: usize) Trb {
    const event = deferred_events[index];
    deferred_event_count -= 1;
    if (index < deferred_event_count) {
        std.mem.copyForwards(Trb, deferred_events[index..deferred_event_count], deferred_events[index + 1 .. deferred_event_count + 1]);
    }
    return event;
}

fn takeDeferredTransfer(slot: u8, endpoint: u8) ?Trb {
    for (deferred_events[0..deferred_event_count], 0..) |event, index| {
        if (((event.control >> 10) & 0x3f) == 32 and
            ((event.control >> 24) & 0xff) == slot and
            ((event.control >> 16) & 0x1f) == endpoint) return removeDeferred(index);
    }
    return null;
}

fn takeDeferredCommand() ?Trb {
    for (deferred_events[0..deferred_event_count], 0..) |event, index| {
        if (((event.control >> 10) & 0x3f) == 33) return removeDeferred(index);
    }
    return null;
}

fn waitForTransferEvent(slot: u8, endpoint: u8) ?Trb {
    if (takeDeferredTransfer(slot, endpoint)) |event| return event;
    var spin: usize = 0;
    while (spin < timeout_polls) : (spin += 1) {
        if (popHardwareEvent()) |event| {
            if (((event.control >> 10) & 0x3f) == 32 and
                ((event.control >> 24) & 0xff) == slot and
                ((event.control >> 16) & 0x1f) == endpoint) return event;
            if (!deferEvent(event)) return null;
        } else {
            asm volatile ("pause");
        }
    }
    return null;
}

fn waitForCommandEvent() ?Trb {
    if (takeDeferredCommand()) |event| return event;
    var spin: usize = 0;
    while (spin < timeout_polls) : (spin += 1) {
        if (popHardwareEvent()) |event| {
            if (((event.control >> 10) & 0x3f) == 33) return event;
            if (!deferEvent(event)) return null;
        } else {
            asm volatile ("pause");
        }
    }
    return null;
}

fn pushCommand(parameter: u64, status: u32, control: u32) bool {
    if (command_index >= trb_count - 1) return false;
    command_ring[command_index] = .{ .parameter = parameter, .status = status, .control = (control & ~@as(u32, 1)) | command_cycle };
    command_index += 1;
    if (command_index == trb_count - 1) {
        command_ring[command_index] = .{ .parameter = @intFromPtr(&command_ring), .status = 0, .control = (6 << 10) | 2 | @as(u32, command_cycle) };
        command_index = 0;
        command_cycle ^= 1;
    }
    write32(doorbell_offset, 0);
    return true;
}

fn commandCompletion() ?Trb {
    return waitForCommandEvent();
}

fn runCommand(parameter: u64, status: u32, control: u32) ?Trb {
    if (!pushCommand(parameter, status, control)) return null;
    return commandCompletion();
}

fn pushEp0(parameter: u64, status: u32, control: u32) bool {
    if (ep0_index >= trb_count - 1) return false;
    ep0_ring[ep0_index] = .{ .parameter = parameter, .status = status, .control = (control & ~@as(u32, 1)) | ep0_cycle };
    ep0_index += 1;
    if (ep0_index == trb_count - 1) {
        ep0_ring[ep0_index] = .{ .parameter = @intFromPtr(&ep0_ring), .status = 0, .control = (6 << 10) | 2 | @as(u32, ep0_cycle) };
        ep0_index = 0;
        ep0_cycle ^= 1;
    }
    return true;
}

fn controlRequest(request_type: u8, request: u8, value: u16, index: u16, data: []u8) bool {
    const setup: u64 = @as(u64, request_type) | (@as(u64, request) << 8) | (@as(u64, value) << 16) |
        (@as(u64, index) << 32) | (@as(u64, @intCast(data.len)) << 48);
    const has_data = data.len != 0;
    const setup_type: u32 = (2 << 10) | (1 << 6) | (if (has_data) @as(u32, 3) else @as(u32, 0)) << 16 | (if (has_data) @as(u32, 1 << 4) else 0);
    if (!pushEp0(setup, 8, setup_type)) return false;
    if (has_data) {
        const in_data = (request_type & 0x80) != 0;
        if (!pushEp0(@intFromPtr(data.ptr), @intCast(data.len), (3 << 10) | (1 << 4) | (if (in_data) @as(u32, 1 << 16) else 0) | ep0_cycle)) return false;
    }
    const status_in = !has_data or (request_type & 0x80) == 0;
    if (!pushEp0(0, 0, (4 << 10) | (1 << 5) | (if (status_in) @as(u32, 1 << 16) else 0) | ep0_cycle)) return false;
    write32(doorbell_offset + @as(u32, slot_id) * 4, 1);
    const event = waitForTransferEvent(slot_id, 1) orelse return false;
    return ((event.status >> 24) & 0xff) == 1;
}

fn resetPort(port: usize) bool {
    const offset = @as(u64, cap_length) + 0x400 + @as(u64, port) * 0x10;
    const reg = mmio32(offset);
    const value = reg.*;
    if ((value & 1) == 0) return false;
    const speed = (value >> 10) & 0xf;
    const reset_bit: u32 = if (speed >= 4) 1 << 31 else 1 << 4;
    reg.* = reset_bit;
    var spin: usize = 0;
    while (spin < timeout_polls) : (spin += 1) {
        const state = reg.*;
        if ((state & (1 << 1)) != 0 and (state & reset_bit) == 0) return true;
        asm volatile ("pause");
    }
    return false;
}

fn enumerateStorage(port: usize) bool {
    // Enumeration uses one static slot/context set. Release any partial slot
    // when a plugged-in device is unsupported or fails configuration.
    slot_id = 0;
    var keep_slot = false;
    defer if (!keep_slot and slot_id != 0) {
        _ = runCommand(0, 0, (10 << 10) | (@as(u32, slot_id) << 24));
        slot_id = 0;
    };
    diagnostic = "xHCI: resetting USB port";
    if (!resetPort(port)) {
        diagnostic = "xHCI: port reset failed";
        return false;
    }
    const portsc = read32(@as(u64, cap_length) + 0x400 + @as(u64, port) * 0x10);
    const speed: u8 = @truncate((portsc >> 10) & 0xf);
    ep0_packet = switch (speed) {
        1, 2 => 8,
        3 => 64,
        4 => 512,
        else => return false,
    };
    const enable = runCommand(0, 0, (9 << 10)); // Enable Slot using the default protocol slot type.
    if (enable == null or ((enable.?.status >> 24) & 0xff) != 1) {
        diagnostic = "xHCI: Enable Slot failed";
        return false;
    }
    slot_id = @truncate(enable.?.control >> 24);
    if (slot_id == 0 or slot_id >= max_slots) {
        diagnostic = "xHCI: invalid slot id";
        return false;
    }
    @memset(&input_context, 0);
    @memset(&output_context, 0);
    @memset(&ep0_ring, .{});
    ep0_index = 0;
    ep0_cycle = 1;
    dcbaa[slot_id] = @intFromPtr(&output_context);
    contextWord(&input_context, 0, 1).* = 3; // Add slot and EP0 contexts.
    contextWord(&input_context, 1, 0).* = (@as(u32, speed) << 20) | (1 << 27);
    contextWord(&input_context, 1, 1).* = @as(u32, @intCast(port + 1)) << 16;
    contextWord(&input_context, 2, 1).* = (@as(u32, ep0_packet) << 16) | 3 | (4 << 3);
    contextWord(&input_context, 2, 2).* = @as(u32, @truncate(@intFromPtr(&ep0_ring))) | 1;
    contextWord(&input_context, 2, 3).* = @truncate(@intFromPtr(&ep0_ring) >> 32);
    contextWord(&input_context, 2, 4).* = 8;
    const address = runCommand(@intFromPtr(&input_context), 0, (11 << 10) | (@as(u32, slot_id) << 24));
    if (address == null or ((address.?.status >> 24) & 0xff) != 1) {
        diagnostic = "xHCI: Address Device failed";
        return false;
    }
    // Read the standard device descriptor before class-specific setup. This
    // lets the Wi-Fi layer identify a passed-through AR9271 without treating
    // it as a mass-storage device.
    @memset(&control_buffer, 0);
    var is_ar9271 = false;
    if (controlRequest(0x80, 6, 0x0100, 0, control_buffer[0..18])) {
        const vendor_id = @as(u16, control_buffer[8]) | (@as(u16, control_buffer[9]) << 8);
        const device_id = @as(u16, control_buffer[10]) | (@as(u16, control_buffer[11]) << 8);
        is_ar9271 = wifi.noteUsbDevice(vendor_id, device_id);
        if (is_ar9271) {
            if (!wifi.ar9271FirmwareLoaded()) {
                diagnostic = "AR9271 detected; configuring radio USB endpoints";
                if (!configureAr9271Endpoints(port, speed)) {
                    wifi.setAr9271DriverError(diagnostic);
                    return false;
                }
                diagnostic = "AR9271 endpoints configured; uploading radio firmware";
                if (!downloadAr9271Firmware()) {
                    diagnostic = "AR9271 firmware upload failed";
                    wifi.setAr9271DriverError(diagnostic);
                    return false;
                }
                // AR9271 firmware starts in place. Keep its USB slot and the
                // configured endpoints; releasing the slot and expecting a
                // disconnect/re-enumeration prevents HTC traffic from working.
                wifi.markAr9271FirmwareLoaded();
                ar9271_ready = true;
                ar9271_port = @intCast(port);
                keep_slot = true;
                diagnostic = "AR9271 firmware uploaded; waiting for HTC ready message";
                if (initializeAr9271Htc()) {
                    wifi.markAr9271HtcReady();
                    diagnostic = "AR9271 HTC control service ready; probing WMI register transport";
                    var srev: u32 = 0;
                    if (wmiReadRegister(0x4020, &srev)) {
                        wifi.markAr9271RegisterInterfaceReady();
                        diagnostic = "AR9271 WMI register link active; validating EEPROM";
                        if (readAndValidateAr9271Eeprom()) {
                            diagnostic = "AR9271 EEPROM validated; initializing radio core";
                            if (initializeAr9271Radio()) {
                                ar9271_radio_initialized = true;
                                wifi.markAr9271RadioInitialized();
                                diagnostic = "AR9271 PHY initialized and receiving on channel 1";
                                _ = submitAr9271Rx();
                            }
                        }
                    } else {
                        diagnostic = "AR9271 HTC ready but WMI register read failed";
                    }
                }
                if (!ar9271_radio_initialized) wifi.setAr9271DriverError(diagnostic);
                return true;
            }
            diagnostic = "AR9271 radio already initialized; scan path pending";
            keep_slot = true;
            ar9271_ready = true;
            ar9271_port = @intCast(port);
            return true;
        }
    }
    // Read the configuration descriptor header, then the full descriptor set.
    @memset(&control_buffer, 0);
    diagnostic = "xHCI: reading USB configuration header";
    if (!controlRequest(0x80, 6, 0x0200, 0, control_buffer[0..9])) {
        diagnostic = "xHCI: configuration header request failed";
        return false;
    }
    const total_len = @as(usize, control_buffer[2]) | (@as(usize, control_buffer[3]) << 8);
    if (total_len < 9 or total_len > control_buffer.len) {
        diagnostic = "xHCI: invalid configuration length";
        return false;
    }
    if (!controlRequest(0x80, 6, 0x0200, 0, control_buffer[0..total_len])) {
        diagnostic = "xHCI: configuration transfer failed";
        return false;
    }
    var off: usize = 0;
    var interface_storage = false;
    var endpoints: u8 = 0;
    var interface_number: u8 = 0;
    var found_config = false;
    while (off + 2 <= total_len) {
        const length: usize = control_buffer[off];
        if (length < 2 or off + length > total_len) return false;
        const dtype = control_buffer[off + 1];
        if (dtype == 4 and length >= 9) {
            interface_storage = control_buffer[off + 5] == 8 and control_buffer[off + 6] == 6 and control_buffer[off + 7] == 0x50;
            if (interface_storage) {
                interface_number = control_buffer[off + 2];
                endpoints = 0;
            }
        } else if (dtype == 5 and length >= 7 and interface_storage and (control_buffer[off + 3] & 3) == 2) {
            const address_byte = control_buffer[off + 2];
            const packet: u16 = @as(u16, control_buffer[off + 4]) | (@as(u16, control_buffer[off + 5]) << 8);
            if ((address_byte & 0x80) != 0) {
                mass_in_ep = address_byte & 0x0f;
                mass_in_packet = packet;
                endpoints |= 1;
            } else {
                mass_out_ep = address_byte & 0x0f;
                mass_out_packet = packet;
                endpoints |= 2;
            }
            if (endpoints == 3) {
                found_config = true;
                break;
            }
        } else if (dtype == 2 and length >= 9) configuration_value = control_buffer[off + 5];
        off += length;
    }
    if (!found_config or configuration_value == 0) {
        diagnostic = "USB device has no BOT mass-storage interface";
        return false;
    }
    if (!controlRequest(0, 9, configuration_value, 0, &.{})) {
        diagnostic = "xHCI: SET_CONFIGURATION failed";
        return false;
    }
    // xHCI DCI = endpoint number * 2 + direction (OUT=0, IN=1).
    const out_id: usize = @as(usize, mass_out_ep) * 2;
    const in_id: usize = @as(usize, mass_in_ep) * 2 + 1;
    if (out_id >= max_endpoint_contexts or in_id >= max_endpoint_contexts) {
        diagnostic = "USB storage endpoint number unsupported";
        return false;
    }
    @memset(&input_context, 0);
    contextWord(&input_context, 0, 1).* = 1 | (@as(u32, 1) << @intCast(out_id)) | (@as(u32, 1) << @intCast(in_id));
    contextWord(&input_context, 1, 0).* = (@as(u32, speed) << 20) | (@as(u32, @intCast(@max(out_id, in_id))) << 27);
    contextWord(&input_context, 1, 1).* = @as(u32, @intCast(port + 1)) << 16;
    @memset(&ep0_ring, .{});
    @memset(&bulk_in_ring, .{});
    @memset(&bulk_out_ring, .{});
    bulk_in_index = 0;
    bulk_out_index = 0;
    bulk_in_cycle = 1;
    bulk_out_cycle = 1;
    setBulkContext(out_id, mass_out_packet, false);
    setBulkContext(in_id, mass_in_packet, true);
    const configure = runCommand(@intFromPtr(&input_context), 0, (12 << 10) | (@as(u32, slot_id) << 24));
    if (configure == null or ((configure.?.status >> 24) & 0xff) != 1) {
        diagnostic = "xHCI: Configure Endpoint failed";
        return false;
    }
    diagnostic = "USB Mass Storage BOT endpoints configured";
    keep_slot = true;
    return true;
}

/// Read and validate the complete AR9271 4-kbit EEPROM image through the
/// firmware register window. Parsing/calibration is performed by the Wi-Fi
/// layer; no radio writes are issued until this succeeds.
fn readAndValidateAr9271Eeprom() bool {
    var marker: u16 = 0;
    if (!wmiReadEepromWord(0, &marker)) {
        diagnostic = "AR9271 EEPROM marker read failed";
        return false;
    }
    const swapped = marker == 0x5aa5;
    if (marker != 0xa55a and !swapped) {
        diagnostic = "AR9271 EEPROM has an invalid validity marker";
        return false;
    }

    var byte_length: u16 = 0;
    if (!wmiReadEepromWord(64, &byte_length)) {
        diagnostic = "AR9271 EEPROM image length read failed";
        return false;
    }
    if (swapped) byte_length = @byteSwap(byte_length);
    if (byte_length < 32 or byte_length > 384 or (byte_length & 1) != 0) {
        diagnostic = "AR9271 EEPROM image length is invalid";
        return false;
    }
    const word_count: usize = byte_length / 2;
    if (word_count > 192) {
        diagnostic = "AR9271 EEPROM image exceeds supported size";
        return false;
    }

    var image: [192]u16 = undefined;
    for (0..word_count) |index| {
        var word: u16 = 0;
        if (!wmiReadEepromWord(@intCast(64 + index), &word)) {
            diagnostic = "AR9271 EEPROM image read failed";
            return false;
        }
        image[index] = if (swapped) @byteSwap(word) else word;
    }
    if (!wifi.acceptAr9271Eeprom(image[0..word_count])) {
        diagnostic = "AR9271 EEPROM checksum or calibration header is invalid";
        return false;
    }
    return true;
}

/// Configure the four fixed AR9271 HTC pipes before loading its firmware.
/// USB host implementations use the same endpoint numbering: bulk OUT 1,
/// bulk IN 2, interrupt IN 3, and interrupt OUT 4.
fn configureAr9271Endpoints(port: usize, speed: u8) bool {
    @memset(&control_buffer, 0);
    if (!controlRequest(0x80, 6, 0x0200, 0, control_buffer[0..9])) {
        diagnostic = "AR9271 configuration header request failed";
        return false;
    }
    const total_len = @as(usize, control_buffer[2]) | (@as(usize, control_buffer[3]) << 8);
    if (total_len < 9 or total_len > control_buffer.len or !controlRequest(0x80, 6, 0x0200, 0, control_buffer[0..total_len])) {
        diagnostic = "AR9271 configuration descriptor is invalid";
        return false;
    }

    var configuration: u8 = 0;
    var radio_interface = false;
    var found: u8 = 0;
    var bulk_out_packet: u16 = 0;
    var bulk_in_packet: u16 = 0;
    var intr_in_packet: u16 = 0;
    var intr_out_packet: u16 = 0;
    var intr_in_interval: u8 = 0;
    var intr_out_interval: u8 = 0;
    var off: usize = 0;
    while (off + 2 <= total_len) {
        const length: usize = control_buffer[off];
        if (length < 2 or off + length > total_len) break;
        const dtype = control_buffer[off + 1];
        if (dtype == 2 and length >= 9) configuration = control_buffer[off + 5];
        if (dtype == 4 and length >= 9) {
            radio_interface = control_buffer[off + 5] == 0xff;
            if (radio_interface) found = 0;
        } else if (dtype == 5 and length >= 7 and radio_interface) {
            const address = control_buffer[off + 2];
            const transfer_type = control_buffer[off + 3] & 3;
            const packet = (@as(u16, control_buffer[off + 4]) | (@as(u16, control_buffer[off + 5]) << 8)) & 0x07ff;
            const interval = control_buffer[off + 6];
            const endpoint_number = address & 0x0f;
            const is_in = (address & 0x80) != 0;
            const valid = switch (address) {
                0x01 => endpoint_number == 1 and !is_in and transfer_type == 2,
                0x82 => endpoint_number == 2 and is_in and transfer_type == 2,
                0x83 => endpoint_number == 3 and is_in and transfer_type == 3 and interval != 0,
                0x04 => endpoint_number == 4 and !is_in and transfer_type == 3 and interval != 0,
                else => false,
            };
            if (valid and packet != 0) {
                found |= switch (address) {
                    0x01 => 1,
                    0x82 => 2,
                    0x83 => 4,
                    0x04 => 8,
                    else => 0,
                };
                switch (address) {
                    0x01 => bulk_out_packet = packet,
                    0x82 => bulk_in_packet = packet,
                    0x83 => {
                        intr_in_packet = packet;
                        intr_in_interval = interval;
                    },
                    0x04 => {
                        intr_out_packet = packet;
                        intr_out_interval = interval;
                    },
                    else => {},
                }
            }
        }
        off += length;
    }
    if (configuration == 0 or found != 0x0f) {
        diagnostic = "AR9271 is missing one or more HTC USB endpoints";
        return false;
    }
    if (!controlRequest(0, 9, configuration, 0, &.{})) {
        diagnostic = "AR9271 SET_CONFIGURATION failed";
        return false;
    }
    @memset(&bulk_in_ring, .{});
    @memset(&bulk_out_ring, .{});
    @memset(&radio_intr_in_ring, .{});
    @memset(&radio_intr_out_ring, .{});
    @memset(&radio_data_in_ring, .{});
    bulk_in_index = 0;
    bulk_out_index = 0;
    bulk_in_cycle = 1;
    bulk_out_cycle = 1;
    radio_intr_in_index = 0;
    radio_intr_out_index = 0;
    radio_intr_in_cycle = 1;
    radio_intr_out_cycle = 1;
    radio_data_in_index = 0;
    radio_data_in_cycle = 1;

    // Build one input context for all four pipes and preserve the addressed
    // device slot. Endpoint context IDs are derived from USB endpoint number
    // and direction as required by xHCI.
    // xHCI Device Context Indices for USB endpoints 0x01, 0x82, 0x83, 0x04.
    const ids = [_]usize{ 2, 5, 7, 8 };
    @memset(&input_context, 0);
    contextWord(&input_context, 0, 1).* = 1;
    for (ids) |id| contextWord(&input_context, 0, 1).* |= @as(u32, 1) << @intCast(id);
    contextWord(&input_context, 1, 0).* = (@as(u32, speed) << 20) | (@as(u32, 8) << 27);
    contextWord(&input_context, 1, 1).* = @as(u32, @intCast(port + 1)) << 16;
    const intr_interval_in = ar9271InterruptInterval(speed, intr_in_interval);
    const intr_interval_out = ar9271InterruptInterval(speed, intr_out_interval);
    setRadioEndpointContext(2, bulk_out_packet, 2, @intFromPtr(&bulk_out_ring), 0);
    setRadioEndpointContext(5, bulk_in_packet, 6, @intFromPtr(&radio_data_in_ring), 0);
    setRadioEndpointContext(7, intr_in_packet, 7, @intFromPtr(&radio_intr_in_ring), intr_interval_in);
    setRadioEndpointContext(8, intr_out_packet, 3, @intFromPtr(&radio_intr_out_ring), intr_interval_out);
    const configured = runCommand(@intFromPtr(&input_context), 0, (12 << 10) | (@as(u32, slot_id) << 24));
    if (configured == null or ((configured.?.status >> 24) & 0xff) != 1) {
        diagnostic = "xHCI could not configure AR9271 HTC endpoints";
        return false;
    }
    wifi.markAr9271EndpointsConfigured();
    return true;
}

/// Convert USB bInterval into the xHCI endpoint-context exponent. High-speed
/// values are powers of two microframes; full/low-speed values are frames and
/// xHCI rounds their 8-microframe intervals down to a power of two.
fn ar9271InterruptInterval(speed: u8, b_interval: u8) u8 {
    if (speed >= 3) return @min(15, if (b_interval == 0) 0 else b_interval - 1);
    const microframes = @as(u32, @max(1, b_interval)) * 8;
    const exponent: u32 = 31 - @as(u32, @clz(microframes));
    return @intCast(@max(3, @min(10, exponent)));
}

fn setRadioEndpointContext(id: usize, packet: u16, endpoint_type: u32, ring_address: u64, interval: u8) void {
    contextWord(&input_context, id + 1, 0).* = @as(u32, interval) << 16;
    contextWord(&input_context, id + 1, 1).* = (@as(u32, packet) << 16) | 3 | (endpoint_type << 3);
    contextWord(&input_context, id + 1, 2).* = @as(u32, @truncate(ring_address)) | 1;
    contextWord(&input_context, id + 1, 3).* = @truncate(ring_address >> 32);
    contextWord(&input_context, id + 1, 4).* = packet;
}

/// Complete the bootstrap portion of the AR9271 HTC transport. Scanning still
/// requires the ath9k register/EEPROM initialization and 802.11 receive path.
fn initializeAr9271Htc() bool {
    var body: [32]u8 = undefined;
    const ready_message = receiveHtcMessage(&body) orelse {
        diagnostic = "AR9271 firmware did not send HTC_READY";
        return false;
    };
    if (ready_message.id != 1 or ready_message.body_len < 6) {
        diagnostic = "AR9271 HTC_READY payload is truncated";
        return false;
    }

    // Establish the complete ath9k_htc service set, in the order expected by
    // the firmware. Keep target-assigned HTC endpoint IDs rather than assuming
    // a fixed service-to-endpoint mapping.
    radio_control_ep = connectAr9271Service(0x0100, 3, 4) orelse return false;
    radio_beacon_ep = connectAr9271Service(0x0101, 2, 1) orelse return false;
    radio_cab_ep = connectAr9271Service(0x0102, 2, 1) orelse return false;
    radio_uapsd_ep = connectAr9271Service(0x0103, 2, 1) orelse return false;
    radio_management_ep = connectAr9271Service(0x0104, 2, 1) orelse return false;
    radio_data_vo_ep = connectAr9271Service(0x0105, 2, 1) orelse return false;
    radio_data_vi_ep = connectAr9271Service(0x0106, 2, 1) orelse return false;
    radio_data_be_ep = connectAr9271Service(0x0107, 2, 1) orelse return false;
    radio_data_bk_ep = connectAr9271Service(0x0108, 2, 1) orelse return false;

    // Set bulk transmit credits, then complete HTC setup as the target expects.
    const pipe_config = [_]u8{ 1, 33 };
    if (!sendHtcMessage(5, &pipe_config)) return false;
    const config_response = receiveHtcMessage(&body) orelse {
        diagnostic = "AR9271 HTC pipe configuration timed out";
        return false;
    };
    if (config_response.id != 6) {
        diagnostic = "AR9271 HTC pipe configuration was rejected";
        return false;
    }
    if (!sendHtcMessage(4, &.{})) return false;
    return true;
}

fn connectAr9271Service(service_id: u16, downlink_pipe: u8, uplink_pipe: u8) ?u8 {
    const request = [_]u8{
        @truncate(service_id >> 8), @truncate(service_id),
        0,                          0,
        downlink_pipe,              uplink_pipe,
        0,                          0,
    };
    if (!sendHtcMessage(2, &request)) {
        diagnostic = "AR9271 HTC service request failed";
        return null;
    }
    var response_body: [32]u8 = undefined;
    const response = receiveHtcMessage(&response_body) orelse {
        diagnostic = "AR9271 HTC service response timed out";
        return null;
    };
    if (response.id != 3 or response.body_len < 8 or readBe16(&response_body, 0) != service_id or
        response_body[2] != 0 or response_body[3] == 0)
    {
        diagnostic = "AR9271 HTC service connection was rejected";
        return null;
    }
    return response_body[3];
}

fn sendHtcMessage(message_id: u16, body: []const u8) bool {
    const payload_len = body.len + 2;
    const total_len = payload_len + 8;
    if (total_len > htc_tx_buffer.len) return false;
    @memset(&htc_tx_buffer, 0);
    htc_tx_buffer[0] = 0; // HTC control endpoint.
    putBe16(&htc_tx_buffer, 2, @intCast(payload_len));
    putBe16(&htc_tx_buffer, 8, message_id);
    @memcpy(htc_tx_buffer[10..total_len], body);
    const sent = radioInterruptTransfer(false, htc_tx_buffer[0..total_len]) orelse {
        diagnostic = "AR9271 HTC interrupt OUT transfer failed";
        return false;
    };
    if (sent != total_len) {
        diagnostic = "AR9271 HTC interrupt OUT transfer was short";
        return false;
    }
    return true;
}

fn receiveHtcMessage(body: []u8) ?HtcMessageInfo {
    var frame: [512]u8 = undefined;
    const transferred = radioInterruptTransfer(true, &frame) orelse return null;
    if (transferred < 10 or frame[0] != 0) return null;
    const payload_len = readBe16(&frame, 2);
    if (payload_len < 2 or @as(usize, payload_len) + 8 > transferred) return null;
    const message_id = readBe16(&frame, 8);
    const body_len = @as(usize, payload_len) - 2;
    if (body_len > body.len) return null;
    @memcpy(body[0..body_len], frame[10 .. 10 + body_len]);
    return .{ .id = message_id, .body_len = body_len };
}

/// Send one synchronous WMI control command over the HTC control service and
/// wait for its matching response sequence number on the interrupt IN pipe.
fn wmiCommand(command_id: u16, payload: []const u8, response: []u8, response_len_out: *usize) bool {
    const wmi_payload_len = payload.len + 4;
    const total_len = wmi_payload_len + 8;
    if (total_len > htc_tx_buffer.len or payload.len > 0xffff - 4) return false;
    radio_wmi_seq_no +%= 1;
    @memset(&htc_tx_buffer, 0);
    htc_tx_buffer[0] = radio_control_ep;
    putBe16(&htc_tx_buffer, 2, @intCast(wmi_payload_len));
    putBe16(&htc_tx_buffer, 8, command_id);
    putBe16(&htc_tx_buffer, 10, radio_wmi_seq_no);
    @memcpy(htc_tx_buffer[12..total_len], payload);
    const sent = radioInterruptTransfer(false, htc_tx_buffer[0..total_len]) orelse return false;
    if (sent != total_len) return false;

    response_len_out.* = 0;
    var frame: [512]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        const received = radioInterruptTransfer(true, &frame) orelse return false;
        if (received < 12 or frame[0] != radio_control_ep) continue;
        const frame_payload_len = readBe16(&frame, 2);
        if (frame_payload_len < 4 or @as(usize, frame_payload_len) + 8 > received) continue;

        const received_command = readBe16(&frame, 8);
        // ath9k routes asynchronous WMI events (0x1xxx) separately from
        // command replies, and drops replies from an older sequence number.
        if ((received_command & 0x1000) != 0 or received_command != command_id or
            readBe16(&frame, 10) != radio_wmi_seq_no) continue;

        const body_len = @as(usize, frame_payload_len) - 4;
        if (body_len > response.len) return false;
        @memcpy(response[0..body_len], frame[12 .. 12 + body_len]);
        response_len_out.* = body_len;
        return true;
    }
    return false;
}

/// Read one 32-bit MAC register using AR_WMI_CMD_REG_READ.
fn wmiReadRegister(address: u32, value: *u32) bool {
    var request: [4]u8 = undefined;
    var response: [4]u8 = undefined;
    var response_len: usize = 0;
    putBe32(&request, 0, address);
    if (!wmiCommand(0x014, &request, &response, &response_len) or response_len != 4) return false;
    value.* = be32(&response, 0);
    return true;
}

/// Read one 16-bit AR9271 EEPROM word. The EEPROM address is exposed through
/// the MAC register window; a read of its mapped address starts the operation,
/// then H_EEP_STS_DATA is polled until BUSY and PROT_ACCESS clear. This
/// follows ath9k's USB EEPROM accessor: BUSY_ACCESS and ABSENT_ACCESS are
/// status history flags and are not part of its completion mask.
fn wmiReadEepromWord(offset: u16, value: *u16) bool {
    const address = 0x2000 + (@as(u32, offset) << 2);
    var ignored: u32 = 0;
    if (!wmiReadRegister(address, &ignored)) return false;

    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        var status: u32 = 0;
        if (!wmiReadRegister(0x407c, &status)) return false;
        if ((status & 0x0005_0000) != 0) continue; // EEPROM BUSY or protected access.
        value.* = @truncate(status & 0xffff);
        return true;
    }
    return false;
}

/// Write one AR9271 MAC register through the firmware's WMI register service.
/// Radio bring-up code must use this after HTC/WMI_CONTROL is connected; direct
/// USB control requests are only valid for the cold firmware upload.
fn wmiWriteRegister(address: u32, value: u32) bool {
    var request: [8]u8 = undefined;
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    putBe32(&request, 0, address);
    putBe32(&request, 4, value);
    return wmiCommand(0x015, &request, &response, &response_len); // WMI_REG_WRITE_CMDID
}

/// Write up to 62 register/value pairs in one firmware command. This matches
/// ath9k's WMI_REG_WRITE vector format and stays within the 512-byte HTC frame.
fn wmiWriteRegisterBatch(entries: []const ar9271_ini.RegisterValue) bool {
    const max_entries = 62;
    var first: usize = 0;
    while (first < entries.len) {
        const batch_count = @min(max_entries, entries.len - first);
        var request: [max_entries * 8]u8 = undefined;
        for (0..batch_count) |index| {
            const entry = entries[first + index];
            putBe32(&request, index * 8, entry.address);
            putBe32(&request, index * 8 + 4, entry.value);
        }
        var response: [8]u8 = undefined;
        var response_len: usize = 0;
        if (!wmiCommand(0x015, request[0 .. batch_count * 8], &response, &response_len)) return false;
        first += batch_count;
    }
    return true;
}

/// Apply the AR9271 common, 2.4 GHz HT20, and ANI initialization tables.
/// Caller must complete chip reset and supply EEPROM-specific board/gain values
/// before treating the radio as initialized.
fn applyAr9271BaseInitTables() bool {
    return wmiWriteRegisterBatch(&ar9271_ini.ar9271Common_9271) and
        wmiWriteRegisterBatch(&ar9271_ini.ar9271Modes_9271) and
        wmiWriteRegisterBatch(&ar9271_ini.ar9271Modes_9271_ANI_reg);
}

/// Run the AR9271's first-boot RTC/MAC reset and 2.4 GHz PLL sequence.
/// Timer ticks provide a conservative settle interval; USB enumeration occurs
/// after the kernel timer interrupt is active.
fn resetAndStartAr9271Clock() bool {
    if (!wmiWriteRegister(0x704c, 0x3)) return false; // force wake + wake-on-interrupt
    // ath9k performs this AR9271-only radio reset before the first chip reset.
    // The MAC/BB reset below does not assert the external RF reset line.
    if (!wmiWriteRegister(0x50044, 0x20)) {
        diagnostic = "AR9271 RF reset assertion failed";
        return false;
    }
    if (!waitAr9271Ticks(1)) {
        diagnostic = "AR9271 RF reset settle timed out";
        return false;
    }
    if (!wmiWriteRegister(0x4000, 0x1)) return false; // AR_RC_AHB
    if (!wmiWriteRegister(0x7040, 0)) return false; // assert RTC reset
    if (!waitAr9271Ticks(1)) return false;
    if (!wmiWriteRegister(0x4000, 0)) return false;
    if (!wmiWriteRegister(0x7040, 1)) return false;
    if (!waitAr9271Register(0x7044, 0x0f, 0x02)) return false; // RTC_STATUS_ON

    // First MAC warm reset after RTC power-on.
    if (!wmiWriteRegister(0x704c, 0x3)) return false;
    if (!wmiWriteRegister(0x4000, 0x1)) return false;
    if (!wmiWriteRegister(0x7000, 0x1)) return false; // AR_RTC_RC_MAC_WARM
    if (!waitAr9271Ticks(1)) return false;
    if (!wmiWriteRegister(0x7000, 0)) return false;
    if (!waitAr9271Register(0x7000, 0x3, 0)) return false;
    if (!wmiWriteRegister(0x4000, 0)) return false;

    // AR9271 117 MHz core: refdiv=5, pll_div=0x2c.
    if (!wmiWriteRegister(0x7014, 0x142c)) return false;
    if (!waitAr9271Ticks(1)) return false;
    if (!wmiWriteRegister(0x50040, 0x304)) return false;
    if (!waitAr9271Ticks(1)) return false;
    if (!wmiWriteRegister(0x7048, 0x2)) return false; // force derived RTC clock
    // Release the RF reset and gate the MAC exactly as the AR9271 first-reset
    // path does before programming its common/mode initialization tables.
    if (!wmiWriteRegister(0x50044, 0x4000)) {
        diagnostic = "AR9271 MAC gate release failed";
        return false;
    }
    if (!waitAr9271Ticks(1)) {
        diagnostic = "AR9271 MAC gate settle timed out";
        return false;
    }
    return true;
}

fn waitAr9271Ticks(ticks: u64) bool {
    const started = kernel_state.uptime();
    var spins: usize = 0;
    while (kernel_state.uptime() -| started < ticks and spins < 20_000_000) : (spins += 1) {
        asm volatile ("pause");
    }
    return kernel_state.uptime() -| started >= ticks;
}

fn waitAr9271Register(address: u32, mask: u32, expected: u32) bool {
    var attempt: usize = 0;
    while (attempt < 20) : (attempt += 1) {
        var value: u32 = 0;
        if (!wmiReadRegister(address, &value)) return false;
        if ((value & mask) == expected) return true;
        if (!waitAr9271Ticks(1)) return false;
    }
    return false;
}

/// Apply receive-side EEPROM modal calibration, start the HTC PHY in 11ng
/// mode, initialize the target MAC, and enable receive. TX power calibration
/// is deliberately not claimed here; the current driver only needs passive RX
/// to discover beacons and probe responses.
fn initializeAr9271Radio() bool {
    const eeprom = wifi.ar9271EepromInfo() orelse return false;
    if (!resetAndStartAr9271Clock()) {
        diagnostic = "AR9271 RTC/MAC reset or PLL bring-up failed";
        return false;
    }
    if (!applyAr9271BaseInitTables()) {
        diagnostic = "AR9271 base PHY tables could not be applied";
        return false;
    }
    if (!applyAr9271ReceiveCalibration(eeprom)) {
        diagnostic = "AR9271 EEPROM receive calibration failed";
        return false;
    }
    if (!acquireAr9271RfBus()) {
        diagnostic = "AR9271 could not acquire the initial RF bus";
        return false;
    }
    const initial_channel_tuned = tuneAr9271Channel(1);
    const initial_rf_bus_released = releaseAr9271RfBus();
    if (!initial_channel_tuned or !initial_rf_bus_released) {
        diagnostic = "AR9271 could not tune its initial receive channel";
        return false;
    }
    if (!wmiSetPhyMode(1)) {
        diagnostic = "AR9271 rejected 11ng PHY mode";
        return false;
    }
    if (!calibrateAr9271CarrierLeakage()) {
        diagnostic = "AR9271 carrier-leakage/offset calibration failed";
        return false;
    }
    if (!loadAr9271InitialNoiseFloor()) {
        diagnostic = "AR9271 initial noise-floor load did not complete";
        return false;
    }
    if (!wmiAthInit()) {
        diagnostic = "AR9271 ATH_INIT failed";
        return false;
    }
    if (!wmiStartReceive()) {
        diagnostic = "AR9271 START_RECV failed";
        return false;
    }
    if (!createAr9271MonitorInterface(eeprom.mac)) {
        diagnostic = "AR9271 monitor interface setup failed";
        return false;
    }
    if (!configureAr9271MonitorReceive()) {
        diagnostic = "AR9271 monitor receive filters could not be configured";
        return false;
    }
    if (!startAr9271NoiseFloorCalibration()) {
        diagnostic = "AR9271 could not start receive noise-floor calibration";
        return false;
    }
    return true;
}

/// Create the HTC firmware's monitor VAP and its self station entry. Without
/// this, firmware can filter out beacons for networks we are not associated
/// with, even though the host bulk-IN endpoint is active.
fn createAr9271MonitorInterface(mac: [6]u8) bool {
    var vif: [12]u8 = @splat(0);
    vif[0] = 0; // first virtual interface
    vif[1] = 8; // HTC_M_MONITOR
    @memcpy(vif[2..8], &mac);
    putBe16(&vif, 9, 2304); // standard RTS threshold
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    if (!wmiCommand(0x013, &vif, &response, &response_len)) return false; // WMI_VAP_CREATE_CMDID

    var station: [22]u8 = @splat(0);
    @memcpy(station[0..6], &mac);
    station[12] = 0; // station index
    station[13] = 0; // VAP index
    station[14] = 1; // is_vif_sta
    putBe16(&station, 19, 0xffff); // max AMPDU
    if (wmiCommand(0x010, &station, &response, &response_len)) return true; // WMI_NODE_CREATE_CMDID

    // Roll back the VAP if the self-node command failed.
    if (!wmiCommand(0x012, &vif, &response, &response_len)) diagnostic = "AR9271 monitor station failed; VAP rollback also failed";
    return false;
}

/// Put the MAC in monitor operating mode and enable the receive filters used
/// by ath9k_htc for monitor scans. AR_RX_FILTER bits mirror ath9k's register
/// definitions; 0x400 is COMP_BAR, which ath9k_hw_setrxfilter always adds.
fn configureAr9271MonitorReceive() bool {
    // NL80211_IFTYPE_MONITOR clears STA_AP/ADHOC and enables key search mode.
    if (!wmiModifyRegister(0x8004, 0x1000_0000, 0x0003_0000)) return false; // AR_STA_ID1

    // Accept unicast, multicast, broadcast, beacons, probe requests, and
    // promiscuous traffic so probe responses from other BSSes reach the host.
    const receive_filter = 0x0000_04b7;
    if (!wmiWriteRegister(0x803c, receive_filter)) return false; // AR_RX_FILTER
    if (!wmiWriteRegister(0x8040, 0xffff_ffff)) return false; // AR_MCAST_FIL0
    if (!wmiWriteRegister(0x8044, 0xffff_ffff)) return false; // AR_MCAST_FIL1
    return true;
}

fn applyAr9271ReceiveCalibration(eeprom: wifi.Ar9271EepromInfo) bool {
    const board = eeprom.board;
    if (board.antenna_control_chain0 == 0xffff_ffff or board.antenna_control_common == 0xffff_ffff) return false;
    if (!wmiWriteRegister(0x9960, board.antenna_control_chain0)) return false; // AR_PHY_SWITCH_CHAIN_0
    if (!wmiWriteRegister(0x9964, board.antenna_control_common)) return false; // AR_PHY_SWITCH_COM
    if (!wmiSetField(0x9844, 0x0000_3f80, 7, board.switch_settling)) return false;
    if (!wmiSetField(0x9850, 0x0000_00ff, 0, board.adc_desired_size)) return false;
    if (!wmiSetField(0x9850, 0x0000_ff00, 8, board.pga_desired_size)) return false;

    // Complete the 4-kbit modal receive setup. The post-TX RX-on delay keeps
    // the PHY's receive timing aligned with this board's RF front end, and
    // both CCA thresholds must match the EEPROM's -62 dBm detection target.
    if (!wmiSetField(0x9828, 0x00ff_0000, 16, board.tx_end_to_rx_on)) return false; // AR_PHY_RF_CTL3
    if (!wmiSetField(0x9864, 0x000f_f000, 12, board.cca_threshold62)) return false; // AR_PHY_CCA
    if (!wmiSetField(0x99b8, 0x0000_00ff, 0, board.cca_threshold62)) return false; // AR_PHY_EXT_CCA0

    // Modal RX gain trims are mirrored to the second PHY block as in ath9k's
    // 4-kbit EEPROM path. AR9271 itself is 1x1; the mirror is harmless and
    // keeps the shared register setup consistent with its silicon layout.
    for ([_]u32{ 0x9848, 0xa848 }) |address| {
        const tx_rx_attenuation = if ((eeprom.version & 0x0fff) >= 3) board.tx_rx_attenuation else 23;
        if (!wmiSetField(address, 0x0000_3f80, 7, tx_rx_attenuation)) return false;
        if (!wmiSetField(address, 0x001f_c000, 14, board.rx_tx_margin)) return false;
    }
    if ((eeprom.version & 0x0fff) >= 3) {
        for ([_]u32{ 0xa20c, 0xb20c }) |address| {
            if (!wmiSetField(address, 0x0000_001f, 0, board.bsw_attenuation)) return false;
            if (!wmiSetField(address, 0x0000_3c00, 10, board.bsw_margin)) return false;
            if (!wmiSetField(address, 0x0000_0fc0, 6, board.xatten2_db)) return false;
            if (!wmiSetField(address, 0x003e_0000, 17, board.xatten2_margin)) return false;
        }
    }
    if (!wmiSetField(0x9920, 0x0000_001f, 0, board.iq_cal_q)) return false;
    if (!wmiSetField(0x9920, 0x0000_07e0, 5, board.iq_cal_i)) return false;
    return true;
}

/// Run ath9k's AR9285-family CLC sequence used by AR9271 for 2.4 GHz HT20.
/// The short AGC offset calibration is polled through WMI with a bounded
/// timeout. Cleanup restores the PHY controls on both success and failure.
fn calibrateAr9271CarrierLeakage() bool {
    const cl_cal_ctl: u32 = 0xa358;
    const phy_turbo: u32 = 0x9804;
    const phy_tpcrg1: u32 = 0xa258;
    const phy_adc_ctl: u32 = 0x982c;

    if (!wmiModifyRegister(cl_cal_ctl, ar9271_cl_cal_enable | ar9271_parallel_cal_enable, 0)) return false;
    if (!wmiModifyRegister(phy_turbo, ar9271_turbo_dyn2040, 0) or
        !wmiModifyRegister(ar9271_agc_control, 0, ar9271_agc_filter_cal) or
        !wmiModifyRegister(phy_tpcrg1, 0, ar9271_pd_cal_enable) or
        !wmiModifyRegister(ar9271_agc_control, ar9271_agc_cal, 0))
    {
        _ = wmiModifyRegister(phy_turbo, 0, ar9271_turbo_dyn2040);
        _ = wmiModifyRegister(cl_cal_ctl, 0, ar9271_parallel_cal_enable | ar9271_cl_cal_enable);
        return false;
    }
    if (!waitAr9271Register(ar9271_agc_control, ar9271_agc_cal, 0)) {
        _ = wmiModifyRegister(phy_turbo, 0, ar9271_turbo_dyn2040);
        _ = wmiModifyRegister(cl_cal_ctl, 0, ar9271_parallel_cal_enable | ar9271_cl_cal_enable);
        return false;
    }
    if (!wmiModifyRegister(phy_turbo, 0, ar9271_turbo_dyn2040) or
        !wmiModifyRegister(cl_cal_ctl, 0, ar9271_parallel_cal_enable | ar9271_cl_cal_enable)) return false;

    if (!wmiModifyRegister(phy_adc_ctl, 0, ar9271_adc_off_pwdadc) or
        !wmiModifyRegister(ar9271_agc_control, ar9271_agc_filter_cal, 0) or
        !wmiModifyRegister(phy_tpcrg1, ar9271_pd_cal_enable, 0) or
        !wmiModifyRegister(ar9271_agc_control, ar9271_agc_cal, 0))
    {
        _ = wmiModifyRegister(phy_adc_ctl, ar9271_adc_off_pwdadc, 0);
        _ = wmiModifyRegister(cl_cal_ctl, 0, ar9271_cl_cal_enable);
        _ = wmiModifyRegister(ar9271_agc_control, 0, ar9271_agc_filter_cal);
        return false;
    }
    if (!waitAr9271Register(ar9271_agc_control, ar9271_agc_cal, 0)) {
        _ = wmiModifyRegister(phy_adc_ctl, ar9271_adc_off_pwdadc, 0);
        _ = wmiModifyRegister(cl_cal_ctl, 0, ar9271_cl_cal_enable);
        _ = wmiModifyRegister(ar9271_agc_control, 0, ar9271_agc_filter_cal);
        return false;
    }
    return wmiModifyRegister(phy_adc_ctl, ar9271_adc_off_pwdadc, 0) and
        wmiModifyRegister(cl_cal_ctl, 0, ar9271_cl_cal_enable) and
        wmiModifyRegister(ar9271_agc_control, 0, ar9271_agc_filter_cal);
}

fn wmiSetField(address: u32, mask: u32, shift: u5, value: u8) bool {
    const set_bits = (@as(u32, value) << shift) & mask;
    return wmiModifyRegister(address, set_bits, mask);
}

/// Program the AR9271 2.4 GHz fractional synthesizer for an 802.11 channel.
/// The caller must first complete the chip/PHY initialization and board
/// calibration, and must allow the synthesizer and channel calibration to
/// settle before receiving frames. Channels 1..13 are the supported scan
/// range; channel 14 requires the Japan-specific CCK FIR setup.
fn tuneAr9271Channel(channel: u8) bool {
    if (channel < 1 or channel > 13) return false;
    const frequency_mhz: u32 = 2407 + @as(u32, channel) * 5;
    const channel_select = (frequency_mhz * 0x1_0000) / 15;
    var synth_control: u32 = 0;
    if (!wmiReadRegister(0x9874, &synth_control)) return false; // AR_PHY_SYNTH_CONTROL
    synth_control &= 0xc000_0000;
    synth_control |= (1 << 29) | (1 << 28) | channel_select; // 2 GHz fractional mode
    if (!wmiWriteRegister(0x9874, synth_control)) return false;
    return setAr9271DeltaSlope(frequency_mhz);
}

/// Keep OFDM timing aligned to the synthesizer frequency, as ath9k does on
/// every channel change. This is required even though the scan only receives.
fn setAr9271DeltaSlope(frequency_mhz: u32) bool {
    if (frequency_mhz == 0) return false;
    const coefficient: u32 = 0x6400_0000 / frequency_mhz;
    const full = ar9271DeltaSlopeValues(coefficient);
    const half = ar9271DeltaSlopeValues((9 * coefficient) / 10);
    const timing3 = ((full.mantissa << 17) & 0xfffe_0000) |
        ((full.exponent << 13) & 0x0001_e000);
    if (!wmiModifyRegister(0x9814, timing3, 0xfffe_0000 | 0x0001_e000)) return false;
    const half_gi = ((half.mantissa << 4) & 0x0007_fff0) | (half.exponent & 0xf);
    return wmiModifyRegister(0x99d0, half_gi, 0x0007_fff0 | 0x0000_000f);
}

fn ar9271DeltaSlopeValues(coefficient: u32) struct { mantissa: u32, exponent: u32 } {
    const msb: u32 = 31 - @as(u32, @clz(coefficient));
    const exponent: u32 = 14 - (msb - 24);
    const rounded = coefficient + (@as(u32, 1) << @intCast(24 - exponent - 1));
    return .{
        .mantissa = rounded >> @intCast(24 - exponent),
        .exponent = exponent - 16,
    };
}

/// Acquire the analog PHY bus before programming the RF synthesizer. The RF
/// grant is polled with a bounded timeout; a failure never leaves RX stopped
/// or leaves the host holding the bus indefinitely.
fn acquireAr9271RfBus() bool {
    if (!wmiWriteRegister(0x997c, 1)) return false; // AR_PHY_RFBUS_REQ_EN
    if (waitAr9271Register(0x9c20, 1, 1)) return true; // AR_PHY_RFBUS_GRANT_EN
    _ = wmiWriteRegister(0x997c, 0);
    return false;
}

fn releaseAr9271RfBus() bool {
    var rx_delay: u32 = 0;
    if (!wmiReadRegister(0x9914, &rx_delay)) {
        _ = wmiWriteRegister(0x997c, 0);
        return false;
    }
    // AR_PHY_ACTIVE_EN powers up the baseband and starts the synthesizer.
    // The AR9271 init table explicitly leaves this register disabled.
    if (!wmiWriteRegister(0x981c, 1)) {
        _ = wmiWriteRegister(0x997c, 0);
        return false;
    }
    // ath9k waits RX_DELAY / 10 plus the base activation delay before release.
    const delay_ticks: u64 = @max(1, ((rx_delay & 0x3fff) / 10 + 100 + 9_999) / 10_000);
    const settled = waitAr9271Ticks(delay_ticks);
    const released = wmiWriteRegister(0x997c, 0);
    return settled and released;
}

/// Switch the active receive channel in firmware order. The RX engine is
/// stopped and drained before touching the synthesizer, then restarted after
/// the PLL has had time to settle.
fn switchAr9271ReceiveChannel(channel: u8) bool {
    if (!wmiStopReceive()) return false;
    if (!wmiFlushReceive()) {
        _ = wmiStartReceive();
        return false;
    }
    if (!acquireAr9271RfBus()) {
        _ = wmiStartReceive();
        return false;
    }
    const tuned = tuneAr9271Channel(channel);
    const released = releaseAr9271RfBus();
    if (!tuned or !released) {
        _ = wmiStartReceive();
        return false;
    }
    if (!wmiStartReceive()) return false;
    return startAr9271NoiseFloorCalibration();
}

/// Start a passive scan on 2.4 GHz channels 1..13. Channel dwell is scheduled
/// across main-loop polls so drawing, keyboard input, and Ethernet stay live.
pub fn startAr9271Scan() bool {
    if (radio_data_in_failed) {
        wifi.setAr9271DriverError(diagnostic);
        return false;
    }
    if (!ar9271_radio_initialized or ar9271_scan_active or !wifi.beginAr9271Scan()) return false;
    if (!switchAr9271ReceiveChannel(1)) {
        ar9271_scan_active = false;
        wifi.finishAr9271Scan(false);
        diagnostic = "AR9271 could not tune channel 1";
        wifi.setAr9271DriverError(diagnostic);
        return false;
    }
    ar9271_scan_active = true;
    ar9271_scan_channel = 1;
    // A 300 ms passive dwell spans multiple common 100-TU beacon intervals,
    // making discovery less sensitive to when the scan begins.
    ar9271_scan_deadline = kernel_state.uptime() + 30;
    wifi.setAr9271ScanChannel(1);
    return true;
}

/// Advance the passive channel sweep. Returns true when the UI status changes.
pub fn pollAr9271Scan() bool {
    if (ar9271_scan_active and radio_data_in_failed) {
        ar9271_scan_active = false;
        wifi.finishAr9271Scan(false);
        wifi.setAr9271DriverError(diagnostic);
        return true;
    }
    if (!ar9271_scan_active or kernel_state.uptime() < ar9271_scan_deadline) return false;
    if (ar9271_scan_channel < 13) {
        const next_channel = ar9271_scan_channel + 1;
        if (!switchAr9271ReceiveChannel(next_channel)) {
            ar9271_scan_active = false;
            wifi.finishAr9271Scan(false);
            diagnostic = "AR9271 channel sweep stopped after a tune failure";
            wifi.setAr9271DriverError(diagnostic);
            return true;
        }
        ar9271_scan_channel = next_channel;
        wifi.setAr9271ScanChannel(next_channel);
        ar9271_scan_deadline = kernel_state.uptime() + 30;
        return true;
    }
    ar9271_scan_active = false;
    const returned_to_home_channel = switchAr9271ReceiveChannel(1);
    wifi.finishAr9271Scan(returned_to_home_channel);
    if (!returned_to_home_channel) {
        diagnostic = "AR9271 scan finished; return-to-channel-1 tune failed";
        wifi.setAr9271DriverError(diagnostic);
    }
    return true;
}

/// Atomically update selected register bits using WMI_REG_RMW. `clear_mask`
/// and `set_mask` are kept separate because several radio registers have
/// write-one and self-clearing bits that must not be replayed from a readback.
fn wmiModifyRegister(address: u32, set_mask: u32, clear_mask: u32) bool {
    var request: [12]u8 = undefined;
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    putBe32(&request, 0, address);
    putBe32(&request, 4, set_mask);
    putBe32(&request, 8, clear_mask);
    return wmiCommand(0x020, &request, &response, &response_len); // WMI_REG_RMW_CMDID
}

fn wmiSetPhyMode(mode: u16) bool {
    var request: [2]u8 = undefined;
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    putBe16(&request, 0, mode);
    return wmiCommand(0x00f, &request, &response, &response_len); // WMI_SET_MODE_CMDID
}

fn wmiAthInit() bool {
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    return wmiCommand(0x006, &.{}, &response, &response_len); // WMI_ATH_INIT_CMDID
}

fn wmiStartReceive() bool {
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    return wmiCommand(0x00c, &.{}, &response, &response_len); // WMI_START_RECV_CMDID
}

/// Start an updating noise-floor calibration after the PHY is on the selected
/// channel. This is the ath9k AGC_CONTROL sequence with update enabled; the
/// calibration runs in hardware while the host continues receiving frames.
/// It complements the EEPROM RX trims and does not replace AR9271 CLC/PA setup.
fn startAr9271NoiseFloorCalibration() bool {
    if (!wmiModifyRegister(ar9271_agc_control, ar9271_agc_enable_nf, ar9271_agc_no_update_nf)) return false;
    return wmiModifyRegister(ar9271_agc_control, ar9271_agc_nf, 0);
}

/// Seed the AR9271 CCA noise floor with its ath9k nominal 2.4 GHz value,
/// request the hardware to load it, wait for the self-clearing NF bit, then
/// restore the normal -50 dBm calibration ceiling for subsequent updates.
fn loadAr9271InitialNoiseFloor() bool {
    const cca_register: u32 = 0x9864;
    var cca: u32 = 0;
    if (!wmiReadRegister(cca_register, &cca)) return false;
    const nominal_nf: i32 = -118;
    const encoded_nf = (@as(u32, @bitCast(nominal_nf)) << 1) & 0x1ff;
    if (!wmiWriteRegister(cca_register, (cca & ~@as(u32, 0x1ff)) | encoded_nf)) return false;
    if (!wmiModifyRegister(ar9271_agc_control, 0, ar9271_agc_enable_nf | ar9271_agc_no_update_nf) or
        !wmiModifyRegister(ar9271_agc_control, ar9271_agc_nf, 0)) return false;
    if (!waitAr9271Register(ar9271_agc_control, ar9271_agc_nf, 0)) return false;
    const max_calibration_ceiling = (@as(u32, @bitCast(@as(i32, -50))) << 1) & 0x1ff;
    return wmiModifyRegister(cca_register, max_calibration_ceiling, 0x1ff);
}

fn wmiStopReceive() bool {
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    return wmiCommand(0x00d, &.{}, &response, &response_len); // WMI_STOP_RECV_CMDID
}

fn wmiFlushReceive() bool {
    var response: [8]u8 = undefined;
    var response_len: usize = 0;
    return wmiCommand(0x00e, &.{}, &response, &response_len); // WMI_FLUSH_RECV_CMDID
}

fn radioInterruptTransfer(input: bool, bytes: []u8) ?usize {
    if (bytes.len == 0 or bytes.len > radio_buffer.len or slot_id == 0) return null;
    const endpoint_id: u8 = if (input) 7 else 8;
    const ring = if (input) &radio_intr_in_ring else &radio_intr_out_ring;
    const index = if (input) &radio_intr_in_index else &radio_intr_out_index;
    const cycle = if (input) &radio_intr_in_cycle else &radio_intr_out_cycle;
    if (input) {
        @memset(radio_buffer[0..bytes.len], 0);
    } else {
        @memcpy(radio_buffer[0..bytes.len], bytes);
    }
    ring[index.*] = .{ .parameter = @intFromPtr(&radio_buffer), .status = @intCast(bytes.len), .control = (1 << 10) | (1 << 5) | @as(u32, cycle.*) };
    index.* += 1;
    if (index.* == trb_count - 1) {
        ring[index.*] = .{ .parameter = @intFromPtr(ring), .status = 0, .control = (6 << 10) | 2 | @as(u32, cycle.*) };
        index.* = 0;
        cycle.* ^= 1;
    }
    write32(doorbell_offset + @as(u32, slot_id) * 4, endpoint_id);
    const event = waitForTransferEvent(slot_id, endpoint_id) orelse {
        diagnostic = "AR9271 interrupt transfer timed out";
        return null;
    };
    const completion = @as(u8, @truncate(event.status >> 24));
    // HTC/WMI responses are shorter than the 512-byte receive buffer, so xHCI
    // completes interrupt-IN TRBs with SHORT_PACKET (13). That is a normal
    // successful end-of-message for IN; an OUT short packet remains an error.
    if (completion != 1 and !(input and completion == 13)) {
        diagnostic = if (completion == 6) "AR9271 interrupt endpoint stalled" else "AR9271 interrupt transfer failed";
        return null;
    }
    const residual: usize = event.status & 0x00ff_ffff;
    const actual = if (residual > bytes.len) 0 else bytes.len - residual;
    if (input and actual != 0) @memcpy(bytes[0..actual], radio_buffer[0..actual]);
    return actual;
}

/// Submit one persistent asynchronous AR9271 WLAN bulk-IN request. Keeping the
/// receive TRB outstanding avoids blocking the desktop while waiting for RF.
fn submitAr9271Rx() bool {
    if (radio_data_in_outstanding or radio_data_in_failed or !ar9271_radio_initialized or slot_id == 0) return radio_data_in_outstanding;
    @memset(&radio_data_buffer, 0);
    radio_data_in_ring[radio_data_in_index] = .{
        .parameter = @intFromPtr(&radio_data_buffer),
        .status = @intCast(radio_data_buffer.len),
        .control = (1 << 10) | (1 << 5) | @as(u32, radio_data_in_cycle),
    };
    radio_data_in_index += 1;
    if (radio_data_in_index == trb_count - 1) {
        radio_data_in_ring[radio_data_in_index] = .{
            .parameter = @intFromPtr(&radio_data_in_ring),
            .status = 0,
            .control = (6 << 10) | 2 | @as(u32, radio_data_in_cycle),
        };
        radio_data_in_index = 0;
        radio_data_in_cycle ^= 1;
    }
    write32(doorbell_offset + @as(u32, slot_id) * 4, 5); // DCI 5: USB endpoint 2 IN.
    radio_data_in_outstanding = true;
    return true;
}

/// Drain completed AR9271 WLAN bulk-IN transfers without blocking. Other
/// xHCI events are deferred for the matching storage/control transaction.
pub fn pollAr9271Rx() usize {
    if (!ar9271_radio_initialized or slot_id == 0 or !wifi.ar9271EndpointsConfigured()) return 0;
    var accepted: usize = 0;
    var drained: usize = 0;
    while (drained < event_count) : (drained += 1) {
        var event = takeDeferredTransfer(slot_id, 5);
        if (event == null) {
            const next = popHardwareEvent() orelse break;
            if (((next.control >> 10) & 0x3f) == 32 and
                ((next.control >> 24) & 0xff) == slot_id and
                ((next.control >> 16) & 0x1f) == 5)
            {
                event = next;
            } else {
                if (!deferEvent(next)) {
                    diagnostic = "xHCI deferred-event queue full while receiving Wi-Fi";
                    break;
                }
                continue;
            }
        }
        const completion = @as(u8, @truncate(event.?.status >> 24));
        radio_data_in_outstanding = false;
        if (completion != 1 and completion != 13) {
            diagnostic = if (completion == 6) "AR9271 WLAN bulk-IN endpoint stalled" else "AR9271 WLAN receive transfer failed";
            radio_data_in_failed = true;
            break;
        }
        const residual: usize = event.?.status & 0x00ff_ffff;
        if (residual > radio_data_buffer.len) {
            diagnostic = "AR9271 WLAN receive residual length is invalid";
            radio_data_in_failed = true;
            break;
        }
        accepted += wifi.ingestAr9271RxStream(
            radio_data_buffer[0 .. radio_data_buffer.len - residual],
            // ath9k registers its RX callback for every data-bearing HTC
            // service, including management and beacon; scan frames must not
            // be discarded just because firmware routed them there instead of
            // one of the four QoS data queues. The control/WMI endpoint has a
            // separate event handler and is intentionally excluded.
            &.{ radio_beacon_ep, radio_cab_ep, radio_uapsd_ep, radio_management_ep,
                radio_data_vo_ep, radio_data_vi_ep, radio_data_be_ep, radio_data_bk_ep },
        );
    }
    _ = submitAr9271Rx();
    return accepted;
}

fn putBe16(bytes: []u8, offset: usize, value: u16) void {
    bytes[offset] = @truncate(value >> 8);
    bytes[offset + 1] = @truncate(value);
}

fn putBe32(bytes: []u8, offset: usize, value: u32) void {
    bytes[offset] = @truncate(value >> 24);
    bytes[offset + 1] = @truncate(value >> 16);
    bytes[offset + 2] = @truncate(value >> 8);
    bytes[offset + 3] = @truncate(value);
}

fn readBe16(bytes: []const u8, offset: usize) u16 {
    return (@as(u16, bytes[offset]) << 8) | bytes[offset + 1];
}

/// Load the AR9271 firmware image through the device's vendor control requests.
/// Firmware starts in place; the host then performs the HTC/WMI bootstrap on
/// the already configured interrupt endpoints.
fn downloadAr9271Firmware() bool {
    const image = wifi.ar9271_firmware;
    var offset: usize = 0;
    var address: u32 = 0x501000;
    while (offset < image.len) {
        const amount = @min(control_buffer.len, image.len - offset);
        @memcpy(control_buffer[0..amount], image[offset .. offset + amount]);
        if (!controlRequest(0x40, 0x30, @truncate(address >> 8), 0, control_buffer[0..amount])) return false;
        offset += amount;
        address += @intCast(amount);
    }
    return controlRequest(0x40, 0x31, 0x9030, 0, &.{});
}

fn setBulkContext(id: usize, packet: u16, input: bool) void {
    const ring_address: u64 = if (input) @intFromPtr(&bulk_in_ring) else @intFromPtr(&bulk_out_ring);
    contextWord(&input_context, id + 1, 1).* = (@as(u32, packet) << 16) | 3 | (@as(u32, if (input) 6 else 2) << 3);
    contextWord(&input_context, id + 1, 2).* = @as(u32, @truncate(ring_address)) | 1;
    contextWord(&input_context, id + 1, 3).* = @truncate(ring_address >> 32);
    contextWord(&input_context, id + 1, 4).* = packet;
}

fn bulkTransfer(input: bool, buffer: []u8) bool {
    if (buffer.len == 0 or buffer.len > bulk_buffer.len) return false;
    const id: usize = if (input) @as(usize, mass_in_ep) * 2 + 1 else @as(usize, mass_out_ep) * 2;
    var ring = if (input) &bulk_in_ring else &bulk_out_ring;
    const index = if (input) &bulk_in_index else &bulk_out_index;
    const cycle = if (input) &bulk_in_cycle else &bulk_out_cycle;
    if (input) {
        @memset(bulk_buffer[0..buffer.len], 0);
    } else {
        @memcpy(bulk_buffer[0..buffer.len], buffer);
    }
    ring[index.*] = .{ .parameter = @intFromPtr(&bulk_buffer), .status = @intCast(buffer.len), .control = (1 << 10) | (1 << 5) | @as(u32, cycle.*) };
    index.* += 1;
    if (index.* == trb_count - 1) {
        ring[index.*] = .{ .parameter = @intFromPtr(ring), .status = 0, .control = (6 << 10) | 2 | @as(u32, cycle.*) };
        index.* = 0;
        cycle.* ^= 1;
    }
    write32(doorbell_offset + @as(u32, slot_id) * 4, @intCast(id));
    const event = waitForTransferEvent(slot_id, @intCast(id)) orelse {
        diagnostic = switch (bulk_stage) {
            .cbw => "USB BOT CBW timed out waiting for xHCI",
            .data => "USB BOT data timed out waiting for xHCI",
            .csw => "USB BOT CSW timed out waiting for xHCI",
        };
        return false;
    };
    const completion_code: u8 = @truncate(event.status >> 24);
    const completed = completion_code == 1;
    if (!completed) {
        diagnostic = if (completion_code == 6) switch (bulk_stage) {
            .cbw => "USB BOT CBW endpoint STALL",
            .data => "USB BOT data endpoint STALL",
            .csw => "USB BOT CSW endpoint STALL",
        } else if (completion_code == 4) switch (bulk_stage) {
            .cbw => "USB BOT CBW transaction error",
            .data => "USB BOT data transaction error",
            .csw => "USB BOT CSW transaction error",
        } else if (completion_code == 3) switch (bulk_stage) {
            .cbw => "USB BOT CBW babble error",
            .data => "USB BOT data babble error",
            .csw => "USB BOT CSW babble error",
        } else if (completion_code == 13) switch (bulk_stage) {
            .cbw => "USB BOT CBW unexpectedly short",
            .data => "USB BOT data unexpectedly short",
            .csw => "USB BOT CSW unexpectedly short",
        } else "USB BOT xHCI transfer completion error";
        return false;
    }
    if (input and completed) @memcpy(buffer, bulk_buffer[0..buffer.len]);
    return completed;
}

fn botCommand(command_bytes: []const u8, input: bool, data: []u8) bool {
    bot_check_condition = false;
    const command_tag = tag;
    tag +%= 1;
    var cbw: [31]u8 = @splat(0);
    if (command_bytes.len == 0 or command_bytes.len > 16) return false;
    putLe32(&cbw, 0, 0x43425355);
    putLe32(&cbw, 4, command_tag);
    putLe32(&cbw, 8, @intCast(data.len));
    cbw[12] = if (input) 0x80 else 0;
    cbw[14] = @intCast(command_bytes.len);
    @memcpy(cbw[15 .. 15 + command_bytes.len], command_bytes);
    bulk_stage = .cbw;
    if (!bulkTransfer(false, &cbw)) return false;
    if (data.len != 0) {
        bulk_stage = .data;
        if (!bulkTransfer(input, data)) return false;
    }
    var csw: [13]u8 = undefined;
    bulk_stage = .csw;
    if (!bulkTransfer(true, &csw)) return false;
    if (getLe32(&csw, 0) != 0x53425355 or getLe32(&csw, 4) != command_tag) {
        diagnostic = "USB BOT CSW signature or tag mismatch";
        return false;
    }
    if (csw[12] != 0) {
        bot_check_condition = csw[12] == 1;
        diagnostic = if (bot_check_condition) "USB BOT command returned CHECK CONDITION" else "USB BOT command returned invalid CSW status";
        return false;
    }
    return true;
}

fn putLe32(bytes: []u8, offset: usize, value: u32) void {
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
    bytes[offset + 2] = @truncate(value >> 16);
    bytes[offset + 3] = @truncate(value >> 24);
}
fn getLe32(bytes: []const u8, offset: usize) u32 {
    return @as(u32, bytes[offset]) | (@as(u32, bytes[offset + 1]) << 8) |
        (@as(u32, bytes[offset + 2]) << 16) | (@as(u32, bytes[offset + 3]) << 24);
}

fn be32(bytes: []const u8, offset: usize) u32 {
    return (@as(u32, bytes[offset]) << 24) | (@as(u32, bytes[offset + 1]) << 16) | (@as(u32, bytes[offset + 2]) << 8) | bytes[offset + 3];
}

pub fn init() bool {
    ready = false;
    storage_ready = false;
    ar9271_ready = false;
    ar9271_radio_initialized = false;
    ar9271_scan_active = false;
    ar9271_scan_channel = 0;
    ar9271_scan_deadline = 0;
    radio_data_in_outstanding = false;
    radio_data_in_failed = false;
    radio_data_in_index = 0;
    radio_data_in_cycle = 1;
    deferred_event_count = 0;
    ar9271_port = 0xff;
    diagnostic = "xHCI: looking for controller";
    const device = blk: {
        for (pci.devices()) |candidate| if (candidate.class == 0x0c and candidate.subclass == 0x03 and candidate.programming_interface == 0x30) break :blk candidate;
        break :blk null;
    } orelse {
        diagnostic = "No xHCI controller";
        return false;
    };
    const bar = cfgRead(device, 0x10);
    if (bar == 0 or (bar & 1) != 0) return false;
    var physical: u64 = bar & 0xfffffff0;
    if ((bar & 6) == 4) physical |= @as(u64, cfgRead(device, 0x14)) << 32;
    if (physical == 0) {
        diagnostic = "xHCI BAR is not assigned";
        return false;
    }
    const mapped_mmio = vm.mapMmio(physical, 0x4000) orelse {
        diagnostic = "xHCI BAR MMIO mapping failed";
        return false;
    };
    mmio = @intFromPtr(mapped_mmio);
    const command = cfgRead(device, 4);
    cfgWrite(device, 4, (command & 0xffff) | 6);
    cap_length = @truncate(read32(0) & 0xff);
    const hcs1 = read32(4);
    max_slots = @truncate(hcs1 & 0xff);
    max_usb_ports = @truncate(hcs1 >> 24);
    if (cap_length < 0x20 or max_slots == 0 or max_usb_ports == 0 or max_usb_ports > max_ports) {
        diagnostic = "xHCI capability registers invalid";
        return false;
    }
    context_dwords = if ((read32(0x10) & 4) != 0) 16 else 8;
    doorbell_offset = read32(0x14) & ~@as(u32, 3);
    runtime_offset = read32(0x18) & ~@as(u32, 0x1f);
    const op: u64 = cap_length;
    takeOwnership(read32(0x10));
    write32(op, read32(op) & ~@as(u32, 1)); // Stop firmware-owned controller before reset.
    var spin: usize = 0;
    while (spin < timeout_polls and (read32(op + 4) & 1) == 0) : (spin += 1) asm volatile ("pause");
    if ((read32(op + 4) & 1) == 0) {
        diagnostic = "xHCI did not halt";
        return false;
    }
    spin = 0;
    write32(op, read32(op) | 2); // Host controller reset.
    while (spin < timeout_polls and (read32(op) & 2) != 0) : (spin += 1) asm volatile ("pause");
    if ((read32(op) & 2) != 0) {
        diagnostic = "xHCI reset timed out";
        return false;
    }
    spin = 0;
    while (spin < timeout_polls and (read32(op + 4) & (1 << 11)) != 0) : (spin += 1) asm volatile ("pause");
    if ((read32(op + 4) & (1 << 11)) != 0) {
        diagnostic = "xHCI controller not ready after reset";
        return false;
    }
    @memset(&dcbaa, 0);
    @memset(&command_ring, .{});
    @memset(&event_ring, .{});
    command_index = 0;
    command_cycle = 1;
    event_index = 0;
    event_cycle = 1;
    command_ring[trb_count - 1] = .{ .parameter = @intFromPtr(&command_ring), .status = 0, .control = (6 << 10) | 2 | 1 };
    event_segment.address = @intFromPtr(&event_ring);
    event_segment.size = event_count;
    write64(op + 0x30, @intFromPtr(&dcbaa));
    write64(op + 0x18, @intFromPtr(&command_ring) | 1);
    write32(op + 0x38, max_slots);
    write32(runtime_offset + 0x20, 0); // Poll events; disable interrupter IRQ.
    write32(runtime_offset + 0x24, 0);
    write32(runtime_offset + 0x28, 1);
    write64(runtime_offset + 0x30, @intFromPtr(&event_segment));
    write64(runtime_offset + 0x38, @intFromPtr(&event_ring));
    write32(op, read32(op) | 1);
    spin = 0;
    while (spin < timeout_polls and (read32(op + 4) & 1) != 0) : (spin += 1) asm volatile ("pause");
    if ((read32(op + 4) & 1) != 0) {
        diagnostic = "xHCI failed to start";
        return false;
    }
    ready = true;
    diagnostic = "xHCI running; scanning USB ports";
    // Search every connected port for the supported Wi-Fi adapter before
    // choosing USB storage. This controller currently retains one live slot;
    // keeping the AR9271 slot is necessary for its asynchronous RX ring.
    attempted_ports = 0;
    var storage_candidate: ?usize = null;
    for (0..max_usb_ports) |port| if ((read32(op + 0x400 + port * 0x10) & 1) != 0) {
        attempted_ports |= @as(u64, 1) << @intCast(port);
        if (enumerateStorage(port)) {
            if (ar9271_ready) return true;
            if (probeCapacity()) {
                storage_candidate = port;
            }
            releaseStorageSlot();
        }
    };
    if (storage_candidate) |port| {
        // Re-enumerate the candidate after the Wi-Fi search, since its first
        // probe was intentionally released to free the controller slot.
        if (enumerateStorage(port) and !ar9271_ready and probeCapacity()) {
            storage_ready = true;
            storage_port = @intCast(port);
            diagnostic = "USB Mass Storage ready (SCSI block size 512)";
            return true;
        }
        if (slot_id != 0) releaseStorageSlot();
    }
    return true;
}

fn takeOwnership(hcc: u32) void {
    var offset: u64 = @as(u64, (hcc >> 16) & 0xffff) * 4;
    var guard: usize = 0;
    while (offset != 0 and guard < 64) : (guard += 1) {
        const header = read32(offset);
        const id = header & 0xff;
        const next = (header >> 8) & 0xff;
        if (id == 1) {
            write32(offset, header | 2); // OS Owned Semaphore.
            var spin: usize = 0;
            while (spin < 1_000_000 and (read32(offset) & 1) != 0) : (spin += 1) asm volatile ("pause");
            write32(offset + 4, 0xffff_0000); // Disable legacy SMI sources.
        }
        if (next == 0) break;
        offset += @as(u64, next) * 4;
    }
}

fn probeCapacity() bool {
    var capacity: [8]u8 = @splat(0);
    const cmd = [_]u8{ 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (!botCommand(&cmd, true, &capacity)) {
        if (bot_check_condition) diagnostic = "USB READ CAPACITY got CHECK CONDITION; SCSI sense is needed";
        return false;
    }
    const last_lba = be32(&capacity, 0);
    const block_size = be32(&capacity, 4);
    if (block_size != 512) {
        diagnostic = "USB storage uses an unsupported sector size";
        return false;
    }
    if (last_lba == 0) {
        diagnostic = "USB storage reported an empty device";
        return false;
    }
    storage_blocks = last_lba +| 1;
    return true;
}

fn releaseStorageSlot() void {
    if (slot_id != 0) _ = runCommand(0, 0, (10 << 10) | (@as(u32, slot_id) << 24));
    slot_id = 0;
    radio_data_in_outstanding = false;
    radio_data_in_failed = false;
    storage_ready = false;
    storage_port = 0xff;
    storage_blocks = 0;
    mass_in_ep = 0;
    mass_out_ep = 0;
    ar9271_ready = false;
    ar9271_radio_initialized = false;
    ar9271_scan_active = false;
    ar9271_scan_channel = 0;
    ar9271_scan_deadline = 0;
    ar9271_port = 0xff;
}

pub fn hasStorage() bool {
    return storage_ready;
}
pub fn diagnosticText() []const u8 {
    return diagnostic;
}
pub fn capacityBlocks() u32 {
    return storage_blocks;
}
pub fn capacityBytes() u64 {
    return @as(u64, storage_blocks) * 512;
}
pub fn storagePort() ?u8 {
    return if (storage_ready) storage_port else null;
}
pub fn flushStorage() bool {
    if (!storage_ready) return false;
    const command = [_]u8{ 0x35, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    return botCommand(&command, false, &.{});
}
pub fn ejectStorage() bool {
    if (!storage_ready or !flushStorage()) return false;
    const command = [_]u8{ 0x1b, 0, 0, 0, 0x02, 0, 0, 0, 0, 0 };
    if (!botCommand(&command, false, &.{})) return false;
    releaseStorageSlot();
    diagnostic = "USB storage safely ejected";
    return true;
}
pub fn readSector(lba: u32, output: *[512]u8) bool {
    if (!storage_ready or lba >= storage_blocks) return false;
    const cmd = [_]u8{ 0x28, 0, @truncate(lba >> 24), @truncate(lba >> 16), @truncate(lba >> 8), @truncate(lba), 0, 0, 0, 1 };
    return botCommand(&cmd, true, output);
}
pub fn writeSector(lba: u32, input: *const [512]u8) bool {
    if (!storage_ready or lba >= storage_blocks) return false;
    var data: [512]u8 = input.*;
    const cmd = [_]u8{ 0x2a, 0, @truncate(lba >> 24), @truncate(lba >> 16), @truncate(lba >> 8), @truncate(lba), 0, 0, 0, 1 };
    return botCommand(&cmd, false, &data);
}

pub fn connectedPorts() u8 {
    if (!ready) return 0;
    var count: u8 = 0;
    for (0..max_usb_ports) |port| if ((read32(@as(u64, cap_length) + 0x400 + port * 0x10) & 1) != 0) {
        count +|= 1;
    };
    return count;
}

pub fn connectedBitmap() u64 {
    if (!ready) return 0;
    var bitmap: u64 = 0;
    for (0..max_usb_ports) |port| {
        if ((read32(@as(u64, cap_length) + 0x400 + port * 0x10) & 1) != 0)
            bitmap |= @as(u64, 1) << @intCast(port);
    }
    return bitmap;
}

pub fn pollStorage() bool {
    if (!ready) return false;
    var changed = false;
    for (0..max_usb_ports) |port| {
        const bit = @as(u64, 1) << @intCast(port);
        const connected = (read32(@as(u64, cap_length) + 0x400 + port * 0x10) & 1) != 0;
        if (!connected) {
            if ((attempted_ports & bit) != 0) attempted_ports &= ~bit;
            if (ar9271_ready and @as(usize, ar9271_port) == port) {
                releaseStorageSlot();
                wifi.removeUsbDevice(0x0cf3, 0x9271);
                ar9271_radio_initialized = false;
                diagnostic = "AR9271 USB radio disconnected";
                changed = true;
            }
            if (storage_ready and storage_port == port) {
                releaseStorageSlot();
                changed = true;
            }
            continue;
        }
        if ((attempted_ports & bit) != 0 or storage_ready or ar9271_ready) continue;
        attempted_ports |= bit;
        if (enumerateStorage(port)) {
            if (ar9271_ready) {
                changed = true;
                break;
            }
            if (probeCapacity()) {
                storage_ready = true;
                storage_port = @intCast(port);
                changed = true;
                break;
            }
            releaseStorageSlot();
        } else if (slot_id != 0) {
            releaseStorageSlot();
        }
    }
    return changed;
}
