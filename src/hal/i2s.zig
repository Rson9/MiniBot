//! ESP32-S3 纯 Zig 裸机 I2S + GDMA 循环双通道驱动 (零 esp_driver_i2s / esp_hal_i2s 依赖)
//! 参考: ESP32-S3 Technical Reference Manual & ESP-IDF v6.1.1 实机寄存器快照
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

// 与 ESP-IDF 实机快照一致：GDMA CH0 IN -> I2S0 (peri=3), GDMA CH0 OUT -> I2S1 (peri=4)
const gdma_rx_ch_off: usize = 0;
const gdma_tx_ch_off: usize = 0;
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

var gdma_inited: bool = false;

fn ensureGdmaClock() void {
    if (gdma_inited) return;
    gdma_inited = true;
    reg_perip_clk_en1.* |= bit_dma_clk;
    reg_perip_rst_en1.* |= bit_dma_clk;
    reg_perip_rst_en1.* &= ~bit_dma_clk;
    reg(gdma_base, 0x3C8).* = 0; // GDMA_MISC_CONF = 0 (与 ESP-IDF 实机快照一致)
}

/// ESP32-S3 16kHz 精确零误差时钟分频：
/// PLL_160M / (39 + 1/16) = 4,096,000.000 Hz (MCLK = 256 * 16kHz)
/// 输出 clkm=0x34000027, div=0x003C0001 (与 ESP-IDF 实机快照逐位一致)
fn configureClkm16k(clkm_conf: *volatile u32, clkm_div: *volatile u32) void {
    const hi: u32 = (1 << 29) | (2 << 27) | (1 << 26); // CLK_EN/MCLK_SEL | PLL_160M | CLK_ACTIVE
    clkm_conf.* = hi | 2;
    clkm_div.* = (1 << 9); // y = 1
    clkm_div.* = (15 << 18) | (0 << 9) | 1; // 0x003C0001
    clkm_conf.* = hi | 39; // 0x34000027
}

// ======================== I2S0 RX (INMP441 / ICS-43434 麦克风) ========================

