//! 纯 Zig 全功能内嵌 Web 管理控制台 + Captive Portal 配网弹窗服务器
//!
//! 管理范围:
//!   1. Wi-Fi 配网 / 热点开关 / 蓝牙广播开关
//!   2. 屏幕 PWM 亮度 (0-100%) / 音量 (0-100%) / 9 种表情实时互动
//!   3. 万能红外遥控中心 (8 个可命名槽位：一键学习原始波形 -> NVS -> 一键发射/删除 + NEC 测试)
//!   4. AI 语音参数配置 (API 地址 / Key / 模型 / 人设提示词持久化)
//!   5. 系统维护 (实时内存/运行时间、一键重启、恢复出厂设置)

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const wifi = @import("wifi.zig");
const ble = @import("ble.zig");
const voice = @import("voice.zig");
const kws_cnn = @import("kws_cnn.zig");
const config = @import("config.zig");
const pet_face = @import("pet_face.zig");

const log = std.log.scoped(.web);

// ======================== lwIP Socket ABI ========================

const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const SOCK_DGRAM: c_int = 2;
const SOL_SOCKET: c_int = 0xfff;
const SO_REUSEADDR: c_int = 0x0004;
const SO_SNDTIMEO: c_int = 0x1005;
const SO_RCVTIMEO: c_int = 0x1006;

const Timeval = extern struct {
    tv_sec: i64 = 2,
    tv_usec: i32 = 0,
};

const SockAddrIn = extern struct {
    sin_len: u8 = 16,
    sin_family: u8 = AF_INET,
    sin_port: u16 = 0,
    sin_addr: u32 = 0,
    sin_zero: [8]u8 = @splat(0),
};

