//! 纯 Zig 零依赖 RFC 6762 mDNS 响应器 (`minibot.local`)
//!
//! 监听 IPv4 组播 `224.0.0.251:5353`：
//! - 收到局域网对 `minibot.local` 的 A / ANY 查询时，自动回复当前 STA IPv4 地址（支持 QU 单播/组播回复）
//! - 刚连上 Wi-Fi 时主动广播两次无故通告（Gratuitous Announcement），macOS / iOS / Windows / Linux 零延迟解析 `http://minibot.local/`

const std = @import("std");
const builtin = @import("builtin");

pub const hostname = "minibot";
pub const fqdn = "minibot.local";

// ======================== RFC 6762 纯协议编解码（可本机 `zig test` 验证） ========================

const mdns_name_wire = [_]u8{
    7, 'm', 'i', 'n', 'i', 'b', 'o', 't',
    5, 'l', 'o', 'c', 'a', 'l', 0,
};

pub const QueryMatch = struct {
    matched: bool = false,
    unicast_reply: bool = false,
};

/// 解析收到的 mDNS UDP 报文，判断是否包含针对 `minibot.local` 的 A(1) 或 ANY(255) 查询
pub fn matchQuery(pkt: []const u8) QueryMatch {
    if (pkt.len < 12) return .{};
    // QR bit (bit 7 of byte 2) must be 0 (Query)
    if ((pkt[2] & 0x80) != 0) return .{};
    const qdcount = (@as(u16, pkt[4]) << 8) | pkt[5];
    if (qdcount == 0) return .{};

    var off: usize = 12;
    var q: u16 = 0;
    while (q < qdcount and off < pkt.len) : (q += 1) {
        const name_res = matchQName(pkt, off) orelse return .{};
        off = name_res.next_off;
        if (off + 4 > pkt.len) return .{};
        const qtype = (@as(u16, pkt[off]) << 8) | pkt[off + 1];
        const qclass_raw = (@as(u16, pkt[off + 2]) << 8) | pkt[off + 3];
        off += 4;

        const qclass = qclass_raw & 0x7FFF;
        const qu = (qclass_raw & 0x8000) != 0;
        if (name_res.is_minibot_local and (qtype == 1 or qtype == 255) and (qclass == 1 or qclass == 255)) {
            return .{ .matched = true, .unicast_reply = qu };
        }
    }
    return .{};
}

const QNameResult = struct {
    next_off: usize,
    is_minibot_local: bool,
};

fn matchQName(pkt: []const u8, start_off: usize) ?QNameResult {
    var labels: [2][]const u8 = .{ "", "" };
    var label_count: usize = 0;
    var overflow = false;

    var cur = start_off;
    var next_off: ?usize = null;
    var hops: usize = 0;

    while (cur < pkt.len and hops < 16) : (hops += 1) {
        const b = pkt[cur];
        if (b == 0) {
            if (next_off == null) next_off = cur + 1;
            const ok = !overflow and label_count == 2 and
                std.ascii.eqlIgnoreCase(labels[0], hostname) and
                std.ascii.eqlIgnoreCase(labels[1], "local");
            return .{ .next_off = next_off.?, .is_minibot_local = ok };
        }
        if ((b & 0xC0) == 0xC0) {
            if (cur + 1 >= pkt.len) return null;
            if (next_off == null) next_off = cur + 2;
            const ptr = (@as(usize, b & 0x3F) << 8) | pkt[cur + 1];
            if (ptr >= pkt.len) return null;
            cur = ptr;
            continue;
        }
        if ((b & 0xC0) != 0) return null;
        const llen: usize = b;
        if (cur + 1 + llen > pkt.len) return null;
        if (label_count < 2) {
            labels[label_count] = pkt[cur + 1 .. cur + 1 + llen];
            label_count += 1;
        } else {
            overflow = true;
        }
        cur += 1 + llen;
    }
    return null;
}

