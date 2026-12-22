//! 纯 Zig TLS 1.3 (src/tls13.zig) + RFC 6455 WebSocket 客户端
//! 零 esp_transport / esp-tls / mbedTLS / 66KB 根证书包依赖：
//!   - ws://  直连 lwIP BSD TCP Socket (TCP_NODELAY)
//!   - wss:// 自研极简纯 Zig RFC 8446 TLS 1.3 (X25519 + AES-128-GCM / ChaCha20-Poly1305 + SNI + 硬件 TRNG)
//!   - 完整 RFC 6455 帧重组（支持 FIN=0 分片、gorilla/websocket 0 字节 FIN=1 续帧、自动 PING/PONG）

const std = @import("std");
const builtin = @import("builtin");
const tls13 = @import("tls13.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

const log = std.log.scoped(.ws);

// ======================== lwIP BSD Socket & TRNG C ABI ========================

const is_esp = builtin.os.tag == .freestanding;

const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const IPPROTO_TCP: c_int = 6;
const TCP_NODELAY: c_int = 1;
const SOL_SOCKET: c_int = 0xfff;
const SO_SNDTIMEO: c_int = 0x1005;
const SO_RCVTIMEO: c_int = 0x1006;
const POLLIN: i16 = 0x1;
const POLLERR: i16 = 0x4;
const POLLNVAL: i16 = 0x8;
const POLLHUP: i16 = 0x200;

const TimeVal = extern struct {
    tv_sec: c_long,
    tv_usec: c_long,
};

const PollFd = extern struct {
    fd: c_int,
    events: i16,
    revents: i16,
};

const AddrInfo = extern struct {
    ai_flags: c_int = 0,
    ai_family: c_int = 0,
    ai_socktype: c_int = 0,
    ai_protocol: c_int = 0,
    ai_addrlen: u32 = 0,
    ai_addr: ?*anyopaque = null,
    ai_canonname: ?[*:0]u8 = null,
    ai_next: ?*AddrInfo = null,
};

const lwip = if (is_esp) struct {
    extern fn lwip_getaddrinfo(nodename: [*:0]const u8, servname: [*:0]const u8, hints: ?*const AddrInfo, res: *?*AddrInfo) c_int;
    extern fn lwip_freeaddrinfo(ai: *AddrInfo) void;
    extern fn lwip_socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern fn lwip_connect(s: c_int, name: *const anyopaque, namelen: u32) c_int;
    extern fn lwip_setsockopt(s: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
    extern fn lwip_recv(s: c_int, mem: [*]u8, len: usize, flags: c_int) isize;
    extern fn lwip_send(s: c_int, dataptr: [*]const u8, size: usize, flags: c_int) isize;
    extern fn lwip_poll(fds: [*]PollFd, nfds: u32, timeout: c_int) c_int;
    extern fn lwip_close(s: c_int) c_int;
    extern fn esp_fill_random(buf: [*]u8, len: usize) void;
} else struct {};

fn fillRandom(buf: []u8) void {
    if (is_esp) {
        lwip.esp_fill_random(buf.ptr, buf.len);
    } else {
        // 本机单测使用确定性伪随机，无需系统熵
        var prng = std.Random.DefaultPrng.init(0x5A17_BEEF_1234_5678);
        prng.random().bytes(buf);
    }
}

// ======================== lwIP TCP Reader/Writer 适配器 ========================

const TcpStream = struct {
    sock: c_int,
    reader: Reader,
    writer: Writer,

    const reader_vtable: Reader.VTable = .{
        .stream = tcpStream,
    };

    const writer_vtable: Writer.VTable = .{
        .drain = tcpDrain,
    };

    fn init(sock: c_int, read_buf: []u8, write_buf: []u8) TcpStream {
        return .{
            .sock = sock,
            .reader = .{
                .vtable = &reader_vtable,
                .buffer = read_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &writer_vtable,
                .buffer = write_buf,
                .end = 0,
            },
        };
    }

    fn tcpStream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        if (!is_esp) return error.EndOfStream;
        const self: *TcpStream = @fieldParentPtr("reader", r);
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = lwip.lwip_recv(self.sock, dest.ptr, dest.len, 0);
        if (n == 0) return error.EndOfStream;
        if (n < 0) return error.ReadFailed;
        const got: usize = @intCast(n);
        w.advance(got);
        return got;
    }

    fn sendAll(sock: c_int, data: []const u8) Writer.Error!void {
        if (!is_esp) return;
        var sent: usize = 0;
        while (sent < data.len) {
            const n = lwip.lwip_send(sock, data.ptr + sent, data.len - sent, 0);
            if (n <= 0) return error.WriteFailed;
            sent += @intCast(n);
        }
    }

    fn tcpDrain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *TcpStream = @fieldParentPtr("writer", w);
        if (w.end > 0) {
            try sendAll(self.sock, w.buffer[0..w.end]);
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |slice| {
                if (slice.len > 0) {
                    try sendAll(self.sock, slice);
                    total += slice.len;
                }
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                try sendAll(self.sock, pattern);
                total += pattern.len;
            }
        }
        return total;
    }
};

