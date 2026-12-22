//! 纯 Zig 桌宠程序化表情渲染引擎 (240x240 RGB565)
//! 参考乐鑫官方黑白极简工业美学：纯黑底 + 纯白圆润几何剪影 + 平滑变形过渡 (Lerp)

pub const width: u16 = 240;
pub const height: u16 = 240;

pub inline fn rgb565(r: u8, g: u8, b: u8) u16 {
    const raw: u16 = (@as(u16, r & 0xF8) << 8) | (@as(u16, g & 0xFC) << 3) | (@as(u16, b) >> 3);
    return @byteSwap(raw);
}

pub const Mood = enum {
    idle,
    happy,
    angry,
    shy,
    shocked,
    sleepy,
    thinking,
    listening,
    speaking,
};

pub const bg_color = rgb565(0, 0, 0);
pub const fg_white = rgb565(255, 255, 255);

const EyePose = struct {
    lx: f32 = 72,
    ly: f32 = 122,
    lw: f32 = 76,
    lh: f32 = 38,
    rx: f32 = 168,
    ry: f32 = 122,
    rw: f32 = 76,
    rh: f32 = 38,
    angry_cut: f32 = 0, // >0 时顶部向内斜切出楔形怒眼
};

pub const PetFace = struct {
    mood: Mood = .idle,
    frame: u32 = 0,
    pose: EyePose = .{},

    pub fn render(self: *PetFace, fb: []u16) void {
        const f = self.frame;
        self.frame +%= 1;

        @memset(fb, bg_color);

        // 1. 自然多帧眨眼曲线
        const bphase = f % 48;
        const blink_scale: f32 = switch (bphase) {
            42 => 0.60,
            43 => 0.22,
            44 => 0.12,
            45 => 0.30,
            46 => 0.72,
            else => 1.0,
        };

        var target = EyePose{};
        switch (self.mood) {
            .idle => {
                // 宽圆角纯白胶囊眼 + 偶尔轻轻左右看
                const g = f % 96;
                const gx: f32 = if (g >= 18 and g < 30) -8 else if (g >= 58 and g < 70) 8 else 0;
                target = .{
                    .lx = 72 + gx,
                    .ly = 122,
                    .lw = 76,
                    .lh = 38 * blink_scale,
                    .rx = 168 + gx,
                    .ry = 122,
                    .rw = 76,
                    .rh = 38 * blink_scale,
                };
            },
            .happy => {
                // 大笑：细弯笑眼位置
                const bob: f32 = if ((f % 8) < 4) -3 else 2;
                target = .{
                    .lx = 70,
                    .ly = 112 + bob,
                    .lw = 72,
                    .lh = 18,
                    .rx = 170,
                    .ry = 112 + bob,
                    .rw = 72,
                    .rh = 18,
                };
            },
            .angry => {
                // 生气：外高内低圆角楔形怒眼 + 气鼓鼓微抖
                const shake: f32 = if ((f % 4) < 2) -2 else 2;
                target = .{
                    .lx = 70 + shake,
                    .ly = 116,
                    .lw = 78,
                    .lh = 44,
                    .rx = 170 + shake,
                    .ry = 116,
                    .rw = 78,
                    .rh = 44,
                    .angry_cut = 22,
                };
            },
            .shy => {
                // 呆萌/害羞：紧挨在一起的超大纯白圆眼 + 轻轻摇晃
                const sway: f32 = if ((f % 12) < 6) -3 else 3;
                target = .{
                    .lx = 74 + sway,
                    .ly = 122,
                    .lw = 80,
                    .lh = 80 * blink_scale,
                    .rx = 166 + sway,
                    .ry = 122,
                    .rw = 80,
                    .rh = 80 * blink_scale,
                };
            },
            .shocked => {
                // 无语/惊讶：扁长水平圆角条眼
                target = .{
                    .lx = 70,
                    .ly = 114,
                    .lw = 78,
                    .lh = 18,
                    .rx = 170,
                    .ry = 114,
                    .rw = 78,
                    .rh = 18,
                };
            },
            .sleepy => {
                // 困倦：微闭下垂胶囊眼 + 呼吸起伏
                const breath: f32 = if ((f % 16) < 8) 0 else 4;
                target = .{
                    .lx = 72,
                    .ly = 126 + breath,
                    .lw = 68,
                    .lh = 10,
                    .rx = 168,
                    .ry = 126 + breath,
                    .rw = 68,
                    .rh = 10,
                };
            },
            .thinking => {
                // 思考：左扁右圆大小眼 + 向右轻移
                const drift: f32 = if ((f / 8) % 2 == 0) 6 else 11;
                target = .{
                    .lx = 70 + drift,
                    .ly = 120,
                    .lw = 70,
                    .lh = 24,
                    .rx = 166 + drift,
                    .ry = 112,
                    .rw = 68,
                    .rh = 68,
                };
            },
            .listening => {
                // 倾听：圆润专注大眼微微放大呼吸
                const pulse: f32 = if ((f % 10) < 5) 5 else 0;
                target = .{
                    .lx = 72,
                    .ly = 118,
                    .lw = 72 + pulse,
                    .lh = (62 + pulse) * blink_scale,
                    .rx = 168,
                    .ry = 118,
                    .rw = 72 + pulse,
                    .rh = (62 + pulse) * blink_scale,
                };
            },
            .speaking => {
                // 说话：胶囊眼轻快微弹
                const dh: f32 = switch (f % 6) {
                    0 => 0,
                    1 => 8,
                    2 => 14,
                    3 => 6,
                    4 => 10,
                    else => 2,
                };
                target = .{
                    .lx = 72,
                    .ly = 116 - dh * 0.25,
                    .lw = 76,
                    .lh = 38 + dh,
                    .rx = 168,
                    .ry = 116 - dh * 0.25,
                    .rw = 76,
                    .rh = 38 + dh,
                };
            },
        }

        // 平滑插值变形
        const alpha: f32 = if (blink_scale < 0.8 or self.mood == .speaking or self.mood == .angry) 0.55 else 0.35;
        self.pose.lx = lerp(self.pose.lx, target.lx, alpha);
        self.pose.ly = lerp(self.pose.ly, target.ly, alpha);
        self.pose.lw = lerp(self.pose.lw, target.lw, alpha);
        self.pose.lh = lerp(self.pose.lh, target.lh, alpha);
        self.pose.rx = lerp(self.pose.rx, target.rx, alpha);
        self.pose.ry = lerp(self.pose.ry, target.ry, alpha);
        self.pose.rw = lerp(self.pose.rw, target.rw, alpha);
        self.pose.rh = lerp(self.pose.rh, target.rh, alpha);
        self.pose.angry_cut = lerp(self.pose.angry_cut, target.angry_cut, 0.45);

        const lx: i32 = @intFromFloat(self.pose.lx);
        const ly: i32 = @intFromFloat(self.pose.ly);
        const lw: i32 = @intFromFloat(self.pose.lw);
        const lh: i32 = @intFromFloat(self.pose.lh);
        const rx: i32 = @intFromFloat(self.pose.rx);
        const ry: i32 = @intFromFloat(self.pose.ry);
        const rw: i32 = @intFromFloat(self.pose.rw);
        const rh: i32 = @intFromFloat(self.pose.rh);
        const cut: i32 = @intFromFloat(self.pose.angry_cut);

        // 2. 渲染纯白极简剪影
        if (self.mood == .happy) {
            // 笑眼 + 圆润 D 形大笑嘴
            drawLaughEye(fb, lx, ly, false);
            drawLaughEye(fb, rx, ry, true);
            const mh: i32 = if ((f % 8) < 4) 26 else 31;
            drawOpenSmile(fb, 120, ly + 26, 56, mh);
        } else {
            const lr: i32 = @divTrunc(@min(lw, lh), 2);
            const rr: i32 = @divTrunc(@min(rw, rh), 2);
            const lx0 = lx - @divTrunc(lw, 2);
            const ly0 = ly - @divTrunc(lh, 2);
            const rx0 = rx - @divTrunc(rw, 2);
            const ry0 = ry - @divTrunc(rh, 2);

            fillRoundedRect(fb, lx0, ly0, lw, lh, lr, fg_white);
            fillRoundedRect(fb, rx0, ry0, rw, rh, rr, fg_white);

            // 生气斜切楔形怒眼（参考官方 angry）
            if (cut > 2) {
                cutAngryWedge(fb, lx0, ly0, lw, cut, false);
                cutAngryWedge(fb, rx0, ry0, rw, cut, true);
            }

            // 精致极简小嘴（完全还原官方克制比例）
            switch (self.mood) {
                .idle => drawSmileArc(fb, 120, 160, 14, 5, 2),
                .shocked => {
                    // 参考官方 shocked：居中迷你半圆小嘴
                    fillRoundedRect(fb, 111, 152, 18, 16, 7, fg_white);
                    fillRoundedRect(fb, 108, 164, 24, 10, 0, bg_color);
                },
                .speaking => {
                    // 说话：圆润胶囊小嘴随节奏张合
                    const mh: i32 = switch (f % 6) {
                        0 => 10,
                        1 => 20,
                        2 => 26,
                        3 => 16,
                        4 => 22,
                        else => 12,
                    };
                    const mw: i32 = 34 + @divTrunc(mh, 2);
                    const mr: i32 = @divTrunc(@min(mw, mh), 2);
                    fillRoundedRect(fb, 120 - @divTrunc(mw, 2), 166 - @divTrunc(mh, 2), mw, mh, mr, fg_white);
                },
                .sleepy => {
                    const z_off: i32 = @intCast((f *% 2) % 24);
                    drawTinyZ(fb, 180, 74 - z_off, 14);
                    drawTinyZ(fb, 198, 54 - @divTrunc(z_off, 2), 10);
                },
                else => {},
            }
        }
    }
};

