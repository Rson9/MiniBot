//! Wi-Fi Station + SoftAP 配网模块
//! - 优先从 NVS 读取已保存 Wi-Fi；无配置或长按 BOOT 3 秒时自动开启热点 "MiniBot-Setup" (192.168.4.1)
//! - 连上家里 Wi-Fi 并拿到 IP 后，自动关闭配网热点省电，同时可通过局域网 IP 访问 Web 控制台

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const board = @import("board.zig");

const log = std.log.scoped(.wifi);

const nvs_namespace = "wifi_cfg";
pub const ap_ssid = "MiniBot-Setup";

pub const State = enum(u8) {
    unconfigured,
    connecting,
    connected,
    disconnected,
};

var wifi_initialized: bool = false;
var ap_active: bool = false;
var state: State = .unconfigured;
var ip_buf: [16]u8 = @splat(0);
var ip_len: usize = 0;
var cur_ssid_buf: [33]u8 = @splat(0);
var cur_ssid_len: usize = 0;
var just_connected_flag: bool = false;

pub fn getState() State {
    return @atomicLoad(State, &state, .acquire);
}

pub fn isConnected() bool {
    return getState() == .connected;
}

pub fn isApActive() bool {
    return @atomicLoad(bool, &ap_active, .acquire);
}

pub fn getCurrentSsid() []const u8 {
    return cur_ssid_buf[0..cur_ssid_len];
}

pub fn getIpStr() []const u8 {
    return ip_buf[0..ip_len];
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
        .unconfigured => std.fmt.bufPrint(out, "AP_SETUP:192.168.4.1", .{}) catch "AP_SETUP",
    };
}

/// 初始化 Wi-Fi：优先读取 NVS -> 回退 board.zig -> 都为空则自动开启配网热点 MiniBot-Setup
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
    try startProvisioningAp();
}

/// 开启 SoftAP 配网热点 "MiniBot-Setup" (192.168.4.1)
pub fn startProvisioningAp() !void {
    try ensureWifiDriverInit();

    var ap_cfg: sys.wifi_config_t = std.mem.zeroes(sys.wifi_config_t);
    @memcpy(ap_cfg.ap.ssid[0..ap_ssid.len], ap_ssid);
    ap_cfg.ap.ssid_len = ap_ssid.len;
    ap_cfg.ap.channel = 1;
    ap_cfg.ap.max_connection = 4;
    ap_cfg.ap.authmode = sys.WIFI_AUTH_OPEN;
    ap_cfg.ap.beacon_interval = 100;
    ap_cfg.ap.csa_count = 3;
    ap_cfg.ap.dtim_period = 1;
    ap_cfg.ap.pmf_cfg.capable = false;
    ap_cfg.ap.pmf_cfg.required = false;

    _ = sys.esp_wifi_stop();
    try idf.err.espCheckError(sys.esp_wifi_set_mode(sys.WIFI_MODE_AP));
    try idf.err.espCheckError(sys.esp_wifi_set_config(sys.WIFI_IF_AP, &ap_cfg));
    try idf.err.espCheckError(sys.esp_wifi_start());
    _ = sys.esp_wifi_set_ps(sys.WIFI_PS_NONE);
    @atomicStore(bool, &ap_active, true, .release);
    log.info("已进入配网模式！请用手机连接 Wi-Fi 热点 \"{s}\" (http://192.168.4.1)", .{ap_ssid});
}

/// 关闭配网热点，切回纯 Station 省电模式
pub fn stopProvisioningAp() void {
    if (!isApActive()) return;
    _ = sys.esp_wifi_set_mode(sys.WIFI_MODE_STA);
    @atomicStore(bool, &ap_active, false, .release);
    log.info("已连上家庭 Wi-Fi，自动关闭配网热点", .{});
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
    if (isApActive()) {
        _ = sys.esp_wifi_set_mode(sys.WIFI_MODE_APSTA);
    }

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

    try idf.err.espCheckError(sys.esp_netif_init());
    const loop_err = sys.esp_event_loop_create_default();
    if (loop_err != sys.ESP_OK and loop_err != sys.ESP_ERR_INVALID_STATE) {
        try idf.err.espCheckError(loop_err);
    }
    _ = sys.esp_netif_create_default_wifi_sta();
    _ = sys.esp_netif_create_default_wifi_ap();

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
        .nvs_enable = 1,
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

    try idf.err.espCheckError(sys.esp_wifi_init(&init_cfg));
    try idf.err.espCheckError(sys.esp_event_handler_register(sys.WIFI_EVENT, -1, wifiEventHandler, null));
    try idf.err.espCheckError(sys.esp_event_handler_register(sys.IP_EVENT, -1, ipEventHandler, null));
    try idf.err.espCheckError(sys.esp_wifi_set_mode(sys.WIFI_MODE_STA));
    try idf.err.espCheckError(sys.esp_wifi_start());
    _ = sys.esp_wifi_set_ps(sys.WIFI_PS_NONE);

    wifi_initialized = true;
}

