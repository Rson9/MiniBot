//! 纯 Zig 双协议 AI 语音客户端
//! 复用 ESP-IDF 原生 libtcp_transport.a (esp_transport_ws + mbedTLS + 根证书包)，零手搓 TLS/WS
//!
//! 已对接协议:
//!   1. 小智协议 (Xiaozhi WebSocket): hello / listen / tts / llm emotion / Binary PCM16 / 红外指令
//!   2. OpenAI Realtime 协议 (WebSocket): session.update / input_audio_buffer.append / response.audio.delta / server_vad

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const config = @import("config.zig");
const wifi = @import("wifi.zig");
const ble = @import("ble.zig");
const audio = @import("audio.zig");
const dsp = @import("dsp.zig");
const kws = @import("kws.zig");
const kws_cnn = @import("kws_cnn.zig");
const opus = @import("opus.zig");
const tools = @import("tools.zig");
const pet_face = @import("pet_face.zig");
const ir = @import("ir.zig");

const log = std.log.scoped(.voice);

// ======================== esp_transport_ws / ssl / tcp C ABI ========================

const TransportHandle = ?*anyopaque;
const CrtBundleAttachFn = *const fn (?*anyopaque) callconv(.c) sys.esp_err_t;

const WS_OPCODE_TEXT: c_int = 0x01;
const WS_OPCODE_BINARY: c_int = 0x02;
const WS_OPCODE_CLOSE: c_int = 0x08;
const WS_OPCODE_PING: c_int = 0x09;
const WS_OPCODE_PONG: c_int = 0x0A;
const WS_OPCODE_FIN: c_int = 0x80;

extern fn esp_transport_tcp_init() TransportHandle;
extern fn esp_transport_ssl_init() TransportHandle;
extern fn esp_transport_ssl_crt_bundle_attach(t: TransportHandle, crt_bundle_attach: CrtBundleAttachFn) void;
extern fn esp_crt_bundle_attach(conf: ?*anyopaque) callconv(.c) sys.esp_err_t;
extern fn esp_transport_ws_init(parent: TransportHandle) TransportHandle;
extern fn esp_transport_ws_set_path(t: TransportHandle, path: [*:0]const u8) void;
extern fn esp_transport_ws_set_headers(t: TransportHandle, headers: [*:0]const u8) sys.esp_err_t;
extern fn esp_transport_connect(t: TransportHandle, host: [*:0]const u8, port: c_int, timeout_ms: c_int) c_int;
extern fn esp_transport_read(t: TransportHandle, buffer: [*]u8, len: c_int, timeout_ms: c_int) c_int;
extern fn esp_transport_poll_read(t: TransportHandle, timeout_ms: c_int) c_int;
extern fn esp_transport_ws_send_raw(t: TransportHandle, opcode: c_int, b: [*]const u8, len: c_int, timeout_ms: c_int) c_int;
extern fn esp_transport_ws_get_read_opcode(t: TransportHandle) c_int;
extern fn esp_transport_ws_get_read_payload_len(t: TransportHandle) c_int;
extern fn esp_transport_ws_get_fin_flag(t: TransportHandle) bool;
extern fn esp_transport_get_socket(t: TransportHandle) c_int;
extern fn esp_transport_close(t: TransportHandle) c_int;
extern fn esp_transport_destroy(t: TransportHandle) sys.esp_err_t;
extern fn lwip_setsockopt(s: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;

// ======================== 跨任务共享状态 ========================

var g_audio: ?*audio.Audio = null;
var g_ir: ?*const ir.IrTransceiver = null;
var g_connected: bool = false;
var g_reconnect_req: bool = false;
var g_ptt_toggle: bool = false;
var g_pending_mood: u8 = 0xFF;
var g_enroll_step: i8 = -1; // -1 = 未录制, 0..2 = 正在录第 1..3 遍
var g_say_buf: [128]u8 = @splat(0);
var g_say_len: usize = 0;
var g_say_pending: bool = false;

/// 通过当前已连接的语音会话主动发送一句话触发 AI 语音回复
pub fn requestSay(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0 or !isConnected()) return false;
    const n = @min(trimmed.len, g_say_buf.len);
    @memcpy(g_say_buf[0..n], trimmed[0..n]);
    g_say_len = n;
    @atomicStore(bool, &g_say_pending, true, .release);
    return true;
}

pub fn isConnected() bool {
    return @atomicLoad(bool, &g_connected, .acquire);
}

pub fn getEnrollStep() i8 {
    return @atomicLoad(i8, &g_enroll_step, .acquire);
}

/// 开始录制 3 遍自定义唤醒词（离线可用，无需联网）
pub fn startWakeEnroll() void {
    config.clearWakeTemplates();
    @atomicStore(i8, &g_enroll_step, 0, .release);
    pushMood(.listening);
    log.info("进入自定义唤醒词录制模式，请对着桌宠说 3 遍唤醒词", .{});
}

pub fn cancelWakeEnroll() void {
    @atomicStore(i8, &g_enroll_step, -1, .release);
    pushMood(.idle);
}

pub fn requestReconnect() void {
    @atomicStore(bool, &g_reconnect_req, true, .release);
}

/// 手动触发一次开始/停止说话（如按 BOOT 键或摸头）
pub fn toggleListen() void {
    @atomicStore(bool, &g_ptt_toggle, true, .release);
}

pub fn takePendingMood() ?pet_face.Mood {
    const raw = @atomicRmw(u8, &g_pending_mood, .Xchg, 0xFF, .acq_rel);
    if (raw == 0xFF) return null;
    return std.enums.fromInt(pet_face.Mood, raw);
}

fn pushMood(m: pet_face.Mood) void {
    @atomicStore(u8, &g_pending_mood, @backingInt(m), .release);
}

/// 启动后台双协议语音客户端任务
pub fn start(snd: *audio.Audio, ir_dev: *const ir.IrTransceiver) !void {
    g_audio = snd;
    g_ir = ir_dev;
    // 将重负载音频 DSP + KWS + Opus + WS 绑定到独立 CPU Core 1，
    // 让 Core 0 专心跑 Wi-Fi / TCP / 30FPS 屏幕动效与按键，彻底消除说话时卡顿
    _ = try idf.rtos.Task.createPinnedToCore(voiceTask, "zig_voice", 32768, null, 2, 1);
    log.info("语音客户端任务已启动 (支持小智协议 & OpenAI Realtime)", .{});
}

// ======================== URL 解析 ========================

const ParsedUrl = struct {
    is_wss: bool,
    host: [128]u8 = @splat(0),
    port: u16,
    path: [160]u8 = @splat(0),

    fn hostZ(self: *const ParsedUrl) [*:0]const u8 {
        return @ptrCast(&self.host);
    }
    fn pathZ(self: *const ParsedUrl) [*:0]const u8 {
        return @ptrCast(&self.path);
    }
};

fn parseWsUrl(raw: []const u8) ?ParsedUrl {
    const trimmed = std.mem.trim(u8, raw, " \r\n\t");
    if (trimmed.len < 6) return null;

    var is_wss = false;
    var rest: []const u8 = trimmed;
    if (std.mem.startsWith(u8, trimmed, "wss://")) {
        is_wss = true;
        rest = trimmed["wss://".len..];
    } else if (std.mem.startsWith(u8, trimmed, "ws://")) {
        rest = trimmed["ws://".len..];
    } else {
        return null;
    }

    var out = ParsedUrl{
        .is_wss = is_wss,
        .port = if (is_wss) 443 else 80,
    };

    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash_idx) |i| rest[0..i] else rest;
    const path_slice = if (slash_idx) |i| rest[i..] else "/";

    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        const h = authority[0..colon];
        const p_str = authority[colon + 1 ..];
        if (h.len == 0 or h.len >= out.host.len) return null;
        @memcpy(out.host[0..h.len], h);
        out.port = std.fmt.parseInt(u16, p_str, 10) catch return null;
    } else {
        if (authority.len == 0 or authority.len >= out.host.len) return null;
        @memcpy(out.host[0..authority.len], authority);
    }

    const plen = @min(path_slice.len, out.path.len - 1);
    @memcpy(out.path[0..plen], path_slice[0..plen]);
    return out;
}

