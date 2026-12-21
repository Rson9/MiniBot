//! ESP32-S3 纯 Zig 裸机 RMT 红外发射驱动 (RMT @ 0x6001_6000, RAM @ 0x6001_6800)
//! 零 ESP-IDF 依赖：直接配置 38kHz 硬件载波与 RMT 专用硬件内存

const gpio = @import("gpio.zig");

const system_base: usize = 0x600C_0000;
const reg_perip_clk_en0: *volatile u32 = @ptrFromInt(system_base + 0x18);
const reg_perip_rst_en0: *volatile u32 = @ptrFromInt(system_base + 0x20);
const bit_rmt_clk: u32 = 1 << 9;

const rmt_base: usize = 0x6001_6000;
const reg_ch0_conf0: *volatile u32 = @ptrFromInt(rmt_base + 0x20);
const reg_ch4_conf0: *volatile u32 = @ptrFromInt(rmt_base + 0x30);
const reg_ch4_conf1: *volatile u32 = @ptrFromInt(rmt_base + 0x34);
const reg_ch4_status: *volatile u32 = @ptrFromInt(rmt_base + 0x60);
const reg_int_raw: *volatile u32 = @ptrFromInt(rmt_base + 0x70);
const reg_int_clr: *volatile u32 = @ptrFromInt(rmt_base + 0x7C);
const reg_ch0_carrier_duty: *volatile u32 = @ptrFromInt(rmt_base + 0x80);
const reg_sys_conf: *volatile u32 = @ptrFromInt(rmt_base + 0xC0);

/// ESP32-S3 RMT Channel 0 (TX) & Channel 4 (RX) 硬件 RAM 地址（各 4 块 = 192 个符号）
const rmt_ch0_ram: [*]volatile u32 = @ptrFromInt(rmt_base + 0x800);
const rmt_ch4_ram: [*]volatile u32 = @ptrFromInt(rmt_base + 0x800 + 4 * 48 * 4);
pub const max_symbols: usize = 192;

const sig_rmt_out0: u32 = 81;
const sig_rmt_in0: u32 = 81;

/// ESP32-S3 RMT 硬件原生 32-bit 脉宽符号 (1 tick = 1 us)
pub const Symbol = packed struct(u32) {
    duration0: u15,
    level0: u1,
    duration1: u15,
    level1: u1,
};

pub const RmtTx = struct {
    /// 初始化 RMT Channel 0：1 MHz (1us/tick) + 38kHz (33% 占空比) 硬件载波
    pub fn init(pin_tx: u6, carrier_hz: u32) RmtTx {
        // 1. 打开 RMT 外设时钟并复位
        reg_perip_clk_en0.* |= bit_rmt_clk;
        reg_perip_rst_en0.* |= bit_rmt_clk;
        reg_perip_rst_en0.* &= ~bit_rmt_clk;

        // 2. 通过 GPIO Matrix 将 RMT_SIG_OUT0 路由到发射引脚
        _ = gpio.Pin.routeOutputSignal(pin_tx, sig_rmt_out0);

        // 3. 系统时钟配置：APB 80 MHz (SCLK_SEL=1), 1 分频 (DIV_NUM=0), 直接内存访问 (bit 0 = 1)
        // bit 0: APB_FIFO_MASK=1 (直访 RAM), bit 24..25: SCLK_SEL=1 (APB 80MHz),
        // bit 26: SCLK_ACTIVE=1, bit 31: CLK_EN=1
        reg_sys_conf.* = (1 << 0) | (1 << 24) | (1 << 26) | (1 << 31);

        // 4. 配置 38kHz 红外载波 (80MHz / carrier_hz)
        const period_ticks: u32 = 80_000_000 / carrier_hz;
        const high_ticks: u32 = period_ticks / 3; // 33% 占空比
        const low_ticks: u32 = period_ticks - high_ticks;
        reg_ch0_carrier_duty.* = ((high_ticks & 0xFFFF) << 16) | (low_ticks & 0xFFFF);

        // 5. 配置 Channel 0:
        //    IDLE_OUT_EN=1 (bit 6), IDLE_OUT_LV=0 (bit 5)
        //    DIV_CNT=80 (bits 15:8 -> 80MHz / 80 = 1MHz = 1us)
        //    MEM_SIZE=4 (bits 19:16 -> 占用 4 块 = 192 符号 RAM)
        //    CARRIER_EN=1 (bit 21), CARRIER_OUT_LV=1 (bit 22)
        //    CONF_UPDATE=1 (bit 24)
        reg_ch0_conf0.* = (1 << 6) | (80 << 8) | (4 << 16) | (1 << 21) | (1 << 22) | (1 << 24);

        return .{};
    }

    /// 直接把脉宽符号写入 ESP32-S3 RMT 硬件 RAM 并触发硬件发射
    pub fn transmit(self: RmtTx, symbols: []const Symbol) void {
        _ = self;
        const count = @min(symbols.len, max_symbols - 1);
        for (0..count) |i| {
            rmt_ch0_ram[i] = @bitCast(symbols[i]);
        }
        // 写入全 0 结束符，告诉 RMT 硬件在此停止发射
        rmt_ch0_ram[count] = 0;

        // 清除旧的发送完成标志
        reg_int_clr.* = 1 << 0; // CH0_TX_END_INT_CLR

        // 复位读指针 + 同步配置 + 启动发送 (TX_START=bit0, MEM_RD_RST=bit1, CONF_UPDATE=bit24)
        reg_ch0_conf0.* |= (1 << 1) | (1 << 2) | (1 << 24);
        reg_ch0_conf0.* |= (1 << 0) | (1 << 24);

        // 等待硬件发送完成
        while ((reg_int_raw.* & (1 << 0)) == 0) {}
        reg_int_clr.* = 1 << 0;
    }
};

