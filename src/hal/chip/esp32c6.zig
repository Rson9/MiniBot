//! ESP32-C6 (RISC-V RV32IMAC) 硅片 MMIO 寄存器基址、信号索引与 PCR 时钟门控总表
//! 参考: ESP32-C6 Technical Reference Manual

pub const name: []const u8 = "esp32c6";

// GPIO & IO_MUX (GPIO 0..30, 单 32-bit bank)
pub const gpio_base: usize = 0x6009_1000;
pub const io_mux_base: usize = 0x6009_0000;
pub const has_gpio_high_bank: bool = false;
pub const sig_gpio_out_idx: u32 = 128;

// SYSTIMER (52-bit 16MHz, 寄存器偏移与 S3 一致)
pub const systimer_base: usize = 0x6000_A000;

// 硬件 TRNG (LPPERI_RNG_DATA_REG)
pub const rng_data_reg: usize = 0x600B_0110;

// eFuse 唯一芯片 ID (EFUSE_RD_MAC_SYS_0/1_REG)
pub const efuse_mac0_reg: usize = 0x600B_0844;
pub const efuse_mac1_reg: usize = 0x600B_0848;

// LP_AON 复位控制
pub const lp_aon_base: usize = 0x600B_1000;
pub const reg_sw_reset: usize = lp_aon_base + 0x34; // LP_AON_SYS_CFG_REG
pub const reg_reset_state: usize = lp_aon_base + 0x34;
pub const bit_sw_sys_rst: u32 = 1 << 31;

// GPSPI2
pub const spi2_base: usize = 0x6008_1000;
pub const sig_fspiclk_out: u32 = 63;
pub const sig_fspid_out: u32 = 65;
pub const sig_fspics0_out: u32 = 68;

// LEDC PWM
pub const ledc_base: usize = 0x6000_7000;
pub const sig_ledc_out0: u32 = 45;

// RMT
pub const rmt_base: usize = 0x6000_6000;
pub const sig_rmt_out0: u32 = 51;
pub const sig_rmt_in0: u32 = 51;

// I2S0 (ESP32-C6 为单通道全双工 I2S0) + GDMA
pub const i2s0_base: usize = 0x6000_C000;
pub const i2s1_base: usize = 0x6000_C000;
pub const gdma_base: usize = 0x6008_0000;
pub const gdma_peri_i2s0: u32 = 3;
pub const gdma_peri_i2s1: u32 = 3;
pub const sig_i2s0i_sd_in: u32 = 17;
pub const sig_i2s0i_bck_out: u32 = 13;
pub const sig_i2s0i_ws_out: u32 = 15;
pub const sig_i2s1o_bck_out: u32 = 12;
pub const sig_i2s1o_ws_out: u32 = 14;
pub const sig_i2s1o_sd_out: u32 = 16;

// PCR 外设时钟门控寄存器
const pcr_base: usize = 0x6009_6000;
const bit_pcr_clk_en: u32 = 1 << 0;
const bit_pcr_rst_en: u32 = 1 << 1;

inline fn enablePcr(off: usize) void {
    const reg: *volatile u32 = @ptrFromInt(pcr_base + off);
    reg.* |= bit_pcr_clk_en;
    reg.* |= bit_pcr_rst_en;
    reg.* &= ~bit_pcr_rst_en;
}

pub fn enableSpi2Clock() void {
    enablePcr(0x34); // PCR_SPI2_CONF_REG
}

pub fn enableLedcClock() void {
    enablePcr(0x18); // PCR_LEDC_CONF_REG
}

pub fn enableRmtClock() void {
    enablePcr(0x28); // PCR_RMT_CONF_REG
}

pub fn enableI2s0Clock() void {
    enablePcr(0x64); // PCR_I2S_CONF_REG
}

pub fn enableI2s1Clock() void {
    enablePcr(0x64);
}

pub fn enableGdmaClock() void {
    enablePcr(0x5C); // PCR_GDMA_CONF_REG
}
