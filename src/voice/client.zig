//! 纯 Zig 双协议 AI 语音客户端
//! 基于自研纯 Zig TLS (std.crypto.tls) + RFC 6455 WebSocket (src/ws.zig)，零 mbedTLS/esp_transport 依赖
//!
//! 已对接协议:
//!   1. 小智协议 (Xiaozhi WebSocket): hello / listen / tts / llm emotion / Binary PCM16 / 红外指令
//!   2. OpenAI Realtime 协议 (WebSocket): session.update / input_audio_buffer.append / response.audio.delta / server_vad

const std = @import("std");
const sys = @import("../idf_min.zig");
const os = @import("../os.zig");
const config = @import("../storage/config.zig");
const wifi = @import("../net/wifi.zig");
const ble = @import("../net/ble.zig");
const audio = @import("../drivers/audio.zig");
const dsp = @import("../audio/dsp.zig");
const kws = @import("../audio/kws.zig");
const kws_cnn = @import("../audio/kws_cnn.zig");
const vad_dtd = @import("../audio/vad_dtd.zig");
const opus = @import("../audio/opus.zig");
const tools = @import("tools.zig");
const pet_face = @import("../ui/pet_face.zig");
const ir = @import("../drivers/ir.zig");
const ws_mod = @import("../net/ws.zig");
const session = @import("session.zig");

const log = std.log.scoped(.voice);

const TransportHandle = *ws_mod.WsClient;

// ======================== 跨任务共享状态 ========================

pub var g_audio: ?*audio.Audio = null;
pub var g_ir: ?*const ir.IrTransceiver = null;
pub var g_connected: bool = false;
pub var g_reconnect_req: bool = false;
pub var g_ptt_toggle: bool = false;
var g_pending_mood: u8 = 0xFF;
pub var g_enroll_step: i8 = -1; // -1 = 未录制, 0..2 = 正在录第 1..3 遍
pub var g_say_buf: [128]u8 = @splat(0);
pub var g_say_len: usize = 0;
pub var g_say_pending: bool = false;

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

pub fn pushMood(m: pet_face.Mood) void {
    @atomicStore(u8, &g_pending_mood, @backingInt(m), .release);
}

/// 启动后台双协议语音客户端任务
pub fn start(snd: *audio.Audio, ir_dev: *const ir.IrTransceiver) !void {
    g_audio = snd;
    g_ir = ir_dev;
    // 将重负载音频 DSP + KWS + Opus + WS 绑定到独立 CPU Core 1，
    // 让 Core 0 专心跑 Wi-Fi / TCP / 30FPS 屏幕动效与按键，彻底消除说话时卡顿
    try os.spawnPinned(voiceTask, "zig_voice", 20480, 2, .core1);
    log.info("语音客户端任务已启动 (支持小智协议 & OpenAI Realtime)", .{});
}

// ======================== URL 解析 ========================

pub const ParsedUrl = struct {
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
    const alloc = sys.PsramAllocator.allocator();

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
    frontend.initInPlace();
    const detector = alloc.create(kws.WakeDetector) catch return;
    defer alloc.destroy(detector);
    detector.initInPlace();
    const cnn_det = alloc.create(kws_cnn.CnnWakeDetector) catch return;
    defer alloc.destroy(cnn_det);
    @memset(std.mem.asBytes(cnn_det), 0);
    const vad_det = alloc.create(vad_dtd.VadDtdDetector) catch return;
    defer alloc.destroy(vad_det);
    vad_det.initInPlace();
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
                os.sleepMs(200);
            }
            continue;
        }

        const url = parseWsUrl(config.settings.serverUrl()) orelse {
            os.sleepMs(1000);
            continue;
        };

        const proto = config.settings.server_proto;
        const rt_mode = config.settings.realtime_mode;
        log.info("正在连接语音服务 ({s}/{s}): {s}", .{ @tagName(proto), @tagName(rt_mode), config.settings.serverUrl() });

        session.runSession(alloc, proto, rt_mode, &url, frontend, detector, cnn_det, vad_det, &opus_enc, &opus_dec, opus_acc, opus_tx, rt_fifo, rx_buf, pcm_in, ref_in, pcm_24k, b64_buf, tx_buf, pcm_out);

        @atomicStore(bool, &g_connected, false, .release);
        pushMood(.idle);

        // 若是用户修改配置触发重连，立刻重连；否则退避 3 秒
        if (@atomicRmw(bool, &g_reconnect_req, .Xchg, false, .acq_rel)) {
            os.sleepMs(200);
        } else {
            os.sleepMs(3000);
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
                        os.sleepMs(450);
                    }
                }
                detector.resetUtterance();
            }
        }
    }
}

