//! 纯 Zig 蓝牙 BLE 服务 (基于 ESP-IDF v6.1.1 NimBLE 协议栈)
//!
//! 广播名: MiniBot
//! 自定义 GATT 服务 UUID: 0xFFF0
//!   - 0xFFF1 (Write) : Wi-Fi 配网，写入 "SSID\nPASSWORD" 或 "SSID:PASSWORD" 自动保存到 NVS 并联网
//!   - 0xFFF2 (Read)  : 查询联网状态与 IP（如 "CONNECTED:192.168.1.105" / "UNCONFIGURED"）
//!   - 0xFFF3 (Write) : 远程切换桌宠表情（idle / happy / angry / shy / shocked / sleepy / thinking / listening / speaking）

const std = @import("std");
const idf = @import("esp_idf");
const wifi = @import("wifi.zig");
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

const BLE_GAP_CONN_MODE_UND: u8 = 2;
const BLE_GAP_DISC_MODE_GEN: u8 = 2;

const BLE_GAP_EVENT_CONNECT: u8 = 0;
const BLE_GAP_EVENT_DISCONNECT: u8 = 1;
const BLE_GAP_EVENT_ADV_COMPLETE: u8 = 9;
const BLE_HS_FOREVER: i32 = std.math.maxInt(i32);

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

const BleGapEvent = extern struct {
    type: u8,
};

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
extern fn nimble_port_init() idf.sys.esp_err_t;
extern fn nimble_port_run() void;
extern fn nimble_port_freertos_init(host_task: *const fn (?*anyopaque) callconv(.c) void) void;
extern fn ble_svc_gap_init() void;
extern fn ble_svc_gatt_init() void;
extern fn ble_svc_gap_device_name_set(name: [*:0]const u8) c_int;
extern fn ble_gatts_count_cfg(defs: [*]const BleGattSvcDef) c_int;
extern fn ble_gatts_add_svcs(defs: [*]const BleGattSvcDef) c_int;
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
var pending_mood_raw: u8 = 0xFF;

const gatt_chrs = [_]BleGattChrDef{
    .{
        .uuid = &uuid_chr_wifi.u,
        .access_cb = onWifiProvisionAccess,
        .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP,
    },
    .{
        .uuid = &uuid_chr_status.u,
        .access_cb = onStatusAccess,
        .flags = BLE_GATT_CHR_F_READ,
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

/// 按需启动 NimBLE 外设：关闭时不初始化蓝牙控制器，确保 Wi-Fi 运行在 WIFI_PS_NONE (~2ms 极低延迟)
pub fn init(enabled: bool) !void {
    @atomicStore(bool, &ble_enabled, enabled, .release);
    if (!enabled) {
        _ = idf.sys.esp_wifi_set_ps(idf.sys.WIFI_PS_NONE);
        return;
    }
    try startStack();
}

fn startStack() !void {
    if (@atomicLoad(bool, &stack_active, .acquire)) return;
    try idf.err.espCheckError(nimble_port_init());
    _ = idf.sys.esp_coex_preference_set(0); // ESP_COEX_PREFER_WIFI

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
            _ = idf.sys.esp_wifi_set_ps(idf.sys.WIFI_PS_NONE);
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
    // 原始 BLE 广播包 (21 字节 <= 31 字节上限):
    // [Flags: 0x06] + [16-bit Service UUID: 0xFFF0] + [Complete Local Name: "MiniBot"]
    const adv_data = [_]u8{
        0x02, 0x01, 0x06,
        0x03, 0x03, 0xF0, 0xFF,
        0x0D, 0x09, 'E',  'S',  'P', '3', '2', '-', 'Z', 'i', 'g', 'P', 'e', 't',
    };
    _ = ble_gap_adv_set_data(&adv_data, adv_data.len);

    var params = BleGapAdvParams{
        .itvl_min = 800, // 500ms 低功耗慢速广播，减少与 Wi-Fi 争抢天线
        .itvl_max = 1280, // 800ms
    };
    const rc = ble_gap_adv_start(own_addr_type, null, BLE_HS_FOREVER, &params, onGapEvent, null);
    if (rc == 0) {
        log.info("BLE 广播中: {s}", .{device_name});
    } else {
        log.warn("BLE 启动广播失败: rc={d}", .{rc});
    }
}

fn onGapEvent(event: *BleGapEvent, _: ?*anyopaque) callconv(.c) c_int {
    switch (event.type) {
        BLE_GAP_EVENT_CONNECT => log.info("手机已通过 BLE 连接桌宠", .{}),
        BLE_GAP_EVENT_DISCONNECT => {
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

    var buf: [100]u8 = undefined;
    const total = @min(@as(usize, os_mbuf_len(om)), buf.len);
    if (total == 0) return 0;
    if (os_mbuf_copydata(om, 0, @intCast(total), &buf) != 0) return 1;

    const payload = std.mem.trim(u8, buf[0..total], " \r\n\t");
    const sep = std.mem.indexOfAny(u8, payload, "\n:") orelse {
        log.warn("BLE 配网格式错误，请发送 SSID\\nPASSWORD 或 SSID:PASSWORD", .{});
        return 0;
    };

    const ssid = std.mem.trim(u8, payload[0..sep], " \r\n\t");
    const pass = std.mem.trim(u8, payload[sep + 1 ..], " \r\n\t");
    if (ssid.len == 0) return 0;

    log.info("收到 BLE Wi-Fi 配网指令: SSID={s}", .{ssid});
    wifi.saveAndConnect(ssid, pass) catch |err| {
        log.err("BLE 配网保存/连接失败: {s}", .{@errorName(err)});
    };
    return 0;
}

fn onStatusAccess(_: u16, _: u16, ctxt: *BleGattAccessCtxt, _: ?*anyopaque) callconv(.c) c_int {
    if (ctxt.op != BLE_GATT_ACCESS_OP_READ_CHR) return 0;
    const om = ctxt.om orelse return 0;

    var buf: [64]u8 = undefined;
    const status = wifi.formatStatus(&buf);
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
        @atomicStore(u8, &pending_mood_raw, @intFromEnum(m), .release);
        log.info("BLE 远程切换表情 -> {s}", .{@tagName(m)});
    } else {
        log.warn("BLE 未知表情指令: {s}", .{cmd});
    }
    return 0;
}
