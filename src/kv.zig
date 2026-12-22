//! 纯 Zig 掉电安全 Flash KV 存储引擎（替代 ESP-IDF NVS）
//!
//! 分区布局: 复用 0x9000 起的 24 KB 分区（拆为双 12 KB A/B 乒乓 Bank）
//!   - Bank 0: 0x9000 .. 0xC000 (3 × 4KB 扇区)
//!   - Bank 1: 0xC000 .. 0xF000 (3 × 4KB 扇区)
//!
//! 掉电安全保证:
//!   1. 顺序追加写日志（Append-Only），每条记录带 IEEE CRC-32，最后写入 COMMIT 魔数 0xA55A。
//!   2. 任意时刻断电导致半条记录时，启动扫描遇到非法记录立即停止，先前已提交记录 100% 完好。
//!   3. 当前 Bank 写满时自动触发 GC 压缩：先将所有存活 KV 搬迁至备用 Bank，最后原子写入
//!      gen+1 的 Bank Header 切换主备，整个过程任意点断电绝不丢数据。

const std = @import("std");
const builtin = @import("builtin");

const is_esp = builtin.os.tag == .freestanding;
const log = std.log.scoped(.kv);

const Crc32 = std.hash.Crc32;

pub const flash_base: u32 = 0x9000;
pub const bank_size: u32 = 12 * 1024; // 12 KB (3 × 4KB 扇区)
pub const total_size: u32 = bank_size * 2; // 24 KB

const bank_magic: u32 = 0x4D42_4B56; // "MBKV"
const rec_magic: u16 = 0xA55A;
const flag_delete: u8 = 0x01;

const BankHeader = extern struct {
    magic: u32,
    gen: u32,
    crc32: u32,
    reserved: u32 = 0xFFFF_FFFF,
};

const RecordHeader = extern struct {
    magic: u16,
    flags: u8,
    key_len: u8,
    val_len: u16,
    _pad: u16 = 0xFFFF,
    crc32: u32,
};

const bank_hdr_size: u32 = @sizeOf(BankHeader); // 16
const rec_hdr_size: u32 = @sizeOf(RecordHeader); // 12
const max_key_len: usize = 32;
const max_val_len: usize = 2048;

inline fn align4(n: u32) u32 {
    return (n + 3) & ~@as(u32, 3);
}

fn bankHeaderCrc(magic: u32, gen: u32) u32 {
    var h = Crc32.init();
    h.update(std.mem.asBytes(&magic));
    h.update(std.mem.asBytes(&gen));
    return h.final();
}

fn recordCrc(flags: u8, key: []const u8, val: []const u8) u32 {
    var h = Crc32.init();
    const meta = [4]u8{ flags, @intCast(key.len), @truncate(val.len), @truncate(val.len >> 8) };
    h.update(&meta);
    h.update(key);
    h.update(val);
    return h.final();
}

// ======================== Flash 硬件后端 ========================

const esp_flash = if (is_esp) struct {
    extern fn esp_flash_read(chip: ?*anyopaque, buffer: [*]u8, address: u32, length: u32) c_int;
    extern fn esp_flash_write(chip: ?*anyopaque, buffer: [*]const u8, address: u32, length: u32) c_int;
    extern fn esp_flash_erase_region(chip: ?*anyopaque, start: u32, len: u32) c_int;
} else struct {};

pub const FlashBackend = struct {
    ctx: ?*anyopaque = null,
    readFn: *const fn (ctx: ?*anyopaque, offset: u32, dst: []u8) anyerror!void,
    writeFn: *const fn (ctx: ?*anyopaque, offset: u32, src: []const u8) anyerror!void,
    eraseFn: *const fn (ctx: ?*anyopaque, offset: u32, len: u32) anyerror!void,
};

fn espRead(_: ?*anyopaque, offset: u32, dst: []u8) !void {
    if (!is_esp) return error.UnsupportedPlatform;
    if (esp_flash.esp_flash_read(null, dst.ptr, flash_base + offset, @intCast(dst.len)) != 0) {
        return error.FlashReadFailed;
    }
}

fn espWrite(_: ?*anyopaque, offset: u32, src: []const u8) !void {
    if (!is_esp) return error.UnsupportedPlatform;
    if (esp_flash.esp_flash_write(null, src.ptr, flash_base + offset, @intCast(src.len)) != 0) {
        return error.FlashWriteFailed;
    }
}

fn espErase(_: ?*anyopaque, offset: u32, len: u32) !void {
    if (!is_esp) return error.UnsupportedPlatform;
    if (esp_flash.esp_flash_erase_region(null, flash_base + offset, len) != 0) {
        return error.FlashEraseFailed;
    }
}

