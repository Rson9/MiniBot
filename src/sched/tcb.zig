//! 纯 Zig 抢占式调度器：任务控制块 (TCB)、信号量与定长队列原语
//! 为完全替换 FreeRTOS 与适配 wifi_osi_funcs_t 提供零动态分配基础数据结构。

const std = @import("std");

pub const max_tasks: usize = 16;
pub const max_prio: u5 = 31;

pub const TaskId = u8;
pub const TaskFn = *const fn (?*anyopaque) callconv(.c) void;

pub const CoreAffinity = enum(u2) {
    core0 = 0,
    core1 = 1,
    any = 2,

    pub fn allows(self: CoreAffinity, core_id: u1) bool {
        return switch (self) {
            .core0 => core_id == 0,
            .core1 => core_id == 1,
            .any => true,
        };
    }
};

pub const TaskState = enum(u8) {
    free = 0,
    ready,
    running,
    sleeping,
    waiting_notify,
    blocked_sem,
    finished,
};

pub const Tcb = struct {
    id: TaskId = 0,
    state: TaskState = .free,
    prio: u5 = 0,
    affinity: CoreAffinity = .any,
    running_core: ?u1 = null,

    /// 已保存的栈指针 (由 context.switchContext 读写)
    sp: usize = 0,
    stack_base: usize = 0,
    stack_size: usize = 0,

    entry: ?TaskFn = null,
    arg: ?*anyopaque = null,

    /// SYSTIMER 微秒唤醒时间戳 (0 表示无限期等待)
    wake_us: u64 = 0,
    /// 任务通知计数 (对齐 FreeRTOS ulTaskNotifyTake / xTaskNotifyGive 语义)
    notify_count: u32 = 0,
    /// 等待中的信号量 ID (仅 state == .blocked_sem 时有效)
    wait_sem_id: u8 = 0,
    /// 同优先级轮转顺序号
    rr_seq: u32 = 0,

    name: [16]u8 = @splat(0),

    pub fn setName(self: *Tcb, s: []const u8) void {
        self.name = @splat(0);
        const n = @min(s.len, self.name.len - 1);
        @memcpy(self.name[0..n], s[0..n]);
    }
};

/// 计数/二值信号量（对齐 wifi_osi_funcs_t semphr_create / take / give）
pub const Semaphore = struct {
    in_use: bool = false,
    count: u32 = 0,
    max_count: u32 = 1,
};

/// 零堆分配固定容量字节队列（对齐 wifi_osi_funcs_t queue_send / queue_recv）
pub fn RingQueue(comptime item_size: usize, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        buf: [capacity][item_size]u8 = undefined,
        head: usize = 0,
        tail: usize = 0,
        len: usize = 0,

        pub fn push(self: *Self, item: *const [item_size]u8) bool {
            if (self.len >= capacity) return false;
            self.buf[self.tail] = item.*;
            self.tail = (self.tail + 1) % capacity;
            self.len += 1;
            return true;
        }

        pub fn pop(self: *Self, out: *[item_size]u8) bool {
            if (self.len == 0) return false;
            out.* = self.buf[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return true;
        }

        pub fn count(self: *const Self) usize {
            return self.len;
        }
    };
}

test "RingQueue FIFO push/pop and bounds" {
    var q = RingQueue(4, 2){};
    const a = [4]u8{ 1, 2, 3, 4 };
    const b = [4]u8{ 5, 6, 7, 8 };
    const c = [4]u8{ 9, 10, 11, 12 };
    try std.testing.expect(q.push(&a));
    try std.testing.expect(q.push(&b));
    try std.testing.expect(!q.push(&c)); // full

    var out: [4]u8 = undefined;
    try std.testing.expect(q.pop(&out));
    try std.testing.expectEqualSlices(u8, &a, &out);
    try std.testing.expect(q.pop(&out));
    try std.testing.expectEqualSlices(u8, &b, &out);
    try std.testing.expect(!q.pop(&out)); // empty
}