pub const RxChannel = struct {
    cur_desc: usize = 0,
    sample_off: usize = 0,
    needs_resync: bool = true,

    pub fn init(pin_bclk: u6, pin_ws: u6, pin_din: u6) RxChannel {
        reg_perip_clk_en0.* |= bit_i2s0_clk;
        reg_perip_rst_en0.* |= bit_i2s0_clk;
        reg_perip_rst_en0.* &= ~bit_i2s0_clk;
        ensureGdmaClock();

        _ = gpio.Pin.routeOutputSignal(pin_bclk, sig_i2s0i_bck_out);
        _ = gpio.Pin.routeOutputSignal(pin_ws, sig_i2s0i_ws_out);
        _ = gpio.Pin.routeInputSignal(pin_din, sig_i2s0i_sd_in, .none);

        // I2S0 全局核心时钟门控位于 TX_CLKM_CONF.CLK_EN (0x34, bit 29)
        reg(i2s0_base, 0x34).* |= (1 << 29);
        configureClkm16k(reg(i2s0_base, 0x30), reg(i2s0_base, 0x38));

        // I2S0 RX: Philips 32-bit Mono Left Master (精确对齐实机快照: c=0x00089624, c1=0x3F7FE19F, tdm=0x00010001, eof=0x500)
        reg(i2s0_base, 0x20).* = (1 << 19) | (1 << 15) | (1 << 12) | (1 << 10) | (1 << 9) | (1 << 5);
        reg(i2s0_base, 0x28).* = (1 << 29) | (31 << 24) | (31 << 18) | (31 << 13) | (3 << 7) | 31;
        reg(i2s0_base, 0x50).* = (1 << 16) | 0x01;
        reg(i2s0_base, 0x64).* = rx_desc_bytes;

        for (0..dma_desc_num) |i| {
            @memset(&rx_bufs[i], 0);
            rx_descs[i] = .{
                .dw0 = .{ .size = rx_desc_bytes, .length = 0, .suc_eof = 0, .owner = 1 },
                .buf = @intFromPtr(&rx_bufs[i]),
                .next = @intFromPtr(&rx_descs[(i + 1) % dma_desc_num]),
            };
        }

        const in_conf0 = reg(gdma_base, gdma_rx_ch_off + 0x00);
        reg(gdma_base, gdma_rx_ch_off + 0x48).* = gdma_peri_i2s0; // GDMA_IN_PERI_SEL
        reg(gdma_base, gdma_rx_ch_off + 0x04).* = 12; // IN_CHECK_OWNER=0, INFIFO_FULL_THRS=12
        reg(gdma_base, gdma_rx_ch_off + 0x10).* = 0;
        reg(gdma_base, gdma_rx_ch_off + 0x14).* = 0xFFFF_FFFF;

        reg(i2s0_base, 0x20).* |= (1 << 0); // RX_RESET
        reg(i2s0_base, 0x20).* &= ~@as(u32, 1 << 0);

        in_conf0.* = 1; // IN_RST = 1
        in_conf0.* = 0; // IN_RST = 0, in_conf0 = 0x00000000 (与 ESP-IDF 一致，不启用未配置块长的 burst)

        reg(i2s0_base, 0x20).* |= (1 << 1); // RX_FIFO_RESET
        reg(i2s0_base, 0x20).* &= ~@as(u32, 1 << 1);

        const addr20: u32 = @truncate(@intFromPtr(&rx_descs[0]) & 0xFFFFF);
        reg(gdma_base, gdma_rx_ch_off + 0x20).* = (1 << 20) | addr20;
        reg(gdma_base, gdma_rx_ch_off + 0x20).* = (1 << 22) | (1 << 20) | addr20; // INLINK_START

        reg(i2s0_base, 0x20).* |= (1 << 8); // RX_UPDATE
        while ((reg(i2s0_base, 0x20).* & (1 << 8)) != 0) {}
        reg(i2s0_base, 0x20).* |= (1 << 2); // RX_START

        return .{};
    }

    /// 检测并恢复 RX 环套圈（8 个描述符全为 owner=0），全部归还后自动锁定到 DMA 下一个写完的槽位，绝不读到撕裂半帧
    fn checkOverrunOrResync(self: *RxChannel) bool {
        var all_done = true;
        for (0..dma_desc_num) |i| {
            if (volatileLoadOwner(&rx_descs[i]) != 0) {
                all_done = false;
                break;
            }
        }
        if (all_done) {
            for (0..dma_desc_num) |i| volatileSetOwner(&rx_descs[i], 1, 0, 0);
            self.sample_off = 0;
            self.needs_resync = true;
            return true;
        }
        if (self.needs_resync) {
            for (0..dma_desc_num) |i| {
                if (volatileLoadOwner(&rx_descs[i]) == 0) {
                    self.cur_desc = i;
                    self.needs_resync = false;
                    return false;
                }
            }
            return true;
        }
        return volatileLoadOwner(&rx_descs[self.cur_desc]) != 0;
    }

    pub fn read(self: *RxChannel, out: []i32, timeout_ms: u32) usize {
        var copied: usize = 0;
        var waited_ms: u32 = 0;

        while (copied < out.len) {
            if (self.sample_off == 0 and self.checkOverrunOrResync()) {
                if (waited_ms >= timeout_ms) break;
                if (builtin.os.tag == .freestanding) {
                    const step: u32 = @min(@as(u32, 2), timeout_ms - waited_ms);
                    sleepMs(step);
                    waited_ms += step;
                } else break;
                continue;
            }
            const desc = &rx_descs[self.cur_desc];

            const avail = frame_samples - self.sample_off;
            const take = @min(avail, out.len - copied);
            @memcpy(out[copied .. copied + take], rx_bufs[self.cur_desc][self.sample_off .. self.sample_off + take]);
            copied += take;
            self.sample_off += take;

            if (self.sample_off >= frame_samples) {
                self.sample_off = 0;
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
        reg_perip_clk_en0.* |= bit_i2s1_clk;
        reg_perip_rst_en0.* |= bit_i2s1_clk;
        reg_perip_rst_en0.* &= ~bit_i2s1_clk;
        ensureGdmaClock();

        _ = gpio.Pin.routeOutputSignal(pin_bclk, sig_i2s1o_bck_out);
        _ = gpio.Pin.routeOutputSignal(pin_ws, sig_i2s1o_ws_out);
        _ = gpio.Pin.routeOutputSignal(pin_dout, sig_i2s1o_sd_out);

        configureClkm16k(reg(i2s1_base, 0x34), reg(i2s1_base, 0x3C));

        // I2S1 TX: Philips 16-bit Mono Both Master (精确对齐实机快照: c=0x0008B264, c1=0x6F3DE38F, tdm=0x00010001)
        reg(i2s1_base, 0x24).* = (1 << 19) | (1 << 15) | (1 << 13) | (1 << 12) | (1 << 9) | (1 << 6) | (1 << 5);
        reg(i2s1_base, 0x2C).* = (1 << 30) | (1 << 29) | (15 << 24) | (15 << 18) | (15 << 13) | (7 << 7) | 15;
        reg(i2s1_base, 0x54).* = (1 << 16) | 0x01;

        for (0..dma_desc_num) |i| {
            @memset(&tx_bufs[i], 0);
            tx_descs[i] = .{
                .dw0 = .{ .size = tx_desc_bytes, .length = tx_desc_bytes, .suc_eof = 1, .owner = 1 },
                .buf = @intFromPtr(&tx_bufs[i]),
                .next = @intFromPtr(&tx_descs[(i + 1) % dma_desc_num]),
            };
        }

        const out_conf0 = reg(gdma_base, gdma_tx_ch_off + 0x60);
        reg(gdma_base, gdma_tx_ch_off + 0xA8).* = gdma_peri_i2s1; // GDMA_OUT_PERI_SEL
        reg(gdma_base, gdma_tx_ch_off + 0x64).* = 0; // OUT_CHECK_OWNER = 0
        reg(gdma_base, gdma_tx_ch_off + 0x70).* = 0;
        reg(gdma_base, gdma_tx_ch_off + 0x74).* = 0xFFFF_FFFF;

        reg(i2s1_base, 0x24).* |= (1 << 0); // TX_RESET
        reg(i2s1_base, 0x24).* &= ~@as(u32, 1 << 0);

        const out_cfg: u32 = (1 << 3) | (1 << 2); // OUT_EOF_MODE | OUT_AUTO_WRBACK (无 burst，与 ESP-IDF 一致)
        out_conf0.* = out_cfg | 1; // OUT_RST = 1
        out_conf0.* = out_cfg; // OUT_RST = 0

        reg(i2s1_base, 0x24).* |= (1 << 1); // TX_FIFO_RESET
        reg(i2s1_base, 0x24).* &= ~@as(u32, 1 << 1);

        const addr20: u32 = @truncate(@intFromPtr(&tx_descs[0]) & 0xFFFFF);
        reg(gdma_base, gdma_tx_ch_off + 0x80).* = addr20;
        reg(gdma_base, gdma_tx_ch_off + 0x80).* = (1 << 21) | addr20; // OUTLINK_START

        reg(i2s1_base, 0x24).* |= (1 << 8); // TX_UPDATE
        while ((reg(i2s1_base, 0x24).* & (1 << 8)) != 0) {}
        reg(i2s1_base, 0x24).* |= (1 << 2); // TX_START

        return .{};
    }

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

    pub fn clearAll(self: *TxChannel) void {
        for (0..dma_desc_num) |i| @memset(&tx_bufs[i], 0);
        self.sample_off = 0;
    }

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

test "DmaDesc matches ESP32-S3 12-byte hardware layout" {
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(DmaDesc));
    var d = DmaDesc{
        .dw0 = .{ .size = 640, .length = 640, .suc_eof = 1, .owner = 1 },
        .buf = 0x3FC9_0000,
        .next = 0x3FC9_1000,
    };
    const raw: u32 = @bitCast(d.dw0);
    try std.testing.expectEqual(@as(u32, 640 | (640 << 12) | (1 << 30) | (1 << 31)), raw);
    try std.testing.expectEqual(@as(u1, 1), volatileLoadOwner(&d));
    volatileSetOwner(&d, 0, 640, 1);
    try std.testing.expectEqual(@as(u1, 0), volatileLoadOwner(&d));
}
