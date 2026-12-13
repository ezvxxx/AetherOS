//! PCI wireless-adapter inventory. This detects hardware without claiming a
//! chipset driver or 802.11 scanning/association support is present.
const pci = @import("pci.zig");

pub const Adapter = struct {
    device: pci.Device,
};

pub const ScanResult = enum { no_adapter, driver_unavailable };

const capacity = 16;
var inventory: [capacity]Adapter = undefined;
var count: usize = 0;

/// Refresh the wireless PCI inventory after `pci.init()`.
pub fn init() void {
    count = 0;
    for (pci.devices()) |device| {
        // PCI class 02h, subclass 80h is the standard "other network
        // controller" class used by many WLAN adapters. Do not mislabel
        // ordinary Ethernet controllers (02h/00h) as Wi-Fi.
        if (device.class != 0x02 or device.subclass != 0x80) continue;
        if (count == inventory.len) break;
        inventory[count] = .{ .device = device };
        count += 1;
    }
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
    if (count == 0) return "No PCI Wi-Fi adapter detected";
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
        .driver_unavailable => "Wi-Fi scan needs a chipset driver",
    };
}
