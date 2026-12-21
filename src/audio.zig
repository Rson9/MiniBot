//! Zig I2S 双通道音频驱动 + PSRAM 抖动缓冲流式播放器 (ESP32-S3, SOC_I2S_HW_VERSION_2)
//! - 麦克风：ICS-43434 / INMP441 (I2S_NUM_0, RX, 16kHz 32-bit -> 16-bit PCM)
//! - 喇叭功放：MAX98357A (I2S_NUM_1, TX, 16kHz 16-bit Mono PCM, 硬件 auto_clear 防复读)
//! - 8 秒 PSRAM 无锁抖动环形缓冲：网络收包零阻塞写入，独立播放线程平滑喂给 I2S DMA

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const board = @import("board.zig");
const config = @import("config.zig");
const dsp = @import("dsp.zig");

/// 修复 translate-c 匿名 union 偏移错位：与 ESP-IDF v6.1.1 driver/i2s_common.h 逐字节严格对齐
const I2sChanConfig = extern struct {
    id: c_int,
    role: sys.i2s_role_t,
    dma_desc_num: u32,
    dma_frame_num: u32,
    auto_clear_after_cb: bool = false, // offset 16: C union { auto_clear, auto_clear_after_cb }
    auto_clear_before_cb: bool = false, // offset 17
    allow_pd: bool = false, // offset 18
    intr_priority: c_int = 0, // offset 20
    tx_destination: sys.i2s_destination_t = 0, // offset 24
    rx_destination: sys.i2s_destination_t = 0, // offset 28
};

const I2sStdClkConfig = extern struct {
    sample_rate_hz: u32,
    clk_src: sys.i2s_clock_src_t = sys.I2S_CLK_SRC_DEFAULT,
    ext_clk_freq_hz: u32 = 0,
    mclk_multiple: sys.i2s_mclk_multiple_t = sys.I2S_MCLK_MULTIPLE_256,
    bclk_div: u32 = 8,
};

const I2sStdSlotConfig = extern struct {
    data_bit_width: sys.i2s_data_bit_width_t,
    slot_bit_width: sys.i2s_slot_bit_width_t,
    slot_mode: sys.i2s_slot_mode_t = sys.I2S_SLOT_MODE_MONO,
    slot_mask: sys.i2s_std_slot_mask_t = sys.I2S_STD_SLOT_LEFT,
    ws_width: u32,
    ws_pol: bool = false,
    bit_shift: bool = true,
    left_align: bool = true,
    big_endian: bool = false,
    bit_order_lsb: bool = false,
};

const I2sStdGpioConfig = extern struct {
    mclk: c_int = sys.GPIO_NUM_NC,
    bclk: c_int,
    ws: c_int,
    dout: c_int = sys.GPIO_NUM_NC,
    din: c_int = sys.GPIO_NUM_NC,
    invert_flags: u32 = 0,
};

const I2sStdConfig = extern struct {
    clk_cfg: I2sStdClkConfig,
    slot_cfg: I2sStdSlotConfig,
    gpio_cfg: I2sStdGpioConfig,
};

extern fn i2s_new_channel(chan_cfg: *const I2sChanConfig, ret_tx_handle: ?*sys.i2s_chan_handle_t, ret_rx_handle: ?*sys.i2s_chan_handle_t) sys.esp_err_t;
extern fn i2s_channel_init_std_mode(handle: sys.i2s_chan_handle_t, std_cfg: *const I2sStdConfig) sys.esp_err_t;

/// 静态 BSS 喇叭参考环形缓冲（16 KB，供 AEC 同步读取实际已播出的波形）
var g_ref_ring: dsp.RefRing = .{};

/// PSRAM 流式播音抖动环形缓冲（1048576 样本 = 65.54 秒 @ 16kHz = 2 MB Octal PSRAM）
const play_ring_cap: usize = 1048576;
const play_ring_mask: usize = play_ring_cap - 1;
const prebuffer_samples: usize = 3840; // 240ms 预缓冲，吸收云端 TTS 分句合成抖动

var g_play_buf: ?[]i16 = null;
var g_play_w: usize = 0;
var g_play_r: usize = 0;
var g_play_flush_done: bool = false;
var g_play_active: bool = false;