const default_backend = FlashBackend{
    .readFn = espRead,
    .writeFn = espWrite,
    .eraseFn = espErase,
};

// ======================== KV 引擎实例 ========================

pub const Store = struct {
    backend: FlashBackend,
    active_bank: u1 = 0,
    active_gen: u32 = 0,
    write_pos: u32 = bank_hdr_size,
    initialized: bool = false,

    pub fn initWithBackend(backend: FlashBackend) !Store {
        var self = Store{ .backend = backend };
        try self.mount();
        return self;
    }

    inline fn bankOffset(bank: u1) u32 {
        return @as(u32, bank) * bank_size;
    }

    fn readBankHeader(self: *const Store, bank: u1) ?BankHeader {
        var hdr: BankHeader = undefined;
        self.backend.readFn(self.backend.ctx, bankOffset(bank), std.mem.asBytes(&hdr)) catch return null;
        if (hdr.magic != bank_magic or hdr.gen == 0 or hdr.gen == 0xFFFF_FFFF) return null;
        if (hdr.crc32 != bankHeaderCrc(hdr.magic, hdr.gen)) return null;
        return hdr;
    }

    fn mount(self: *Store) !void {
        const h0 = self.readBankHeader(0);
        const h1 = self.readBankHeader(1);

        if (h0 == null and h1 == null) {
            // 首次格式化（或从旧版 NVS 迁移过来）
            try self.backend.eraseFn(self.backend.ctx, bankOffset(0), bank_size);
            try self.writeBankHeader(0, 1);
            self.active_bank = 0;
            self.active_gen = 1;
            self.write_pos = bank_hdr_size;
            self.initialized = true;
            return;
        }

        if (h0 != null and h1 != null) {
            if (h1.?.gen > h0.?.gen) {
                self.active_bank = 1;
                self.active_gen = h1.?.gen;
            } else {
                self.active_bank = 0;
                self.active_gen = h0.?.gen;
            }
        } else if (h0 != null) {
            self.active_bank = 0;
            self.active_gen = h0.?.gen;
        } else {
            self.active_bank = 1;
            self.active_gen = h1.?.gen;
        }

        // 扫描活动 Bank，定位到最后一个有效记录之后的写入位置；
        // 若尾部存在上次断电留下的半截脏字节，立即 GC 搬迁到干净的备用 Bank
        self.write_pos = self.scanEndOffset(self.active_bank);
        self.initialized = true;
        if (self.hasDirtyTail()) {
            try self.compact(flag_delete, "", "");
        }
    }

    fn hasDirtyTail(self: *const Store) bool {
        if (self.write_pos >= bank_size) return false;
        const base = bankOffset(self.active_bank);
        var probe: [32]u8 = undefined;
        const n: usize = @min(probe.len, bank_size - self.write_pos);
        self.backend.readFn(self.backend.ctx, base + self.write_pos, probe[0..n]) catch return true;
        for (probe[0..n]) |b| {
            if (b != 0xFF) return true;
        }
        return false;
    }

    fn writeBankHeader(self: *Store, bank: u1, gen: u32) !void {
        const hdr = BankHeader{
            .magic = bank_magic,
            .gen = gen,
            .crc32 = bankHeaderCrc(bank_magic, gen),
        };
        try self.backend.writeFn(self.backend.ctx, bankOffset(bank), std.mem.asBytes(&hdr));
    }

    fn scanEndOffset(self: *const Store, bank: u1) u32 {
        const base = bankOffset(bank);
        var pos: u32 = bank_hdr_size;
        var key_buf: [max_key_len]u8 = undefined;
        var val_buf: [max_val_len]u8 = undefined;

        while (pos + rec_hdr_size <= bank_size) {
            var hdr: RecordHeader = undefined;
            self.backend.readFn(self.backend.ctx, base + pos, std.mem.asBytes(&hdr)) catch break;
            if (hdr.magic != rec_magic) break;
            if (hdr.key_len == 0 or hdr.key_len > max_key_len or hdr.val_len > max_val_len) break;

            const rec_total = align4(rec_hdr_size + hdr.key_len + hdr.val_len);
            if (pos + rec_total > bank_size) break;

            const kslice = key_buf[0..hdr.key_len];
            self.backend.readFn(self.backend.ctx, base + pos + rec_hdr_size, kslice) catch break;
            const vslice = val_buf[0..hdr.val_len];
            if (hdr.val_len > 0) {
                self.backend.readFn(self.backend.ctx, base + pos + rec_hdr_size + hdr.key_len, vslice) catch break;
            }
            if (recordCrc(hdr.flags, kslice, vslice) != hdr.crc32) break;

            pos += rec_total;
        }
        return pos;
    }

    /// 读取指定 key 的最新值，返回写入 dst 的字节数；不存在或已删除返回 null
    pub fn get(self: *const Store, key: []const u8, dst: []u8) ?usize {
        if (!self.initialized or key.len == 0 or key.len > max_key_len) return null;
        const base = bankOffset(self.active_bank);
        var pos: u32 = bank_hdr_size;
        var key_buf: [max_key_len]u8 = undefined;
        var found_off: ?u32 = null;
        var found_len: usize = 0;

        while (pos + rec_hdr_size <= self.write_pos) {
            var hdr: RecordHeader = undefined;
            self.backend.readFn(self.backend.ctx, base + pos, std.mem.asBytes(&hdr)) catch break;
            if (hdr.magic != rec_magic or hdr.key_len == 0 or hdr.key_len > max_key_len or hdr.val_len > max_val_len) break;
            const rec_total = align4(rec_hdr_size + hdr.key_len + hdr.val_len);
            if (pos + rec_total > self.write_pos) break;

            if (hdr.key_len == key.len) {
                const kslice = key_buf[0..hdr.key_len];
                self.backend.readFn(self.backend.ctx, base + pos + rec_hdr_size, kslice) catch break;
                if (std.mem.eql(u8, kslice, key)) {
                    if ((hdr.flags & flag_delete) != 0) {
                        found_off = null;
                        found_len = 0;
                    } else {
                        found_off = pos + rec_hdr_size + hdr.key_len;
                        found_len = hdr.val_len;
                    }
                }
            }
            pos += rec_total;
        }

        const v_off = found_off orelse return null;
        const take = @min(found_len, dst.len);
        if (take > 0) {
            self.backend.readFn(self.backend.ctx, base + v_off, dst[0..take]) catch return null;
        }
        return take;
    }

    /// 写入或更新 key -> val（掉电安全，空间不足时自动 GC 切换 Bank）
    pub fn set(self: *Store, key: []const u8, val: []const u8) !void {
        if (!self.initialized) return error.NotInitialized;
        if (key.len == 0 or key.len > max_key_len or val.len > max_val_len) return error.InvalidArg;
        try self.appendOrCompact(0, key, val);
    }

    /// 删除指定 key（写入墓碑记录）
    pub fn delete(self: *Store, key: []const u8) !void {
        if (!self.initialized) return error.NotInitialized;
        if (key.len == 0 or key.len > max_key_len) return error.InvalidArg;
        try self.appendOrCompact(flag_delete, key, "");
    }

    /// 按前缀批量删除（如清空全部 "w" 开头的唤醒词模板）
    pub fn deletePrefix(self: *Store, prefix: []const u8) void {
        if (!self.initialized) return;
        const base = bankOffset(self.active_bank);
        const end_pos = self.write_pos;
        var pos: u32 = bank_hdr_size;
        var key_buf: [max_key_len]u8 = undefined;

        while (pos + rec_hdr_size <= end_pos) {
            var hdr: RecordHeader = undefined;
            self.backend.readFn(self.backend.ctx, base + pos, std.mem.asBytes(&hdr)) catch break;
            if (hdr.magic != rec_magic or hdr.key_len == 0 or hdr.key_len > max_key_len or hdr.val_len > max_val_len) break;
            const rec_total = align4(rec_hdr_size + hdr.key_len + hdr.val_len);
            if (pos + rec_total > end_pos) break;

            const kslice = key_buf[0..hdr.key_len];
            self.backend.readFn(self.backend.ctx, base + pos + rec_hdr_size, kslice) catch break;
            if ((hdr.flags & flag_delete) == 0 and std.mem.startsWith(u8, kslice, prefix)) {
                if (self.isLatestAt(self.active_bank, end_pos, kslice, pos)) {
                    self.delete(kslice) catch {};
                }
            }
            pos += rec_total;
        }
    }

    /// 清空全部 KV 数据（恢复出厂设置）
    pub fn eraseAll(self: *Store) !void {
        try self.backend.eraseFn(self.backend.ctx, 0, total_size);
        try self.writeBankHeader(0, 1);
        self.active_bank = 0;
        self.active_gen = 1;
        self.write_pos = bank_hdr_size;
        self.initialized = true;
    }

    fn appendOrCompact(self: *Store, flags: u8, key: []const u8, val: []const u8) !void {
        const needed = align4(rec_hdr_size + @as(u32, @intCast(key.len)) + @as(u32, @intCast(val.len)));
        if (self.write_pos + needed > bank_size) {
            try self.compact(flags, key, val);
            return;
        }
        try self.writeRecordAt(self.active_bank, self.write_pos, flags, key, val);
        self.write_pos += needed;
    }

    /// 原子追加单条记录：先写 body + header[2..12]，最后写 magic=0xA55A 提交
    fn writeRecordAt(self: *Store, bank: u1, pos: u32, flags: u8, key: []const u8, val: []const u8) !void {
        const base = bankOffset(bank);
        const rec_total = align4(rec_hdr_size + @as(u32, @intCast(key.len)) + @as(u32, @intCast(val.len)));

        var buf: [rec_hdr_size + max_key_len + max_val_len + 4]u8 = undefined;
        @memset(buf[0..rec_total], 0xFF);

        const hdr = RecordHeader{
            .magic = rec_magic,
            .flags = flags,
            .key_len = @intCast(key.len),
            .val_len = @intCast(val.len),
            .crc32 = recordCrc(flags, key, val),
        };
        @memcpy(buf[0..rec_hdr_size], std.mem.asBytes(&hdr));
        @memcpy(buf[rec_hdr_size .. rec_hdr_size + key.len], key);
        if (val.len > 0) {
            @memcpy(buf[rec_hdr_size + key.len .. rec_hdr_size + key.len + val.len], val);
        }

        // 先写非 magic 部分（4 字节对齐），再写首 4 字节提交 magic=0xA55A
        try self.backend.writeFn(self.backend.ctx, base + pos + 4, buf[4..rec_total]);
        try self.backend.writeFn(self.backend.ctx, base + pos, buf[0..4]);
    }

    fn isLatestAt(self: *const Store, bank: u1, end_pos: u32, key: []const u8, target_pos: u32) bool {
        const base = bankOffset(bank);
        var pos: u32 = bank_hdr_size;
        var key_buf: [max_key_len]u8 = undefined;
        var last_pos: u32 = 0;

        while (pos + rec_hdr_size <= end_pos) {
            var hdr: RecordHeader = undefined;
            self.backend.readFn(self.backend.ctx, base + pos, std.mem.asBytes(&hdr)) catch break;
            if (hdr.magic != rec_magic or hdr.key_len == 0 or hdr.key_len > max_key_len or hdr.val_len > max_val_len) break;
            const rec_total = align4(rec_hdr_size + hdr.key_len + hdr.val_len);
            if (pos + rec_total > end_pos) break;

            if (hdr.key_len == key.len) {
                const kslice = key_buf[0..hdr.key_len];
                self.backend.readFn(self.backend.ctx, base + pos + rec_hdr_size, kslice) catch break;
                if (std.mem.eql(u8, kslice, key)) last_pos = pos;
            }
            pos += rec_total;
        }
        return last_pos == target_pos;
    }

    /// 掉电安全 GC 压缩：将所有存活条目搬迁到备用 Bank，并写入新记录，最后写 gen+1 头原子切换
    fn compact(self: *Store, new_flags: u8, new_key: []const u8, new_val: []const u8) !void {
        const old_bank = self.active_bank;
        const new_bank: u1 = 1 - old_bank;
        const old_base = bankOffset(old_bank);

        try self.backend.eraseFn(self.backend.ctx, bankOffset(new_bank), bank_size);
        var new_pos: u32 = bank_hdr_size;

        var pos: u32 = bank_hdr_size;
        var key_buf: [max_key_len]u8 = undefined;
        var val_buf: [max_val_len]u8 = undefined;

        while (pos + rec_hdr_size <= self.write_pos) {
            var hdr: RecordHeader = undefined;
            self.backend.readFn(self.backend.ctx, old_base + pos, std.mem.asBytes(&hdr)) catch break;
            if (hdr.magic != rec_magic or hdr.key_len == 0 or hdr.key_len > max_key_len or hdr.val_len > max_val_len) break;
            const rec_total = align4(rec_hdr_size + hdr.key_len + hdr.val_len);
            if (pos + rec_total > self.write_pos) break;

            const kslice = key_buf[0..hdr.key_len];
            self.backend.readFn(self.backend.ctx, old_base + pos + rec_hdr_size, kslice) catch break;

            // 仅搬迁：非删除 && 是该 key 的最新记录 && 不是本次正要覆盖/删除的 new_key
            if ((hdr.flags & flag_delete) == 0 and
                !std.mem.eql(u8, kslice, new_key) and
                self.isLatestAt(old_bank, self.write_pos, kslice, pos))
            {
                const vslice = val_buf[0..hdr.val_len];
                if (hdr.val_len > 0) {
                    self.backend.readFn(self.backend.ctx, old_base + pos + rec_hdr_size + hdr.key_len, vslice) catch break;
                }
                if (new_pos + rec_total > bank_size) return error.StorageFull;
                try self.writeRecordAt(new_bank, new_pos, 0, kslice, vslice);
                new_pos += rec_total;
            }
            pos += rec_total;
        }

        // 若新操作不是删除，写入新记录到备用 Bank
        if ((new_flags & flag_delete) == 0) {
            const needed = align4(rec_hdr_size + @as(u32, @intCast(new_key.len)) + @as(u32, @intCast(new_val.len)));
            if (new_pos + needed > bank_size) return error.StorageFull;
            try self.writeRecordAt(new_bank, new_pos, 0, new_key, new_val);
            new_pos += needed;
        }

        // 原子提交新 Bank Header（此步完成前断电仍自动回退到 old_bank）
        const next_gen = self.active_gen + 1;
        try self.writeBankHeader(new_bank, next_gen);

        self.active_bank = new_bank;
        self.active_gen = next_gen;
        self.write_pos = new_pos;

        // 清理旧 Bank（即使此处断电也无害，新 Bank 的 gen 更大）
        self.backend.eraseFn(self.backend.ctx, old_base, bank_size) catch {};
    }
};

