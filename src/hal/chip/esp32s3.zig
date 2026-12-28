//! ESP32-S3 (Xtensa LX7) 硅片 MMIO 寄存器基址与信号映射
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

const system_base: usize = 0x600C_0000;
const reg_perip_clk_en0: *volatile u32 = @ptrFromInt(system_base + 0x18);
const reg_perip_rst_en0: *volatile u32 = @ptrFromInt(system_base + 0x20);
const bit_spi2_clk: u32 = 1 << 6;

pub fn enableSpi2Clock() void {
    reg_perip_clk_en0.* |= bit_spi2_clk;
    reg_perip_rst_en0.* |= bit_spi2_clk;
    reg_perip_rst_en0.* &= ~bit_spi2_clk;
}
