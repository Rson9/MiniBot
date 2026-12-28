//! 纯 Zig 裸机 LEDC PWM 驱动（零硬编码地址，经由 hal/chip.zig 分发）
//! 用于 5kHz 无频闪 8-bit 屏幕背光调光。

const gpio = @import("gpio.zig");
const chip = @import("chip.zig").active;

const ledc_base: usize = chip.ledc_base;
const ch0_conf0: *volatile u32 = @ptrFromInt(ledc_base + 0x00);
const ch0_hpoint: *volatile u32 = @ptrFromInt(ledc_base + 0x04);
const ch0_duty: *volatile u32 = @ptrFromInt(ledc_base + 0x08);
const ch0_conf1: *volatile u32 = @ptrFromInt(ledc_base + 0x0C);
const timer0_conf: *volatile u32 = @ptrFromInt(ledc_base + 0xA0);
const ledc_conf: *volatile u32 = @ptrFromInt(ledc_base + 0xD0);

/// 初始化 LEDC CH0 (5kHz 8-bit PWM) 并路由到指定背光引脚
pub fn initBacklight(pin_blk: u6) void {
    chip.enableLedcClock();

    // APB 80MHz 时钟源 + 使能 LEDC 寄存器时钟
    ledc_conf.* = (@as(u32, 1) << 31) | 1;
    // Timer0: 8-bit 分辨率 (duty_res=8), clk_div = 62.5 (Q10.8 = 16000) => 5 kHz 无频闪 PWM
    timer0_conf.* = (1 << 25) | (@as(u32, 16000) << 4) | 8;
    ch0_hpoint.* = 0;
    // CH0 绑定 Timer0 + 输出使能 + 参数更新
    ch0_conf0.* = (1 << 4) | (1 << 2);

    _ = gpio.Pin.routeOutputSignal(pin_blk, chip.sig_ledc_out0);
}

/// 设置背光占空比百分比 (0 ~ 100%)
pub fn setPercent(percent: u8) void {
    const p: u32 = @min(percent, 100);
    const duty8: u32 = (p * 255 + 50) / 100;

    ch0_duty.* = duty8 << 4; // 低 4 位为小数部分
    ch0_conf1.* = (@as(u32, 1) << 31); // DUTY_START
    ch0_conf0.* = (1 << 4) | (1 << 2); // PARA_UP + SIG_OUT_EN
}
