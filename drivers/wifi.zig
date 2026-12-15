//! Wi-Fi adapter inventory and AR9271 firmware state.
const pci = @import("pci.zig");
const std = @import("std");

pub const ar9271_firmware = @embedFile("../assets/firmware/ath9k_htc/htc_9271-1.4.0.fw");

pub const Adapter = struct {
    vendor_id: u16,
    device_id: u16,
    transport: enum { pci, usb },
};

pub const ScanResult = enum { no_adapter, driver_unavailable, started, failed };
pub const ScanStatus = struct { scanning: bool, complete: bool, failed: bool, channel: u8, access_point_count: usize };

/// Information extracted from a received 802.11 beacon or probe response.
/// `ssid_len` is authoritative; SSIDs are byte strings and need not be UTF-8.
pub const AccessPoint = struct {
    bssid: [6]u8,
    ssid: [32]u8,
    ssid_len: u8,
    channel: u8,
    rssi_dbm: i8,
    security: Security,
};

pub const Security = enum { open, wep, wpa, wpa2, wpa3, mixed, unknown };
pub const FrameResult = enum { added, updated, ignored, malformed };

pub const Ar9271EepromInfo = struct {
    mac: [6]u8,
    version: u16,
    rx_mask: u8,
    tx_mask: u8,
    tx_gain_type: u8,
    word_count: u16,
    board: Ar9271BoardInfo,
};

/// Receive-side board calibration fields from the AR9271 4-kbit modal header.
/// These values are applied to PHY registers after the base INI tables.
pub const Ar9271BoardInfo = struct {
    antenna_control_chain0: u32,
    antenna_control_common: u32,
    switch_settling: u8,
    tx_end_to_rx_on: u8,
    cca_threshold62: u8,
    tx_rx_attenuation: u8,
    rx_tx_margin: u8,
    adc_desired_size: u8,
    pga_desired_size: u8,
    iq_cal_i: u8,
    iq_cal_q: u8,
    bsw_attenuation: u8,
    bsw_margin: u8,
    xatten2_db: u8,
    xatten2_margin: u8,
};

const capacity = 16;
const access_point_capacity = 64;
const rx_stream_capacity = 8192;
const ar9271_eeprom_capacity = 192;
var inventory: [capacity]Adapter = undefined;
var count: usize = 0;
var access_point_inventory: [access_point_capacity]AccessPoint = undefined;
var access_point_count: usize = 0;
var rx_stream: [rx_stream_capacity]u8 = undefined;
var rx_stream_len: usize = 0;
var ar9271_firmware_loaded = false;
var ar9271_runtime_endpoints_ready = false;
var ar9271_htc_ready = false;
var ar9271_register_interface_ready = false;
var ar9271_eeprom_ready = false;
var ar9271_radio_initialized = false;
var ar9271_eeprom_words: [ar9271_eeprom_capacity]u16 = @splat(0);
var ar9271_eeprom_word_count: usize = 0;
var ar9271_eeprom_info: ?Ar9271EepromInfo = null;
var scan_active = false;
var scan_complete = false;
var scan_failed = false;
var current_scan_channel: u8 = 0;
var ar9271_driver_error: ?[]const u8 = null;

