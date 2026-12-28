//! 纯 Zig 双核优先级抢占式调度器核心 (Zero-FreeRTOS 核心引擎)
//! 特性：
//!   - 32 级优先级 + 同优先级时间片轮转 (rr_seq)
//!   - 双核亲和性调度 (core0 / core1 / any)
//!   - 基于微秒单调时钟的精确睡眠与超时唤醒 (零 10ms tick 轮询)
//!   - 任务通知 (notify / waitNotify) 与信号量 (semTake / semGive)

const std = @import("std");
pub const tcb = @import("tcb.zig");
pub const context = @import("context.zig");

pub const max_sems: usize = 16;

pub const Scheduler = struct {
    tasks: [tcb.max_tasks]tcb.Tcb = @splat(.{}),
    sems: [max_sems]tcb.Semaphore = @splat(.{}),
    current: [2]?tcb.TaskId = .{ null, null },
    rr_counter: u32 = 1,

    pub fn init() Scheduler {
        return .{};
    }

    /// 创建并就绪一个任务，返回 TaskId
    pub fn spawn(
        self: *Scheduler,
        name: []const u8,
        entry: tcb.TaskFn,
        arg: ?*anyopaque,
        stack_buf: []u8,
        prio: u5,
        affinity: tcb.CoreAffinity,
    ) !tcb.TaskId {
        for (&self.tasks, 0..) |*slot, idx| {
            if (slot.state == .free or slot.state == .finished) {
                const id: tcb.TaskId = @intCast(idx);
                slot.* = .{
                    .id = id,
                    .state = .ready,
                    .prio = prio,
                    .affinity = affinity,
                    .sp = context.initStackFrame(stack_buf, 0, @intFromPtr(entry), @intFromPtr(arg)),
                    .stack_base = @intFromPtr(stack_buf.ptr),
                    .stack_size = stack_buf.len,
                    .entry = entry,
                    .arg = arg,
                    .rr_seq = self.nextSeq(),
                };
                slot.setName(name);
                return id;
            }
        }
        return error.MaxTasksReached;
    }

    /// 按微秒时钟推进所有睡眠/超时等待任务，返回本次唤醒的任务数
    pub fn tick(self: *Scheduler, now_us: u64) usize {
        var woken: usize = 0;
        for (&self.tasks) |*task| {
            switch (task.state) {
                .sleeping, .waiting_notify, .blocked_sem => {
                    if (task.wake_us != 0 and now_us >= task.wake_us) {
                        task.wake_us = 0;
                        task.state = .ready;
                        task.rr_seq = self.nextSeq();
                        woken += 1;
                    }
                },
                else => {},
            }
        }
        return woken;
    }

    /// 为指定核心挑选下一个可运行的最高优先级任务（同优先级按 rr_seq 轮转）
    pub fn pickNext(self: *Scheduler, core_id: u1) ?tcb.TaskId {
        var best_id: ?tcb.TaskId = null;
        var best_prio: u5 = 0;
        var best_seq: u32 = std.math.maxInt(u32);

        for (&self.tasks) |*task| {
            if (task.state != .ready) continue;
            if (!task.affinity.allows(core_id)) continue;

            if (best_id == null or task.prio > best_prio or (task.prio == best_prio and task.rr_seq < best_seq)) {
                best_id = task.id;
                best_prio = task.prio;
                best_seq = task.rr_seq;
            }
        }
        return best_id;
    }

    /// 在指定核心执行一次调度决策（如当前任务被更高优先级抢占或主动让出/阻塞则切换）
    pub fn schedule(self: *Scheduler, core_id: u1) ?tcb.TaskId {
        if (self.current[core_id]) |cur_id| {
            const cur = &self.tasks[cur_id];
            if (cur.state == .running) {
                if (self.pickNext(core_id)) |cand_id| {
                    const cand = &self.tasks[cand_id];
                    if (cand.prio >= cur.prio) {
                        cur.state = .ready;
                        cur.running_core = null;
                        cur.rr_seq = self.nextSeq();
                        return self.activate(core_id, cand_id);
                    }
                }
                return cur_id;
            }
            cur.running_core = null;
            self.current[core_id] = null;
        }

        if (self.pickNext(core_id)) |next_id| {
            return self.activate(core_id, next_id);
        }
        return null;
    }

    /// 主动让出当前核心 CPU（同优先级轮转）
    pub fn yield(self: *Scheduler, core_id: u1) ?tcb.TaskId {
        if (self.current[core_id]) |cur_id| {
            const cur = &self.tasks[cur_id];
            if (cur.state == .running) {
                cur.state = .ready;
                cur.running_core = null;
                cur.rr_seq = self.nextSeq();
                self.current[core_id] = null;
            }
        }
        return self.schedule(core_id);
    }

    /// 当前任务进入微秒级睡眠
    pub fn sleepUs(self: *Scheduler, core_id: u1, now_us: u64, duration_us: u64) void {
        if (self.current[core_id]) |cur_id| {
            const cur = &self.tasks[cur_id];
            cur.state = .sleeping;
            cur.wake_us = now_us + duration_us;
            cur.running_core = null;
            self.current[core_id] = null;
        }
    }

    /// 向目标任务发送通知（若目标正阻塞于 waitNotify，立即置为 ready）
    pub fn notify(self: *Scheduler, target_id: tcb.TaskId) void {
        if (target_id >= tcb.max_tasks) return;
        const task = &self.tasks[target_id];
        if (task.state == .free or task.state == .finished) return;
        task.notify_count +|= 1;
        if (task.state == .waiting_notify) {
            task.wake_us = 0;
            task.state = .ready;
            task.rr_seq = self.nextSeq();
        }
    }

    /// 消费任务通知：若已有未读通知立即返回 true；否则挂起至收到 notify 或超时并返回 false
    pub fn waitNotify(self: *Scheduler, core_id: u1, now_us: u64, timeout_us: u64) bool {
        const cur_id = self.current[core_id] orelse return false;
        const cur = &self.tasks[cur_id];
        if (cur.notify_count > 0) {
            cur.notify_count = 0;
            return true;
        }
        cur.state = .waiting_notify;
        cur.wake_us = if (timeout_us == 0) 0 else now_us + timeout_us;
        cur.running_core = null;
        self.current[core_id] = null;
        return false;
    }

    /// 创建计数/二值信号量
    pub fn createSemaphore(self: *Scheduler, initial: u32, max_count: u32) !u8 {
        for (&self.sems, 0..) |*s, idx| {
            if (!s.in_use) {
                s.* = .{ .in_use = true, .count = initial, .max_count = max_count };
                return @intCast(idx);
            }
        }
        return error.MaxSemaphoresReached;
    }

    /// 获取信号量：有余量立即返回 true；否则阻塞当前任务直到 semGive 或超时
    pub fn semTake(self: *Scheduler, core_id: u1, sem_id: u8, now_us: u64, timeout_us: u64) bool {
        if (sem_id >= max_sems or !self.sems[sem_id].in_use) return false;
        if (self.sems[sem_id].count > 0) {
            self.sems[sem_id].count -= 1;
            return true;
        }
        if (self.current[core_id]) |cur_id| {
            const cur = &self.tasks[cur_id];
            cur.state = .blocked_sem;
            cur.wait_sem_id = sem_id;
            cur.wake_us = if (timeout_us == 0) 0 else now_us + timeout_us;
            cur.running_core = null;
            self.current[core_id] = null;
        }
        return false;
    }

    /// 释放信号量：优先唤醒阻塞在该信号量上的最高优先级任务
    pub fn semGive(self: *Scheduler, sem_id: u8) void {
        if (sem_id >= max_sems or !self.sems[sem_id].in_use) return;
        var best_waiter: ?tcb.TaskId = null;
        var best_prio: u5 = 0;
        for (&self.tasks) |*task| {
            if (task.state == .blocked_sem and task.wait_sem_id == sem_id) {
                if (best_waiter == null or task.prio > best_prio) {
                    best_waiter = task.id;
                    best_prio = task.prio;
                }
            }
        }
        if (best_waiter) |wid| {
            const w = &self.tasks[wid];
            w.state = .ready;
            w.wake_us = 0;
            w.rr_seq = self.nextSeq();
        } else if (self.sems[sem_id].count < self.sems[sem_id].max_count) {
            self.sems[sem_id].count += 1;
        }
    }

    fn activate(self: *Scheduler, core_id: u1, id: tcb.TaskId) tcb.TaskId {
        const task = &self.tasks[id];
        task.state = .running;
        task.running_core = core_id;
        self.current[core_id] = id;
        return id;
    }

    fn nextSeq(self: *Scheduler) u32 {
        const v = self.rr_counter;
        self.rr_counter +%= 1;
        return v;
    }
};

