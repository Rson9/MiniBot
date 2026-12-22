//! Wi-Fi L2 原始以太网帧收发环 + 8 槽 ARP 缓存表

const std = @import("std");
const builtin = @import("builtin");
const proto = @import("proto.zig");

const is_esp = builtin.os.tag == .freestanding;
const wifi_if_sta: c_int = 0;

const WifiRxCb = *const fn (buffer: ?*anyopaque, len: u16, eb: ?*anyopaque) callconv(.c) c_int;

const esp_l2 = if (is_esp) struct {
    extern fn esp_wifi_internal_reg_rxcb(ifx: c_int, cb: ?WifiRxCb) c_int;
    extern fn esp_wifi_internal_free_rx_buffer(eb: ?*anyopaque) void;
    extern fn esp_wifi_internal_tx(ifx: c_int, buffer: *anyopaque, len: u16) c_int;
    extern fn esp_wifi_internal_set_sta_ip() c_int;
} else struct {};

const rx_ring_cap: usize = 16;
const rx_ring_mask: usize = rx_ring_cap - 1;

pub const RxSlot = struct {
    len: u16 = 0,
    data: [proto.max_frame_len]u8 = undefined,
};

var g_rx_ring: ?[]RxSlot = null;
var g_rx_w: usize = 0;
var g_rx_r: usize = 0;

pub fn init(alloc: std.mem.Allocator) !void {
    if (!is_esp) return;
    g_rx_ring = try alloc.alloc(RxSlot, rx_ring_cap);
    _ = esp_l2.esp_wifi_internal_reg_rxcb(wifi_if_sta, wifiRxCallback);
}

pub fn notifyGotIp() void {
    if (is_esp) _ = esp_l2.esp_wifi_internal_set_sta_ip();
}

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

pub fn peekRx() ?[]const u8 {
    const ring = g_rx_ring orelse return null;
    const r = @atomicLoad(usize, &g_rx_r, .monotonic);
    const w = @atomicLoad(usize, &g_rx_w, .acquire);
    if (r == w) return null;
    const slot = &ring[r & rx_ring_mask];
    return slot.data[0..slot.len];
}

pub fn popRx() void {
    const r = @atomicLoad(usize, &g_rx_r, .monotonic);
    @atomicStore(usize, &g_rx_r, r +% 1, .release);
}

pub fn sendRawFrame(frame: []const u8) void {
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

pub fn arpClear() void {
    g_arp = @splat(.{});
}

pub fn arpPut(ip: [4]u8, mac: [6]u8) void {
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

pub fn arpLookup(ip: [4]u8) ?[6]u8 {
    for (&g_arp) |*e| {
        if (e.valid and std.mem.eql(u8, &e.ip, &ip)) return e.mac;
    }
    return null;
}
