//! ESP32-S3 纯 Zig 裸机 SPI2 (GPSPI2 @ 0x6002_4000) 主机驱动
//! 零 ESP-IDF 依赖：直接操作 SYSTEM 时钟门控、GPIO Matrix 与 SPI2 64-byte 硬件 FIFO

const std = @import("std");
const gpio = @import("gpio.zig");

const system_base: usize = 0x600C_0000;
const reg_perip_clk_en0: *volatile u32 = @ptrFromInt(system_base + 0x18);
const reg_perip_rst_en0: *volatile u32 = @ptrFromInt(system_base + 0x20);
const bit_spi2_clk: u32 = 1 << 6;

const spi2_base: usize = 0x6002_4000;
const reg_cmd: *volatile u32 = @ptrFromInt(spi2_base + 0x00);
const reg_ctrl: *volatile u32 = @ptrFromInt(spi2_base + 0x08);
const reg_clock: *volatile u32 = @ptrFromInt(spi2_base + 0x0C);
const reg_user: *volatile u32 = @ptrFromInt(spi2_base + 0x10);
const reg_user1: *volatile u32 = @ptrFromInt(spi2_base + 0x14);
const reg_ms_dlen: *volatile u32 = @ptrFromInt(spi2_base + 0x1C);
const reg_misc: *volatile u32 = @ptrFromInt(spi2_base + 0x20);
const reg_w0: [*]volatile u32 = @ptrFromInt(spi2_base + 0x98);
const reg_clk_gate: *volatile u32 = @ptrFromInt(spi2_base + 0xE8);

const sig_fspiclk_out: u32 = 101;
const sig_fspid_out: u32 = 103;
const sig_fspics0_out: u32 = 110;

const bit_cmd_update: u32 = 1 << 23;
const bit_cmd_usr: u32 = 1 << 24;
const bit_user_usr_mosi: u32 = 1 << 27;

pub const Spi2 = struct {
    /// 初始化 SPI2 为 40MHz Mode 0 单向高速 MOSI 主机（专为 ST7789 彩屏优化）
    pub fn init(pin_sclk: u6, pin_mosi: u6, pin_cs: ?u6) Spi2 {
        // 1. 打开 SPI2 外设时钟并复位一次
        reg_perip_clk_en0.* |= bit_spi2_clk;
        reg_perip_rst_en0.* |= bit_spi2_clk;
        reg_perip_rst_en0.* &= ~bit_spi2_clk;

        // 2. 通过 GPIO Matrix 路由 SPI2 信号到引脚
        _ = gpio.Pin.routeOutputSignal(pin_sclk, sig_fspiclk_out);
        _ = gpio.Pin.routeOutputSignal(pin_mosi, sig_fspid_out);
        if (pin_cs) |cs| {
            _ = gpio.Pin.routeOutputSignal(cs, sig_fspics0_out);
        }

        // 3. 使能 SPI2 主机时钟 (APB 80 MHz)
        reg_clk_gate.* = (1 << 0) | (1 << 1); // CLK_EN | MST_CLK_ACTIVE

        // 4. 分频设置: 80 MHz / 2 = 40 MHz (clkdiv_pre=0, clkcnt_n=1, clkcnt_h=0, clkcnt_l=1)
        reg_clock.* = (1 << 12) | (0 << 6) | 1;

        // 5. Mode 0 (CPOL=0, CPHA=0), MSB first, 仅启用 CS0
        reg_ctrl.* = 0;
        reg_misc.* = 0x3E; // 禁用 CS1..CS5，只保留 CS0 有效 (bit 0 = 0)
        reg_user.* = bit_user_usr_mosi;
        reg_user1.* = 0;

        // 同步配置到硬件域
        reg_cmd.* = bit_cmd_update;
        while ((reg_cmd.* & bit_cmd_update) != 0) {}

        return .{};
    }

    /// 通过 64-byte 硬件 FIFO 高速发送任意长度字节流
    pub fn write(self: Spi2, data: []const u8) void {
        _ = self;
        var offset: usize = 0;
        while (offset < data.len) {
            const chunk: usize = @min(@as(usize, 64), data.len - offset);
            const slice = data[offset .. offset + chunk];

            // 按 32-bit 字写入 SPI_W0..W15 FIFO 寄存器
            var word_idx: usize = 0;
            var i: usize = 0;
            while (i < slice.len) : ({
                i += 4;
                word_idx += 1;
            }) {
                var w: u32 = slice[i];
                if (i + 1 < slice.len) w |= @as(u32, slice[i + 1]) << 8;
                if (i + 2 < slice.len) w |= @as(u32, slice[i + 2]) << 16;
                if (i + 3 < slice.len) w |= @as(u32, slice[i + 3]) << 24;
                reg_w0[word_idx] = w;
            }

            // 设置传输位数 (bit_len - 1) 并启动硬件发送
            reg_ms_dlen.* = @as(u32, @intCast(chunk * 8 - 1));
            reg_cmd.* = bit_cmd_update;
            while ((reg_cmd.* & bit_cmd_update) != 0) {}

            reg_cmd.* = bit_cmd_usr;
            while ((reg_cmd.* & bit_cmd_usr) != 0) {}

            offset += chunk;
        }
    }
};
