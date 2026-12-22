//! 纯 Zig 红外遥控收发模块 + 主流家电红外协议库
//! 完全基于自研裸机 RMT 驱动 (hal/rmt.zig)，零 esp_driver_rmt 依赖
//!
//! 内置协议:
//!   - 空调 (全状态帧): 格力 Gree / 美的 Midea(Coolix) / 海尔 Haier / 奥克斯 AUX / 小米 / 大金 Daikin
//!   - 电视 (NEC / Samsung): 小米 / 海信 / TCL / 创维 / 华为 / 索尼 / 三星 / LG
//!   - 风扇 (NEC): 美的 / 格力 / 艾美特 / 先锋 / 小米

const std = @import("std");
const board = @import("../board.zig");
const rmt = @import("../hal/rmt.zig");
const proto = @import("ir_proto.zig");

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

    pub fn sendAc(self: *const IrTransceiver, brand: AcBrand, raw_state: AcState) void {
        proto.sendAc(self, brand, raw_state);
    }

    pub fn sendPresetKey(self: *const IrTransceiver, kind: DeviceKind, brand_id: u8, key: PresetKey) void {
        proto.sendPresetKey(self, kind, brand_id, key);
    }
};

pub inline fn sym(d0: u15, d1: u15) Symbol {
    return .{ .duration0 = d0, .level0 = 1, .duration1 = d1, .level1 = 0 };
}

pub fn pushBytesLsb(buf: []Symbol, idx: *usize, bytes: []const u8, mark: u15, one_space: u15, zero_space: u15) void {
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

pub fn pushBytesMsb(buf: []Symbol, idx: *usize, bytes: []const u8, mark: u15, one_space: u15, zero_space: u15) void {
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
