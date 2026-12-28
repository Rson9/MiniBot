//! 纯 Zig Wi-Fi / BLE 射频底座 OS 适配层 (对齐 ESP-IDF wifi_osi_funcs_t C ABI)
//! 参考 Rust esp-radio compat 层思路：零 FreeRTOS 依赖，基于自研 Scheduler 提供
//! 互斥锁、递归锁、信号量、通用队列、微秒软件定时器与嵌套临界区原语。

const std = @import("std");
const scheduler = @import("scheduler.zig");
const tcb = @import("tcb.zig");

pub const max_mutexes: usize = 16;
pub const max_queues: usize = 12;
pub const max_timers: usize = 16;
pub const queue_pool_bytes: usize = 4096;

pub const TimerCb = *const fn (?*anyopaque) callconv(.c) void;

pub const Mutex = struct {
    in_use: bool = false,
    recursive: bool = false,
    owner: ?tcb.TaskId = null,
    depth: u32 = 0,
};

pub const DynQueue = struct {
    in_use: bool = false,
    item_size: usize = 0,
    capacity: usize = 0,
    pool_offset: usize = 0,
    head: usize = 0,
    tail: usize = 0,
    len: usize = 0,
};

pub const SoftTimer = struct {
    in_use: bool = false,
    armed: bool = false,
    periodic: bool = false,
    period_us: u64 = 0,
    deadline_us: u64 = 0,
    cb: ?TimerCb = null,
    arg: ?*anyopaque = null,
};

