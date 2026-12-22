//! 统一硬件工具注册与执行层 (同时服务小智 MCP 与 OpenAI Realtime Function Calling)
//!
//! 暴露给大模型的 6 个本地硬件工具：
//!   1. get_device_status  - 查询当前亮度、音量及已绑定的红外家电列表
//!   2. set_brightness     - 调节屏幕背光亮度 (0~100)
//!   3. set_volume         - 调节功放音量 (0~100)
//!   4. set_mood           - 切换桌宠屏幕表情
//!   5. control_ac         - 红外控制空调 (开关 / 温度 / 模式 / 风速 / 扫风)
//!   6. control_appliance  - 红外控制电视或风扇按键

const std = @import("std");
const config = @import("../storage/config.zig");
const ir = @import("../drivers/ir.zig");
const pet_face = @import("../ui/pet_face.zig");
const web = @import("../web/server.zig");

const log = std.log.scoped(.tools);

/// 小智 MCP `tools/list` 工具数组 (JSON)
pub const mcp_tools_list_json =
    "[" ++
    "{\"name\":\"get_device_status\",\"description\":\"仅当用户明确询问当前亮度、音量或已绑定了哪些红外家电时才调用；日常闲聊或直接调节设备时严禁调用\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"set_brightness\",\"description\":\"调节MiniBot屏幕亮度(0到100)\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"brightness\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":100}},\"required\":[\"brightness\"]}}," ++
    "{\"name\":\"set_volume\",\"description\":\"调节MiniBot扬声器音量(0到100)\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"volume\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":100}},\"required\":[\"volume\"]}}," ++
    "{\"name\":\"set_mood\",\"description\":\"切换MiniBot屏幕表情\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"mood\":{\"type\":\"string\",\"enum\":[\"idle\",\"happy\",\"angry\",\"shy\",\"shocked\",\"sleepy\",\"thinking\"]}},\"required\":[\"mood\"]}}," ++
    "{\"name\":\"control_ac\",\"description\":\"通过红外控制空调(支持格力gree/美的midea/海尔haier/小米xiaomi/奥克斯aux/大金daikin)\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"brand\":{\"type\":\"string\",\"enum\":[\"gree\",\"midea\",\"haier\",\"xiaomi\",\"aux\",\"daikin\"]},\"power\":{\"type\":\"boolean\"},\"temp\":{\"type\":\"integer\",\"minimum\":16,\"maximum\":30},\"mode\":{\"type\":\"string\",\"enum\":[\"cool\",\"heat\",\"auto\",\"dry\",\"fan\"]},\"fan\":{\"type\":\"string\",\"enum\":[\"auto\",\"low\",\"mid\",\"high\"]},\"swing\":{\"type\":\"boolean\"}},\"required\":[\"power\"]}}," ++
    "{\"name\":\"control_appliance\",\"description\":\"通过红外控制电视(tv)或风扇(fan)按键\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"kind\":{\"type\":\"string\",\"enum\":[\"tv\",\"fan\"]},\"brand\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":7},\"key\":{\"type\":\"string\",\"enum\":[\"power\",\"vol_up\",\"vol_down\",\"mute\",\"ch_up\",\"ch_down\",\"speed\",\"swing\",\"mode\",\"timer\"]}},\"required\":[\"kind\",\"key\"]}}" ++
    "]";