// ======================== 全局单例接口 ========================

var g_store: Store = .{ .backend = default_backend };

pub fn init() !void {
    try g_store.mount();
    log.info("纯 Zig Flash KV 就绪: Bank {d}, gen={d}, 已用 {d}/{d} B", .{
        g_store.active_bank,
        g_store.active_gen,
        g_store.write_pos,
        bank_size,
    });
}

pub fn get(key: []const u8, dst: []u8) ?usize {
    return g_store.get(key, dst);
}

pub fn set(key: []const u8, val: []const u8) !void {
    try g_store.set(key, val);
}

pub fn delete(key: []const u8) !void {
    try g_store.delete(key);
}

pub fn deletePrefix(prefix: []const u8) void {
    g_store.deletePrefix(prefix);
}

pub fn eraseAll() !void {
    try g_store.eraseAll();
}

// ======================== 本机 NOR Flash 仿真测试 ========================

const SimFlash = struct {
    mem: [total_size]u8 = @splat(0xFF),

    fn backend(self: *SimFlash) FlashBackend {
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
        // 严格模拟 NOR Flash 物理特性：只能把 1 写成 0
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
    var store = try Store.initWithBackend(sim.backend());

    // 1. 基本读写与更新
    try store.set("wifi_ssid", "MyHome-2.4G");
    try store.set("wifi_pass", "secret123");
    try store.set("wifi_pass", "newpass456");

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("MyHome-2.4G", buf[0..store.get("wifi_ssid", &buf).?]);
    try std.testing.expectEqualStrings("newpass456", buf[0..store.get("wifi_pass", &buf).?]);

    // 2. 删除墓碑与前缀删除
    try store.set("wake_0", "tmpl0");
    try store.set("wake_1", "tmpl1");
    store.deletePrefix("wake_");
    try std.testing.expectEqual(@as(?usize, null), store.get("wake_0", &buf));
    try std.testing.expectEqual(@as(?usize, null), store.get("wake_1", &buf));

    // 3. 反复写入超过 12 KB，触发多次 A/B Bank 掉电安全 GC 压缩
    var payload: [128]u8 = undefined;
    for (0..140) |i| {
        @memset(&payload, @truncate(i));
        try store.set("counter", &payload);
    }
    try std.testing.expect(store.active_gen >= 2);

    // 4. 模拟写到一半突然断电（破坏尾部未提交记录，但不影响已提交数据）
    sim.mem[store.active_bank * bank_size + store.write_pos + 4] = 0x12;
    sim.mem[store.active_bank * bank_size + store.write_pos + 5] = 0x34;

    // 模拟冷重启重新挂载，应自动检测脏尾部并 GC 恢复到干净 Bank，且之后仍可正常写入
    var rebooted = try Store.initWithBackend(sim.backend());
    try std.testing.expectEqualStrings("MyHome-2.4G", buf[0..rebooted.get("wifi_ssid", &buf).?]);
    try std.testing.expectEqualStrings("newpass456", buf[0..rebooted.get("wifi_pass", &buf).?]);
    var out128: [128]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 128), rebooted.get("counter", &out128).?);
    try std.testing.expectEqual(@as(u8, 139), out128[0]);
    try rebooted.set("after_crash", "ok");
    try std.testing.expectEqualStrings("ok", buf[0..rebooted.get("after_crash", &buf).?]);
}
