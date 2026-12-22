//! RFC 6455 WebSocket 帧编解码与 HTTP 101 Upgrade 校验（独立可测）

const std = @import("std");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

pub const Message = struct {
    opcode: Opcode,
    payload: []const u8,
};

/// 独立可测的 RFC 6455 帧发送器（不修改调用方的 payload 切片，支持 Flash .rodata 常量直接发送）
pub fn writeClientFrame(w: *Writer, opcode: Opcode, payload: []const u8, mask_key: [4]u8) !void {
    var hdr: [14]u8 = undefined;
    hdr[0] = 0x80 | @as(u8, @backingInt(opcode));
    var hdr_len: usize = 2;

    if (payload.len < 126) {
        hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else if (payload.len <= 0xFFFF) {
        hdr[1] = 0x80 | 126;
        hdr[2] = @truncate(payload.len >> 8);
        hdr[3] = @truncate(payload.len);
        hdr_len = 4;
    } else {
        hdr[1] = 0x80 | 127;
        const len64: u64 = @intCast(payload.len);
        for (0..8) |i| {
            hdr[2 + i] = @truncate(len64 >> @intCast(56 - i * 8));
        }
        hdr_len = 10;
    }

    @memcpy(hdr[hdr_len .. hdr_len + 4], &mask_key);
    hdr_len += 4;
    try w.writeAll(hdr[0..hdr_len]);

    var chunk: [512]u8 = undefined;
    var off: usize = 0;
    while (off < payload.len) {
        const n = @min(chunk.len, payload.len - off);
        for (0..n) |i| {
            chunk[i] = payload[off + i] ^ mask_key[(off + i) & 3];
        }
        try w.writeAll(chunk[0..n]);
        off += n;
    }
}

/// 独立可测的 RFC 6455 完整消息读取器（支持 FIN=0 多片重组、0 字节 FIN=1 续帧、自动响应 PING）
pub fn readNextMessage(r: *Reader, w_for_pong: ?*Writer, pong_mask: [4]u8, out_buf: []u8) !?Message {
    var msg_opcode: Opcode = .text;
    var msg_len: usize = 0;
    var msg_overflow = false;
    var in_fragment = false;

    while (true) {
        const b0 = try r.takeByte();
        const b1 = try r.takeByte();

        const fin = (b0 & 0x80) != 0;
        const op: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0 & 0x0F))));
        const masked = (b1 & 0x80) != 0;
        var plen: u64 = b1 & 0x7F;

        if (plen == 126) {
            const ext = try r.takeArray(2);
            plen = (@as(u64, ext[0]) << 8) | ext[1];
        } else if (plen == 127) {
            const ext = try r.takeArray(8);
            plen = 0;
            for (ext) |byte| plen = (plen << 8) | byte;
        }

        var mask_key: [4]u8 = @splat(0);
        if (masked) {
            mask_key = (try r.takeArray(4)).*;
        }

        if ((@backingInt(op) & 0x08) != 0) {
            var ctrl_buf: [128]u8 = undefined;
            const ctrl_len: usize = @intCast(@min(plen, ctrl_buf.len));
            if (ctrl_len > 0) {
                try r.readSliceAll(ctrl_buf[0..ctrl_len]);
                if (masked) {
                    for (0..ctrl_len) |i| ctrl_buf[i] ^= mask_key[i & 3];
                }
            }
            if (plen > ctrl_len) {
                try r.discardAll64(plen - ctrl_len);
            }
            if (op == .close) return error.Closed;
            if (op == .ping) {
                if (w_for_pong) |wp| {
                    writeClientFrame(wp, .pong, ctrl_buf[0..ctrl_len], pong_mask) catch {};
                    wp.flush() catch {};
                }
            }
            if (!in_fragment) return null;
            continue;
        }

        if (!in_fragment) {
            msg_opcode = op;
            msg_len = 0;
            msg_overflow = false;
            in_fragment = !fin;
        }

        if (plen > 0) {
            const space = out_buf.len - msg_len;
            if (!msg_overflow and plen <= space) {
                const n: usize = @intCast(plen);
                const dst = out_buf[msg_len .. msg_len + n];
                try r.readSliceAll(dst);
                if (masked) {
                    for (0..n) |i| dst[i] ^= mask_key[i & 3];
                }
                msg_len += n;
            } else {
                msg_overflow = true;
                try r.discardAll64(plen);
            }
        }

        if (fin) {
            if (msg_overflow or msg_len == 0) return null;
            return .{
                .opcode = msg_opcode,
                .payload = out_buf[0..msg_len],
            };
        }
    }
}

/// 解析 HTTP/1.1 101 Switching Protocols 响应头（读至 \r\n\r\n）
pub fn verifyUpgradeResponse(r: *Reader) !void {
    var line_buf: [512]u8 = undefined;
    var first_line = true;
    var status_ok = false;

    while (true) {
        var len: usize = 0;
        while (true) {
            const c = try r.takeByte();
            if (c == '\n') break;
            if (c != '\r' and len < line_buf.len) {
                line_buf[len] = c;
                len += 1;
            }
        }
        const line = line_buf[0..len];
        if (first_line) {
            first_line = false;
            if (std.mem.indexOf(u8, line, " 101") != null) {
                status_ok = true;
            }
        } else if (line.len == 0) {
            break;
        }
    }
    if (!status_ok) return error.UpgradeRejected;
}

// ======================== 本机单元测试 ========================

test "RFC 6455 client frame masking does not mutate input" {
    const msg = "hello minibot";
    var wire: [128]u8 = undefined;
    var w = Writer.fixed(&wire);
    const key = [4]u8{ 0x12, 0x34, 0x56, 0x78 };

    try writeClientFrame(&w, .text, msg, key);
    const encoded = w.buffered();
    try std.testing.expectEqual(@as(usize, 2 + 4 + msg.len), encoded.len);
    try std.testing.expectEqual(@as(u8, 0x81), encoded[0]);
    try std.testing.expectEqual(@as(u8, 0x80 | @as(u8, msg.len)), encoded[1]);

    var r = Reader.fixed(encoded);
    var out: [64]u8 = undefined;
    const decoded = (try readNextMessage(&r, null, key, &out)).?;
    try std.testing.expectEqual(Opcode.text, decoded.opcode);
    try std.testing.expectEqualStrings(msg, decoded.payload);
}

test "RFC 6455 fragmented gorilla/websocket 0-byte FIN continuation frame" {
    const wire = [_]u8{
        0x01, 0x06, 'h', 'e', 'l', 'l', 'o', ' ',
        0x00, 0x05, 'w', 'o', 'r', 'l', 'd', 0x80,
        0x00,
    };
    var r = Reader.fixed(&wire);
    var out: [64]u8 = undefined;
    const decoded = (try readNextMessage(&r, null, .{ 1, 2, 3, 4 }, &out)).?;
    try std.testing.expectEqual(Opcode.text, decoded.opcode);
    try std.testing.expectEqualStrings("hello world", decoded.payload);
}

test "HTTP 101 WebSocket Upgrade verification" {
    const ok_resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n";
    var r1 = Reader.fixed(ok_resp);
    try verifyUpgradeResponse(&r1);

    const bad_resp = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n";
    var r2 = Reader.fixed(bad_resp);
    try std.testing.expectError(error.UpgradeRejected, verifyUpgradeResponse(&r2));
}
