//! Zig I2S 双通道音频驱动 (ESP32-S3, SOC_I2S_HW_VERSION_2)
//! - 麦克风：ICS-43434 (I2S_NUM_0, RX, 16kHz 32-bit -> 16-bit PCM)
//! - 喇叭功放：MAX98357A (I2S_NUM_1, TX, 16kHz 16-bit Mono PCM)

const std = @import("std");
const idf = @import("esp_idf");
const sys = idf.sys;
const board = @import("board.zig");
const config = @import("config.zig");
const dsp = @import("dsp.zig");

/// 与 ESP-IDF v6.1.1 driver/i2s_std.h (ESP32-S3 HW_VERSION_2) 严格对齐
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

extern fn i2s_channel_init_std_mode(handle: sys.i2s_chan_handle_t, std_cfg: *const I2sStdConfig) sys.esp_err_t;

/// 静态 BSS 喇叭参考环形缓冲（16 KB，不占用 main_task 任务栈）
var g_ref_ring: dsp.RefRing = .{};

pub const Audio = struct {
    rx_chan: sys.i2s_chan_handle_t = null,
    tx_chan: sys.i2s_chan_handle_t = null,
    playback_aborted: bool = false,

    pub fn init() !Audio {
        var self = Audio{};

        // 1. 初始化 ICS-43434 麦克风 (I2S_NUM_0 RX)
        var rx_chan_cfg: sys.i2s_chan_config_t = std.mem.zeroes(sys.i2s_chan_config_t);
        rx_chan_cfg.id = sys.I2S_NUM_0;
        rx_chan_cfg.role = sys.I2S_ROLE_MASTER;
        rx_chan_cfg.dma_desc_num = 6;
        rx_chan_cfg.dma_frame_num = 240;
        rx_chan_cfg.auto_clear_before_cb = true;
        try idf.i2s.newChannel(&rx_chan_cfg, null, &self.rx_chan);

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
        // 12×240 = 180ms 播音环形缓冲，彻底吸收网络抖动与并发录音间隙，杜绝播音卡顿
        var tx_chan_cfg: sys.i2s_chan_config_t = std.mem.zeroes(sys.i2s_chan_config_t);
        tx_chan_cfg.id = sys.I2S_NUM_1;
        tx_chan_cfg.role = sys.I2S_ROLE_MASTER;
        tx_chan_cfg.dma_desc_num = 12;
        tx_chan_cfg.dma_frame_num = 240;
        tx_chan_cfg.auto_clear_before_cb = true;
        try idf.i2s.newChannel(&tx_chan_cfg, &self.tx_chan, null);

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

    /// 播放一段 16-bit PCM 单声道音频
    pub fn playPcm(self: *Audio, samples: []const i16) !void {
        var written: usize = 0;
        const bytes = std.mem.sliceAsBytes(samples);
        try idf.i2s.channelWrite(self.tx_chan, bytes.ptr, bytes.len, &written, 1000);
    }

    /// 按音量百分比 (0..100) 缩放后播放 16-bit PCM 音频，并同步喂给 AEC 参考队列
    pub fn playPcmScaled(self: *Audio, samples: []const i16, volume: u8) !void {
        if (volume == 0 or samples.len == 0) return;
        if (@atomicLoad(bool, &self.playback_aborted, .acquire)) return;
        if (volume >= 100) {
            g_ref_ring.push(samples);
            return self.playPcm(samples);
        }
        var buf: [512]i16 = undefined;
        const scale: i32 = @min(volume, 100);
        var offset: usize = 0;
        while (offset < samples.len) {
            if (@atomicLoad(bool, &self.playback_aborted, .acquire)) return;
            const n = @min(buf.len, samples.len - offset);
            for (0..n) |i| {
                buf[i] = @intCast(@divTrunc(@as(i32, samples[offset + i]) * scale, 100));
            }
            g_ref_ring.push(buf[0..n]);
            try self.playPcm(buf[0..n]);
            offset += n;
        }
    }

    /// 供声学前端取出同步的喇叭播放参考波形
    pub fn popSpeakerRef(_: *Audio, out: []i16) bool {
        return g_ref_ring.pop(out);
    }

    /// 用户插话打断时立刻中止播音并冲刷静音
    pub fn abortPlayback(self: *Audio) void {
        @atomicStore(bool, &self.playback_aborted, true, .release);
        g_ref_ring.clear();
        self.playSilence(220) catch {};
    }

    /// 新一轮播音开始前清除打断标志
    pub fn allowPlayback(self: *Audio) void {
        @atomicStore(bool, &self.playback_aborted, false, .release);
    }

    /// 播放一段静音，冲刷掉 I2S DMA 环形缓冲里的残留声音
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

    /// 播放一个可爱的开机双音提示音 (用纯 Zig 合成正弦波)
    pub fn playStartupChime(self: *Audio) !void {
        try self.playTone(587.33, 140, 10000); // D5
        try self.playTone(880.00, 200, 10000); // A5
        try self.playSilence(220);
    }

    /// 播放短促清脆的交互提示音（220ms 静音稳稳冲刷全部 12×240=180ms DMA 缓冲）
    pub fn playBeep(self: *Audio) !void {
        try self.playTone(784.00, 55, 9000); // G5
        try self.playSilence(220);
    }

    /// 异步触发一次交互提示音（零阻塞，不卡主循环/按键/屏幕）
    pub fn triggerBeep(_: *Audio) void {
        _ = @atomicRmw(u32, &beep_req_seq, .Add, 1, .release);
    }

    /// 启动轻量后台提示音播放任务
    pub fn startBeepWorker(self: *Audio) !void {
        beep_audio_ptr = self;
        _ = try idf.rtos.Task.create(beepWorkerTask, "zig_beep", 3072, null, 3);
    }

    pub fn playTone(self: *Audio, freq_hz: f32, duration_ms: u32, amplitude: f32) !void {
        const sr: f32 = @floatFromInt(board.speaker.sample_rate);
        const total_samples: usize = (@as(usize, board.speaker.sample_rate) * duration_ms) / 1000;
        var buf: [256]i16 = undefined;
        var i: usize = 0;
        while (i < total_samples) {
            const n: usize = @min(@as(usize, buf.len), total_samples - i);
            for (0..n) |j| {
                const t: f32 = @floatFromInt(i + j);
                const val = @sin(2.0 * std.math.pi * freq_hz * t / sr) * amplitude;
                buf[j] = @intFromFloat(val);
            }
            try self.playPcmScaled(buf[0..n], config.settings.volume);
            i += n;
        }
    }

    /// 从 ICS-43434 读取原始 32-bit 采样并转为 16-bit PCM（带超时 ms，保留已读部分不丢帧）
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
                    // ICS-43434 24-bit 左对齐在 32-bit 中，右移 14 位获得舒适音量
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

fn beepWorkerTask(_: ?*anyopaque) callconv(.c) void {
    var handled: u32 = 0;
    while (true) {
        const cur = @atomicLoad(u32, &beep_req_seq, .acquire);
        if (cur != handled) {
            handled = cur;
            if (beep_audio_ptr) |snd| {
                snd.playBeep() catch {};
            }
        } else {
            idf.rtos.Task.delayMs(15);
        }
    }
}
