//! Wi-Fi Station 联网模块 (配合商业级 BLE 蓝牙配网使用)
//! - 优先从纯 Zig Flash KV 读取已保存 Wi-Fi；无配置时进入待配网态，由 BLE 配网写入凭据后自动联网
//! - 连上家里 Wi-Fi 后可通过 http://minibot.local/ 或局域网 IP 访问 Web 控制台

const std = @import("std");
const sys = @import("../idf_min.zig");
const board = @import("../board.zig");
const kv = @import("../storage/kv.zig");
const secret = @import("../storage/secret.zig");
const hal_rng = @import("../hal/rng.zig");
const net = @import("stack.zig");

const log = std.log.scoped(.wifi);

pub const State = enum(u8) {
    unconfigured,
    connecting,
    connected,
    disconnected,
};

var wifi_initialized: bool = false;
var state: State = .unconfigured;
var ip_buf: [16]u8 = @splat(0);
var ip_len: usize = 0;
var ip_bytes: [4]u8 = @splat(0);
var cur_ssid_buf: [33]u8 = @splat(0);
var cur_ssid_len: usize = 0;
var just_connected_flag: bool = false;
var last_disconnect_reason: u8 = 0;
var fail_streak: u8 = 0;
var just_failed_reason: u8 = 0;

pub fn getState() State {
    return @atomicLoad(State, &state, .acquire);
}

pub fn getLastDisconnectReason() u8 {
    return @atomicLoad(u8, &last_disconnect_reason, .acquire);
}

/// 主循环轮询：若连续连接失败（如密码错误），返回一次断开原因码供 BLE 推送错误提示
pub fn takeJustFailed() ?u8 {
    const r = @atomicRmw(u8, &just_failed_reason, .Xchg, 0, .acq_rel);
    return if (r != 0) r else null;
}

pub fn isConnected() bool {
    return getState() == .connected;
}

pub fn getCurrentSsid() []const u8 {
    return cur_ssid_buf[0..cur_ssid_len];
}

pub fn getIpStr() []const u8 {
    return ip_buf[0..ip_len];
}

pub fn getIpBytes() ?[4]u8 {
    if (!isConnected()) return null;
    return ip_bytes;
}

/// 主循环可轮询此标志，用于在刚连上 Wi-Fi 时触发一次开心表情
pub fn takeJustConnected() bool {
    return @atomicRmw(bool, &just_connected_flag, .Xchg, false, .acq_rel);
}

/// 生成给 BLE / Web 状态查询的简洁文本，如 "CONNECTED:192.168.1.23"
pub fn formatStatus(out: []u8) []const u8 {
    return switch (getState()) {
        .connected => std.fmt.bufPrint(out, "CONNECTED:{s}", .{ip_buf[0..ip_len]}) catch "CONNECTED",
        .connecting => std.fmt.bufPrint(out, "CONNECTING:{s}", .{cur_ssid_buf[0..cur_ssid_len]}) catch "CONNECTING",
        .disconnected => std.fmt.bufPrint(out, "DISCONNECTED:{s}", .{cur_ssid_buf[0..cur_ssid_len]}) catch "DISCONNECTED",
        .unconfigured => std.fmt.bufPrint(out, "UNCONFIGURED", .{}) catch "UNCONFIGURED",
    };
}

/// 初始化 Wi-Fi：优先读取 NVS -> 回退 board.zig -> 都为空则进入待 BLE 配网状态
pub fn initAndConnect() !void {
    try ensureWifiDriverInit();

    var ssid_buf: [33]u8 = @splat(0);
    var pass_buf: [65]u8 = @splat(0);

    if (loadFromNvs(&ssid_buf, &pass_buf)) |creds| {
        log.info("从 NVS 读取到已保存 Wi-Fi: {s}", .{creds.ssid});
        try connectWith(creds.ssid, creds.pass);
        return;
    }

    if (board.wifi.ssid.len > 0) {
        log.info("使用 board.zig 默认 Wi-Fi: {s}", .{board.wifi.ssid});
        try connectWith(board.wifi.ssid, board.wifi.password);
        return;
    }

    @atomicStore(State, &state, .unconfigured, .release);
    log.info("未配置 Wi-Fi，等待通过 BLE 蓝牙配网 (MiniBot)", .{});
}

/// 供 Web 控制台 / BLE 配网调用：持久化写入 NVS 并立即连接新 Wi-Fi
pub fn saveAndConnect(ssid: []const u8, password: []const u8) !void {
    if (ssid.len == 0 or ssid.len > 32 or password.len > 64) {
        return error.InvalidWifiCredentials;
    }
    try ensureWifiDriverInit();
    try saveToNvs(ssid, password);
    log.info("已保存 Wi-Fi 到 NVS，准备连接: {s}", .{ssid});
    try connectWith(ssid, password);
}