extern fn lwip_socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern fn lwip_setsockopt(s: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
extern fn lwip_bind(s: c_int, name: *const SockAddrIn, namelen: u32) c_int;
extern fn lwip_listen(s: c_int, backlog: c_int) c_int;
extern fn lwip_accept(s: c_int, addr: ?*SockAddrIn, addrlen: ?*u32) c_int;
extern fn lwip_recv(s: c_int, mem: [*]u8, len: usize, flags: c_int) isize;
extern fn lwip_send(s: c_int, data: [*]const u8, size: usize, flags: c_int) isize;
extern fn lwip_recvfrom(s: c_int, mem: [*]u8, len: usize, flags: c_int, from: ?*SockAddrIn, fromlen: ?*u32) isize;
extern fn lwip_sendto(s: c_int, data: [*]const u8, size: usize, flags: c_int, to: *const SockAddrIn, tolen: u32) isize;
extern fn lwip_close(s: c_int) c_int;

inline fn htons(v: u16) u16 {
    return @byteSwap(v);
}

// ======================== 与主循环的原子指令队列 ========================

pub const IrNecCmd = struct {
    addr: u8,
    cmd: u8,
};

pub const IrLearnReq = struct {
    slot: usize,
    name: []const u8,
};

pub const SysAction = enum(u8) {
    none = 0,
    reboot = 1,
    factory_reset = 2,
};

pub const IrTestCmd = struct {
    kind: u8,
    brand: u8,
};

var current_mood_raw: u8 = @intFromEnum(pet_face.Mood.idle);
var pending_mood_raw: u8 = 0xFF;
var pending_brightness_raw: u8 = 0xFF;
var pending_volume_beep: bool = false;
var pending_basic_save: bool = false;
var pending_ir_slot: u8 = 0xFF;
var pending_ir_nec: u32 = 0;
var pending_ir_test: u32 = 0;
var pending_sys_action: u8 = 0;

var learn_req_slot: u8 = 0xFF;
var learn_req_name: [24]u8 = @splat(0);
var learn_req_name_len: usize = 0;
var learning_active_slot: i8 = -1;
var uptime_seconds: u32 = 0;
var last_reset_reason: i32 = 0;

pub fn setResetReason(r: i32) void {
    @atomicStore(i32, &last_reset_reason, r, .release);
}

pub fn resetReasonName(r: i32) []const u8 {
    return switch (r) {
        sys.ESP_RST_POWERON => "poweron",
        sys.ESP_RST_EXT => "ext_pin",
        sys.ESP_RST_SW => "software",
        sys.ESP_RST_PANIC => "panic",
        sys.ESP_RST_INT_WDT => "int_wdt",
        sys.ESP_RST_TASK_WDT => "task_wdt",
        sys.ESP_RST_WDT => "other_wdt",
        sys.ESP_RST_DEEPSLEEP => "deepsleep",
        sys.ESP_RST_BROWNOUT => "brownout",
        sys.ESP_RST_USB => "usb",
        sys.ESP_RST_PWR_GLITCH => "pwr_glitch",
        sys.ESP_RST_CPU_LOCKUP => "cpu_lockup",
        else => "unknown",
    };
}

pub fn setCurrentMood(m: pet_face.Mood) void {
    @atomicStore(u8, &current_mood_raw, @intFromEnum(m), .release);
}

pub fn setUptimeSeconds(sec: u32) void {
    @atomicStore(u32, &uptime_seconds, sec, .release);
}

pub fn setLearningSlot(slot: i8) void {
    @atomicStore(i8, &learning_active_slot, slot, .release);
}

pub fn takePendingMood() ?pet_face.Mood {
    const raw = @atomicRmw(u8, &pending_mood_raw, .Xchg, 0xFF, .acq_rel);
    if (raw == 0xFF) return null;
    return std.enums.fromInt(pet_face.Mood, raw);
}

pub fn takePendingBrightness() ?u8 {
    const raw = @atomicRmw(u8, &pending_brightness_raw, .Xchg, 0xFF, .acq_rel);
    return if (raw == 0xFF) null else raw;
}

/// 供语音/MCP/FC 工具实时调节屏幕亮度并触发延迟 NVS 落盘
pub fn requestBrightness(val: u8) void {
    const clamped = @min(val, 100);
    config.settings.brightness = clamped;
    @atomicStore(u8, &pending_brightness_raw, clamped, .release);
    @atomicStore(bool, &pending_basic_save, true, .release);
}

/// 供语音/MCP/FC 工具实时调节音量并触发提示音与延迟 NVS 落盘
pub fn requestVolume(val: u8) void {
    const clamped = @min(val, 100);
    config.settings.volume = clamped;
    @atomicStore(bool, &pending_volume_beep, true, .release);
    @atomicStore(bool, &pending_basic_save, true, .release);
}

pub fn takePendingVolumeBeep() bool {
    return @atomicRmw(bool, &pending_volume_beep, .Xchg, false, .acq_rel);
}

pub fn takePendingBasicSave() bool {
    return @atomicRmw(bool, &pending_basic_save, .Xchg, false, .acq_rel);
}

pub fn takePendingIrSlot() ?usize {
    const raw = @atomicRmw(u8, &pending_ir_slot, .Xchg, 0xFF, .acq_rel);
    return if (raw == 0xFF) null else @as(usize, raw);
}

pub fn takePendingIrNec() ?IrNecCmd {
    const val = @atomicRmw(u32, &pending_ir_nec, .Xchg, 0, .acq_rel);
    if ((val & 0x10000) == 0) return null;
    return .{
        .addr = @truncate((val >> 8) & 0xFF),
        .cmd = @truncate(val & 0xFF),
    };
}

pub fn takePendingIrTest() ?IrTestCmd {
    const val = @atomicRmw(u32, &pending_ir_test, .Xchg, 0, .acq_rel);
    if ((val & 0x10000) == 0) return null;
    return .{
        .kind = @truncate((val >> 8) & 0xFF),
        .brand = @truncate(val & 0xFF),
    };
}

pub fn takePendingLearn(name_out: *[24]u8) ?IrLearnReq {
    const raw = @atomicRmw(u8, &learn_req_slot, .Xchg, 0xFF, .acq_rel);
    if (raw == 0xFF) return null;
    const n = @min(learn_req_name_len, name_out.len);
    @memcpy(name_out[0..n], learn_req_name[0..n]);
    return .{
        .slot = raw,
        .name = name_out[0..n],
    };
}

pub fn takePendingSysAction() SysAction {
    const raw = @atomicRmw(u8, &pending_sys_action, .Xchg, 0, .acq_rel);
    return std.enums.fromInt(SysAction, raw) orelse .none;
}

/// 启动内嵌 HTTP 控制台 (端口 80) 与 Captive Portal DNS (端口 53)
pub fn start() !void {
    _ = try idf.rtos.Task.create(httpServerTask, "zig_http", 16384, null, 4);
    _ = try idf.rtos.Task.create(dnsServerTask, "zig_dns", 4096, null, 3);
    log.info("全功能 Web 控制台已启动 (HTTP :80 + Captive DNS :53)", .{});
}

// 静态缓冲区（放 BSS，零任务栈占用）
var http_req_buf: [2048]u8 = undefined;
var http_json_buf: [2560]u8 = undefined;
var http_scan_aps: [12]wifi.ScannedAp = undefined;

// ======================== HTTP 服务器任务 ========================

fn httpServerTask(_: ?*anyopaque) callconv(.c) void {
    const srv = lwip_socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        log.err("创建 HTTP socket 失败", .{});
        return;
    }

    const opt: c_int = 1;
    _ = lwip_setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, @sizeOf(c_int));

    var addr = SockAddrIn{ .sin_port = htons(80), .sin_addr = 0 };
    if (lwip_bind(srv, &addr, @sizeOf(SockAddrIn)) < 0 or lwip_listen(srv, 4) < 0) {
        log.err("监听 HTTP 80 端口失败", .{});
        _ = lwip_close(srv);
        return;
    }
    log.info("HTTP :80 监听就绪", .{});

    while (true) {
        const client = lwip_accept(srv, null, null);
        if (client < 0) {
            idf.rtos.Task.delayMs(50);
            continue;
        }
        const tv = Timeval{ .tv_sec = 2, .tv_usec = 0 };
        _ = lwip_setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, @sizeOf(Timeval));
        _ = lwip_setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, @sizeOf(Timeval));
        handleHttpClient(client, &http_req_buf);
        _ = lwip_close(client);
    }
}

