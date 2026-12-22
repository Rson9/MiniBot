//! 纯 Zig 轻量双核运行时抽象层 (ESP32-S3 Xtensa LX7)
//! 统一封装任务调度、单调微秒时钟与轻量原子自旋锁，彻底隔离底层 RTOS 绑定，
//! 所有业务模块不再直接依赖 imports/rtos.zig。

const std = @import("std");
const builtin = @import("builtin");

const is_esp = builtin.os.tag == .freestanding;

pub const TaskFn = *const fn (?*anyopaque) callconv(.c) void;

pub const Core = enum(i32) {
    core0 = 0, // Wi-Fi / BLE / 网络协议栈 / 屏幕主循环
    core1 = 1, // 语音收发 / DSP / KWS / 独立播音线程
    any = 0x7FFF_FFFF,
};

const rt = if (is_esp) struct {
    const tick_rate_hz: u32 = 100; // CONFIG_FREERTOS_HZ = 100 (10ms/tick)
    extern fn vTaskDelay(ticks: u32) void;
    extern fn xTaskCreatePinnedToCore(
        fn_ptr: TaskFn,
        name: [*:0]const u8,
        stack_depth: u32,
        params: ?*anyopaque,
        prio: u32,
        out_handle: ?*?*anyopaque,
        core_id: i32,
    ) i32;
    extern fn esp_timer_get_time() i64;
} else struct {};

pub fn sleepMs(ms: u32) void {
    if (!is_esp) return;
    const ticks: u32 = if (ms == 0) 0 else @max(@as(u32, 1), (ms * rt.tick_rate_hz + 999) / 1000);
    rt.vTaskDelay(ticks);
}

pub fn nowUs() u64 {
    if (!is_esp) return 0;
    const us = rt.esp_timer_get_time();
    return @intCast(@max(0, us));
}

pub fn nowMs() u32 {
    return @truncate(nowUs() / 1000);
}

pub fn spawn(entry: TaskFn, name: [*:0]const u8, stack_bytes: u32, prio: u32) !void {
    try spawnPinned(entry, name, stack_bytes, prio, .any);
}

pub fn spawnPinned(entry: TaskFn, name: [*:0]const u8, stack_bytes: u32, prio: u32, core: Core) !void {
    if (!is_esp) return;
    if (rt.xTaskCreatePinnedToCore(entry, name, stack_bytes, null, prio, null, @backingInt(core)) != 1) {
        return error.TaskCreateFailed;
    }
}

/// 跨核轻量原子自旋锁（带 1ms 让出防看门狗饥饿）
pub const SpinLock = struct {
    state: u32 = 0,

    pub inline fn lock(self: *SpinLock) void {
        while (@cmpxchgWeak(u32, &self.state, 0, 1, .acquire, .monotonic) != null) {
            sleepMs(1);
        }
    }

    pub inline fn unlock(self: *SpinLock) void {
        @atomicStore(u32, &self.state, 0, .release);
    }
};

test "SpinLock acquire/release roundtrip" {
    var lk = SpinLock{};
    lk.lock();
    try std.testing.expectEqual(@as(u32, 1), lk.state);
    lk.unlock();
    try std.testing.expectEqual(@as(u32, 0), lk.state);
}
