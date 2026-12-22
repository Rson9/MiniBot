//! 桌宠统一配置中心 & NVS 持久化存储
//!
//! NVS 命名空间:
//!   - "pet_cfg"  : 蓝牙开关、亮度、音量、语音服务协议/地址/Token
//!   - "ir_devs"  : 已绑定的红外家电列表 (供服务端/AI 语音控制)
//!   - "ir_slots" : 自定义红外学习槽位 (兜底小众家电)

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const ir = @import("ir.zig");
const kws = @import("kws.zig");

const log = std.log.scoped(.cfg);

const ns_cfg = "pet_cfg";
const ns_ir = "ir_slots";
const ns_dev = "ir_devs";
const ns_wake = "wake_cfg";

pub const max_ir_slots = 8;
pub const max_ir_devices = 8;
pub const max_ir_symbols = 128;

pub const ServerProto = enum(u8) {
    xiaozhi = 0, // 小智 AI WebSocket 协议
    realtime = 1, // OpenAI Realtime / 兼容实时语音协议
};

pub const RealtimeMode = enum(u8) {
    pipeline = 0, // 三段式引擎 (ASR + LLM + TTS)
    realtime = 1, // 原生端到端全双工语音模型 (如 MOSS-Live / OpenAI Realtime)
};

pub const Settings = struct {
    ble_enabled: bool = false, // 默认关闭 BLE 让 Wi-Fi 独占 2.4GHz 射频 (WIFI_PS_NONE 2ms 低延迟语音)
    brightness: u8 = 100, // 0..100
    volume: u8 = 80, // 0..100
    server_proto: ServerProto = .xiaozhi,
    realtime_mode: RealtimeMode = .pipeline,
    server_url: [160]u8 = @splat(0),
    server_url_len: usize = 0,
    server_token: [160]u8 = @splat(0),
    server_token_len: usize = 0,

    pub fn serverUrl(self: *const Settings) []const u8 {
        return self.server_url[0..self.server_url_len];
    }
    pub fn serverToken(self: *const Settings) []const u8 {
        return self.server_token[0..self.server_token_len];
    }
};

pub const IrSlot = extern struct {
    used: u8 = 0,
    name_len: u8 = 0,
    sym_count: u16 = 0,
    name: [24]u8 = @splat(0),
    symbols: [max_ir_symbols]u32 = @splat(0),

    pub fn nameSlice(self: *const IrSlot) []const u8 {
        const n = @min(@as(usize, self.name_len), self.name.len);
        return self.name[0..n];
    }
};

pub const IrDevice = extern struct {
    used: u8 = 0,
    kind: u8 = 0, // 0=ac, 1=tv, 2=fan
    brand: u8 = 0,
    name_len: u8 = 0,
    name: [24]u8 = @splat(0),

    pub fn nameSlice(self: *const IrDevice) []const u8 {
        const n = @min(@as(usize, self.name_len), self.name.len);
        return self.name[0..n];
    }
};

pub var settings: Settings = .{};
pub var ir_slots: [max_ir_slots]IrSlot = @splat(.{});
pub var ir_devices: [max_ir_devices]IrDevice = @splat(.{});
pub var wake_templates: [kws.max_templates]kws.WakeTemplate = @splat(.{});

pub fn wakeTemplateCount() usize {
    var cnt: usize = 0;
    for (&wake_templates) |*t| {
        if (t.used != 0) cnt += 1;
    }
    return cnt;
}

