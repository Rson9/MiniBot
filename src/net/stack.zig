//! 纯 Zig 极简网络协议栈总控（Ethernet II + ARP + IPv4 + ICMP + UDP + DHCP + DNS + mDNS + TCP）
//! 直连 ESP-IDF Wi-Fi L2 原始帧接口 (esp_wifi_internal_reg_rxcb / esp_wifi_internal_tx)，
//! 彻底绕过并剥离 liblwip.a 与 libesp_netif.a！

const std = @import("std");
const builtin = @import("builtin");
const os = @import("../os.zig");
const hal_rng = @import("../hal/rng.zig");
const idf = @import("../idf_min.zig");
const proto = @import("proto.zig");
const l2 = @import("l2.zig");
const dhcp_dns = @import("dhcp_dns.zig");
const tcp = @import("tcp.zig");
const tcp_ooo = @import("tcp_ooo.zig");
const mdns = @import("mdns.zig");

const is_esp = builtin.os.tag == .freestanding;
const log = std.log.scoped(.net);
const nowMs = os.nowMs;
const randU32 = hal_rng.nextU32;
var g_lock: os.SpinLock = .{};
inline fn lock() void { g_lock.lock(); }
inline fn unlock() void { g_lock.unlock(); }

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

// TCP 引擎（6 槽 × 32KB RX 缓冲 + 6 槽 × 5.6KB 乱序重组缓冲，均位于 PSRAM）
const tcp_rx_per_conn: usize = 32768;
var g_tcp: tcp.Engine = .{};

// 事件唤醒槽（彻底消除 CONFIG_FREERTOS_HZ=100 下的 10ms 轮询抖动）
var g_net_waiter: os.Waiter = .{};
var g_dns_waiter: os.Waiter = .{};
var g_arp_waiter: os.Waiter = .{};
var g_accept_waiter: os.Waiter = .{};
var g_conn_waiters: [tcp.max_conns]os.Waiter = @splat(.{});

fn nextIpId() u16 { g_ip_id +%= 1; return g_ip_id; }
fn nextHopIp(dst_ip: [4]u8) [4]u8 {
    return if (proto.isSameSubnet(dst_ip, g_lease.ip, g_lease.netmask)) dst_ip else g_lease.gateway;
}

var g_tx_frame: [proto.max_frame_len]u8 = undefined;

/// 供 tcp.Engine 回调：封装 IPv4 + Ethernet 并发送 TCP 段（若目标 MAC 未解析则先发 ARP）
fn tcpTxCallback(_: ?*anyopaque, dst_ip: [4]u8, seg: []const u8) void {
    if (!g_link_up or g_dhcp_state != .bound) return;
    const hop = nextHopIp(dst_ip);
    const dst_mac = l2.arpLookup(hop) orelse {
        l2.sendArpRequest(g_mac, g_lease.ip, hop);
        return;
    };
    const total = proto.eth_hdr_len + proto.ipv4_hdr_len + seg.len;
    if (total > g_tx_frame.len) return;
    proto.writeEthHeader(&g_tx_frame, dst_mac, g_mac, proto.eth_type_ipv4);
    proto.writeIpv4Header(g_tx_frame[proto.eth_hdr_len..], nextIpId(), 64, proto.ip_proto_tcp, g_lease.ip, dst_ip, seg.len);
    @memcpy(g_tx_frame[proto.eth_hdr_len + proto.ipv4_hdr_len .. total], seg);
    l2.sendRawFrame(g_tx_frame[0..total]);
}

fn sendUdp(dst_ip: [4]u8, src_port: u16, dst_port: u16, payload: []const u8, ttl: u8) void {
    const dst_mac: [6]u8 = if (std.mem.eql(u8, &dst_ip, &proto.broadcast_ip)) proto.broadcast_mac
        else if ((dst_ip[0] & 0xF0) == 0xE0) proto.multicastMac(dst_ip)
        else blk: {
            const hop = nextHopIp(dst_ip);
            break :blk l2.arpLookup(hop) orelse { l2.sendArpRequest(g_mac, g_lease.ip, hop); return; };
        };
    const src_ip = if (g_dhcp_state == .bound) g_lease.ip else proto.zero_ip;
    if (proto.buildUdpFrame(&g_tx_frame, dst_mac, g_mac, nextIpId(), ttl, src_ip, dst_ip, src_port, dst_port, payload)) |n| {
        l2.sendRawFrame(g_tx_frame[0..n]);
    }
}

