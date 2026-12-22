//! 纯 Zig 商业级蓝牙 BLE 配网与控制服务 (基于 ESP-IDF v6.1.1 NimBLE 协议栈)
//!
//! 广播名: MiniBot
//! 自定义 GATT 服务 UUID: 0xFFF0
//!   - 0xFFF1 (Write / Write-No-Rsp):
//!       * JSON 配网指令 (兼容 Web Bluetooth / 微信小程序 / 手机 BLE 工具):
//!           {"cmd":"scan"}
//!           {"cmd":"status"}
//!           {"cmd":"provision","ssid":"...","pass":"...","server_url":"ws://...","server_token":"em_...","server_proto":1,"realtime_mode":0}
//!       * 兼容旧版纯文本: "SSID\nPASSWORD" 或 "SSID:PASSWORD"
//!   - 0xFFF2 (Read + Notify):
//!       * 实时推送/读取 JSON 状态: {"state":"connected","ip":"192.168.1.5","ssid":"...","mac":"...","url":"http://192.168.1.5/"}
//!       * 扫描结果推送: {"state":"scan_done","aps":[{"s":"SSID","r":-52,"o":false},...]}
//!   - 0xFFF3 (Write / Write-No-Rsp):
//!       * 远程切换桌宠表情 (idle / happy / angry / shy / shocked / sleepy / thinking / listening / speaking)

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const wifi = @import("wifi.zig");
const config = @import("config.zig");
const voice = @import("voice.zig");
const pet_face = @import("pet_face.zig");

const log = std.log.scoped(.ble);

pub const device_name = "MiniBot";

// ======================== NimBLE C ABI 精确绑定 (ESP-IDF v6.1.1) ========================

const BLE_UUID_TYPE_16: u8 = 16;
const BLE_GATT_SVC_TYPE_PRIMARY: u8 = 1;
const BLE_GATT_ACCESS_OP_READ_CHR: u8 = 0;
const BLE_GATT_ACCESS_OP_WRITE_CHR: u8 = 1;

const BLE_GATT_CHR_F_READ: u32 = 0x0000_0002;
const BLE_GATT_CHR_F_WRITE_NO_RSP: u32 = 0x0000_0004;
const BLE_GATT_CHR_F_WRITE: u32 = 0x0000_0008;
const BLE_GATT_CHR_F_NOTIFY: u32 = 0x0000_0010;

const BLE_GAP_CONN_MODE_UND: u8 = 2;
const BLE_GAP_DISC_MODE_GEN: u8 = 2;

const BLE_GAP_EVENT_CONNECT: u8 = 0;
const BLE_GAP_EVENT_DISCONNECT: u8 = 1;
const BLE_GAP_EVENT_ADV_COMPLETE: u8 = 9;
const BLE_HS_FOREVER: i32 = std.math.maxInt(i32);
const BLE_HS_CONN_HANDLE_NONE: u16 = 0xFFFF;

const OsMbuf = opaque {};

const BleUuid = extern struct {
    type: u8,
};

const BleUuid16 = extern struct {
    u: BleUuid = .{ .type = BLE_UUID_TYPE_16 },
    value: u16,
};

const BleGattAccessCtxt = extern struct {
    op: u8,
    om: ?*OsMbuf,
};

const BleGattAccessFn = *const fn (u16, u16, *BleGattAccessCtxt, ?*anyopaque) callconv(.c) c_int;

const BleGattChrDef = extern struct {
    uuid: ?*const BleUuid = null,
    access_cb: ?BleGattAccessFn = null,
    arg: ?*anyopaque = null,
    descriptors: ?*anyopaque = null,
    flags: u32 = 0,
    min_key_size: u8 = 0,
    val_handle: ?*u16 = null,
    cpfd: ?*anyopaque = null,
};

const BleGattSvcDef = extern struct {
    type: u8 = 0,
    uuid: ?*const BleUuid = null,
    includes: ?*const ?*const BleGattSvcDef = null,
    characteristics: ?[*]const BleGattChrDef = null,
};