pub const Audio = struct {
    rx_chan: sys.i2s_chan_handle_t = null,
    tx_chan: sys.i2s_chan_handle_t = null,
    playback_aborted: bool = false,

    pub fn init() !Audio {
        var self = Audio{};

        // 0. 从 8MB PSRAM 分配 2MB 流式播音环形缓冲（容纳 >65 秒超长回复预缓冲）
        if (g_play_buf == null) {
            var psram = idf.heap.HeapCapsAllocator.init(.{ .spiram = true, .@"8bit" = true });
            g_play_buf = try psram.allocator().alloc(i16, play_ring_cap);
        }

        // 1. 初始化麦克风 (I2S_NUM_0 RX)
        const rx_chan_cfg = I2sChanConfig{
            .id = sys.I2S_NUM_0,
            .role = sys.I2S_ROLE_MASTER,
            .dma_desc_num = 8,
            .dma_frame_num = 320,
        };
        try idf.err.espCheckError(i2s_new_channel(&rx_chan_cfg, null, &self.rx_chan));

        const rx_std_cfg = I2sStdConfig{
            .clk_cfg = .{ .sample_rate_hz = board.mic.sample_rate },
            .slot_cfg = .{
                .data_bit_width = sys.I2S_DATA_BIT_WIDTH_32BIT,
                .slot_bit_width = sys.I2S_SLOT_BIT_WIDTH_32BIT,
                .ws_width = 32,
            },
            .gpio_cfg = .{
                .bclk = board.mic.pin_bclk,
                .ws = board.mic.pin_ws,
                .din = board.mic.pin_din,
            },
        };
        try idf.err.espCheckError(i2s_channel_init_std_mode(self.rx_chan, &rx_std_cfg));
        try idf.i2s.channelEnable(self.rx_chan);

        // 2. 初始化 MAX98357A 功放喇叭 (I2S_NUM_1 TX)
        // 真正开启硬件 auto_clear_after_cb = true：无数据时 DMA 自动输出 0 静音，彻底根治尾音循环与断句复读！
        const tx_chan_cfg = I2sChanConfig{
            .id = sys.I2S_NUM_1,
            .role = sys.I2S_ROLE_MASTER,
            .dma_desc_num = 8,
            .dma_frame_num = 320, // 8 * 20ms = 160ms DMA 缓冲
            .auto_clear_after_cb = true,
            .auto_clear_before_cb = true,
        };
        try idf.err.espCheckError(i2s_new_channel(&tx_chan_cfg, &self.tx_chan, null));

        const tx_std_cfg = I2sStdConfig{
            .clk_cfg = .{ .sample_rate_hz = board.speaker.sample_rate },
            .slot_cfg = .{
                .data_bit_width = sys.I2S_DATA_BIT_WIDTH_16BIT,
                .slot_bit_width = sys.I2S_SLOT_BIT_WIDTH_16BIT,
                .slot_mode = sys.I2S_SLOT_MODE_MONO,
                .slot_mask = sys.I2S_STD_SLOT_BOTH,
                .ws_width = 16,
            },
            .gpio_cfg = .{
                .bclk = board.speaker.pin_bclk,
                .ws = board.speaker.pin_ws,
                .dout = board.speaker.pin_dout,
            },
        };
        try idf.err.espCheckError(i2s_channel_init_std_mode(self.tx_chan, &tx_std_cfg));
        try idf.i2s.channelEnable(self.tx_chan);

        return self;
    }

    /// 直接同步写一段 16-bit PCM 到 I2S TX（仅供后台播放线程与开机音使用）
    pub fn playPcm(self: *Audio, samples: []const i16) !void {
        var written: usize = 0;
        const bytes = std.mem.sliceAsBytes(samples);
        try idf.i2s.channelWrite(self.tx_chan, bytes.ptr, bytes.len, &written, 1000);
    }

    /// 无损入队语音流 PCM（16kHz 原始音量）：
    /// 2MB PSRAM 缓冲可零等待吸收 ~95 秒连续长回复；即使遇到数分钟长故事写满缓冲，也通过 10ms 流控反压等待消费，绝不截断拼贴音节导致混音！
    pub fn enqueuePcm(self: *Audio, samples: []const i16) void {
        if (samples.len == 0) return;
        const ring = g_play_buf orelse return;

        var offset: usize = 0;
        while (offset < samples.len) {
            if (@atomicLoad(bool, &self.playback_aborted, .acquire)) return;
            const w = @atomicLoad(usize, &g_play_w, .monotonic);
            const r = @atomicLoad(usize, &g_play_r, .acquire);
            const free_space = play_ring_cap -| (w -% r);
            if (free_space == 0) {
                idf.rtos.Task.delayMs(10);
                continue;
            }
            const to_write = @min(samples.len - offset, free_space);
            for (0..to_write) |i| {
                ring[(w +% i) & play_ring_mask] = samples[offset + i];
            }
            @atomicStore(bool, &g_play_flush_done, false, .release);
            @atomicStore(usize, &g_play_w, w +% to_write, .release);
            offset += to_write;
        }
    }

    /// 兼容旧接口：入队流式语音（音量在播放线程出队时按最新 config.settings.volume 实时缩放）
    pub fn playPcmScaled(self: *Audio, samples: []const i16, _: u8) !void {
        self.enqueuePcm(samples);
    }

    /// 通知播放线程本轮服务端音频已下发完毕（剩余不足预缓冲阈值的尾音也立即播完）
    pub fn finishPlaybackTurn(_: *Audio) void {
        @atomicStore(bool, &g_play_flush_done, true, .release);
    }

    /// 当前喇叭是否仍在播出（含 PSRAM 缓冲中尚未播完的句子）
    pub fn isPlaying(_: *const Audio) bool {
        const w = @atomicLoad(usize, &g_play_w, .acquire);
        const r = @atomicLoad(usize, &g_play_r, .acquire);
        return (w -% r) > 0 or @atomicLoad(bool, &g_play_active, .acquire);
    }

    /// 供声学前端取出同步的喇叭播放参考波形
    pub fn popSpeakerRef(_: *Audio, out: []i16) bool {
        return g_ref_ring.pop(out);
    }

    /// 用户插话打断时立刻清空 PSRAM 播音缓冲（<20ms 瞬时闭嘴）
    pub fn abortPlayback(self: *Audio) void {
        @atomicStore(bool, &self.playback_aborted, true, .release);
        const w = @atomicLoad(usize, &g_play_w, .acquire);
        @atomicStore(usize, &g_play_r, w, .release);
        @atomicStore(bool, &g_play_flush_done, true, .release);
        @atomicStore(bool, &g_play_active, false, .release);
        g_ref_ring.clear();
    }

    /// 新一轮播音开始前清除打断标志
    pub fn allowPlayback(self: *Audio) void {
        @atomicStore(bool, &self.playback_aborted, false, .release);
    }

    pub fn playSilence(self: *Audio, duration_ms: u32) !void {
        const total_samples: usize = (@as(usize, board.speaker.sample_rate) * duration_ms) / 1000;
        const zeros: [256]i16 = @splat(0);
        var i: usize = 0;
        while (i < total_samples) {
            const n = @min(zeros.len, total_samples - i);
            try self.playPcm(zeros[0..n]);
            i += n;
        }
    }

    /// 开机双音提示音（启动时尚未开启后台播放线程，直接同步写 I2S）
    pub fn playStartupChime(self: *Audio) !void {
        try self.playToneDirect(587.33, 130, 7200); // D5
        try self.playToneDirect(880.00, 180, 7200); // A5
    }

    pub fn playBeep(self: *Audio) !void {
        try self.playToneDirect(784.00, 55, 6800); // G5
    }

    /// 异步触发一次交互提示音（零阻塞）
    pub fn triggerBeep(_: *Audio) void {
        _ = @atomicRmw(u32, &beep_req_seq, .Add, 1, .release);
    }

    /// 启动独立流式播音 + 提示音后台线程（绑定到 Core 1，独占 I2S TX 避免并发写冲突）
    pub fn startBeepWorker(self: *Audio) !void {
        beep_audio_ptr = self;
        _ = try idf.rtos.Task.createPinnedToCore(audioTxWorkerTask, "zig_play", 8192, null, 3, 1);
    }

    fn playToneDirect(self: *Audio, freq_hz: f32, duration_ms: u32, amplitude: f32) !void {
        const vol = config.settings.volume;
        if (vol == 0) return;
        const scale: i32 = @min(vol, 100);
        const sr: f32 = @floatFromInt(board.speaker.sample_rate);
        const total_samples: usize = (@as(usize, board.speaker.sample_rate) * duration_ms) / 1000;
        var buf: [256]i16 = undefined;
        var i: usize = 0;
        while (i < total_samples) {
            const n: usize = @min(@as(usize, buf.len), total_samples - i);
            for (0..n) |j| {
                const t: f32 = @floatFromInt(i + j);
                const raw: i32 = @intFromFloat(@sin(2.0 * std.math.pi * freq_hz * t / sr) * amplitude);
                buf[j] = @intCast(@divTrunc(raw * scale, 100));
            }
            try self.playPcm(buf[0..n]);
            i += n;
        }
    }

    /// 非阻塞尝试读取一帧完整麦克风采样（如 20ms = 320 样本）：无已就绪 DMA 块时 0ms 立即返回 0，绝不阻塞网络收包！
    pub fn tryReadMicFrame(self: *Audio, out: []i16) usize {
        var raw: [160]i32 = undefined;
        const target: usize = @min(out.len, 320);
        if (target == 0) return 0;

        var total: usize = 0;
        while (total < target) {
            const step: usize = @min(target - total, raw.len);
            const wait_ms: u32 = if (total == 0) 0 else 25;
            var bytes_read: usize = 0;
            _ = idf.i2s.channelRead(self.rx_chan, &raw, step * @sizeOf(i32), &bytes_read, wait_ms) catch {};
            const got = bytes_read / @sizeOf(i32);
            if (got == 0) break;
            for (0..got) |i| {
                out[total + i] = @intCast(std.math.clamp(raw[i] >> 14, std.math.minInt(i16), std.math.maxInt(i16)));
            }
            total += got;
            if (got < step and total == got) {
                // 首读仅拿到部分字节，下一轮带 25ms 超时补齐
                continue;
            }
            if (got < step) break;
        }
        return total;
    }

    /// 从麦克风读取原始 32-bit 采样并转为 16-bit PCM（带超时 ms，保留已读部分不丢帧）
    pub fn readMicPcm16Timeout(self: *Audio, out: []i16, timeout_ms: u32) !usize {
        var raw: [256]i32 = undefined;
        var total: usize = 0;
        while (total < out.len) {
            const n: usize = @min(out.len - total, raw.len);
            var bytes_read: usize = 0;
            const ok = if (idf.i2s.channelRead(self.rx_chan, &raw, n * @sizeOf(i32), &bytes_read, timeout_ms)) |_| true else |_| false;
            const count = bytes_read / @sizeOf(i32);
            if (count > 0) {
                for (0..count) |i| {
                    out[total + i] = @intCast(std.math.clamp(raw[i] >> 14, std.math.minInt(i16), std.math.maxInt(i16)));
                }
                total += count;
            }
            if (!ok or count < n) break;
        }
        return total;
    }

    pub fn readMicPcm16(self: *Audio, out: []i16) !usize {
        return self.readMicPcm16Timeout(out, 1000);
    }
};

