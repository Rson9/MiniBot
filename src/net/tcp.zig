//! 纯 Zig 极简 RFC 793 TCP 状态机（同时支持客户端连接与 HTTP 服务端监听）
//! 零 LwIP 依赖：
//!   - 固定 6 槽位连接表（1 路 Voice WS + 4 路 Web HTTP + 1 路备用）
//!   - 每槽 32 KB RX 环形缓冲（动态注入 PSRAM 切片）+ 4 KB TX 重传缓冲
//!   - 默认 TCP_NODELAY 立即发送，300ms RTO 自动重传，精准窗口通告防零窗口卡顿

const std = @import("std");
const proto = @import("proto.zig");

pub const max_conns: usize = 6;
pub const max_mss: usize = 1400;
pub const tx_buf_cap: usize = 4096;

pub const flag_fin: u8 = 0x01;
pub const flag_syn: u8 = 0x02;
pub const flag_rst: u8 = 0x04;
pub const flag_psh: u8 = 0x08;
pub const flag_ack: u8 = 0x10;

pub const State = enum(u8) {
    closed,
    syn_sent,
    syn_rcvd,
    established,
    fin_wait,
};

pub const TxSegmentFn = *const fn (
    ctx: ?*anyopaque,
    dst_ip: [4]u8,
    tcp_segment: []const u8,
) void;

pub const Conn = struct {
    in_use: bool = false,
    accepted: bool = true, // 服务端新连入时为 false，被 accept() 领走后置 true
    peer_closed: bool = false,
    local_closed: bool = false,
    state: State = .closed,

    local_port: u16 = 0,
    remote_ip: [4]u8 = proto.zero_ip,
    remote_port: u16 = 0,

    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    rcv_nxt: u32 = 0,
    peer_wnd: u16 = 4096,

    last_tx_ms: u32 = 0,
    retries: u8 = 0,

    // RX 环形缓冲（由外部在 PSRAM 或测试栈中提供，容量必须为 2 的幂）
    rx_buf: []u8 = &.{},
    rx_mask: usize = 0,
    rx_head: usize = 0,
    rx_tail: usize = 0,

    // TX 未确认重传缓冲
    tx_buf: [tx_buf_cap]u8 = undefined,
    tx_len: usize = 0,

    pub fn rxAvailable(self: *const Conn) usize {
        return self.rx_head -% self.rx_tail;
    }

    pub fn rxFree(self: *const Conn) usize {
        if (self.rx_buf.len == 0) return 0;
        return self.rx_buf.len - self.rxAvailable();
    }

    fn rxPush(self: *Conn, data: []const u8) usize {
        const take = @min(data.len, self.rxFree());
        for (0..take) |i| {
            self.rx_buf[(self.rx_head +% i) & self.rx_mask] = data[i];
        }
        self.rx_head +%= take;
        return take;
    }

    pub fn rxPop(self: *Conn, dst: []u8) usize {
        const take = @min(dst.len, self.rxAvailable());
        for (0..take) |i| {
            dst[i] = self.rx_buf[(self.rx_tail +% i) & self.rx_mask];
        }
        self.rx_tail +%= take;
        return take;
    }

    fn reset(self: *Conn) void {
        self.in_use = false;
        self.accepted = true;
        self.peer_closed = false;
        self.local_closed = false;
        self.state = .closed;
        self.rx_head = 0;
        self.rx_tail = 0;
        self.tx_len = 0;
        self.retries = 0;
    }
};