/// 开机从 NVS 加载全部配置和红外设备
pub fn loadAll() void {
    var h: sys.nvs_handle_t = 0;
    if (sys.nvs_open(ns_cfg, sys.NVS_READONLY, &h) == sys.ESP_OK) {
        defer sys.nvs_close(h);

        var flags: [5]u8 = .{ 0, 100, 80, 0, 0 };
        var flen: usize = flags.len;
        if (sys.nvs_get_blob(h, "basic", &flags, &flen) == sys.ESP_OK and flen >= 3) {
            settings.ble_enabled = (flags[0] != 0);
            settings.brightness = @min(flags[1], 100);
            settings.volume = @min(flags[2], 100);
            if (flen >= 4) {
                settings.server_proto = std.enums.fromInt(ServerProto, flags[3]) orelse .xiaozhi;
            }
            if (flen >= 5) {
                settings.realtime_mode = std.enums.fromInt(RealtimeMode, flags[4]) orelse .pipeline;
            }
        }

        loadStr(h, "srv_url", &settings.server_url, &settings.server_url_len);
        loadStr(h, "srv_tok", &settings.server_token, &settings.server_token_len);
    }

    var ih: sys.nvs_handle_t = 0;
    if (sys.nvs_open(ns_ir, sys.NVS_READONLY, &ih) == sys.ESP_OK) {
        defer sys.nvs_close(ih);
        for (0..max_ir_slots) |idx| {
            const key = [2:0]u8{ 's', @intCast('0' + idx) };
            var blen: usize = @sizeOf(IrSlot);
            _ = sys.nvs_get_blob(ih, &key, &ir_slots[idx], &blen);
        }
    }

    var dh: sys.nvs_handle_t = 0;
    if (sys.nvs_open(ns_dev, sys.NVS_READONLY, &dh) == sys.ESP_OK) {
        defer sys.nvs_close(dh);
        var dloaded: usize = 0;
        for (0..max_ir_devices) |idx| {
            const key = [2:0]u8{ 'd', @intCast('0' + idx) };
            var blen: usize = @sizeOf(IrDevice);
            if (sys.nvs_get_blob(dh, &key, &ir_devices[idx], &blen) == sys.ESP_OK and blen == @sizeOf(IrDevice)) {
                if (ir_devices[idx].used != 0) dloaded += 1;
            }
        }
        if (dloaded > 0) log.info("已加载 {d} 个红外家电", .{dloaded});
    }

    var wh: sys.nvs_handle_t = 0;
    if (sys.nvs_open(ns_wake, sys.NVS_READONLY, &wh) == sys.ESP_OK) {
        defer sys.nvs_close(wh);
        var wloaded: usize = 0;
        for (0..kws.max_templates) |idx| {
            const key = [2:0]u8{ 'w', @intCast('0' + idx) };
            var blen: usize = @sizeOf(kws.WakeTemplate);
            if (sys.nvs_get_blob(wh, &key, &wake_templates[idx], &blen) == sys.ESP_OK and blen == @sizeOf(kws.WakeTemplate)) {
                if (wake_templates[idx].used != 0) wloaded += 1;
            }
        }
        if (wloaded > 0) log.info("已加载 {d} 条离线自定义唤醒词模板", .{wloaded});
    }

    log.info("配置就绪: BLE={s}, 亮度={d}%, 音量={d}%, 协议={s}({s})", .{
        if (settings.ble_enabled) "开" else "关",
        settings.brightness,
        settings.volume,
        @tagName(settings.server_proto),
        @tagName(settings.realtime_mode),
    });
}

/// 保存基础参数 (BLE / 亮度 / 音量 / 协议 / 引擎模式)
pub fn saveBasic() !void {
    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_cfg, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);

    const flags = [_]u8{
        if (settings.ble_enabled) 1 else 0,
        settings.brightness,
        settings.volume,
        @intFromEnum(settings.server_proto),
        @intFromEnum(settings.realtime_mode),
    };
    try idf.err.espCheckError(sys.nvs_set_blob(h, "basic", &flags, flags.len));
    try idf.err.espCheckError(sys.nvs_commit(h));
}

/// 保存语音服务端配置 (协议 / Realtime 引擎模式 / 地址 / Token)
pub fn saveServer(proto: ServerProto, rt_mode: RealtimeMode, url: ?[]const u8, token: []const u8) !void {
    settings.server_proto = proto;
    settings.realtime_mode = rt_mode;
    if (url) |u| {
        copyField(&settings.server_url, &settings.server_url_len, u);
    }
    if (token.len > 0) {
        copyField(&settings.server_token, &settings.server_token_len, token);
    }

    try saveBasic();
    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_cfg, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);
    try saveStr(h, "srv_url", settings.serverUrl());
    try saveStr(h, "srv_tok", settings.serverToken());
    try idf.err.espCheckError(sys.nvs_commit(h));
    log.info("服务配置已保存: proto={s}, mode={s}, url={s}", .{ @tagName(proto), @tagName(rt_mode), settings.serverUrl() });
}

/// 保存红外学习到的原始波形到指定槽位 (0..7)
pub fn saveIrSlot(slot_idx: usize, name: []const u8, syms: []const ir.Symbol) !void {
    if (slot_idx >= max_ir_slots) return error.InvalidIrSlot;
    var slot = IrSlot{};
    slot.used = 1;
    const nlen = @min(name.len, slot.name.len);
    @memcpy(slot.name[0..nlen], name[0..nlen]);
    slot.name_len = @intCast(nlen);

    const cnt = @min(syms.len, max_ir_symbols);
    slot.sym_count = @intCast(cnt);
    for (0..cnt) |i| {
        slot.symbols[i] = @bitCast(syms[i]);
    }
    ir_slots[slot_idx] = slot;

    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_ir, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);

    const key = [2:0]u8{ 's', @intCast('0' + slot_idx) };
    try idf.err.espCheckError(sys.nvs_set_blob(h, &key, &ir_slots[slot_idx], @sizeOf(IrSlot)));
    try idf.err.espCheckError(sys.nvs_commit(h));
}