pub fn init(mac: [6]u8, got_ip_cb: *const fn (ip: [4]u8) void) !void {
    if (g_started) return;
    g_mac = mac;
    g_got_ip_cb = got_ip_cb;
    if (is_esp) {
        const alloc = idf.PsramAllocator.allocator();
        try l2.init(alloc);
        g_tcp.attachRxBuffers(try alloc.alloc(u8, tcp.max_conns * tcp_rx_per_conn), tcp_rx_per_conn);
        g_tcp.attachOooBuffers(try alloc.alloc(u8, tcp.max_conns * tcp_ooo.bytes_per_conn));
        g_tcp.tx_fn = tcpTxCallback;
        g_tcp.isn_fn = hal_rng.nextU32;
        g_tcp.next_ephemeral = 49152 + @as(u16, @truncate(randU32() % 15000));
        try os.spawnPinned(netTask, "zig_net", 8192, 4, .core0);
    }
    g_started = true;
    log.info("纯 Zig TCP/IP 协议栈就绪 (MAC={x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2})", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
    });
}

/// Wi-Fi 关联成功时由 wifi.zig 调用：按 ESP-IDF wifi_default.c 时序注册 L2 RX 回调并启动纯 Zig DHCP
pub fn onLinkUp() void {
    lock();
    defer unlock();
    l2.setRxEnabled(true);
    g_link_up = true;
    g_lease = .{};
    l2.arpClear();
    g_dhcp_state = .selecting;
    g_dhcp_xid = randU32();
    g_dhcp_last_ms = 0; // 触发 netTask 立即发送首包 DHCPDISCOVER
    g_net_waiter.wake();
}

/// Wi-Fi 断开时调用
pub fn onLinkDown() void {
    lock();
    l2.setRxEnabled(false);
    g_link_up = false;
    g_dhcp_state = .idle;
    g_lease = .{};
    g_tcp.local_ip = proto.zero_ip;
    for (0..tcp.max_conns) |i| g_tcp.close(i, nowMs());
    unlock();
    for (&g_conn_waiters) |*w| w.wake();
    g_accept_waiter.wake();
    g_dns_waiter.wake();
    g_arp_waiter.wake();
}

pub fn isBound() bool {
    return @atomicLoad(DhcpState, &g_dhcp_state, .acquire) == .bound;
}

pub fn getIp() ?[4]u8 {
    if (!isBound()) return null;
    return g_lease.ip;
}

/// 主动广播 mDNS minibot.local 免费通告（外部任务安全调用）
pub fn sendMdnsAnnounce() void {
    lock();
    defer unlock();
    sendMdnsAnnounceLocked();
}

fn sendMdnsAnnounceLocked() void {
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

    g_dns_waiter.bind();
    defer g_dns_waiter.clear();

    const start_ms = nowMs();
    var last_tx_ms = start_ms;
    while (true) {
        if (@atomicLoad(bool, &g_dns_done, .acquire)) {
            g_dns_pending = false;
            return g_dns_result;
        }
        const now = nowMs();
        const elapsed = now -% start_ms;
        if (elapsed >= timeout_ms or !is_esp) break;
        if ((now -% last_tx_ms) >= 600) {
            last_tx_ms = now;
            lock();
            sendUdp(g_lease.dns, 53000 +% (txid & 0x0FFF), dhcp_dns.dns_port, qbuf[0..qlen], 64);
            unlock();
        }
        _ = os.waitNotify(@min(@as(u32, 600), timeout_ms - elapsed));
    }
    g_dns_pending = false;
    return error.DnsTimeout;
}

// ======================== TCP 客户端 / 服务端 API ========================

fn waitRem(start_ms: u32, timeout_ms: u32) bool {
    const elapsed = nowMs() -% start_ms;
    if (elapsed >= timeout_ms or !is_esp) return false;
    _ = os.waitNotify(timeout_ms - elapsed);
    return true;
}

pub fn tcpListen(port: u16) void {
    lock();
    defer unlock();
    g_tcp.setListenPort(port);
}

