//! 极简纯 Zig RFC 8446 TLS 1.3 客户端（专为 ESP32-S3 嵌入式体积优化）
//! 仅启用现代通用密码套件：
//!   - 密钥交换: X25519 (std.crypto.dh.X25519)
//!   - 对称加密: TLS_AES_128_GCM_SHA256 (0x1301) / TLS_CHACHA20_POLY1305_SHA256 (0x1303)
//!   - 哈希与密钥派生: SHA-256 + HKDF-SHA256
//! 相比 Zig std.crypto.tls.Client (含 ML-KEM-768/P384/RSA ~1.1MB) 或 mbedTLS (~200KB)，
//! 本模块编译体积极小且无 Xtensa l32r 常量池越界问题，缓冲完全由调用方在 PSRAM 提供。

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;
const X25519 = crypto.dh.X25519;
const Aes128Gcm = crypto.aead.aes_gcm.Aes128Gcm;
const ChaCha20Poly1305 = crypto.aead.chacha_poly.ChaCha20Poly1305;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const max_record_len: usize = 16384 + 256;

const CipherSuite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    chacha20_poly1305_sha256 = 0x1303,
};

const TrafficKeys = struct {
    suite: CipherSuite = .aes_128_gcm_sha256,
    key: [32]u8 = @splat(0), // AES-128 用前 16B，ChaCha20 用全部 32B
    iv: [12]u8 = @splat(0),
    seq: u64 = 0,

    fn makeNonce(self: *const TrafficKeys) [12]u8 {
        var nonce = self.iv;
        var s = self.seq;
        var i: usize = 11;
        while (i >= 4) : (i -= 1) {
            nonce[i] ^= @truncate(s);
            s >>= 8;
            if (i == 4) break;
        }
        return nonce;
    }

    fn encryptRecord(self: *TrafficKeys, inner_type: u8, plaintext: []const u8, out_record: []u8) !usize {
        const inner_len = plaintext.len + 1;
        const enc_len = inner_len + 16;
        if (5 + enc_len > out_record.len) return error.BufferTooSmall;

        out_record[0] = 0x17; // application_data
        out_record[1] = 0x03;
        out_record[2] = 0x03;
        out_record[3] = @truncate(enc_len >> 8);
        out_record[4] = @truncate(enc_len);

        const ct = out_record[5 .. 5 + inner_len];
        @memcpy(ct[0..plaintext.len], plaintext);
        ct[plaintext.len] = inner_type;

        const tag = out_record[5 + inner_len .. 5 + enc_len][0..16];
        const aad = out_record[0..5];
        const nonce = self.makeNonce();

        switch (self.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.encrypt(ct, tag, ct, aad, nonce, self.key[0..16].*),
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.encrypt(ct, tag, ct, aad, nonce, self.key),
        }
        self.seq += 1;
        return 5 + enc_len;
    }

    fn decryptRecord(self: *TrafficKeys, header: [5]u8, payload: []u8) !struct { inner_type: u8, data: []const u8 } {
        if (payload.len < 17) return error.TlsBadLength;
        const ct_len = payload.len - 16;
        const ct = payload[0..ct_len];
        const tag = payload[ct_len..][0..16].*;
        const nonce = self.makeNonce();

        switch (self.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.decrypt(ct, ct, tag, &header, nonce, self.key[0..16].*) catch return error.TlsBadRecordMac,
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.decrypt(ct, ct, tag, &header, nonce, self.key) catch return error.TlsBadRecordMac,
        }
        self.seq += 1;

        // RFC 8446 5.4: 去除尾部 0x00 填充，最后一个非零字节即为真实 ContentType
        var end = ct_len;
        while (end > 0 and ct[end - 1] == 0) end -= 1;
        if (end == 0) return error.TlsUnexpectedMessage;
        return .{
            .inner_type = ct[end - 1],
            .data = ct[0 .. end - 1],
        };
    }
};

fn hkdfExpandLabel(out: []u8, secret: [32]u8, label: []const u8, context: []const u8) void {
    var info: [128]u8 = undefined;
    var pos: usize = 0;
    const out_len: u16 = @intCast(out.len);
    info[pos] = @truncate(out_len >> 8);
    info[pos + 1] = @truncate(out_len);
    pos += 2;

    const full_label_len: u8 = @intCast(6 + label.len);
    info[pos] = full_label_len;
    pos += 1;
    @memcpy(info[pos .. pos + 6], "tls13 ");
    pos += 6;
    @memcpy(info[pos .. pos + label.len], label);
    pos += label.len;

    info[pos] = @intCast(context.len);
    pos += 1;
    if (context.len > 0) {
        @memcpy(info[pos .. pos + context.len], context);
        pos += context.len;
    }

    HkdfSha256.expand(out, info[0..pos], secret);
}