fn handleHttpClient(fd: c_int, buf: []u8) void {
    const n = lwip_recv(fd, buf.ptr, buf.len - 1, 0);
    if (n <= 0) return;
    const req = buf[0..@intCast(n)];

    const line_end = std.mem.indexOf(u8, req, "\r\n") orelse return;
    var parts = std.mem.tokenizeScalar(u8, req[0..line_end], ' ');
    const method = parts.next() orelse return;
    const full_path = parts.next() orelse return;
    const path = if (std.mem.indexOfScalar(u8, full_path, '?')) |q| full_path[0..q] else full_path;
    const body = if (std.mem.indexOf(u8, req, "\r\n\r\n")) |idx| req[idx + 4 ..] else "";
    log.info("HTTP {s} {s}", .{ method, path });

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/")) {
        sendResponse(fd, "200 OK", "text/html; charset=utf-8", index_html);
        return;
    }

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/status")) {
        const json = buildStatusJson(&http_json_buf);
        sendResponse(fd, "200 OK", "application/json", json);
        return;
    }

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/api/wifi/scan")) {
        const cnt = wifi.scanNearby(&http_scan_aps) catch {
            sendResponse(fd, "500 Internal Server Error", "application/json", "{\"aps\":[]}");
            return;
        };
        var pos: usize = 0;
        appendSlice(&http_json_buf, &pos, "{\"aps\":[");
        for (0..cnt) |idx| {
            if (idx > 0) appendSlice(&http_json_buf, &pos, ",");
            appendSlice(&http_json_buf, &pos, "{\"ssid\":\"");
            appendJsonEscaped(&http_json_buf, &pos, http_scan_aps[idx].ssidSlice());
            appendFmt(&http_json_buf, &pos, "\",\"rssi\":{d},\"open\":{s}}}", .{
                http_scan_aps[idx].rssi,
                if (http_scan_aps[idx].open) "true" else "false",
            });
        }
        appendSlice(&http_json_buf, &pos, "]}");
        sendResponse(fd, "200 OK", "application/json", http_json_buf[0..pos]);
        return;
    }

    if (std.mem.eql(u8, method, "POST")) {
        if (std.mem.eql(u8, path, "/api/wifi")) {
            var ssid_raw: [64]u8 = undefined;
            var pass_raw: [128]u8 = undefined;
            const ssid = extractFormField(body, "ssid", &ssid_raw) orelse {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false,\"msg\":\"请输入 Wi-Fi 名称\"}");
                return;
            };
            const pass = extractFormField(body, "pass", &pass_raw) orelse "";
            wifi.saveAndConnect(ssid, pass) catch {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false,\"msg\":\"保存或连接失败\"}");
                return;
            };
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"已保存，正在连接 Wi-Fi...\"}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ap")) {
            var v_buf: [8]u8 = undefined;
            const on = std.mem.eql(u8, extractFormField(body, "on", &v_buf) orelse "0", "1");
            if (on) {
                wifi.startProvisioningAp() catch {};
            } else {
                wifi.stopProvisioningAp();
            }
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ble")) {
            var v_buf: [8]u8 = undefined;
            const on = std.mem.eql(u8, extractFormField(body, "on", &v_buf) orelse "1", "1");
            config.settings.ble_enabled = on;
            ble.setEnabled(on);
            config.saveBasic() catch {};
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/display")) {
            var b_buf: [8]u8 = undefined;
            var v_buf: [8]u8 = undefined;
            if (extractFormField(body, "brightness", &b_buf)) |bs| {
                const val = @min(std.fmt.parseInt(u8, bs, 10) catch 100, 100);
                config.settings.brightness = val;
                @atomicStore(u8, &pending_brightness_raw, val, .release);
            }
            if (extractFormField(body, "volume", &v_buf)) |vs| {
                const new_vol = @min(std.fmt.parseInt(u8, vs, 10) catch 80, 100);
                if (new_vol != config.settings.volume) {
                    config.settings.volume = new_vol;
                    @atomicStore(bool, &pending_volume_beep, true, .release);
                }
            }
            @atomicStore(bool, &pending_basic_save, true, .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/mood")) {
            var m_buf: [32]u8 = undefined;
            const m_str = extractFormField(body, "mood", &m_buf) orelse "";
            if (parseMood(m_str)) |m| {
                @atomicStore(u8, &pending_mood_raw, @intFromEnum(m), .release);
                sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            } else {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false}");
            }
            return;
        }

        if (std.mem.eql(u8, path, "/api/say")) {
            var t_buf: [128]u8 = undefined;
            const txt = extractFormField(body, "text", &t_buf) orelse "";
            if (voice.requestSay(txt)) {
                sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            } else {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false,\"msg\":\"语音服务未连接\"}");
            }
            return;
        }

        if (std.mem.eql(u8, path, "/api/ptt")) {
            voice.toggleListen();
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/learn")) {
            var s_buf: [8]u8 = undefined;
            var n_buf: [32]u8 = undefined;
            const slot = std.fmt.parseInt(u8, extractFormField(body, "slot", &s_buf) orelse "0", 10) catch 0;
            if (slot >= config.max_ir_slots) {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false,\"msg\":\"槽位无效\"}");
                return;
            }
            const name = extractFormField(body, "name", &n_buf) orelse "未命名按键";
            const nlen = @min(name.len, learn_req_name.len);
            @memcpy(learn_req_name[0..nlen], name[0..nlen]);
            learn_req_name_len = nlen;
            @atomicStore(u8, &learn_req_slot, slot, .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"请在 10 秒内对准桌宠按一下遥控器\"}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/send")) {
            var s_buf: [8]u8 = undefined;
            if (extractFormField(body, "slot", &s_buf)) |ss| {
                const slot = std.fmt.parseInt(u8, ss, 10) catch 0xFF;
                if (slot < config.max_ir_slots) {
                    @atomicStore(u8, &pending_ir_slot, slot, .release);
                    sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"已发射学习波形\"}");
                    return;
                }
            }
            var a_buf: [16]u8 = undefined;
            var c_buf: [16]u8 = undefined;
            const addr_val = std.fmt.parseInt(u8, extractFormField(body, "addr", &a_buf) orelse "00", 16) catch 0x00;
            const cmd_val = std.fmt.parseInt(u8, extractFormField(body, "cmd", &c_buf) orelse "45", 16) catch 0x45;
            @atomicStore(u32, &pending_ir_nec, 0x10000 | (@as(u32, addr_val) << 8) | @as(u32, cmd_val), .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"已发射 NEC 红外码\"}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/delete")) {
            var s_buf: [8]u8 = undefined;
            const slot = std.fmt.parseInt(usize, extractFormField(body, "slot", &s_buf) orelse "99", 10) catch 99;
            config.deleteIrSlot(slot) catch {};
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/device/add")) {
            var k_buf: [8]u8 = undefined;
            var b_buf: [8]u8 = undefined;
            var n_buf: [32]u8 = undefined;
            const kind = std.fmt.parseInt(u8, extractFormField(body, "kind", &k_buf) orelse "0", 10) catch 0;
            const brand = std.fmt.parseInt(u8, extractFormField(body, "brand", &b_buf) orelse "0", 10) catch 0;
            const name = extractFormField(body, "name", &n_buf) orelse "家电";
            _ = config.addIrDevice(kind, brand, name) catch {
                sendResponse(fd, "400 Bad Request", "application/json", "{\"ok\":false,\"msg\":\"设备数量已达上限\"}");
                return;
            };
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/device/delete")) {
            var i_buf: [8]u8 = undefined;
            const id = std.fmt.parseInt(usize, extractFormField(body, "id", &i_buf) orelse "99", 10) catch 99;
            config.deleteIrDevice(id) catch {};
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/ir/device/test")) {
            var k_buf: [8]u8 = undefined;
            var b_buf: [8]u8 = undefined;
            const kind = std.fmt.parseInt(u8, extractFormField(body, "kind", &k_buf) orelse "0", 10) catch 0;
            const brand = std.fmt.parseInt(u8, extractFormField(body, "brand", &b_buf) orelse "0", 10) catch 0;
            @atomicStore(u32, &pending_ir_test, 0x10000 | (@as(u32, kind) << 8) | @as(u32, brand), .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/server")) {
            var p_buf: [16]u8 = undefined;
            var m_buf: [16]u8 = undefined;
            var u_buf: [160]u8 = undefined;
            var t_buf: [160]u8 = undefined;
            const proto = if (extractFormField(body, "proto", &p_buf)) |ps|
                (std.enums.fromInt(config.ServerProto, std.fmt.parseInt(u8, ps, 10) catch 0) orelse .xiaozhi)
            else
                config.settings.server_proto;
            const rt_mode = if (extractFormField(body, "rt_mode", &m_buf)) |ms|
                (std.enums.fromInt(config.RealtimeMode, std.fmt.parseInt(u8, ms, 10) catch 0) orelse .pipeline)
            else
                config.settings.realtime_mode;
            const url = extractFormField(body, "url", &u_buf);
            const token = extractFormField(body, "token", &t_buf) orelse "";
            config.saveServer(proto, rt_mode, url, token) catch {
                sendResponse(fd, "500 Internal Server Error", "application/json", "{\"ok\":false}");
                return;
            };
            voice.requestReconnect();
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/wake/enroll")) {
            voice.startWakeEnroll();
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/wake/clear")) {
            voice.cancelWakeEnroll();
            config.clearWakeTemplates();
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/reboot")) {
            @atomicStore(u8, &pending_sys_action, @intFromEnum(SysAction.reboot), .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"设备正在重启...\"}");
            return;
        }

        if (std.mem.eql(u8, path, "/api/factory_reset")) {
            @atomicStore(u8, &pending_sys_action, @intFromEnum(SysAction.factory_reset), .release);
            sendResponse(fd, "200 OK", "application/json", "{\"ok\":true,\"msg\":\"正在清空配置并重启...\"}");
            return;
        }
    }

    if (wifi.isApActive()) {
        const redir = "HTTP/1.1 302 Found\r\nLocation: http://192.168.4.1/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        sendAll(fd, redir);
    } else {
        sendResponse(fd, "404 Not Found", "text/plain", "Not Found");
    }
}

