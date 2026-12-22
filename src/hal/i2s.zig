//! ESP32-S3 I2S 双通道音频硬件抽象层 (ESP-IDF 6.1.1 最小 C ABI 封装)
//! - I2S0 RX: ICS-43434 / INMP441 麦克风 (16kHz 32-bit Mono Left Master)
//! - I2S1 TX: MAX98357A 功放喇叭 (16kHz 16-bit Mono Both Master + 硬件 auto_clear 静音防复读)

const std = @import("std");
const builtin = @import("builtin");

const is_esp = builtin.os.tag == .freestanding;

const i2s_chan_handle_t = ?*anyopaque;

const I2sChanConfig = extern struct {
    id: c_int,
    role: c_uint, // 0 = MASTER
    dma_desc_num: u32,
    dma_frame_num: u32,
    auto_clear_after_cb: bool = false,
    auto_clear_before_cb: bool = false,
    allow_pd: bool = false,
    intr_priority: c_int = 0,
    tx_destination: c_uint = 0,
    rx_destination: c_uint = 0,
};

const I2sStdClkConfig = extern struct {
    sample_rate_hz: u32,
    clk_src: c_uint = 6, // SOC_MOD_CLK_PLL_F160M
    ext_clk_freq_hz: u32 = 0,
    mclk_multiple: c_uint = 256,
    bclk_div: u32 = 8,
};

const I2sStdSlotConfig = extern struct {
    data_bit_width: c_uint,
    slot_bit_width: c_uint,
    slot_mode: c_uint = 1, // I2S_SLOT_MODE_MONO
    slot_mask: c_uint = 1, // LEFT=1, RIGHT=2, BOTH=3
    ws_width: u32,
    ws_pol: bool = false,
    bit_shift: bool = true,
    left_align: bool = true,
    big_endian: bool = false,
    bit_order_lsb: bool = false,
};

const I2sStdGpioConfig = extern struct {
    mclk: c_int = -1,
    bclk: c_int,
    ws: c_int,
    dout: c_int = -1,
    din: c_int = -1,
    invert_flags: u32 = 0,
};

const I2sStdConfig = extern struct {
    clk_cfg: I2sStdClkConfig,
    slot_cfg: I2sStdSlotConfig,
    gpio_cfg: I2sStdGpioConfig,
};

const idf_i2s = if (is_esp) struct {
    extern fn i2s_new_channel(cfg: *const I2sChanConfig, tx: ?*i2s_chan_handle_t, rx: ?*i2s_chan_handle_t) c_int;
    extern fn i2s_channel_init_std_mode(h: i2s_chan_handle_t, cfg: *const I2sStdConfig) c_int;
    extern fn i2s_channel_enable(h: i2s_chan_handle_t) c_int;
    extern fn i2s_channel_read(h: i2s_chan_handle_t, dst: *anyopaque, size: usize, bytes_read: *usize, timeout_ms: u32) c_int;
    extern fn i2s_channel_write(h: i2s_chan_handle_t, src: *const anyopaque, size: usize, bytes_written: *usize, timeout_ms: u32) c_int;
} else struct {};

pub const RxChannel = struct {
    handle: i2s_chan_handle_t = null,

    pub fn init(pin_bclk: u6, pin_ws: u6, pin_din: u6) RxChannel {
        if (!is_esp) return .{};
        var h: i2s_chan_handle_t = null;
        const chan_cfg = I2sChanConfig{ .id = 0, .role = 0, .dma_desc_num = 8, .dma_frame_num = 320 };
        _ = idf_i2s.i2s_new_channel(&chan_cfg, null, &h);
        const std_cfg = I2sStdConfig{
            .clk_cfg = .{ .sample_rate_hz = 16000 },
            .slot_cfg = .{ .data_bit_width = 32, .slot_bit_width = 32, .slot_mode = 1, .slot_mask = 1, .ws_width = 32 },
            .gpio_cfg = .{ .bclk = pin_bclk, .ws = pin_ws, .din = pin_din },
        };
        _ = idf_i2s.i2s_channel_init_std_mode(h, &std_cfg);
        _ = idf_i2s.i2s_channel_enable(h);
        return .{ .handle = h };
    }

    pub fn read(self: *RxChannel, out: []i32, timeout_ms: u32) usize {
        if (!is_esp or self.handle == null or out.len == 0) return 0;
        var bytes_read: usize = 0;
        const rc = idf_i2s.i2s_channel_read(self.handle, out.ptr, out.len * @sizeOf(i32), &bytes_read, timeout_ms);
        if (rc != 0 and bytes_read == 0) return 0;
        return bytes_read / @sizeOf(i32);
    }
};

pub const TxChannel = struct {
    handle: i2s_chan_handle_t = null,

    pub fn init(pin_bclk: u6, pin_ws: u6, pin_dout: u6) TxChannel {
        if (!is_esp) return .{};
        var h: i2s_chan_handle_t = null;
        const chan_cfg = I2sChanConfig{
            .id = 1,
            .role = 0,
            .dma_desc_num = 8,
            .dma_frame_num = 320,
            .auto_clear_after_cb = true,
            .auto_clear_before_cb = true,
        };
        _ = idf_i2s.i2s_new_channel(&chan_cfg, &h, null);
        const std_cfg = I2sStdConfig{
            .clk_cfg = .{ .sample_rate_hz = 16000 },
            .slot_cfg = .{ .data_bit_width = 16, .slot_bit_width = 16, .slot_mode = 1, .slot_mask = 3, .ws_width = 16 },
            .gpio_cfg = .{ .bclk = pin_bclk, .ws = pin_ws, .dout = pin_dout },
        };
        _ = idf_i2s.i2s_channel_init_std_mode(h, &std_cfg);
        _ = idf_i2s.i2s_channel_enable(h);
        return .{ .handle = h };
    }

    pub fn clearCompleted(_: *TxChannel) void {}
    pub fn clearAll(_: *TxChannel) void {}

    pub fn write(self: *TxChannel, samples: []const i16, timeout_ms: u32) void {
        if (!is_esp or self.handle == null or samples.len == 0) return;
        var written: usize = 0;
        _ = idf_i2s.i2s_channel_write(self.handle, samples.ptr, samples.len * @sizeOf(i16), &written, timeout_ms);
    }
};

test "I2S C ABI structs match ESP-IDF 6.1.1 layout" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(I2sChanConfig));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(I2sStdClkConfig));
}
