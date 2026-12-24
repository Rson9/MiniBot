# Hardware & Wiring

MiniBot uses standard off-the-shelf modules (~$10 total). All pins avoid Octal PSRAM (`33–37`), Flash (`26–32`), USB (`19–20`), and strapping pins.

## Bill of Materials

| Component | Recommended Part | Notes |
| :--- | :--- | :--- |
| **MCU** | ESP32-S3-N16R8 | 16MB Flash + 8MB Octal PSRAM |
| **Display** | 1.54" ST7789 SPI | 240×240 RGB565 with PWM backlight |
| **Microphone** | ICS-43434 / INMP441 | I2S digital mic, 16kHz |
| **Amplifier + Speaker** | MAX98357A + 4Ω 3W speaker | I2S Class-D amp |
| **IR TX & RX** | 38kHz IR LED + VS1838B | AC/TV/fan control & raw learning |
| **Touch (Optional)** | TTP223 | Tap to barge-in or switch expression |

## Pinout (`src/board.zig`)

<WiringDiagram en />

| Module | Module Pin | ESP32-S3 Pin | Notes |
| :--- | :--- | :--- | :--- |
| **ST7789 Display** | `VCC / GND` | `3.3V / GND` | 3.3V only |
| | `SCL / SDA` | `GPIO 12 / GPIO 11` | SPI2 40MHz |
| | `CS / DC / RES / BLK` | `GPIO 10 / GPIO 13 / GPIO 14 / GPIO 9` | 5kHz LEDC PWM on `BLK` |
| **I2S Mic** | `SCK / WS / SD` | `GPIO 4 / GPIO 5 / GPIO 6` | I2S0 RX, 16kHz |
| **I2S Amp** | `BCLK / LRC / DIN` | `GPIO 15 / GPIO 16 / GPIO 7` | I2S1 TX, 16kHz / 24kHz |
| **IR TX** | `VCC / GND / DAT` | `5V / GND / GPIO 17` | 38kHz RMT carrier |
| **IR RX** | `VCC / GND / DAT` | `3.3V / GND / GPIO 18` | Raw pulse & NEC decode |
| **Touch & Button** | `TTP223 I/O` | `GPIO 2` | Onboard `BOOT` on `GPIO 0` |
