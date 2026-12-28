//! ESP32-S3 纯 Zig 裸机 GPIO 驱动 (零依赖，直接操作硅片 MMIO 寄存器)
//! 参考: ESP32-S3 Technical Reference Manual (GPIO @ 0x6000_4000, IO_MUX @ 0x6000_9000)

const chip = @import("chip.zig").active;

const gpio_base: usize = chip.gpio_base;
const io_mux_base: usize = chip.io_mux_base;
const sig_gpio_out_idx: u32 = chip.sig_gpio_out_idx;

const reg_out_w1ts: *volatile u32 = @ptrFromInt(gpio_base + 0x08);
const reg_out_w1tc: *volatile u32 = @ptrFromInt(gpio_base + 0x0C);
const reg_out1_w1ts: *volatile u32 = @ptrFromInt(gpio_base + 0x14);
const reg_out1_w1tc: *volatile u32 = @ptrFromInt(gpio_base + 0x18);

const reg_enable_w1ts: *volatile u32 = @ptrFromInt(gpio_base + 0x24);
const reg_enable_w1tc: *volatile u32 = @ptrFromInt(gpio_base + 0x28);
const reg_enable1_w1ts: *volatile u32 = @ptrFromInt(gpio_base + 0x30);
const reg_enable1_w1tc: *volatile u32 = @ptrFromInt(gpio_base + 0x34);

const reg_in: *volatile u32 = @ptrFromInt(gpio_base + 0x3C);
const reg_in1: *volatile u32 = @ptrFromInt(gpio_base + 0x40);

/// ESP32-S3 IO_MUX_GPIO_n 寄存器位域布局
const IoMuxReg = packed struct(u32) {
    mcu_oe: u1 = 0,
    slp_sel: u1 = 0,
    mcu_wpd: u1 = 0,
    mcu_wpu: u1 = 0,
    mcu_ie: u1 = 0,
    mcu_drv: u2 = 0,
    fun_wpd: u1 = 0,
    fun_wpu: u1 = 0,
    fun_ie: u1 = 0,
    fun_drv: u2 = 2, // 默认 20mA 驱动能力
    mcu_sel: u3 = 1, // Function 1 = GPIO
    filter_en: u1 = 0,
    _reserved: u16 = 0,
};

pub const Pull = enum {
    none,
    up,
    down,
};

pub const Pin = struct {
    num: u6,

    /// 将引脚配置为纯 GPIO 推挽输出
    pub fn initOutput(num: u6) Pin {
        return routeOutputSignal(num, sig_gpio_out_idx);
    }

    /// 通过 ESP32-S3 GPIO Matrix 将任意外设输出信号（SPI2 / RMT / I2S 等）路由到指定引脚
    pub fn routeOutputSignal(num: u6, signal_idx: u32) Pin {
        const pin = Pin{ .num = num };
        pin.ioMux().* = .{
            .fun_ie = 0,
            .fun_drv = 2,
            .mcu_sel = 1,
        };
        pin.funcOutSel().* = signal_idx;
        if (num < 32 or !chip.has_gpio_high_bank) {
            reg_enable_w1ts.* = @as(u32, 1) << @intCast(num & 31);
        } else {
            reg_enable1_w1ts.* = @as(u32, 1) << @intCast(num - 32);
        }
        return pin;
    }

    /// 将引脚配置为纯 GPIO 输入（支持内部上拉/下拉）
    pub fn initInput(num: u6, pull: Pull) Pin {
        const pin = Pin{ .num = num };
        if (num < 32 or !chip.has_gpio_high_bank) {
            reg_enable_w1tc.* = @as(u32, 1) << @intCast(num & 31);
        } else {
            reg_enable1_w1tc.* = @as(u32, 1) << @intCast(num - 32);
        }
        pin.ioMux().* = .{
            .fun_ie = 1,
            .fun_wpu = if (pull == .up) 1 else 0,
            .fun_wpd = if (pull == .down) 1 else 0,
            .mcu_sel = 1,
        };
        return pin;
    }

    /// 通过 ESP32-S3 GPIO Matrix 将指定引脚路由到外设输入信号（如 RMT_SIG_IN0）
    pub fn routeInputSignal(num: u6, signal_idx: u32, pull: Pull) Pin {
        const pin = initInput(num, pull);
        const reg_in_sel: *volatile u32 = @ptrFromInt(gpio_base + 0x154 + @as(usize, signal_idx) * 4);
        // bit 7 = SIG_IN_SEL (1 = 走 GPIO Matrix), bits 5:0 = GPIO 编号
        reg_in_sel.* = (1 << 7) | @as(u32, num);
        return pin;
    }

    /// 单指令原子置高电平
    pub inline fn setHigh(self: Pin) void {
        if (self.num < 32 or !chip.has_gpio_high_bank) {
            reg_out_w1ts.* = @as(u32, 1) << @intCast(self.num & 31);
        } else {
            reg_out1_w1ts.* = @as(u32, 1) << @intCast(self.num - 32);
        }
    }

    /// 单指令原子置低电平
    pub inline fn setLow(self: Pin) void {
        if (self.num < 32 or !chip.has_gpio_high_bank) {
            reg_out_w1tc.* = @as(u32, 1) << @intCast(self.num & 31);
        } else {
            reg_out1_w1tc.* = @as(u32, 1) << @intCast(self.num - 32);
        }
    }

    pub inline fn write(self: Pin, high: bool) void {
        if (high) self.setHigh() else self.setLow();
    }

    /// 单指令读取引脚电平
    pub inline fn read(self: Pin) bool {
        if (self.num < 32 or !chip.has_gpio_high_bank) {
            return ((reg_in.* >> @intCast(self.num & 31)) & 1) != 0;
        } else {
            return ((reg_in1.* >> @intCast(self.num - 32)) & 1) != 0;
        }
    }

    inline fn ioMux(self: Pin) *volatile IoMuxReg {
        return @ptrFromInt(io_mux_base + 0x04 + @as(usize, self.num) * 4);
    }

    inline fn funcOutSel(self: Pin) *volatile u32 {
        return @ptrFromInt(gpio_base + 0x554 + @as(usize, self.num) * 4);
    }
};