pub const Engine = struct {
    conns: [max_conns]Conn = @splat(.{}),
    listen_port: u16 = 0,
    next_ephemeral: u16 = 49152,
    isn_counter: u32 = 0x1020_3040,
    local_ip: [4]u8 = proto.zero_ip,

    tx_ctx: ?*anyopaque = null,
    tx_fn: ?TxSegmentFn = null,

    pub fn attachRxBuffers(self: *Engine, pool: []u8, per_conn_cap: usize) void {
        std.debug.assert(per_conn_cap > 0 and (per_conn_cap & (per_conn_cap - 1)) == 0);
        std.debug.assert(pool.len >= max_conns * per_conn_cap);
        for (0..max_conns) |i| {
            self.conns[i].rx_buf = pool[i * per_conn_cap .. (i + 1) * per_conn_cap];
            self.conns[i].rx_mask = per_conn_cap - 1;
        }
    }

    pub fn setListenPort(self: *Engine, port: u16) void {
        self.listen_port = port;
    }

    fn allocSlot(self: *Engine) ?usize {
        for (0..max_conns) |i| {
            if (!self.conns[i].in_use) return i;
        }
        return null;
    }

    fn allocPort(self: *Engine) u16 {
        const p = self.next_ephemeral;
        self.next_ephemeral = if (p >= 65000) 49152 else p + 1;
        return p;
    }

    fn nextIsn(self: *Engine) u32 {
        self.isn_counter +%= 0x0101_0307;
        return self.isn_counter;
    }

    /// 发起客户端 TCP 连接（发送 SYN）
    pub fn connect(self: *Engine, remote_ip: [4]u8, remote_port: u16, now_ms: u32) !usize {
        const idx = self.allocSlot() orelse return error.TooManyConnections;
        const c = &self.conns[idx];
        c.reset();
        c.in_use = true;
        c.accepted = true;
        c.state = .syn_sent;
        c.local_port = self.allocPort();
        c.remote_ip = remote_ip;
        c.remote_port = remote_port;
        c.snd_una = self.nextIsn();
        c.snd_nxt = c.snd_una +% 1;
        c.last_tx_ms = now_ms;

        self.sendSegment(c, flag_syn, c.snd_una, 0, &.{}, true);
        return idx;
    }

    /// 领取一个已完成三次握手的入站服务端连接
    pub fn accept(self: *Engine, port: u16) ?usize {
        for (0..max_conns) |i| {
            const c = &self.conns[i];
            if (c.in_use and !c.accepted and c.local_port == port and c.state == .established) {
                c.accepted = true;
                return i;
            }
        }
        return null;
    }

    /// 将应用数据写入 TX 缓冲并立即发送（TCP_NODELAY）
    pub fn send(self: *Engine, idx: usize, data: []const u8, now_ms: u32) !usize {
        if (idx >= max_conns) return error.InvalidHandle;
        const c = &self.conns[idx];
        if (!c.in_use or c.state != .established or c.local_closed) return error.NotConnected;

        const space = tx_buf_cap - c.tx_len;
        if (space == 0) return 0;
        const take = @min(space, data.len);
        const start_off = c.tx_len;
        @memcpy(c.tx_buf[start_off .. start_off + take], data[0..take]);
        c.tx_len += take;

        // 立即分段发出（TCP_NODELAY），通过绝对序号追踪，兼容同步回环与并发 ACK 滑动
        var send_seq = c.snd_una +% @as(u32, @intCast(start_off));
        const end_seq = c.snd_una +% @as(u32, @intCast(c.tx_len));
        c.snd_nxt = end_seq;
        c.last_tx_ms = now_ms;
        while (send_seq != end_seq) {
            const off: usize = @intCast(send_seq -% c.snd_una);
            const rem: usize = @intCast(end_seq -% send_seq);
            const seg_len = @min(max_mss, rem);
            self.sendSegment(c, flag_ack | flag_psh, send_seq, c.rcv_nxt, c.tx_buf[off .. off + seg_len], false);
            send_seq +%= @intCast(seg_len);
        }
        return take;
    }

    /// 读取已到达的应用数据；返回 0 且 peer_closed=true 表示对端已关闭 (EOF)
    pub fn recv(self: *Engine, idx: usize, dst: []u8) !usize {
        if (idx >= max_conns) return error.InvalidHandle;
        const c = &self.conns[idx];
        if (!c.in_use) return error.NotConnected;
        const prev_free = c.rxFree();
        const got = c.rxPop(dst);
        // 若此前窗口极小，腾出空间后立即发送窗口更新 ACK
        if (got > 0 and prev_free < 2048 and c.state == .established) {
            self.sendSegment(c, flag_ack, c.snd_nxt, c.rcv_nxt, &.{}, false);
        }
        return got;
    }

    pub fn isReadable(self: *const Engine, idx: usize) bool {
        if (idx >= max_conns) return false;
        const c = &self.conns[idx];
        return !c.in_use or c.rxAvailable() > 0 or c.peer_closed or c.state == .closed;
    }

    pub fn isClosed(self: *const Engine, idx: usize) bool {
        if (idx >= max_conns) return true;
        const c = &self.conns[idx];
        return !c.in_use or c.state == .closed;
    }

    /// 主动关闭连接（发送 FIN+ACK）
    pub fn close(self: *Engine, idx: usize, now_ms: u32) void {
        if (idx >= max_conns) return;
        const c = &self.conns[idx];
        if (!c.in_use) return;

        if (c.state == .established) {
            const fin_seq = c.snd_nxt;
            c.local_closed = true;
            c.snd_nxt +%= 1;
            c.state = .fin_wait;
            c.last_tx_ms = now_ms;
            c.retries = 0;
            self.sendSegment(c, flag_fin | flag_ack, fin_seq, c.rcv_nxt, &.{}, false);
        } else {
            c.reset();
        }
    }

    /// 周期定时器（每 10~50ms 调用一次）：驱动 SYN/数据/FIN 超时重传与过期槽回收
    pub fn tick(self: *Engine, now_ms: u32) void {
        for (&self.conns) |*c| {
            if (!c.in_use) continue;
            const elapsed = now_ms -% c.last_tx_ms;

            switch (c.state) {
                .syn_sent => {
                    if (elapsed >= 400) {
                        if (c.retries >= 8) {
                            c.reset();
                        } else {
                            c.retries += 1;
                            c.last_tx_ms = now_ms;
                            self.sendSegment(c, flag_syn, c.snd_una, 0, &.{}, true);
                        }
                    }
                },
                .syn_rcvd => {
                    if (elapsed >= 400) {
                        if (c.retries >= 5) {
                            c.reset();
                        } else {
                            c.retries += 1;
                            c.last_tx_ms = now_ms;
                            self.sendSegment(c, flag_syn | flag_ack, c.snd_una, c.rcv_nxt, &.{}, true);
                        }
                    }
                },
                .established => {
                    if (c.tx_len > 0 and elapsed >= 300) {
                        if (c.retries >= 8) {
                            c.reset();
                        } else {
                            c.retries += 1;
                            c.last_tx_ms = now_ms;
                            const seg_len = @min(max_mss, c.tx_len);
                            self.sendSegment(c, flag_ack | flag_psh, c.snd_una, c.rcv_nxt, c.tx_buf[0..seg_len], false);
                        }
                    }
                },
                .fin_wait => {
                    if (elapsed >= 300) {
                        if (c.retries >= 3) {
                            c.reset();
                        } else {
                            c.retries += 1;
                            c.last_tx_ms = now_ms;
                            self.sendSegment(c, flag_fin | flag_ack, c.snd_nxt -% 1, c.rcv_nxt, &.{}, false);
                        }
                    }
                },
                .closed => c.reset(),
            }
        }
    }

    /// 处理收到的 IPv4 TCP 报文
    pub fn onSegment(self: *Engine, src_ip: [4]u8, seg: []const u8, now_ms: u32) void {
        if (seg.len < 20) return;
        const src_port = proto.readU16(seg[0..2]);
        const dst_port = proto.readU16(seg[2..4]);
        const seq = proto.readU32(seg[4..8]);
        const ack = proto.readU32(seg[8..12]);
        const hdr_len: usize = @as(usize, seg[12] >> 4) * 4;
        if (hdr_len < 20 or hdr_len > seg.len) return;
        const flags = seg[13];
        const wnd = proto.readU16(seg[14..16]);
        const payload = seg[hdr_len..];

        // 1. 查找已有匹配连接
        var match_idx: ?usize = null;
        for (0..max_conns) |i| {
            const c = &self.conns[i];
            if (c.in_use and c.local_port == dst_port and c.remote_port == src_port and std.mem.eql(u8, &c.remote_ip, &src_ip)) {
                match_idx = i;
                break;
            }
        }

        // 2. 新入站连接 (SYN -> 监听端口)
        if (match_idx == null) {
            if ((flags & flag_syn) != 0 and (flags & flag_ack) == 0 and self.listen_port != 0 and dst_port == self.listen_port) {
                const idx = self.allocSlot() orelse return;
                const c = &self.conns[idx];
                c.reset();
                c.in_use = true;
                c.accepted = false;
                c.state = .syn_rcvd;
                c.local_port = dst_port;
                c.remote_ip = src_ip;
                c.remote_port = src_port;
                c.snd_una = self.nextIsn();
                c.snd_nxt = c.snd_una +% 1;
                c.rcv_nxt = seq +% 1;
                c.peer_wnd = wnd;
                c.last_tx_ms = now_ms;
                self.sendSegment(c, flag_syn | flag_ack, c.snd_una, c.rcv_nxt, &.{}, true);
            }
            return;
        }

        const c = &self.conns[match_idx.?];
        if ((flags & flag_rst) != 0) {
            c.peer_closed = true;
            c.state = .closed;
            if (c.local_closed or c.rxAvailable() == 0) c.reset();
            return;
        }

        c.peer_wnd = wnd;

        switch (c.state) {
            .syn_sent => {
                if ((flags & (flag_syn | flag_ack)) == (flag_syn | flag_ack) and ack == c.snd_nxt) {
                    c.snd_una = ack;
                    c.rcv_nxt = seq +% 1;
                    c.state = .established;
                    c.retries = 0;
                    self.sendSegment(c, flag_ack, c.snd_nxt, c.rcv_nxt, &.{}, false);
                }
            },
            .syn_rcvd => {
                if ((flags & flag_ack) != 0 and ack == c.snd_nxt) {
                    c.snd_una = ack;
                    c.state = .established;
                    c.retries = 0;
                    // 若 ACK 捎带了首包 HTTP 请求，直接处理载荷
                    if (payload.len > 0 and seq == c.rcv_nxt) {
                        const pushed = c.rxPush(payload);
                        c.rcv_nxt +%= @intCast(pushed);
                        self.sendSegment(c, flag_ack, c.snd_nxt, c.rcv_nxt, &.{}, false);
                    }
                }
            },
            .established => {
                // 处理对端 ACK 确认，滑动 TX 缓冲
                if ((flags & flag_ack) != 0) {
                    const acked = ack -% c.snd_una;
                    if (acked > 0 and acked <= c.tx_len) {
                        const rem = c.tx_len - @as(usize, @intCast(acked));
                        if (rem > 0) {
                            std.mem.copyForwards(u8, c.tx_buf[0..rem], c.tx_buf[acked..c.tx_len]);
                        }
                        c.tx_len = rem;
                        c.snd_una = ack;
                        c.retries = 0;
                        c.last_tx_ms = now_ms;
                    }
                }

                // 处理有序数据段（支持部分重叠去重）
                var need_ack = false;
                if (payload.len > 0) {
                    const diff: i32 = @bitCast(seq -% c.rcv_nxt);
                    if (diff <= 0) {
                        const skip: usize = @intCast(-diff);
                        if (skip < payload.len) {
                            const pushed = c.rxPush(payload[skip..]);
                            c.rcv_nxt +%= @intCast(pushed);
                        }
                        need_ack = true;
                    } else {
                        // 乱序包：重发当前 rcv_nxt 的 ACK 触发快速重传
                        need_ack = true;
                    }
                }

                if ((flags & flag_fin) != 0) {
                    const fin_seq = seq +% @as(u32, @intCast(payload.len));
                    if (fin_seq == c.rcv_nxt) {
                        c.rcv_nxt +%= 1;
                        c.peer_closed = true;
                        need_ack = true;
                    }
                }

                if (need_ack) {
                    self.sendSegment(c, flag_ack, c.snd_nxt, c.rcv_nxt, &.{}, false);
                }
            },
            .fin_wait => {
                if ((flags & flag_fin) != 0) {
                    c.rcv_nxt = seq +% 1;
                    self.sendSegment(c, flag_ack, c.snd_nxt, c.rcv_nxt, &.{}, false);
                    c.reset();
                } else if ((flags & flag_ack) != 0 and ack == c.snd_nxt and c.peer_closed) {
                    c.reset();
                }
            },
            .closed => {},
        }
    }

    fn sendSegment(
        self: *Engine,
        c: *const Conn,
        flags: u8,
        seq: u32,
        ack: u32,
        payload: []const u8,
        with_mss: bool,
    ) void {
        const tx = self.tx_fn orelse return;
        const hdr_len: usize = if (with_mss) 24 else 20;
        var seg: [24 + max_mss]u8 = undefined;
        const total = hdr_len + payload.len;
        if (total > seg.len) return;

        proto.writeU16(seg[0..2], c.local_port);
        proto.writeU16(seg[2..4], c.remote_port);
        proto.writeU32(seg[4..8], seq);
        proto.writeU32(seg[8..12], ack);
        seg[12] = @as(u8, @intCast(hdr_len / 4)) << 4;
        seg[13] = flags;
        const wnd: u16 = @intCast(@min(c.rxFree(), 65535));
        proto.writeU16(seg[14..16], wnd);
        proto.writeU16(seg[16..18], 0); // checksum placeholder
        proto.writeU16(seg[18..20], 0); // urgent ptr
        if (with_mss) {
            seg[20] = 2; // MSS option
            seg[21] = 4;
            proto.writeU16(seg[22..24], @intCast(max_mss));
        }
        if (payload.len > 0) {
            @memcpy(seg[hdr_len..total], payload);
        }

        const csum = proto.transportChecksum(self.local_ip, c.remote_ip, proto.ip_proto_tcp, seg[0..total]);
        proto.writeU16(seg[16..18], csum);
        tx(self.tx_ctx, c.remote_ip, seg[0..total]);
    }
};

