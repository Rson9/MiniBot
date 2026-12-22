//! 240x240 RGB565 屏幕底部 PIN 胶囊提示条（零字库依赖，5x7 矢量点阵）
//! 仅在 BLE 配网窗口（开机未配网 / 长按 BOOT 3 秒）显示，让物理旁观者一眼看到 6 位 Web PIN。

const std = @import("std");

pub const width: usize = 240;
pub const height: usize = 240;

inline fn rgb565(r: u8, g: u8, b: u8) u16 {
    const raw: u16 = (@as(u16, r & 0xF8) << 8) | (@as(u16, g & 0xFC) << 3) | (@as(u16, b) >> 3);
    return @byteSwap(raw);
}

const pill_bg = rgb565(22, 32, 46);
const pill_border = rgb565(56, 189, 248);
const label_fg = rgb565(148, 163, 184);
const digit_fg = rgb565(255, 255, 255);

/// 5x7 极简位图字模（每行低 5 bit，bit4 为最左列）
fn glyph5x7(ch: u8) [7]u5 {
    return switch (ch) {
        '0' => .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 },
        '3' => .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b00001, 0b10001, 0b01110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        'P', 'p' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'I', 'i' => .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'N', 'n' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        else => .{ 0, 0, 0, 0, 0, 0, 0 },
    };
}

fn drawChar(fb: []u16, ch: u8, x0: usize, y0: usize, scale: usize, color: u16) void {
    const rows = glyph5x7(ch);
    for (rows, 0..) |bits, ry| {
        for (0..5) |rx| {
            if ((bits & (@as(u5, 1) << @intCast(4 - rx))) == 0) continue;
            const py_base = y0 + ry * scale;
            const px_base = x0 + rx * scale;
            for (0..scale) |dy| {
                const py = py_base + dy;
                if (py >= height) continue;
                const row_off = py * width;
                for (0..scale) |dx| {
                    const px = px_base + dx;
                    if (px < width) fb[row_off + px] = color;
                }
            }
        }
    }
}

/// 在屏幕底部 (y=188..228) 叠加绘制 "PIN XXXXXX" 圆角胶囊条
pub fn drawPinBanner(fb: []u16, pin: []const u8) void {
    if (fb.len < width * height or pin.len == 0) return;

    // 1. 胶囊底框 (x=14..226, y=188..228)
    const bx0: usize = 14;
    const bx1: usize = 226;
    const by0: usize = 188;
    const by1: usize = 228;
    for (by0..by1) |y| {
        const row_off = y * width;
        const inset: usize = if (y == by0 or y + 1 == by1) 6 else if (y == by0 + 1 or y + 2 == by1) 3 else if (y == by0 + 2 or y + 3 == by1) 1 else 0;
        const lx = bx0 + inset;
        const rx = bx1 - inset;
        const is_tb = (y == by0 or y + 1 == by1);
        for (lx..rx) |x| {
            const is_edge = is_tb or x == lx or x + 1 == rx;
            fb[row_off + x] = if (is_edge) pill_border else pill_bg;
        }
    }

    // 2. 居中绘制 "PIN " + pin（最多显示 8 位，scale=3 时每字 15x21，间距 3px）
    const show_len = @min(pin.len, 8);
    const scale: usize = if (show_len <= 6) 3 else 2;
    const step: usize = 5 * scale + scale;
    const total_chars: usize = 4 + show_len;
    const text_w: usize = total_chars * step - scale;
    const start_x: usize = if (width > text_w) (width - text_w) / 2 else 18;
    const start_y: usize = by0 + (by1 - by0 - 7 * scale) / 2;

    const prefix = "PIN ";
    for (prefix, 0..) |ch, i| {
        drawChar(fb, ch, start_x + i * step, start_y, scale, label_fg);
    }
    for (pin[0..show_len], 0..) |ch, i| {
        drawChar(fb, ch, start_x + (4 + i) * step, start_y, scale, digit_fg);
    }
}

test "pin_overlay: renders centered PIN banner inside 240x240 framebuffer" {
    var fb: [width * height]u16 = @splat(0);
    drawPinBanner(&fb, "482913");

    var lit_digits: usize = 0;
    var lit_bg: usize = 0;
    for (188..228) |y| {
        for (14..226) |x| {
            const px = fb[y * width + x];
            if (px == digit_fg) lit_digits += 1;
            if (px == pill_bg) lit_bg += 1;
        }
    }
    try std.testing.expect(lit_digits > 400);
    try std.testing.expect(lit_bg > 2000);
    // 确保不破坏眼睛区域 (y < 180)
    for (0..180 * width) |i| try std.testing.expectEqual(@as(u16, 0), fb[i]);
}