const BleGapAdvParams = extern struct {
    conn_mode: u8 = BLE_GAP_CONN_MODE_UND,
    disc_mode: u8 = BLE_GAP_DISC_MODE_GEN,
    itvl_min: u16 = 0,
    itvl_max: u16 = 0,
    channel_map: u8 = 0,
    filter_policy: u8 = 0,
    high_duty_cycle: u8 = 0,
};

const BleGapEventConnect = extern struct {
    status: c_int,
    conn_handle: u16,
};

const BleGapEvent = extern struct {
    type: u8,
    _pad: [3]u8,
    connect: BleGapEventConnect,
};

comptime {
    if (@offsetOf(BleGapEvent, "connect") != 4) @compileError("BleGapEvent.connect offset mismatch");
    if (@offsetOf(BleGapEventConnect, "conn_handle") != 4) @compileError("BleGapEventConnect.conn_handle offset mismatch");
}

const BleGapEventFn = *const fn (*BleGapEvent, ?*anyopaque) callconv(.c) c_int;
const BleHsResetFn = *const fn (c_int) callconv(.c) void;
const BleHsSyncFn = *const fn () callconv(.c) void;

const BleHsCfg = extern struct {
    gatts_register_cb: ?*anyopaque,
    gatts_register_arg: ?*anyopaque,
    sm_flags: [8]u8,
    reset_cb: ?BleHsResetFn,
    sync_cb: ?BleHsSyncFn,
    store_gen_key_cb: ?*anyopaque,
    store_read_cb: ?*anyopaque,
    store_write_cb: ?*anyopaque,
    store_delete_cb: ?*anyopaque,
    store_status_cb: ?*anyopaque,
    store_status_arg: ?*anyopaque,
};

comptime {
    if (@sizeOf(BleHsCfg) != 48) @compileError("BleHsCfg size mismatch");
    if (@offsetOf(BleHsCfg, "reset_cb") != 0x10) @compileError("BleHsCfg.reset_cb offset mismatch");
    if (@offsetOf(BleHsCfg, "sync_cb") != 0x14) @compileError("BleHsCfg.sync_cb offset mismatch");
}

extern var ble_hs_cfg: BleHsCfg;
extern fn nimble_port_init() sys.esp_err_t;
extern fn nimble_port_run() void;
extern fn nimble_port_freertos_init(host_task: *const fn (?*anyopaque) callconv(.c) void) void;
extern fn ble_svc_gap_init() void;
extern fn ble_svc_gatt_init() void;
extern fn ble_svc_gap_device_name_set(name: [*:0]const u8) c_int;
extern fn ble_gatts_count_cfg(defs: [*]const BleGattSvcDef) c_int;
extern fn ble_gatts_add_svcs(defs: [*]const BleGattSvcDef) c_int;
extern fn ble_gatts_notify_custom(conn_handle: u16, att_handle: u16, om: *OsMbuf) c_int;
extern fn ble_hs_mbuf_from_flat(buf: *const anyopaque, len: u16) ?*OsMbuf;
extern fn ble_hs_id_infer_auto(privacy: c_int, out_addr_type: *u8) c_int;
extern fn ble_gap_adv_set_data(data: [*]const u8, data_len: c_int) c_int;
extern fn ble_gap_adv_start(
    own_addr_type: u8,
    direct_addr: ?*const anyopaque,
    duration_ms: i32,
    adv_params: *const BleGapAdvParams,
    cb: ?BleGapEventFn,
    cb_arg: ?*anyopaque,
) c_int;
extern fn ble_gap_adv_stop() c_int;
extern fn os_mbuf_len(om: *const OsMbuf) u16;
extern fn os_mbuf_copydata(om: *const OsMbuf, off: c_int, len: c_int, dst: [*]u8) c_int;
extern fn os_mbuf_append(om: *OsMbuf, data: [*]const u8, len: u16) c_int;

// ======================== GATT 服务表与状态 ========================

