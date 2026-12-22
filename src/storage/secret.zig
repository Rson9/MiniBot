//! 纯 Zig 芯片级密钥加密（ChaCha20-Poly1305 + ESP32-S3 出厂 eFuse 唯一芯片 ID）
//! 用于保护 KV 中的敏感凭据（wifi_pass / srv_tok / web_pin），避免 Flash 明文泄露，
//! 并向后兼容旧版明文 KV 记录（读取时透明兼容，下次保存自动升级为密文）。
//! 注：量产防物理逆向还需在发布构建开启 ESP32-S3 硬件 Flash Encryption + Secure Boot v2。

const std = @import("std");
const builtin = @import("builtin");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const ChaCha20Poly1305 = crypto.aead.chacha_poly.ChaCha20Poly1305;

const is_esp = builtin.os.tag == .freestanding;
const magic = [4]u8{ 'M', 'B', 'E', 1 };
pub const overhead: usize = 4 + 12 + 16; // magic + nonce + poly1305 tag

// ESP32-S3 EFUSE_RD_MAC_SPI_SYS_0/1_REG (出厂唯一烧录 MAC + Wafer/Pkg ID)
const efuse_mac0: *volatile u32 = @ptrFromInt(0x6000_7044);
const efuse_mac1: *volatile u32 = @ptrFromInt(0x6000_7048);

fn readChipId() [8]u8 {
    if (!is_esp) return .{ 0x4D, 0x42, 0x54, 0x45, 0x53, 0x54, 0x01, 0x02 };
    var id: [8]u8 = undefined;
    std.mem.writeInt(u32, id[0..4], efuse_mac0.*, .little);
    std.mem.writeInt(u32, id[4..8], efuse_mac1.*, .little);
    return id;
}

fn deriveKey(key_name: []const u8) [32]u8 {
    const chip = readChipId();
    var h = Sha256.init(.{});
    h.update("minibot-kv-sec-v1:");
    h.update(&chip);
    h.update(":");
    h.update(key_name);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// 加密敏感字段，输出格式: [4B "MBE\x01"][12B nonce][ciphertext][16B Poly1305 tag]
pub fn seal(key_name: []const u8, plaintext: []const u8, nonce: [12]u8, out: []u8) ![]const u8 {
    if (out.len < plaintext.len + overhead) return error.BufferTooSmall;
    const key = deriveKey(key_name);
    @memcpy(out[0..4], &magic);
    @memcpy(out[4..16], &nonce);
    const ct = out[16 .. 16 + plaintext.len];
    const tag = out[16 + plaintext.len ..][0..16];
    ChaCha20Poly1305.encrypt(ct, tag, plaintext, key_name, nonce, key);
    return out[0 .. plaintext.len + overhead];
}

/// 解密敏感字段（若为旧版未加密明文则透明兼容返回原文）
pub fn openOrLegacy(key_name: []const u8, raw: []const u8, out: []u8) ![]const u8 {
    if (raw.len >= overhead and std.mem.eql(u8, raw[0..4], &magic)) {
        const pt_len = raw.len - overhead;
        if (out.len < pt_len) return error.BufferTooSmall;
        const key = deriveKey(key_name);
        const nonce = raw[4..16].*;
        const ct = raw[16 .. 16 + pt_len];
        const tag = raw[16 + pt_len ..][0..16].*;
        ChaCha20Poly1305.decrypt(out[0..pt_len], ct, tag, key_name, nonce, key) catch return error.SecretAuthFailed;
        return out[0..pt_len];
    }
    if (out.len < raw.len) return error.BufferTooSmall;
    @memcpy(out[0..raw.len], raw);
    return out[0..raw.len];
}

/// 解析 64 位十六进制 SHA-256 证书指纹（允许带冒号分隔，如 AA:BB:CC:...）
pub fn parseHexSha256(hex: []const u8) ?[32]u8 {
    var out: [32]u8 = undefined;
    var out_i: usize = 0;
    var hi: ?u8 = null;
    for (hex) |c| {
        if (c == ':' or c == ' ' or c == '-') continue;
        const nib: u8 = if (c >= '0' and c <= '9')
            c - '0'
        else if (c >= 'a' and c <= 'f')
            c - 'a' + 10
        else if (c >= 'A' and c <= 'F')
            c - 'A' + 10
        else
            return null;
        if (hi) |h| {
            if (out_i >= 32) return null;
            out[out_i] = (h << 4) | nib;
            out_i += 1;
            hi = null;
        } else {
            hi = nib;
        }
    }
    if (hi != null or out_i != 32) return null;
    return out;
}

test "secret: ChaCha20-Poly1305 seal/open roundtrip, tamper reject, and legacy fallback" {
    var enc_buf: [128]u8 = undefined;
    var dec_buf: [128]u8 = undefined;
    const nonce = [12]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };

    const sealed = try seal("wifi_pass", "MySecretWifi!2026", nonce, &enc_buf);
    try std.testing.expect(!std.mem.containsAtLeast(u8, sealed, 1, "MySecret"));
    const opened = try openOrLegacy("wifi_pass", sealed, &dec_buf);
    try std.testing.expectEqualStrings("MySecretWifi!2026", opened);

    // 篡改密文应拒绝解密
    enc_buf[20] ^= 0xFF;
    try std.testing.expectError(error.SecretAuthFailed, openOrLegacy("wifi_pass", enc_buf[0..sealed.len], &dec_buf));

    // 旧版明文透明兼容
    const legacy = try openOrLegacy("wifi_pass", "OldPlainPass", &dec_buf);
    try std.testing.expectEqualStrings("OldPlainPass", legacy);

    // SHA-256 指纹解析（支持冒号分隔）
    const pin = parseHexSha256("01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef").?;
    try std.testing.expectEqual(@as(u8, 0x01), pin[0]);
    try std.testing.expectEqual(@as(u8, 0xEF), pin[31]);
    try std.testing.expect(parseHexSha256("not-a-hex") == null);
}
