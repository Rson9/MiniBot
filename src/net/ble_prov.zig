//! BLE 商业级 JSON 配网指令解析与状态/扫描结果格式化

const std = @import("std");
const sys = @import("../idf_min.zig");
const wifi = @import("wifi.zig");
const config = @import("../storage/config.zig");
const voice = @import("../voice/client.zig");

const log = std.log.scoped(.ble_prov);

pub const ProvisionAction = enum {
    none,
    scan,
    notify_status,
};

pub fn handleJson(json: []const u8) ProvisionAction {
    var cmd_buf: [24]u8 = undefined;
    const cmd = extractJsonStr(json, "cmd", &cmd_buf) orelse "provision";

    if (std.mem.eql(u8, cmd, "scan")) {
        log.info("收到 BLE Wi-Fi 扫描请求", .{});
        return .scan;
    }
    if (std.mem.eql(u8, cmd, "status")) {
        return .notify_status;
    }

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

    var pin_buf: [100]u8 = undefined;
    if (extractJsonStr(json, "cert_sha256", &pin_buf)) |hex| {
        config.saveTlsPin(hex) catch |err| {
            log.warn("BLE 证书指纹格式错误: {s}", .{@errorName(err)});
        };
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
    return .notify_status;
}

pub fn formatScanJson(aps: []const wifi.ScannedAp, out: []u8) []const u8 {
    var pos: usize = 0;
    pos = appendSlice(out, pos, "{\"state\":\"scan_done\",\"aps\":[");
    for (aps, 0..) |*ap, idx| {
        if (idx > 0) pos = appendSlice(out, pos, ",");
        var esc_ssid: [64]u8 = undefined;
        const clean_ssid = escapeJsonStr(&esc_ssid, ap.ssidSlice());
        const item = std.fmt.bufPrint(out[pos..], "{{\"s\":\"{s}\",\"r\":{d},\"o\":{s}}}", .{
            clean_ssid,
            ap.rssi,
            if (ap.open) "true" else "false",
        }) catch break;
        pos += item.len;
    }
    pos = appendSlice(out, pos, "]}");
    return out[0..pos];
}

pub fn formatStatusJson(provisioning: bool, out: []u8) []const u8 {
    var mac: [6]u8 = @splat(0);
    _ = sys.esp_wifi_get_mac(sys.WIFI_IF_STA, &mac);
    const ip = wifi.getIpStr();
    var esc_ssid: [64]u8 = undefined;
    const clean_ssid = escapeJsonStr(&esc_ssid, wifi.getCurrentSsid());
    const st_str = @tagName(wifi.getState());

    const pin_str = if (provisioning) config.settings.webPin() else "";
    if (ip.len > 0) {
        return std.fmt.bufPrint(
            out,
            "{{\"state\":\"{s}\",\"prov\":{s},\"ip\":\"{s}\",\"host\":\"minibot.local\",\"ssid\":\"{s}\",\"mac\":\"{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\",\"url\":\"http://minibot.local/\",\"web_pin\":\"{s}\",\"voice\":{s}}}",
            .{
                st_str,
                if (provisioning) "true" else "false",
                ip,
                clean_ssid,
                mac[0],
                mac[1],
                mac[2],
                mac[3],
                mac[4],
                mac[5],
                pin_str,
                if (voice.isConnected()) "true" else "false",
            },
        ) catch "{}";
    }
    const reason = wifi.getLastDisconnectReason();
    return std.fmt.bufPrint(
        out,
        "{{\"state\":\"{s}\",\"prov\":{s},\"reason\":{d},\"ip\":\"\",\"host\":\"minibot.local\",\"ssid\":\"{s}\",\"mac\":\"{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\",\"web_pin\":\"{s}\",\"voice\":false}}",
        .{
            st_str,
            if (provisioning) "true" else "false",
            reason,
            clean_ssid,
            mac[0],
            mac[1],
            mac[2],
            mac[3],
            mac[4],
            mac[5],
            pin_str,
        },
    ) catch "{}";
}

pub fn appendSlice(dst: []u8, pos: usize, src: []const u8) usize {
    const avail = dst.len - pos;
    const n = @min(avail, src.len);
    @memcpy(dst[pos .. pos + n], src[0..n]);
    return pos + n;
}

pub fn escapeJsonStr(out: []u8, src: []const u8) []const u8 {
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

pub fn extractJsonStr(json: []const u8, key: []const u8, out: []u8) ?[]const u8 {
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

pub fn extractJsonInt(json: []const u8, key: []const u8) ?i32 {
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