fn buildStatusJson(out: []u8) []const u8 {
    var pos: usize = 0;
    const mood_enum = std.enums.fromInt(pet_face.Mood, @atomicLoad(u8, &current_mood_raw, .acquire)) orelse .idle;
    const heap_kb = sys.esp_get_free_heap_size() / 1024;
    const up_s = @atomicLoad(u32, &uptime_seconds, .acquire);
    const rst_r = @atomicLoad(i32, &last_reset_reason, .acquire);
    const learn_slot = @atomicLoad(i8, &learning_active_slot, .acquire);

    appendFmt(out, &pos, "{{\"wifi\":\"{s}\",\"reset\":\"{s}\",\"ssid\":\"", .{ @tagName(wifi.getState()), resetReasonName(rst_r) });
    appendJsonEscaped(out, &pos, wifi.getCurrentSsid());
    appendFmt(out, &pos, "\",\"ip\":\"{s}\",\"ap\":{s},\"ble\":{s},\"brightness\":{d},\"volume\":{d},\"mood\":\"{s}\",\"heap_kb\":{d},\"uptime_s\":{d},\"ir_learning\":{d},\"server_proto\":{d},\"realtime_mode\":{d},\"server_url\":\"", .{
        wifi.getIpStr(),
        if (wifi.isApActive()) "true" else "false",
        if (ble.isEnabled()) "true" else "false",
        config.settings.brightness,
        config.settings.volume,
        @tagName(mood_enum),
        heap_kb,
        up_s,
        learn_slot,
        @intFromEnum(config.settings.server_proto),
        @intFromEnum(config.settings.realtime_mode),
    });
    appendJsonEscaped(out, &pos, config.settings.serverUrl());
    appendFmt(out, &pos, "\",\"server_has_token\":{s},\"voice_connected\":{s},\"wake_count\":{d},\"wake_enrolling\":{d},\"wake_builtin\":{s},\"ir_slots\":[", .{
        if (config.settings.server_token_len > 0) "true" else "false",
        if (voice.isConnected()) "true" else "false",
        config.wakeTemplateCount(),
        voice.getEnrollStep(),
        if (kws_cnn.isBuiltinReady()) "true" else "false",
    });

    for (0..config.max_ir_slots) |i| {
        if (i > 0) appendSlice(out, &pos, ",");
        const slot = &config.ir_slots[i];
        appendFmt(out, &pos, "{{\"id\":{d},\"used\":{s},\"syms\":{d},\"name\":\"", .{
            i,
            if (slot.used != 0) "true" else "false",
            slot.sym_count,
        });
        appendJsonEscaped(out, &pos, slot.nameSlice());
        appendSlice(out, &pos, "\"}");
    }
    appendSlice(out, &pos, "],\"ir_devices\":[");
    var first_dev = true;
    for (0..config.max_ir_devices) |i| {
        const dev = &config.ir_devices[i];
        if (dev.used == 0) continue;
        if (!first_dev) appendSlice(out, &pos, ",");
        first_dev = false;
        appendFmt(out, &pos, "{{\"id\":{d},\"kind\":{d},\"brand\":{d},\"name\":\"", .{ i, dev.kind, dev.brand });
        appendJsonEscaped(out, &pos, dev.nameSlice());
        appendSlice(out, &pos, "\"}");
    }
    appendSlice(out, &pos, "]}");
    return out[0..pos];
}