/// 构造 RFC 6762 mDNS 权威 A 记录响应包 (`minibot.local -> ip`, TTL=120s, Cache-Flush=1)，总长 41 字节
pub fn buildAResponse(ip: [4]u8, out: *[41]u8) []const u8 {
    // DNS Header (12 bytes): ID=0, Flags=0x8400 (QR=1, AA=1), QD=0, AN=1, NS=0, AR=0
    out[0..12].* = .{
        0x00, 0x00,
        0x84, 0x00,
        0x00, 0x00,
        0x00, 0x01,
        0x00, 0x00,
        0x00, 0x00,
    };
    // Answer Name: \x07minibot\x05local\x00 (15 bytes)
    out[12..27].* = mdns_name_wire;
    // Type=A (1), Class=IN|CacheFlush (0x8001), TTL=120s (0x00000078), RDLength=4, RDATA=ip
    out[27..41].* = .{
        0x00,  0x01,
        0x80,  0x01,
        0x00,  0x00,
        0x00,  0x78,
        0x00,  0x04,
        ip[0], ip[1],
        ip[2], ip[3],
    };
    return out[0..41];
}

// ======================== ESP32-S3 lwIP 组播任务 ========================

const is_esp = (builtin.os.tag == .freestanding);

const AF_INET: c_int = 2;
const SOCK_DGRAM: c_int = 2;
const IPPROTO_IP: c_int = 0;
const SOL_SOCKET: c_int = 0xfff;
const SO_REUSEADDR: c_int = 0x0004;
const SO_RCVTIMEO: c_int = 0x1006;
const IP_ADD_MEMBERSHIP: c_int = 3;
const IP_MULTICAST_TTL: c_int = 5;

const Timeval = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i32 = 500_000,
};

const SockAddrIn = extern struct {
    sin_len: u8 = 16,
    sin_family: u8 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};

const IpMreq = extern struct {
    imr_multiaddr: u32,
    imr_interface: u32,
};

var announce_bursts: u8 = 0;

pub fn announce() void {
    @atomicStore(u8, &announce_bursts, 2, .release);
}

pub fn start() !void {
    if (!is_esp) return;
    const idf = @import("esp_idf");
    _ = try idf.rtos.Task.create(mdnsTask, "zig_mdns", 4096, null, 3);
    std.log.scoped(.mdns).info("纯 Zig mDNS 响应器已启动 (http://{s}/)", .{fqdn});
}

