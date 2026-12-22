//! ESP32-S3 纯 Zig 裸机 I2S + GDMA 循环双通道驱动 (零 esp_driver_i2s / esp_driver_dma 依赖)
//! 参考: ESP32-S3 Technical Reference Manual
//!   - I2S0 @ 0x6000_F000 (RX 麦克风, 16kHz 32-bit Mono Left, Philips 标准) -> GDMA IN CH0 (peri_sel = 3)
//!   - I2S1 @ 0x6002_D000 (TX 功放喇叭, 16kHz 16-bit Mono Both, Philips 标准) -> GDMA OUT CH0 (peri_sel = 4)
//!   - GDMA @ 0x6003_F000 (循环链表描述符，零中断开销，TX 自动回写 owner=0 + 按需清零静音)

const std = @import("std");
const builtin = @import("builtin");
const gpio = @import("gpio.zig");
const rt = if (builtin.os.tag == .freestanding) struct {
    extern fn vTaskDelay(ticks: u32) void;
} else struct {
    fn vTaskDelay(_: u32) void {}
};

inline fn sleepMs(ms: u32) void {
    const ticks: u32 = if (ms == 0) 0 else @max(@as(u32, 1), (ms * 100 + 999) / 1000);
    rt.vTaskDelay(ticks);
}

// ======================== 寄存器基址 ========================

const system_base: usize = 0x600C_0000;
const reg_perip_clk_en0: *volatile u32 = @ptrFromInt(system_base + 0x18);
const reg_perip_clk_en1: *volatile u32 = @ptrFromInt(system_base + 0x1C);
const reg_perip_rst_en0: *volatile u32 = @ptrFromInt(system_base + 0x20);
const reg_perip_rst_en1: *volatile u32 = @ptrFromInt(system_base + 0x24);

const bit_i2s0_clk: u32 = 1 << 4;
const bit_i2s1_clk: u32 = 1 << 21;
const bit_dma_clk: u32 = 1 << 6;

const i2s0_base: usize = 0x6000_F000;
const i2s1_base: usize = 0x6002_D000;
const gdma_base: usize = 0x6003_F000;

// GPIO Matrix 信号索引 (soc/gpio_sig_map.h)
const sig_i2s0i_sd_in: u32 = 25;
const sig_i2s0i_bck_out: u32 = 26;
const sig_i2s0i_ws_out: u32 = 27;
const sig_i2s1o_bck_out: u32 = 28;
const sig_i2s1o_ws_out: u32 = 29;
const sig_i2s1o_sd_out: u32 = 30;

// GDMA 通道选择: 使用最高通道 CH4 (stride = 0xC0 -> offset = 0x300)，彻底避开 WPA2 AES/SHA 硬件加密从 CH0 起分配的共享通道
const gdma_ch_off: usize = 4 * 0xC0;

// GDMA 外设触发源编号 (gdma_reg.h)
const gdma_peri_i2s0: u32 = 3;
const gdma_peri_i2s1: u32 = 4;

// ======================== GDMA 硬件描述符 ========================

/// ESP32-S3 GDMA 12 字节硬件描述符 (与 hal/dma_types.h dma_descriptor_t 逐位对齐)
pub const DmaDesc = extern struct {
    dw0: packed struct(u32) {
        size: u12,
        length: u12,
        _rsv24_27: u4 = 0,
        err_eof: u1 = 0,
        _rsv29: u1 = 0,
        suc_eof: u1 = 0,
        owner: u1 = 1, // 1 = DMA 持有, 0 = CPU 持有
    },
    buf: u32,
    next: u32,
};

// ======================== 静态 DMA 环形缓冲 (内部 DRAM) ========================

pub const dma_desc_num: usize = 8;
pub const frame_samples: usize = 320; // 20ms @ 16kHz

const rx_desc_bytes: usize = frame_samples * @sizeOf(i32); // 1280 bytes
const tx_desc_bytes: usize = frame_samples * @sizeOf(i16); // 640 bytes

var rx_descs: [dma_desc_num]DmaDesc align(4) = undefined;
var rx_bufs: [dma_desc_num][frame_samples]i32 align(4) = undefined;