/// Refresh the wireless PCI inventory after `pci.init()`.
pub fn init() void {
    count = 0;
    clearAccessPoints();
    ar9271_firmware_loaded = false;
    ar9271_runtime_endpoints_ready = false;
    ar9271_htc_ready = false;
    ar9271_register_interface_ready = false;
    ar9271_eeprom_ready = false;
    ar9271_radio_initialized = false;
    scan_active = false;
    scan_complete = false;
    scan_failed = false;
    current_scan_channel = 0;
    ar9271_driver_error = null;
    ar9271_eeprom_word_count = 0;
    ar9271_eeprom_info = null;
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
    ar9271_eeprom_ready = false;
    ar9271_radio_initialized = false;
    scan_active = false;
    scan_complete = false;
    scan_failed = false;
    current_scan_channel = 0;
    ar9271_driver_error = null;
    ar9271_eeprom_word_count = 0;
    ar9271_eeprom_info = null;
    @memset(&ar9271_eeprom_words, 0);
    clearAccessPoints();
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

pub fn markAr9271EepromReady() void {
    ar9271_eeprom_ready = true;
}

pub fn markAr9271RadioInitialized() void {
    ar9271_radio_initialized = true;
    ar9271_driver_error = null;
}

/// Preserve the exact hardware bring-up or receive failure for the Wi-Fi UI.
/// The USB driver's general diagnostic can later change while polling storage.
pub fn setAr9271DriverError(message: ?[]const u8) void {
    ar9271_driver_error = message;
}

pub fn ar9271DriverError() ?[]const u8 {
    return ar9271_driver_error;
}

pub fn ar9271CanScan() bool {
    return ar9271_radio_initialized;
}

pub fn beginAr9271Scan() bool {
    if (!ar9271_radio_initialized or scan_active) return false;
    clearAccessPoints();
    scan_active = true;
    scan_complete = false;
    scan_failed = false;
    current_scan_channel = 1;
    ar9271_driver_error = null;
    return true;
}

pub fn setAr9271ScanChannel(channel: u8) void {
    current_scan_channel = channel;
}

pub fn finishAr9271Scan(success: bool) void {
    scan_active = false;
    scan_complete = success;
    scan_failed = !success;
}

pub fn scanStatus() ScanStatus {
    return .{ .scanning = scan_active, .complete = scan_complete, .failed = scan_failed, .channel = current_scan_channel, .access_point_count = access_point_count };
}

/// Validate and retain the 4-Kbit AR9271 EEPROM image after endian
/// normalization. The first header words follow the ath9k 4k EEPROM layout.
pub fn acceptAr9271Eeprom(words: []const u16) bool {
    if (words.len < 16 or words.len > ar9271_eeprom_words.len) return false;
    // The EEPROM magic byte order and the EEPROM's declared field byte order
    // are separate settings. ath9k normalizes both; do the same here so cards
    // with EEPMISC_BIG_ENDIAN don't get rejected or programmed with a reversed
    // RF switch-control word.
    const big_endian_fields = (words[3] & 0x0100) != 0;
    const byte_length = if (big_endian_fields) @byteSwap(words[0]) else words[0];
    if (byte_length < 32 or byte_length > words.len * 2 or (byte_length & 1) != 0) return false;
    const count_words: usize = byte_length / 2;
    if (count_words > words.len) return false;

    var checksum: u16 = 0;
    for (words[0..count_words]) |word| checksum ^= word;
    if (checksum != 0xffff) return false;

    const version = if (big_endian_fields) @byteSwap(words[2]) else words[2];
    if ((version >> 12) != 0x0e or (version & 0x0fff) < 1) return false;
    const op_flags: u8 = @truncate(words[3]);
    if ((op_flags & 0x02) == 0) return false; // AR9271 2.4 GHz capability.

    var mac: [6]u8 = undefined;
    for (0..3) |i| {
        mac[i * 2] = @truncate(words[6 + i]);
        mac[i * 2 + 1] = @truncate(words[6 + i] >> 8);
    }
    if ((mac[0] & 1) != 0 or std.mem.allEqual(u8, &mac, 0) or std.mem.allEqual(u8, &mac, 0xff)) return false;

    const masks = words[9];
    const rx_mask: u8 = @truncate(masks);
    const tx_mask: u8 = @truncate(masks >> 8);
    const tx_gain_type: u8 = @truncate(words[15] >> 8);
    if (rx_mask == 0 or tx_mask == 0 or tx_gain_type > 1) return false;

    // The 4-kbit image stores 20 bytes of customer data after its 32-byte
    // base header, so the packed modal header starts at word 26.
    const modal_word: usize = 26;
    if (count_words < modal_word + 18) return false;
    const board = Ar9271BoardInfo{
        .antenna_control_chain0 = readEepromU32(words, modal_word, big_endian_fields),
        .antenna_control_common = readEepromU32(words, modal_word + 2, big_endian_fields),
        .switch_settling = eepromByte(words, modal_word, 9),
        .tx_end_to_rx_on = eepromByte(words, modal_word, 16),
        .cca_threshold62 = eepromByte(words, modal_word, 18),
        .tx_rx_attenuation = eepromByte(words, modal_word, 10),
        .rx_tx_margin = eepromByte(words, modal_word, 11),
        .adc_desired_size = eepromByte(words, modal_word, 12),
        .pga_desired_size = eepromByte(words, modal_word, 13),
        .iq_cal_i = eepromByte(words, modal_word, 22),
        .iq_cal_q = eepromByte(words, modal_word, 23),
        .bsw_attenuation = eepromByte(words, modal_word, 31),
        .bsw_margin = eepromByte(words, modal_word, 32),
        .xatten2_db = eepromByte(words, modal_word, 34),
        .xatten2_margin = eepromByte(words, modal_word, 35),
    };

    @memset(&ar9271_eeprom_words, 0);
    @memcpy(ar9271_eeprom_words[0..count_words], words[0..count_words]);
    ar9271_eeprom_word_count = count_words;
    ar9271_eeprom_info = .{
        .mac = mac,
        .version = version,
        .rx_mask = rx_mask,
        .tx_mask = tx_mask,
        .tx_gain_type = tx_gain_type,
        .word_count = @intCast(count_words),
        .board = board,
    };
    ar9271_eeprom_ready = true;
    return true;
}

fn eepromByte(words: []const u16, start_word: usize, byte_offset: usize) u8 {
    const word = words[start_word + byte_offset / 2];
    return if ((byte_offset & 1) == 0) @truncate(word) else @truncate(word >> 8);
}

fn readEepromU32(words: []const u16, word_offset: usize, big_endian_fields: bool) u32 {
    const value = @as(u32, words[word_offset]) | (@as(u32, words[word_offset + 1]) << 16);
    return if (big_endian_fields) @byteSwap(value) else value;
}

pub fn ar9271EepromInfo() ?Ar9271EepromInfo {
    return ar9271_eeprom_info;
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

/// Current access points received by the AR9271 RX path. The scan path must
/// clear the list before tuning channels and ingest each received MPDU here.
pub fn accessPoints() []const AccessPoint {
    return access_point_inventory[0..access_point_count];
}

pub fn clearAccessPoints() void {
    access_point_count = 0;
    rx_stream_len = 0;
}

/// Consume AR9271 USB WLAN bulk-stream bytes. The stream uses
/// [LE16 packet length][LE16 0x4e00 tag][HTC packet][4-byte padding].
/// Partial packets are retained across calls; malformed lengths reset the
/// stream to avoid scanning arbitrary bytes as frames.
pub fn ingestAr9271RxStream(bytes: []const u8, data_endpoint_ids: [4]u8) usize {
    if (bytes.len > rx_stream.len - rx_stream_len) {
        rx_stream_len = 0;
        return 0;
    }
    @memcpy(rx_stream[rx_stream_len .. rx_stream_len + bytes.len], bytes);
    rx_stream_len += bytes.len;

    var offset: usize = 0;
    var accepted: usize = 0;
    while (rx_stream_len - offset >= 4) {
        const packet_len: usize = @as(usize, rx_stream[offset]) | (@as(usize, rx_stream[offset + 1]) << 8);
        const tag = @as(u16, rx_stream[offset + 2]) | (@as(u16, rx_stream[offset + 3]) << 8);
        if (tag != 0x4e00 or packet_len < 8 or packet_len > rx_stream.len - 4) {
            rx_stream_len = 0;
            return accepted;
        }
        const padded_len = (packet_len + 3) & ~@as(usize, 3);
        const record_len = 4 + padded_len;
        if (record_len > rx_stream_len - offset) break;
        if (ingestAr9271RxFrame(rx_stream[offset + 4 .. offset + 4 + packet_len], data_endpoint_ids)) accepted += 1;
        offset += record_len;
    }
    if (offset != 0) {
        const remaining = rx_stream_len - offset;
        if (remaining != 0) std.mem.copyForwards(u8, rx_stream[0..remaining], rx_stream[offset..rx_stream_len]);
        rx_stream_len = remaining;
    }
    return accepted;
}

/// Consume one HTC WLAN RX packet, including the HTC frame header and the
/// 40-byte ath_htc_rx_status prefix used by ath9k_htc.
pub fn ingestAr9271RxFrame(packet: []const u8, data_endpoint_ids: [4]u8) bool {
    if (packet.len < 48) return false;
    var known_data_endpoint = false;
    for (data_endpoint_ids) |endpoint_id| {
        if (packet[0] == endpoint_id) {
            known_data_endpoint = true;
            break;
        }
    }
    if (!known_data_endpoint) return false;
    const htc_len = readBe16(packet, 2);
    if (@as(usize, htc_len) != packet.len - 8) return false;
    const rx_status = packet[8..48];
    if (rx_status[10] != 0 or rx_status[11] != 0) return false;
    const mpdu_len: usize = readBe16(rx_status, 8);
    // ath9k_htc requires rs_datalen to equal the bytes following its fixed
    // 40-byte RX status header. Reject a short descriptor length instead of
    // silently accepting an MPDU with trailing transfer data as part of it.
    if (mpdu_len == 0 or mpdu_len != packet.len - 48) return false;
    // ath9k reports RSSI relative to its nominal -95 dBm noise floor.
    const rssi = @as(i8, @bitCast(rx_status[12]));
    const rssi_dbm: i8 = @intCast(@max(-127, @min(0, @as(i16, -95) + rssi)));
    return switch (ingestManagementFrame(packet[48 .. 48 + mpdu_len], rssi_dbm)) {
        .added, .updated => true,
        .ignored, .malformed => false,
    };
}

/// Parse an 802.11 management frame (starting at Frame Control, without
/// radiotap or HTC headers). This deliberately accepts only beacons and probe
/// responses, validates every information-element boundary, and never trusts
/// device-provided lengths. `rssi_dbm` comes from the future RX descriptor.
pub fn ingestManagementFrame(frame: []const u8, rssi_dbm: i8) FrameResult {
    if (frame.len < 24) return .malformed;
    const frame_control = le16(frame, 0);
    const frame_type = (frame_control >> 2) & 0x3;
    const subtype = (frame_control >> 4) & 0xf;
    if (frame_type != 0 or (subtype != 8 and subtype != 5)) return .ignored;
    if (frame.len < 36) return .malformed; // header + timestamp + interval + capabilities

    var ap: AccessPoint = .{
        .bssid = frame[16..22].*,
        .ssid = @splat(0),
        .ssid_len = 0,
        .channel = 0,
        .rssi_dbm = rssi_dbm,
        .security = .open,
    };
    var has_ssid = false;
    var has_rsn = false;
    var has_wpa = false;
    var has_wpa3_akm = false;
    var has_wpa2_akm = false;
    const has_legacy_privacy = (le16(frame, 34) & 0x0010) != 0;

    var offset: usize = 36;
    while (offset < frame.len) {
        if (frame.len - offset < 2) return .malformed;
        const id = frame[offset];
        const length: usize = frame[offset + 1];
        offset += 2;
        if (length > frame.len - offset) return .malformed;
        const value = frame[offset .. offset + length];
        switch (id) {
            0 => {
                if (length > ap.ssid.len) return .malformed;
                @memcpy(ap.ssid[0..length], value);
                ap.ssid_len = @intCast(length);
                has_ssid = true;
            },
            3 => if (length >= 1) {
                ap.channel = value[0];
            },
            48 => {
                has_rsn = true;
                if (rsnHasSae(value)) has_wpa3_akm = true;
                if (rsnHasPsk(value)) has_wpa2_akm = true;
            },
            221 => if (length >= 4 and value[0] == 0x00 and value[1] == 0x50 and value[2] == 0xf2 and value[3] == 0x01) {
                has_wpa = true;
            },
            else => {},
        }
        offset += length;
    }
    if (!has_ssid) return .malformed;

    ap.security = if (has_rsn and has_wpa3_akm and has_wpa2_akm) .mixed else if (has_rsn and has_wpa3_akm) .wpa3 else if (has_rsn) .wpa2 else if (has_wpa) .wpa else if (has_legacy_privacy) .wep else .open;
    if (ap.channel == 0 and scan_active) ap.channel = current_scan_channel;

    for (access_point_inventory[0..access_point_count]) |*existing| {
        if (!std.mem.eql(u8, &existing.bssid, &ap.bssid)) continue;
        existing.* = ap;
        return .updated;
    }
    if (access_point_count == access_point_inventory.len) return .ignored;
    access_point_inventory[access_point_count] = ap;
    access_point_count += 1;
    return .added;
}

fn le16(bytes: []const u8, offset: usize) u16 {
    return @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8);
}

fn readBe16(bytes: []const u8, offset: usize) u16 {
    return (@as(u16, bytes[offset]) << 8) | bytes[offset + 1];
}

fn rsnHasSae(ie: []const u8) bool {
    return rsnHasAkm(ie, 8); // SAE AKM suite type 8
}

fn rsnHasPsk(ie: []const u8) bool {
    return rsnHasAkm(ie, 2); // PSK AKM suite type 2
}

fn rsnHasAkm(ie: []const u8, suite_type: u8) bool {
    // RSN body: version, group cipher, pairwise count/list, AKM count/list.
    if (ie.len < 8 or le16(ie, 0) != 1) return false;
    var offset: usize = 2 + 4;
    if (offset + 2 > ie.len) return false;
    const pairwise_count = le16(ie, offset);
    offset += 2;
    if (pairwise_count > (ie.len - offset) / 4) return false;
    offset += @as(usize, pairwise_count) * 4;
    if (offset + 2 > ie.len) return false;
    const akm_count = le16(ie, offset);
    offset += 2;
    if (akm_count > (ie.len - offset) / 4) return false;
    for (0..akm_count) |i| {
        const suite = offset + i * 4;
        if (ie[suite] == 0x00 and ie[suite + 1] == 0x0f and ie[suite + 2] == 0xac and ie[suite + 3] == suite_type) return true;
    }
    return false;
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
    if (ar9271_driver_error) |message| return message;
    if (ar9271_radio_initialized) return if (scan_active) "AR9271 passive scan in progress" else "AR9271 receive path ready";
    if (ar9271_eeprom_ready) return "AR9271 EEPROM validated; radio calibration and channel setup pending";
    if (ar9271_register_interface_ready) return "AR9271 firmware and WMI register link ready; radio initialization pending";
    if (ar9271_htc_ready) return "AR9271 HTC link ready; WMI initialization pending";
    if (ar9271_runtime_endpoints_ready) return "AR9271 USB endpoints configured; radio initialization pending";
    if (ar9271_firmware_loaded) return "AR9271 firmware started; waiting for runtime USB interface";
    return "Wi-Fi adapter detected; scanning/connection driver unavailable";
}

/// Report scan capability for the selected adapter. The actual channel sweep
/// is scheduled by the xHCI driver via `beginAr9271Scan`.
pub fn scan() ScanResult {
    if (count == 0) return .no_adapter;
    if (scan_active) return .started;
    return if (ar9271_radio_initialized) .failed else .driver_unavailable;
}

pub fn scanResultText(result: ScanResult) []const u8 {
    return switch (result) {
        .no_adapter => "No Wi-Fi adapter detected",
        .started => "Scanning nearby Wi-Fi networks",
        .failed => ar9271_driver_error orelse "Wi-Fi scan could not be started",
        .driver_unavailable => if (ar9271_eeprom_ready) "AR9271 EEPROM is valid; radio calibration and channel scanning are incomplete" else if (ar9271_register_interface_ready) "AR9271 WMI register link works; EEPROM and radio initialization are incomplete" else if (ar9271_htc_ready) "AR9271 HTC link works; WMI initialization is incomplete" else if (ar9271_runtime_endpoints_ready) "AR9271 USB is ready, but HTC/WMI radio initialization is incomplete" else if (ar9271_firmware_loaded) "AR9271 runtime USB interface is not ready yet" else "Wi-Fi scan needs a chipset driver",
    };
}
