//! 小智 (Xiaozhi) WebSocket 协议处理、Opus 打包与 MCP 工具桥接

const std = @import("std");
const config = @import("../storage/config.zig");
const opus = @import("../audio/opus.zig");
const ir = @import("../drivers/ir.zig");
const tools = @import("tools.zig");
const ws_mod = @import("../net/ws.zig");
const client = @import("client.zig");
const json_util = @import("json.zig");

const log = std.log.scoped(.voice);
pub const TransportHandle = *ws_mod.WsClient;

const extractJsonStr = json_util.extractJsonStr;
const extractJsonInt = json_util.extractJsonInt;
const extractJsonObject = json_util.extractJsonObject;
const mapEmotion = json_util.mapEmotion;

fn wsSendText(ws: TransportHandle, data: []const u8) bool {
    return ws.sendText(data);
}
fn wsSendBinary(ws: TransportHandle, data: []const u8) bool {
    return ws.sendBinary(data);
}
fn pushMood(m: @import("../ui/pet_face.zig").Mood) void {
    client.pushMood(m);
}

pub fn handleXiaozhiJson(
    ws: TransportHandle,
    tx_buf: []u8,
    json: []const u8,
    session_id: *[64]u8,
    session_id_len: *usize,
    speaking: *bool,
) void {
    const msg_type = extractJsonStr(json, "type") orelse return;

    if (std.mem.eql(u8, msg_type, "mcp")) {
        handleXiaozhiMcp(ws, tx_buf, session_id[0..session_id_len.*], json);
        return;
    }

    if (std.mem.eql(u8, msg_type, "hello")) {
        if (extractJsonStr(json, "session_id")) |sid| {
            const n = @min(sid.len, session_id.len);
            @memcpy(session_id[0..n], sid[0..n]);
            session_id_len.* = n;
            log.info("小智握手成功 (session={s})", .{sid});
        }
        pushMood(.happy);
        return;
    }

    if (std.mem.eql(u8, msg_type, "tts")) {
        if (extractJsonStr(json, "state")) |st| {
            if (std.mem.eql(u8, st, "start") or std.mem.eql(u8, st, "sentence_start")) {
                if (client.g_audio) |snd| snd.allowPlayback();
                speaking.* = true;
                pushMood(.speaking);
            } else if (std.mem.eql(u8, st, "stop")) {
                speaking.* = false;
                if (client.g_audio) |snd| snd.finishPlaybackTurn();
            }
        }
        return;
    }

    if (std.mem.eql(u8, msg_type, "llm")) {
        if (extractJsonStr(json, "emotion")) |emo| {
            if (mapEmotion(emo)) |m| pushMood(m);
        }
        return;
    }

    // 支持服务端下发红外家电控制指令: {"type":"ir","kind":"ac","brand":0,"power":1,"temp":26,"mode":0}
    if (std.mem.eql(u8, msg_type, "ir")) {
        dispatchIrCommand(json);
    }
}

fn handleXiaozhiMcp(ws: TransportHandle, tx_buf: []u8, sid: []const u8, json: []const u8) void {
    const method = extractJsonStr(json, "method") orelse return;
    const req_id = extractJsonInt(json, "id") orelse return; // 通知类消息 (如 notifications/initialized) 无 id，不回复

    if (std.mem.eql(u8, method, "initialize")) {
        const resp = std.fmt.bufPrint(
            tx_buf,
            "{{\"session_id\":\"{s}\",\"type\":\"mcp\",\"payload\":{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"MiniBot\",\"version\":\"1.0.0\"}}}}}}}}",
            .{ sid, req_id },
        ) catch return;
        _ = wsSendText(ws, resp);
        return;
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        const resp = std.fmt.bufPrint(
            tx_buf,
            "{{\"session_id\":\"{s}\",\"type\":\"mcp\",\"payload\":{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"tools\":{s}}}}}}}",
            .{ sid, req_id, tools.mcp_tools_list_json },
        ) catch return;
        _ = wsSendText(ws, resp);
        return;
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const name = extractJsonStr(json, "name") orelse return;
        const args = extractJsonObject(json, "arguments") orelse "{}";
        var res_buf: [256]u8 = undefined;
        const exec = tools.execute(name, args, client.g_ir, &res_buf);
        if (exec.mood) |m| pushMood(m);
        const resp = std.fmt.bufPrint(
            tx_buf,
            "{{\"session_id\":\"{s}\",\"type\":\"mcp\",\"payload\":{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}}}",
            .{ sid, req_id, exec.text },
        ) catch return;
        _ = wsSendText(ws, resp);
    }
}

/// 提取 JSON 嵌套对象字段: `"key":{...}`
pub fn dispatchIrCommand(json: []const u8) void {
    const ir_dev = client.g_ir orelse return;
    const brand_u8: u8 = @intCast(extractJsonInt(json, "brand") orelse 0);
    const kind_str = extractJsonStr(json, "kind") orelse "ac";

    if (std.mem.eql(u8, kind_str, "ac")) {
        const brand = std.enums.fromInt(ir.AcBrand, brand_u8) orelse .gree;
        const power = (extractJsonInt(json, "power") orelse 1) != 0;
        const temp: u8 = @intCast(std.math.clamp(extractJsonInt(json, "temp") orelse 26, 16, 30));
        const mode = std.enums.fromInt(ir.AcMode, @as(u8, @intCast(extractJsonInt(json, "mode") orelse 0))) orelse .cool;
        const fan = std.enums.fromInt(ir.AcFan, @as(u8, @intCast(extractJsonInt(json, "fan") orelse 0))) orelse .auto;
        const swing = (extractJsonInt(json, "swing") orelse 0) != 0;
        ir_dev.sendAc(brand, .{ .power = power, .temp = temp, .mode = mode, .fan = fan, .swing = swing });
        log.info("语音触发空调红外: brand={s}, power={}, temp={d}", .{ @tagName(brand), power, temp });
    } else {
        const kind: ir.DeviceKind = if (std.mem.eql(u8, kind_str, "fan")) .fan else .tv;
        const key = std.enums.fromInt(ir.PresetKey, @as(u8, @intCast(extractJsonInt(json, "key") orelse 0))) orelse .power;
        ir_dev.sendPresetKey(kind, brand_u8, key);
        log.info("语音触发家电红外: kind={s}, brand={d}, key={s}", .{ @tagName(kind), brand_u8, @tagName(key) });
    }
    pushMood(.happy);
}

pub fn sendXiaozhiOpus(
    ws: TransportHandle,
    enc: *opus.Encoder,
    acc: []i16,
    acc_fill: *usize,
    out_buf: []u8,
    samples: []const i16,
) bool {
    var idx: usize = 0;
    while (idx < samples.len) {
        const need = acc.len - acc_fill.*;
        const take = @min(need, samples.len - idx);
        @memcpy(acc[acc_fill.* .. acc_fill.* + take], samples[idx .. idx + take]);
        acc_fill.* += take;
        idx += take;

        if (acc_fill.* == acc.len) {
            acc_fill.* = 0;
            if (enc.encode(acc, out_buf)) |pkt| {
                if (!wsSendBinary(ws, pkt)) return false;
            }
        }
    }
    return true;
}
