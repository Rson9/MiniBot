//! 纯 Zig 红外遥控收发模块 + 主流家电红外协议库
//! 完全基于自研裸机 RMT 驱动 (hal/rmt.zig)，零 esp_driver_rmt 依赖
//!
//! 内置协议:
//!   - 空调 (全状态帧): 格力 Gree / 美的 Midea(Coolix) / 海尔 Haier / 奥克斯 AUX / 小米 / 大金 Daikin
//!   - 电视 (NEC / Samsung): 小米 / 海信 / TCL / 创维 / 华为 / 索尼 / 三星 / LG
//!   - 风扇 (NEC): 美的 / 格力 / 艾美特 / 先锋 / 小米

const std = @import("std");
const board = @import("board.zig");
const rmt = @import("hal/rmt.zig");

pub const Symbol = rmt.Symbol;

pub const NecFrame = struct {
    address: u8,
    command: u8,
};

pub const DeviceKind = enum(u8) {
    ac = 0,
    tv = 1,
    fan = 2,
};

pub const AcMode = enum(u8) {
    cool = 0,
    heat = 1,
    auto = 2,
    dry = 3,
    fan = 4,
};

pub const AcFan = enum(u8) {
    auto = 0,
    low = 1,
    mid = 2,
    high = 3,
};

pub const AcBrand = enum(u8) {
    gree = 0, // 格力 (YBOF/YAW1F)
    midea = 1, // 美的 / 华凌 (Coolix)
    haier = 2, // 海尔 / 统帅
    xiaomi = 3, // 小米 / 米家
    aux = 4, // 奥克斯
    daikin = 5, // 大金
};

pub const TvBrand = enum(u8) {
    xiaomi = 0,
    hisense = 1,
    tcl = 2,
    skyworth = 3,
    huawei = 4,
    samsung = 5,
    sony = 6,
    lg = 7,
};

pub const FanBrand = enum(u8) {
    midea = 0,
    gree = 1,
    airmate = 2,
    singfun = 3,
    xiaomi = 4,
};

pub const AcState = struct {
    power: bool = false,
    mode: AcMode = .cool,
    temp: u8 = 26, // 16..30
    fan: AcFan = .auto,
    swing: bool = false,
};

pub const PresetKey = enum(u8) {
    power = 0,
    vol_up = 1,
    vol_down = 2,
    ch_up = 3,
    ch_down = 4,
    mute = 5,
    home = 6,
    back = 7,
    speed = 8,
    swing = 9,
    timer = 10,
    mode = 11,
};

