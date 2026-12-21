//! 纯 Zig 编写的 1.54 寸 ST7789 (240x240, SPI) 彩屏驱动
//! 完全基于自研裸机 HAL (hal/spi.zig + hal/gpio.zig)，零 esp_driver_spi / esp_driver_gpio 依赖

const std = @import("std");
const idf = @import("esp_idf");
const board = @import("board.zig");
const gpio = @import("hal/gpio.zig");
const spi = @import("hal/spi.zig");

pub const width = board.display.width;
pub const height = board.display.height;
pub const pixel_count: usize = @as(usize, width) * @as(usize, height);

/// 将 8-bit RGB 转为 ST7789 SPI 大端序 RGB565
pub inline fn rgb565(r: u8, g: u8, b: u8) u16 {
    const raw: u16 = (@as(u16, r & 0xF8) << 8) | (@as(u16, g & 0xFC) << 3) | (@as(u16, b) >> 3);
    return @byteSwap(raw);
}

pub const St7789 = struct {
    bus: spi.Spi2,
    pin_dc: gpio.Pin,
    pin_rst: gpio.Pin,
    pin_blk: gpio.Pin,

    pub fn init() St7789 {
        const self = St7789{
            .bus = spi.Spi2.init(
                @intCast(board.display.pin_sclk),
                @intCast(board.display.pin_mosi),
                if (board.display.pin_cs >= 0) @intCast(board.display.pin_cs) else null,
            ),
            .pin_dc = gpio.Pin.initOutput(@intCast(board.display.pin_dc)),
            .pin_rst = gpio.Pin.initOutput(@intCast(board.display.pin_rst)),
            .pin_blk = gpio.Pin.initOutput(@intCast(board.display.pin_blk)),
        };

        // 硬件复位
        self.pin_rst.setLow();
        idf.rtos.Task.delayMs(50);
        self.pin_rst.setHigh();
        idf.rtos.Task.delayMs(120);

        // ST7789 标准初始化序列
        self.sendCmd(0x01); // SWRESET
        idf.rtos.Task.delayMs(150);

        self.sendCmd(0x11); // SLPOUT
        idf.rtos.Task.delayMs(120);

        self.sendCmdData(0x3A, &.{0x55}); // COLMOD: 16-bit RGB565
        self.sendCmdData(0x36, &.{0x00}); // MADCTL: 正常方向
        self.sendCmd(0x21); // INVON: ST7789 IPS 反色校准
        self.sendCmd(0x13); // NORON
        self.sendCmd(0x29); // DISPON
        idf.rtos.Task.delayMs(50);

        self.initBacklightPwm();
        self.setBrightness(100);
        return self;
    }

    /// 纯 Zig 裸机初始化 ESP32-S3 LEDC CH0 (5kHz 8-bit PWM) 驱动背光引脚
    fn initBacklightPwm(self: *const St7789) void {
        _ = self;
        const sys_clk_en0: *volatile u32 = @ptrFromInt(0x600C_0018);
        const sys_rst_en0: *volatile u32 = @ptrFromInt(0x600C_0020);
        // 打开 LEDC 时钟并复位一次
        sys_clk_en0.* |= (@as(u32, 1) << 11);
        sys_rst_en0.* |= (@as(u32, 1) << 11);
        sys_rst_en0.* &= ~(@as(u32, 1) << 11);

        const ledc_conf: *volatile u32 = @ptrFromInt(0x6001_90D0);
        const timer0_conf: *volatile u32 = @ptrFromInt(0x6001_90A0);
        const ch0_hpoint: *volatile u32 = @ptrFromInt(0x6001_9004);
        const ch0_conf0: *volatile u32 = @ptrFromInt(0x6001_9000);

        // APB 80MHz 时钟源 + 使能 LEDC 寄存器时钟
        ledc_conf.* = (@as(u32, 1) << 31) | 1;
        // Timer0: 8-bit 分辨率 (duty_res=8), clk_div = 62.5 (Q10.8 = 16000) => 5 kHz 无频闪 PWM
        timer0_conf.* = (1 << 25) | (@as(u32, 16000) << 4) | 8;
        ch0_hpoint.* = 0;
        // CH0 绑定 Timer0 + 输出使能 + 参数更新
        ch0_conf0.* = (1 << 4) | (1 << 2);

        // 通过 GPIO Matrix 把 LEDC_LS_SIG_OUT0 (信号 73) 路由到背光引脚
        _ = gpio.Pin.routeOutputSignal(@intCast(board.display.pin_blk), 73);
    }

    /// 设置屏幕背光亮度 (0 ~ 100%)
    pub fn setBrightness(self: *const St7789, percent: u8) void {
        _ = self;
        const p: u32 = @min(percent, 100);
        const duty8: u32 = (p * 255 + 50) / 100;
        const ch0_duty: *volatile u32 = @ptrFromInt(0x6001_9008);
        const ch0_conf0: *volatile u32 = @ptrFromInt(0x6001_9000);
        const ch0_conf1: *volatile u32 = @ptrFromInt(0x6001_900C);

        ch0_duty.* = duty8 << 4; // 低 4 位为小数部分
        ch0_conf1.* = (@as(u32, 1) << 31); // DUTY_START
        ch0_conf0.* = (1 << 4) | (1 << 2); // PARA_UP + SIG_OUT_EN
    }

    pub fn setBacklight(self: *const St7789, on: bool) void {
        self.pin_blk.write(on);
    }

    pub fn flush(self: *const St7789, fb: []const u16) void {
        self.setWindow(0, 0, width - 1, height - 1);
        self.pin_dc.setHigh();
        self.bus.write(std.mem.sliceAsBytes(fb));
    }

    fn setWindow(self: *const St7789, x0: u16, y0: u16, x1: u16, y1: u16) void {
        self.sendCmdData(0x2A, &.{
            @truncate(x0 >> 8), @truncate(x0),
            @truncate(x1 >> 8), @truncate(x1),
        });
        self.sendCmdData(0x2B, &.{
            @truncate(y0 >> 8), @truncate(y0),
            @truncate(y1 >> 8), @truncate(y1),
        });
        self.sendCmd(0x2C); // RAMWR
    }

    fn sendCmd(self: *const St7789, cmd: u8) void {
        self.pin_dc.setLow();
        self.bus.write(&.{cmd});
    }

    fn sendCmdData(self: *const St7789, cmd: u8, data: []const u8) void {
        self.sendCmd(cmd);
        if (data.len == 0) return;
        self.pin_dc.setHigh();
        self.bus.write(data);
    }
};