var beep_audio_ptr: ?*Audio = null;
var beep_req_seq: u32 = 0;

fn audioTxWorkerTask(_: ?*anyopaque) callconv(.c) void {
    var handled_beep: u32 = 0;
    var streaming = false;
    var prebuffer_wait_ticks: u8 = 0;
    var tail_hold_ticks: u8 = 0; // 覆盖 160ms I2S TX DMA 硬件队列排空 + 60ms 腔体余振
    var chunk: [320]i16 = undefined; // 20ms @ 16kHz

    while (true) {
        const snd = beep_audio_ptr orelse {
            idf.rtos.Task.delayMs(20);
            continue;
        };

        // 1. 优先响应短促交互提示音
        const cur_beep = @atomicLoad(u32, &beep_req_seq, .acquire);
        if (cur_beep != handled_beep) {
            handled_beep = cur_beep;
            snd.playBeep() catch {};
        }

        // 2. 流式播音抖动缓冲出队
        const ring = g_play_buf orelse {
            idf.rtos.Task.delayMs(10);
            continue;
        };
        if (@atomicLoad(bool, &snd.playback_aborted, .acquire)) {
            streaming = false;
            prebuffer_wait_ticks = 0;
            tail_hold_ticks = 0;
            @atomicStore(bool, &g_play_active, false, .release);
            idf.rtos.Task.delayMs(10);
            continue;
        }

        const w = @atomicLoad(usize, &g_play_w, .acquire);
        var r = @atomicLoad(usize, &g_play_r, .monotonic);
        const avail = w -% r;
        const flush_done = @atomicLoad(bool, &g_play_flush_done, .acquire);

        if (!streaming) {
            if (avail > 0 and prebuffer_wait_ticks < 30) {
                prebuffer_wait_ticks += 1;
            } else if (avail == 0) {
                prebuffer_wait_ticks = 0;
            }
            // 对齐浏览器 VoicePlayer：攒够 240ms 或满 250ms 超时或收到 audio.done 即刻开播，杜绝短分句尾音卡住
            if (avail >= prebuffer_samples or (avail > 0 and (flush_done or prebuffer_wait_ticks >= 25))) {
                streaming = true;
                prebuffer_wait_ticks = 0;
                @atomicStore(bool, &g_play_active, true, .release);
            } else {
                if (tail_hold_ticks > 0) {
                    tail_hold_ticks -= 1;
                } else {
                    @atomicStore(bool, &g_play_active, false, .release);
                }
                idf.rtos.Task.delayMs(10);
                continue;
            }
        }

        if (avail == 0) {
            streaming = false;
            if (tail_hold_ticks > 0) {
                tail_hold_ticks -= 1;
            } else {
                @atomicStore(bool, &g_play_active, false, .release);
            }
            idf.rtos.Task.delayMs(10);
            continue;
        }

        const n = @min(chunk.len, avail);
        const ui_vol: i32 = @min(config.settings.volume, 100);
        if (ui_vol == 0) {
            @memset(chunk[0..n], 0);
        } else {
            // MAX98357A (+12dB = 3.98x 增益) 在 ±8230 (-12dBFS) 即达 3.3V 满摆幅；超过该值会削波成方波使电流翻倍，
            // 若恰逢 Wi-Fi 2.4GHz 射频发包 (~380mA) 极易瞬间拉低 3.3V LDO 触发 ESP32-S3 Level-7 (2.80V) 掉电复位 (Brownout)。
            // 将 UI 0..100% 精准映射至 0..26% 线性不削波满摆幅区间，并加 ±8000 峰值保护 + 单帧 RMS 能量限幅，兼顾洪亮清晰与供电绝对稳健！
            const hw_scale: i32 = @max(1, @divTrunc(ui_vol * 26, 100));
            var sq_sum: u64 = 0;
            for (0..n) |i| {
                const s: i32 = ring[(r +% i) & play_ring_mask];
                const scaled = std.math.clamp(@divTrunc(s * hw_scale, 100), -8000, 8000);
                chunk[i] = @intCast(scaled);
                sq_sum += @intCast(scaled * scaled);
            }
            // 若 20ms 帧持续高能量喊叫 (RMS > 4200)，平滑压低该帧包络防止 LDO 持续大电流跌落
            const max_sq_budget: u64 = @as(u64, n) * (4200 * 4200);
            if (sq_sum > max_sq_budget) {
                const rms_f = @sqrt(@as(f32, @floatFromInt(sq_sum)) / @as(f32, @floatFromInt(n)));
                const atten: i32 = @intFromFloat(@min(256.0, (4200.0 / rms_f) * 256.0));
                for (0..n) |i| {
                    chunk[i] = @intCast(@divTrunc(@as(i32, chunk[i]) * atten, 256));
                }
            }
        }
        r +%= n;
        @atomicStore(usize, &g_play_r, r, .release);

        if (!@atomicLoad(bool, &snd.playback_aborted, .acquire)) {
            tail_hold_ticks = 22; // 220ms 保持 active_speaking，防止 DMA 尾音回灌麦克风
            @atomicStore(bool, &g_play_active, true, .release);
            g_ref_ring.push(chunk[0..n]);
            snd.playPcm(chunk[0..n]) catch |err| {
                std.log.scoped(.audio).warn("I2S 喇叭写入异常: {s}", .{@errorName(err)});
            };
        }
    }
}
