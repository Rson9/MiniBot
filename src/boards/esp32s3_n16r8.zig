//! MiniBot 默认板型：ESP32-S3-N16R8 (16MB Flash + 8MB Octal PSRAM)
//! 所有引脚均避开了 Octal PSRAM (33-37)、Flash (26-32)、USB (19-20) 与 Strapping 引脚。

const types = @import("types.zig");

pub const name: []const u8 = "esp32s3_n16r8";

pub const capabilities = types.Capabilities{
    .chip = .esp32s3,
    .has_psram = true,
    .core_count = 2,
    .flash_mb = 16,
};

pub const display = struct {
    pub const width: u16 = 240;
    pub const height: u16 = 240;

    /// 1.54寸 ST7789 SPI 彩屏引脚
    pub const pin_sclk: c_int = 12; // SCL
    pub const pin_mosi: c_int = 11; // SDA
    pub const pin_cs: c_int = 10; // CS
    pub const pin_dc: c_int = 13; // DC
    pub const pin_rst: c_int = 14; // RES / RST
    pub const pin_blk: c_int = 9; // BLK (背光)

    pub const spi_clock_hz: c_int = 40 * 1000 * 1000; // 40 MHz
};

pub const mic = struct {
    /// ICS-43434 / INMP441 I2S 麦克风 (I2S_NUM_0 RX)
    pub const pin_bclk: c_int = 4; // SCK
    pub const pin_ws: c_int = 5; // WS
    pub const pin_din: c_int = 6; // SD
    pub const sample_rate: u32 = 16_000;
};

pub const speaker = struct {
    /// MAX98357A I2S 功放 + 喇叭 (I2S_NUM_1 TX)
    pub const pin_bclk: c_int = 15; // BCLK
    pub const pin_ws: c_int = 16; // LRC
    pub const pin_dout: c_int = 7; // DIN
    pub const sample_rate: u32 = 16_000;
};

pub const ir = struct {
    /// 红外发射 (VCC 接 5V 发射距离更远) & 红外接收 (VCC 接 3.3V)
    pub const pin_tx: c_int = 17;
    pub const pin_rx: c_int = 18;
    pub const carrier_hz: u32 = 38_000;
    pub const rmt_resolution_hz: u32 = 1_000_000; // 1 tick = 1 us
};

pub const input = struct {
    /// 开发板自带 BOOT 键 (低电平有效) & 外接 TTP223 触摸模块 (高电平有效)
    pub const pin_boot_btn: c_int = 0;
    pub const pin_touch: c_int = 2;
};

pub const wifi = struct {
    /// 为空时默认通过 BLE 配网
    pub const ssid: []const u8 = "";
    pub const password: []const u8 = "";
};