/// OpenAI Realtime `session.update` 的 `tools` 数组 (JSON)
pub const realtime_tools_json =
    "[" ++
    "{\"type\":\"function\",\"name\":\"get_device_status\",\"description\":\"仅当用户明确询问当前亮度、音量或已绑定了哪些红外家电时才调用；日常闲聊或直接调节设备时严禁调用\",\"parameters\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"type\":\"function\",\"name\":\"set_brightness\",\"description\":\"调节MiniBot屏幕亮度(0到100)\",\"parameters\":{\"type\":\"object\",\"properties\":{\"brightness\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":100}},\"required\":[\"brightness\"]}}," ++
    "{\"type\":\"function\",\"name\":\"set_volume\",\"description\":\"调节MiniBot扬声器音量(0到100)\",\"parameters\":{\"type\":\"object\",\"properties\":{\"volume\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":100}},\"required\":[\"volume\"]}}," ++
    "{\"type\":\"function\",\"name\":\"set_mood\",\"description\":\"切换MiniBot屏幕表情\",\"parameters\":{\"type\":\"object\",\"properties\":{\"mood\":{\"type\":\"string\",\"enum\":[\"idle\",\"happy\",\"angry\",\"shy\",\"shocked\",\"sleepy\",\"thinking\"]}},\"required\":[\"mood\"]}}," ++
    "{\"type\":\"function\",\"name\":\"control_ac\",\"description\":\"通过红外控制空调(支持格力gree/美的midea/海尔haier/小米xiaomi/奥克斯aux/大金daikin)\",\"parameters\":{\"type\":\"object\",\"properties\":{\"brand\":{\"type\":\"string\",\"enum\":[\"gree\",\"midea\",\"haier\",\"xiaomi\",\"aux\",\"daikin\"]},\"power\":{\"type\":\"boolean\"},\"temp\":{\"type\":\"integer\",\"minimum\":16,\"maximum\":30},\"mode\":{\"type\":\"string\",\"enum\":[\"cool\",\"heat\",\"auto\",\"dry\",\"fan\"]},\"fan\":{\"type\":\"string\",\"enum\":[\"auto\",\"low\",\"mid\",\"high\"]},\"swing\":{\"type\":\"boolean\"}},\"required\":[\"power\"]}}," ++
    "{\"type\":\"function\",\"name\":\"control_appliance\",\"description\":\"通过红外控制电视(tv)或风扇(fan)按键\",\"parameters\":{\"type\":\"object\",\"properties\":{\"kind\":{\"type\":\"string\",\"enum\":[\"tv\",\"fan\"]},\"brand\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":7},\"key\":{\"type\":\"string\",\"enum\":[\"power\",\"vol_up\",\"vol_down\",\"mute\",\"ch_up\",\"ch_down\",\"speed\",\"swing\",\"mode\",\"timer\"]}},\"required\":[\"kind\",\"key\"]}}" ++
    "]";

pub const ExecResult = struct {
    text: []const u8,
    mood: ?pet_face.Mood = null,
};

/// 执行指定工具（自动兼容原始 JSON 对象或 Realtime 转义后的 arguments 字符串）
pub fn execute(
    name: []const u8,
    args_raw: []const u8,
    ir_dev: ?*const ir.IrTransceiver,
    out_buf: []u8,
) ExecResult {
    // 反转义 Realtime 的 \" 字符串，使两种协议走同一套解析逻辑
    var unesc_buf: [512]u8 = undefined;
    const args = unescapeJsonString(args_raw, &unesc_buf);

    log.info("AI 调用设备工具: {s}({s})", .{ name, args });

    if (std.mem.eql(u8, name, "get_device_status")) {
        return execGetStatus(out_buf);
    }
    if (std.mem.eql(u8, name, "set_brightness")) {
        const val = std.math.clamp(findInt(args, "brightness") orelse 80, 0, 100);
        web.requestBrightness(@intCast(val));
        const txt = std.fmt.bufPrint(out_buf, "已将屏幕亮度调节为 {d}%", .{val}) catch "亮度已调节";
        return .{ .text = txt, .mood = .happy };
    }
    if (std.mem.eql(u8, name, "set_volume")) {
        const val = std.math.clamp(findInt(args, "volume") orelse 80, 0, 100);
        web.requestVolume(@intCast(val));
        const txt = std.fmt.bufPrint(out_buf, "已将音量调节为 {d}%", .{val}) catch "音量已调节";
        return .{ .text = txt, .mood = .happy };
    }
    if (std.mem.eql(u8, name, "set_mood")) {
        const m_str = findStr(args, "mood") orelse "happy";
        const mood = parseMood(m_str) orelse .happy;
        const txt = std.fmt.bufPrint(out_buf, "已切换表情为 {s}", .{@tagName(mood)}) catch "表情已切换";
        return .{ .text = txt, .mood = mood };
    }
    if (std.mem.eql(u8, name, "control_ac")) {
        return execControlAc(args, ir_dev, out_buf);
    }
    if (std.mem.eql(u8, name, "control_appliance")) {
        return execControlAppliance(args, ir_dev, out_buf);
    }

    const txt = std.fmt.bufPrint(out_buf, "未知工具: {s}", .{name}) catch "未知工具";
    return .{ .text = txt };
}