const uuid_svc = BleUuid16{ .value = 0xFFF0 };
const uuid_chr_wifi = BleUuid16{ .value = 0xFFF1 };
const uuid_chr_status = BleUuid16{ .value = 0xFFF2 };
const uuid_chr_mood = BleUuid16{ .value = 0xFFF3 };

var own_addr_type: u8 = 0;
var hs_synced: bool = false;
var stack_active: bool = false;
var ble_enabled: bool = false;
var provisioning_mode: bool = false;
var active_conn_handle: u16 = BLE_HS_CONN_HANDLE_NONE;
var status_val_handle: u16 = 0;
var pending_mood_raw: u8 = 0xFF;
var pending_scan_req: bool = false;
var pending_status_notify: bool = false;

const gatt_chrs = [_]BleGattChrDef{
    .{
        .uuid = &uuid_chr_wifi.u,
        .access_cb = onWifiProvisionAccess,
        .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP,
    },
    .{
        .uuid = &uuid_chr_status.u,
        .access_cb = onStatusAccess,
        .flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
        .val_handle = &status_val_handle,
    },
    .{
        .uuid = &uuid_chr_mood.u,
        .access_cb = onMoodAccess,
        .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP,
    },
    .{}, // 结束哨兵
};

const gatt_svcs = [_]BleGattSvcDef{
    .{
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &uuid_svc.u,
        .characteristics = &gatt_chrs,
    },
    .{}, // 结束哨兵
};

/// 按需启动 NimBLE 外设：关闭时不初始化蓝牙控制器，确保 Wi-Fi 运行在 WIFI_PS_NONE (~4ms 极低延迟)
pub fn init(enabled: bool) !void {
    @atomicStore(bool, &ble_enabled, enabled, .release);
    if (!enabled) {
        _ = sys.esp_wifi_set_ps(sys.WIFI_PS_NONE);
        return;
    }
    try startStack();
}

/// 商业同款配网入口：启动高速可发现 BLE 广播 (100ms 间隔)，方便手机/浏览器秒连配网
pub fn enterProvisioning() void {
    @atomicStore(bool, &provisioning_mode, true, .release);
    setEnabled(true);
}

/// 退出配网模式：若用户未显式开启常驻 BLE，则自动关闭广播省电并减少 2.4GHz 干扰
pub fn exitProvisioning(keep_enabled: bool) void {
    @atomicStore(bool, &provisioning_mode, false, .release);
    if (!keep_enabled) {
        setEnabled(false);
    } else if (@atomicLoad(bool, &stack_active, .acquire) and @atomicLoad(bool, &hs_synced, .acquire)) {
        // 切回低功耗慢速广播
        _ = ble_gap_adv_stop();
        startAdvertising();
    }
}

pub fn isProvisioning() bool {
    return @atomicLoad(bool, &provisioning_mode, .acquire);
}

fn startStack() !void {
    if (@atomicLoad(bool, &stack_active, .acquire)) return;
    try idf.err.espCheckError(nimble_port_init());
    _ = sys.esp_coex_preference_set(0); // ESP_COEX_PREFER_WIFI

    ble_hs_cfg.reset_cb = onReset;
    ble_hs_cfg.sync_cb = onSync;

    ble_svc_gap_init();
    ble_svc_gatt_init();

    if (ble_gatts_count_cfg(&gatt_svcs) != 0) return error.BleGattCountFailed;
    if (ble_gatts_add_svcs(&gatt_svcs) != 0) return error.BleGattAddFailed;
    _ = ble_svc_gap_device_name_set(device_name);

    @atomicStore(bool, &stack_active, true, .release);
    nimble_port_freertos_init(bleHostTask);
    log.info("BLE NimBLE 已启动，广播名称: {s} (Service 0xFFF0)", .{device_name});
}

/// 主循环调用：获取手机蓝牙发来的远程表情切换指令
pub fn takePendingMood() ?pet_face.Mood {
    const raw = @atomicRmw(u8, &pending_mood_raw, .Xchg, 0xFF, .acq_rel);
    if (raw == 0xFF) return null;
    return std.enums.fromInt(pet_face.Mood, raw);
}