pub inline fn hasAnyWakeWord() bool {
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
        os.sleepMs(200);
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
                        os.sleepMs(500);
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
                os.sleepMs(1500);
                cnn_det.reset();
            }
        }
    }
}

pub fn playRawPcmBytes(bytes: []const u8) void {
    const snd = g_audio orelse return;
    const sample_count = bytes.len / 2;
    if (sample_count == 0) return;
    const ptr: [*]const i16 = @ptrCast(@alignCast(bytes.ptr));
    snd.playPcmScaled(ptr[0..sample_count], config.settings.volume) catch {};
}

pub fn sendSayRequest(
    ws: *ws_mod.WsClient,
    proto: config.ServerProto,
    rt_mode: config.RealtimeMode,
    is_openai_official: bool,
    sid: []const u8,
    tx_buf: []u8,
    say_txt: []const u8,
    rt_audio_ready: *bool,
    rt_audio_opening: *bool,
    rt_fifo_count: *usize,
) bool {
    switch (proto) {
        .xiaozhi => {
            const m = std.fmt.bufPrint(
                tx_buf,
                "{{\"session_id\":\"{s}\",\"type\":\"listen\",\"state\":\"detect\",\"text\":\"{s}\"}}",
                .{ sid, say_txt },
            ) catch return true;
            return ws.sendText(m);
        },
        .realtime => {
            if (rt_mode == .realtime and (rt_audio_ready.* or rt_audio_opening.*) and !is_openai_official) {
                if (!@import("realtime.zig").sendRealtimeIdleUpdate(ws)) return false;
                rt_audio_ready.* = false;
                rt_audio_opening.* = false;
                rt_fifo_count.* = 0;
            }
            const item_msg = std.fmt.bufPrint(
                tx_buf,
                "{{\"type\":\"conversation.item.create\",\"item\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"{s}\"}}]}}}}",
                .{say_txt},
            ) catch return true;
            if (!ws.sendText(item_msg)) return false;
            return ws.sendText("{\"type\":\"response.create\",\"response\":{\"modalities\":[\"audio\",\"text\"]}}");
        },
    }
}

pub fn buildUpgradeHeaders(proto: config.ServerProto, hdr_buf: *[512]u8) []const u8 {
    var mac: [6]u8 = @splat(0);
    _ = sys.esp_wifi_get_mac(sys.WIFI_IF_STA, &mac);
    const token = config.settings.serverToken();
    return switch (proto) {
        .xiaozhi => if (token.len > 0)
            std.fmt.bufPrint(
                hdr_buf,
                "Protocol-Version: 1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\nClient-Id: minibot\r\nAuthorization: Bearer {s}\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], token },
            ) catch ""
        else
            std.fmt.bufPrint(
                hdr_buf,
                "Protocol-Version: 1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\nClient-Id: minibot\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch "",
        .realtime => if (token.len > 0)
            std.fmt.bufPrint(
                hdr_buf,
                "Authorization: Bearer {s}\r\nOpenAI-Beta: realtime=v1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n",
                .{ token, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch ""
        else
            std.fmt.bufPrint(
                hdr_buf,
                "OpenAI-Beta: realtime=v1\r\nDevice-Id: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n",
                .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
            ) catch "",
    };
}