fn appendSlice(out: []u8, pos: *usize, s: []const u8) void {
    const avail = out.len - pos.*;
    const n = @min(avail, s.len);
    @memcpy(out[pos.* .. pos.* + n], s[0..n]);
    pos.* += n;
}

fn appendFmt(out: []u8, pos: *usize, comptime fmt: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(out[pos.*..], fmt, args) catch return;
    pos.* += written.len;
}

fn appendJsonEscaped(out: []u8, pos: *usize, s: []const u8) void {
    for (s) |c| {
        switch (c) {
            '"' => appendSlice(out, pos, "\\\""),
            '\\' => appendSlice(out, pos, "\\\\"),
            '\n' => appendSlice(out, pos, "\\n"),
            '\r' => {},
            else => if (c >= 0x20) appendSlice(out, pos, &.{c}),
        }
    }
}

fn sendResponse(fd: c_int, status: []const u8, content_type: []const u8, body: []const u8) void {
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        .{ status, content_type, body.len },
    ) catch return;
    sendAll(fd, hdr);
    sendAll(fd, body);
}

fn sendAll(fd: c_int, data: []const u8) void {
    var sent: usize = 0;
    while (sent < data.len) {
        const chunk = @min(data.len - sent, 1400);
        const n = lwip_send(fd, data.ptr + sent, chunk, 0);
        if (n <= 0) break;
        sent += @intCast(n);
    }
}