inline fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

/// 参考官方 angry：顶部向内斜切，形成外高内低的柔和楔形怒眼
fn cutAngryWedge(fb: []u16, x0: i32, y0: i32, w: i32, cut: i32, is_right: bool) void {
    var dy: i32 = 0;
    while (dy < cut) : (dy += 1) {
        const y = y0 + dy;
        if (y < 0 or y >= height) continue;
        const span = @divTrunc((cut - dy) * w, cut);
        var dx: i32 = 0;
        while (dx < span) : (dx += 1) {
            const x = if (is_right) (x0 + dx) else (x0 + w - 1 - dx);
            if (x >= 0 and x < width) {
                fb[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))] = bg_color;
            }
        }
    }
}

/// 参考官方 laugh：极简纤细弧线笑眼
fn drawLaughEye(fb: []u16, cx: i32, cy: i32, is_right: bool) void {
    const tilt: i32 = if (is_right) -6 else 6;
    fillCircle(fb, cx + tilt, cy + 28, 42, fg_white);
    fillCircle(fb, cx + tilt, cy + 36, 40, bg_color);
    fillRoundedRect(fb, cx - 44, cy + 8, 88, 66, 0, bg_color);
    // 裁掉左右多余尾部，保留优雅弯眉弧
    fillRoundedRect(fb, cx - 50, cy - 20, 14, 40, 0, bg_color);
    fillRoundedRect(fb, cx + 36, cy - 20, 14, 40, 0, bg_color);
}

