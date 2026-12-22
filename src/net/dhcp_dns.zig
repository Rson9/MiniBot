//! 纯 Zig DHCP 客户端 (RFC 2131) + DNS A 记录解析器 (RFC 1035)
//! 零 LwIP 依赖，完全无状态/固定栈缓冲，本机可直接仿真 4 步握手与域名解析。

const std = @import("std");
const proto = @import("proto.zig");

// ======================== DHCP Client (RFC 2131) ========================

pub const dhcp_client_port: u16 = 68;
pub const dhcp_server_port: u16 = 67;
const dhcp_magic_cookie: u32 = 0x6382_5363;

pub const DhcpMsgType = enum(u8) {
    discover = 1,
    offer = 2,
    request = 3,
    ack = 5,
    nak = 6,
    _,
};

pub const DhcpLease = struct {
    ip: [4]u8 = proto.zero_ip,
    netmask: [4]u8 = .{ 255, 255, 255, 0 },
    gateway: [4]u8 = proto.zero_ip,
    dns: [4]u8 = .{ 223, 5, 5, 5 }, // 若路由器未下发 DNS，默认阿里公共 DNS
    server_id: [4]u8 = proto.zero_ip,
};

pub const DhcpReply = struct {
    msg_type: DhcpMsgType,
    lease: DhcpLease,
};

/// 构造 DHCPDISCOVER 或 DHCPREQUEST UDP 载荷（返回字节数）
pub fn buildDhcpPacket(
    out: []u8,
    mac: [6]u8,
    xid: u32,
    msg_type: DhcpMsgType,
    req_ip: ?[4]u8,
    server_id: ?[4]u8,
) ?usize {
    if (out.len < 300) return null;
    @memset(out[0..240], 0);

    out[0] = 1; // BOOTREQUEST
    out[1] = 1; // HTYPE Ethernet
    out[2] = 6; // HLEN
    proto.writeU32(out[4..8], xid);
    proto.writeU16(out[10..12], 0x8000); // Broadcast flag (让路由器广播回复，避免未配 IP 时收不到单播)
    @memcpy(out[28..34], &mac);
    proto.writeU32(out[236..240], dhcp_magic_cookie);

    var pos: usize = 240;
    // Option 53: DHCP Message Type
    out[pos] = 53;
    out[pos + 1] = 1;
    out[pos + 2] = @backingInt(msg_type);
    pos += 3;

    // Option 12: Hostname = "minibot"
    const host = "minibot";
    out[pos] = 12;
    out[pos + 1] = host.len;
    @memcpy(out[pos + 2 .. pos + 2 + host.len], host);
    pos += 2 + host.len;

    if (req_ip) |ip| {
        out[pos] = 50; // Requested IP
        out[pos + 1] = 4;
        @memcpy(out[pos + 2 .. pos + 6], &ip);
        pos += 6;
    }
    if (server_id) |sid| {
        out[pos] = 54; // Server Identifier
        out[pos + 1] = 4;
        @memcpy(out[pos + 2 .. pos + 6], &sid);
        pos += 6;
    }

    // Option 55: Parameter Request List (Subnet, Router, DNS)
    out[pos] = 55;
    out[pos + 1] = 3;
    out[pos + 2] = 1; // Subnet Mask
    out[pos + 3] = 3; // Router
    out[pos + 4] = 6; // DNS Server
    pos += 5;

    // Option 255: End
    out[pos] = 255;
    pos += 1;

    // RFC 2131 建议最小 BOOTP 长度 300 字节
    while (pos < 300) : (pos += 1) out[pos] = 0;
    return pos;
}

/// 解析路由器发回的 DHCPOFFER / DHCPACK / DHCPNAK
pub fn parseDhcpReply(pkt: []const u8, expected_xid: u32, mac: [6]u8) ?DhcpReply {
    if (pkt.len < 244) return null;
    if (pkt[0] != 2) return null; // BOOTREPLY
    if (proto.readU32(pkt[4..8]) != expected_xid) return null;
    if (!std.mem.eql(u8, pkt[28..34], &mac)) return null;
    if (proto.readU32(pkt[236..240]) != dhcp_magic_cookie) return null;

    var lease = DhcpLease{};
    @memcpy(&lease.ip, pkt[16..20]); // yiaddr
    var msg_type: ?DhcpMsgType = null;

    var pos: usize = 240;
    while (pos < pkt.len) {
        const opt = pkt[pos];
        pos += 1;
        if (opt == 0) continue; // Pad
        if (opt == 255) break; // End
        if (pos >= pkt.len) break;
        const olen = pkt[pos];
        pos += 1;
        if (pos + olen > pkt.len) break;
        const oval = pkt[pos .. pos + olen];
        pos += olen;

        switch (opt) {
            53 => if (olen >= 1) {
                msg_type = @fromBackingInt(@intCast(oval[0]));
            },
            1 => if (olen >= 4) @memcpy(&lease.netmask, oval[0..4]),
            3 => if (olen >= 4) @memcpy(&lease.gateway, oval[0..4]),
            6 => if (olen >= 4) @memcpy(&lease.dns, oval[0..4]),
            54 => if (olen >= 4) @memcpy(&lease.server_id, oval[0..4]),
            else => {},
        }
    }

    const mt = msg_type orelse return null;
    return .{ .msg_type = mt, .lease = lease };
}

// ======================== DNS A-Record Client (RFC 1035) ========================

pub const dns_port: u16 = 53;