/// 主循环调用：处理 BLE 发来的异步 Wi-Fi 扫描与状态推送请求（绝不阻塞 NimBLE 回调线程）
pub fn pollTasks() void {
    if (@atomicRmw(bool, &pending_status_notify, .Xchg, false, .acq_rel)) {
        notifyStatus();
    }
    if (@atomicRmw(bool, &pending_scan_req, .Xchg, false, .acq_rel)) {
        runWifiScanAndNotify();
    }
}

/// 通过 GATT 0xFFF2 Notify 主动向已连接的手机/浏览器推送最新 JSON 状态（含局域网 IP）
pub fn notifyStatus() void {
    var buf: [256]u8 = undefined;
    const json = formatStatusJson(&buf);
    sendNotify(json);
}

fn sendNotify(payload: []const u8) void {
    const conn = @atomicLoad(u16, &active_conn_handle, .acquire);
    if (conn == BLE_HS_CONN_HANDLE_NONE or status_val_handle == 0 or payload.len == 0) return;
    const om = ble_hs_mbuf_from_flat(payload.ptr, @intCast(payload.len)) orelse return;
    const rc = ble_gatts_notify_custom(conn, status_val_handle, om);
    if (rc != 0) {
        log.warn("BLE Notify 发送失败: rc={d}", .{rc});
    }
}

fn runWifiScanAndNotify() void {
    var aps: [8]wifi.ScannedAp = @splat(.{});
    const count = wifi.scanNearby(&aps) catch |err| {
        log.warn("BLE 触发 Wi-Fi 扫描失败: {s}", .{@errorName(err)});
        sendNotify("{\"state\":\"scan_failed\"}");
        return;
    };

    var out: [480]u8 = undefined;
    var pos: usize = 0;
    pos = appendSlice(&out, pos, "{\"state\":\"scan_done\",\"aps\":[");
    for (aps[0..count], 0..) |*ap, idx| {
        var item: [80]u8 = undefined;
        var esc_ssid: [64]u8 = undefined;
        const clean_ssid = escapeJsonStr(&esc_ssid, ap.ssidSlice());
        const entry = std.fmt.bufPrint(&item, "{s}{{\"s\":\"{s}\",\"r\":{d},\"o\":{s}}}", .{
            if (idx > 0) "," else "",
            clean_ssid,
            ap.rssi,
            if (ap.open) "true" else "false",
        }) catch break;
        if (pos + entry.len + 4 > out.len) break;
        pos = appendSlice(&out, pos, entry);
    }
    pos = appendSlice(&out, pos, "]}");
    sendNotify(out[0..pos]);
}

fn formatStatusJson(out: []u8) []const u8 {
    var mac: [6]u8 = @splat(0);
    _ = sys.esp_wifi_get_mac(sys.WIFI_IF_STA, &mac);
    var mac_str: [18]u8 = undefined;
    const mac_slice = std.fmt.bufPrint(&mac_str, "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
    }) catch "";

    const st_name: []const u8 = switch (wifi.getState()) {
        .connected => "connected",
        .connecting => "connecting",
        .disconnected => "disconnected",
        .unconfigured => "unconfigured",
    };

    var esc_ssid: [64]u8 = undefined;
    const ssid = escapeJsonStr(&esc_ssid, wifi.getCurrentSsid());
    const ip = wifi.getIpStr();

    return std.fmt.bufPrint(
        out,
        "{{\"state\":\"{s}\",\"ip\":\"{s}\",\"ssid\":\"{s}\",\"mac\":\"{s}\",\"ap\":{s},\"proto\":{d},\"mode\":{d}}}",
        .{
            st_name,
            ip,
            ssid,
            mac_slice,
            if (wifi.isApActive()) "true" else "false",
            @backingInt(config.settings.server_proto),
            @backingInt(config.settings.realtime_mode),
        },
    ) catch "{\"state\":\"error\"}";
}

