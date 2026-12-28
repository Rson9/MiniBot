//! 纯 Zig 编写的 1.54 寸 ST7789 (240x240, SPI) 彩屏驱动
//! 完全基于自研裸机 HAL (hal/spi.zig + hal/gpio.zig)，零 esp_driver_spi / esp_driver_gpio 依赖

const std = @import("std");
const os = @import("../os.zig");
const board = @import("../board.zig");
const gpio = @import("../hal/gpio.zig");
const spi = @import("../hal/spi.zig");
const pwm = @import("../hal/pwm.zig");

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
        os.sleepMs(50);
        self.pin_rst.setHigh();
        os.sleepMs(120);

        // ST7789 标准初始化序列
        self.sendCmd(0x01); // SWRESET
        os.sleepMs(150);

        self.sendCmd(0x11); // SLPOUT
        os.sleepMs(120);

        self.sendCmdData(0x3A, &.{0x55}); // COLMOD: 16-bit RGB565
        self.sendCmdData(0x36, &.{0x00}); // MADCTL: 正常方向
        self.sendCmd(0x21); // INVON: ST7789 IPS 反色校准
        self.sendCmd(0x13); // NORON
        self.sendCmd(0x29); // DISPON
        os.sleepMs(50);

        pwm.initBacklight(@intCast(board.display.pin_blk));
        self.setBrightness(100);
        return self;
    }

    /// 设置屏幕背光亮度 (0 ~ 100%)
    pub fn setBrightness(self: *const St7789, percent: u8) void {
        _ = self;
        pwm.setPercent(percent);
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