// ======================== RFC 6455 WebSocket 协议层 ========================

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
    hdr[0] = 0x80 | @as(u8, @backingInt(opcode)); // FIN = 1
    var hdr_len: usize = 2;

    if (payload.len < 126) {
        hdr[1] = 0x80 | @as(u8, @intCast(payload.len)); // MASK = 1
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

    // 分块做 XOR Mask 发送，绝不原地修改 payload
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
pub fn readNextMessage(r: *Reader, w_for_pong: ?*Writer, out_buf: []u8) !?Message {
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

        // 控制帧 (CLOSE / PING / PONG) 可穿插在分片消息中间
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
                    var key: [4]u8 = undefined;
                    fillRandom(&key);
                    writeClientFrame(wp, .pong, ctrl_buf[0..ctrl_len], key) catch {};
                    wp.flush() catch {};
                }
            }
            if (!in_fragment) return null;
            continue;
        }

        // 数据帧 (TEXT / BINARY / CONTINUATION)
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
            // 形如 "HTTP/1.1 101 Switching Protocols"
            if (std.mem.indexOf(u8, line, " 101") != null) {
                status_ok = true;
            }
        } else if (line.len == 0) {
            break;
        }
    }
    if (!status_ok) return error.UpgradeRejected;
}

// ======================== TLS 1.3 Reader/Writer 适配器 ========================

const TlsStream = struct {
    client: tls13.Client,
    reader: Reader,
    writer: Writer,

    const reader_vtable: Reader.VTable = .{
        .stream = tlsStream,
    };

    const writer_vtable: Writer.VTable = .{
        .drain = tlsDrain,
    };

    fn init(client: tls13.Client, r_buf: []u8, w_buf: []u8) TlsStream {
        return .{
            .client = client,
            .reader = .{
                .vtable = &reader_vtable,
                .buffer = r_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &writer_vtable,
                .buffer = w_buf,
                .end = 0,
            },
        };
    }

    fn tlsStream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *TlsStream = @alignCast(@fieldParentPtr("reader", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.client.readSome(dest) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => return error.ReadFailed,
        };
        w.advance(n);
        return n;
    }

    fn tlsDrain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *TlsStream = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            self.client.writeAll(w.buffer[0..w.end]) catch return error.WriteFailed;
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |slice| {
                if (slice.len > 0) {
                    self.client.writeAll(slice) catch return error.WriteFailed;
                    total += slice.len;
                }
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                self.client.writeAll(pattern) catch return error.WriteFailed;
                total += pattern.len;
            }
        }
        return total;
    }
};

// ======================== WebSocket 客户端 ========================

