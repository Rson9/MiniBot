//! ESP32-C6 (RISC-V RV32IMAC) 硅片 MMIO 寄存器基址与信号映射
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

// LP_AON 复位控制
pub const lp_aon_base: usize = 0x600B_1000;
pub const reg_sw_reset: usize = lp_aon_base + 0x34; // LP_AON_SYS_CFG_REG
pub const reg_reset_state: usize = lp_aon_base + 0x34;
pub const bit_sw_sys_rst: u32 = 1 << 31;

// GPSPI2 + PCR 时钟门控
pub const spi2_base: usize = 0x6008_1000;
pub const sig_fspiclk_out: u32 = 63;
pub const sig_fspid_out: u32 = 65;
pub const sig_fspics0_out: u32 = 68;

const pcr_base: usize = 0x6009_6000;
const reg_pcr_spi2_conf: *volatile u32 = @ptrFromInt(pcr_base + 0x34);
const bit_pcr_clk_en: u32 = 1 << 0;
const bit_pcr_rst_en: u32 = 1 << 1;

pub fn enableSpi2Clock() void {
    reg_pcr_spi2_conf.* |= bit_pcr_clk_en;
    reg_pcr_spi2_conf.* |= bit_pcr_rst_en;
    reg_pcr_spi2_conf.* &= ~bit_pcr_rst_en;
}
