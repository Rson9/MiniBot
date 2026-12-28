//! ESP32-S3 纯 Zig 裸机 52-bit 16MHz SYSTIMER 单调微秒时钟 (0x6002_3000)
//! 零 ESP-IDF 依赖，替代 esp_timer_get_time。

const builtin = @import("builtin");
const chip = @import("chip.zig").active;

const is_esp = builtin.os.tag == .freestanding;

const systimer_base: usize = chip.systimer_base;
const reg_unit0_op: *volatile u32 = @ptrFromInt(systimer_base + 0x04);
const reg_unit0_hi: *volatile u32 = @ptrFromInt(systimer_base + 0x40);
const reg_unit0_lo: *volatile u32 = @ptrFromInt(systimer_base + 0x44);

const bit_unit0_update: u32 = 1 << 30;
const bit_unit0_valid: u32 = 1 << 29;

/// 读取开机以来的单调微秒数 (16 MHz 硬件计数器 / 16 = 精确 1 us 分辨率)
pub fn nowUs() u64 {
    if (!is_esp) return 0;
    reg_unit0_op.* = bit_unit0_update;
    while ((reg_unit0_op.* & bit_unit0_valid) == 0) {}
    const hi: u64 = reg_unit0_hi.* & 0x000F_FFFF; // 20-bit high
    const lo: u64 = reg_unit0_lo.*; // 32-bit low
    return ((hi << 32) | lo) >> 4;
}

pub fn nowMs() u32 {
    return @truncate(nowUs() / 1000);
}
