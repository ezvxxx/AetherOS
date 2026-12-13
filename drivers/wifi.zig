//! Wi-Fi adapter inventory and AR9271 firmware state.
const pci = @import("pci.zig");

pub const ar9271_firmware = @embedFile("../assets/firmware/ath9k_htc/htc_9271-1.4.0.fw");

pub const Adapter = struct {
    vendor_id: u16,
    device_id: u16,
    transport: enum { pci, usb },
};

pub const ScanResult = enum { no_adapter, driver_unavailable };

const capacity = 16;
var inventory: [capacity]Adapter = undefined;
var count: usize = 0;
var ar9271_firmware_loaded = false;
var ar9271_runtime_endpoints_ready = false;
var ar9271_htc_ready = false;
var ar9271_register_interface_ready = false;

/// Refresh the wireless PCI inventory after `pci.init()`.
pub fn init() void {
    count = 0;
    ar9271_firmware_loaded = false;
    ar9271_runtime_endpoints_ready = false;
    ar9271_htc_ready = false;
    ar9271_register_interface_ready = false;
    for (pci.devices()) |device| {
        // PCI class 02h, subclass 80h is the standard "other network
        // controller" class used by many WLAN adapters. Do not mislabel
        // ordinary Ethernet controllers (02h/00h) as Wi-Fi.
        if (device.class != 0x02 or device.subclass != 0x80) continue;
        if (count == inventory.len) break;
        inventory[count] = .{ .vendor_id = device.vendor_id, .device_id = device.device_id, .transport = .pci };
        count += 1;
    }
}

/// Record the first supported USB radio. AR9271 uses USB ID 0cf3:9271.
pub fn noteUsbDevice(vendor_id: u16, device_id: u16) bool {
    if (vendor_id != 0x0cf3 or device_id != 0x9271) return false;
    for (adapters()) |adapter| {
        if (adapter.vendor_id == vendor_id and adapter.device_id == device_id) return true;
    }
    if (count == inventory.len) return false;
    inventory[count] = .{ .vendor_id = vendor_id, .device_id = device_id, .transport = .usb };
    count += 1;
    return true;
}

pub fn ar9271FirmwareLoaded() bool {
    return ar9271_firmware_loaded;
}

pub fn markAr9271FirmwareLoaded() void {
    ar9271_firmware_loaded = true;
}

/// Mark the runtime USB interface as configured. This only means the xHCI
/// endpoint contexts are ready; it does not claim that the radio is initialized
/// or that a scan has completed.
pub fn markAr9271EndpointsConfigured() void {
    ar9271_runtime_endpoints_ready = true;
}

pub fn resetAr9271State() void {
    ar9271_firmware_loaded = false;
    ar9271_runtime_endpoints_ready = false;
    ar9271_htc_ready = false;
    ar9271_register_interface_ready = false;
}

pub fn markAr9271HtcReady() void {
    ar9271_htc_ready = true;
}

pub fn ar9271HtcReady() bool {
    return ar9271_htc_ready;
}

pub fn markAr9271RegisterInterfaceReady() void {
    ar9271_register_interface_ready = true;
}

pub fn removeUsbDevice(vendor_id: u16, device_id: u16) void {
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const adapter = inventory[index];
        if (adapter.transport != .usb or adapter.vendor_id != vendor_id or adapter.device_id != device_id) continue;
        count -= 1;
        inventory[index] = inventory[count];
        if (vendor_id == 0x0cf3 and device_id == 0x9271) resetAr9271State();
        return;
    }
}

pub fn ar9271EndpointsConfigured() bool {
    return ar9271_runtime_endpoints_ready;
}

pub fn adapters() []const Adapter {
    return inventory[0..count];
}

pub fn vendorName(vendor_id: u16) []const u8 {
    return switch (vendor_id) {
        0x8086 => "Intel",
        0x10ec => "Realtek",
        0x168c => "Qualcomm Atheros",
        0x14e4 => "Broadcom",
        0x14c3 => "MediaTek",
        0x1814 => "Ralink",
        0x17cb => "Qualcomm",
        0x1a3b => "AzureWave",
        else => "Unknown vendor",
    };
}

pub fn description() []const u8 {
    if (count == 0) return "No supported Wi-Fi adapter detected";
    if (ar9271_register_interface_ready) return "AR9271 firmware and WMI register link ready; radio initialization pending";
    if (ar9271_htc_ready) return "AR9271 HTC link ready; WMI initialization pending";
    if (ar9271_runtime_endpoints_ready) return "AR9271 USB endpoints configured; radio initialization pending";
    if (ar9271_firmware_loaded) return "AR9271 firmware started; waiting for runtime USB interface";
    return "Wi-Fi adapter detected; scanning/connection driver unavailable";
}

/// Try to start a scan. PCI discovery is available, but 802.11 scanning needs
/// a chipset-specific radio driver and is deliberately reported as unavailable
/// until one is implemented.
pub fn scan() ScanResult {
    return if (count == 0) .no_adapter else .driver_unavailable;
}

pub fn scanResultText(result: ScanResult) []const u8 {
    return switch (result) {
        .no_adapter => "No Wi-Fi adapter detected",
        .driver_unavailable => if (ar9271_register_interface_ready) "AR9271 WMI register link works; chipset initialization and scan are incomplete" else if (ar9271_htc_ready) "AR9271 HTC link works; WMI initialization is incomplete" else if (ar9271_runtime_endpoints_ready) "AR9271 USB is ready, but HTC/WMI radio initialization is incomplete" else if (ar9271_firmware_loaded) "AR9271 runtime USB interface is not ready yet" else "Wi-Fi scan needs a chipset driver",
    };
}
