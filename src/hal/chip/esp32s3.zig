//! ESP32-S3 (Xtensa LX7) 硅片 MMIO 寄存器基址、信号索引与外设时钟门控总表
//! 参考: ESP32-S3 Technical Reference Manual

pub const name: []const u8 = "esp32s3";

// GPIO & IO_MUX (GPIO 0..48, 双 32-bit bank)
pub const gpio_base: usize = 0x6000_4000;
pub const io_mux_base: usize = 0x6000_9000;
pub const has_gpio_high_bank: bool = true;
pub const sig_gpio_out_idx: u32 = 256;

// SYSTIMER (52-bit 16MHz)
pub const systimer_base: usize = 0x6002_3000;

// 硬件 TRNG (WDEV_RND_REG)
pub const rng_data_reg: usize = 0x6003_507C;

// eFuse 唯一芯片 ID (EFUSE_RD_MAC_SPI_SYS_0/1_REG)
pub const efuse_mac0_reg: usize = 0x6000_7044;
pub const efuse_mac1_reg: usize = 0x6000_7048;

// RTC_CNTL 复位控制
pub const rtc_cntl_base: usize = 0x6000_8000;
pub const reg_sw_reset: usize = rtc_cntl_base + 0x00; // RTC_CNTL_OPTIONS0_REG
pub const reg_reset_state: usize = rtc_cntl_base + 0x38; // RTC_CNTL_RESET_STATE_REG
pub const bit_sw_sys_rst: u32 = 1 << 31;

// GPSPI2
pub const spi2_base: usize = 0x6002_4000;
pub const sig_fspiclk_out: u32 = 101;
pub const sig_fspid_out: u32 = 103;
pub const sig_fspics0_out: u32 = 110;

// LEDC PWM (背光调光)
pub const ledc_base: usize = 0x6001_9000;
pub const sig_ledc_out0: u32 = 73;

// RMT (38kHz 红外收发)
pub const rmt_base: usize = 0x6001_6000;
pub const sig_rmt_out0: u32 = 81;
pub const sig_rmt_in0: u32 = 81;

// I2S0/I2S1 + GDMA
pub const i2s0_base: usize = 0x6000_F000;
pub const i2s1_base: usize = 0x6002_D000;
pub const gdma_base: usize = 0x6003_F000;
pub const gdma_peri_i2s0: u32 = 3;
pub const gdma_peri_i2s1: u32 = 4;
pub const sig_i2s0i_sd_in: u32 = 25;
pub const sig_i2s0i_bck_out: u32 = 26;
pub const sig_i2s0i_ws_out: u32 = 27;
pub const sig_i2s1o_bck_out: u32 = 28;
pub const sig_i2s1o_ws_out: u32 = 29;
pub const sig_i2s1o_sd_out: u32 = 30;

// SYSTEM 外设时钟与复位寄存器
const system_base: usize = 0x600C_0000;
const reg_perip_clk_en0: *volatile u32 = @ptrFromInt(system_base + 0x18);
const reg_perip_clk_en1: *volatile u32 = @ptrFromInt(system_base + 0x1C);
const reg_perip_rst_en0: *volatile u32 = @ptrFromInt(system_base + 0x20);
const reg_perip_rst_en1: *volatile u32 = @ptrFromInt(system_base + 0x24);

inline fn enablePerip0(bit: u32) void {
    reg_perip_clk_en0.* |= bit;
    reg_perip_rst_en0.* |= bit;
    reg_perip_rst_en0.* &= ~bit;
}

inline fn enablePerip1(bit: u32) void {
    reg_perip_clk_en1.* |= bit;
    reg_perip_rst_en1.* |= bit;
    reg_perip_rst_en1.* &= ~bit;
}

pub fn enableSpi2Clock() void {
    enablePerip0(1 << 6);
}

pub fn enableLedcClock() void {
    enablePerip0(1 << 11);
}

pub fn enableRmtClock() void {
    enablePerip0(1 << 9);
}

pub fn enableI2s0Clock() void {
    enablePerip0(1 << 4);
}

pub fn enableI2s1Clock() void {
    enablePerip0(1 << 21);
}

pub fn enableGdmaClock() void {
    enablePerip1(1 << 6);
}
