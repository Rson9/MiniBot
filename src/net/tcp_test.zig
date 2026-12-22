//! 纯 Zig TCP 状态机端到端回环单测

const std = @import("std");
const tcp = @import("tcp.zig");

const LoopbackPair = struct {
    client: tcp.Engine = .{ .local_ip = .{ 192, 168, 1, 5 } },
    server: tcp.Engine = .{ .local_ip = .{ 192, 168, 1, 8 } },
    c_pool: [tcp.max_conns * 4096]u8 = undefined,
    s_pool: [tcp.max_conns * 4096]u8 = undefined,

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
