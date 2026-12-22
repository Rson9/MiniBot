//! 纯 Zig 极简网络协议基础层（Ethernet II / ARP / IPv4 / ICMP / UDP / RFC 1071 校验和）
//! 零 LwIP / esp_netif 依赖，所有包编码解码均支持本机单元测试。

const std = @import("std");

pub const eth_hdr_len: usize = 14;
pub const ipv4_hdr_len: usize = 20;
pub const udp_hdr_len: usize = 8;
pub const arp_pkt_len: usize = 28;
pub const max_frame_len: usize = 1536;

pub const eth_type_ipv4: u16 = 0x0800;
pub const eth_type_arp: u16 = 0x0806;

pub const ip_proto_icmp: u8 = 1;
pub const ip_proto_tcp: u8 = 6;
pub const ip_proto_udp: u8 = 17;

pub const broadcast_mac = [6]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
pub const zero_mac = [6]u8{ 0, 0, 0, 0, 0, 0 };
pub const zero_ip = [4]u8{ 0, 0, 0, 0 };
pub const broadcast_ip = [4]u8{ 255, 255, 255, 255 };
pub const mdns_ip = [4]u8{ 224, 0, 0, 251 };
pub const mdns_mac = [6]u8{ 0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB };

// ======================== 大端读写辅助 ========================

pub inline fn readU16(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | b[1];
}

pub inline fn readU32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}

pub inline fn writeU16(b: []u8, v: u16) void {
    b[0] = @truncate(v >> 8);
    b[1] = @truncate(v);
}

pub inline fn writeU32(b: []u8, v: u32) void {
    b[0] = @truncate(v >> 24);
    b[1] = @truncate(v >> 16);
    b[2] = @truncate(v >> 8);
    b[3] = @truncate(v);
}

// ======================== RFC 1071 Internet Checksum ========================

pub fn checksumAdd(init_sum: u32, data: []const u8) u32 {
    var sum = init_sum;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | data[i + 1];
    }
    if (i < data.len) {
        sum += @as(u32, data[i]) << 8;
    }
    return sum;
}

pub fn checksumFold(raw_sum: u32) u16 {
    var sum = raw_sum;
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return @truncate(~sum);
}

pub fn checksum(data: []const u8) u16 {
    return checksumFold(checksumAdd(0, data));
}

pub fn transportChecksum(src_ip: [4]u8, dst_ip: [4]u8, proto: u8, payload: []const u8) u16 {
    var sum: u32 = 0;
    sum = checksumAdd(sum, &src_ip);
    sum = checksumAdd(sum, &dst_ip);
    sum += @as(u32, proto);
    sum += @as(u32, @intCast(payload.len));
    sum = checksumAdd(sum, payload);
    return checksumFold(sum);
}

// ======================== IPv4 字面量解析 ========================

/// 解析点分十进制 IPv4（如 "192.168.1.8" -> .{192, 168, 1, 8}），非法返回 null
pub fn parseIp4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = @splat(0);
    var part: usize = 0;
    var val: u32 = 0;
    var digits: usize = 0;

    for (s) |c| {
        if (c == '.') {
            if (digits == 0 or part >= 3 or val > 255) return null;
            out[part] = @intCast(val);
            part += 1;
            val = 0;
            digits = 0;
        } else if (c >= '0' and c <= '9') {
            val = val * 10 + (c - '0');
            if (val > 255) return null;
            digits += 1;
        } else {
            return null;
        }
    }
    if (digits == 0 or part != 3 or val > 255) return null;
    out[3] = @intCast(val);
    return out;
}

/// 组播 IPv4 映射到 802.3 组播 MAC (01:00:5E:xx:yy:zz)
pub fn multicastMac(ip: [4]u8) [6]u8 {
    return .{ 0x01, 0x00, 0x5E, ip[1] & 0x7F, ip[2], ip[3] };
}

pub fn isSameSubnet(a: [4]u8, b: [4]u8, mask: [4]u8) bool {
    for (0..4) |i| {
        if ((a[i] & mask[i]) != (b[i] & mask[i])) return false;
    }
    return true;
}

// ======================== 报文构造 ========================

pub fn writeEthHeader(out: []u8, dst_mac: [6]u8, src_mac: [6]u8, eth_type: u16) void {
    @memcpy(out[0..6], &dst_mac);
    @memcpy(out[6..12], &src_mac);
    writeU16(out[12..14], eth_type);
}

/// 构造 ARP Request (op=1) 或 ARP Reply (op=2)，返回完整以太网帧长度 (42 字节)
pub fn buildArpFrame(
    out: []u8,
    op: u16,
    src_mac: [6]u8,
    src_ip: [4]u8,
    dst_mac: [6]u8,
    dst_ip: [4]u8,
) usize {
    const eth_dst = if (op == 1) broadcast_mac else dst_mac;
    writeEthHeader(out, eth_dst, src_mac, eth_type_arp);

    const a = out[eth_hdr_len .. eth_hdr_len + arp_pkt_len];
    writeU16(a[0..2], 1); // HTYPE = Ethernet
    writeU16(a[2..4], eth_type_ipv4); // PTYPE = IPv4
    a[4] = 6; // HLEN
    a[5] = 4; // PLEN
    writeU16(a[6..8], op);
    @memcpy(a[8..14], &src_mac);
    @memcpy(a[14..18], &src_ip);
    @memcpy(a[18..24], if (op == 1) &zero_mac else &dst_mac);
    @memcpy(a[24..28], &dst_ip);
    return eth_hdr_len + arp_pkt_len;
}

