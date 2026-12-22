//! OpenAI / EchoMe / MOSS-Live Realtime WebSocket 协议处理与 Function Calling

const std = @import("std");
const config = @import("../storage/config.zig");
const dsp = @import("../audio/dsp.zig");
const tools = @import("tools.zig");
const ws_mod = @import("../net/ws.zig");
const client = @import("client.zig");
const json_util = @import("json.zig");

const log = std.log.scoped(.voice);
pub const TransportHandle = *ws_mod.WsClient;

const realtime_instructions =
    "你是桌面语音宠物MiniBot。回复必须简短自然、干脆利落，每次1到2句话（40字以内）。仅当用户明确要求调亮度、调音量、切表情或控制空调电视风扇时才调用工具；日常对话或未询问设备状态时严禁调用get_device_status。";

const extractJsonStr = json_util.extractJsonStr;
const extractJsonObject = json_util.extractJsonObject;

fn wsSendText(ws: TransportHandle, data: []const u8) bool {
    return ws.sendText(data);
}
fn pushMood(m: @import("../ui/pet_face.zig").Mood) void {
    client.pushMood(m);
}
fn playRawPcmBytes(bytes: []const u8) void {
    client.playRawPcmBytes(bytes);
}

pub fn sendRealtimeIdleUpdate(ws: TransportHandle) bool {
    return wsSendText(ws, "{\"type\":\"session.update\",\"session\":{\"modalities\":[\"text\"]}}");
}

pub fn sendRealtimeAudioUpdate(ws: TransportHandle, rt_mode: config.RealtimeMode, is_openai_official: bool) bool {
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

pub fn pushRtFifo(fifo: []i16, head: *usize, count: *usize, samples: []const i16) void {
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

pub fn popRtFifo(fifo: []const i16, head: *usize, count: *usize, out: []i16) usize {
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

pub fn drainRtFifoPaced(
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

pub fn flushRtFifoRemainder(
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

pub fn handleRealtimeJson(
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
        const exec = tools.execute(name, args, client.g_ir, &res_buf);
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
        if (client.g_audio) |snd| snd.abortPlayback();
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
            if (client.g_audio) |snd| snd.allowPlayback();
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
        if (client.g_audio) |snd| snd.finishPlaybackTurn();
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
            if (rt_fail_streak.* >= 2 and client.hasAnyWakeWord()) {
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
            if (client.hasAnyWakeWord()) {
                awake.* = false;
                pushMood(.idle);
            } else {
                rt_retry_cooldown.* = 250;
            }
        }
        if (thinking.*) pushMood(if (awake.*) .listening else .idle);
        thinking.* = false;
        speaking.* = false;
        if (client.g_audio) |snd| snd.finishPlaybackTurn();
        return;
    }

    if (std.mem.eql(u8, msg_type, "ir")) {
        @import("xiaozhi.zig").dispatchIrCommand(json);
    }
}
