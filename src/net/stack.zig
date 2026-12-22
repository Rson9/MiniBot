//! 纯 Zig 极简网络协议栈总控（Ethernet II + ARP + IPv4 + ICMP + UDP + DHCP + DNS + mDNS + TCP）
//! 直连 ESP-IDF Wi-Fi L2 原始帧接口 (esp_wifi_internal_reg_rxcb / esp_wifi_internal_tx)，
//! 彻底绕过并剥离 liblwip.a 与 libesp_netif.a！

const std = @import("std");
const builtin = @import("builtin");
const proto = @import("proto.zig");
const dhcp_dns = @import("dhcp_dns.zig");
const tcp = @import("tcp.zig");
const mdns = @import("../mdns.zig");

const is_esp = builtin.os.tag == .freestanding;
const idf = if (is_esp) @import("esp_idf") else struct {};
const log = std.log.scoped(.net);

// ======================== ESP-IDF Wi-Fi L2 原始帧 C ABI ========================

const wifi_if_sta: c_int = 0;

const WifiRxCb = *const fn (buffer: ?*anyopaque, len: u16, eb: ?*anyopaque) callconv(.c) c_int;

const esp_l2 = if (is_esp) struct {
    extern fn esp_wifi_internal_reg_rxcb(ifx: c_int, cb: ?WifiRxCb) c_int;
    extern fn esp_wifi_internal_free_rx_buffer(eb: ?*anyopaque) void;
    extern fn esp_wifi_internal_tx(ifx: c_int, buffer: *anyopaque, len: u16) c_int;
    extern fn esp_wifi_internal_set_sta_ip() c_int;
    extern fn esp_timer_get_time() i64;
    extern fn esp_fill_random(buf: [*]u8, len: usize) void;
} else struct {};

fn nowMs() u32 {
    if (!is_esp) return 0;
    const us = esp_l2.esp_timer_get_time();
    return @truncate(@as(u64, @intCast(@max(0, us))) / 1000);
}

fn randU32() u32 {
    if (!is_esp) return 0x1234_5678;
    var v: u32 = 0;
    esp_l2.esp_fill_random(@ptrCast(&v), 4);
    return v;
}

// ======================== 跨任务轻量原子锁 ========================

var g_lock: u32 = 0;

inline fn lock() void {
    while (@cmpxchgWeak(u32, &g_lock, 0, 1, .acquire, .monotonic) != null) {
        if (is_esp) idf.rtos.Task.delayMs(1);
    }
}

inline fn unlock() void {
    @atomicStore(u32, &g_lock, 0, .release);
}

// ======================== L2 RX 环形队列 (Wi-Fi ISR/Task -> zig_net) ========================

const rx_ring_cap: usize = 16; // 16 × 1536B = 24 KB (位于 PSRAM)
const rx_ring_mask: usize = rx_ring_cap - 1;

const RxSlot = struct {
    len: u16 = 0,
    data: [proto.max_frame_len]u8 = undefined,
};

var g_rx_ring: ?[]RxSlot = null;
var g_rx_w: usize = 0;
var g_rx_r: usize = 0;

/// Wi-Fi 底层每收到一帧 802.3 以太网帧即回调此处：零分配拷贝进无锁环并立即释放 eb
fn wifiRxCallback(buffer: ?*anyopaque, len: u16, eb: ?*anyopaque) callconv(.c) c_int {
    defer if (is_esp and eb != null) esp_l2.esp_wifi_internal_free_rx_buffer(eb);
    const ptr = buffer orelse return 0;
    const ring = g_rx_ring orelse return 0;
    if (len < proto.eth_hdr_len or len > proto.max_frame_len) return 0;

    const w = @atomicLoad(usize, &g_rx_w, .monotonic);
    const r = @atomicLoad(usize, &g_rx_r, .acquire);
    if ((w -% r) < rx_ring_cap) {
        const slot = &ring[w & rx_ring_mask];
        const src: [*]const u8 = @ptrCast(ptr);
        @memcpy(slot.data[0..len], src[0..len]);
        slot.len = len;
        @atomicStore(usize, &g_rx_w, w +% 1, .release);
    }
    return 0;
}

