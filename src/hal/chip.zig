//! 编译期芯片 HAL 分发器（按目标架构零开销绑定硅片寄存器表，不依赖上层 board 模块）

const std = @import("std");
const builtin = @import("builtin");

pub const active = switch (builtin.cpu.arch) {
    .riscv32 => @import("chip/esp32c6.zig"),
    else => @import("chip/esp32s3.zig"),
};

test "chip register maps define distinct valid MMIO addresses" {
    const s3 = @import("chip/esp32s3.zig");
    const c6 = @import("chip/esp32c6.zig");

    try std.testing.expectEqual(@as(usize, 0x6000_4000), s3.gpio_base);
    try std.testing.expectEqual(@as(usize, 0x6009_1000), c6.gpio_base);
    try std.testing.expect(s3.has_gpio_high_bank);
    try std.testing.expect(!c6.has_gpio_high_bank);
    try std.testing.expect(s3.rng_data_reg != c6.rng_data_reg);
    try std.testing.expect(s3.systimer_base != c6.systimer_base);
    try std.testing.expect(s3.spi2_base != c6.spi2_base);
}
