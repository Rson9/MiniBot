//! 纯 Zig TCP 状态机端到端回环单测

const std = @import("std");
const tcp = @import("tcp.zig");
const tcp_ooo = @import("tcp_ooo.zig");

const LoopbackPair = struct {
    client: tcp.Engine = .{ .local_ip = .{ 192, 168, 1, 5 } },
    server: tcp.Engine = .{ .local_ip = .{ 192, 168, 1, 8 } },
    c_pool: [tcp.max_conns * 4096]u8 = undefined,
    s_pool: [tcp.max_conns * 4096]u8 = undefined,
    s_ooo: [tcp.max_conns * tcp_ooo.bytes_per_conn]u8 = undefined,

    // 乱序注入开关：暂存第 1 个数据段，等第 2 个数据段先到达后再补发
    reorder_hold: bool = false,
    held_len: usize = 0,
    held_seg: [1500]u8 = undefined,

    fn clientTx(ctx: ?*anyopaque, _: [4]u8, seg: []const u8) void {
        const self: *LoopbackPair = @ptrCast(@alignCast(ctx.?));
        const hdr_len: usize = @as(usize, seg[12] >> 4) * 4;
        if (self.reorder_hold and seg.len > hdr_len and self.held_len == 0) {
            @memcpy(self.held_seg[0..seg.len], seg);
            self.held_len = seg.len;
            return;
        }
        _ = self.server.onSegment(self.client.local_ip, seg, 100);
        if (self.reorder_hold and self.held_len > 0) {
            const hlen = self.held_len;
            self.held_len = 0;
            self.reorder_hold = false;
            _ = self.server.onSegment(self.client.local_ip, self.held_seg[0..hlen], 101);
        }
    }

    fn serverTx(ctx: ?*anyopaque, _: [4]u8, seg: []const u8) void {
        const self: *LoopbackPair = @ptrCast(@alignCast(ctx.?));
        _ = self.client.onSegment(self.server.local_ip, seg, 100);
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

    const cid = try pair.client.connect(.{ 192, 168, 1, 8 }, 80, 100);
    try std.testing.expectEqual(tcp.State.established, pair.client.conns[cid].state);

    const sid = pair.server.accept(80).?;
    try std.testing.expectEqual(tcp.State.established, pair.server.conns[sid].state);

    var req: [3000]u8 = undefined;
    for (&req, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    const sent = try pair.client.send(cid, &req, 110);
    try std.testing.expectEqual(@as(usize, 3000), sent);

    var s_rx: [3000]u8 = undefined;
    const got = try pair.server.recv(sid, &s_rx);
    try std.testing.expectEqual(@as(usize, 3000), got);
    try std.testing.expectEqualSlices(u8, &req, &s_rx);

    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK";
    _ = try pair.server.send(sid, resp, 120);
    var c_rx: [64]u8 = undefined;
    const c_got = try pair.client.recv(cid, &c_rx);
    try std.testing.expectEqualStrings(resp, c_rx[0..c_got]);

    pair.client.close(cid, 130);
    try std.testing.expect(pair.server.conns[sid].peer_closed);
    pair.server.close(sid, 140);
    try std.testing.expect(pair.client.isClosed(cid));
    try std.testing.expect(pair.server.isClosed(sid));
}

test "TCP out-of-order segment reassembly delivers full stream without retransmit" {
    var pair = LoopbackPair{};
    pair.client.attachRxBuffers(&pair.c_pool, 4096);
    pair.server.attachRxBuffers(&pair.s_pool, 4096);
    pair.server.attachOooBuffers(&pair.s_ooo);
    pair.client.tx_ctx = &pair;
    pair.client.tx_fn = LoopbackPair.clientTx;
    pair.server.tx_ctx = &pair;
    pair.server.tx_fn = LoopbackPair.serverTx;
    pair.server.setListenPort(80);

    const cid = try pair.client.connect(.{ 192, 168, 1, 8 }, 80, 100);
    const sid = pair.server.accept(80).?;

    // 发送 2400B（拆成 1400B + 1000B 两段），人为颠倒第 1 段和第 2 段的到达顺序
    pair.reorder_hold = true;
    var payload: [2400]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i * 13 + 5);
    _ = try pair.client.send(cid, &payload, 110);

    var rx: [2400]u8 = undefined;
    const got = try pair.server.recv(sid, &rx);
    try std.testing.expectEqual(@as(usize, 2400), got);
    try std.testing.expectEqualSlices(u8, &payload, &rx);
}