fn sendRawFrame(frame: []const u8) void {
    if (!is_esp or frame.len == 0 or frame.len > proto.max_frame_len) return;
    var tmp: [proto.max_frame_len]u8 = undefined;
    @memcpy(tmp[0..frame.len], frame);
    _ = esp_l2.esp_wifi_internal_tx(wifi_if_sta, &tmp, @intCast(frame.len));
}

// ======================== ARP 缓存表 (8 槽) ========================

const ArpEntry = struct {
    valid: bool = false,
    ip: [4]u8 = proto.zero_ip,
    mac: [6]u8 = proto.zero_mac,
};

var g_arp: [8]ArpEntry = @splat(.{});
var g_arp_next: usize = 0;

fn arpPut(ip: [4]u8, mac: [6]u8) void {
    if (std.mem.eql(u8, &ip, &proto.zero_ip)) return;
    for (&g_arp) |*e| {
        if (e.valid and std.mem.eql(u8, &e.ip, &ip)) {
            e.mac = mac;
            return;
        }
    }
    g_arp[g_arp_next] = .{ .valid = true, .ip = ip, .mac = mac };
    g_arp_next = (g_arp_next + 1) % g_arp.len;
}

fn arpLookup(ip: [4]u8) ?[6]u8 {
    for (&g_arp) |*e| {
        if (e.valid and std.mem.eql(u8, &e.ip, &ip)) return e.mac;
    }
    return null;
}

// ======================== 协议栈全局状态 ========================

const DhcpState = enum(u8) { idle, selecting, requesting, bound };

var g_started: bool = false;
var g_link_up: bool = false;
var g_mac: [6]u8 = proto.zero_mac;
var g_lease: dhcp_dns.DhcpLease = .{};
var g_dhcp_state: DhcpState = .idle;
var g_dhcp_xid: u32 = 0;
var g_dhcp_last_ms: u32 = 0;
var g_ip_id: u16 = 1;
var g_got_ip_cb: ?*const fn (ip: [4]u8) void = null;

// DNS 单次并发解析状态
var g_dns_pending: bool = false;
var g_dns_done: bool = false;
var g_dns_txid: u16 = 0;
var g_dns_result: [4]u8 = proto.zero_ip;

// TCP 引擎（6 槽 × 32KB RX 缓冲，位于 PSRAM）
const tcp_rx_per_conn: usize = 32768;
var g_tcp: tcp.Engine = .{};

fn nextIpId() u16 {
    g_ip_id +%= 1;
    return g_ip_id;
}

fn nextHopIp(dst_ip: [4]u8) [4]u8 {
    if (proto.isSameSubnet(dst_ip, g_lease.ip, g_lease.netmask)) return dst_ip;
    return g_lease.gateway;
}

fn sendArpRequest(target_ip: [4]u8) void {
    var frame: [64]u8 = undefined;
    const n = proto.buildArpFrame(&frame, 1, g_mac, g_lease.ip, proto.zero_mac, target_ip);
    sendRawFrame(frame[0..n]);
}

/// 供 tcp.Engine 回调：封装 IPv4 + Ethernet 并发送 TCP 段（若目标 MAC 未解析则先发 ARP）
fn tcpTxCallback(_: ?*anyopaque, dst_ip: [4]u8, seg: []const u8) void {
    if (!g_link_up or g_dhcp_state != .bound) return;
    const hop = nextHopIp(dst_ip);
    const dst_mac = arpLookup(hop) orelse {
        sendArpRequest(hop);
        return;
    };

    var frame: [proto.max_frame_len]u8 = undefined;
    const total = proto.eth_hdr_len + proto.ipv4_hdr_len + seg.len;
    if (total > frame.len) return;

    proto.writeEthHeader(&frame, dst_mac, g_mac, proto.eth_type_ipv4);
    proto.writeIpv4Header(frame[proto.eth_hdr_len..], nextIpId(), 64, proto.ip_proto_tcp, g_lease.ip, dst_ip, seg.len);
    @memcpy(frame[proto.eth_hdr_len + proto.ipv4_hdr_len .. total], seg);
    sendRawFrame(frame[0..total]);
}

