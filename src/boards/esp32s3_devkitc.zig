//! 通用 ESP32-S3-DevKitC-1 (8MB Flash + 8MB Octal PSRAM) 备用接线方案
//! 适用于将右侧 GPIO 38-42 分配给音频/红外、左侧 GPIO 4-14 分配给屏幕的面包板布局。

const types = @import("types.zig");

pub const name: []const u8 = "esp32s3_devkitc";

pub const capabilities = types.Capabilities{
    .chip = .esp32s3,
    .has_psram = true,
    .core_count = 2,
    .flash_mb = 8,
};

pub const display = struct {
    pub const width: u16 = 240;
    pub const height: u16 = 240;

    pub const pin_sclk: c_int = 12;
    pub const pin_mosi: c_int = 11;
    pub const pin_cs: c_int = 10;
    pub const pin_dc: c_int = 13;
    pub const pin_rst: c_int = 14;
    pub const pin_blk: c_int = 9;

    pub const spi_clock_hz: c_int = 40 * 1000 * 1000;
};

pub const mic = struct {
    pub const pin_bclk: c_int = 42;
    pub const pin_ws: c_int = 41;
    pub const pin_din: c_int = 40;
    pub const sample_rate: u32 = 16_000;
};

pub const speaker = struct {
    pub const pin_bclk: c_int = 39;
    pub const pin_ws: c_int = 38;
    pub const pin_dout: c_int = 21;
    pub const sample_rate: u32 = 16_000;
};

pub const ir = struct {
    pub const pin_tx: c_int = 17;
    pub const pin_rx: c_int = 18;
    pub const carrier_hz: u32 = 38_000;
    pub const rmt_resolution_hz: u32 = 1_000_000;
};

pub const input = struct {
    pub const pin_boot_btn: c_int = 0;
    pub const pin_touch: c_int = 2;
};

pub const wifi = struct {
    pub const ssid: []const u8 = "";
    pub const password: []const u8 = "";
};