var tx_descs: [dma_desc_num]DmaDesc align(4) = undefined;
var tx_bufs: [dma_desc_num][frame_samples]i16 align(4) = undefined;

inline fn reg(base: usize, off: usize) *volatile u32 {
    return @ptrFromInt(base + off);
}

inline fn volatileLoadOwner(desc: *const DmaDesc) u1 {
    const raw: *const volatile u32 = @ptrCast(&desc.dw0);
    return @truncate(raw.* >> 31);
}

inline fn volatileSetOwner(desc: *DmaDesc, owner: u1, len: u12, suc_eof: u1) void {
    const raw: *volatile u32 = @ptrCast(&desc.dw0);
    const val: u32 = @as(u32, desc.dw0.size) |
        (@as(u32, len) << 12) |
        (@as(u32, suc_eof) << 30) |
        (@as(u32, owner) << 31);
    raw.* = val;
}

/// 使能 GDMA 时钟 (不全局复位，避免干扰其他外设)
fn ensureGdmaClock() void {
    reg_perip_clk_en1.* |= bit_dma_clk;
    reg_perip_rst_en1.* &= ~bit_dma_clk;
    reg(gdma_base, 0x3C8).* |= (1 << 4); // GDMA_MISC_CONF.GDMA_CLK_EN
}

/// ESP32-S3 16kHz 精确零误差时钟分频：
/// PLL_160M / (39 + 1/16) = 4,096,000.000 Hz (MCLK = 256 * 16kHz)
/// 严格遵循 ESP32-S3 硅片双重分频勘误序列 (i2s_ll.h)
fn configureClkm16k(clkm_conf: *volatile u32, clkm_div: *volatile u32, extra_bits: u32) void {
    // 1. 先切到小分频 (div_num=2, yn1=0, y=1, z=0, x=0)
    clkm_conf.* = extra_bits | (2 << 27) | (1 << 26) | 2; // CLK_SEL=PLL160M, ACTIVE=1, DIV_NUM=2
    clkm_div.* = (1 << 9); // y = 1

    // 2. 再写入目标小数分频 (1/16 -> yn1=0, x=15, y=0, z=1)
    clkm_div.* = (15 << 18) | (0 << 9) | 1;

    // 3. 最后写入目标整数分频 N=39
    clkm_conf.* = extra_bits | (2 << 27) | (1 << 26) | 39;
}

// ======================== I2S0 RX (ICS-43434 麦克风) ========================

