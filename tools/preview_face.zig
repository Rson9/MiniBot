//! 本机纯 Zig 动态 GIF 预览生成器 (纯黑 + 纯白极简风格，零外部依赖)

const std = @import("std");
const pet_face = @import("pet_face");

const W: u16 = pet_face.width;
const H: u16 = pet_face.height;

const palette = [4][3]u8{
    .{ 0, 0, 0 }, // 0: 纯黑底
    .{ 255, 255, 255 }, // 1: 纯白剪影
    .{ 0, 0, 0 },
    .{ 0, 0, 0 },
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var gif: std.ArrayList(u8) = .empty;

    // GIF89a Header (240x240, 4-color GCT)
    try gif.appendSlice(allocator, "GIF89a");
    try appendU16(&gif, allocator, W);
    try appendU16(&gif, allocator, H);
    try gif.append(allocator, 0x80 | (1 << 4) | 1); // GCT flag=1, 4 colors
    try gif.append(allocator, 0);
    try gif.append(allocator, 0);

    for (palette) |c| try gif.appendSlice(allocator, &c);

    // NETSCAPE2.0 无限循环
    try gif.appendSlice(allocator, &.{
        0x21, 0xFF, 0x0B,
        'N',  'E',  'T',  'S', 'C', 'A', 'P', 'E', '2', '.', '0',
        0x03, 0x01, 0x00, 0x00, 0x00,
    });

    const fb = try allocator.alloc(u16, @as(usize, W) * @as(usize, H));
    const idx_buf = try allocator.alloc(u8, @as(usize, W) * @as(usize, H));

    var face = pet_face.PetFace{ .mood = .idle, .frame = 36 };
    const sequence = [_]struct { mood: pet_face.Mood, count: usize }{
        .{ .mood = .idle, .count = 20 }, // 微笑胶囊眼 + 眨眼
        .{ .mood = .happy, .count = 16 }, // 弯眉大笑 + 豆豆嘴
        .{ .mood = .angry, .count = 16 }, // 楔形怒眼
        .{ .mood = .shy, .count = 16 }, // 超大纯白圆眼
        .{ .mood = .shocked, .count = 16 }, // 扁眼 + 迷你半圆嘴
        .{ .mood = .speaking, .count = 16 }, // 说话律动
        .{ .mood = .sleepy, .count = 18 }, // 闭眼睡觉 + 飘动 z
        .{ .mood = .thinking, .count = 16 }, // 大小眼思考
    };

    var total_frames: usize = 0;
    for (sequence) |seg| {
        face.mood = seg.mood;
        for (0..seg.count) |_| {
            face.render(fb);
            for (fb, 0..) |px, i| idx_buf[i] = if (px == pet_face.bg_color) 0 else 1;
            try writeGifFrame(&gif, allocator, idx_buf, 6);
            total_frames += 1;
        }
    }

    try gif.append(allocator, 0x3B);

    try cwd.createDirPath(io, "zig-out");
    try cwd.writeFile(io, .{ .sub_path = "zig-out/pet_preview.gif", .data = gif.items });
    std.debug.print("==> 已生成黑白极简风 GIF: zig-out/pet_preview.gif ({d} 帧, {d} KB)\n", .{
        total_frames,
        gif.items.len / 1024,
    });
}

fn writeGifFrame(out: *std.ArrayList(u8), allocator: std.mem.Allocator, pixels: []const u8, delay_cs: u16) !void {
    try out.appendSlice(allocator, &.{ 0x21, 0xF9, 0x04, 0x00 });
    try appendU16(out, allocator, delay_cs);
    try out.appendSlice(allocator, &.{ 0x00, 0x00 });

    try out.append(allocator, 0x2C);
    try appendU16(out, allocator, 0);
    try appendU16(out, allocator, 0);
    try appendU16(out, allocator, W);
    try appendU16(out, allocator, H);
    try out.append(allocator, 0x00);

    // min_code_size = 2 (4 色), clear = 4, eoi = 5, 3-bit 固定字宽
    const min_code_size: u8 = 2;
    try out.append(allocator, min_code_size);

    var bit_buf: u32 = 0;
    var bit_cnt: u5 = 0;
    var sub_block: [255]u8 = undefined;
    var sub_len: usize = 0;

    const emitCode = struct {
        fn call(
            o: *std.ArrayList(u8),
            alloc: std.mem.Allocator,
            code: u16,
            bb: *u32,
            bc: *u5,
            sb: *[255]u8,
            sl: *usize,
        ) !void {
            bb.* |= @as(u32, code) << bc.*;
            bc.* += 3;
            while (bc.* >= 8) {
                sb[sl.*] = @truncate(bb.* & 0xFF);
                sl.* += 1;
                bb.* >>= 8;
                bc.* -= 8;
                if (sl.* == 255) {
                    try o.append(alloc, 255);
                    try o.appendSlice(alloc, sb[0..255]);
                    sl.* = 0;
                }
            }
        }
    }.call;

    const clear_code: u16 = 4;
    const eoi_code: u16 = 5;

    try emitCode(out, allocator, clear_code, &bit_buf, &bit_cnt, &sub_block, &sub_len);
    var since_clear: usize = 0;
    for (pixels) |px| {
        try emitCode(out, allocator, px, &bit_buf, &bit_cnt, &sub_block, &sub_len);
        since_clear += 1;
        // 3-bit 字典最多 8 项 (0..3 像素, 4 clear, 5 eoi, 6..7 字典)，每 2 像素发一次 clear 永不溢位
        if (since_clear == 2) {
            try emitCode(out, allocator, clear_code, &bit_buf, &bit_cnt, &sub_block, &sub_len);
            since_clear = 0;
        }
    }
    try emitCode(out, allocator, eoi_code, &bit_buf, &bit_cnt, &sub_block, &sub_len);

    if (bit_cnt > 0) {
        sub_block[sub_len] = @truncate(bit_buf & 0xFF);
        sub_len += 1;
    }
    if (sub_len > 0) {
        try out.append(allocator, @intCast(sub_len));
        try out.appendSlice(allocator, sub_block[0..sub_len]);
    }
    try out.append(allocator, 0x00);
}

fn appendU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    try out.append(allocator, @truncate(v & 0xFF));
    try out.append(allocator, @truncate(v >> 8));
}