fn execGetStatus(out_buf: []u8) ExecResult {
    var pos: usize = 0;
    appendFmt(out_buf, &pos, "当前亮度:{d}%, 音量:{d}%, 已绑定红外设备:", .{
        config.settings.brightness,
        config.settings.volume,
    });
    var cnt: usize = 0;
    for (&config.ir_devices) |*dev| {
        if (dev.used == 0) continue;
        if (cnt > 0) appendSlice(out_buf, &pos, "、");
        const kind_name = switch (dev.kind) {
            0 => "空调",
            1 => "电视",
            else => "风扇",
        };
        appendFmt(out_buf, &pos, "{s}({s},brand={d})", .{ dev.nameSlice(), kind_name, dev.brand });
        cnt += 1;
    }
    if (cnt == 0) appendSlice(out_buf, &pos, "无");
    return .{ .text = out_buf[0..pos] };
}

fn execControlAc(args: []const u8, ir_dev: ?*const ir.IrTransceiver, out_buf: []u8) ExecResult {
    const dev = ir_dev orelse return .{ .text = "红外发射器未就绪" };

    // 优先使用参数指定品牌，否则自动匹配用户绑定的第一台空调品牌，默认格力
    var brand: ir.AcBrand = .gree;
    if (findStr(args, "brand")) |b_str| {
        brand = parseAcBrand(b_str) orelse .gree;
    } else if (findInt(args, "brand")) |b_int| {
        brand = std.enums.fromInt(ir.AcBrand, @as(u8, @intCast(std.math.clamp(b_int, 0, 5)))) orelse .gree;
    } else {
        for (&config.ir_devices) |*d| {
            if (d.used != 0 and d.kind == 0) {
                brand = std.enums.fromInt(ir.AcBrand, d.brand) orelse .gree;
                break;
            }
        }
    }

    const power = findBool(args, "power") orelse true;
    const temp: u8 = @intCast(std.math.clamp(findInt(args, "temp") orelse 26, 16, 30));
    const mode: ir.AcMode = if (findStr(args, "mode")) |ms| parseAcMode(ms) else .cool;
    const fan: ir.AcFan = if (findStr(args, "fan")) |fs| parseAcFan(fs) else .auto;
    const swing = findBool(args, "swing") orelse false;

    dev.sendAc(brand, .{
        .power = power,
        .temp = temp,
        .mode = mode,
        .fan = fan,
        .swing = swing,
    });

    const txt = if (power)
        std.fmt.bufPrint(out_buf, "已发送{s}空调红外: 开机 {d}度 {s}模式", .{ @tagName(brand), temp, @tagName(mode) }) catch "空调已开启"
    else
        std.fmt.bufPrint(out_buf, "已发送{s}空调红外: 关机", .{@tagName(brand)}) catch "空调已关闭";
    return .{ .text = txt, .mood = .happy };
}

fn execControlAppliance(args: []const u8, ir_dev: ?*const ir.IrTransceiver, out_buf: []u8) ExecResult {
    const dev = ir_dev orelse return .{ .text = "红外发射器未就绪" };
    const kind_str = findStr(args, "kind") orelse "tv";
    const kind: ir.DeviceKind = if (std.mem.eql(u8, kind_str, "fan")) .fan else .tv;

    var brand_u8: u8 = 0;
    if (findInt(args, "brand")) |bi| {
        brand_u8 = @intCast(std.math.clamp(bi, 0, 7));
    } else {
        const want_k: u8 = if (kind == .fan) 2 else 1;
        for (&config.ir_devices) |*d| {
            if (d.used != 0 and d.kind == want_k) {
                brand_u8 = d.brand;
                break;
            }
        }
    }

    const key_str = findStr(args, "key") orelse "power";
    const key = parsePresetKey(key_str);
    dev.sendPresetKey(kind, brand_u8, key);

    const txt = std.fmt.bufPrint(out_buf, "已发送{s}红外按键: {s}", .{ kind_str, @tagName(key) }) catch "红外指令已发送";
    return .{ .text = txt, .mood = .happy };
}

// ======================== 轻量零分配参数解析 ========================

fn unescapeJsonString(raw: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    var o: usize = 0;
    while (i < raw.len and o < out.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const next = raw[i + 1];
            if (next == '"' or next == '\\' or next == '/') {
                out[o] = next;
                o += 1;
                i += 2;
                continue;
            }
        }
        out[o] = raw[i];
        o += 1;
        i += 1;
    }
    return out[0..o];
}

