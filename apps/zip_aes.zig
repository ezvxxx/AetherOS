//! WinZip AES-256 (AE-2) primitives used by Zip Tool.
const std = @import("std");

pub const salt_len = 16;
pub const auth_len = 10;
pub const key_len = 32;
pub const overhead = salt_len + 2 + auth_len;

pub const Keys = struct {
    encryption: [key_len]u8,
    authentication: [key_len]u8,
    verifier: [2]u8,
};

pub fn derive(password: []const u8, salt: [salt_len]u8) ?Keys {
    var material: [key_len * 2 + 2]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&material, password, &salt, 1000, std.crypto.auth.hmac.HmacSha1) catch return null;
    return .{
        .encryption = material[0..key_len].*,
        .authentication = material[key_len .. key_len * 2].*,
        .verifier = material[key_len * 2 ..].*,
    };
}

/// Apply WinZip's AES-CTR stream (32-bit little-endian counter starting at 1).
pub fn crypt(data: []u8, key: [key_len]u8) void {
    var aes = std.crypto.core.aes.Aes256.initEnc(key);
    var counter: [16]u8 = @splat(0);
    var stream: [16]u8 = undefined;
    var block_index: u32 = 1;
    var offset: usize = 0;
    while (offset < data.len) : (offset += 16) {
        counter[0] = @truncate(block_index);
        counter[1] = @truncate(block_index >> 8);
        counter[2] = @truncate(block_index >> 16);
        counter[3] = @truncate(block_index >> 24);
        aes.encrypt(&stream, &counter);
        const amount = @min(16, data.len - offset);
        for (0..amount) |i| data[offset + i] ^= stream[i];
        block_index +%= 1;
    }
}

pub fn authenticate(ciphertext: []const u8, key: [key_len]u8) [20]u8 {
    var result: [20]u8 = undefined;
    std.crypto.auth.hmac.HmacSha1.create(&result, ciphertext, &key);
    return result;
}

pub fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    return a.len == b.len and std.crypto.timing_safe.eql([auth_len]u8, a[0..auth_len].*, b[0..auth_len].*);
}