pub const RxChannel = struct {
    cur_desc: usize = 0,
    sample_off: usize = 0,

    pub fn init(pin_bclk: u6, pin_ws: u6, pin_din: u6) RxChannel {
        // 1. 打开 I2S0 与 GDMA 时钟并复位 I2S0
        reg_perip_clk_en0.* |= bit_i2s0_clk;
        reg_perip_rst_en0.* |= bit_i2s0_clk;
        reg_perip_rst_en0.* &= ~bit_i2s0_clk;
        ensureGdmaClock();

        // 2. GPIO Matrix 路由
        _ = gpio.Pin.routeOutputSignal(pin_bclk, sig_i2s0i_bck_out);
        _ = gpio.Pin.routeOutputSignal(pin_ws, sig_i2s0i_ws_out);
        _ = gpio.Pin.routeInputSignal(pin_din, sig_i2s0i_sd_in, .none);

        // 3. 配置 I2S0 RX 时钟 (MCLK = 4.096MHz, BCK = MCLK/4 = 1.024MHz, WS = 16kHz)
        configureClkm16k(reg(i2s0_base, 0x30), reg(i2s0_base, 0x38), 0);

        // 4. 配置 I2S0 RX 为 Philips 标准 32-bit Mono Left Master
        // RX_TDM_EN(19) | RX_LEFT_ALIGN(15) | RX_PCM_BYPASS(12) | RX_MONO_FST_VLD(9) | RX_MONO(5)
        reg(i2s0_base, 0x20).* = (1 << 19) | (1 << 15) | (1 << 12) | (1 << 9) | (1 << 5);

        // RX_MSB_SHIFT(29) | TDM_CHAN_BITS=31(24) | HALF_SAMPLE_BITS=31(18) | BITS_MOD=31(13) | BCK_DIV=3(7) | WS_WIDTH=31(0)
        reg(i2s0_base, 0x28).* = (1 << 29) | (31 << 24) | (31 << 18) | (31 << 13) | (3 << 7) | 31;

        // TDM_TOT_CHAN_NUM = 1 (2 slots), 仅启用左声道 slot 0
        reg(i2s0_base, 0x50).* = (1 << 16) | 0x01;

        // 每个描述符 1280 字节触发一次 EOF
        reg(i2s0_base, 0x64).* = rx_desc_bytes;

        // 复位 RX 与 RX AFIFO 并同步寄存器到时钟域
        reg(i2s0_base, 0x20).* |= (1 << 0) | (1 << 1);
        reg(i2s0_base, 0x20).* &= ~@as(u32, (1 << 0) | (1 << 1));
        reg(i2s0_base, 0x20).* |= (1 << 8); // RX_UPDATE
        while ((reg(i2s0_base, 0x20).* & (1 << 8)) != 0) {}

        // 5. 构建循环 DMA 描述符链
        for (0..dma_desc_num) |i| {
            @memset(&rx_bufs[i], 0);
            rx_descs[i] = .{
                .dw0 = .{
                    .size = rx_desc_bytes,
                    .length = 0,
                    .suc_eof = 0,
                    .owner = 1,
                },
                .buf = @intFromPtr(&rx_bufs[i]),
                .next = @intFromPtr(&rx_descs[(i + 1) % dma_desc_num]),
            };
        }

        // 6. 配置并启动 GDMA IN CH4 (peri_sel = 3 -> I2S0)
        const in_conf0 = reg(gdma_base, gdma_ch_off + 0x00);
        in_conf0.* = 1; // IN_RST
        in_conf0.* = (1 << 3) | (1 << 2); // IN_DATA_BURST_EN | INDSCR_BURST_EN
        reg(gdma_base, gdma_ch_off + 0x04).* = 0; // IN_CHECK_OWNER = 0 (永不卡死)
        reg(gdma_base, gdma_ch_off + 0x10).* = 0; // 关闭中断 (轮询 owner 位零开销)
        reg(gdma_base, gdma_ch_off + 0x14).* = 0xFFFF_FFFF; // 清空挂起状态
        reg(gdma_base, gdma_ch_off + 0x48).* = gdma_peri_i2s0; // GDMA_IN_PERI_SEL_CH4

        const addr20: u32 = @truncate(@intFromPtr(&rx_descs[0]) & 0xFFFFF);
        reg(gdma_base, gdma_ch_off + 0x20).* = (1 << 22) | (1 << 20) | addr20; // INLINK_START | INLINK_AUTO_RET | ADDR

        // 7. 启动 I2S0 RX
        reg(i2s0_base, 0x20).* |= (1 << 8);
        while ((reg(i2s0_base, 0x20).* & (1 << 8)) != 0) {}
        reg(i2s0_base, 0x20).* |= (1 << 2); // RX_START

        return .{};
    }

    /// 读取 32-bit 原始麦克风样本；timeout_ms == 0 时严格非阻塞返回 0
    pub fn read(self: *RxChannel, out: []i32, timeout_ms: u32) usize {
        var copied: usize = 0;
        var waited_ms: u32 = 0;

        while (copied < out.len) {
            const desc = &rx_descs[self.cur_desc];
            if (volatileLoadOwner(desc) != 0) {
                if (waited_ms >= timeout_ms) break;
                if (builtin.os.tag == .freestanding) {
                    const step: u32 = @min(@as(u32, 2), timeout_ms - waited_ms);
                    sleepMs(step);
                    waited_ms += step;
                } else break;
                continue;
            }

            const avail = frame_samples - self.sample_off;
            const take = @min(avail, out.len - copied);
            @memcpy(out[copied .. copied + take], rx_bufs[self.cur_desc][self.sample_off .. self.sample_off + take]);
            copied += take;
            self.sample_off += take;

            if (self.sample_off >= frame_samples) {
                self.sample_off = 0;
                // 归还描述符给 DMA
                volatileSetOwner(desc, 1, 0, 0);
                self.cur_desc = (self.cur_desc + 1) % dma_desc_num;
            }
        }
        return copied;
    }
};

// ======================== I2S1 TX (MAX98357A 功放喇叭) ========================