/// 圆润 D 形大笑嘴：平直微圆上唇 + 饱满半椭圆下弧（无缝相切）
fn drawOpenSmile(fb: []u16, cx: i32, top_y: i32, w: i32, h: i32) void {
    if (w <= 4 or h <= 4) return;
    const a: i32 = @divTrunc(w, 2);
    const cr: i32 = @min(5, @divTrunc(h, 3));
    // 上唇圆角胶囊，避免嘴角尖锐
    fillRoundedRect(fb, cx - a, top_y, a * 2, cr * 2, cr, fg_white);
    // 下半部分饱满半椭圆，从 top_y + cr 处与上唇左右边缘无缝相切
    const cy: i32 = top_y + cr;
    const b: i32 = h - cr;
    if (b <= 0) return;
    const a2: i64 = @as(i64, a) * @as(i64, a);
    const b2: i64 = @as(i64, b) * @as(i64, b);
    const rhs: i64 = a2 * b2;
    var y: i32 = cy;
    while (y <= cy + b) : (y += 1) {
        if (y < 0 or y >= height) continue;
        const dy: i64 = y - cy;
        const dy2_a2: i64 = dy * dy * a2;
        var x: i32 = cx - a;
        while (x <= cx + a) : (x += 1) {
            if (x < 0 or x >= width) continue;
            const dx: i64 = x - cx;
            if (dx * dx * b2 + dy2_a2 <= rhs) {
                fb[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))] = fg_white;
            }
        }
    }
}

