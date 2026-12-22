//! 本机 NOR Flash 仿真测试（验证掉电安全、GC 压缩与断电自愈）

const std = @import("std");
const kv = @import("kv.zig");

const SimFlash = struct {
    mem: [kv.total_size]u8 = @splat(0xFF),

    fn backend(self: *SimFlash) kv.FlashBackend {
        return .{
            .ctx = self,
            .readFn = read,
            .writeFn = write,
            .eraseFn = erase,
        };
    }

    fn read(ctx: ?*anyopaque, offset: u32, dst: []u8) !void {
        const self: *SimFlash = @ptrCast(@alignCast(ctx.?));
        @memcpy(dst, self.mem[offset .. offset + dst.len]);
    }

    fn write(ctx: ?*anyopaque, offset: u32, src: []const u8) !void {
        const self: *SimFlash = @ptrCast(@alignCast(ctx.?));
        for (src, 0..) |b, i| {
            self.mem[offset + i] &= b;
        }
    }

    fn erase(ctx: ?*anyopaque, offset: u32, len: u32) !void {
        const self: *SimFlash = @ptrCast(@alignCast(ctx.?));
        @memset(self.mem[offset .. offset + len], 0xFF);
    }
};

test "KV set/get/update/delete, GC compaction, and power-loss recovery" {
    var sim = SimFlash{};
    var store = try kv.Store.initWithBackend(sim.backend());

    try store.set("wifi_ssid", "MyHome-2.4G");
    try store.set("wifi_pass", "secret123");
    try store.set("wifi_pass", "newpass456");

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("MyHome-2.4G", buf[0..store.get("wifi_ssid", &buf).?]);
    try std.testing.expectEqualStrings("newpass456", buf[0..store.get("wifi_pass", &buf).?]);

    try store.set("wake_0", "tmpl0");
    try store.set("wake_1", "tmpl1");
    store.deletePrefix("wake_");
    try std.testing.expectEqual(@as(?usize, null), store.get("wake_0", &buf));
    try std.testing.expectEqual(@as(?usize, null), store.get("wake_1", &buf));

    var payload: [128]u8 = undefined;
    for (0..140) |i| {
        @memset(&payload, @truncate(i));
        try store.set("counter", &payload);
    }
    try std.testing.expect(store.active_gen >= 2);

    // 模拟写到一半突然断电
    sim.mem[store.active_bank * kv.bank_size + store.write_pos + 4] = 0x12;
    sim.mem[store.active_bank * kv.bank_size + store.write_pos + 5] = 0x34;

    var rebooted = try kv.Store.initWithBackend(sim.backend());
    try std.testing.expectEqualStrings("MyHome-2.4G", buf[0..rebooted.get("wifi_ssid", &buf).?]);
    try std.testing.expectEqualStrings("newpass456", buf[0..rebooted.get("wifi_pass", &buf).?]);
    var out128: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 128), rebooted.get("counter", &out128).?);
    try std.testing.expectEqual(@as(u8, 139), out128[0]);
    try rebooted.set("after_crash", "ok");
    try std.testing.expectEqualStrings("ok", buf[0..rebooted.get("after_crash", &buf).?]);
}