fn sendUdp(dst_ip: [4]u8, src_port: u16, dst_port: u16, payload: []const u8, ttl: u8) void {
    const dst_mac: [6]u8 = if (std.mem.eql(u8, &dst_ip, &proto.broadcast_ip))
        proto.broadcast_mac
    else if ((dst_ip[0] & 0xF0) == 0xE0)
        proto.multicastMac(dst_ip)
    else blk: {
        const hop = nextHopIp(dst_ip);
        break :blk arpLookup(hop) orelse {
            sendArpRequest(hop);
            return;
        };
    };

    const src_ip = if (g_dhcp_state == .bound) g_lease.ip else proto.zero_ip;
    var frame: [proto.max_frame_len]u8 = undefined;
    if (proto.buildUdpFrame(&frame, dst_mac, g_mac, nextIpId(), ttl, src_ip, dst_ip, src_port, dst_port, payload)) |n| {
        sendRawFrame(frame[0..n]);
    }
}

// ======================== 公共生命周期 API ========================

pub fn init(mac: [6]u8, got_ip_cb: *const fn (ip: [4]u8) void) !void {
    if (g_started) return;
    g_mac = mac;
    g_got_ip_cb = got_ip_cb;

    if (is_esp) {
        var psram = idf.heap.HeapCapsAllocator.init(.{ .spiram = true, .@"8bit" = true });
        const alloc = psram.allocator();
        g_rx_ring = try alloc.alloc(RxSlot, rx_ring_cap);
        const tcp_pool = try alloc.alloc(u8, tcp.max_conns * tcp_rx_per_conn);
        g_tcp.attachRxBuffers(tcp_pool, tcp_rx_per_conn);
        g_tcp.tx_fn = tcpTxCallback;

        _ = esp_l2.esp_wifi_internal_reg_rxcb(wifi_if_sta, wifiRxCallback);
        _ = try idf.rtos.Task.createPinnedToCore(netTask, "zig_net", 8192, null, 4, 0);
    }
    g_started = true;
    log.info("纯 Zig TCP/IP 协议栈就绪 (MAC={x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2})", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
    });
}

/// Wi-Fi 关联成功时由 wifi.zig 调用：立即启动纯 Zig DHCP 申请 IP
pub fn onLinkUp() void {
    lock();
    defer unlock();
    g_link_up = true;
    g_lease = .{};
    g_arp = @splat(.{});
    g_dhcp_state = .selecting;
    g_dhcp_xid = randU32();
    g_dhcp_last_ms = 0; // 触发 netTask 立即发送首包 DHCPDISCOVER
}

/// Wi-Fi 断开时调用
pub fn onLinkDown() void {
    lock();
    defer unlock();
    g_link_up = false;
    g_dhcp_state = .idle;
    g_lease = .{};
    g_tcp.local_ip = proto.zero_ip;
    for (0..tcp.max_conns) |i| g_tcp.close(i, nowMs());
}

pub fn isBound() bool {
    return @atomicLoad(DhcpState, &g_dhcp_state, .acquire) == .bound;
}

pub fn getIp() ?[4]u8 {
    if (!isBound()) return null;
    return g_lease.ip;
}

/// 主动广播 2 次 mDNS minibot.local 免费通告
pub fn sendMdnsAnnounce() void {
    if (!isBound()) return;
    var pkt: [64]u8 = undefined;
    const n = mdns.buildResponse(&pkt, 0, g_lease.ip);
    sendUdp(proto.mdns_ip, mdns.mdns_port, mdns.mdns_port, pkt[0..n], 255);
}

// ======================== DNS 解析 API ========================

pub fn resolve(host: []const u8, timeout_ms: u32) ![4]u8 {
    if (proto.parseIp4(host)) |ip| return ip;
    if (!isBound()) return error.NotConnected;

    const txid: u16 = @truncate(randU32());
    var qbuf: [300]u8 = undefined;
    const qlen = dhcp_dns.buildDnsQuery(&qbuf, txid, host) orelse return error.InvalidHost;

    lock();
    g_dns_txid = txid;
    g_dns_done = false;
    g_dns_pending = true;
    sendUdp(g_lease.dns, 53000 +% (txid & 0x0FFF), dhcp_dns.dns_port, qbuf[0..qlen], 64);
    unlock();

    var waited: u32 = 0;
    while (waited < timeout_ms) {
        if (@atomicLoad(bool, &g_dns_done, .acquire)) {
            g_dns_pending = false;
            return g_dns_result;
        }
        if (waited > 0 and (waited % 600) == 0) {
            lock();
            sendUdp(g_lease.dns, 53000 +% (txid & 0x0FFF), dhcp_dns.dns_port, qbuf[0..qlen], 64);
            unlock();
        }
        if (is_esp) idf.rtos.Task.delayMs(10);
        waited += 10;
    }
    g_dns_pending = false;
    return error.DnsTimeout;
}