fn deriveSecret(secret: [32]u8, label: []const u8, transcript_hash: [32]u8) [32]u8 {
    var out: [32]u8 = undefined;
    hkdfExpandLabel(&out, secret, label, &transcript_hash);
    return out;
}

fn deriveTrafficKeys(suite: CipherSuite, traffic_secret: [32]u8) TrafficKeys {
    var tk = TrafficKeys{ .suite = suite };
    const key_len: usize = switch (suite) {
        .aes_128_gcm_sha256 => 16,
        .chacha20_poly1305_sha256 => 32,
    };
    hkdfExpandLabel(tk.key[0..key_len], traffic_secret, "key", "");
    hkdfExpandLabel(&tk.iv, traffic_secret, "iv", "");
    return tk;
}

pub const Client = struct {
    input: *Reader,
    output: *Writer,
    read_keys: TrafficKeys,
    write_keys: TrafficKeys,

    // PSRAM 工作缓冲（由调用方提供，零栈占用）
    rec_buf: []u8,
    tx_buf: []u8,

    // 当前解密后的明文剩余区间 (rec_buf[plain_pos..plain_end])
    plain_pos: usize = 0,
    plain_end: usize = 0,

    pub fn init(
        input: *Reader,
        output: *Writer,
        host: []const u8,
        entropy: *const [96]u8, // [0..32] client_random, [32..64] session_id, [64..96] x25519 seed
        rec_buf: []u8,
        tx_buf: []u8,
    ) !Client {
        if (rec_buf.len < max_record_len or tx_buf.len < max_record_len) return error.BufferTooSmall;

        const kp = X25519.KeyPair.generateDeterministic(entropy[64..96].*);

        var transcript = Sha256.init(.{});

        // 1. 构造并发送 ClientHello
        const ch_len = try buildClientHello(tx_buf[5..], host, entropy[0..32], entropy[32..64], &kp.public_key);
        tx_buf[0] = 0x16; // handshake
        tx_buf[1] = 0x03;
        tx_buf[2] = 0x01; // legacy record version TLS 1.0
        tx_buf[3] = @truncate(ch_len >> 8);
        tx_buf[4] = @truncate(ch_len);
        transcript.update(tx_buf[5 .. 5 + ch_len]);
        try output.writeAll(tx_buf[0 .. 5 + ch_len]);
        try output.flush();

        // 2. 读取 ServerHello（跳过可能夹杂的 ChangeCipherSpec）
        var suite: CipherSuite = .aes_128_gcm_sha256;
        var server_pub: [32]u8 = undefined;
        var got_server_hello = false;

        while (!got_server_hello) {
            const rec = try readRawRecord(input, rec_buf);
            if (rec.content_type == 0x14) continue; // ChangeCipherSpec
            if (rec.content_type == 0x15) return error.TlsAlert;
            if (rec.content_type != 0x16) return error.TlsUnexpectedMessage;

            const sh = try parseServerHello(rec.payload);
            suite = sh.suite;
            server_pub = sh.server_pub;
            transcript.update(rec.payload);
            got_server_hello = true;
        }

        var th1: [32]u8 = undefined;
        var th_copy = transcript;
        th_copy.final(&th1);

        // 3. RFC 8446 握手密钥派生
        const shared = X25519.scalarmult(kp.secret_key, server_pub) catch return error.TlsIllegalParameter;
        const zeros32: [32]u8 = @splat(0);
        const early_secret = HkdfSha256.extract(&zeros32, &zeros32);
        var empty_hash: [32]u8 = undefined;
        Sha256.hash("", &empty_hash, .{});

        const derived1 = deriveSecret(early_secret, "derived", empty_hash);
        const hs_secret = HkdfSha256.extract(&derived1, &shared);

        const c_hs_traffic = deriveSecret(hs_secret, "c hs traffic", th1);
        const s_hs_traffic = deriveSecret(hs_secret, "s hs traffic", th1);

        var c_hs_keys = deriveTrafficKeys(suite, c_hs_traffic);
        var s_hs_keys = deriveTrafficKeys(suite, s_hs_traffic);

        var s_fin_key: [32]u8 = undefined;
        hkdfExpandLabel(&s_fin_key, s_hs_traffic, "finished", "");
        var c_fin_key: [32]u8 = undefined;
        hkdfExpandLabel(&c_fin_key, c_hs_traffic, "finished", "");

        // 4. 读取加密的服务器握手消息直至 Finished (type 20)
        // 支持单个 TLS 记录包含多条握手消息，以及跨多个 TLS 记录的大证书链
        var server_finished_ok = false;
        var hs_rem: usize = 0; // 当前正在跨记录跳过的握手消息剩余字节
        var hs_hdr: [4]u8 = undefined;
        var hs_hdr_len: usize = 0;
        var cur_msg_type: u8 = 0;
        var fin_buf: [32]u8 = undefined;
        var fin_filled: usize = 0;
        var th_before_fin: [32]u8 = undefined;

        while (!server_finished_ok) {
            const rec = try readRawRecord(input, rec_buf);
            if (rec.content_type == 0x14) continue; // middlebox compat ChangeCipherSpec
            if (rec.content_type == 0x15) return error.TlsAlert;
            if (rec.content_type != 0x17) return error.TlsUnexpectedMessage;

            const dec = try s_hs_keys.decryptRecord(rec.header, rec.payload);
            if (dec.inner_type == 0x15) return error.TlsAlert;
            if (dec.inner_type != 0x16) return error.TlsUnexpectedMessage;

            var off: usize = 0;
            while (off < dec.data.len and !server_finished_ok) {
                if (hs_rem == 0) {
                    // 凑齐 4 字节握手头 [type, len2, len1, len0]
                    while (hs_hdr_len < 4 and off < dec.data.len) {
                        hs_hdr[hs_hdr_len] = dec.data[off];
                        hs_hdr_len += 1;
                        off += 1;
                    }
                    if (hs_hdr_len < 4) break;
                    cur_msg_type = hs_hdr[0];
                    hs_rem = (@as(usize, hs_hdr[1]) << 16) | (@as(usize, hs_hdr[2]) << 8) | hs_hdr[3];
                    hs_hdr_len = 0;

                    if (cur_msg_type == 20) {
                        if (hs_rem != 32) return error.TlsDecodeError;
                        var t_tmp = transcript;
                        t_tmp.final(&th_before_fin);
                        fin_filled = 0;
                    }
                    transcript.update(&hs_hdr);
                }

                const take = @min(hs_rem, dec.data.len - off);
                const chunk = dec.data[off .. off + take];
                transcript.update(chunk);
                if (cur_msg_type == 20) {
                    @memcpy(fin_buf[fin_filled .. fin_filled + take], chunk);
                    fin_filled += take;
                }
                off += take;
                hs_rem -= take;

                if (hs_rem == 0 and cur_msg_type == 20) {
                    var expected_fin: [32]u8 = undefined;
                    HmacSha256.create(&expected_fin, &th_before_fin, &s_fin_key);
                    if (!crypto.timing_safe.eql([32]u8, expected_fin, fin_buf)) {
                        return error.TlsBadRecordMac;
                    }
                    server_finished_ok = true;
                }
            }
        }

        // 5. 派生应用层流量密钥
        var th2: [32]u8 = undefined;
        transcript.final(&th2);

        const derived2 = deriveSecret(hs_secret, "derived", empty_hash);
        const master_secret = HkdfSha256.extract(&derived2, &zeros32);
        const c_ap_traffic = deriveSecret(master_secret, "c ap traffic", th2);
        const s_ap_traffic = deriveSecret(master_secret, "s ap traffic", th2);

        // 6. 发送客户端 Finished
        var c_fin_msg: [36]u8 = undefined;
        c_fin_msg[0] = 20;
        c_fin_msg[1] = 0;
        c_fin_msg[2] = 0;
        c_fin_msg[3] = 32;
        HmacSha256.create(c_fin_msg[4..36], &th2, &c_fin_key);

        const fin_rec_len = try c_hs_keys.encryptRecord(0x16, &c_fin_msg, tx_buf);
        try output.writeAll(tx_buf[0..fin_rec_len]);
        try output.flush();

        return .{
            .input = input,
            .output = output,
            .read_keys = deriveTrafficKeys(suite, s_ap_traffic),
            .write_keys = deriveTrafficKeys(suite, c_ap_traffic),
            .rec_buf = rec_buf,
            .tx_buf = tx_buf,
        };
    }

    pub fn bufferedLen(self: *const Client) usize {
        return self.plain_end - self.plain_pos;
    }

    pub fn writeAll(self: *Client, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const n = @min(@as(usize, 16000), data.len - off);
            const rec_len = try self.write_keys.encryptRecord(0x17, data[off .. off + n], self.tx_buf);
            try self.output.writeAll(self.tx_buf[0..rec_len]);
            off += n;
        }
        try self.output.flush();
    }

    /// 读取至少 1 字节明文到 dst（自动透明跳过 NewSessionTicket 等 post-handshake 记录）
    pub fn readSome(self: *Client, dst: []u8) !usize {
        while (self.plain_pos >= self.plain_end) {
            const rec = try readRawRecord(self.input, self.rec_buf);
            if (rec.content_type == 0x14) continue;
            if (rec.content_type == 0x15) return error.TlsAlert;
            if (rec.content_type != 0x17) return error.TlsUnexpectedMessage;

            const dec = try self.read_keys.decryptRecord(rec.header, rec.payload);
            if (dec.inner_type == 0x16) continue; // NewSessionTicket
            if (dec.inner_type == 0x15) {
                // close_notify (alert desc == 0) 视为正常流结束
                if (dec.data.len >= 2 and dec.data[1] == 0) return error.EndOfStream;
                return error.TlsAlert;
            }
            if (dec.inner_type != 0x17) return error.TlsUnexpectedMessage;
            if (dec.data.len == 0) continue;

            self.plain_pos = 0;
            self.plain_end = dec.data.len;
        }

        const take = @min(dst.len, self.plain_end - self.plain_pos);
        @memcpy(dst[0..take], self.rec_buf[self.plain_pos .. self.plain_pos + take]);
        self.plain_pos += take;
        return take;
    }
};