pub const WsClient = struct {
    alloc: std.mem.Allocator,
    sock: c_int,
    is_wss: bool,
    tcp: TcpStream,
    tls_stream: ?TlsStream = null,

    tcp_read_buf: []u8,
    tcp_write_buf: []u8,
    tls_rec_buf: ?[]u8 = null,
    tls_tx_buf: ?[]u8 = null,
    tls_io_r: ?[]u8 = null,
    tls_io_w: ?[]u8 = null,

    pub fn connect(
        alloc: std.mem.Allocator,
        host: []const u8,
        port: u16,
        path: []const u8,
        is_wss: bool,
        extra_headers: []const u8,
    ) !*WsClient {
        if (!is_esp) return error.UnsupportedPlatform;

        // 1. DNS 解析 + TCP 建连
        var host_z: [128]u8 = @splat(0);
        if (host.len >= host_z.len) return error.HostTooLong;
        @memcpy(host_z[0..host.len], host);
        var port_z: [8]u8 = @splat(0);
        _ = std.fmt.bufPrint(&port_z, "{d}", .{port}) catch return error.InvalidPort;

        const hints = AddrInfo{
            .ai_family = AF_INET,
            .ai_socktype = SOCK_STREAM,
        };
        var res: ?*AddrInfo = null;
        if (lwip.lwip_getaddrinfo(@ptrCast(&host_z), @ptrCast(&port_z), &hints, &res) != 0 or res == null) {
            log.warn("DNS 解析失败: {s}:{d}", .{ host, port });
            return error.DnsFailed;
        }
        defer lwip.lwip_freeaddrinfo(res.?);

        const ai = res.?;
        const sock = lwip.lwip_socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (sock < 0) return error.SocketFailed;
        errdefer _ = lwip.lwip_close(sock);

        // 8s 建连/读写超时 + TCP_NODELAY 零攒包延迟
        const tv = TimeVal{ .tv_sec = 8, .tv_usec = 0 };
        _ = lwip.lwip_setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, @sizeOf(TimeVal));
        _ = lwip.lwip_setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, @sizeOf(TimeVal));
        const nodelay: c_int = 1;
        _ = lwip.lwip_setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &nodelay, @sizeOf(c_int));

        if (lwip.lwip_connect(sock, ai.ai_addr.?, ai.ai_addrlen) < 0) {
            log.warn("TCP 连接失败: {s}:{d}", .{ host, port });
            return error.ConnectFailed;
        }

        // 2. 在 PSRAM 中分配客户端结构与流缓冲（零栈占用、零内部 SRAM 压力）
        const self = try alloc.create(WsClient);
        errdefer alloc.destroy(self);

        const tcp_read_buf = try alloc.alloc(u8, 4096);
        errdefer alloc.free(tcp_read_buf);
        const tcp_write_buf = try alloc.alloc(u8, 4096);
        errdefer alloc.free(tcp_write_buf);

        self.* = .{
            .alloc = alloc,
            .sock = sock,
            .is_wss = is_wss,
            .tcp = TcpStream.init(sock, tcp_read_buf, tcp_write_buf),
            .tcp_read_buf = tcp_read_buf,
            .tcp_write_buf = tcp_write_buf,
        };

        // 3. 若为 wss://，使用自研极简纯 Zig TLS 1.3 完成握手（附带 SNI）
        if (is_wss) {
            const tls_rec_buf = try alloc.alloc(u8, tls13.max_record_len);
            errdefer alloc.free(tls_rec_buf);
            const tls_tx_buf = try alloc.alloc(u8, tls13.max_record_len);
            errdefer alloc.free(tls_tx_buf);
            const tls_io_r = try alloc.alloc(u8, 4096);
            errdefer alloc.free(tls_io_r);
            const tls_io_w = try alloc.alloc(u8, 4096);
            errdefer alloc.free(tls_io_w);

            self.tls_rec_buf = tls_rec_buf;
            self.tls_tx_buf = tls_tx_buf;
            self.tls_io_r = tls_io_r;
            self.tls_io_w = tls_io_w;

            var entropy: [96]u8 = undefined;
            fillRandom(&entropy);

            const tc = tls13.Client.init(&self.tcp.reader, &self.tcp.writer, host, &entropy, tls_rec_buf, tls_tx_buf) catch |err| {
                log.warn("Zig TLS 1.3 握手失败 ({s}): {s}", .{ host, @errorName(err) });
                return err;
            };
            self.tls_stream = TlsStream.init(tc, tls_io_r, tls_io_w);
        }

        // 4. 发送 RFC 6455 HTTP/1.1 Upgrade 握手
        var raw_key: [16]u8 = undefined;
        fillRandom(&raw_key);
        var b64_key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&b64_key, &raw_key);

        const w = self.writer();
        try w.print(
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}:{d}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n" ++
                "{s}\r\n",
            .{ path, host, port, b64_key, extra_headers },
        );
        try self.flush();

        try verifyUpgradeResponse(self.reader());

        // 握手完成后，将读写超时设为 2s，由 pollReadable 控制非阻塞轮询
        const rw_tv = TimeVal{ .tv_sec = 2, .tv_usec = 0 };
        _ = lwip.lwip_setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &rw_tv, @sizeOf(TimeVal));
        _ = lwip.lwip_setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &rw_tv, @sizeOf(TimeVal));

        return self;
    }

    pub fn deinit(self: *WsClient) void {
        if (is_esp and self.sock >= 0) {
            _ = lwip.lwip_close(self.sock);
            self.sock = -1;
        }
        if (self.tls_rec_buf) |b| self.alloc.free(b);
        if (self.tls_tx_buf) |b| self.alloc.free(b);
        if (self.tls_io_r) |b| self.alloc.free(b);
        if (self.tls_io_w) |b| self.alloc.free(b);
        self.alloc.free(self.tcp_read_buf);
        self.alloc.free(self.tcp_write_buf);
        self.alloc.destroy(self);
    }

    inline fn reader(self: *WsClient) *Reader {
        return if (self.tls_stream != null) &self.tls_stream.?.reader else &self.tcp.reader;
    }

    inline fn writer(self: *WsClient) *Writer {
        return if (self.tls_stream != null) &self.tls_stream.?.writer else &self.tcp.writer;
    }

    fn flush(self: *WsClient) !void {
        if (self.tls_stream) |*ts| {
            try ts.writer.flush();
        }
        try self.tcp.writer.flush();
    }

    /// 检查是否有已缓冲明文或底层 TCP 可读数据（支持 wait_ms == 0 严格非阻塞）
    pub fn pollReadable(self: *WsClient, wait_ms: c_int) !bool {
        if (self.reader().bufferedLen() > 0) return true;
        if (self.tls_stream) |*ts| {
            if (ts.client.bufferedLen() > 0) return true;
        }
        if (self.is_wss and self.tcp.reader.bufferedLen() > 0) return true;
        if (!is_esp) return false;

        var pfd = [_]PollFd{.{
            .fd = self.sock,
            .events = POLLIN,
            .revents = 0,
        }};
        const rc = lwip.lwip_poll(&pfd, 1, wait_ms);
        if (rc < 0) return error.PollFailed;
        if (rc == 0) return false;
        if ((pfd[0].revents & (POLLERR | POLLNVAL)) != 0) return error.SocketError;
        return (pfd[0].revents & (POLLIN | POLLHUP)) != 0;
    }

    /// 等待并读取一条完整 WebSocket 消息（无数据时返回 null，连接断开返回 error）
    pub fn recvMessage(self: *WsClient, out_buf: []u8, wait_ms: c_int) !?Message {
        if (!try self.pollReadable(wait_ms)) return null;
        const msg = try readNextMessage(self.reader(), self.writer(), out_buf);
        if (self.tcp.writer.end > 0) try self.tcp.writer.flush();
        return msg;
    }

    pub fn sendFrame(self: *WsClient, opcode: Opcode, payload: []const u8) bool {
        var key: [4]u8 = undefined;
        fillRandom(&key);
        writeClientFrame(self.writer(), opcode, payload, key) catch return false;
        self.flush() catch return false;
        return true;
    }

    pub fn sendText(self: *WsClient, data: []const u8) bool {
        return self.sendFrame(.text, data);
    }

    pub fn sendBinary(self: *WsClient, data: []const u8) bool {
        return self.sendFrame(.binary, data);
    }

    pub fn sendPing(self: *WsClient) bool {
        return self.sendFrame(.ping, "");
    }
};