pub const OsiRuntime = struct {
    sched: scheduler.Scheduler = scheduler.Scheduler.init(),
    mutexes: [max_mutexes]Mutex = @splat(.{}),
    queues: [max_queues]DynQueue = @splat(.{}),
    queue_pool: [queue_pool_bytes]u8 = @splat(0),
    queue_pool_used: usize = 0,
    timers: [max_timers]SoftTimer = @splat(.{}),
    crit_depth: [2]u32 = .{ 0, 0 },

    pub fn init() OsiRuntime {
        return .{};
    }

    // ======================== 临界区 ========================

    pub fn enterCritical(self: *OsiRuntime, core_id: u1) u32 {
        self.crit_depth[core_id] += 1;
        return self.crit_depth[core_id];
    }

    pub fn exitCritical(self: *OsiRuntime, core_id: u1) void {
        if (self.crit_depth[core_id] > 0) self.crit_depth[core_id] -= 1;
    }

    // ======================== 互斥锁 / 递归锁 ========================

    pub fn mutexCreate(self: *OsiRuntime, recursive: bool) ?u8 {
        for (&self.mutexes, 0..) |*m, i| {
            if (!m.in_use) {
                m.* = .{ .in_use = true, .recursive = recursive };
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn mutexDelete(self: *OsiRuntime, id: u8) void {
        if (id < max_mutexes) self.mutexes[id] = .{};
    }

    pub fn mutexLock(self: *OsiRuntime, core_id: u1, id: u8) bool {
        if (id >= max_mutexes or !self.mutexes[id].in_use) return false;
        const m = &self.mutexes[id];
        const cur = self.sched.current[core_id] orelse 0;
        if (m.depth == 0) {
            m.owner = cur;
            m.depth = 1;
            return true;
        }
        if (m.recursive and m.owner == cur) {
            m.depth += 1;
            return true;
        }
        return false;
    }

    pub fn mutexUnlock(self: *OsiRuntime, core_id: u1, id: u8) bool {
        if (id >= max_mutexes or !self.mutexes[id].in_use) return false;
        const m = &self.mutexes[id];
        const cur = self.sched.current[core_id] orelse 0;
        if (m.depth == 0 or m.owner != cur) return false;
        m.depth -= 1;
        if (m.depth == 0) m.owner = null;
        return true;
    }

    // ======================== 信号量 ========================

    pub fn semphrCreate(self: *OsiRuntime, max_count: u32, init_count: u32) ?u8 {
        return self.sched.createSemaphore(init_count, max_count) catch null;
    }

    pub fn semphrDelete(self: *OsiRuntime, id: u8) void {
        if (id < scheduler.max_sems) self.sched.sems[id] = .{};
    }

    pub fn semphrTake(self: *OsiRuntime, core_id: u1, id: u8, now_us: u64, timeout_us: u64) bool {
        return self.sched.semTake(core_id, id, now_us, timeout_us);
    }

    pub fn semphrGive(self: *OsiRuntime, id: u8) void {
        self.sched.semGive(id);
    }

    // ======================== 通用字节队列 ========================

    pub fn queueCreate(self: *OsiRuntime, capacity: usize, item_size: usize) ?u8 {
        if (capacity == 0 or item_size == 0) return null;
        const need = capacity * item_size;
        if (self.queue_pool_used + need > queue_pool_bytes) return null;
        for (&self.queues, 0..) |*q, i| {
            if (!q.in_use) {
                q.* = .{
                    .in_use = true,
                    .item_size = item_size,
                    .capacity = capacity,
                    .pool_offset = self.queue_pool_used,
                };
                self.queue_pool_used += need;
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn queueSend(self: *OsiRuntime, id: u8, item: []const u8) bool {
        if (id >= max_queues) return false;
        const q = &self.queues[id];
        if (!q.in_use or q.len >= q.capacity or item.len != q.item_size) return false;
        const dst = q.pool_offset + q.tail * q.item_size;
        @memcpy(self.queue_pool[dst .. dst + q.item_size], item);
        q.tail = (q.tail + 1) % q.capacity;
        q.len += 1;
        return true;
    }

    pub fn queueSendToFront(self: *OsiRuntime, id: u8, item: []const u8) bool {
        if (id >= max_queues) return false;
        const q = &self.queues[id];
        if (!q.in_use or q.len >= q.capacity or item.len != q.item_size) return false;
        q.head = if (q.head == 0) q.capacity - 1 else q.head - 1;
        const dst = q.pool_offset + q.head * q.item_size;
        @memcpy(self.queue_pool[dst .. dst + q.item_size], item);
        q.len += 1;
        return true;
    }

    pub fn queueRecv(self: *OsiRuntime, id: u8, out: []u8) bool {
        if (id >= max_queues) return false;
        const q = &self.queues[id];
        if (!q.in_use or q.len == 0 or out.len != q.item_size) return false;
        const src = q.pool_offset + q.head * q.item_size;
        @memcpy(out, self.queue_pool[src .. src + q.item_size]);
        q.head = (q.head + 1) % q.capacity;
        q.len -= 1;
        return true;
    }

    pub fn queueMsgWaiting(self: *const OsiRuntime, id: u8) usize {
        if (id >= max_queues or !self.queues[id].in_use) return 0;
        return self.queues[id].len;
    }

    // ======================== 微秒软件定时器 ========================

    pub fn timerInit(self: *OsiRuntime, cb: TimerCb, arg: ?*anyopaque) ?u8 {
        for (&self.timers, 0..) |*tm, i| {
            if (!tm.in_use) {
                tm.* = .{ .in_use = true, .cb = cb, .arg = arg };
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn timerArmUs(self: *OsiRuntime, id: u8, now_us: u64, period_us: u64, periodic: bool) bool {
        if (id >= max_timers or !self.timers[id].in_use or period_us == 0) return false;
        const tm = &self.timers[id];
        tm.armed = true;
        tm.periodic = periodic;
        tm.period_us = period_us;
        tm.deadline_us = now_us + period_us;
        return true;
    }

    pub fn timerDisarm(self: *OsiRuntime, id: u8) void {
        if (id < max_timers) self.timers[id].armed = false;
    }

    /// 推进软件定时器并触发到期回调，返回本次触发次数
    pub fn timerTick(self: *OsiRuntime, now_us: u64) usize {
        var fired: usize = 0;
        for (&self.timers) |*tm| {
            if (!tm.in_use or !tm.armed) continue;
            if (now_us >= tm.deadline_us) {
                if (tm.periodic) {
                    tm.deadline_us = now_us + tm.period_us;
                } else {
                    tm.armed = false;
                }
                if (tm.cb) |f| f(tm.arg);
                fired += 1;
            }
        }
        return fired;
    }
};

var test_timer_hits: u32 = 0;
fn onTestTimer(arg: ?*anyopaque) callconv(.c) void {
    const inc: u32 = if (arg != null) 10 else 1;
    test_timer_hits += inc;
}

test "OsiRuntime mutex, recursive mutex, queue FIFO/front, and soft timers" {
    var osi = OsiRuntime.init();

    // 普通互斥锁 vs 递归互斥锁
    const m = osi.mutexCreate(false).?;
    try std.testing.expect(osi.mutexLock(0, m));
    try std.testing.expect(!osi.mutexLock(0, m)); // 非递归不可重入
    try std.testing.expect(osi.mutexUnlock(0, m));

    const rm = osi.mutexCreate(true).?;
    try std.testing.expect(osi.mutexLock(0, rm));
    try std.testing.expect(osi.mutexLock(0, rm));
    try std.testing.expect(osi.mutexUnlock(0, rm));
    try std.testing.expect(osi.mutexUnlock(0, rm));
    try std.testing.expect(!osi.mutexUnlock(0, rm));

    // 通用队列 FIFO + 队头插队
    const q = osi.queueCreate(3, 4).?;
    try std.testing.expect(osi.queueSend(q, "abcd"));
    try std.testing.expect(osi.queueSendToFront(q, "0000"));
    try std.testing.expectEqual(@as(usize, 2), osi.queueMsgWaiting(q));
    var out: [4]u8 = undefined;
    try std.testing.expect(osi.queueRecv(q, &out));
    try std.testing.expectEqualSlices(u8, "0000", &out);
    try std.testing.expect(osi.queueRecv(q, &out));
    try std.testing.expectEqualSlices(u8, "abcd", &out);

    // 单次 + 周期软件定时器
    test_timer_hits = 0;
    const t_once = osi.timerInit(onTestTimer, null).?;
    const t_rep = osi.timerInit(onTestTimer, @ptrFromInt(1)).?;
    try std.testing.expect(osi.timerArmUs(t_once, 1000, 500, false));
    try std.testing.expect(osi.timerArmUs(t_rep, 1000, 1000, true));

    try std.testing.expectEqual(@as(usize, 1), osi.timerTick(1500));
    try std.testing.expectEqual(@as(u32, 1), test_timer_hits);
    try std.testing.expectEqual(@as(usize, 1), osi.timerTick(2000));
    try std.testing.expectEqual(@as(u32, 11), test_timer_hits);
    try std.testing.expectEqual(@as(usize, 1), osi.timerTick(3000));
    try std.testing.expectEqual(@as(u32, 21), test_timer_hits);
}
