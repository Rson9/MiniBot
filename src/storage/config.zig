//! 桌宠统一配置中心 & 纯 Zig Flash KV 持久化存储 (零 NVS 依赖)
//!
//! KV 键空间:
//!   - "basic" / "srv_url" / "srv_tok" : 蓝牙开关、亮度、音量、语音服务协议/地址/Token
//!   - "ir_d0".."ir_d7"                : 已绑定的红外家电列表 (供服务端/AI 语音控制)
//!   - "ir_s0".."ir_s7"                : 自定义红外学习槽位
//!   - "wake_0".."wake_2"              : 离线自定义唤醒词模板

const std = @import("std");
const hal_sys = @import("../hal/sys.zig");
const kv = @import("kv.zig");
const ir = @import("../drivers/ir.zig");
const kws = @import("../audio/kws.zig");

const log = std.log.scoped(.cfg);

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

/// 开机从纯 Zig Flash KV 加载全部配置和红外设备
pub fn loadAll() void {
    var flags: [5]u8 = .{ 0, 100, 80, 0, 0 };
    if (kv.get("basic", &flags)) |flen| {
        if (flen >= 3) {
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
    }

    loadStr("srv_url", &settings.server_url, &settings.server_url_len);
    loadStr("srv_tok", &settings.server_token, &settings.server_token_len);

    for (0..max_ir_slots) |idx| {
        const key = [5]u8{ 'i', 'r', '_', 's', @intCast('0' + idx) };
        _ = kv.get(&key, std.mem.asBytes(&ir_slots[idx]));
    }

    var dloaded: usize = 0;
    for (0..max_ir_devices) |idx| {
        const key = [5]u8{ 'i', 'r', '_', 'd', @intCast('0' + idx) };
        if (kv.get(&key, std.mem.asBytes(&ir_devices[idx]))) |blen| {
            if (blen == @sizeOf(IrDevice) and ir_devices[idx].used != 0) dloaded += 1;
        }
    }
    if (dloaded > 0) log.info("已加载 {d} 个红外家电", .{dloaded});

    var wloaded: usize = 0;
    for (0..kws.max_templates) |idx| {
        const key = [6]u8{ 'w', 'a', 'k', 'e', '_', @intCast('0' + idx) };
        if (kv.get(&key, std.mem.asBytes(&wake_templates[idx]))) |blen| {
            if (blen == @sizeOf(kws.WakeTemplate) and wake_templates[idx].used != 0) wloaded += 1;
        }
    }
    if (wloaded > 0) log.info("已加载 {d} 条离线自定义唤醒词模板", .{wloaded});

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
    const flags = [_]u8{
        if (settings.ble_enabled) 1 else 0,
        settings.brightness,
        settings.volume,
        @backingInt(settings.server_proto),
        @backingInt(settings.realtime_mode),
    };
    try kv.set("basic", &flags);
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
    try kv.set("srv_url", settings.serverUrl());
    try kv.set("srv_tok", settings.serverToken());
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

    const key = [5]u8{ 'i', 'r', '_', 's', @intCast('0' + slot_idx) };
    try kv.set(&key, std.mem.asBytes(&ir_slots[slot_idx]));
}

/// 删除指定红外槽位
pub fn deleteIrSlot(slot_idx: usize) !void {
    if (slot_idx >= max_ir_slots) return error.InvalidIrSlot;
    ir_slots[slot_idx] = .{};

    const key = [5]u8{ 'i', 'r', '_', 's', @intCast('0' + slot_idx) };
    try kv.delete(&key);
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

    const key = [5]u8{ 'i', 'r', '_', 'd', @intCast('0' + idx) };
    try kv.set(&key, std.mem.asBytes(&ir_devices[idx]));
    return idx;
}

/// 删除已配对的家电设备
pub fn deleteIrDevice(idx: usize) !void {
    if (idx >= max_ir_devices) return error.InvalidIrSlot;
    ir_devices[idx] = .{};

    const key = [5]u8{ 'i', 'r', '_', 'd', @intCast('0' + idx) };
    try kv.delete(&key);
}

/// 保存一条自定义唤醒词模板 (idx: 0..2) 到 Flash KV
pub fn saveWakeTemplate(idx: usize, tmpl: kws.WakeTemplate) !void {
    if (idx >= kws.max_templates) return error.InvalidWakeSlot;
    wake_templates[idx] = tmpl;

    const key = [6]u8{ 'w', 'a', 'k', 'e', '_', @intCast('0' + idx) };
    try kv.set(&key, std.mem.asBytes(&wake_templates[idx]));
    log.info("已保存唤醒词模板 #{d} ({d} 帧)", .{ idx + 1, tmpl.frame_count });
}

/// 清空全部自定义唤醒词模板
pub fn clearWakeTemplates() void {
    wake_templates = @splat(.{});
    kv.deletePrefix("wake_");
    log.info("已清空自定义唤醒词", .{});
}

/// 清空整个 Flash KV 分区（恢复出厂设置）
pub fn factoryReset() void {
    log.warn("执行恢复出厂设置，正在清空 Flash KV...", .{});
    kv.eraseAll() catch {};
    hal_sys.reboot();
}

fn copyField(dst: []u8, dst_len: *usize, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    dst_len.* = n;
}

fn loadStr(key: []const u8, dst: []u8, dst_len: *usize) void {
    if (kv.get(key, dst[0 .. dst.len - 1])) |len| {
        dst[len] = 0;
        dst_len.* = len;
    }
}