// ======================== 主任务循环 ========================

fn voiceTask(_: ?*anyopaque) callconv(.c) void {
    // 强制从 8MB Octal PSRAM 分配语音/Opus/DSP/KWS 大缓冲 (~180 KB)，绝不挤占内部 SRAM（留给 Wi-Fi/BLE/TLS）
    var heap = idf.heap.HeapCapsAllocator.init(.{ .spiram = true, .@"8bit" = true });
    const alloc = heap.allocator();

    const rx_buf = alloc.alloc(u8, 98304) catch return;
    defer alloc.free(rx_buf);
    const pcm_in = alloc.alloc(i16, 960) catch return; // 60ms @ 16kHz
    defer alloc.free(pcm_in);
    const ref_in = alloc.alloc(i16, 960) catch return; // 60ms 喇叭参考波形
    defer alloc.free(ref_in);
    const pcm_24k = alloc.alloc(i16, 1440) catch return; // 60ms @ 24kHz (Realtime 上行重采样缓冲)
    defer alloc.free(pcm_24k);
    const b64_buf = alloc.alloc(u8, 4096) catch return;
    defer alloc.free(b64_buf);
    const tx_buf = alloc.alloc(u8, 4608) catch return;
    defer alloc.free(tx_buf);
    const pcm_out = alloc.alloc(i16, 36864) catch return;
    defer alloc.free(pcm_out);
    const frontend = alloc.create(dsp.AudioFrontEnd) catch return;
    defer alloc.destroy(frontend);
    frontend.* = .{};
    const detector = alloc.create(kws.WakeDetector) catch return;
    defer alloc.destroy(detector);
    detector.* = kws.WakeDetector.init();
    const cnn_det = alloc.create(kws_cnn.CnnWakeDetector) catch return;
    defer alloc.destroy(cnn_det);
    cnn_det.* = .{};
    var opus_enc = opus.Encoder.init(alloc) catch return;
    defer opus_enc.deinit();
    var opus_dec = opus.Decoder.init(alloc) catch return;
    defer opus_dec.deinit();
    const opus_acc = alloc.alloc(i16, opus.frame_samples_60ms) catch return;
    defer alloc.free(opus_acc);
    const opus_tx = alloc.alloc(u8, 512) catch return;
    defer alloc.free(opus_tx);
    // 6 秒 (96000 样本 @ 16kHz = 192KB PSRAM) 原生全双工上行预卷环形队列：
    // 唤醒瞬间一边向云端握手打开 MOSS 全双工会话 (~1.5~4.8s)，一边无损暂存用户开口的首句语音，就绪后平滑倍速追帧，零漏字！
    const rt_fifo = alloc.alloc(i16, 96000) catch return;
    defer alloc.free(rt_fifo);

    while (true) {
        @atomicStore(bool, &g_connected, false, .release);

        // 1. 优先处理离线自定义唤醒词录制（不依赖 Wi-Fi 联网）
        if (getEnrollStep() >= 0) {
            runWakeEnrollLoop(frontend, detector, pcm_in, ref_in);
            continue;
        }

        // 2. BLE 配网模式下暂停离线唤醒监听；非配网且未配置服务端时，本地运行离线唤醒自测
        if (wifi.getState() != .connected or config.settings.serverUrl().len == 0) {
            if (!ble.isProvisioning() and hasAnyWakeWord()) {
                runOfflineWakeMonitor(frontend, detector, cnn_det, pcm_in, ref_in);
            } else {
                idf.rtos.Task.delayMs(200);
            }
            continue;
        }

        const url = parseWsUrl(config.settings.serverUrl()) orelse {
            idf.rtos.Task.delayMs(1000);
            continue;
        };

        const proto = config.settings.server_proto;
        const rt_mode = config.settings.realtime_mode;
        log.info("正在连接语音服务 ({s}/{s}): {s}", .{ @tagName(proto), @tagName(rt_mode), config.settings.serverUrl() });

        runSession(proto, rt_mode, &url, frontend, detector, cnn_det, &opus_enc, &opus_dec, opus_acc, opus_tx, rt_fifo, rx_buf, pcm_in, ref_in, pcm_24k, b64_buf, tx_buf, pcm_out);

        @atomicStore(bool, &g_connected, false, .release);
        pushMood(.idle);

        // 若是用户修改配置触发重连，立刻重连；否则退避 3 秒
        if (@atomicRmw(bool, &g_reconnect_req, .Xchg, false, .acq_rel)) {
            idf.rtos.Task.delayMs(200);
        } else {
            idf.rtos.Task.delayMs(3000);
        }
    }
}

/// 离线录制 3 遍自定义唤醒词（每录完 1 遍滴一声并持久化到 NVS）
fn runWakeEnrollLoop(
    frontend: *dsp.AudioFrontEnd,
    detector: *kws.WakeDetector,
    pcm_in: []i16,
    ref_in: []i16,
) void {
    const snd = g_audio orelse {
        cancelWakeEnroll();
        return;
    };
    detector.resetUtterance();
    var in_speech = false;
    var silence_cnt: u32 = 0;

    while (true) {
        const step = getEnrollStep();
        if (step < 0 or step >= kws.max_templates) return;

        const n = snd.readMicPcm16Timeout(pcm_in, 40) catch 0;
        if (n == 0) continue;

        const samples = pcm_in[0..n];
        const ref_s = ref_in[0..n];
        _ = snd.popSpeakerRef(ref_s);
        const fe = frontend.process(samples, ref_s);

        if (fe.speech) {
            if (!in_speech) {
                in_speech = true;
                detector.resetUtterance();
            }
            silence_cnt = 0;
            detector.feedSpeechPcm(samples);
        } else if (in_speech) {
            silence_cnt += 1;
            detector.feedSpeechPcm(samples);
            if (silence_cnt >= 6 or detector.frame_count >= kws.max_frames) {
                in_speech = false;
                if (detector.buildTemplate()) |tmpl| {
                    const idx: usize = @intCast(step);
                    config.saveWakeTemplate(idx, tmpl) catch {};
                    snd.triggerBeep();
                    const next_step = step + 1;
                    if (next_step >= kws.max_templates) {
                        @atomicStore(i8, &g_enroll_step, -1, .release);
                        pushMood(.happy);
                        log.info("自定义唤醒词 3 遍录制全部完成！", .{});
                        return;
                    } else {
                        @atomicStore(i8, &g_enroll_step, next_step, .release);
                        log.info("唤醒词第 {d}/3 遍已录制，请继续说下一遍...", .{next_step});
                        // 短暂冷却 450ms，避免提示音被立刻录进下一遍
                        idf.rtos.Task.delayMs(450);
                    }
                }
                detector.resetUtterance();
            }
        }
    }
}

inline fn hasAnyWakeWord() bool {
    return config.wakeTemplateCount() > 0 or kws_cnn.isBuiltinReady();
}

