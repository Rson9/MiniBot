//! 纯 Zig TLS 1.3 (net/tls13.zig) + RFC 6455 WebSocket 客户端
//! 零 esp_transport / esp-tls / mbedTLS / LwIP 依赖

const std = @import("std");
const builtin = @import("builtin");
const tls13 = @import("tls13.zig");
const net = @import("stack.zig");
const frame = @import("ws_frame.zig");
const hal_rng = @import("../hal/rng.zig");
const config = @import("../storage/config.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

const log = std.log.scoped(.ws);
const is_esp = builtin.os.tag == .freestanding;

pub const Opcode = frame.Opcode;
pub const Message = frame.Message;

const TcpStream = struct {
    handle: usize,
    reader: Reader,
    writer: Writer,

    const reader_vtable: Reader.VTable = .{ .stream = tcpStream };
    const writer_vtable: Writer.VTable = .{ .drain = tcpDrain };

    fn init(handle: usize, read_buf: []u8, write_buf: []u8) TcpStream {
        return .{
            .handle = handle,
            .reader = .{ .vtable = &reader_vtable, .buffer = read_buf, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &writer_vtable, .buffer = write_buf, .end = 0 },
        };
    }

    fn tcpStream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        if (!is_esp) return error.EndOfStream;
        const self: *TcpStream = @fieldParentPtr("reader", r);
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = net.tcpRecv(self.handle, dest, 3000) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }

    fn sendAll(handle: usize, data: []const u8) Writer.Error!void {
        if (!is_esp) return;
        net.tcpSendAll(handle, data, 3000) catch return error.WriteFailed;
    }

    fn tcpDrain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *TcpStream = @fieldParentPtr("writer", w);
        if (w.end > 0) {
            try sendAll(self.handle, w.buffer[0..w.end]);
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |slice| {
                if (slice.len > 0) {
                    try sendAll(self.handle, slice);
                    total += slice.len;
                }
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                try sendAll(self.handle, pattern);
                total += pattern.len;
            }
        }
        return total;
    }
};

const TlsStream = struct {
    client: tls13.Client,
    reader: Reader,
    writer: Writer,

    const reader_vtable: Reader.VTable = .{ .stream = tlsStream };
    const writer_vtable: Writer.VTable = .{ .drain = tlsDrain };

    fn init(client: tls13.Client, r_buf: []u8, w_buf: []u8) TlsStream {
        return .{
            .client = client,
            .reader = .{ .vtable = &reader_vtable, .buffer = r_buf, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &writer_vtable, .buffer = w_buf, .end = 0 },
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

pub const WsClient = struct {
    alloc: std.mem.Allocator,
    handle: usize,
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

        const ip = net.resolve(host, 6000) catch |err| {
            log.warn("DNS 解析失败 ({s}): {s}", .{ host, @errorName(err) });
            return err;
        };
        const handle = net.tcpConnect(ip, port, 8000) catch |err| {
            log.warn("TCP 连接失败 ({s}:{d}): {s}", .{ host, port, @errorName(err) });
            return err;
        };
        errdefer net.tcpClose(handle);

        const self = try alloc.create(WsClient);
        errdefer alloc.destroy(self);

        const tcp_read_buf = try alloc.alloc(u8, 4096);
        errdefer alloc.free(tcp_read_buf);
        const tcp_write_buf = try alloc.alloc(u8, 4096);
        errdefer alloc.free(tcp_write_buf);

        self.* = .{
            .alloc = alloc,
            .handle = handle,
            .is_wss = is_wss,
            .tcp = TcpStream.init(handle, tcp_read_buf, tcp_write_buf),
            .tcp_read_buf = tcp_read_buf,
            .tcp_write_buf = tcp_write_buf,
        };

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
            hal_rng.fillBytes(&entropy);

            const pin = config.settings.tlsCertPin();
            const tc = tls13.Client.initWithPin(&self.tcp.reader, &self.tcp.writer, host, &entropy, tls_rec_buf, tls_tx_buf, pin) catch |err| {
                log.warn("Zig TLS 1.3 握手失败 ({s}): {s}", .{ host, @errorName(err) });
                return err;
            };
            if (tc.has_server_cert) {
                log.info("TLS 1.3 已连 ({s}, pin={s}) 证书指纹前8B: {x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}...", .{
                    @tagName(tc.write_keys.suite),
                    if (pin != null) "已校验" else "未绑定",
                    tc.server_cert_sha256[0], tc.server_cert_sha256[1], tc.server_cert_sha256[2], tc.server_cert_sha256[3],
                    tc.server_cert_sha256[4], tc.server_cert_sha256[5], tc.server_cert_sha256[6], tc.server_cert_sha256[7],
                });
            }
            self.tls_stream = TlsStream.init(tc, tls_io_r, tls_io_w);
        }

        var raw_key: [16]u8 = undefined;
        hal_rng.fillBytes(&raw_key);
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

        try frame.verifyUpgradeResponse(self.reader());
        return self;
    }

    pub fn deinit(self: *WsClient) void {
        if (is_esp) net.tcpClose(self.handle);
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
        if (self.tls_stream) |*ts| try ts.writer.flush();
        try self.tcp.writer.flush();
    }

    pub fn pollReadable(self: *WsClient, wait_ms: c_int) !bool {
        if (self.reader().bufferedLen() > 0) return true;
        if (self.tls_stream) |*ts| {
            if (ts.client.bufferedLen() > 0) return true;
        }
        if (self.is_wss and self.tcp.reader.bufferedLen() > 0) return true;
        if (!is_esp) return false;
        return try net.tcpPollRead(self.handle, @intCast(@max(0, wait_ms)));
    }

    pub fn recvMessage(self: *WsClient, out_buf: []u8, wait_ms: c_int) !?Message {
        if (!try self.pollReadable(wait_ms)) return null;
        var mask: [4]u8 = undefined;
        hal_rng.fillBytes(&mask);
        const msg = try frame.readNextMessage(self.reader(), self.writer(), mask, out_buf);
        if (self.tcp.writer.end > 0) try self.tcp.writer.flush();
        return msg;
    }

    pub fn sendFrame(self: *WsClient, opcode: Opcode, payload: []const u8) bool {
        var key: [4]u8 = undefined;
        hal_rng.fillBytes(&key);
        frame.writeClientFrame(self.writer(), opcode, payload, key) catch return false;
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