fn mdnsTask(_: ?*anyopaque) callconv(.c) void {
    if (!is_esp) return;
    const idf = @import("esp_idf");
    const wifi = @import("wifi.zig");
    const log = std.log.scoped(.mdns);

    const ext = struct {
        extern fn lwip_socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
        extern fn lwip_setsockopt(s: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
        extern fn lwip_bind(s: c_int, name: *const SockAddrIn, namelen: u32) c_int;
        extern fn lwip_recvfrom(s: c_int, mem: [*]u8, len: usize, flags: c_int, from: ?*SockAddrIn, fromlen: ?*u32) isize;
        extern fn lwip_sendto(s: c_int, data: [*]const u8, size: usize, flags: c_int, to: *const SockAddrIn, tolen: u32) isize;
        extern fn lwip_close(s: c_int) c_int;
    };

    const sock = ext.lwip_socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        log.warn("创建 mDNS UDP socket 失败", .{});
        return;
    }
    defer _ = ext.lwip_close(sock);

    const opt_one: c_int = 1;
    _ = ext.lwip_setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt_one, @sizeOf(c_int));

    const tv = Timeval{ .tv_sec = 0, .tv_usec = 500_000 };
    _ = ext.lwip_setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, @sizeOf(Timeval));

    const ttl: u8 = 255;
    _ = ext.lwip_setsockopt(sock, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, @sizeOf(u8));

    var bind_addr = SockAddrIn{ .sin_port = @byteSwap(@as(u16, 5353)), .sin_addr = 0 };
    if (ext.lwip_bind(sock, &bind_addr, @sizeOf(SockAddrIn)) < 0) {
        log.warn("绑定 mDNS :5353 失败", .{});
        return;
    }

    const mcast_addr: u32 = @bitCast([4]u8{ 224, 0, 0, 251 });
    var mcast_dest = SockAddrIn{
        .sin_port = @byteSwap(@as(u16, 5353)),
        .sin_addr = mcast_addr,
    };

    var joined_mcast = false;
    var rx_buf: [512]u8 = undefined;
    var resp_buf: [41]u8 = undefined;
    var from: SockAddrIn = .{};

    while (true) {
        const ip_opt = wifi.getIpBytes();
        if (ip_opt == null) {
            joined_mcast = false;
            idf.rtos.Task.delayMs(300);
            continue;
        }
        const ip = ip_opt.?;

        if (!joined_mcast) {
            const mreq = IpMreq{
                .imr_multiaddr = mcast_addr,
                .imr_interface = @bitCast(ip),
            };
            if (ext.lwip_setsockopt(sock, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, @sizeOf(IpMreq)) == 0) {
                joined_mcast = true;
                log.info("mDNS 已加入组播 224.0.0.251:5353 -> {s} ({d}.{d}.{d}.{d})", .{ fqdn, ip[0], ip[1], ip[2], ip[3] });
            }
        }

        // 联网后主动发送两次 RFC 6762 无故通告，让局域网主机立刻缓存 minibot.local
        const bursts = @atomicLoad(u8, &announce_bursts, .acquire);
        if (bursts > 0) {
            _ = @atomicRmw(u8, &announce_bursts, .Sub, 1, .acq_rel);
            const pkt = buildAResponse(ip, &resp_buf);
            _ = ext.lwip_sendto(sock, pkt.ptr, pkt.len, 0, &mcast_dest, @sizeOf(SockAddrIn));
            if (bursts > 1) idf.rtos.Task.delayMs(250);
        }

        var from_len: u32 = @sizeOf(SockAddrIn);
        const n = ext.lwip_recvfrom(sock, &rx_buf, rx_buf.len, 0, &from, &from_len);
        if (n < 12) continue;

        const m = matchQuery(rx_buf[0..@intCast(n)]);
        if (!m.matched) continue;

        const pkt = buildAResponse(ip, &resp_buf);
        const dest = if (m.unicast_reply) &from else &mcast_dest;
        _ = ext.lwip_sendto(sock, pkt.ptr, pkt.len, 0, dest, @sizeOf(SockAddrIn));
    }
}

// ======================== 本机单元测试 ========================

test "mdns matches minibot.local A/ANY queries case-insensitively" {
    // Standard mDNS query for "MiniBot.local" QTYPE=A(1), QCLASS=IN|QU(0x8001)
    const query_qu = [_]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        7,    'M',  'i',  'n',  'i',  'B',  'o',  't',  5,    'l',  'o',  'c',
        'a',  'l',  0,
        0x00, 0x01, // QTYPE = A
        0x80, 0x01, // QCLASS = IN + QU
    };
    const res1 = matchQuery(&query_qu);
    try std.testing.expect(res1.matched);
    try std.testing.expect(res1.unicast_reply);

    // Different host should not match
    const query_other = [_]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        5,    'o',  't',  'h',  'e',  'r',  5,    'l',  'o',  'c',  'a',  'l',
        0,    0x00, 0x01, 0x00, 0x01,
    };
    try std.testing.expect(!matchQuery(&query_other).matched);

    // Response packet (QR=1) must be ignored
    var resp_pkt: [41]u8 = undefined;
    const built = buildAResponse(.{ 192, 168, 1, 5 }, &resp_pkt);
    try std.testing.expectEqual(@as(usize, 41), built.len);
    try std.testing.expectEqualSlices(u8, &.{ 192, 168, 1, 5 }, built[37..41]);
    try std.testing.expect(!matchQuery(built).matched);
}