/// 删除指定红外槽位
pub fn deleteIrSlot(slot_idx: usize) !void {
    if (slot_idx >= max_ir_slots) return error.InvalidIrSlot;
    ir_slots[slot_idx] = .{};

    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_ir, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);

    const key = [2:0]u8{ 's', @intCast('0' + slot_idx) };
    _ = sys.nvs_erase_key(h, &key);
    _ = sys.nvs_commit(h);
}

/// 添加一个已配对的家电设备（供服务端/AI 语音控制）
pub fn addIrDevice(kind: u8, brand: u8, name: []const u8) !usize {
    var slot_idx: ?usize = null;
    for (0..max_ir_devices) |i| {
        if (ir_devices[i].used == 0) {
            slot_idx = i;
            break;
        }
    }
    const idx = slot_idx orelse return error.DeviceListFull;
    var dev = IrDevice{ .used = 1, .kind = kind, .brand = brand };
    const nlen = @min(name.len, dev.name.len);
    @memcpy(dev.name[0..nlen], name[0..nlen]);
    dev.name_len = @intCast(nlen);
    ir_devices[idx] = dev;

    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_dev, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);
    const key = [2:0]u8{ 'd', @intCast('0' + idx) };
    try idf.err.espCheckError(sys.nvs_set_blob(h, &key, &ir_devices[idx], @sizeOf(IrDevice)));
    try idf.err.espCheckError(sys.nvs_commit(h));
    return idx;
}

/// 删除已配对的家电设备
pub fn deleteIrDevice(idx: usize) !void {
    if (idx >= max_ir_devices) return error.InvalidIrSlot;
    ir_devices[idx] = .{};

    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_dev, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);
    const key = [2:0]u8{ 'd', @intCast('0' + idx) };
    _ = sys.nvs_erase_key(h, &key);
    _ = sys.nvs_commit(h);
}

/// 保存一条自定义唤醒词模板 (idx: 0..2) 到 NVS
pub fn saveWakeTemplate(idx: usize, tmpl: kws.WakeTemplate) !void {
    if (idx >= kws.max_templates) return error.InvalidWakeSlot;
    wake_templates[idx] = tmpl;

    var h: sys.nvs_handle_t = 0;
    try idf.err.espCheckError(sys.nvs_open(ns_wake, sys.NVS_READWRITE, &h));
    defer sys.nvs_close(h);
    const key = [2:0]u8{ 'w', @intCast('0' + idx) };
    try idf.err.espCheckError(sys.nvs_set_blob(h, &key, &wake_templates[idx], @sizeOf(kws.WakeTemplate)));
    try idf.err.espCheckError(sys.nvs_commit(h));
    log.info("已保存唤醒词模板 #{d} ({d} 帧)", .{ idx + 1, tmpl.frame_count });
}

/// 清空全部自定义唤醒词模板
pub fn clearWakeTemplates() void {
    wake_templates = @splat(.{});
    var h: sys.nvs_handle_t = 0;
    if (sys.nvs_open(ns_wake, sys.NVS_READWRITE, &h) == sys.ESP_OK) {
        defer sys.nvs_close(h);
        _ = sys.nvs_erase_all(h);
        _ = sys.nvs_commit(h);
    }
    log.info("已清空自定义唤醒词", .{});
}

/// 清空整个 NVS 分区（恢复出厂设置）
pub fn factoryReset() void {
    log.warn("执行恢复出厂设置，正在清空 NVS...", .{});
    _ = sys.nvs_flash_erase();
    sys.esp_restart();
}

fn copyField(dst: []u8, dst_len: *usize, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    dst_len.* = n;
}

fn loadStr(h: sys.nvs_handle_t, key: [*:0]const u8, dst: []u8, dst_len: *usize) void {
    var len: usize = dst.len;
    if (sys.nvs_get_str(h, key, dst.ptr, &len) == sys.ESP_OK and len > 0) {
        dst_len.* = len - 1;
    }
}

fn saveStr(h: sys.nvs_handle_t, key: [*:0]const u8, val: []const u8) !void {
    var tmp: [200]u8 = @splat(0);
    const n = @min(val.len, tmp.len - 1);
    @memcpy(tmp[0..n], val[0..n]);
    try idf.err.espCheckError(sys.nvs_set_str(h, key, &tmp));
}