// ======================== 端到端回环单测 ========================

const LoopbackPair = struct {
    client: Engine = .{ .local_ip = .{ 192, 168, 1, 5 } },
    server: Engine = .{ .local_ip = .{ 192, 168, 1, 8 } },
    c_pool: [max_conns * 4096]u8 = undefined,
    s_pool: [max_conns * 4096]u8 = undefined,

    fn clientTx(ctx: ?*anyopaque, _: [4]u8, seg: []const u8) void {
        const self: *LoopbackPair = @ptrCast(@alignCast(ctx.?));
        self.server.onSegment(self.client.local_ip, seg, 100);
    }

    fn serverTx(ctx: ?*anyopaque, _: [4]u8, seg: []const u8) void {
        const self: *LoopbackPair = @ptrCast(@alignCast(ctx.?));
        self.client.onSegment(self.server.local_ip, seg, 100);
    }
};

test "TCP client/server 3-way handshake, multi-MSS transfer, and FIN close" {
    var pair = LoopbackPair{};
    pair.client.attachRxBuffers(&pair.c_pool, 4096);
    pair.server.attachRxBuffers(&pair.s_pool, 4096);
    pair.client.tx_ctx = &pair;
    pair.client.tx_fn = LoopbackPair.clientTx;
    pair.server.tx_ctx = &pair;
    pair.server.tx_fn = LoopbackPair.serverTx;
    pair.server.setListenPort(80);

    // 1. 客户端发起连接 -> 自动完成 SYN / SYN+ACK / ACK 三次握手
    const cid = try pair.client.connect(.{ 192, 168, 1, 8 }, 80, 100);
    try std.testing.expectEqual(State.established, pair.client.conns[cid].state);

    // 2. 服务端 accept 到连接
    const sid = pair.server.accept(80).?;
    try std.testing.expectEqual(State.established, pair.server.conns[sid].state);

    // 3. 客户端发送 3000 字节（自动拆为 3 个 MSS 分段）
    var req: [3000]u8 = undefined;
    for (&req, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    const sent = try pair.client.send(cid, &req, 110);
    try std.testing.expectEqual(@as(usize, 3000), sent);

    var s_rx: [3000]u8 = undefined;
    const got = try pair.server.recv(sid, &s_rx);
    try std.testing.expectEqual(@as(usize, 3000), got);
    try std.testing.expectEqualSlices(u8, &req, &s_rx);

    // 4. 服务端回包 HTTP 200
    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK";
    _ = try pair.server.send(sid, resp, 120);
    var c_rx: [64]u8 = undefined;
    const c_got = try pair.client.recv(cid, &c_rx);
    try std.testing.expectEqualStrings(resp, c_rx[0..c_got]);

    // 5. 双向优雅关闭
    pair.client.close(cid, 130);
    try std.testing.expect(pair.server.conns[sid].peer_closed);
    pair.server.close(sid, 140);
    try std.testing.expect(pair.client.isClosed(cid));
    try std.testing.expect(pair.server.isClosed(sid));
}