/// 未联网时的离线唤醒词实时监听（喊出唤醒词即滴一声并切开心表情，方便离线验收）
fn runOfflineWakeMonitor(
    frontend: *dsp.AudioFrontEnd,
    detector: *kws.WakeDetector,
    cnn_det: *kws_cnn.CnnWakeDetector,
    pcm_in: []i16,
    ref_in: []i16,
) void {
    const snd = g_audio orelse {
        idf.rtos.Task.delayMs(200);
        return;
    };
    detector.resetUtterance();
    cnn_det.reset();
    var in_speech = false;
    var silence_cnt: u32 = 0;

    while (getEnrollStep() < 0 and !ble.isProvisioning() and hasAnyWakeWord()) {
        if (wifi.getState() == .connected and config.settings.serverUrl().len > 0) return;

        const n = snd.readMicPcm16Timeout(pcm_in, 40) catch 0;
        if (n == 0) continue;

        const samples = pcm_in[0..n];
        const ref_s = ref_in[0..n];
        _ = snd.popSpeakerRef(ref_s);
        const fe = frontend.process(samples, ref_s);

        if (config.wakeTemplateCount() > 0) {
            if (fe.speech) {
                if (!in_speech) {
                    in_speech = true;
                    detector.resetUtterance();
                }
                silence_cnt = 0;
                detector.feedSpeechPcm(samples);
            } else if (in_speech) {
                silence_cnt += 1;
                if (silence_cnt >= 6 or detector.frame_count >= kws.max_frames) {
                    in_speech = false;
                    const res = detector.matchTemplates(&config.wake_templates, 0.36);
                    if (res.matched) {
                        const dist_milli: u32 = @intFromFloat(@max(0.0, res.best_dist * 1000.0));
                        log.info("离线唤醒命中！(DTW 距离={d}/1000)", .{dist_milli});
                        snd.triggerBeep();
                        pushMood(.happy);
                        idf.rtos.Task.delayMs(500);
                    }
                    detector.resetUtterance();
                }
            }
        } else if (kws_cnn.isBuiltinReady()) {
            const c = cnn_det.feedPcm(&detector.fe, samples, fe.speech);
            if (c.triggered) {
                const score_milli: u32 = @intFromFloat(@max(0.0, c.score * 1000.0));
                log.info("内置唤醒词 {s} 命中！(score={d}/1000)", .{ kws_cnn.builtinName(), score_milli });
                snd.triggerBeep();
                pushMood(.happy);
                // 冷却 1.5 秒并清空滑窗，避免自身提示音回灌再次触发
                idf.rtos.Task.delayMs(1500);
                cnn_det.reset();
            }
        }
    }
}