pub const IrTransceiver = struct {
    tx: rmt.RmtTx,
    rx: rmt.RmtRx,

    pub fn init() IrTransceiver {
        const tx = rmt.RmtTx.init(@intCast(board.ir.pin_tx), board.ir.carrier_hz);
        const rx = rmt.RmtRx.init(@intCast(board.ir.pin_rx));
        return .{ .tx = tx, .rx = rx };
    }

    /// 非阻塞读取遥控器发来的原始波形
    pub fn pollReceive(self: *const IrTransceiver, out: []Symbol) ?usize {
        return self.rx.poll(out);
    }

    /// 纯 Zig 解码标准 NEC 32-bit 红外帧 (VS1838B 低电平有效)
    pub fn decodeNec(symbols: []const Symbol) ?NecFrame {
        if (symbols.len < 33) return null;
        if (!inRange(symbols[0].duration0, 7500, 10500)) return null;
        if (!inRange(symbols[0].duration1, 3500, 5500)) return null;

        var bytes = [4]u8{ 0, 0, 0, 0 };
        for (0..4) |b| {
            for (0..8) |bit| {
                const s = symbols[1 + b * 8 + bit];
                if (!inRange(s.duration0, 300, 850)) return null;
                if (inRange(s.duration1, 1200, 2200)) {
                    bytes[b] |= @as(u8, 1) << @intCast(bit);
                } else if (!inRange(s.duration1, 300, 850)) {
                    return null;
                }
            }
        }
        if ((bytes[2] ^ bytes[3]) != 0xFF) return null;
        return .{ .address = bytes[0], .command = bytes[2] };
    }

    /// 纯 Zig 编码并发送标准 NEC 32-bit 红外信号
    pub fn sendNec(self: *const IrTransceiver, frame: NecFrame) void {
        self.sendNecExt(frame.address, ~frame.address, frame.command, ~frame.command);
    }

    /// 发送 4 字节扩展 NEC 帧 (适配海信/TCL/小米等 16-bit 地址电视)
    pub fn sendNecExt(self: *const IrTransceiver, b0: u8, b1: u8, b2: u8, b3: u8) void {
        var buf: [40]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(9000, 4500);
        idx += 1;
        const bytes = [4]u8{ b0, b1, b2, b3 };
        pushBytesLsb(&buf, &idx, &bytes, 560, 1690, 560);
        buf[idx] = sym(560, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    /// 发送三星 Samsung 32-bit 协议 (4500+4500 引导码)
    pub fn sendSamsung32(self: *const IrTransceiver, addr: u8, cmd: u8) void {
        var buf: [40]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(4500, 4500);
        idx += 1;
        const bytes = [4]u8{ addr, addr, cmd, ~cmd };
        pushBytesLsb(&buf, &idx, &bytes, 560, 1690, 560);
        buf[idx] = sym(560, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    /// 发送任意原始微秒级波形
    pub fn sendRawSymbols(self: *const IrTransceiver, symbols: []const Symbol) void {
        self.tx.transmit(symbols);
    }

    // ======================== 空调全状态红外协议发射 ========================

    pub fn sendAc(self: *const IrTransceiver, brand: AcBrand, raw_state: AcState) void {
        var state = raw_state;
        state.temp = std.math.clamp(state.temp, 16, 30);
        switch (brand) {
            .gree => self.sendGreeAc(state),
            .midea, .xiaomi => self.sendMideaAc(state),
            .haier => self.sendHaierAc(state),
            .aux => self.sendAuxAc(state),
            .daikin => self.sendDaikinAc(state),
        }
    }

    /// 格力 Gree (YAW1F / YBOF 通用 67-bit 协议)
    fn sendGreeAc(self: *const IrTransceiver, s: AcState) void {
        const mode_bits: u8 = switch (s.mode) {
            .auto => 0,
            .cool => 1,
            .dry => 2,
            .fan => 3,
            .heat => 4,
        };
        const fan_bits: u8 = @intFromEnum(s.fan);
        var b = [8]u8{ 0, 0, 0x20, 0x50, 0, 0, 0, 0 };
        b[0] = mode_bits | (@as(u8, if (s.power) 1 else 0) << 3) | (fan_bits << 4) | (@as(u8, if (s.swing) 1 else 0) << 6);
        b[1] = @intCast(s.temp - 16);
        b[4] = if (s.swing) 0x01 else 0x00;

        // 格力标准 4-bit 校验和 (放在 b[7] 高 4 位)
        const csum: u8 = ((b[0] & 0x0F) +% (b[1] & 0x0F) +% (b[2] & 0x0F) +% (b[3] & 0x0F) +%
            (b[4] >> 4) +% (b[5] >> 4) +% (b[6] >> 4) +% (b[7] & 0x0F) +% 10) & 0x0F;
        b[7] = (csum << 4) | (b[7] & 0x0F);

        var buf: [96]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(9000, 4500);
        idx += 1;
        pushBytesLsb(&buf, &idx, b[0..4], 620, 1660, 540);
        // 格力固定 3-bit 连接码 (0, 1, 0) + 20ms 帧间停顿
        buf[idx] = sym(620, 540);
        idx += 1;
        buf[idx] = sym(620, 1660);
        idx += 1;
        buf[idx] = sym(620, 540);
        idx += 1;
        buf[idx] = sym(620, 20000);
        idx += 1;
        pushBytesLsb(&buf, &idx, b[4..8], 620, 1660, 540);
        buf[idx] = sym(620, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    /// 美的 Midea / 华凌 / 米家通用 Coolix 24-bit×2 协议
    fn sendMideaAc(self: *const IrTransceiver, s: AcState) void {
        const b0: u8 = 0xB2;
        var b1: u8 = 0x7B;
        var b2: u8 = 0xE0;

        if (s.power) {
            const fan_nibble: u8 = switch (s.fan) {
                .auto => 0x05,
                .low => 0x04,
                .mid => 0x02,
                .high => 0x01,
            };
            b1 = (fan_nibble << 5) | 0x1F;
            const temp_map = [_]u8{ 0x0, 0x0, 0x1, 0x3, 0x2, 0x6, 0x7, 0x5, 0x4, 0xC, 0xD, 0x9, 0x8, 0xA, 0xB };
            const t_idx = std.math.clamp(s.temp, 16, 30) - 16;
            const mode_bits: u8 = switch (s.mode) {
                .cool => 0x0,
                .dry => 0x1,
                .auto => 0x2,
                .heat => 0x3,
                .fan => 0x1,
            };
            b2 = (temp_map[t_idx] << 4) | (mode_bits << 2);
        }

        const frame = [6]u8{ b0, ~b0, b1, ~b1, b2, ~b2 };
        var buf: [120]Symbol = undefined;
        var idx: usize = 0;

        // Coolix 规范：连续发送两帧（间隔 5200us）
        for (0..2) |rep| {
            buf[idx] = sym(4500, 4500);
            idx += 1;
            pushBytesMsb(&buf, &idx, &frame, 560, 1680, 560);
            buf[idx] = sym(560, if (rep == 0) 5200 else 0);
            idx += 1;
        }
        self.tx.transmit(buf[0..idx]);
    }

    /// 海尔 Haier (YR-W02 13 字节协议)
    fn sendHaierAc(self: *const IrTransceiver, s: AcState) void {
        var b = [_]u8{ 0xA6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        b[1] = (@as(u8, s.temp - 16) << 4) | (if (s.swing) @as(u8, 0x0C) else 0x00);
        b[4] = if (s.power) 0x40 else 0x00;
        b[5] = switch (s.fan) {
            .auto => 0xA0,
            .low => 0x60,
            .mid => 0x40,
            .high => 0x20,
        };
        b[7] = switch (s.mode) {
            .auto => 0x00,
            .cool => 0x20,
            .dry => 0x40,
            .heat => 0x80,
            .fan => 0xC0,
        };
        var sum: u8 = 0;
        for (b[0..12]) |v| sum +%= v;
        b[12] = sum;

        var buf: [120]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(3000, 3000);
        idx += 1;
        buf[idx] = sym(3000, 4300);
        idx += 1;
        pushBytesMsb(&buf, &idx, &b, 520, 1650, 650);
        buf[idx] = sym(520, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    /// 奥克斯 AUX (13 字节标准协议)
    fn sendAuxAc(self: *const IrTransceiver, s: AcState) void {
        var b = [_]u8{ 0xC3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        b[1] = (@as(u8, s.temp - 8) << 3) | (if (s.swing) @as(u8, 0x00) else 0x07);
        b[4] = switch (s.fan) {
            .auto => 0xA0,
            .low => 0x60,
            .mid => 0x40,
            .high => 0x20,
        };
        b[6] = switch (s.mode) {
            .auto => 0x00,
            .cool => 0x20,
            .dry => 0x40,
            .fan => 0x60,
            .heat => 0x80,
        };
        b[9] = if (s.power) 0x20 else 0x00;
        var sum: u8 = 0;
        for (b[0..12]) |v| sum +%= v;
        b[12] = sum;

        var buf: [120]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(9000, 4500);
        idx += 1;
        pushBytesLsb(&buf, &idx, &b, 560, 1680, 560);
        buf[idx] = sym(560, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    /// 大金 Daikin (经典 19 字节控制帧)
    fn sendDaikinAc(self: *const IrTransceiver, s: AcState) void {
        var b = [_]u8{
            0x11, 0xDA, 0x27, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00,
            0xC1, 0x80, 0x00, 0x00,
        };
        const mode_bits: u8 = switch (s.mode) {
            .auto => 0x00,
            .dry => 0x20,
            .cool => 0x30,
            .heat => 0x40,
            .fan => 0x60,
        };
        b[5] = mode_bits | 0x08 | (if (s.power) @as(u8, 0x01) else 0x00);
        b[6] = s.temp * 2;
        const fan_bits: u8 = switch (s.fan) {
            .auto => 0xA0,
            .low => 0x30,
            .mid => 0x50,
            .high => 0x70,
        };
        b[8] = fan_bits | (if (s.swing) @as(u8, 0x0F) else 0x00);

        var sum: u8 = 0;
        for (b[0..18]) |v| sum +%= v;
        b[18] = sum;

        var buf: [165]Symbol = undefined;
        var idx: usize = 0;
        buf[idx] = sym(3650, 1620);
        idx += 1;
        pushBytesLsb(&buf, &idx, &b, 430, 1300, 430);
        buf[idx] = sym(430, 0);
        idx += 1;
        self.tx.transmit(buf[0..idx]);
    }

    // ======================== 电视 / 风扇品牌按键码库 ========================

    pub fn sendPresetKey(self: *const IrTransceiver, kind: DeviceKind, brand_id: u8, key: PresetKey) void {
        switch (kind) {
            .ac => {},
            .tv => self.sendTvKey(std.enums.fromInt(TvBrand, brand_id) orelse .xiaomi, key),
            .fan => self.sendFanKey(std.enums.fromInt(FanBrand, brand_id) orelse .midea, key),
        }
    }

    fn sendTvKey(self: *const IrTransceiver, brand: TvBrand, key: PresetKey) void {
        if (brand == .samsung) {
            const cmd: u8 = switch (key) {
                .power => 0x02,
                .vol_up => 0x07,
                .vol_down => 0x0B,
                .ch_up => 0x12,
                .ch_down => 0x10,
                .mute => 0x0F,
                .home => 0x79,
                .back => 0x58,
                else => 0x02,
            };
            self.sendSamsung32(0x07, cmd);
            return;
        }
        // 国内主流电视与 LG 均采用标准/扩展 NEC
        const addr: u8 = switch (brand) {
            .xiaomi => 0x04,
            .hisense => 0x00,
            .tcl => 0x0E,
            .skyworth => 0x0E,
            .huawei => 0x04,
            .sony => 0x01,
            .lg => 0x04,
            .samsung => 0x07,
        };
        const cmd: u8 = switch (brand) {
            .xiaomi, .huawei => switch (key) {
                .power => 0x08,
                .vol_up => 0x02,
                .vol_down => 0x03,
                .ch_up => 0x00,
                .ch_down => 0x01,
                .mute => 0x09,
                .home => 0x43,
                .back => 0x28,
                else => 0x08,
            },
            .hisense => switch (key) {
                .power => 0x0D,
                .vol_up => 0x44,
                .vol_down => 0x43,
                .ch_up => 0x48,
                .ch_down => 0x49,
                .mute => 0x0E,
                .home => 0x14,
                .back => 0x48,
                else => 0x0D,
            },
            .tcl => switch (key) {
                .power => 0xD5,
                .vol_up => 0xD0,
                .vol_down => 0xD1,
                .ch_up => 0xD2,
                .ch_down => 0xD3,
                .mute => 0xC0,
                .home => 0xF7,
                .back => 0xF9,
                else => 0xD5,
            },
            .skyworth => switch (key) {
                .power => 0x0C,
                .vol_up => 0x10,
                .vol_down => 0x11,
                .ch_up => 0x20,
                .ch_down => 0x21,
                .mute => 0x0D,
                .home => 0x4E,
                .back => 0x49,
                else => 0x0C,
            },
            .lg => switch (key) {
                .power => 0x08,
                .vol_up => 0x02,
                .vol_down => 0x03,
                .ch_up => 0x00,
                .ch_down => 0x01,
                .mute => 0x09,
                .home => 0x7C,
                .back => 0x28,
                else => 0x08,
            },
            .sony, .samsung => switch (key) {
                .power => 0x15,
                .vol_up => 0x12,
                .vol_down => 0x13,
                .ch_up => 0x10,
                .ch_down => 0x11,
                .mute => 0x14,
                .home => 0x60,
                .back => 0x62,
                else => 0x15,
            },
        };
        self.sendNec(.{ .address = addr, .command = cmd });
    }

    fn sendFanKey(self: *const IrTransceiver, brand: FanBrand, key: PresetKey) void {
        const addr: u8 = switch (brand) {
            .midea => 0x80,
            .gree => 0x00,
            .airmate => 0x00,
            .singfun => 0x01,
            .xiaomi => 0x04,
        };
        const cmd: u8 = switch (brand) {
            .midea => switch (key) {
                .power => 0x01,
                .speed => 0x02,
                .swing => 0x04,
                .timer => 0x08,
                .mode => 0x10,
                else => 0x01,
            },
            .gree => switch (key) {
                .power => 0x45,
                .speed => 0x46,
                .swing => 0x47,
                .timer => 0x44,
                .mode => 0x40,
                else => 0x45,
            },
            .airmate => switch (key) {
                .power => 0x12,
                .speed => 0x1A,
                .swing => 0x1E,
                .timer => 0x01,
                .mode => 0x02,
                else => 0x12,
            },
            .singfun => switch (key) {
                .power => 0x0C,
                .speed => 0x18,
                .swing => 0x5E,
                .timer => 0x08,
                .mode => 0x1C,
                else => 0x0C,
            },
            .xiaomi => switch (key) {
                .power => 0x08,
                .speed => 0x02,
                .swing => 0x03,
                .timer => 0x04,
                .mode => 0x05,
                else => 0x08,
            },
        };
        self.sendNec(.{ .address = addr, .command = cmd });
    }
};

inline fn sym(d0: u15, d1: u15) Symbol {
    return .{ .duration0 = d0, .level0 = 1, .duration1 = d1, .level1 = 0 };
}

fn pushBytesLsb(buf: []Symbol, idx: *usize, bytes: []const u8, mark: u15, one_space: u15, zero_space: u15) void {
    for (bytes) |byte| {
        var bit: u3 = 0;
        while (true) : (bit += 1) {
            const is_one = ((byte >> bit) & 1) == 1;
            buf[idx.*] = sym(mark, if (is_one) one_space else zero_space);
            idx.* += 1;
            if (bit == 7) break;
        }
    }
}

fn pushBytesMsb(buf: []Symbol, idx: *usize, bytes: []const u8, mark: u15, one_space: u15, zero_space: u15) void {
    for (bytes) |byte| {
        var bit: u3 = 7;
        while (true) {
            const is_one = ((byte >> bit) & 1) == 1;
            buf[idx.*] = sym(mark, if (is_one) one_space else zero_space);
            idx.* += 1;
            if (bit == 0) break;
            bit -= 1;
        }
    }
}

inline fn inRange(val: u15, min: u15, max: u15) bool {
    return val >= min and val <= max;
}
