//! ESP32-S3 纯 Zig 裸机 RTC 系统复位与复位原因读取 (0x6000_8000)
//! 零 ESP-IDF 依赖，替代 esp_reset_reason / esp_restart。

const builtin = @import("builtin");
const chip = @import("chip.zig").active;

const is_esp = builtin.os.tag == .freestanding;

const reg_options0: *volatile u32 = @ptrFromInt(chip.reg_sw_reset);
const reg_reset_state: *volatile u32 = @ptrFromInt(chip.reg_reset_state);

const bit_sw_sys_rst: u32 = chip.bit_sw_sys_rst;

/// 读取 CPU0 硬件复位原因码 (soc/reset_reasons.h)
pub fn resetReasonCode() u8 {
    if (!is_esp) return 1;
    return @truncate(reg_reset_state.* & 0x3F);
}

pub fn resetReasonName(code: i32) []const u8 {
    return switch (code) {
        0x01 => "poweron",
        0x03 => "software",
        0x05 => "deepsleep",
        0x07, 0x08 => "wdt",
        0x09 => "rtc_wdt",
        0x0C => "sw_cpu",
        0x0F => "brownout",
        0x13 => "super_wdt",
        0x14 => "glitch",
        else => "other",
    };
}

/// 直接触发芯片硬件软件全复位
pub fn reboot() noreturn {
    if (is_esp) {
        reg_options0.* |= bit_sw_sys_rst;
    }
    while (true) {}
}