pub fn tcpAccept(port: u16, timeout_ms: u32) ?usize {
    g_accept_waiter.bind();
    defer g_accept_waiter.clear();
    const start_ms = nowMs();
    while (true) {
        lock();
        const maybe = g_tcp.accept(port);
        unlock();
        if (maybe) |h| return h;
        if (!waitRem(start_ms, timeout_ms)) return null;
    }
}

pub fn tcpConnect(dst_ip: [4]u8, dst_port: u16, timeout_ms: u32) !usize {
    if (!isBound()) return error.NotConnected;
    const hop = nextHopIp(dst_ip);
    if (l2.arpLookup(hop) == null) {
        g_arp_waiter.bind();
        defer g_arp_waiter.clear();
        const arp_start = nowMs();
        var last_arp: u32 = arp_start -% 200;
        while ((nowMs() -% arp_start) < 1200 and l2.arpLookup(hop) == null) {
            if ((nowMs() -% last_arp) >= 200) {
                last_arp = nowMs();
                lock();
                l2.sendArpRequest(g_mac, g_lease.ip, hop);
                unlock();
            }
            if (!is_esp) break;
            _ = os.waitNotify(200);
        }
    }

    lock();
    const h = g_tcp.connect(dst_ip, dst_port, nowMs()) catch |err| {
        unlock();
        return err;
    };
    unlock();

    g_conn_waiters[h].bind();
    defer g_conn_waiters[h].clear();
    const start_ms = nowMs();
    while (true) {
        lock();
        const st = g_tcp.conns[h].state;
        unlock();
        if (st == .established) return h;
        if (st == .closed) return error.ConnectFailed;
        if (!waitRem(start_ms, timeout_ms)) break;
    }
    tcpClose(h);
    return error.ConnectTimeout;
}

pub fn tcpPollRead(h: usize, wait_ms: u32) !bool {
    if (h >= tcp.max_conns) return error.InvalidHandle;
    g_conn_waiters[h].bind();
    defer g_conn_waiters[h].clear();
    const start_ms = nowMs();
    while (true) {
        lock();
        const ready = g_tcp.isReadable(h);
        unlock();
        if (ready) return true;
        if (!waitRem(start_ms, wait_ms)) return false;
    }
}

pub fn tcpRecv(h: usize, dst: []u8, timeout_ms: u32) !usize {
    if (h >= tcp.max_conns) return error.InvalidHandle;
    g_conn_waiters[h].bind();
    defer g_conn_waiters[h].clear();
    const start_ms = nowMs();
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
        if (!waitRem(start_ms, timeout_ms)) return error.Timeout;
    }
}

