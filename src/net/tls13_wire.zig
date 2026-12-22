//! RFC 8446 TLS 1.3 报文编解码辅助 (ClientHello / ServerHello / RawRecord)

const std = @import("std");
const Reader = std.Io.Reader;

pub const CipherSuite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    chacha20_poly1305_sha256 = 0x1303,
};

pub const RawRecord = struct {
    content_type: u8,
    header: [5]u8,
    payload: []u8,
};

pub fn readRawRecord(input: *Reader, rec_buf: []u8) !RawRecord {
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

pub fn buildClientHello(
    out: []u8,
    host: []const u8,
    client_random: *const [32]u8,
    session_id: *const [32]u8,
    x25519_pub: *const [32]u8,
) !usize {
    var pos: usize = 4;

    putU16(out, &pos, 0x0303);
    @memcpy(out[pos .. pos + 32], client_random);
    pos += 32;

    out[pos] = 32;
    pos += 1;
    @memcpy(out[pos .. pos + 32], session_id);
    pos += 32;

    // 优先 ChaCha20-Poly1305 (0x1303)：32-bit Xtensa 无硬件 AES-NI 时软件吞吐显著高于 AES-GCM
    putU16(out, &pos, 4);
    putU16(out, &pos, 0x1303);
    putU16(out, &pos, 0x1301);

    out[pos] = 1;
    out[pos + 1] = 0;
    pos += 2;

    const ext_len_pos = pos;
    pos += 2;
    const ext_start = pos;

    if (host.len > 0 and host.len < 256) {
        const hlen: u16 = @intCast(host.len);
        putU16(out, &pos, 0x0000);
        putU16(out, &pos, hlen + 5);
        putU16(out, &pos, hlen + 3);
        out[pos] = 0x00;
        pos += 1;
        putU16(out, &pos, hlen);
        @memcpy(out[pos .. pos + host.len], host);
        pos += host.len;
    }

    putU16(out, &pos, 0x002B);
    putU16(out, &pos, 3);
    out[pos] = 2;
    pos += 1;
    putU16(out, &pos, 0x0304);

    putU16(out, &pos, 0x000A);
    putU16(out, &pos, 4);
    putU16(out, &pos, 2);
    putU16(out, &pos, 0x001D);

    const sig_algs = [_]u16{ 0x0403, 0x0804, 0x0807, 0x0503, 0x0805, 0x0401, 0x0501 };
    putU16(out, &pos, 0x000D);
    putU16(out, &pos, @intCast(2 + sig_algs.len * 2));
    putU16(out, &pos, @intCast(sig_algs.len * 2));
    for (sig_algs) |sa| putU16(out, &pos, sa);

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

    const body_len = pos - 4;
    out[0] = 1;
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    return pos;
}

pub const ServerHelloInfo = struct {
    suite: CipherSuite,
    server_pub: [32]u8,
};

pub fn parseServerHello(msg: []const u8) !ServerHelloInfo {
    if (msg.len < 42 or msg[0] != 2) return error.TlsDecodeError;
    var pos: usize = 4 + 2 + 32;
    const sid_len = msg[pos];
    pos += 1 + sid_len;
    if (pos + 5 > msg.len) return error.TlsDecodeError;

    const suite_raw: u16 = (@as(u16, msg[pos]) << 8) | msg[pos + 1];
    const suite: CipherSuite = switch (suite_raw) {
        0x1301 => .aes_128_gcm_sha256,
        0x1303 => .chacha20_poly1305_sha256,
        else => return error.TlsIllegalParameter,
    };
    pos += 3;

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
