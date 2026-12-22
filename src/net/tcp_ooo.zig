//! 纯 Zig TCP 轻量乱序重组队列（每连接 4 槽 × 1400B，缓冲位于 PSRAM）
//! 解决公网跨运营商偶发 TCP 乱序导致的重复重传与语音抖动，同时零内部 SRAM 占用。

const std = @import("std");

pub const ooo_slots: usize = 4;
pub const ooo_seg_cap: usize = 1400;
pub const bytes_per_conn: usize = ooo_slots * ooo_seg_cap;

const Slot = struct {
    used: bool = false,
    seq: u32 = 0,
    len: u16 = 0,
};

pub const Queue = struct {
    slots: [ooo_slots]Slot = @splat(.{}),
    buf: []u8 = &.{},

    pub fn attach(self: *Queue, mem: []u8) void {
        std.debug.assert(mem.len >= bytes_per_conn);
        self.buf = mem[0..bytes_per_conn];
        self.reset();
    }

    pub fn reset(self: *Queue) void {
        self.slots = @splat(.{});
    }

    fn slotSlice(self: *Queue, idx: usize) []u8 {
        const off = idx * ooo_seg_cap;
        return self.buf[off .. off + ooo_seg_cap];
    }

    /// 缓存一个乱序段（seq > rcv_nxt）；相同 seq 去重保留更长段，槽满时优雅放弃（交由对端重传）
    pub fn insert(self: *Queue, seq: u32, payload: []const u8) bool {
        if (self.buf.len < bytes_per_conn or payload.len == 0 or payload.len > ooo_seg_cap) return false;
        var free_idx: ?usize = null;
        for (0..ooo_slots) |i| {
            if (self.slots[i].used) {
                if (self.slots[i].seq == seq) {
                    if (payload.len > self.slots[i].len) {
                        @memcpy(self.slotSlice(i)[0..payload.len], payload);
                        self.slots[i].len = @intCast(payload.len);
                    }
                    return true;
                }
            } else if (free_idx == null) {
                free_idx = i;
            }
        }
        const idx = free_idx orelse return false;
        @memcpy(self.slotSlice(idx)[0..payload.len], payload);
        self.slots[idx] = .{ .used = true, .seq = seq, .len = @intCast(payload.len) };
        return true;
    }

    /// 当缺失空洞补齐后，按序连续排空所有与 rcv_nxt 衔接或部分重叠的缓存段
    pub fn drain(
        self: *Queue,
        rcv_nxt: *u32,
        ctx: anytype,
        comptime push_fn: fn (@TypeOf(ctx), []const u8) usize,
    ) void {
        if (self.buf.len < bytes_per_conn) return;
        var progress = true;
        while (progress) {
            progress = false;
            for (0..ooo_slots) |i| {
                if (!self.slots[i].used) continue;
                const diff: i32 = @bitCast(self.slots[i].seq -% rcv_nxt.*);
                if (diff > 0) continue;
                const skip: usize = @intCast(-diff);
                const slen: usize = self.slots[i].len;
                if (skip >= slen) {
                    self.slots[i].used = false;
                    progress = true;
                    continue;
                }
                const data = self.slotSlice(i)[skip..slen];
                const pushed = push_fn(ctx, data);
                rcv_nxt.* +%= @intCast(pushed);
                if (pushed == data.len) {
                    self.slots[i].used = false;
                    progress = true;
                } else {
                    return;
                }
            }
        }
    }
};

const Sink = struct {
    out: [64]u8 = undefined,
    len: usize = 0,
    cap: usize = 64,
    fn push(self: *Sink, data: []const u8) usize {
        const take = @min(data.len, self.cap - self.len);
        @memcpy(self.out[self.len .. self.len + take], data[0..take]);
        self.len += take;
        return take;
    }
};

test "tcp_ooo: out-of-order segments drain in order once gap arrives" {
    var mem: [bytes_per_conn]u8 = undefined;
    var q: Queue = .{};
    q.attach(&mem);

    var rcv_nxt: u32 = 1000;
    try std.testing.expect(q.insert(1010, "WORLD"));
    try std.testing.expect(q.insert(1005, "_____"));
    try std.testing.expect(q.insert(1015, "!"));

    var sink: Sink = .{};
    q.drain(&rcv_nxt, &sink, Sink.push);
    try std.testing.expectEqual(@as(usize, 0), sink.len);

    // 缺失的首段 "HELLO" (1000..1005) 到达后，三段乱序段应一次全部拼接吐出
    rcv_nxt +%= @intCast(sink.push("HELLO"));
    q.drain(&rcv_nxt, &sink, Sink.push);
    try std.testing.expectEqualStrings("HELLO_____WORLD!", sink.out[0..sink.len]);
    try std.testing.expectEqual(@as(u32, 1016), rcv_nxt);
}

test "tcp_ooo: overlapping segment and u32 sequence wraparound" {
    var mem: [bytes_per_conn]u8 = undefined;
    var q: Queue = .{};
    q.attach(&mem);

    var rcv_nxt: u32 = 0xFFFF_FFFC;
    // 跨越 32-bit 边界的乱序段
    try std.testing.expect(q.insert(0x0000_0000, "BCDE"));
    try std.testing.expect(q.insert(0x0000_0002, "DEFG")); // 与前段重叠 DE

    var sink: Sink = .{};
    rcv_nxt +%= @intCast(sink.push("123A")); // 推进到 0x0000_0000
    q.drain(&rcv_nxt, &sink, Sink.push);
    try std.testing.expectEqualStrings("123ABCDEFG", sink.out[0..sink.len]);
    try std.testing.expectEqual(@as(u32, 6), rcv_nxt);
}