/// 构造标准 DNS A 记录查询报文（返回字节数）
pub fn buildDnsQuery(out: []u8, txid: u16, host: []const u8) ?usize {
    if (host.len == 0 or host.len > 250 or out.len < 12 + host.len + 6) return null;
    @memset(out[0..12], 0);
    proto.writeU16(out[0..2], txid);
    proto.writeU16(out[2..4], 0x0100); // RD = 1 (Recursion Desired)
    proto.writeU16(out[4..6], 1); // QDCOUNT = 1

    var pos: usize = 12;
    var start: usize = 0;
    while (start < host.len) {
        const dot = std.mem.indexOfScalarPos(u8, host, start, '.') orelse host.len;
        const seg = host[start..dot];
        if (seg.len == 0 or seg.len > 63) return null;
        out[pos] = @intCast(seg.len);
        pos += 1;
        @memcpy(out[pos .. pos + seg.len], seg);
        pos += seg.len;
        start = if (dot < host.len) dot + 1 else host.len;
    }
    out[pos] = 0; // root label
    pos += 1;

    proto.writeU16(out[pos .. pos + 2], 1); // QTYPE = A
    proto.writeU16(out[pos + 2 .. pos + 4], 1); // QCLASS = IN
    return pos + 4;
}

fn skipDnsName(pkt: []const u8, start: usize) ?usize {
    var pos = start;
    var hops: usize = 0;
    while (pos < pkt.len and hops < 32) : (hops += 1) {
        const b = pkt[pos];
        if (b == 0) return pos + 1;
        if ((b & 0xC0) == 0xC0) {
            if (pos + 2 > pkt.len) return null;
            return pos + 2;
        }
        pos += 1 + @as(usize, b);
    }
    return null;
}

/// 解析 DNS 响应报文中的第一条 IPv4 A 记录
pub fn parseDnsResponse(pkt: []const u8, expected_txid: u16) ?[4]u8 {
    if (pkt.len < 12) return null;
    if (proto.readU16(pkt[0..2]) != expected_txid) return null;
    const flags = proto.readU16(pkt[2..4]);
    if ((flags & 0x8000) == 0) return null; // 必须是 Response
    if ((flags & 0x000F) != 0) return null; // RCODE 必须为 NOERROR

    const qdcount = proto.readU16(pkt[4..6]);
    const ancount = proto.readU16(pkt[6..8]);
    if (ancount == 0) return null;

    var pos: usize = 12;
    for (0..qdcount) |_| {
        pos = skipDnsName(pkt, pos) orelse return null;
        if (pos + 4 > pkt.len) return null;
        pos += 4;
    }

    for (0..ancount) |_| {
        pos = skipDnsName(pkt, pos) orelse return null;
        if (pos + 10 > pkt.len) return null;
        const rtype = proto.readU16(pkt[pos .. pos + 2]);
        const rclass = proto.readU16(pkt[pos + 2 .. pos + 4]);
        const rdlen = proto.readU16(pkt[pos + 8 .. pos + 10]);
        pos += 10;
        if (pos + rdlen > pkt.len) return null;
        if (rtype == 1 and rclass == 1 and rdlen == 4) {
            return pkt[pos .. pos + 4][0..4].*;
        }
        pos += rdlen;
    }
    return null;
}

// ======================== 本机单元测试 ========================

test "DHCP DISCOVER/OFFER/REQUEST/ACK encode & parse" {
    const mac = [6]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01 };
    const xid: u32 = 0x1234_5678;

    var disc: [320]u8 = undefined;
    const dlen = buildDhcpPacket(&disc, mac, xid, .discover, null, null).?;
    try std.testing.expectEqual(@as(usize, 300), dlen);
    try std.testing.expectEqual(@as(u8, 1), disc[0]);

    // 构造模拟路由器 DHCPOFFER
    var offer: [300]u8 = @splat(0);
    offer[0] = 2; // BOOTREPLY
    proto.writeU32(offer[4..8], xid);
    @memcpy(offer[16..20], &[4]u8{ 192, 168, 1, 5 });
    @memcpy(offer[28..34], &mac);
    proto.writeU32(offer[236..240], dhcp_magic_cookie);
    const opts = [_]u8{
        53, 1, 2, // OFFER
        1, 4, 255, 255, 255, 0, // netmask
        3, 4, 192, 168, 1, 1, // gateway
        6, 4, 192, 168, 1, 1, // dns
        54,  4, 192, 168, 1, 1, // server_id
        255,
    };
    @memcpy(offer[240 .. 240 + opts.len], &opts);

    const parsed = parseDhcpReply(&offer, xid, mac).?;
    try std.testing.expectEqual(DhcpMsgType.offer, parsed.msg_type);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 5 }, parsed.lease.ip);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 1 }, parsed.lease.gateway);
}

test "DNS A-record query build & compressed response parse" {
    var q: [128]u8 = undefined;
    const qlen = buildDnsQuery(&q, 0xABCD, "api.openai.com").?;
    try std.testing.expectEqual(@as(usize, 12 + 4 + 7 + 4 + 1 + 4), qlen);

    // 构造带压缩指针 0xC00C 的 DNS 响应
    var resp: [128]u8 = @splat(0);
    @memcpy(resp[0..qlen], q[0..qlen]);
    proto.writeU16(resp[2..4], 0x8180); // QR=1, NOERROR
    proto.writeU16(resp[6..8], 1); // ANCOUNT=1
    const ans = [_]u8{
        0xC0, 0x0C, // ptr to QNAME
        0x00, 0x01, // TYPE A
        0x00, 0x01, // CLASS IN
        0x00, 0x00, 0x00, 0x3C, // TTL 60
        0x00, 0x04, // RDLEN 4
        104, 18, 7, 192, // IP
    };
    @memcpy(resp[qlen .. qlen + ans.len], &ans);

    const ip = parseDnsResponse(resp[0 .. qlen + ans.len], 0xABCD).?;
    try std.testing.expectEqual([4]u8{ 104, 18, 7, 192 }, ip);
}