pub const ScannedAp = struct {
    ssid: [33]u8 = @splat(0),
    ssid_len: usize = 0,
    rssi: i8 = -100,
    open: bool = false,

    pub fn ssidSlice(self: *const ScannedAp) []const u8 {
        return self.ssid[0..self.ssid_len];
    }
};

const RawApRecord = extern struct {
    bssid: [6]u8,
    ssid: [33]u8,
    primary: u8,
    second: c_uint,
    rssi: i8,
    _pad: [3]u8,
    authmode: c_uint,
    _tail: [128]u8,
};

/// 阻塞扫描附近 2.4GHz Wi-Fi（自动按信号强弱去重，最多填充 out.len 条）
pub fn scanNearby(out: []ScannedAp) !usize {
    try ensureWifiDriverInit();

    const rc = sys.esp_wifi_scan_start(null, true);
    if (rc != sys.ESP_OK) return error.WifiScanFailed;

    var total: u16 = 0;
    _ = sys.esp_wifi_scan_get_ap_num(&total);

    var count: usize = 0;
    var rec: RawApRecord = undefined;
    var i: u16 = 0;
    while (i < total) : (i += 1) {
        if (sys.esp_wifi_scan_get_ap_record(@ptrCast(&rec)) != sys.ESP_OK) break;
        const slen = std.mem.indexOfScalar(u8, &rec.ssid, 0) orelse 32;
        if (slen == 0) continue; // 忽略隐藏 SSID
        const s_slice = rec.ssid[0..slen];

        // 同名 SSID 去重（ESP-IDF 默认已按 RSSI 降序，保留首个最强信号）
        var dup = false;
        for (out[0..count]) |*existing| {
            if (std.mem.eql(u8, existing.ssidSlice(), s_slice)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;

        if (count < out.len) {
            out[count] = .{
                .ssid_len = slen,
                .rssi = rec.rssi,
                .open = (rec.authmode == sys.WIFI_AUTH_OPEN),
            };
            @memcpy(out[count].ssid[0..slen], s_slice);
            count += 1;
        }
    }
    log.info("Wi-Fi 扫描完成，发现 {d} 个附近热点", .{count});
    return count;
}

fn ensureWifiDriverInit() !void {
    if (wifi_initialized) return;

    const loop_err = sys.esp_event_loop_create_default();
    if (loop_err != sys.ESP_OK and loop_err != sys.ESP_ERR_INVALID_STATE) {
        try sys.check(loop_err);
    }

    var init_cfg = sys.wifi_init_config_t{
        .osi_funcs = &sys.g_wifi_osi_funcs,
        .wpa_crypto_funcs = sys.g_wifi_default_wpa_crypto_funcs,
        .static_rx_buf_num = sys.CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM,
        .dynamic_rx_buf_num = sys.CONFIG_ESP_WIFI_DYNAMIC_RX_BUFFER_NUM,
        .tx_buf_type = sys.CONFIG_ESP_WIFI_TX_BUFFER_TYPE,
        .static_tx_buf_num = 0,
        .dynamic_tx_buf_num = sys.CONFIG_ESP_WIFI_DYNAMIC_TX_BUFFER_NUM,
        .rx_mgmt_buf_type = 0,
        .rx_mgmt_buf_num = 5,
        .cache_tx_buf_num = 0,
        .csi_enable = 0,
        .ampdu_rx_enable = 1,
        .ampdu_tx_enable = 1,
        .amsdu_tx_enable = 0,
        .nvs_enable = 0,
        .nano_enable = 0,
        .rx_ba_win = 6,
        .wifi_task_core_id = 0,
        .beacon_max_len = 752,
        .mgmt_sbuf_num = 32,
        .feature_caps = sys.WIFI_FEATURE_CAPS,
        .sta_disconnected_pm = false,
        .espnow_max_encrypt_num = 7,
        .tx_hetb_queue_num = 3,
        .dump_hesigb_enable = false,
        .privacy_enhancements = false,
        .rmac_auto_reset_int = sys.WIFI_RMAC_AUTO_RESET_INTERVAL,
        .wifi_task_stack_size = sys.WIFI_TASK_STACK_SIZE,
        .magic = sys.WIFI_INIT_CONFIG_MAGIC,
    };

    try sys.check(sys.esp_wifi_init(&init_cfg));
    try sys.check(sys.esp_event_handler_register(sys.WIFI_EVENT, -1, wifiEventHandler, null));
    try sys.check(sys.esp_wifi_set_mode(sys.WIFI_MODE_STA));
    try sys.check(sys.esp_wifi_start());
    _ = sys.esp_wifi_set_ps(sys.WIFI_PS_NONE);

    // 启动纯 Zig TCP/IP 协议栈，直接挂接 Wi-Fi L2 原始帧（彻底甩掉 LwIP / esp_netif）
    var mac: [6]u8 = @splat(0);
    _ = sys.esp_wifi_get_mac(sys.WIFI_IF_STA, &mac);
    try net.init(mac, onGotIp);

    wifi_initialized = true;
}

fn connectWith(ssid: []const u8, password: []const u8) !void {
    _ = sys.esp_wifi_disconnect();

    var sta_cfg: sys.wifi_config_t = std.mem.zeroes(sys.wifi_config_t);
    const s_len = @min(ssid.len, 32);
    const p_len = @min(password.len, 64);
    @memcpy(sta_cfg.sta.ssid[0..s_len], ssid[0..s_len]);
    @memcpy(sta_cfg.sta.password[0..p_len], password[0..p_len]);

    @memcpy(cur_ssid_buf[0..s_len], ssid[0..s_len]);
    cur_ssid_buf[s_len] = 0;
    cur_ssid_len = s_len;
    ip_len = 0;

    @atomicStore(u8, &last_disconnect_reason, 0, .release);
    @atomicStore(u8, &fail_streak, 0, .release);
    @atomicStore(u8, &just_failed_reason, 0, .release);
    @atomicStore(State, &state, .connecting, .release);
    try sys.check(sys.esp_wifi_set_config(sys.WIFI_IF_STA, &sta_cfg));
    try sys.check(sys.esp_wifi_connect());
}

fn wifiEventHandler(_: ?*anyopaque, _: sys.esp_event_base_t, event_id: i32, event_data: ?*anyopaque) callconv(.c) void {
    if (event_id == sys.WIFI_EVENT_STA_CONNECTED) {
        log.info("Wi-Fi L2 关联成功，启动纯 Zig DHCP 申请 IP...", .{});
        net.onLinkUp();
    } else if (event_id == sys.WIFI_EVENT_STA_DISCONNECTED) {
        var reason: u8 = 0;
        if (event_data) |ptr| {
            const bytes: [*]const u8 = @ptrCast(ptr);
            reason = bytes[39];
        }
        net.onLinkDown();
        @atomicStore(u8, &last_disconnect_reason, reason, .release);
        if (getState() != .unconfigured) {
            @atomicStore(State, &state, .disconnected, .release);
            ip_len = 0;
            const cnt = @atomicRmw(u8, &fail_streak, .Add, 1, .acq_rel) + 1;
            if (cnt >= 3) {
                @atomicStore(u8, &just_failed_reason, if (reason != 0) reason else 1, .release);
                log.warn("Wi-Fi 连续失败 {d} 次 (reason={d})，暂停重连并等待重新配网", .{ cnt, reason });
            } else {
                log.warn("Wi-Fi 断开 (reason={d})，第 {d}/3 次重连...", .{ reason, cnt });
                _ = sys.esp_wifi_connect();
            }
        }
    }
}

fn onGotIp(ip: [4]u8) void {
    ip_bytes = ip;
    const formatted = std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "";
    ip_len = formatted.len;
    @atomicStore(State, &state, .connected, .release);
    @atomicStore(bool, &just_connected_flag, true, .release);
    log.info("Wi-Fi 已联网！Web 控制台: http://minibot.local/ (http://{s}/)", .{formatted});
}

const Creds = struct {
    ssid: []const u8,
    pass: []const u8,
};

fn loadFromNvs(ssid_buf: *[33]u8, pass_buf: *[65]u8) ?Creds {
    const s_len = kv.get("wifi_ssid", ssid_buf[0..32]) orelse return null;
    if (s_len == 0) return null;
    ssid_buf[s_len] = 0;

    var raw_pass: [64 + secret.overhead]u8 = undefined;
    var p_len: usize = 0;
    if (kv.get("wifi_pass", &raw_pass)) |rn| {
        if (secret.openOrLegacy("wifi_pass", raw_pass[0..rn], pass_buf[0..64])) |pt| {
            p_len = pt.len;
        } else |_| {}
    }
    pass_buf[p_len] = 0;
    return .{
        .ssid = ssid_buf[0..s_len],
        .pass = pass_buf[0..p_len],
    };
}

fn saveToNvs(ssid: []const u8, password: []const u8) !void {
    try kv.set("wifi_ssid", ssid);
    if (password.len == 0) {
        kv.delete("wifi_pass") catch {};
        return;
    }
    var enc: [64 + secret.overhead]u8 = undefined;
    var nonce: [12]u8 = undefined;
    hal_rng.fillBytes(&nonce);
    const sealed = try secret.seal("wifi_pass", password, nonce, &enc);
    try kv.set("wifi_pass", sealed);
}