fn bleHostTask(_: ?*anyopaque) callconv(.c) void {
    nimble_port_run();
}

fn onReset(reason: c_int) callconv(.c) void {
    log.warn("BLE 协议栈复位: reason={d}", .{reason});
}

/// 动态开关蓝牙广播（运行期仅安全启停 GAP 广播，绝不卸载共享 2.4GHz PHY 以免打断 Wi-Fi；开机为关时完全不启动蓝牙控制器）
pub fn setEnabled(enabled: bool) void {
    @atomicStore(bool, &ble_enabled, enabled, .release);
    if (enabled) {
        if (!@atomicLoad(bool, &stack_active, .acquire)) {
            startStack() catch |err| {
                log.warn("动态启动 BLE 失败: {s}", .{@errorName(err)});
            };
        } else if (@atomicLoad(bool, &hs_synced, .acquire)) {
            startAdvertising();
        }
    } else {
        if (@atomicLoad(bool, &stack_active, .acquire) and @atomicLoad(bool, &hs_synced, .acquire)) {
            _ = ble_gap_adv_stop();
            log.info("BLE 广播已停止（重启后将彻底关闭蓝牙控制器以释放零休眠 Wi-Fi）", .{});
        } else {
            _ = sys.esp_wifi_set_ps(sys.WIFI_PS_NONE);
        }
    }
}

pub fn isEnabled() bool {
    return @atomicLoad(bool, &ble_enabled, .acquire);
}

fn onSync() callconv(.c) void {
    if (ble_hs_id_infer_auto(0, &own_addr_type) != 0) {
        log.err("BLE 地址推导失败", .{});
        return;
    }
    @atomicStore(bool, &hs_synced, true, .release);
    if (isEnabled()) {
        startAdvertising();
    }
}

fn startAdvertising() void {
    // 原始 BLE 广播包 (16 字节 <= 31 字节上限):
    // [Flags: 0x06] + [16-bit Service UUID: 0xFFF0] + [Complete Local Name: "MiniBot"]
    const adv_data = [_]u8{
        0x02, 0x01, 0x06,
        0x03, 0x03, 0xF0,
        0xFF, 0x08, 0x09,
        'M',  'i',  'n',
        'i',  'B',  'o',
        't',
    };
    _ = ble_gap_adv_set_data(&adv_data, adv_data.len);

    // 配网模式采用 100ms 快速广播方便秒搜；日常常驻采用 500ms 慢速广播降低 Wi-Fi 干扰
    const fast = isProvisioning();
    var params = BleGapAdvParams{
        .itvl_min = if (fast) 160 else 800,
        .itvl_max = if (fast) 240 else 1280,
    };
    const rc = ble_gap_adv_start(own_addr_type, null, BLE_HS_FOREVER, &params, onGapEvent, null);
    if (rc == 0) {
        log.info("BLE 广播中: {s} ({s})", .{ device_name, if (fast) "配网快扫" else "常规低功耗" });
    } else {
        log.warn("BLE 启动广播失败: rc={d}", .{rc});
    }
}

fn onGapEvent(event: *BleGapEvent, _: ?*anyopaque) callconv(.c) c_int {
    switch (event.type) {
        BLE_GAP_EVENT_CONNECT => {
            if (event.connect.status == 0) {
                @atomicStore(u16, &active_conn_handle, event.connect.conn_handle, .release);
                log.info("手机/浏览器已通过 BLE 连接桌宠 (handle={d})", .{event.connect.conn_handle});
            } else if (isEnabled()) {
                startAdvertising();
            }
        },
        BLE_GAP_EVENT_DISCONNECT => {
            @atomicStore(u16, &active_conn_handle, BLE_HS_CONN_HANDLE_NONE, .release);
            log.info("BLE 连接断开", .{});
            if (isEnabled()) startAdvertising();
        },
        BLE_GAP_EVENT_ADV_COMPLETE => {
            if (isEnabled()) startAdvertising();
        },
        else => {},
    }
    return 0;
}