// ======================== 报文编解码辅助 ========================

const RawRecord = struct {
    content_type: u8,
    header: [5]u8,
    payload: []u8,
};

fn readRawRecord(input: *Reader, rec_buf: []u8) !RawRecord {
    const hdr = (try input.takeArray(5)).*;
    const len: usize = (@as(usize, hdr[3]) << 8) | hdr[4];
    if (len > rec_buf.len) return error.TlsRecordOverflow;
    const payload = rec_buf[0..len];
    if (len > 0) try input.readSliceAll(payload);
    return .{
        .content_type = hdr[0],
        .header = hdr,
        .payload = payload,
    };
}

fn putU16(buf: []u8, pos: *usize, v: u16) void {
    buf[pos.*] = @truncate(v >> 8);
    buf[pos.* + 1] = @truncate(v);
    pos.* += 2;
}

fn buildClientHello(
    out: []u8,
    host: []const u8,
    client_random: *const [32]u8,
    session_id: *const [32]u8,
    x25519_pub: *const [32]u8,
) !usize {
    var pos: usize = 4; // 预留 4 字节 Handshake 头

    // legacy_version = TLS 1.2 (0x0303)
    putU16(out, &pos, 0x0303);
    @memcpy(out[pos .. pos + 32], client_random);
    pos += 32;

    // legacy_session_id (32 bytes, middlebox compat)
    out[pos] = 32;
    pos += 1;
    @memcpy(out[pos .. pos + 32], session_id);
    pos += 32;

    // cipher_suites: AES_128_GCM_SHA256, CHACHA20_POLY1305_SHA256
    putU16(out, &pos, 4);
    putU16(out, &pos, 0x1301);
    putU16(out, &pos, 0x1303);

    // legacy_compression_methods: null
    out[pos] = 1;
    out[pos + 1] = 0;
    pos += 2;

    // extensions length placeholder
    const ext_len_pos = pos;
    pos += 2;
    const ext_start = pos;

    // 1. server_name (SNI, type 0x0000)
    if (host.len > 0 and host.len < 256) {
        const hlen: u16 = @intCast(host.len);
        putU16(out, &pos, 0x0000);
        putU16(out, &pos, hlen + 5);
        putU16(out, &pos, hlen + 3);
        out[pos] = 0x00; // host_name
        pos += 1;
        putU16(out, &pos, hlen);
        @memcpy(out[pos .. pos + host.len], host);
        pos += host.len;
    }

    // 2. supported_versions (0x002B): TLS 1.3 (0x0304)
    putU16(out, &pos, 0x002B);
    putU16(out, &pos, 3);
    out[pos] = 2;
    pos += 1;
    putU16(out, &pos, 0x0304);

    // 3. supported_groups (0x000A): x25519 (0x001D)
    putU16(out, &pos, 0x000A);
    putU16(out, &pos, 4);
    putU16(out, &pos, 2);
    putU16(out, &pos, 0x001D);

    // 4. signature_algorithms (0x000D)
    const sig_algs = [_]u16{ 0x0403, 0x0804, 0x0807, 0x0503, 0x0805, 0x0401, 0x0501 };
    putU16(out, &pos, 0x000D);
    putU16(out, &pos, @intCast(2 + sig_algs.len * 2));
    putU16(out, &pos, @intCast(sig_algs.len * 2));
    for (sig_algs) |sa| putU16(out, &pos, sa);

    // 5. key_share (0x0033): x25519 (0x001D) + 32B public key
    putU16(out, &pos, 0x0033);
    putU16(out, &pos, 2 + 2 + 2 + 32);
    putU16(out, &pos, 2 + 2 + 32);
    putU16(out, &pos, 0x001D);
    putU16(out, &pos, 32);
    @memcpy(out[pos .. pos + 32], x25519_pub);
    pos += 32;

    const ext_len: u16 = @intCast(pos - ext_start);
    out[ext_len_pos] = @truncate(ext_len >> 8);
    out[ext_len_pos + 1] = @truncate(ext_len);

    // 回填 Handshake 头 (ClientHello = 1)
    const body_len = pos - 4;
    out[0] = 1;
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    return pos;
}