// ======================== 本机单元测试 ========================

test "RFC 6455 client frame masking does not mutate input" {
    const msg = "hello minibot";
    var wire: [128]u8 = undefined;
    var w = Writer.fixed(&wire);
    const key = [4]u8{ 0x12, 0x34, 0x56, 0x78 };

    try writeClientFrame(&w, .text, msg, key);
    const encoded = w.buffered();
    try std.testing.expectEqual(@as(usize, 2 + 4 + msg.len), encoded.len);
    try std.testing.expectEqual(@as(u8, 0x81), encoded[0]); // FIN | TEXT
    try std.testing.expectEqual(@as(u8, 0x80 | @as(u8, msg.len)), encoded[1]); // MASK | len

    // 用 readNextMessage 反向解码还原
    var r = Reader.fixed(encoded);
    var out: [64]u8 = undefined;
    const decoded = (try readNextMessage(&r, null, &out)).?;
    try std.testing.expectEqual(Opcode.text, decoded.opcode);
    try std.testing.expectEqualStrings(msg, decoded.payload);
}

test "RFC 6455 fragmented gorilla/websocket 0-byte FIN continuation frame" {
    // 模拟 gorilla/websocket: FIN=0 TEXT("hello ") + FIN=0 CONT("world") + FIN=1 CONT("")
    const wire = [_]u8{
        0x01, 0x06, 'h', 'e', 'l', 'l', 'o', ' ', // FIN=0, TEXT, len=6
        0x00, 0x05, 'w', 'o', 'r', 'l', 'd', // FIN=0, CONT, len=5
        0x80, 0x00, // FIN=1, CONT, len=0 (gorilla/websocket 结束续帧)
    };
    var r = Reader.fixed(&wire);
    var out: [64]u8 = undefined;
    const decoded = (try readNextMessage(&r, null, &out)).?;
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