fn runSession(
    proto: config.ServerProto,
    rt_mode: config.RealtimeMode,
    url: *const ParsedUrl,
    frontend: *dsp.AudioFrontEnd,
    detector: *kws.WakeDetector,
    cnn_det: *kws_cnn.CnnWakeDetector,
    opus_enc: *opus.Encoder,
    opus_dec: *opus.Decoder,
    opus_acc: []i16,
    opus_tx: []u8,
    rt_fifo: []i16,
    rx_buf: []u8,
    pcm_in: []i16,
    ref_in: []i16,
    pcm_24k: []i16,
    b64_buf: []u8,
    tx_buf: []u8,
    pcm_out: []i16,
) void {
    const parent = if (url.is_wss) blk: {
        const ssl = esp_transport_ssl_init();
        if (ssl == null) return;
        esp_transport_ssl_crt_bundle_attach(ssl, esp_crt_bundle_attach);
        break :blk ssl;
    } else blk: {
        const tcp = esp_transport_tcp_init();
        if (tcp == null) return;
        break :blk tcp;
    };
    defer _ = esp_transport_destroy(parent);

    const ws = esp_transport_ws_init(parent);
    if (ws == null) return;
    defer {
        _ = esp_transport_close(ws);
        _ = esp_transport_destroy(ws);
    }

    esp_transport_ws_set_path(ws, url.pathZ());

    // 组装不同协议的 HTTP Upgrade Headers（统一附带 STA MAC 作为 Device-Id，供 EchoMe 硬件设备管理与单会话绑定）
    var hdr_buf: [512]u8 = @splat(0);
    var mac: [6]u8 = @splat(0);
    _ = sys.esp_wifi_get_mac(sys.WIFI_IF_STA, &mac);
    const token = config.settings.serverToken();
    const hdr_str: []const u8 = switch (proto) {
        .xiaozhi => if (token.len > 0)
            std.fmt.bufPrint(
                &hdr_buf,
                "Protocol-Version: 1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\nClient-Id: minibot\r\nAuthorization: Bearer {s}\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], token },
            ) catch ""
        else
            std.fmt.bufPrint(
                &hdr_buf,
                "Protocol-Version: 1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\nClient-Id: minibot\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch "",
        .realtime => if (token.len > 0)
            std.fmt.bufPrint(
                &hdr_buf,
                "Authorization: Bearer {s}\r\nOpenAI-Beta: realtime=v1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n",
                .{ token, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch ""
        else
            std.fmt.bufPrint(
                &hdr_buf,
                "OpenAI-Beta: realtime=v1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch "",
    };
    if (hdr_str.len > 0) {
        hdr_buf[hdr_str.len] = 0;
        _ = esp_transport_ws_set_headers(ws, @ptrCast(&hdr_buf));
    }

    if (esp_transport_connect(ws, url.hostZ(), @intCast(url.port), 8000) < 0) {
        log.warn("语音服务连接失败 ({s}:{d})", .{ std.mem.sliceTo(&url.host, 0), url.port });
        return;
    }

    // 禁用 TCP Nagle 攒包延迟，使音频流、句尾 commit 与工具回包 0ms 立即发出
    const sock = esp_transport_get_socket(ws);
    if (sock >= 0) {
        const nodelay: c_int = 1;
        _ = lwip_setsockopt(sock, sys.IPPROTO_TCP, sys.TCP_NODELAY, &nodelay, @sizeOf(c_int));
    }

    @atomicStore(bool, &g_connected, true, .release);
    log.info("语音服务已连接 ({s}/{s})", .{ @tagName(proto), @tagName(rt_mode) });

    // 若已录制自定义唤醒词或内置了 MiniBot 权重，默认离线待机（不传音频省流量）；喊出唤醒词或按 BOOT 键后唤醒进入对话
    var awake = !hasAnyWakeWord();
    const host_slice = std.mem.sliceTo(&url.host, 0);
    const is_openai_official = std.mem.endsWith(u8, host_slice, "openai.com");
    var rt_audio_ready = false;
    var rt_audio_opening = false;
    var rt_open_wait_frames: u32 = 0;
    var rt_retry_cooldown: u32 = 0;
    var rt_fail_streak: u8 = 0;
    var rt_fifo_head: usize = 0;
    var rt_fifo_count: usize = 0;
    var active_resp_id: [96]u8 = @splat(0);
    var active_resp_id_len: usize = 0;
    var ignored_resp_id: [96]u8 = @splat(0);
    var ignored_resp_id_len: usize = 0;

    // 建连握手（同时声明设备端硬件工具：小智走 MCP，Realtime 走原生 Function Calling）
    switch (proto) {
        .xiaozhi => {
            const hello = "{\"type\":\"hello\",\"version\":1,\"transport\":\"websocket\",\"features\":{\"mcp\":true},\"audio_params\":{\"format\":\"opus\",\"sample_rate\":16000,\"channels\":1,\"frame_duration\":60}}";
            if (!wsSendText(ws, hello)) return;
        },
        .realtime => {
            // 原生全双工引擎 (如 MOSS-Live) 在离线待机期仅保持纯文本热连接，绝不长期占用云端语音会话；
            // 唤醒瞬间再激活 audio 模态并配合 4s PSRAM 预卷队列无缝送音。
            if (rt_mode == .realtime and !awake and !is_openai_official) {
                if (!sendRealtimeIdleUpdate(ws)) return;
            } else {
                if (!sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
                rt_audio_opening = true;
                rt_audio_ready = is_openai_official;
            }
        },
    }

    var session_id: [64]u8 = @splat(0);
    var session_id_len: usize = 0;
    var listening = false;
    var speaking = false;
    var thinking = false;
    var rx_audio_chunks: u32 = 0;
    var rx_audio_gap_frames: u32 = 0;
    var tool_mood_frames: u32 = 0;
    var thinking_frames: u32 = 0;
    var ptt_pending = false;
    var was_active_speaking = false;
    var silence_frames: u32 = 0;
    var msg_len: usize = 0;
    var msg_opcode: c_int = 0;
    var frame_rem: usize = 0;
    var msg_overflow = false;

    var awake_idle_frames: u32 = 0;
    var ping_frames: u32 = 0;
    var wake_in_speech = false;
    var wake_sil: u32 = 0;
    var opus_acc_fill: usize = 0;
    detector.resetUtterance();
    cnn_det.reset();

    while (true) {
        if (@atomicLoad(bool, &g_reconnect_req, .acquire) or wifi.getState() != .connected or getEnrollStep() >= 0) {
            return;
        }

        // 0. 处理 Web 接口主动发起的文本测试指令（触发服务端直接流式返回语音）
        if (@atomicRmw(bool, &g_say_pending, .Xchg, false, .acq_rel)) {
            const say_txt = g_say_buf[0..g_say_len];
            awake = true;
            awake_idle_frames = 0;
            switch (proto) {
                .xiaozhi => {
                    const m = std.fmt.bufPrint(
                        tx_buf,
                        "{{\"session_id\":\"{s}\",\"type\":\"listen\",\"state\":\"detect\",\"text\":\"{s}\"}}",
                        .{ session_id[0..session_id_len], say_txt },
                    ) catch "";
                    if (m.len > 0 and !wsSendText(ws, m)) return;
                },
                .realtime => {
                    // 全双工引擎激活期间 EchoMe 禁止直接 response.create；先切回文本模态即可直接触发流式 TTS 回复
                    if (rt_mode == .realtime and (rt_audio_ready or rt_audio_opening) and !is_openai_official) {
                        if (!sendRealtimeIdleUpdate(ws)) return;
                        rt_audio_ready = false;
                        rt_audio_opening = false;
                        rt_fifo_count = 0;
                    }
                    const item_msg = std.fmt.bufPrint(
                        tx_buf,
                        "{{\"type\":\"conversation.item.create\",\"item\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"{s}\"}}]}}}}",
                        .{say_txt},
                    ) catch "";
                    if (item_msg.len > 0) {
                        if (!wsSendText(ws, item_msg)) return;
                        if (!wsSendText(ws, "{\"type\":\"response.create\",\"response\":{\"modalities\":[\"audio\",\"text\"]}}")) return;
                    }
                },
            }
        }

        // 1. 线速排空服务端所有已到达的 WS 消息：
        //    阻塞等待放在 poll_read (4ms) 而非麦克风 I2S，使音频帧、思考流与工具调用到达后 <0.1ms 立即高速排空，彻底消除 TCP 零窗口回压！
        var rx_burst: usize = 0;
        rx_loop: while (rx_burst < 128) : (rx_burst += 1) {
            if (frame_rem == 0) {
                const wait_ms: c_int = if (rx_burst == 0) 4 else 0;
                const poll = esp_transport_poll_read(ws, wait_ms);
                if (poll < 0) return;
                if (poll == 0) break;

                const space = rx_buf.len - msg_len;
                const use_rx = (space > 0 and !msg_overflow);
                const dst_ptr: [*]u8 = if (use_rx) rx_buf.ptr + msg_len else &ws_discard_buf;
                const max_len: c_int = @intCast(if (use_rx) space else ws_discard_buf.len);

                const r = esp_transport_read(ws, dst_ptr, max_len, 250);
                if (r < 0) return;
                const raw_op = esp_transport_ws_get_read_opcode(ws);
                if (r == 0) {
                    // raw_op == 0x100 (WS_TRANSPORT_OPCODES_NONE) 表示读超时或底层已自动处理的 PING/PONG；
                    // 若 raw_op < 0x100 (如 0x00)，则是 gorilla/websocket 大包末尾发出的 0 字节 FIN=1 结束续帧 (0x80 0x00)，必须继续向下触发 FIN 派发！
                    if ((raw_op & 0x100) != 0) break;
                }

                const got: usize = @intCast(r);
                const op = raw_op & 0x0F;
                if (msg_len == 0 and op != 0) msg_opcode = op;
                const plen_c = esp_transport_ws_get_read_payload_len(ws);
                const plen: usize = if (plen_c > r) @intCast(plen_c) else got;
                frame_rem = plen - got;

                if (got > 0) {
                    if (use_rx) {
                        msg_len += got;
                    } else {
                        msg_overflow = true;
                    }
                }
            }

            // esp_transport_ws_get_fin_flag 在首段 TCP (1.4KB) 读完 WS 头后即置 true；
            // 必须继续读完当前 WS 帧的剩余 frame_rem 字节，绝不能提前截断丢弃大包！
            while (frame_rem > 0) {
                const space = rx_buf.len - msg_len;
                const use_rx = (space > 0 and !msg_overflow);
                const dst_ptr: [*]u8 = if (use_rx) rx_buf.ptr + msg_len else &ws_discard_buf;
                const cap: usize = if (use_rx) space else ws_discard_buf.len;
                const to_read: c_int = @intCast(@min(cap, frame_rem));

                const r = esp_transport_read(ws, dst_ptr, to_read, 250);
                if (r < 0) return;
                if (r == 0) break :rx_loop; // Wi-Fi 瞬时抖动未收齐，保留 frame_rem 下一轮无缝续读

                const got: usize = @intCast(r);
                frame_rem -|= got;
                if (use_rx) {
                    msg_len += got;
                } else {
                    msg_overflow = true;
                }
            }

            if (esp_transport_ws_get_fin_flag(ws)) {
                if (!msg_overflow and msg_len > 0) {
                    if (msg_opcode == WS_OPCODE_CLOSE) return;
                    if (msg_opcode == WS_OPCODE_PING) {
                        _ = esp_transport_ws_send_raw(ws, WS_OPCODE_PONG | WS_OPCODE_FIN, rx_buf.ptr, @intCast(msg_len), 1000);
                    } else if (msg_opcode == WS_OPCODE_BINARY) {
                        // 小智协议下行二进制 Opus 帧（自动适配 16k/24k/48k）解码为 16kHz PCM16 播放
                        if (opus_dec.decode(rx_buf[0..msg_len], pcm_out)) |decoded| {
                            playRawPcmBytes(std.mem.sliceAsBytes(decoded));
                        }
                    } else if (msg_opcode == WS_OPCODE_TEXT) {
                        switch (proto) {
                            .xiaozhi => handleXiaozhiJson(
                                ws,
                                tx_buf,
                                rx_buf[0..msg_len],
                                &session_id,
                                &session_id_len,
                                &speaking,
                            ),
                            .realtime => handleRealtimeJson(
                                ws,
                                rt_mode,
                                tx_buf,
                                rx_buf[0..msg_len],
                                pcm_out,
                                &speaking,
                                &thinking,
                                &rx_audio_chunks,
                                &rx_audio_gap_frames,
                                &tool_mood_frames,
                                &rt_audio_ready,
                                &rt_audio_opening,
                                &rt_retry_cooldown,
                                &rt_fail_streak,
                                &awake,
                                &active_resp_id,
                                &active_resp_id_len,
                                ignored_resp_id[0..ignored_resp_id_len],
                            ),
                        }
                    }
                }
                msg_len = 0;
                msg_opcode = 0;
                msg_overflow = false;
            }
        }

        // 2. 非阻塞收割已就绪的 20ms (320 样本) 麦克风 DMA 帧；未满一帧时立即回到顶部继续高速服务网络收包
        const snd = g_audio orelse continue;
        if (@atomicRmw(bool, &g_ptt_toggle, .Xchg, false, .acq_rel)) {
            ptt_pending = true;
        }
        const samples_read = snd.tryReadMicFrame(pcm_in[0..320]);
        if (samples_read == 0) {
            if (!awake and ptt_pending) {
                ptt_pending = false;
                awake = true;
                awake_idle_frames = 0;
                thinking = false;
                rt_fifo_head = 0;
                rt_fifo_count = 0;
                snd.triggerBeep();
                pushMood(.listening);
                log.info("按键唤醒进入对话", .{});
                if (proto == .realtime and !rt_audio_ready and !rt_audio_opening) {
                    if (!sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
                    rt_audio_opening = true;
                    rt_open_wait_frames = 0;
                }
            }
            continue;
        }
        const ptt = ptt_pending;
        ptt_pending = false;

        // 待机期间每 ~20 秒发一次 WS PING 保活，防止 EchoMe 60 秒读超时断连；每 16 帧主动让出 1ms 确保 Core 1 IDLE1 喂狗零饥饿
        ping_frames += 1;
        if ((ping_frames & 15) == 0) {
            idf.rtos.Task.delayMs(1);
        }
        if (ping_frames >= 1000) {
            ping_frames = 0;
            _ = esp_transport_ws_send_raw(ws, WS_OPCODE_PING | WS_OPCODE_FIN, &ws_tx_scratch, 0, 1000);
        }

        const samples = pcm_in[0..samples_read];
        const ref_samples = ref_in[0..samples_read];
        _ = snd.popSpeakerRef(ref_samples);
        const fe = frontend.process(samples, ref_samples);

        // 离线唤醒词门控：存在自定义词或内置 MiniBot 权重且处于待机态时，本地匹配，不上传任何音频
        if (!awake and hasAnyWakeWord()) {
            var woke_now = false;
            if (ptt) {
                woke_now = true;
                log.info("按键唤醒进入对话", .{});
            } else if (config.wakeTemplateCount() > 0) {
                if (fe.speech) {
                    if (!wake_in_speech) {
                        wake_in_speech = true;
                        detector.resetUtterance();
                    }
                    wake_sil = 0;
                    detector.feedSpeechPcm(samples);
                } else if (wake_in_speech) {
                    wake_sil += 1;
                    if (wake_sil >= 6 or detector.frame_count >= kws.max_frames) {
                        wake_in_speech = false;
                        const m = detector.matchTemplates(&config.wake_templates, 0.36);
                        detector.resetUtterance();
                        if (m.matched) {
                            woke_now = true;
                            const dist_milli: u32 = @intFromFloat(@max(0.0, m.best_dist * 1000.0));
                            log.info("离线唤醒词命中 (dist={d}/1000)，进入语音对话！", .{dist_milli});
                        }
                    }
                }
            } else if (kws_cnn.isBuiltinReady()) {
                const c = cnn_det.feedPcm(&detector.fe, samples, fe.speech);
                if (c.triggered) {
                    woke_now = true;
                    const score_milli: u32 = @intFromFloat(@max(0.0, c.score * 1000.0));
                    log.info("内置唤醒词 {s} 命中 (score={d}/1000)，进入语音对话！", .{ kws_cnn.builtinName(), score_milli });
                }
            }
            if (woke_now) {
                awake = true;
                awake_idle_frames = 0;
                thinking = false;
                rt_fifo_head = 0;
                rt_fifo_count = 0;
                snd.triggerBeep();
                pushMood(.listening);
                if (proto == .realtime and !rt_audio_ready and !rt_audio_opening) {
                    if (!sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
                    rt_audio_opening = true;
                    rt_open_wait_frames = 0;
                }
            }
            continue;
        }

        // 若原生全双工模型 (如 MOSS-Live) 在工具调用期间暂未发 response.done、且喇叭已播完超过 600ms 无新音频帧到达，
        // 自动释放 speaking 状态：既避免卡在工具笑脸，又立刻恢复上行音频流驱动全双工模型继续播报工具结果！
        const hw_playing = snd.isPlaying();
        if (proto == .realtime and speaking and !hw_playing) {
            rx_audio_gap_frames += 1;
            if (rx_audio_gap_frames >= 30) {
                speaking = false;
                rx_audio_gap_frames = 0;
                snd.finishPlaybackTurn();
            }
        } else {
            rx_audio_gap_frames = 0;
        }

        // 服务端流式下发中 或 PSRAM 抖动缓冲仍在播音，均视为正在说话（保持 AEC 打断与防回声回灌）
        const active_speaking = speaking or hw_playing;
        if (!active_speaking and was_active_speaking) {
            tool_mood_frames = 0;
            // 自然播音结束时清空播音期滚动预卷，防止最后几帧喇叭尾音误送给 ASR
            rt_fifo_head = 0;
            rt_fifo_count = 0;
            cnn_det.reset();
            pushMood(if (awake) .listening else .idle);
        } else if (tool_mood_frames > 0 and !active_speaking and !thinking) {
            tool_mood_frames -= 1;
            if (tool_mood_frames == 0) {
                pushMood(if (awake) .listening else .idle);
            }
        }
        was_active_speaking = active_speaking;

        // 唤醒状态下若超过空闲窗口无对话活动，自动回离线待机省流量并释放云端全双工会话
        if (hasAnyWakeWord()) {
            const idle_limit: u32 = if (proto == .realtime and rt_mode == .realtime) 2000 else 1250; // 原生全双工 40s / 三段式 25s
            if (fe.speech or active_speaking or listening or thinking or rt_audio_opening) {
                awake_idle_frames = 0;
            } else {
                awake_idle_frames += 1;
                if (awake_idle_frames >= idle_limit) {
                    awake = false;
                    thinking = false;
                    opus_acc_fill = 0;
                    rt_fifo_head = 0;
                    rt_fifo_count = 0;
                    if (proto == .realtime and rt_mode == .realtime and !is_openai_official and (rt_audio_ready or rt_audio_opening)) {
                        _ = sendRealtimeIdleUpdate(ws);
                        rt_audio_ready = false;
                        rt_audio_opening = false;
                    }
                    pushMood(.idle);
                    log.info("空闲超时，已退回离线唤醒词待机", .{});
                    continue;
                }
            }
        }

        switch (proto) {
            .xiaozhi => {
                // 播音期间检测到用户插话打断或按键打断：立即闭嘴并通知服务端 abort
                if (active_speaking and (fe.barge_in or ptt)) {
                    log.info("检测到说话打断，立即停止播音", .{});
                    snd.abortPlayback();
                    speaking = false;
                    listening = true;
                    silence_frames = 0;
                    pushMood(.listening);
                    const abort_msg = std.fmt.bufPrint(
                        tx_buf,
                        "{{\"session_id\":\"{s}\",\"type\":\"abort\",\"reason\":\"barge_in\"}}",
                        .{session_id[0..session_id_len]},
                    ) catch continue;
                    if (!wsSendText(ws, abort_msg)) return;
                    const start_msg = std.fmt.bufPrint(
                        tx_buf,
                        "{{\"session_id\":\"{s}\",\"type\":\"listen\",\"state\":\"start\",\"mode\":\"manual\"}}",
                        .{session_id[0..session_id_len]},
                    ) catch continue;
                    if (!wsSendText(ws, start_msg)) return;
                    opus_acc_fill = 0;
                    if (!sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;
                    continue;
                }

                if (!listening and !active_speaking and (ptt or fe.speech)) {
                    listening = true;
                    silence_frames = 0;
                    opus_acc_fill = 0;
                    pushMood(.listening);
                    const msg = std.fmt.bufPrint(
                        tx_buf,
                        "{{\"session_id\":\"{s}\",\"type\":\"listen\",\"state\":\"start\",\"mode\":\"manual\"}}",
                        .{session_id[0..session_id_len]},
                    ) catch continue;
                    if (!wsSendText(ws, msg)) return;
                    if (!sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;
                } else if (listening) {
                    if (!sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;

                    if (!fe.speech) {
                        silence_frames += 1;
                    } else {
                        silence_frames = 0;
                    }
                    if (ptt or silence_frames >= 25) {
                        listening = false;
                        opus_acc_fill = 0;
                        pushMood(.thinking);
                        const msg = std.fmt.bufPrint(
                            tx_buf,
                            "{{\"session_id\":\"{s}\",\"type\":\"listen\",\"state\":\"stop\"}}",
                            .{session_id[0..session_id_len]},
                        ) catch continue;
                        if (!wsSendText(ws, msg)) return;
                    }
                }
            },
            .realtime => {
                // 播音期间（含 PSRAM 抖动缓冲与 I2S DMA 尾音排空期）仅在本地跑 AEC + 双讲打断 + 远场唤醒词打断检测，不向 Wi-Fi 发上行包
                if (active_speaking) {
                    opus_acc_fill = 0;
                    thinking = false;
                    thinking_frames = 0;
                    // 仅滚动保留最近 120ms (1920 样本，恰好覆盖确认插话的近端起音帧，不夹带更早的喇叭自身残音)
                    pushRtFifo(rt_fifo, &rt_fifo_head, &rt_fifo_count, samples);
                    if (rt_fifo_count > 1920) {
                        const trim = rt_fifo_count - 1920;
                        rt_fifo_head = (rt_fifo_head + trim) % rt_fifo.len;
                        rt_fifo_count = 1920;
                    }
                    const kws_barge = kws_cnn.isBuiltinReady() and fe.rms > 0.055 and cnn_det.feedPcm(&detector.fe, samples, fe.speech).triggered;
                    if (fe.barge_in or kws_barge or ptt) {
                        log.info("Realtime 检测到打断 (voice={}, kws={}, ptt={})，立即停止播音", .{ fe.barge_in, kws_barge, ptt });
                        if (active_resp_id_len > 0) {
                            @memcpy(ignored_resp_id[0..active_resp_id_len], active_resp_id[0..active_resp_id_len]);
                            ignored_resp_id_len = active_resp_id_len;
                        }
                        snd.abortPlayback();
                        speaking = false;
                        was_active_speaking = false;
                        frontend.barge_in_streak = 0;
                        cnn_det.reset();
                        pushMood(.listening);
                        _ = wsSendText(ws, "{\"type\":\"response.cancel\"}");
                        _ = wsSendText(ws, "{\"type\":\"input_audio_buffer.clear\"}");
                        // 按键或喊唤醒词打断时清空预卷并滴一声提示；直接说新指令插话打断时保留 320ms 预卷无缝送给 ASR！
                        if (ptt or kws_barge) {
                            rt_fifo_head = 0;
                            rt_fifo_count = 0;
                            snd.triggerBeep();
                            continue;
                        }
                    } else {
                        continue;
                    }
                }

                // 仅在服务端已确认识别到有效语句并下发 response.created 后进入短暂思考态（屏蔽大模型思考期杂音，绝不因环境底噪误锁死）
                if (thinking) {
                    if (ptt) {
                        thinking = false;
                        thinking_frames = 0;
                        opus_acc_fill = 0;
                        rt_fifo_head = 0;
                        rt_fifo_count = 0;
                        if (active_resp_id_len > 0) {
                            @memcpy(ignored_resp_id[0..active_resp_id_len], active_resp_id[0..active_resp_id_len]);
                            ignored_resp_id_len = active_resp_id_len;
                        }
                        pushMood(.listening);
                        _ = wsSendText(ws, "{\"type\":\"response.cancel\"}");
                        _ = wsSendText(ws, "{\"type\":\"input_audio_buffer.clear\"}");
                    } else {
                        thinking_frames += 1;
                        if (thinking_frames >= 750) { // 15s 兜底恢复
                            thinking = false;
                            thinking_frames = 0;
                            pushMood(.listening);
                        }
                        continue;
                    }
                }

                // 若因长会话结束或切换刚唤醒尚未激活音频模态，立即发起 session.update 并在后台等待 session.updated
                if (!rt_audio_ready) {
                    if (!rt_audio_opening) {
                        if (rt_retry_cooldown > 0) {
                            rt_retry_cooldown -= 1;
                        } else {
                            if (!sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
                            rt_audio_opening = true;
                            rt_open_wait_frames = 0;
                        }
                    } else {
                        rt_open_wait_frames += 1;
                        if (rt_open_wait_frames >= 1250) { // 25s 握手超时重连
                            log.warn("等待 Realtime 语音引擎就绪超时，触发重连", .{});
                            return;
                        }
                    }
                }

                // 始终将当前 20ms 干净语音帧写入 4s PSRAM 环形预卷队列（握手期暂存首句语音，就绪期 6x 倍速平滑追帧且不溢出后端 16 槽通道）
                pushRtFifo(rt_fifo, &rt_fifo_head, &rt_fifo_count, samples);

                if (rt_audio_ready) {
                    if (!drainRtFifoPaced(ws, rt_fifo, &rt_fifo_head, &rt_fifo_count, opus_acc, pcm_24k, b64_buf, tx_buf, 2)) return;
                    if (ptt) {
                        if (!flushRtFifoRemainder(ws, rt_fifo, &rt_fifo_head, &rt_fifo_count, opus_acc, pcm_24k, b64_buf, tx_buf)) return;
                        if (!wsSendText(ws, "{\"type\":\"input_audio_buffer.commit\"}")) return;
                    }
                }
            },
        }
    }
}

// ======================== 小智协议消息处理 ========================

fn handleXiaozhiJson(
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
                if (g_audio) |snd| snd.allowPlayback();
                speaking.* = true;
                pushMood(.speaking);
            } else if (std.mem.eql(u8, st, "stop")) {
                speaking.* = false;
                if (g_audio) |snd| snd.finishPlaybackTurn();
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

const realtime_instructions =
    "你是桌面语音宠物MiniBot。回复必须简短自然、干脆利落，每次1到2句话（40字以内）。仅当用户明确要求调亮度、调音量、切表情或控制空调电视风扇时才调用工具；日常对话或未询问设备状态时严禁调用get_device_status。";

fn sendRealtimeIdleUpdate(ws: TransportHandle) bool {
    return wsSendText(ws, "{\"type\":\"session.update\",\"session\":{\"modalities\":[\"text\"]}}");
}

fn sendRealtimeAudioUpdate(ws: TransportHandle, rt_mode: config.RealtimeMode, is_openai_official: bool) bool {
    if (is_openai_official) {
        const upd = "{\"type\":\"session.update\",\"session\":{\"modalities\":[\"audio\",\"text\"],\"instructions\":\"" ++ realtime_instructions ++ "\",\"input_audio_format\":\"pcm16\",\"output_audio_format\":\"pcm16\",\"turn_detection\":{\"type\":\"server_vad\"},\"tools\":" ++ tools.realtime_tools_json ++ ",\"tool_choice\":\"auto\"}}";
        return wsSendText(ws, upd);
    }
    return switch (rt_mode) {
        .pipeline => wsSendText(
            ws,
            "{\"type\":\"session.update\",\"session\":{\"modalities\":[\"audio\",\"text\"],\"instructions\":\"" ++ realtime_instructions ++ "\",\"input_audio_format\":\"pcm16\",\"output_audio_format\":\"pcm16\",\"turn_detection\":{\"type\":\"server_vad\"},\"tools\":" ++ tools.realtime_tools_json ++ ",\"tool_choice\":\"auto\",\"metadata\":{\"voice_mode\":\"pipeline\"}}}",
        ),
        // 注意：MOSS-Live 公开接口支持 tools 数组，但传 tool_choice:"auto" 会报错 invalid_public_request；省略 tool_choice 即可兼容全部引擎并默认自动调用工具！
        .realtime => wsSendText(
            ws,
            "{\"type\":\"session.update\",\"session\":{\"modalities\":[\"audio\",\"text\"],\"instructions\":\"" ++ realtime_instructions ++ "\",\"input_audio_format\":\"pcm16\",\"output_audio_format\":\"pcm16\",\"turn_detection\":{\"type\":\"server_vad\"},\"tools\":" ++ tools.realtime_tools_json ++ ",\"metadata\":{\"voice_mode\":\"realtime\"}}}",
        ),
    };
}

fn pushRtFifo(fifo: []i16, head: *usize, count: *usize, samples: []const i16) void {
    if (samples.len == 0 or fifo.len == 0) return;
    if (samples.len >= fifo.len) {
        const tail_src = samples[samples.len - fifo.len ..];
        @memcpy(fifo, tail_src);
        head.* = 0;
        count.* = fifo.len;
        return;
    }
    if (count.* + samples.len > fifo.len) {
        const drop = (count.* + samples.len) - fifo.len;
        head.* = (head.* + drop) % fifo.len;
        count.* -= drop;
    }
    const write_idx = (head.* + count.*) % fifo.len;
    const first = @min(samples.len, fifo.len - write_idx);
    @memcpy(fifo[write_idx .. write_idx + first], samples[0..first]);
    if (first < samples.len) {
        const rem = samples.len - first;
        @memcpy(fifo[0..rem], samples[first..]);
    }
    count.* += samples.len;
}

fn popRtFifo(fifo: []const i16, head: *usize, count: *usize, out: []i16) usize {
    const n = @min(count.*, out.len);
    if (n == 0) return 0;
    const first = @min(n, fifo.len - head.*);
    @memcpy(out[0..first], fifo[head.* .. head.* + first]);
    if (first < n) {
        const rem = n - first;
        @memcpy(out[first..n], fifo[0..rem]);
    }
    head.* = (head.* + n) % fifo.len;
    count.* -= n;
    return n;
}

fn drainRtFifoPaced(
    ws: TransportHandle,
    fifo: []const i16,
    head: *usize,
    count: *usize,
    chunk_buf: []i16,
    pcm_24k: []i16,
    b64_buf: []u8,
    tx_buf: []u8,
    max_chunks: usize,
) bool {
    var sent: usize = 0;
    while (sent < max_chunks and count.* >= chunk_buf.len) : (sent += 1) {
        _ = popRtFifo(fifo, head, count, chunk_buf);
        const up24 = dsp.upsample16kTo24k(chunk_buf, pcm_24k);
        const bytes = std.mem.sliceAsBytes(up24);
        const encoded = std.base64.standard.Encoder.encode(b64_buf, bytes);
        const msg = std.fmt.bufPrint(
            tx_buf,
            "{{\"type\":\"input_audio_buffer.append\",\"audio\":\"{s}\"}}",
            .{encoded},
        ) catch return true;
        if (!wsSendText(ws, msg)) return false;
    }
    return true;
}

fn flushRtFifoRemainder(
    ws: TransportHandle,
    fifo: []const i16,
    head: *usize,
    count: *usize,
    chunk_buf: []i16,
    pcm_24k: []i16,
    b64_buf: []u8,
    tx_buf: []u8,
) bool {
    if (!drainRtFifoPaced(ws, fifo, head, count, chunk_buf, pcm_24k, b64_buf, tx_buf, 64)) return false;
    const rem = popRtFifo(fifo, head, count, chunk_buf);
    const even_len = rem & ~@as(usize, 1);
    if (even_len == 0) return true;
    const up24 = dsp.upsample16kTo24k(chunk_buf[0..even_len], pcm_24k);
    const bytes = std.mem.sliceAsBytes(up24);
    if (bytes.len == 0) return true;
    const encoded = std.base64.standard.Encoder.encode(b64_buf, bytes);
    const msg = std.fmt.bufPrint(
        tx_buf,
        "{{\"type\":\"input_audio_buffer.append\",\"audio\":\"{s}\"}}",
        .{encoded},
    ) catch return true;
    return wsSendText(ws, msg);
}

fn jsonModalitiesHasAudio(json: []const u8) bool {
    const idx = std.mem.indexOf(u8, json, "\"modalities\"") orelse return false;
    const rest = json[idx + "\"modalities\"".len ..];
    const open_br = std.mem.indexOfScalar(u8, rest, '[') orelse return false;
    const after_open = rest[open_br + 1 ..];
    const close_br = std.mem.indexOfScalar(u8, after_open, ']') orelse return false;
    return std.mem.indexOf(u8, after_open[0..close_br], "\"audio\"") != null;
}

// ======================== OpenAI Realtime 消息处理 ========================

fn handleRealtimeJson(
    ws: TransportHandle,
    rt_mode: config.RealtimeMode,
    tx_buf: []u8,
    json: []const u8,
    pcm_out: []i16,
    speaking: *bool,
    thinking: *bool,
    rx_audio_chunks: *u32,
    rx_audio_gap_frames: *u32,
    tool_mood_frames: *u32,
    rt_audio_ready: *bool,
    rt_audio_opening: *bool,
    rt_retry_cooldown: *u32,
    rt_fail_streak: *u8,
    awake: *bool,
    active_resp_id: *[96]u8,
    active_resp_id_len: *usize,
    ignored_resp_id: []const u8,
) void {
    const msg_type = extractJsonStr(json, "type") orelse return;

    if (std.mem.eql(u8, msg_type, "session.updated")) {
        const has_audio = jsonModalitiesHasAudio(json);
        rt_audio_opening.* = false;
        rt_audio_ready.* = has_audio;
        if (has_audio) {
            rt_fail_streak.* = 0;
            rt_retry_cooldown.* = 0;
            log.info("Realtime 语音会话已就绪 (mode={s})", .{@tagName(rt_mode)});
        } else {
            log.info("Realtime 已切至纯文本待机保活", .{});
        }
        return;
    }

    if (std.mem.eql(u8, msg_type, "conversation.item.input_audio_transcription.completed")) {
        if (extractJsonStr(json, "transcript")) |tr| {
            if (tr.len > 0) log.info("用户语音识别: {s}", .{tr});
        }
        return;
    }

    if (std.mem.eql(u8, msg_type, "response.audio_transcript.done")) {
        if (extractJsonStr(json, "transcript")) |tr| {
            if (tr.len > 0) log.info("AI 回复文本: {s}", .{tr});
        }
        return;
    }

    if (std.mem.eql(u8, msg_type, "response.created")) {
        if (extractJsonObject(json, "response")) |resp_obj| {
            if (extractJsonStr(resp_obj, "id")) |rid| {
                const n = @min(rid.len, active_resp_id.len);
                @memcpy(active_resp_id[0..n], rid[0..n]);
                active_resp_id_len.* = n;
            }
        }
        thinking.* = true;
        rx_audio_chunks.* = 0;
        pushMood(.thinking);
        return;
    }

    if (std.mem.eql(u8, msg_type, "response.function_call_arguments.done")) {
        const call_id = extractJsonStr(json, "call_id") orelse return;
        const name = extractJsonStr(json, "name") orelse return;
        const args = extractJsonStr(json, "arguments") orelse "{}";
        var res_buf: [256]u8 = undefined;
        const exec = tools.execute(name, args, g_ir, &res_buf);
        if (exec.mood) |m| {
            pushMood(m);
            tool_mood_frames.* = 100; // 工具表情展示 2 秒后若处于空闲倾听，自动恢复倾听圆眼
        }
        const reply = std.fmt.bufPrint(
            tx_buf,
            "{{\"type\":\"conversation.item.create\",\"item\":{{\"type\":\"function_call_output\",\"call_id\":\"{s}\",\"output\":\"{s}\"}}}}",
            .{ call_id, exec.text },
        ) catch return;
        _ = wsSendText(ws, reply);
        _ = wsSendText(ws, "{\"type\":\"response.create\"}");
        return;
    }

    if (std.mem.eql(u8, msg_type, "input_audio_buffer.speech_started")) {
        if (g_audio) |snd| snd.abortPlayback();
        speaking.* = false;
        thinking.* = false;
        pushMood(.listening);
        return;
    }

    if (std.mem.eql(u8, msg_type, "input_audio_buffer.speech_stopped")) {
        thinking.* = true;
        pushMood(.thinking);
        return;
    }

    if (std.mem.eql(u8, msg_type, "response.audio.delta")) {
        if (extractJsonStr(json, "response_id")) |rid| {
            if (ignored_resp_id.len > 0 and std.mem.eql(u8, rid, ignored_resp_id)) {
                return;
            }
            const n = @min(rid.len, active_resp_id.len);
            @memcpy(active_resp_id[0..n], rid[0..n]);
            active_resp_id_len.* = n;
        }
        if (!speaking.*) {
            if (g_audio) |snd| snd.allowPlayback();
        }
        thinking.* = false;
        speaking.* = true;
        rx_audio_gap_frames.* = 0;
        tool_mood_frames.* = 0;
        pushMood(.speaking);
        if (extractJsonStr(json, "delta")) |b64| {
            const out_bytes = std.mem.sliceAsBytes(pcm_out);
            const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch {
                log.warn("TTS Base64 长度非法: len={d}", .{b64.len});
                return;
            };
            if (dec_len <= out_bytes.len and dec_len >= 4) {
                std.base64.standard.Decoder.decode(out_bytes[0..dec_len], b64) catch {
                    log.warn("TTS Base64 解码失败: len={d}", .{b64.len});
                    return;
                };
                rx_audio_chunks.* += 1;
                if (rx_audio_chunks.* == 1) {
                    log.info("收到首包 TTS 音频 ({d} 字节 24kHz PCM)，开始播音", .{dec_len});
                }
                // Realtime / EchoMe 下行固定 24kHz PCM16 -> 原地降采样至 16kHz 播放
                const samples_24k = pcm_out[0 .. dec_len / 2];
                const samples_16k = dsp.downsample24kTo16k(samples_24k, pcm_out);
                playRawPcmBytes(std.mem.sliceAsBytes(samples_16k));
            }
        } else {
            log.warn("TTS audio.delta 未提取到 delta 字段 (json_len={d})", .{json.len});
        }
        return;
    }

    if (std.mem.eql(u8, msg_type, "response.audio.done") or std.mem.eql(u8, msg_type, "response.done")) {
        const rid_opt = if (std.mem.eql(u8, msg_type, "response.audio.done"))
            extractJsonStr(json, "response_id")
        else if (extractJsonObject(json, "response")) |ro|
            extractJsonStr(ro, "id")
        else
            null;
        if (rid_opt) |rid| {
            if (ignored_resp_id.len > 0 and std.mem.eql(u8, rid, ignored_resp_id)) return;
        }
        if (speaking.* and rx_audio_chunks.* > 0) {
            log.info("本轮 TTS 音频接收完成 (共 {d} 包)", .{rx_audio_chunks.*});
        } else if (thinking.*) {
            pushMood(.listening);
        }
        thinking.* = false;
        speaking.* = false;
        if (g_audio) |snd| snd.finishPlaybackTurn();
        return;
    }

    if (std.mem.eql(u8, msg_type, "error")) {
        const code = extractJsonStr(json, "code") orelse "";
        const err_msg = extractJsonStr(json, "message") orelse "";
        log.warn("Realtime 服务端错误: code={s}, msg={s}", .{ code, err_msg });
        if (std.mem.eql(u8, code, "voice_conflict") or std.mem.eql(u8, code, "voice_unavailable")) {
            rt_audio_ready.* = false;
            rt_audio_opening.* = false;
            rt_fail_streak.* +|= 1;
            if (rt_fail_streak.* >= 2 and hasAnyWakeWord()) {
                rt_fail_streak.* = 0;
                awake.* = false;
                pushMood(.idle);
            } else {
                rt_retry_cooldown.* = 150; // 3s 退避防紧循环重连轰炸上游
            }
        } else if (std.mem.eql(u8, code, "voice_busy")) {
            rt_audio_ready.* = false;
            rt_audio_opening.* = false;
            rt_fail_streak.* = 0;
            if (hasAnyWakeWord()) {
                awake.* = false;
                pushMood(.idle);
            } else {
                rt_retry_cooldown.* = 250;
            }
        }
        if (thinking.*) pushMood(if (awake.*) .listening else .idle);
        thinking.* = false;
        speaking.* = false;
        if (g_audio) |snd| snd.finishPlaybackTurn();
        return;
    }

    if (std.mem.eql(u8, msg_type, "ir")) {
        dispatchIrCommand(json);
    }
}

/// 处理小智协议标准 MCP JSON-RPC 2.0 请求 (initialize / tools/list / tools/call)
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
        const exec = tools.execute(name, args, g_ir, &res_buf);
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
fn extractJsonObject(json: []const u8, key: []const u8) ?[]const u8 {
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

fn dispatchIrCommand(json: []const u8) void {
    const ir_dev = g_ir orelse return;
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

fn playRawPcmBytes(bytes: []const u8) void {
    const snd = g_audio orelse return;
    const sample_count = bytes.len / 2;
    if (sample_count == 0) return;
    const ptr: [*]const i16 = @ptrCast(@alignCast(bytes.ptr));
    snd.playPcmScaled(ptr[0..sample_count], config.settings.volume) catch {};
}

/// esp_transport_ws_send_raw 会原地对发送缓冲做 XOR Masking，绝不能直接传 Flash .rodata 常量切片！
/// 统一拷贝到可写 RAM 缓冲再发送，彻底杜绝 Dbus write to cache rejected 崩溃。
var ws_tx_scratch: [4608]u8 = undefined;
var ws_discard_buf: [512]u8 = undefined;

fn wsSendText(ws: TransportHandle, data: []const u8) bool {
    if (data.len > ws_tx_scratch.len) return false;
    @memcpy(ws_tx_scratch[0..data.len], data);
    return esp_transport_ws_send_raw(ws, WS_OPCODE_TEXT | WS_OPCODE_FIN, &ws_tx_scratch, @intCast(data.len), 2000) >= 0;
}

fn wsSendBinary(ws: TransportHandle, data: []const u8) bool {
    if (data.len > ws_tx_scratch.len) return false;
    @memcpy(ws_tx_scratch[0..data.len], data);
    return esp_transport_ws_send_raw(ws, WS_OPCODE_BINARY | WS_OPCODE_FIN, &ws_tx_scratch, @intCast(data.len), 2000) >= 0;
}

/// 累积满标准 60ms (960 样本) 后编码为单帧 Opus 二进制包发送，兼容所有小智/EchoMe 服务端
fn sendXiaozhiOpus(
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

fn mapEmotion(emo: []const u8) ?pet_face.Mood {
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
fn extractJsonStr(json: []const u8, key: []const u8) ?[]const u8 {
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
fn extractJsonInt(json: []const u8, key: []const u8) ?i32 {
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