// ======================== TCP 客户端 / 服务端 API ========================

pub fn tcpListen(port: u16) void {
    lock();
    defer unlock();
    g_tcp.setListenPort(port);
}

pub fn tcpAccept(port: u16, timeout_ms: u32) ?usize {
    var waited: u32 = 0;
    while (true) {
        lock();
        const maybe = g_tcp.accept(port);
        unlock();
        if (maybe) |h| return h;
        if (waited >= timeout_ms) return null;
        if (is_esp) idf.rtos.Task.delayMs(10);
        waited += 10;
    }
}

pub fn tcpConnect(dst_ip: [4]u8, dst_port: u16, timeout_ms: u32) !usize {
    if (!isBound()) return error.NotConnected;

    // 预解析下一跳 MAC（避免首包 SYN 因 ARP 未就绪丢失等待 400ms）
    const hop = nextHopIp(dst_ip);
    if (arpLookup(hop) == null) {
        var arp_wait: u32 = 0;
        while (arp_wait < 1200) : (arp_wait += 20) {
            if ((arp_wait % 200) == 0) sendArpRequest(hop);
            if (arpLookup(hop) != null) break;
            if (is_esp) idf.rtos.Task.delayMs(20);
        }
    }

    lock();
    const h = g_tcp.connect(dst_ip, dst_port, nowMs()) catch |err| {
        unlock();
        return err;
    };
    unlock();

    var waited: u32 = 0;
    while (waited < timeout_ms) : (waited += 10) {
        lock();
        const st = g_tcp.conns[h].state;
        unlock();
        if (st == .established) return h;
        if (st == .closed) return error.ConnectFailed;
        if (is_esp) idf.rtos.Task.delayMs(10);
    }
    tcpClose(h);
    return error.ConnectTimeout;
}

pub fn tcpPollRead(h: usize, wait_ms: u32) !bool {
    var waited: u32 = 0;
    while (true) {
        lock();
        const ready = g_tcp.isReadable(h);
        unlock();
        if (ready) return true;
        if (waited >= wait_ms) return false;
        const step: u32 = @min(@as(u32, 2), wait_ms - waited);
        if (is_esp) idf.rtos.Task.delayMs(step);
        waited += step;
    }
}

pub fn tcpRecv(h: usize, dst: []u8, timeout_ms: u32) !usize {
    var waited: u32 = 0;
    while (true) {
        lock();
        const got = g_tcp.recv(h, dst) catch |err| {
            unlock();
            return err;
        };
        const eof = g_tcp.conns[h].peer_closed or g_tcp.isClosed(h);
        unlock();

        if (got > 0) return got;
        if (eof) return 0;
        if (waited >= timeout_ms) return error.Timeout;
        const step: u32 = @min(@as(u32, 2), timeout_ms - waited);
        if (is_esp) idf.rtos.Task.delayMs(step);
        waited += step;
    }
}

pub fn tcpSendAll(h: usize, data: []const u8, timeout_ms: u32) !void {
    var sent: usize = 0;
    var waited: u32 = 0;
    while (sent < data.len) {
        lock();
        const n = g_tcp.send(h, data[sent..], nowMs()) catch |err| {
            unlock();
            return err;
        };
        unlock();
        if (n > 0) {
            sent += n;
            waited = 0;
        } else {
            if (waited >= timeout_ms) return error.Timeout;
            if (is_esp) idf.rtos.Task.delayMs(5);
            waited += 5;
        }
    }
}

pub fn tcpClose(h: usize) void {
    lock();
    defer unlock();
    g_tcp.close(h, nowMs());
}

// ======================== 协议栈主循环与收包分发 ========================