pub fn tcpSendAll(h: usize, data: []const u8, timeout_ms: u32) !void {
    if (h >= tcp.max_conns) return error.InvalidHandle;
    g_conn_waiters[h].bind();
    defer g_conn_waiters[h].clear();
    var sent: usize = 0;
    var wait_start = nowMs();
    while (sent < data.len) {
        lock();
        const n = g_tcp.send(h, data[sent..], nowMs()) catch |err| {
            unlock();
            return err;
        };
        unlock();
        if (n > 0) {
            sent += n;
            wait_start = nowMs();
        } else if (!waitRem(wait_start, timeout_ms)) {
            return error.Timeout;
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
    g_net_waiter.bind();
    l2.setRxNotifyTask(os.currentTask());

    var last_tick_ms: u32 = 0;

    while (true) {
        var processed: usize = 0;
        while (processed < 32) : (processed += 1) {
            const frame = l2.peekRx() orelse break;
            lock();
            handleRxFrame(frame, nowMs());
            unlock();
            l2.popRx();
        }

        const now = nowMs();
        if (now -% last_tick_ms >= 20) {
            last_tick_ms = now;
            lock();
            tickDhcp(now);
            g_tcp.tick(now);
            unlock();
        }

        // 事件驱动等待：Wi-Fi 收包即刻唤醒 (<0.1ms)，无包时每 20ms 驱动一次 DHCP/TCP 定时器
        if (processed == 0 and is_esp) {
            _ = os.waitNotify(20);
        }
    }
}

fn tickDhcp(now: u32) void {
    if (!g_link_up or (g_dhcp_state != .selecting and g_dhcp_state != .requesting)) return;
    if (g_dhcp_last_ms != 0 and (now -% g_dhcp_last_ms) < 1500) return;
    g_dhcp_last_ms = now;
    var pkt: [320]u8 = undefined;
    const is_req = g_dhcp_state == .requesting;
    const n = dhcp_dns.buildDhcpPacket(
        &pkt,
        g_mac,
        g_dhcp_xid,
        if (is_req) .request else .discover,
        if (is_req) g_lease.ip else null,
        if (is_req) g_lease.server_id else null,
    ) orelse return;
    sendUdp(proto.broadcast_ip, dhcp_dns.dhcp_client_port, dhcp_dns.dhcp_server_port, pkt[0..n], 64);
}

fn handleRxFrame(frame: []const u8, now: u32) void {
    if (frame.len < proto.eth_hdr_len) return;
    const src_mac = frame[6..12][0..6].*;
    const eth_type = proto.readU16(frame[12..14]);
    const payload = frame[proto.eth_hdr_len..];

    if (eth_type == proto.eth_type_arp) {
        l2.handleArp(payload, g_mac, g_lease.ip, g_dhcp_state == .bound);
        g_arp_waiter.wake();
    } else if (eth_type == proto.eth_type_ipv4) {
        handleIpv4(src_mac, payload, now);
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
        l2.arpPut(src_ip, src_mac);
    }

    switch (ip_proto) {
        proto.ip_proto_icmp => {
            if (g_dhcp_state == .bound and std.mem.eql(u8, &dst_ip, &g_lease.ip)) {
                if (proto.buildIcmpEchoReply(&g_tx_frame, src_mac, g_mac, nextIpId(), g_lease.ip, src_ip, body)) |n| {
                    l2.sendRawFrame(g_tx_frame[0..n]);
                }
            }
        },
        proto.ip_proto_udp => handleUdp(src_ip, dst_ip, body, now),
        proto.ip_proto_tcp => {
            if (g_dhcp_state == .bound and std.mem.eql(u8, &dst_ip, &g_lease.ip)) {
                if (g_tcp.onSegment(src_ip, body, now)) |idx| {
                    g_conn_waiters[idx].wake();
                    if (!g_tcp.conns[idx].accepted and g_tcp.conns[idx].state == .established) {
                        g_accept_waiter.wake();
                    }
                }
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
                l2.notifyGotIp();
                log.info("DHCP 获取 IP 成功: {d}.{d}.{d}.{d} (GW {d}.{d}.{d}.{d}, DNS {d}.{d}.{d}.{d})", .{
                    g_lease.ip[0],      g_lease.ip[1],      g_lease.ip[2],      g_lease.ip[3],
                    g_lease.gateway[0], g_lease.gateway[1], g_lease.gateway[2], g_lease.gateway[3],
                    g_lease.dns[0],     g_lease.dns[1],     g_lease.dns[2],     g_lease.dns[3],
                });
                l2.sendArpRequest(g_mac, g_lease.ip, g_lease.ip); // Gratuitous ARP
                l2.sendArpRequest(g_mac, g_lease.ip, g_lease.gateway);
                sendMdnsAnnounceLocked();
                if (g_got_ip_cb) |cb| cb(g_lease.ip);
            }
        }
        return;
    }

    if (src_port == dhcp_dns.dns_port and g_dns_pending and !g_dns_done) {
        if (dhcp_dns.parseDnsResponse(payload, g_dns_txid)) |ip| {
            g_dns_result = ip;
            @atomicStore(bool, &g_dns_done, true, .release);
            g_dns_waiter.wake();
        }
        return;
    }

    if (dst_port == mdns.mdns_port and g_dhcp_state == .bound and
        (std.mem.eql(u8, &dst_ip, &proto.mdns_ip) or std.mem.eql(u8, &dst_ip, &g_lease.ip)))
    {
        if (mdns.parseQuery(payload)) |q| {
            var resp: [64]u8 = undefined;
            const rlen = mdns.buildResponse(&resp, if (q.unicast) q.txid else 0, g_lease.ip);
            sendUdp(if (q.unicast) src_ip else proto.mdns_ip, mdns.mdns_port, if (q.unicast) src_port else mdns.mdns_port, resp[0..rlen], 255);
        }
    }
}
