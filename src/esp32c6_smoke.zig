//! ESP32-C6 (RISC-V RV32IMAC) 多芯片 HAL 可移植性交叉编译验证入口
//! 通过 `zig build check-c6` 验证 Board + Chip + HAL + Core 协议栈在 RISC-V 下的零错误编译。

const board = @import("board.zig");
const chip = @import("hal/chip.zig");
const gpio = @import("hal/gpio.zig");
const spi = @import("hal/spi.zig");
const timer = @import("hal/timer.zig");
const rng = @import("hal/rng.zig");
const sys = @import("hal/sys.zig");
const proto = @import("net/proto.zig");

comptime {
    if (board.capabilities.chip != .esp32c6) {
        @compileError("esp32c6_smoke must be built with -Dboard=esp32c6_devkit");
    }
    if (chip.active.has_gpio_high_bank) {
        @compileError("ESP32-C6 only has a single 32-bit GPIO bank");
    }
}

export fn minibot_c6_smoke() u32 {
    const pin = gpio.Pin.initOutput(@intCast(board.display.pin_dc));
    pin.setHigh();
    const bus = spi.Spi2.init(
        @intCast(board.display.pin_sclk),
        @intCast(board.display.pin_mosi),
        @intCast(board.display.pin_cs),
    );
    bus.write(&.{ 0x11, 0x29 });
    const ts = timer.nowMs();
    const rnd = rng.nextU32();
    const csum = proto.checksum(&.{ 0x45, 0x00, 0x00, 0x1C });
    const reason = sys.resetReasonCode();
    return ts ^ rnd ^ @as(u32, csum) ^ @as(u32, reason);
}