// ======================== Captive Portal DNS 服务器 (UDP :53) ========================

fn dnsServerTask(_: ?*anyopaque) callconv(.c) void {
    const sock = lwip_socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) return;

    var addr = SockAddrIn{ .sin_port = htons(53), .sin_addr = 0 };
    if (lwip_bind(sock, &addr, @sizeOf(SockAddrIn)) < 0) {
        _ = lwip_close(sock);
        return;
    }

    var pkt: [256]u8 = undefined;
    var from: SockAddrIn = .{};
    while (true) {
        var from_len: u32 = @sizeOf(SockAddrIn);
        const n = lwip_recvfrom(sock, &pkt, pkt.len - 16, 0, &from, &from_len);
        if (n < 12 or !wifi.isApActive()) continue;
        const len: usize = @intCast(n);

        pkt[2] = 0x81;
        pkt[3] = 0x80;
        pkt[6] = 0x00;
        pkt[7] = 0x01;
        pkt[8] = 0x00;
        pkt[9] = 0x00;
        pkt[10] = 0x00;
        pkt[11] = 0x00;

        const ans = [_]u8{
            0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x3C, 0x00, 0x04,
            192,  168,  4,    1,
        };
        @memcpy(pkt[len .. len + ans.len], &ans);
        _ = lwip_sendto(sock, &pkt, len + ans.len, 0, &from, from_len);
    }
}

