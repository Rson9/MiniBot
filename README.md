# MiniBot

![Zig](https://img.shields.io/badge/Zig-0.17--xtensa-F7A41D?style=flat-square&logo=zig&logoColor=white)
![ESP32-S3](https://img.shields.io/badge/ESP32--S3-N16R8-E7352C?style=flat-square&logo=espressif&logoColor=white)
![ESP-IDF](https://img.shields.io/badge/ESP--IDF-v6.1.1-2563EB?style=flat-square)
![License](https://img.shields.io/badge/License-Apache--2.0-10B981?style=flat-square)

专为 **ESP32-S3-N16R8**（16MB Flash + 8MB Octal PSRAM）打造的 **100% 纯 Zig** 智能家居 AI 语音桌宠固件。

零 CMake、零 Kconfig、零 `.c`/`.h` 应用代码，日常修改 **~2 秒编译出固件**。

---

## 核心特性

- **极简纯 Zig 架构**：全部业务代码、裸机外设驱动与构建工具均使用纯 Zig 编写，底层复用预编译 ESP-IDF 静态库（`libs/esp32s3/`）。
- **自研纯 Zig 裸机外设 HAL（`src/hal/`）**：直接操作 ESP32-S3 寄存器实现 GPIO、40MHz SPI2 彩屏、LEDC 5kHz 无频闪背光调光与 38kHz RMT 红外收发。
- **程序化动态表情引擎（`src/pet_face.zig`）**：黑白极简几何大眼，内置 9 种表情与平滑插值变形（Lerp）、眨眼与呼吸动效，零图片素材体积，支持本机导出 GIF 预览。
- **双协议 AI 语音客户端（`src/voice.zig`）**：基于 `esp_transport_ws` + mbedTLS 原生支持 `ws://` / `wss://`，内置 **小智协议（Xiaozhi WebSocket）** 与 **OpenAI Realtime** 双协议，支持表情联动、红外指令执行与热重连。
- **万能红外家电协议库（`src/ir.zig`）**：
  - **空调全状态协议（开关 / 模式 / 16~30°C / 风速 / 扫风）**：格力、美的 / 华凌、海尔、小米、奥克斯、大金
  - **主流电视**：小米、海信、TCL、创维、华为、三星、索尼、LG
  - **主流风扇**：美的、格力、艾美特、先锋、小米
- **内嵌智能家居风 Web 控制台（`src/web.zig` + `src/web_ui.html`）**：
  - 首次开机或长按 `BOOT` 键 3 秒自动开启 **`MiniBot-Setup`** 热点 + Captive Portal 弹窗配网
  - 扫描附近 2.4GHz Wi-Fi、无频闪亮度与异步音量调节（延迟落盘保护 Flash）、蓝牙开关、红外家电绑定与测试、语音服务协议配置、设备重启与恢复出厂
- **I2S 双通道音频 & BLE 蓝牙**：支持 ICS-43434 / INMP441 麦克风 + MAX98357A 功放（独立后台任务异步提示音、实时音量缩放），支持 NimBLE 广播（`MiniBot`）。

---

## 目录结构

```text
├── build.zig           # 纯 Zig 构建、烧录、预览与 SDK 同步脚本
├── src/
│   ├── app.zig         # 主循环（30 FPS 表情、按键/触摸、业务调度）
│   ├── board.zig       # ESP32-S3-N16R8 引脚与硬件参数总表
│   ├── hal/            # 自研纯 Zig 裸机外设驱动 (gpio / spi / rmt)
│   ├── st7789.zig      # 1.54 寸 240x240 彩屏 + LEDC PWM 调光
│   ├── pet_face.zig    # 纯 Zig 程序化动态表情渲染引擎
│   ├── audio.zig       # I2S 双总线录音/播音 + 异步提示音 + AEC 参考通道
│   ├── dsp.zig         # 纯 Zig 声学前端 (HPF 去直流 / NLMS 回声消除 / 双讲打断 / 自适应降噪 VAD)
│   ├── kws.zig         # 纯 Zig 离线自定义唤醒词引擎 (512-FFT MFCC + 带宽约束余弦 DTW)
│   ├── kws_cnn.zig     # 纯 Zig 内置唤醒词 1D DS-CNN 推理引擎 (<1.5ms)
│   ├── models/         # 独立二进制唤醒词模型资产 (minibot.kws, ~4KB)
│   ├── ir.zig          # 红外收发与主流空调/电视/风扇协议库
│   ├── wifi.zig        # Wi-Fi STA / SoftAP 配网与周边扫描
│   ├── ble.zig         # NimBLE 蓝牙 GATT 服务
│   ├── web.zig         # 内嵌 HTTP 控制台与 Captive Portal DNS
│   ├── web_ui.html     # 编译期嵌入的单页智能家居配置界面
│   ├── voice.zig       # 小智协议 (Opus) & OpenAI Realtime (24kHz PCM16) 语音客户端
│   ├── opus.zig        # 精简 libopus 定点编解码 Zig 封装 (16k/24k 自适应)
│   ├── tools.zig       # 统一硬件工具执行层 (小智 MCP & Realtime Function Calling)
│   └── config.zig      # NVS Flash 持久化配置中心
├── tools/
│   ├── preview_face.zig # 本机软件渲染表情 GIF 预览工具
│   └── sync_idf.zig     # 纯 Zig ESP-IDF 底座静态库同步工具
└── libs/esp32s3/        # 预编译 ESP-IDF v6.1.1 底座静态库与引导文件
```

---

## 快速开始

需要提前准备 `zig 0.17.0-xtensa`、`xtensa-esp32s3-elf-g++` 与 `esptool`（可配合 `direnv` 自动加载 PATH）：

```bash
# 编译生成固件 zig-out/minibot.bin (~2s)
zig build --release=safe

# 一键烧录 bootloader + 分区表 + 固件到 ESP32-S3-N16R8
zig build flash --release=safe -Dport=/dev/cu.usbmodemXXXX

# 本机软件渲染表情动效预览 (zig-out/pet_preview.gif)
zig build preview

# (可选) 自动同步或升级底座 ESP-IDF 静态库
zig build update-idf -Didf=v6.1.1
```

### 首次配网使用
1. 上电后用手机连接无密码热点 **`MiniBot-Setup`**（如未自动弹窗，浏览器打开 `http://192.168.4.1`）。
2. 在 **「Wi-Fi」** 页扫描并连接家庭 **2.4GHz** Wi-Fi（ESP32-S3 仅支持 2.4GHz）。
3. 连网后热点自动关闭，在局域网浏览器打开 `http://<桌宠IP>/` 即可配置语音服务与绑定红外家电。
4. 随时**长按板载 `BOOT` 键 3 秒**可强制重新呼出配网热点。

---

## 硬件接线表（ESP32-S3-N16R8）

| 模块 | 模块引脚 | ESP32-S3 引脚 | 备注 |
| :--- | :--- | :--- | :--- |
| **1.54 寸 ST7789 彩屏** | `VCC / GND` | `3.3V / GND` | 仅接 3.3V |
| | `SCL / SDA` | `GPIO 12 / GPIO 11` | SPI2 40MHz |
| | `CS / DC / RES / BLK` | `GPIO 10 / GPIO 13 / GPIO 14 / GPIO 9` | `BLK` 支持 PWM 调光 |
| **麦克风 (ICS-43434 / INMP441)** | `SCK / WS / SD` | `GPIO 4 / GPIO 5 / GPIO 6` | I2S0 RX，16kHz |
| **功放 (MAX98357A)** | `BCLK / LRC(LRCLK) / DIN` | `GPIO 15 / GPIO 16 / GPIO 7` | I2S1 TX，16kHz |
| **红外发射模块** | `VCC / GND / DAT` | `5V / GND / GPIO 17` | 38kHz RMT 载波 |
| **红外接收模块 (VS1838B)** | `VCC / GND / DAT` | `3.3V / GND / GPIO 18` | 支持学习与解码 |
| **摸头触摸模块 (TTP223, 可选)** | `VCC / GND / I/O` | `3.3V / GND / GPIO 2` | 板载 `BOOT` 键为 `GPIO 0` |

> [!NOTE]
> 音频模块若使用 **麦+功放二合一模块**（`VCC GND LRCLK BCLK DIN WS SCK SD`），请按板子丝印要求接 `5V`（带板载 3.3V LDO）或 `3.3V`。

---

## 开源协议

本项目采用 [Apache-2.0](LICENSE) 协议开源。
