//! 主流家电红外协议编码库 (空调 / 电视 / 风扇)

const std = @import("std");
const ir = @import("ir.zig");
const IrTransceiver = ir.IrTransceiver;
const Symbol = ir.Symbol;
const DeviceKind = ir.DeviceKind;
const AcBrand = ir.AcBrand;
const AcState = ir.AcState;
const TvBrand = ir.TvBrand;
const FanBrand = ir.FanBrand;
const PresetKey = ir.PresetKey;
const sym = ir.sym;
const pushBytesLsb = ir.pushBytesLsb;
const pushBytesMsb = ir.pushBytesMsb;

// ======================== 空调全状态红外协议发射 ========================

pub fn sendAc(self: *const IrTransceiver, brand: AcBrand, raw_state: AcState) void {
    var state = raw_state;
    state.temp = std.math.clamp(state.temp, 16, 30);
    switch (brand) {
        .gree => sendGreeAc(self, state),
        .midea, .xiaomi => sendMideaAc(self, state),
        .haier => sendHaierAc(self, state),
        .aux => sendAuxAc(self, state),
        .daikin => sendDaikinAc(self, state),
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
    const fan_bits: u8 = @backingInt(s.fan);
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
        .tv => sendTvKey(self, std.enums.fromInt(TvBrand, brand_id) orelse .xiaomi, key),
        .fan => sendFanKey(self, std.enums.fromInt(FanBrand, brand_id) orelse .midea, key),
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