// ======================== 表单 URL 解码与解析 ========================

fn extractFormField(body: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, body, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], key)) continue;
        return urlDecode(pair[eq + 1 ..], out);
    }
    return null;
}

fn urlDecode(src: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len and o < out.len) {
        if (src[i] == '+') {
            out[o] = ' ';
            i += 1;
            o += 1;
        } else if (src[i] == '%' and i + 2 < src.len) {
            const hi = hexVal(src[i + 1]);
            const lo = hexVal(src[i + 2]);
            if (hi != null and lo != null) {
                out[o] = (hi.? << 4) | lo.?;
                i += 3;
                o += 1;
                continue;
            }
            out[o] = src[i];
            i += 1;
            o += 1;
        } else {
            out[o] = src[i];
            i += 1;
            o += 1;
        }
    }
    return out[0..o];
}

fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn parseMood(s: []const u8) ?pet_face.Mood {
    if (std.mem.eql(u8, s, "idle")) return .idle;
    if (std.mem.eql(u8, s, "happy")) return .happy;
    if (std.mem.eql(u8, s, "angry")) return .angry;
    if (std.mem.eql(u8, s, "shy")) return .shy;
    if (std.mem.eql(u8, s, "shocked")) return .shocked;
    if (std.mem.eql(u8, s, "sleepy")) return .sleepy;
    if (std.mem.eql(u8, s, "thinking")) return .thinking;
    if (std.mem.eql(u8, s, "listening")) return .listening;
    if (std.mem.eql(u8, s, "speaking")) return .speaking;
    return null;
}

// ======================== 编译期嵌入单页控制台 HTML ========================

const index_html = @embedFile("web_ui.html");