const ServerHelloInfo = struct {
    suite: CipherSuite,
    server_pub: [32]u8,
};

fn parseServerHello(msg: []const u8) !ServerHelloInfo {
    if (msg.len < 42 or msg[0] != 2) return error.TlsDecodeError; // ServerHello = 2
    var pos: usize = 4 + 2 + 32; // skip hdr + version + server_random
    const sid_len = msg[pos];
    pos += 1 + sid_len;
    if (pos + 5 > msg.len) return error.TlsDecodeError;

    const suite_raw: u16 = (@as(u16, msg[pos]) << 8) | msg[pos + 1];
    const suite: CipherSuite = switch (suite_raw) {
        0x1301 => .aes_128_gcm_sha256,
        0x1303 => .chacha20_poly1305_sha256,
        else => return error.TlsIllegalParameter,
    };
    pos += 3; // suite(2) + compression(1)

    const ext_len: usize = (@as(usize, msg[pos]) << 8) | msg[pos + 1];
    pos += 2;
    if (pos + ext_len > msg.len) return error.TlsDecodeError;
    const ext_end = pos + ext_len;

    var has_tls13 = false;
    var has_key_share = false;
    var server_pub: [32]u8 = undefined;

    while (pos + 4 <= ext_end) {
        const etype: u16 = (@as(u16, msg[pos]) << 8) | msg[pos + 1];
        const elen: usize = (@as(usize, msg[pos + 2]) << 8) | msg[pos + 3];
        pos += 4;
        if (pos + elen > ext_end) return error.TlsDecodeError;

        if (etype == 0x002B and elen == 2) {
            const ver: u16 = (@as(u16, msg[pos]) << 8) | msg[pos + 1];
            if (ver == 0x0304) has_tls13 = true;
        } else if (etype == 0x0033 and elen == 36) {
            const grp: u16 = (@as(u16, msg[pos]) << 8) | msg[pos + 1];
            const klen: u16 = (@as(u16, msg[pos + 2]) << 8) | msg[pos + 3];
            if (grp == 0x001D and klen == 32) {
                @memcpy(&server_pub, msg[pos + 4 .. pos + 36]);
                has_key_share = true;
            }
        }
        pos += elen;
    }

    if (!has_tls13 or !has_key_share) return error.TlsIllegalParameter;
    return .{ .suite = suite, .server_pub = server_pub };
}

// ======================== 本机单元测试 ========================

test "RFC 8446 HKDF-Expand-Label and AEAD record roundtrip" {
    const secret: [32]u8 = @splat(0x42);
    var tx_keys = deriveTrafficKeys(.aes_128_gcm_sha256, secret);
    var rx_keys = deriveTrafficKeys(.aes_128_gcm_sha256, secret);

    var wire: [256]u8 = undefined;
    const pt = "GET /v1/realtime HTTP/1.1\r\n";
    const rec_len = try tx_keys.encryptRecord(0x17, pt, &wire);
    try std.testing.expectEqual(@as(usize, 5 + pt.len + 1 + 16), rec_len);

    const dec = try rx_keys.decryptRecord(wire[0..5].*, wire[5..rec_len]);
    try std.testing.expectEqual(@as(u8, 0x17), dec.inner_type);
    try std.testing.expectEqualStrings(pt, dec.data);
}
