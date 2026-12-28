//! 纯 Zig 轻量双核运行时抽象层 (ESP32-S3 Xtensa LX7 / ESP32-C6 RISC-V)
//! 统一封装任务调度、单调微秒时钟与轻量原子自旋锁；
//! 支持通过 `zig build -Dsched=freertos|native` 编译期切换底层调度后端。

const std = @import("std");
const builtin = @import("builtin");
const hal_timer = @import("hal/timer.zig");
pub const sched = @import("sched/scheduler.zig");
pub const osi = @import("sched/osi.zig");

const is_esp = builtin.os.tag == .freestanding;

pub const Backend = enum {
    freertos,
    native,
};

pub const backend: Backend = if (builtin.is_test)
    .freertos
else
    @field(Backend, @import("build_options").sched_backend);

pub const TaskFn = *const fn (?*anyopaque) callconv(.c) void;
pub const TaskHandle = *anyopaque;

pub const Core = enum(i32) {
    core0 = 0, // Wi-Fi / BLE / 网络协议栈 / 屏幕主循环
    core1 = 1, // 语音收发 / DSP / KWS / 独立播音线程
    any = 0x7FFF_FFFF,
};

const rt = if (is_esp and backend == .freertos) struct {
    const tick_rate_hz: u32 = 100; // CONFIG_FREERTOS_HZ = 100 (10ms/tick)
    const notify_increment: i32 = 2; // FreeRTOS eIncrement
    extern fn vTaskDelay(ticks: u32) void;
    extern fn xTaskGetCurrentTaskHandle() ?TaskHandle;
    extern fn xTaskGenericNotify(
        task: TaskHandle,
        index: u32,
        value: u32,
        action: i32,
        prev: ?*u32,
    ) i32;
    extern fn ulTaskGenericNotifyTake(
        index: u32,
        clear_on_exit: i32,
        ticks_to_wait: u32,
    ) u32;
    extern fn xTaskCreatePinnedToCore(
        fn_ptr: TaskFn,
        name: [*:0]const u8,
        stack_depth: u32,
        params: ?*anyopaque,
        prio: u32,
        out_handle: ?*?TaskHandle,
        core_id: i32,
    ) i32;
} else struct {};

const native_rt = if (backend == .native) struct {
    var runtime = osi.OsiRuntime.init();
    var stacks: [8][4096]u8 align(16) = undefined;
    var next_stack: usize = 0;

    fn taskIdFromHandle(h: TaskHandle) sched.tcb.TaskId {
        return @intCast(@intFromPtr(h) - 1);
    }

    fn handleFromTaskId(id: sched.tcb.TaskId) TaskHandle {
        return @ptrFromInt(@as(usize, id) + 1);
    }
} else struct {};

pub fn msToTicks(ms: u32) u32 {
    if (!is_esp or ms == 0 or backend != .freertos) return 0;
    return @max(@as(u32, 1), (ms * rt.tick_rate_hz + 999) / 1000);
}

pub fn sleepMs(ms: u32) void {
    if (!is_esp) return;
    if (comptime backend == .freertos) {
        rt.vTaskDelay(msToTicks(ms));
    } else {
        const now = hal_timer.nowUs();
        native_rt.runtime.sched.sleepUs(0, now, @as(u64, ms) * 1000);
        _ = native_rt.runtime.sched.schedule(0);
    }
}

pub fn currentTask() ?TaskHandle {
    if (!is_esp) return null;
    if (comptime backend == .freertos) {
        return rt.xTaskGetCurrentTaskHandle();
    } else {
        const id = native_rt.runtime.sched.current[0] orelse return null;
        return native_rt.handleFromTaskId(id);
    }
}

/// 立即唤醒目标任务（零 10ms tick 轮询等待；非阻塞、可用于回调线程）
pub fn notify(task: TaskHandle) void {
    if (!is_esp) return;
    if (comptime backend == .freertos) {
        _ = rt.xTaskGenericNotify(task, 0, 0, rt.notify_increment, null);
    } else {
        native_rt.runtime.sched.notify(native_rt.taskIdFromHandle(task));
    }
}

/// 阻塞等待任务通知（收到 notify 立即返回 true，超时返回 false）
pub fn waitNotify(timeout_ms: u32) bool {
    if (!is_esp) return false;
    if (comptime backend == .freertos) {
        return rt.ulTaskGenericNotifyTake(0, 1, msToTicks(timeout_ms)) > 0;
    } else {
        return native_rt.runtime.sched.waitNotify(0, hal_timer.nowUs(), @as(u64, timeout_ms) * 1000);
    }
}

/// 轻量单等待者事件槽（避免 10ms tick 轮询抖动）
pub const Waiter = struct {
    task: ?TaskHandle = null,

    pub inline fn bind(self: *Waiter) void {
        @atomicStore(?TaskHandle, &self.task, currentTask(), .release);
    }

    pub inline fn clear(self: *Waiter) void {
        @atomicStore(?TaskHandle, &self.task, null, .release);
    }

    pub inline fn wake(self: *Waiter) void {
        if (@atomicLoad(?TaskHandle, &self.task, .acquire)) |t| notify(t);
    }
};

pub fn nowUs() u64 {
    return hal_timer.nowUs();
}

pub fn nowMs() u32 {
    return @truncate(nowUs() / 1000);
}

pub fn spawn(entry: TaskFn, name: [*:0]const u8, stack_bytes: u32, prio: u32) !void {
    try spawnPinned(entry, name, stack_bytes, prio, .any);
}

pub fn spawnPinned(entry: TaskFn, name: [*:0]const u8, stack_bytes: u32, prio: u32, core: Core) !void {
    if (!is_esp) return;
    if (comptime backend == .freertos) {
        if (rt.xTaskCreatePinnedToCore(entry, name, stack_bytes, null, prio, null, @backingInt(core)) != 1) {
            return error.TaskCreateFailed;
        }
    } else {
        if (native_rt.next_stack >= native_rt.stacks.len) return error.TaskCreateFailed;
        const stk = &native_rt.stacks[native_rt.next_stack];
        native_rt.next_stack += 1;
        const aff: sched.tcb.CoreAffinity = switch (core) {
            .core0 => .core0,
            .core1 => .core1,
            .any => .any,
        };
        const p: u5 = @intCast(@min(prio, 31));
        _ = native_rt.runtime.sched.spawn(std.mem.span(name), entry, null, stk, p, aff) catch {
            return error.TaskCreateFailed;
        };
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