fn connectWith(ssid: []const u8, password: []const u8) !void {
    if (isApActive()) {
        _ = sys.esp_wifi_set_mode(sys.WIFI_MODE_APSTA);
    }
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

    @atomicStore(State, &state, .connecting, .release);
    try idf.err.espCheckError(sys.esp_wifi_set_config(sys.WIFI_IF_STA, &sta_cfg));
    try idf.err.espCheckError(sys.esp_wifi_connect());
}

fn wifiEventHandler(_: ?*anyopaque, _: sys.esp_event_base_t, event_id: i32, _: ?*anyopaque) callconv(.c) void {
    if (event_id == sys.WIFI_EVENT_AP_STACONNECTED) {
        log.info("有设备连入热点 MiniBot-Setup", .{});
        return;
    }
    if (event_id == sys.WIFI_EVENT_AP_STADISCONNECTED) {
        log.info("有设备断开热点 MiniBot-Setup", .{});
        return;
    }
    if (event_id == sys.WIFI_EVENT_STA_DISCONNECTED) {
        if (getState() != .unconfigured) {
            @atomicStore(State, &state, .disconnected, .release);
            ip_len = 0;
            log.warn("Wi-Fi 断开，尝试自动重连...", .{});
            _ = sys.esp_wifi_connect();
        }
    }
}

fn ipEventHandler(_: ?*anyopaque, _: sys.esp_event_base_t, event_id: i32, event_data: ?*anyopaque) callconv(.c) void {
    if (event_id == sys.IP_EVENT_AP_STAIPASSIGNED) {
        if (event_data) |ptr| {
            const ev: *const sys.ip_event_ap_staipassigned_t = @ptrCast(@alignCast(ptr));
            const raw = ev.ip.addr;
            log.info("热点已分配 IP 给客户端: {d}.{d}.{d}.{d}", .{
                @as(u8, @truncate(raw)),
                @as(u8, @truncate(raw >> 8)),
                @as(u8, @truncate(raw >> 16)),
                @as(u8, @truncate(raw >> 24)),
            });
        }
        return;
    }
    if (event_id == sys.IP_EVENT_STA_GOT_IP) {
        if (event_data) |ptr| {
            const ev: *const sys.ip_event_got_ip_t = @ptrCast(@alignCast(ptr));
            const raw = ev.ip_info.ip.addr;
            const b0: u8 = @truncate(raw);
            const b1: u8 = @truncate(raw >> 8);
            const b2: u8 = @truncate(raw >> 16);
            const b3: u8 = @truncate(raw >> 24);
            const formatted = std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ b0, b1, b2, b3 }) catch "";
            ip_len = formatted.len;
            @atomicStore(State, &state, .connected, .release);
            @atomicStore(bool, &just_connected_flag, true, .release);
            log.info("Wi-Fi 已联网！Web 控制台: http://{s}/", .{formatted});
        }
    }
}

const Creds = struct {
    ssid: []const u8,
    pass: []const u8,
};

fn loadFromNvs(ssid_buf: *[33]u8, pass_buf: *[65]u8) ?Creds {
    var handle: sys.nvs_handle_t = 0;
    if (sys.nvs_open(nvs_namespace, sys.NVS_READONLY, &handle) != sys.ESP_OK) return null;
    defer sys.nvs_close(handle);

    var s_len: usize = ssid_buf.len;
    if (sys.nvs_get_str(handle, "ssid", ssid_buf, &s_len) != sys.ESP_OK or s_len <= 1) return null;

    var p_len: usize = pass_buf.len;
    const pass_ok = (sys.nvs_get_str(handle, "pass", pass_buf, &p_len) == sys.ESP_OK and p_len > 0);
    return .{
        .ssid = ssid_buf[0 .. s_len - 1],
        .pass = if (pass_ok) pass_buf[0 .. p_len - 1] else "",
    };
}

fn saveToNvs(ssid: []const u8, password: []const u8) !void {
    var handle: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(nvs_namespace, sys.NVS_READWRITE, &handle));
    defer sys.nvs_close(handle);

    var s_z: [33]u8 = @splat(0);
    var p_z: [65]u8 = @splat(0);
    @memcpy(s_z[0..ssid.len], ssid);
    @memcpy(p_z[0..password.len], password);

    try idf.err.espCheckError(sys.nvs_set_str(handle, "ssid", &s_z));
    try idf.err.espCheckError(sys.nvs_set_str(handle, "pass", &p_z));
    try idf.err.espCheckError(sys.nvs_commit(handle));
}