fn onWifiProvisionAccess(_: u16, _: u16, ctxt: *BleGattAccessCtxt, _: ?*anyopaque) callconv(.c) c_int {
    if (ctxt.op != BLE_GATT_ACCESS_OP_WRITE_CHR) return 0;
    const om = ctxt.om orelse return 0;

    var buf: [512]u8 = undefined;
    const total = @min(@as(usize, os_mbuf_len(om)), buf.len);
    if (total == 0) return 0;
    if (os_mbuf_copydata(om, 0, @intCast(total), &buf) != 0) return 1;

    const payload = std.mem.trim(u8, buf[0..total], " \r\n\t");
    if (payload.len == 0) return 0;

    // 1. 商业级 JSON 配网与指令协议
    if (payload[0] == '{') {
        handleJsonProvision(payload);
        return 0;
    }

    // 2. 兼容旧版纯文本: "SSID\nPASSWORD" 或 "SSID:PASSWORD"
    const sep = std.mem.indexOfAny(u8, payload, "\n:") orelse {
        log.warn("BLE 配网格式错误，请发送 JSON 或 SSID\\nPASSWORD", .{});
        return 0;
    };

    const ssid = std.mem.trim(u8, payload[0..sep], " \r\n\t");
    const pass = std.mem.trim(u8, payload[sep + 1 ..], " \r\n\t");
    if (ssid.len == 0) return 0;

    log.info("收到 BLE Wi-Fi 配网指令: SSID={s}", .{ssid});
    wifi.saveAndConnect(ssid, pass) catch |err| {
        log.err("BLE 配网保存/连接失败: {s}", .{@errorName(err)});
    };
    @atomicStore(bool, &pending_status_notify, true, .release);
    return 0;
}

fn handleJsonProvision(json: []const u8) void {
    var cmd_buf: [24]u8 = undefined;
    const cmd = extractJsonStr(json, "cmd", &cmd_buf) orelse "provision";

    if (std.mem.eql(u8, cmd, "scan")) {
        log.info("收到 BLE Wi-Fi 扫描请求", .{});
        @atomicStore(bool, &pending_scan_req, true, .release);
        return;
    }
    if (std.mem.eql(u8, cmd, "status")) {
        @atomicStore(bool, &pending_status_notify, true, .release);
        return;
    }

    // 支持同时下发 Wi-Fi 凭据与 EchoMe / 小智语音服务配置，实现商业级“一步配网绑定”
    var url_buf: [160]u8 = undefined;
    var tok_buf: [160]u8 = undefined;
    const srv_url = extractJsonStr(json, "server_url", &url_buf);
    const srv_tok = extractJsonStr(json, "server_token", &tok_buf);
    if (srv_url != null or srv_tok != null) {
        const proto_int = extractJsonInt(json, "server_proto") orelse @backingInt(config.settings.server_proto);
        const mode_int = extractJsonInt(json, "realtime_mode") orelse @backingInt(config.settings.realtime_mode);
        const proto = std.enums.fromInt(config.ServerProto, @as(u8, @intCast(@max(0, @min(1, proto_int))))) orelse config.settings.server_proto;
        const rt_mode = std.enums.fromInt(config.RealtimeMode, @as(u8, @intCast(@max(0, @min(1, mode_int))))) orelse config.settings.realtime_mode;
        config.saveServer(proto, rt_mode, srv_url, srv_tok orelse "") catch |err| {
            log.warn("BLE 保存服务配置失败: {s}", .{@errorName(err)});
        };
        voice.requestReconnect();
    }

    var ssid_buf: [33]u8 = undefined;
    var pass_buf: [65]u8 = undefined;
    if (extractJsonStr(json, "ssid", &ssid_buf)) |ssid| {
        if (ssid.len > 0) {
            const pass = extractJsonStr(json, "pass", &pass_buf) orelse "";
            log.info("收到 BLE JSON 配网: SSID={s}", .{ssid});
            wifi.saveAndConnect(ssid, pass) catch |err| {
                log.err("BLE 配网保存/连接失败: {s}", .{@errorName(err)});
            };
        }
    }
    @atomicStore(bool, &pending_status_notify, true, .release);
}

