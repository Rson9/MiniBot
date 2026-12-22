//! AI 语音会话主循环（WS 收发、本地唤醒门控、双讲打断与音频上行）

const std = @import("std");
const os = @import("../os.zig");
const config = @import("../storage/config.zig");
const wifi = @import("../net/wifi.zig");
const ble = @import("../net/ble.zig");
const audio = @import("../drivers/audio.zig");
const dsp = @import("../audio/dsp.zig");
const kws = @import("../audio/kws.zig");
const kws_cnn = @import("../audio/kws_cnn.zig");
const opus = @import("../audio/opus.zig");
const ws_mod = @import("../net/ws.zig");
const client = @import("client.zig");
const xiaozhi = @import("xiaozhi.zig");
const realtime = @import("realtime.zig");

const log = std.log.scoped(.voice);
const TransportHandle = *ws_mod.WsClient;
const pushMood = client.pushMood;
const playRawPcmBytes = client.playRawPcmBytes;
const hasAnyWakeWord = client.hasAnyWakeWord;
fn wsSendText(ws: TransportHandle, data: []const u8) bool {
    return ws.sendText(data);
}

pub fn runSession(
    alloc: std.mem.Allocator,
    proto: config.ServerProto,
    rt_mode: config.RealtimeMode,
    url: *const client.ParsedUrl,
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
    var hdr_buf: [512]u8 = @splat(0);
    const hdr_str = client.buildUpgradeHeaders(proto, &hdr_buf);

    const host_slice = std.mem.sliceTo(&url.host, 0);
    const path_slice = std.mem.sliceTo(&url.path, 0);
    const ws = ws_mod.WsClient.connect(alloc, host_slice, url.port, path_slice, url.is_wss, hdr_str) catch |err| {
        log.warn("语音服务连接失败 ({s}:{d}): {s}", .{ host_slice, url.port, @errorName(err) });
        return;
    };
    defer ws.deinit();

    @atomicStore(bool, &client.g_connected, true, .release);
    log.info("语音服务已连接 ({s}/{s})", .{ @tagName(proto), @tagName(rt_mode) });

    // 若已录制自定义唤醒词或内置了 MiniBot 权重，默认离线待机（不传音频省流量）；喊出唤醒词或按 BOOT 键后唤醒进入对话
    var awake = !hasAnyWakeWord();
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
                if (!realtime.sendRealtimeIdleUpdate(ws)) return;
            } else {
                if (!realtime.sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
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

    var awake_idle_frames: u32 = 0;
    var ping_frames: u32 = 0;
    var wake_in_speech = false;
    var wake_sil: u32 = 0;
    var opus_acc_fill: usize = 0;
    detector.resetUtterance();
    cnn_det.reset();

    while (true) {
        if (@atomicLoad(bool, &client.g_reconnect_req, .acquire) or wifi.getState() != .connected or client.getEnrollStep() >= 0) {
            return;
        }

        // 0. 处理 Web 接口主动发起的文本测试指令（触发服务端直接流式返回语音）
        if (@atomicRmw(bool, &client.g_say_pending, .Xchg, false, .acq_rel)) {
            awake = true;
            awake_idle_frames = 0;
            if (!client.sendSayRequest(
                ws,
                proto,
                rt_mode,
                is_openai_official,
                session_id[0..session_id_len],
                tx_buf,
                client.g_say_buf[0..client.g_say_len],
                &rt_audio_ready,
                &rt_audio_opening,
                &rt_fifo_count,
            )) return;
        }

        // 1. 线速排空服务端所有已到达的 WS 消息（纯 Zig RFC 6455 自动重组分片与 PING/PONG）
        var rx_burst: usize = 0;
        while (rx_burst < 128) : (rx_burst += 1) {
            const wait_ms: c_int = if (rx_burst == 0) 4 else 0;
            const maybe_msg = ws.recvMessage(rx_buf, wait_ms) catch return;
            const msg = maybe_msg orelse break;

            if (msg.opcode == .binary) {
                if (opus_dec.decode(msg.payload, pcm_out)) |decoded| {
                    playRawPcmBytes(std.mem.sliceAsBytes(decoded));
                }
            } else if (msg.opcode == .text) {
                switch (proto) {
                    .xiaozhi => xiaozhi.handleXiaozhiJson(
                        ws,
                        tx_buf,
                        msg.payload,
                        &session_id,
                        &session_id_len,
                        &speaking,
                    ),
                    .realtime => realtime.handleRealtimeJson(
                        ws,
                        rt_mode,
                        tx_buf,
                        msg.payload,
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

        // 2. 非阻塞收割已就绪的 20ms (320 样本) 麦克风 DMA 帧；未满一帧时立即回到顶部继续高速服务网络收包
        const snd = client.g_audio orelse continue;
        if (@atomicRmw(bool, &client.g_ptt_toggle, .Xchg, false, .acq_rel)) {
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
                    if (!realtime.sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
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
            os.sleepMs(1);
        }
        if (ping_frames >= 1000) {
            ping_frames = 0;
            _ = ws.sendPing();
        }

        const samples = pcm_in[0..samples_read];
        var raw_mic: [320]i16 = undefined;
        @memcpy(raw_mic[0..samples.len], samples);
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
                    if (!realtime.sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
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
                        _ = realtime.sendRealtimeIdleUpdate(ws);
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
                    if (!xiaozhi.sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;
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
                    if (!xiaozhi.sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;
                } else if (listening) {
                    if (!xiaozhi.sendXiaozhiOpus(ws, opus_enc, opus_acc, &opus_acc_fill, opus_tx, samples)) return;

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
                    realtime.pushRtFifo(rt_fifo, &rt_fifo_head, &rt_fifo_count, samples);
                    if (rt_fifo_count > 1920) {
                        const trim = rt_fifo_count - 1920;
                        rt_fifo_head = (rt_fifo_head + trim) % rt_fifo.len;
                        rt_fifo_count = 1920;
                    }
                    // 用未经过 -31dB 回声压制的原始麦克风信号喂给唤醒词 CNN；播报期要求高置信度 (>=0.94) 防止长句 TTS 误触
                    const kws_res = if (kws_cnn.isBuiltinReady()) cnn_det.feedPcm(&detector.fe, raw_mic[0..samples.len], true) else kws_cnn.DetectResult{ .triggered = false, .score = 0 };
                    const kws_barge = kws_res.triggered and kws_res.score >= 0.94;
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
                            if (!realtime.sendRealtimeAudioUpdate(ws, rt_mode, is_openai_official)) return;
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
                realtime.pushRtFifo(rt_fifo, &rt_fifo_head, &rt_fifo_count, samples);

                if (rt_audio_ready) {
                    if (!realtime.drainRtFifoPaced(ws, rt_fifo, &rt_fifo_head, &rt_fifo_count, opus_acc, pcm_24k, b64_buf, tx_buf, 2)) return;
                    if (ptt) {
                        if (!realtime.flushRtFifoRemainder(ws, rt_fifo, &rt_fifo_head, &rt_fifo_count, opus_acc, pcm_24k, b64_buf, tx_buf)) return;
                        if (!wsSendText(ws, "{\"type\":\"input_audio_buffer.commit\"}")) return;
                    }
                }
            },
        }
    }
}

// ======================== 小智协议消息处理 ========================