fn dummyTask(_: ?*anyopaque) callconv(.c) void {}

test "priority preemption, round-robin, dual-core affinity" {
    var sched = Scheduler.init();
    var s0: [256]u8 align(16) = undefined;
    var s1: [256]u8 align(16) = undefined;
    var s2: [256]u8 align(16) = undefined;
    var s3: [256]u8 align(16) = undefined;

    const low = try sched.spawn("ui", dummyTask, null, &s0, 3, .core0);
    const high = try sched.spawn("audio", dummyTask, null, &s1, 10, .core1);
    const net_a = try sched.spawn("net_a", dummyTask, null, &s2, 5, .core0);
    const net_b = try sched.spawn("net_b", dummyTask, null, &s3, 5, .core0);

    // Core 1 只能拿到绑定 core1 的高优先级音频任务
    try std.testing.expectEqual(@as(?tcb.TaskId, high), sched.schedule(1));
    // Core 0 优先拿 prio=5 的 net_a 而非 prio=3 的 ui
    try std.testing.expectEqual(@as(?tcb.TaskId, net_a), sched.schedule(0));
    // 同优先级 yield 轮转到 net_b
    try std.testing.expectEqual(@as(?tcb.TaskId, net_b), sched.yield(0));
    // 再 yield 回到 net_a
    try std.testing.expectEqual(@as(?tcb.TaskId, net_a), sched.yield(0));
    _ = low;
}