fn findKeyValueStart(json: []const u8, key: []const u8) ?usize {
    var pat: [40]u8 = undefined;
    const needle = std.fmt.bufPrint(&pat, "\"{s}\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, json, needle) orelse return null;
    var i = idx + needle.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == ':')) : (i += 1) {}
    return if (i < json.len) i else null;
}

fn findStr(json: []const u8, key: []const u8) ?[]const u8 {
    var i = findKeyValueStart(json, key) orelse return null;
    if (json[i] != '"') return null;
    i += 1;
    const start_pos = i;
    while (i < json.len and json[i] != '"') : (i += 1) {}
    return json[start_pos..i];
}

fn findInt(json: []const u8, key: []const u8) ?i32 {
    var i = findKeyValueStart(json, key) orelse return null;
    if (json[i] == '"') i += 1;
    const start_pos = i;
    if (i < json.len and json[i] == '-') i += 1;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {}
    if (i == start_pos) return null;
    return std.fmt.parseInt(i32, json[start_pos..i], 10) catch null;
}

fn findBool(json: []const u8, key: []const u8) ?bool {
    const i = findKeyValueStart(json, key) orelse return null;
    const rest = json[i..];
    if (std.mem.startsWith(u8, rest, "true") or std.mem.startsWith(u8, rest, "1")) return true;
    if (std.mem.startsWith(u8, rest, "false") or std.mem.startsWith(u8, rest, "0")) return false;
    return null;
}

fn parseMood(s: []const u8) ?pet_face.Mood {
    if (std.mem.eql(u8, s, "idle")) return .idle;
    if (std.mem.eql(u8, s, "happy")) return .happy;
    if (std.mem.eql(u8, s, "angry")) return .angry;
    if (std.mem.eql(u8, s, "shy")) return .shy;
    if (std.mem.eql(u8, s, "shocked") or std.mem.eql(u8, s, "surprised")) return .shocked;
    if (std.mem.eql(u8, s, "sleepy") or std.mem.eql(u8, s, "sad")) return .sleepy;
    if (std.mem.eql(u8, s, "thinking") or std.mem.eql(u8, s, "curious")) return .thinking;
    return null;
}

fn parseAcBrand(s: []const u8) ?ir.AcBrand {
    if (std.mem.eql(u8, s, "gree")) return .gree;
    if (std.mem.eql(u8, s, "midea")) return .midea;
    if (std.mem.eql(u8, s, "haier")) return .haier;
    if (std.mem.eql(u8, s, "xiaomi")) return .xiaomi;
    if (std.mem.eql(u8, s, "aux")) return .aux;
    if (std.mem.eql(u8, s, "daikin")) return .daikin;
    return null;
}

fn parseAcMode(s: []const u8) ir.AcMode {
    if (std.mem.eql(u8, s, "heat")) return .heat;
    if (std.mem.eql(u8, s, "auto")) return .auto;
    if (std.mem.eql(u8, s, "dry")) return .dry;
    if (std.mem.eql(u8, s, "fan")) return .fan;
    return .cool;
}

fn parseAcFan(s: []const u8) ir.AcFan {
    if (std.mem.eql(u8, s, "low")) return .low;
    if (std.mem.eql(u8, s, "mid")) return .mid;
    if (std.mem.eql(u8, s, "high")) return .high;
    return .auto;
}

fn parsePresetKey(s: []const u8) ir.PresetKey {
    if (std.mem.eql(u8, s, "vol_up")) return .vol_up;
    if (std.mem.eql(u8, s, "vol_down")) return .vol_down;
    if (std.mem.eql(u8, s, "mute")) return .mute;
    if (std.mem.eql(u8, s, "ch_up")) return .ch_up;
    if (std.mem.eql(u8, s, "ch_down")) return .ch_down;
    if (std.mem.eql(u8, s, "speed")) return .speed;
    if (std.mem.eql(u8, s, "swing")) return .swing;
    if (std.mem.eql(u8, s, "mode")) return .mode;
    if (std.mem.eql(u8, s, "timer")) return .timer;
    return .power;
}

fn appendSlice(out: []u8, pos: *usize, s: []const u8) void {
    const avail = out.len - pos.*;
    const n = @min(avail, s.len);
    @memcpy(out[pos.* .. pos.* + n], s[0..n]);
    pos.* += n;
}

fn appendFmt(out: []u8, pos: *usize, comptime fmt: []const u8, args: anytype) void {
    const res = std.fmt.bufPrint(out[pos.*..], fmt, args) catch return;
    pos.* += res.len;
}