fn netTask(_: ?*anyopaque) callconv(.c) void {
    var last_tick_ms: u32 = 0;

    while (true) {
        var processed: usize = 0;
        if (g_rx_ring) |ring| {
            while (processed < 32) : (processed += 1) {
                const r = @atomicLoad(usize, &g_rx_r, .monotonic);
                const w = @atomicLoad(usize, &g_rx_w, .acquire);
                if (r == w) break;

                const slot = &ring[r & rx_ring_mask];
                const frame = slot.data[0..slot.len];

                lock();
                handleRxFrame(frame, nowMs());
                unlock();

                @atomicStore(usize, &g_rx_r, r +% 1, .release);
            }
        }

        const now = nowMs();
        if (now -% last_tick_ms >= 20) {
            last_tick_ms = now;
            lock();
            tickDhcp(now);
            g_tcp.tick(now);
            unlock();
        }

        if (processed == 0 and is_esp) {
            idf.rtos.Task.delayMs(2);
        }
    }
}

fn tickDhcp(now: u32) void {
    if (!g_link_up) return;
    if (g_dhcp_state == .selecting) {
        if (g_dhcp_last_ms == 0 or (now -% g_dhcp_last_ms) >= 1500) {
            g_dhcp_last_ms = now;
            var pkt: [320]u8 = undefined;
            if (dhcp_dns.buildDhcpPacket(&pkt, g_mac, g_dhcp_xid, .discover, null, null)) |n| {
                sendUdp(proto.broadcast_ip, dhcp_dns.dhcp_client_port, dhcp_dns.dhcp_server_port, pkt[0..n], 64);
            }
        }
    } else if (g_dhcp_state == .requesting) {
        if ((now -% g_dhcp_last_ms) >= 1500) {
            g_dhcp_last_ms = now;
            var pkt: [320]u8 = undefined;
            if (dhcp_dns.buildDhcpPacket(&pkt, g_mac, g_dhcp_xid, .request, g_lease.ip, g_lease.server_id)) |n| {
                sendUdp(proto.broadcast_ip, dhcp_dns.dhcp_client_port, dhcp_dns.dhcp_server_port, pkt[0..n], 64);
            }
        }
    }
}

fn handleRxFrame(frame: []const u8, now: u32) void {
    if (frame.len < proto.eth_hdr_len) return;
    const src_mac = frame[6..12][0..6].*;
    const eth_type = proto.readU16(frame[12..14]);
    const payload = frame[proto.eth_hdr_len..];

    if (eth_type == proto.eth_type_arp) {
        handleArp(payload);
    } else if (eth_type == proto.eth_type_ipv4) {
        handleIpv4(src_mac, payload, now);
    }
}

fn handleArp(pkt: []const u8) void {
    if (pkt.len < proto.arp_pkt_len) return;
    const op = proto.readU16(pkt[6..8]);
    const sender_mac = pkt[8..14][0..6].*;
    const sender_ip = pkt[14..18][0..4].*;
    const target_ip = pkt[24..28][0..4].*;

    arpPut(sender_ip, sender_mac);

    if (op == 1 and g_dhcp_state == .bound and std.mem.eql(u8, &target_ip, &g_lease.ip)) {
        var reply: [64]u8 = undefined;
        const n = proto.buildArpFrame(&reply, 2, g_mac, g_lease.ip, sender_mac, sender_ip);
        sendRawFrame(reply[0..n]);
    }
}

fn handleIpv4(src_mac: [6]u8, pkt: []const u8, now: u32) void {
    if (pkt.len < proto.ipv4_hdr_len) return;
    const ihl: usize = @as(usize, pkt[0] & 0x0F) * 4;
    if (ihl < 20 or ihl > pkt.len) return;
    const total_len: usize = proto.readU16(pkt[2..4]);
    if (total_len < ihl or total_len > pkt.len) return;

    const ip_proto = pkt[9];
    const src_ip = pkt[12..16][0..4].*;
    const dst_ip = pkt[16..20][0..4].*;
    const body = pkt[ihl..total_len];

    // 顺手学习局域网同网段源 MAC，省掉后续 ARP
    if (g_dhcp_state == .bound and proto.isSameSubnet(src_ip, g_lease.ip, g_lease.netmask)) {
        arpPut(src_ip, src_mac);
    }

    switch (ip_proto) {
        proto.ip_proto_icmp => {
            if (g_dhcp_state == .bound and std.mem.eql(u8, &dst_ip, &g_lease.ip)) {
                var reply: [proto.max_frame_len]u8 = undefined;
                if (proto.buildIcmpEchoReply(&reply, src_mac, g_mac, nextIpId(), g_lease.ip, src_ip, body)) |n| {
                    sendRawFrame(reply[0..n]);
                }
            }
        },
        proto.ip_proto_udp => handleUdp(src_ip, dst_ip, body, now),
        proto.ip_proto_tcp => {
            if (g_dhcp_state == .bound and std.mem.eql(u8, &dst_ip, &g_lease.ip)) {
                g_tcp.onSegment(src_ip, body, now);
            }
        },
        else => {},
    }
}