test "sleepUs deadline wakeup, notify/waitNotify, and semaphore priority unblock" {
    var sched = Scheduler.init();
    var s0: [256]u8 align(16) = undefined;
    var s1: [256]u8 align(16) = undefined;

    const t0 = try sched.spawn("net", dummyTask, null, &s0, 6, .core0);
    const t1 = try sched.spawn("worker", dummyTask, null, &s1, 8, .core0);

    try std.testing.expectEqual(@as(?tcb.TaskId, t1), sched.schedule(0));
    // 睡眠 5000 us -> 让给 t0
    sched.sleepUs(0, 1000, 5000);
    try std.testing.expectEqual(@as(?tcb.TaskId, t0), sched.schedule(0));

    // 未到时间不唤醒；到 6000 us 唤醒并抢占 t0
    try std.testing.expectEqual(@as(usize, 0), sched.tick(5999));
    try std.testing.expectEqual(@as(usize, 1), sched.tick(6000));
    try std.testing.expectEqual(@as(?tcb.TaskId, t1), sched.schedule(0));

    // waitNotify 挂起 -> notify 立即唤醒
    try std.testing.expect(!sched.waitNotify(0, 6000, 100_000));
    try std.testing.expectEqual(@as(?tcb.TaskId, t0), sched.schedule(0));
    sched.notify(t1);
    try std.testing.expectEqual(@as(?tcb.TaskId, t1), sched.schedule(0));
    try std.testing.expect(sched.waitNotify(0, 6001, 100_000));

    // 信号量阻塞与释放唤醒
    const sem = try sched.createSemaphore(0, 1);
    try std.testing.expect(!sched.semTake(0, sem, 7000, 0));
    try std.testing.expectEqual(@as(?tcb.TaskId, t0), sched.schedule(0));
    sched.semGive(sem);
    try std.testing.expectEqual(@as(?tcb.TaskId, t1), sched.schedule(0));
}