pub const TxChannel = struct {
    write_desc: usize = 0,
    sample_off: usize = 0,

    pub fn init(pin_bclk: u6, pin_ws: u6, pin_dout: u6) TxChannel {
        // 1. 打开 I2S1 与 GDMA 时钟并复位 I2S1
        reg_perip_clk_en0.* |= bit_i2s1_clk;
        reg_perip_rst_en0.* |= bit_i2s1_clk;
        reg_perip_rst_en0.* &= ~bit_i2s1_clk;
        ensureGdmaClock();

        // 2. GPIO Matrix 路由
        _ = gpio.Pin.routeOutputSignal(pin_bclk, sig_i2s1o_bck_out);
        _ = gpio.Pin.routeOutputSignal(pin_ws, sig_i2s1o_ws_out);
        _ = gpio.Pin.routeOutputSignal(pin_dout, sig_i2s1o_sd_out);

        // 3. 配置 I2S1 TX 时钟 (MCLK = 4.096MHz, BCK = MCLK/8 = 512kHz, WS = 16kHz)
        configureClkm16k(reg(i2s1_base, 0x34), reg(i2s1_base, 0x3C), 1 << 29); // TX_CLKM_CONF.CLK_EN = 1

        // 4. 配置 I2S1 TX 为 Philips 标准 16-bit Mono Both Master
        // TX_TDM_EN(19) | TX_LEFT_ALIGN(15) | TX_STOP_EN(13) | TX_PCM_BYPASS(12) | TX_MONO_FST_VLD(9) | TX_CHAN_EQUAL(6) | TX_MONO(5)
        reg(i2s1_base, 0x24).* = (1 << 19) | (1 << 15) | (1 << 13) | (1 << 12) | (1 << 9) | (1 << 6) | (1 << 5);

        // TX_BCK_NO_DLY(30) | TX_MSB_SHIFT(29) | TDM_CHAN_BITS=15(24) | HALF_SAMPLE_BITS=15(18) | BITS_MOD=15(13) | BCK_DIV=7(7) | WS_WIDTH=15(0)
        reg(i2s1_base, 0x2C).* = (1 << 30) | (1 << 29) | (15 << 24) | (15 << 18) | (15 << 13) | (7 << 7) | 15;

        // TDM_TOT_CHAN_NUM = 1 (2 slots), 左右声道同时输出单声道
        reg(i2s1_base, 0x54).* = (1 << 16) | 0x03;

        // 复位 TX 与 TX AFIFO 并同步寄存器
        reg(i2s1_base, 0x24).* |= (1 << 0) | (1 << 1);
        reg(i2s1_base, 0x24).* &= ~@as(u32, (1 << 0) | (1 << 1));
        reg(i2s1_base, 0x24).* |= (1 << 8); // TX_UPDATE
        while ((reg(i2s1_base, 0x24).* & (1 << 8)) != 0) {}

        // 5. 构建循环 DMA 描述符链（全静音初始化）
        for (0..dma_desc_num) |i| {
            @memset(&tx_bufs[i], 0);
            tx_descs[i] = .{
                .dw0 = .{
                    .size = tx_desc_bytes,
                    .length = tx_desc_bytes,
                    .suc_eof = 1,
                    .owner = 1,
                },
                .buf = @intFromPtr(&tx_bufs[i]),
                .next = @intFromPtr(&tx_descs[(i + 1) % dma_desc_num]),
            };
        }

        // 6. 配置并启动 GDMA OUT CH4 (peri_sel = 4 -> I2S1)
        // OUT_DATA_BURST_EN(5) | OUTDSCR_BURST_EN(4) | OUT_EOF_MODE(3) | OUT_AUTO_WRBACK(2)
        const out_conf0 = reg(gdma_base, gdma_ch_off + 0x60);
        out_conf0.* = 1; // OUT_RST
        out_conf0.* = (1 << 5) | (1 << 4) | (1 << 3) | (1 << 2);
        reg(gdma_base, gdma_ch_off + 0x64).* = 0; // OUT_CHECK_OWNER = 0 (欠载时不卡死，配合自动清零输出纯净静音)
        reg(gdma_base, gdma_ch_off + 0x70).* = 0; // 关闭中断
        reg(gdma_base, gdma_ch_off + 0x74).* = 0xFFFF_FFFF;
        reg(gdma_base, gdma_ch_off + 0xA8).* = gdma_peri_i2s1; // GDMA_OUT_PERI_SEL_CH4

        const addr20: u32 = @truncate(@intFromPtr(&tx_descs[0]) & 0xFFFFF);
        reg(gdma_base, gdma_ch_off + 0x80).* = (1 << 21) | addr20; // OUTLINK_START | ADDR

        // 7. 启动 I2S1 TX
        reg(i2s1_base, 0x24).* |= (1 << 8);
        while ((reg(i2s1_base, 0x24).* & (1 << 8)) != 0) {}
        reg(i2s1_base, 0x24).* |= (1 << 2); // TX_START

        return .{};
    }

    /// 推进写游标并将已被 DMA 播完（owner==0）的描述符清零归还，防止空隙期间重复播放尾音
    pub fn clearCompleted(self: *TxChannel) void {
        if (self.sample_off > 0) {
            @memset(tx_bufs[self.write_desc][self.sample_off..], 0);
            self.sample_off = 0;
            volatileSetOwner(&tx_descs[self.write_desc], 1, tx_desc_bytes, 1);
            self.write_desc = (self.write_desc + 1) % dma_desc_num;
        }
        var n: usize = 0;
        while (n < dma_desc_num and volatileLoadOwner(&tx_descs[self.write_desc]) == 0) : (n += 1) {
            @memset(&tx_bufs[self.write_desc], 0);
            volatileSetOwner(&tx_descs[self.write_desc], 1, tx_desc_bytes, 1);
            self.write_desc = (self.write_desc + 1) % dma_desc_num;
        }
    }

    /// 立即将整个 TX DMA 环清零（打断闭嘴时使用）
    pub fn clearAll(self: *TxChannel) void {
        for (0..dma_desc_num) |i| {
            @memset(&tx_bufs[i], 0);
        }
        self.sample_off = 0;
    }

    /// 写入 16-bit Mono PCM 样本到循环 TX DMA 队列（自动流控等待空闲描述符）
    pub fn write(self: *TxChannel, samples: []const i16, timeout_ms: u32) void {
        var pos: usize = 0;
        var waited_ms: u32 = 0;

        while (pos < samples.len) {
            if (self.sample_off == 0) {
                const desc = &tx_descs[self.write_desc];
                if (volatileLoadOwner(desc) != 0) {
                    if (waited_ms >= timeout_ms) break;
                    if (builtin.os.tag == .freestanding) {
                        const step: u32 = @min(@as(u32, 2), timeout_ms - waited_ms);
                        sleepMs(step);
                        waited_ms += step;
                    } else break;
                    continue;
                }
            }

            const space = frame_samples - self.sample_off;
            const take = @min(space, samples.len - pos);
            @memcpy(tx_bufs[self.write_desc][self.sample_off .. self.sample_off + take], samples[pos .. pos + take]);
            pos += take;
            self.sample_off += take;

            if (self.sample_off >= frame_samples) {
                self.sample_off = 0;
                volatileSetOwner(&tx_descs[self.write_desc], 1, tx_desc_bytes, 1);
                self.write_desc = (self.write_desc + 1) % dma_desc_num;
            }
        }
    }
};

// ======================== 本机单元测试 ========================

test "DmaDesc matches ESP32-S3 12-byte hardware layout" {
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(DmaDesc));
    var d = DmaDesc{
        .dw0 = .{
            .size = 640,
            .length = 640,
            .suc_eof = 1,
            .owner = 1,
        },
        .buf = 0x3FC9_0000,
        .next = 0x3FC9_1000,
    };
    const raw: u32 = @bitCast(d.dw0);
    // bits 0..11 = 640, bits 12..23 = 640, bit 30 = 1, bit 31 = 1
    const expected: u32 = 640 | (640 << 12) | (1 << 30) | (1 << 31);
    try std.testing.expectEqual(expected, raw);
    try std.testing.expectEqual(@as(u1, 1), volatileLoadOwner(&d));
    volatileSetOwner(&d, 0, 640, 1);
    try std.testing.expectEqual(@as(u1, 0), volatileLoadOwner(&d));
}