fn onStatusAccess(_: u16, _: u16, ctxt: *BleGattAccessCtxt, _: ?*anyopaque) callconv(.c) c_int {
    if (ctxt.op != BLE_GATT_ACCESS_OP_READ_CHR) return 0;
    const om = ctxt.om orelse return 0;

    var buf: [256]u8 = undefined;
    const status = formatStatusJson(&buf);
    _ = os_mbuf_append(om, status.ptr, @intCast(status.len));
    return 0;
}

fn onMoodAccess(_: u16, _: u16, ctxt: *BleGattAccessCtxt, _: ?*anyopaque) callconv(.c) c_int {
    if (ctxt.op != BLE_GATT_ACCESS_OP_WRITE_CHR) return 0;
    const om = ctxt.om orelse return 0;

    var buf: [32]u8 = undefined;
    const total = @min(@as(usize, os_mbuf_len(om)), buf.len);
    if (total == 0) return 0;
    if (os_mbuf_copydata(om, 0, @intCast(total), &buf) != 0) return 1;

    const cmd = std.mem.trim(u8, buf[0..total], " \r\n\t");
    const parsed: ?pet_face.Mood = if (std.mem.eql(u8, cmd, "idle"))
        .idle
    else if (std.mem.eql(u8, cmd, "happy"))
        .happy
    else if (std.mem.eql(u8, cmd, "angry"))
        .angry
    else if (std.mem.eql(u8, cmd, "shy"))
        .shy
    else if (std.mem.eql(u8, cmd, "shocked"))
        .shocked
    else if (std.mem.eql(u8, cmd, "sleepy"))
        .sleepy
    else if (std.mem.eql(u8, cmd, "thinking"))
        .thinking
    else if (std.mem.eql(u8, cmd, "listening"))
        .listening
    else if (std.mem.eql(u8, cmd, "speaking"))
        .speaking
    else
        null;

    if (parsed) |m| {
        @atomicStore(u8, &pending_mood_raw, @backingInt(m), .release);
        log.info("BLE 远程切换表情 -> {s}", .{@tagName(m)});
    } else {
        log.warn("BLE 未知表情指令: {s}", .{cmd});
    }
    return 0;
}

// ======================== 轻量无分配 JSON 工具 ========================

fn appendSlice(dst: []u8, pos: usize, src: []const u8) usize {
    const avail = dst.len - pos;
    const n = @min(avail, src.len);
    @memcpy(dst[pos .. pos + n], src[0..n]);
    return pos + n;
}

fn escapeJsonStr(out: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    for (src) |c| {
        if (c == '"' or c == '\\') {
            if (n + 2 > out.len) break;
            out[n] = '\\';
            out[n + 1] = c;
            n += 2;
        } else if (c >= 0x20) {
            if (n + 1 > out.len) break;
            out[n] = c;
            n += 1;
        }
    }
    return out[0..n];
}

fn extractJsonStr(json: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var pat_buf: [48]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const kpos = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = kpos + pat.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == ':')) : (i += 1) {}
    if (i >= json.len or json[i] != '"') return null;
    i += 1;
    var n: usize = 0;
    while (i < json.len) : (i += 1) {
        if (json[i] == '\\' and i + 1 < json.len) {
            i += 1;
            if (n < out.len) {
                out[n] = json[i];
                n += 1;
            }
        } else if (json[i] == '"') {
            return out[0..n];
        } else {
            if (n < out.len) {
                out[n] = json[i];
                n += 1;
            }
        }
    }
    return null;
}

fn extractJsonInt(json: []const u8, key: []const u8) ?i32 {
    var pat_buf: [48]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const kpos = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = kpos + pat.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == ':')) : (i += 1) {}
    const start = i;
    if (i < json.len and json[i] == '-') i += 1;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {}
    if (i == start) return null;
    return std.fmt.parseInt(i32, json[start..i], 10) catch null;
}
