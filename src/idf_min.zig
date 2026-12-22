//! 极简 ESP-IDF 闭源射频/PSRAM 最小胶水层（~160 行，彻底替代 2.35 MB imports/ 目录）
//!
//! 仅保留无法绕过的芯片闭源二进制接口：
//!   1. Wi-Fi 射频基带与 WPA2/WPA3 (esp_wifi_* / esp_event_* / esp_coex_preference_set)
//!   2. Octal PSRAM 堆分配 (heap_caps_malloc / heap_caps_free / heap_caps_get_free_size)
//!   3. ROM 串口日志输出 (ets_printf)

const std = @import("std");
const builtin = @import("builtin");
const hal_sys = @import("hal/sys.zig");

const is_esp = builtin.os.tag == .freestanding;

// ======================== 错误码 ========================

pub const esp_err_t = c_int;
pub const ESP_OK: esp_err_t = 0;
pub const ESP_ERR_INVALID_STATE: esp_err_t = 0x103;

pub fn check(rc: esp_err_t) !void {
    if (rc != ESP_OK) return error.EspFailed;
}

// ======================== Wi-Fi / Coex / Event Loop C ABI ========================

pub const WIFI_IF_STA: c_int = 0;
pub const WIFI_MODE_STA: c_int = 1;
pub const WIFI_PS_NONE: c_int = 0;
pub const WIFI_AUTH_OPEN: c_uint = 0;

pub const WIFI_EVENT_STA_CONNECTED: i32 = 4;
pub const WIFI_EVENT_STA_DISCONNECTED: i32 = 5;

pub const ESP_COEX_PREFER_WIFI: c_int = 0;
pub const ESP_COEX_PREFER_BT: c_int = 1;
pub const ESP_COEX_PREFER_BALANCE: c_int = 2;

pub const CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM: c_int = 10;
pub const CONFIG_ESP_WIFI_DYNAMIC_RX_BUFFER_NUM: c_int = 32;
pub const CONFIG_ESP_WIFI_TX_BUFFER_TYPE: c_int = 1;
pub const CONFIG_ESP_WIFI_DYNAMIC_TX_BUFFER_NUM: c_int = 32;
pub const WIFI_TASK_STACK_SIZE: c_int = 6144 + 512;
pub const WIFI_RMAC_AUTO_RESET_INTERVAL: u8 = 0;
pub const WIFI_INIT_CONFIG_MAGIC: c_int = 0x1F2F3F4F;
pub const WIFI_FEATURE_CAPS: u64 = (1 << 0) | (1 << 5) | (1 << 7) | (1 << 10) | (1 << 11);

pub const wifi_osi_funcs_t = opaque {};
pub const esp_event_base_t = ?[*:0]const u8;
pub const esp_event_handler_t = *const fn (?*anyopaque, esp_event_base_t, i32, ?*anyopaque) callconv(.c) void;

pub const wpa_crypto_funcs_t = extern struct {
    size: u32 = 0,
    version: u32 = 0,
    ptrs: [11]?*const anyopaque = @splat(null),
};

pub const wifi_init_config_t = extern struct {
    osi_funcs: ?*wifi_osi_funcs_t = null,
    wpa_crypto_funcs: wpa_crypto_funcs_t = .{},
    static_rx_buf_num: c_int = 0,
    dynamic_rx_buf_num: c_int = 0,
    tx_buf_type: c_int = 0,
    static_tx_buf_num: c_int = 0,
    dynamic_tx_buf_num: c_int = 0,
    rx_mgmt_buf_type: c_int = 0,
    rx_mgmt_buf_num: c_int = 0,
    cache_tx_buf_num: c_int = 0,
    csi_enable: c_int = 0,
    ampdu_rx_enable: c_int = 0,
    ampdu_tx_enable: c_int = 0,
    amsdu_tx_enable: c_int = 0,
    nvs_enable: c_int = 0,
    nano_enable: c_int = 0,
    rx_ba_win: c_int = 0,
    wifi_task_core_id: c_int = 0,
    beacon_max_len: c_int = 0,
    mgmt_sbuf_num: c_int = 0,
    feature_caps: u64 = 0,
    sta_disconnected_pm: bool = false,
    espnow_max_encrypt_num: c_int = 0,
    tx_hetb_queue_num: c_int = 0,
    dump_hesigb_enable: bool = false,
    privacy_enhancements: bool = false,
    rmac_auto_reset_int: u8 = 0,
    wifi_task_stack_size: c_int = 0,
    magic: c_int = 0,
};

