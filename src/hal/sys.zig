//! 纯 Zig 裸机系统复位、复位原因与芯片唯一 eFuse ID 读取
//! 零硬编码地址，通过 hal/chip.zig 按目标芯片分发。

const std = @import("std");
const builtin = @import("builtin");
const chip = @import("chip.zig").active;

const is_esp = builtin.os.tag == .freestanding;

const reg_options0: *volatile u32 = @ptrFromInt(chip.reg_sw_reset);
const reg_reset_state: *volatile u32 = @ptrFromInt(chip.reg_reset_state);
const reg_efuse_mac0: *volatile u32 = @ptrFromInt(chip.efuse_mac0_reg);
const reg_efuse_mac1: *volatile u32 = @ptrFromInt(chip.efuse_mac1_reg);

const bit_sw_sys_rst: u32 = chip.bit_sw_sys_rst;

/// 读取出厂唯一 8 字节 eFuse 芯片 ID（供 KV 加密密钥派生）
pub fn readChipId() [8]u8 {
    if (!is_esp) return .{ 0x4D, 0x42, 0x54, 0x45, 0x53, 0x54, 0x01, 0x02 };
    var id: [8]u8 = undefined;
    std.mem.writeInt(u32, id[0..4], reg_efuse_mac0.*, .little);
    std.mem.writeInt(u32, id[4..8], reg_efuse_mac1.*, .little);
    return id;
}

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