/// 写入 IPv4 头部 (20 字节，含自动校验和)
pub fn writeIpv4Header(
    out: []u8,
    id: u16,
    ttl: u8,
    proto: u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    payload_len: usize,
) void {
    const total_len: u16 = @intCast(ipv4_hdr_len + payload_len);
    out[0] = 0x45; // IPv4, IHL=5 (20B)
    out[1] = 0x00;
    writeU16(out[2..4], total_len);
    writeU16(out[4..6], id);
    writeU16(out[6..8], 0x4000); // Don't Fragment
    out[8] = ttl;
    out[9] = proto;
    out[10] = 0;
    out[11] = 0;
    @memcpy(out[12..16], &src_ip);
    @memcpy(out[16..20], &dst_ip);
    const csum = checksum(out[0..ipv4_hdr_len]);
    writeU16(out[10..12], csum);
}

/// 构造完整 UDP-over-IPv4-over-Ethernet 帧，返回帧总长度
pub fn buildUdpFrame(
    out: []u8,
    dst_mac: [6]u8,
    src_mac: [6]u8,
    ip_id: u16,
    ttl: u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    src_port: u16,
    dst_port: u16,
    payload: []const u8,
) ?usize {
    const total = eth_hdr_len + ipv4_hdr_len + udp_hdr_len + payload.len;
    if (total > out.len) return null;

    writeEthHeader(out, dst_mac, src_mac, eth_type_ipv4);
    writeIpv4Header(out[eth_hdr_len..], ip_id, ttl, ip_proto_udp, src_ip, dst_ip, udp_hdr_len + payload.len);

    const udp_off = eth_hdr_len + ipv4_hdr_len;
    const udp_len: u16 = @intCast(udp_hdr_len + payload.len);
    writeU16(out[udp_off .. udp_off + 2], src_port);
    writeU16(out[udp_off + 2 .. udp_off + 4], dst_port);
    writeU16(out[udp_off + 4 .. udp_off + 6], udp_len);
    writeU16(out[udp_off + 6 .. udp_off + 8], 0);
    @memcpy(out[udp_off + udp_hdr_len .. total], payload);

    var csum = transportChecksum(src_ip, dst_ip, ip_proto_udp, out[udp_off..total]);
    if (csum == 0) csum = 0xFFFF;
    writeU16(out[udp_off + 6 .. udp_off + 8], csum);
    return total;
}

/// 根据收到的 ICMP Echo Request (type=8) 构造 ICMP Echo Reply (type=0) 以太网帧
pub fn buildIcmpEchoReply(
    out: []u8,
    dst_mac: [6]u8,
    src_mac: [6]u8,
    ip_id: u16,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    req_icmp: []const u8,
) ?usize {
    if (req_icmp.len < 8 or req_icmp[0] != 8) return null;
    const total = eth_hdr_len + ipv4_hdr_len + req_icmp.len;
    if (total > out.len) return null;

    writeEthHeader(out, dst_mac, src_mac, eth_type_ipv4);
    writeIpv4Header(out[eth_hdr_len..], ip_id, 64, ip_proto_icmp, src_ip, dst_ip, req_icmp.len);

    const icmp_off = eth_hdr_len + ipv4_hdr_len;
    @memcpy(out[icmp_off..total], req_icmp);
    out[icmp_off] = 0; // Echo Reply
    out[icmp_off + 1] = 0;
    out[icmp_off + 2] = 0;
    out[icmp_off + 3] = 0;
    const csum = checksum(out[icmp_off..total]);
    writeU16(out[icmp_off + 2 .. icmp_off + 4], csum);
    return total;
}

// ======================== 本机单元测试 ========================

test "IPv4 parser, checksum, ARP and ICMP echo reply" {
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 8 }, parseIp4("192.168.1.8").?);
    try std.testing.expectEqual(@as(?[4]u8, null), parseIp4("api.openai.com"));
    try std.testing.expectEqual(@as(?[4]u8, null), parseIp4("256.1.1.1"));

    // RFC 1071 标准校验和自检：对含校验和的 IPv4 头再做一次校验和必须为 0
    var frame: [128]u8 = undefined;
    const n = buildUdpFrame(
        &frame,
        broadcast_mac,
        .{ 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33 },
        1,
        64,
        .{ 192, 168, 1, 5 },
        .{ 192, 168, 1, 8 },
        12345,
        8080,
        "ping",
    ).?;
    try std.testing.expectEqual(@as(usize, 14 + 20 + 8 + 4), n);
    try std.testing.expectEqual(@as(u16, 0), checksum(frame[14..34]));

    // ARP 帧长度验证
    const arp_len = buildArpFrame(&frame, 1, .{ 1, 2, 3, 4, 5, 6 }, .{ 192, 168, 1, 5 }, zero_mac, .{ 192, 168, 1, 1 });
    try std.testing.expectEqual(@as(usize, 42), arp_len);
    try std.testing.expectEqual(eth_type_arp, readU16(frame[12..14]));

    // ICMP Echo Reply 验证
    const req = [_]u8{ 8, 0, 0, 0, 0x12, 0x34, 0x00, 0x01, 'a', 'b', 'c', 'd' };
    const rlen = buildIcmpEchoReply(&frame, .{ 1, 1, 1, 1, 1, 1 }, .{ 2, 2, 2, 2, 2, 2 }, 2, .{ 192, 168, 1, 5 }, .{ 192, 168, 1, 8 }, &req).?;
    try std.testing.expectEqual(@as(u8, 0), frame[34]);
    try std.testing.expectEqual(@as(u16, 0), checksum(frame[34..rlen]));
}