/// 柔和圆头小微笑：沿浅抛物线用实心圆笔刷描边，线宽均匀、嘴角圆润上扬
fn drawSmileArc(fb: []u16, cx: i32, top_y: i32, half_w: i32, depth: i32, radius: i32) void {
    if (half_w <= 0) return;
    const hw2 = half_w * half_w;
    var dx: i32 = -half_w;
    while (dx <= half_w) : (dx += 1) {
        const dy = depth - @divTrunc(depth * dx * dx + @divTrunc(hw2, 2), hw2);
        fillCircle(fb, cx + dx, top_y + dy, radius, fg_white);
    }
}

fn drawTinyZ(fb: []u16, x0: i32, y0: i32, size: i32) void {
    fillRoundedRect(fb, x0, y0, size, 3, 1, fg_white);
    fillRoundedRect(fb, x0, y0 + size - 3, size, 3, 1, fg_white);
    var i: i32 = 0;
    while (i < size) : (i += 1) {
        fillRoundedRect(fb, x0 + size - 3 - i, y0 + i, 3, 3, 1, fg_white);
    }
}

fn fillCircle(fb: []u16, cx: i32, cy: i32, r: i32, color: u16) void {
    if (r <= 0) return;
    const r2 = r * r;
    var y: i32 = cy - r;
    while (y <= cy + r) : (y += 1) {
        if (y < 0 or y >= height) continue;
        var x: i32 = cx - r;
        while (x <= cx + r) : (x += 1) {
            if (x < 0 or x >= width) continue;
            const dx = x - cx;
            const dy = y - cy;
            if (dx * dx + dy * dy <= r2) {
                fb[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))] = color;
            }
        }
    }
}

fn fillRoundedRect(fb: []u16, x0: i32, y0: i32, w: i32, h: i32, r: i32, color: u16) void {
    if (w <= 0 or h <= 0) return;
    const rr = @min(r, @divTrunc(@min(w, h), 2));
    const r2 = rr * rr;
    var y: i32 = y0;
    while (y < y0 + h) : (y += 1) {
        if (y < 0 or y >= height) continue;
        var x: i32 = x0;
        while (x < x0 + w) : (x += 1) {
            if (x < 0 or x >= width) continue;

            const dx = if (x < x0 + rr)
                (x0 + rr - x)
            else if (x >= x0 + w - rr)
                (x - (x0 + w - rr - 1))
            else
                0;
            const dy = if (y < y0 + rr)
                (y0 + rr - y)
            else if (y >= y0 + h - rr)
                (y - (y0 + h - rr - 1))
            else
                0;

            if (dx * dx + dy * dy <= r2) {
                fb[@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))] = color;
            }
        }
    }
}