fn handleUdp(src_ip: [4]u8, dst_ip: [4]u8, pkt: []const u8, now: u32) void {
    if (pkt.len < proto.udp_hdr_len) return;
    const src_port = proto.readU16(pkt[0..2]);
    const dst_port = proto.readU16(pkt[2..4]);
    const ulen: usize = proto.readU16(pkt[4..6]);
    if (ulen < proto.udp_hdr_len or ulen > pkt.len) return;
    const payload = pkt[proto.udp_hdr_len..ulen];

    // 1. DHCP 客户端响应 (port 68)
    if (dst_port == dhcp_dns.dhcp_client_port and (g_dhcp_state == .selecting or g_dhcp_state == .requesting)) {
        if (dhcp_dns.parseDhcpReply(payload, g_dhcp_xid, g_mac)) |rep| {
            if (rep.msg_type == .offer and g_dhcp_state == .selecting) {
                g_lease = rep.lease;
                g_dhcp_state = .requesting;
                g_dhcp_last_ms = now;
                var req: [320]u8 = undefined;
                if (dhcp_dns.buildDhcpPacket(&req, g_mac, g_dhcp_xid, .request, g_lease.ip, g_lease.server_id)) |n| {
                    sendUdp(proto.broadcast_ip, dhcp_dns.dhcp_client_port, dhcp_dns.dhcp_server_port, req[0..n], 64);
                }
            } else if (rep.msg_type == .ack and g_dhcp_state == .requesting) {
                g_lease = rep.lease;
                g_tcp.local_ip = g_lease.ip;
                @atomicStore(DhcpState, &g_dhcp_state, .bound, .release);
                if (is_esp) _ = esp_l2.esp_wifi_internal_set_sta_ip();
                log.info("DHCP 获取 IP 成功: {d}.{d}.{d}.{d} (GW {d}.{d}.{d}.{d}, DNS {d}.{d}.{d}.{d})", .{
                    g_lease.ip[0],      g_lease.ip[1],      g_lease.ip[2],      g_lease.ip[3],
                    g_lease.gateway[0], g_lease.gateway[1], g_lease.gateway[2], g_lease.gateway[3],
                    g_lease.dns[0],     g_lease.dns[1],     g_lease.dns[2],     g_lease.dns[3],
                });
                // 发送 Gratuitous ARP + 主动解析网关 MAC + mDNS 免费通告
                var garp: [64]u8 = undefined;
                const gn = proto.buildArpFrame(&garp, 1, g_mac, g_lease.ip, proto.zero_mac, g_lease.ip);
                sendRawFrame(garp[0..gn]);
                sendArpRequest(g_lease.gateway);
                sendMdnsAnnounce();
                if (g_got_ip_cb) |cb| cb(g_lease.ip);
            }
        }
        return;
    }

    // 2. DNS 响应 (src_port 53)
    if (src_port == dhcp_dns.dns_port and g_dns_pending and !g_dns_done) {
        if (dhcp_dns.parseDnsResponse(payload, g_dns_txid)) |ip| {
            g_dns_result = ip;
            @atomicStore(bool, &g_dns_done, true, .release);
        }
        return;
    }

    // 3. mDNS minibot.local 查询响应 (port 5353)
    if (dst_port == mdns.mdns_port and g_dhcp_state == .bound) {
        if (std.mem.eql(u8, &dst_ip, &proto.mdns_ip) or std.mem.eql(u8, &dst_ip, &g_lease.ip)) {
            if (mdns.parseQuery(payload)) |q| {
                var resp: [64]u8 = undefined;
                const rlen = mdns.buildResponse(&resp, if (q.unicast) q.txid else 0, g_lease.ip);
                const reply_ip = if (q.unicast) src_ip else proto.mdns_ip;
                const reply_port = if (q.unicast) src_port else mdns.mdns_port;
                sendUdp(reply_ip, mdns.mdns_port, reply_port, resp[0..rlen], 255);
            }
        }
    }
}