pub const RmtRx = struct {
    /// 初始化 RMT Channel 4 红外接收（配合 VS1838B：1us/tick, 12ms 空闲判帧结束）
    /// 注意：需在 RmtTx.init() 之后调用（复用已开启的 RMT 时钟与系统配置）
    pub fn init(pin_rx: u6) RmtRx {
        _ = gpio.Pin.routeInputSignal(pin_rx, sig_rmt_in0, .up);

        // CH4CONF0: DIV_CNT=80 (1us), IDLE_THRES=12000 (12ms), MEM_SIZE=4 (192 符号), CARRIER_EN=0
        reg_ch4_conf0.* = 80 | (@as(u32, 12000) << 8) | (@as(u32, 4) << 24);

        const self = RmtRx{};
        self.arm();
        return self;
    }

    /// 重新武装 RMT RX 等待下一帧遥控器红外信号
    pub fn arm(_: RmtRx) void {
        reg_int_clr.* = 1 << 16; // CH4_RX_END_INT_CLR
        // RX_EN=1 (bit0), MEM_WR_RST=1 (bit1), APB_MEM_RST=1 (bit2),
        // MEM_OWNER=1 (bit3, 交给硬件写), RX_FILTER_EN=1 (bit4),
        // RX_FILTER_THRES=100 (bits 12:5), CONF_UPDATE=1 (bit15)
        reg_ch4_conf1.* = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (100 << 5) | (1 << 15);
    }

    /// 非阻塞轮询：如果收到完整一帧红外信号，拷贝到 out 并返回符号个数，否则返回 null
    pub fn poll(self: RmtRx, out: []Symbol) ?usize {
        if ((reg_int_raw.* & (1 << 16)) == 0) return null;

        // 暂停接收并将内存所有权切回 CPU 读取 (MEM_OWNER=0)
        reg_ch4_conf1.* = (1 << 4) | (100 << 5) | (1 << 15);

        const status = reg_ch4_status.*;
        const waddr_ex = status & 0x3FF;
        // CH4 RAM 在整个 RMT 内存中的起始字偏移为 4 * 48 = 192
        const raw_count: usize = if (waddr_ex >= 192) waddr_ex - 192 else waddr_ex;
        const count = @min(@min(raw_count, max_symbols), out.len);

        for (0..count) |i| {
            out[i] = @bitCast(rmt_ch4_ram[i]);
        }

        // 读完后立刻重新武装接收下一帧
        self.arm();
        return if (count > 0) count else null;
    }
};
