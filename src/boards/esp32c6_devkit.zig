//! ESP32-C6-DevKitC-1 (RISC-V 单核, 4MB Flash, 无 PSRAM) 板级定义
//! 用于验证多芯片 Capabilities 抽象（无 PSRAM 自动缩小 TCP/音频缓冲）与未来 RISC-V HAL 移植。

const types = @import("types.zig");

pub const name: []const u8 = "esp32c6_devkit";

pub const capabilities = types.Capabilities{
    .chip = .esp32c6,
    .has_psram = false,
    .core_count = 1,
    .flash_mb = 4,
};

pub const display = struct {
    pub const width: u16 = 240;
    pub const height: u16 = 240;

    pub const pin_sclk: c_int = 6;
    pub const pin_mosi: c_int = 7;
    pub const pin_cs: c_int = 18;
    pub const pin_dc: c_int = 19;
    pub const pin_rst: c_int = 20;
    pub const pin_blk: c_int = 21;

    pub const spi_clock_hz: c_int = 40 * 1000 * 1000;
};

pub const mic = struct {
    pub const pin_bclk: c_int = 2;
    pub const pin_ws: c_int = 3;
    pub const pin_din: c_int = 4;
    pub const sample_rate: u32 = 16_000;
};

pub const speaker = struct {
    pub const pin_bclk: c_int = 10;
    pub const pin_ws: c_int = 11;
    pub const pin_dout: c_int = 5;
    pub const sample_rate: u32 = 16_000;
};

pub const ir = struct {
    pub const pin_tx: c_int = 22;
    pub const pin_rx: c_int = 23;
    pub const carrier_hz: u32 = 38_000;
    pub const rmt_resolution_hz: u32 = 1_000_000;
};

pub const input = struct {
    pub const pin_boot_btn: c_int = 9; // ESP32-C6 BOOT 键固定为 GPIO 9
    pub const pin_touch: c_int = 1;
};

pub const wifi = struct {
    pub const ssid: []const u8 = "";
    pub const password: []const u8 = "";
};
