//! ESP32-S3 纯 Zig 裸机硬件真随机数生成器 (TRNG @ WDEV_RND_REG 0x6003_507C)
//! 零 ESP-IDF 依赖，替代 esp_fill_random。

const std = @import("std");
const builtin = @import("builtin");
const chip = @import("chip.zig").active;

const is_esp = builtin.os.tag == .freestanding;
const reg_wdev_rnd: *volatile u32 = @ptrFromInt(chip.rng_data_reg);

/// 读取一个 32-bit 硬件真随机数
pub fn nextU32() u32 {
    if (!is_esp) return 0x5A17_BEEF;
    // ESP32-S3 APB 80MHz 下连续读取 TRNG 之间间隔数个时钟周期，确保熵源充分刷新
    var spin: u32 = 0;
    while (spin < 16) : (spin += 1) {
        asm volatile ("" ::: .{ .memory = true });
    }
    return reg_wdev_rnd.*;
}

/// 填充任意长度字节切片（TLS 1.3 密钥/随机数、WebSocket Mask、DHCP XID 等均直连此处）
pub fn fillBytes(buf: []u8) void {
    if (!is_esp) {
        var prng = std.Random.DefaultPrng.init(0x5A17_BEEF_1234_5678);
        prng.random().bytes(buf);
        return;
    }
    var i: usize = 0;
    while (i < buf.len) {
        var w = nextU32();
        const take = @min(@as(usize, 4), buf.len - i);
        for (0..take) |j| {
            buf[i + j] = @truncate(w);
            w >>= 8;
        }
        i += take;
    }
}

test "rng.fillBytes fills host buffer deterministically" {
    var a: [32]u8 = @splat(0);
    fillBytes(&a);
    var non_zero: usize = 0;
    for (a) |b| if (b != 0) {
        non_zero += 1;
    };
    try std.testing.expect(non_zero > 16);
}