pub const wifi_sta_config_t = extern struct {
    ssid: [32]u8 = @splat(0),
    password: [64]u8 = @splat(0),
    _rest: [128]u8 = @splat(0),
};

pub const wifi_config_t = extern union {
    sta: wifi_sta_config_t,
    _raw: [256]u8,
};

pub extern var g_wifi_osi_funcs: wifi_osi_funcs_t;
pub extern const g_wifi_default_wpa_crypto_funcs: wpa_crypto_funcs_t;
pub extern const WIFI_EVENT: esp_event_base_t;

pub extern fn esp_event_loop_create_default() esp_err_t;
pub extern fn esp_event_handler_register(base: esp_event_base_t, id: i32, handler: esp_event_handler_t, arg: ?*anyopaque) esp_err_t;

pub extern fn esp_wifi_init(cfg: *const wifi_init_config_t) esp_err_t;
pub extern fn esp_wifi_set_mode(mode: c_int) esp_err_t;
pub extern fn esp_wifi_start() esp_err_t;
pub extern fn esp_wifi_set_ps(ps: c_int) esp_err_t;
pub extern fn esp_wifi_set_config(ifx: c_int, cfg: *wifi_config_t) esp_err_t;
pub extern fn esp_wifi_connect() esp_err_t;
pub extern fn esp_wifi_disconnect() esp_err_t;
pub extern fn esp_wifi_get_mac(ifx: c_int, mac: *[6]u8) esp_err_t;
pub extern fn esp_wifi_scan_start(cfg: ?*const anyopaque, block: bool) esp_err_t;
pub extern fn esp_wifi_scan_get_ap_num(number: *u16) esp_err_t;
pub extern fn esp_wifi_scan_get_ap_record(ap_record: *anyopaque) esp_err_t;
pub extern fn esp_coex_preference_set(prefer: c_int) esp_err_t;
pub extern fn esp_get_free_heap_size() u32;

// ======================== PSRAM 堆分配器 ========================

const MALLOC_CAP_8BIT: u32 = 1 << 2;
const MALLOC_CAP_SPIRAM: u32 = 1 << 10;

extern fn heap_caps_aligned_alloc(alignment: usize, size: usize, caps: u32) ?*anyopaque;
extern fn heap_caps_free(ptr: ?*anyopaque) void;
extern fn heap_caps_get_free_size(caps: u32) usize;

pub const PsramAllocator = struct {
    pub fn allocator() std.mem.Allocator {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    pub fn freeSize() usize {
        if (!is_esp) return 0;
        return heap_caps_get_free_size(MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        if (!is_esp) return null;
        const align_bytes = @max(@as(usize, 4), alignment.toByteUnits());
        const p = heap_caps_aligned_alloc(align_bytes, len, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT) orelse return null;
        return @ptrCast(p);
    }

    fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn freeFn(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        if (!is_esp) return;
        heap_caps_free(memory.ptr);
    }
};

// ======================== ROM 串口日志与崩溃处理 ========================

extern fn ets_printf(fmt: [*:0]const u8, ...) c_int;

pub fn stdLogFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (!is_esp) return;
    const prefix = "[" ++ comptime level.asText() ++ "] (" ++ @tagName(scope) ++ "): ";
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, prefix ++ format ++ "\r\n", args) catch return;
    const n = @min(line.len, buf.len - 1);
    buf[n] = 0;
    _ = ets_printf("%s", &buf);
}

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    if (is_esp) {
        var buf: [192]u8 = undefined;
        const n = @min(msg.len, buf.len - 1);
        @memcpy(buf[0..n], msg[0..n]);
        buf[n] = 0;
        _ = ets_printf("\r\n[PANIC] %s\r\n", &buf);
        // 等待 UART FIFO 把完整 panic 日志刷完再复位
        var i: u32 = 0;
        while (i < 4_000_000) : (i += 1) asm volatile ("" ::: .{ .memory = true });
    }
    hal_sys.reboot();
}
