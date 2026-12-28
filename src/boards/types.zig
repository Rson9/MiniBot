//! 多开发板与多芯片能力抽象定义

pub const Chip = enum {
    esp32s3,
    esp32c6,
};

pub const Capabilities = struct {
    chip: Chip,
    has_psram: bool,
    core_count: u8,
    flash_mb: u16,

    /// 无 PSRAM 芯片自动缩小 TCP 接收窗口与音频缓冲，避免挤占内部 SRAM
    pub fn tcpRxBufSize(self: Capabilities) usize {
        return if (self.has_psram) 32 * 1024 else 8 * 1024;
    }

    pub fn audioRingFrames(self: Capabilities) usize {
        return if (self.has_psram) 256 else 64;
    }
};

/// 编译期校验开发板配置：
/// 1. 检查必需的命名空间与字段
/// 2. 禁止任意外设复用同一 GPIO 引脚（-1 表示未接）
/// 3. ESP32-S3 Octal PSRAM 板型禁止占用 Flash(26-32)、PSRAM(33-37) 与 USB(19-20)
pub fn validateBoard(comptime B: type) void {
    const caps: Capabilities = B.capabilities;
    const pins = [_]struct { name: []const u8, pin: c_int }{
        .{ .name = "display.pin_sclk", .pin = B.display.pin_sclk },
        .{ .name = "display.pin_mosi", .pin = B.display.pin_mosi },
        .{ .name = "display.pin_cs", .pin = B.display.pin_cs },
        .{ .name = "display.pin_dc", .pin = B.display.pin_dc },
        .{ .name = "display.pin_rst", .pin = B.display.pin_rst },
        .{ .name = "display.pin_blk", .pin = B.display.pin_blk },
        .{ .name = "mic.pin_bclk", .pin = B.mic.pin_bclk },
        .{ .name = "mic.pin_ws", .pin = B.mic.pin_ws },
        .{ .name = "mic.pin_din", .pin = B.mic.pin_din },
        .{ .name = "speaker.pin_bclk", .pin = B.speaker.pin_bclk },
        .{ .name = "speaker.pin_ws", .pin = B.speaker.pin_ws },
        .{ .name = "speaker.pin_dout", .pin = B.speaker.pin_dout },
        .{ .name = "ir.pin_tx", .pin = B.ir.pin_tx },
        .{ .name = "ir.pin_rx", .pin = B.ir.pin_rx },
        .{ .name = "input.pin_boot_btn", .pin = B.input.pin_boot_btn },
        .{ .name = "input.pin_touch", .pin = B.input.pin_touch },
    };

    inline for (pins, 0..) |a, i| {
        if (a.pin < 0) continue;

        if (caps.chip == .esp32s3) {
            if (a.pin >= 26 and a.pin <= 32) {
                @compileError(B.name ++ ": " ++ a.name ++ " collides with SPI Flash (GPIO 26-32)");
            }
            if (caps.has_psram and a.pin >= 33 and a.pin <= 37) {
                @compileError(B.name ++ ": " ++ a.name ++ " collides with Octal PSRAM (GPIO 33-37)");
            }
            if (a.pin == 19 or a.pin == 20) {
                @compileError(B.name ++ ": " ++ a.name ++ " collides with USB-JTAG (GPIO 19-20)");
            }
        }

        inline for (pins[i + 1 ..]) |b| {
            if (b.pin >= 0 and a.pin == b.pin) {
                @compileError(B.name ++ ": duplicate GPIO between " ++ a.name ++ " and " ++ b.name);
            }
        }
    }
}
