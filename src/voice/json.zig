//! 语音协议轻量无分配 JSON 提取与情绪映射

const std = @import("std");
const pet_face = @import("../ui/pet_face.zig");

pub fn extractJsonObject(json: []const u8, key: []const u8) ?[]const u8 {
    var pat_buf: [48]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = idx + pat.len;
    while (i < json.len and (json[i] == ' ' or json[i] == ':')) : (i += 1) {}
    if (i >= json.len or json[i] != '{') return null;
    const begin = i;
    var depth: usize = 0;
    var in_str = false;
    while (i < json.len) : (i += 1) {
        const c = json[i];
        if (in_str) {
            if (c == '\\' and i + 1 < json.len) {
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return json[begin .. i + 1];
        }
    }
    return null;
}

// ======================== 红外与音频工具函数 ========================

pub fn mapEmotion(emo: []const u8) ?pet_face.Mood {
    if (std.mem.eql(u8, emo, "happy") or std.mem.eql(u8, emo, "laughing") or std.mem.eql(u8, emo, "loving")) return .happy;
    if (std.mem.eql(u8, emo, "angry")) return .angry;
    if (std.mem.eql(u8, emo, "embarrassed") or std.mem.eql(u8, emo, "shy")) return .shy;
    if (std.mem.eql(u8, emo, "surprised") or std.mem.eql(u8, emo, "shocked")) return .shocked;
    if (std.mem.eql(u8, emo, "sleepy") or std.mem.eql(u8, emo, "sad")) return .sleepy;
    if (std.mem.eql(u8, emo, "thinking") or std.mem.eql(u8, emo, "confused")) return .thinking;
    if (std.mem.eql(u8, emo, "neutral")) return .idle;
    return null;
}

/// 极简零分配 JSON 字符串字段提取器: `"key":"value"`
pub fn extractJsonStr(json: []const u8, key: []const u8) ?[]const u8 {
    var pat_buf: [48]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = idx + pat.len;
    while (i < json.len and (json[i] == ' ' or json[i] == ':')) : (i += 1) {}
    if (i >= json.len or json[i] != '"') return null;
    i += 1;
    const begin = i;
    while (i < json.len) : (i += 1) {
        if (json[i] == '\\' and i + 1 < json.len) {
            i += 1;
            continue;
        }
        if (json[i] == '"') return json[begin..i];
    }
    return null;
}

/// 极简零分配 JSON 整数字段提取器: `"key":123`
pub fn extractJsonInt(json: []const u8, key: []const u8) ?i32 {
    var pat_buf: [48]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, json, pat) orelse return null;
    var i = idx + pat.len;
    while (i < json.len and (json[i] == ' ' or json[i] == ':')) : (i += 1) {}
    if (i >= json.len) return null;
    const begin = i;
    if (json[i] == '-') i += 1;
    while (i < json.len and json[i] >= '0' and json[i] <= '9') : (i += 1) {}
    if (i == begin) return null;
    return std.fmt.parseInt(i32, json[begin..i], 10) catch null;
}
