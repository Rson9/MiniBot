# 硬件物料与接线

MiniBot 使用市面上最常见、极低成本的模块化组件，全套物料约 **¥60–¥80**，所有 GPIO 引脚均避开了 Octal PSRAM (`33–37`)、Flash (`26–32`)、USB (`19–20`) 与 Strapping 引脚。

## 推荐物料清单 (BOM)

| 部件 | 推荐型号 | 说明 |
| :--- | :--- | :--- |
| **主控开发板** | ESP32-S3-N16R8 | 16MB Flash + 8MB Octal PSRAM |
| **显示屏** | 1.54 寸 ST7789 SPI 彩屏 | 240×240 RGB565，支持 PWM 背光调光 |
| **麦克风** | ICS-43434 / INMP441 | I2S 数字麦克风，16kHz |
| **功放 + 喇叭** | MAX98357A + 4Ω 3W 腔体喇叭 | I2S D 类功放（也可选麦放二合一模块） |
| **红外发射 & 接收** | 38kHz 红外发射管 + VS1838B | 支持空调/电视/风扇控制与原始波形学习 |
| **触摸传感器（可选）** | TTP223 电容触摸模块 | 摸头打断语音 / 切换表情 |

## 引脚接线总表（对应 `src/board.zig`）

<WiringDiagram />

| 模块 | 模块引脚 | ESP32-S3 引脚 | 备注 |
| :--- | :--- | :--- | :--- |
| **1.54 寸 ST7789 彩屏** | `VCC / GND` | `3.3V / GND` | 仅接 3.3V |
| | `SCL / SDA` | `GPIO 12 / GPIO 11` | SPI2 40MHz |
| | `CS / DC / RES / BLK` | `GPIO 10 / GPIO 13 / GPIO 14 / GPIO 9` | `BLK` 接 LEDC 5kHz PWM |
| **I2S 麦克风** | `SCK / WS / SD` | `GPIO 4 / GPIO 5 / GPIO 6` | I2S0 RX，16kHz |
| **I2S 功放** | `BCLK / LRC / DIN` | `GPIO 15 / GPIO 16 / GPIO 7` | I2S1 TX，16kHz / 24kHz |
| **红外发射** | `VCC / GND / DAT` | `5V / GND / GPIO 17` | 38kHz RMT 载波，5V 距离更远 |
| **红外接收** | `VCC / GND / DAT` | `3.3V / GND / GPIO 18` | 原始脉宽学习与 NEC 解码 |
| **触摸 & 按键** | `TTP223 I/O` | `GPIO 2` | 板载 `BOOT` 键为 `GPIO 0` |

::: warning 麦放二合一模块供电提示
如果使用 **INMP441 + MAX98357A 二合一模块**，请确认板子丝印：带板载 3.3V LDO 的版本需接 **5V** 供电，避免大音量播放时 3.3V 轨压降导致芯片欠压复位。
:::
