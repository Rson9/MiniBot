# MiniBot

![Zig](https://img.shields.io/badge/Zig-0.17--xtensa-F7A41D?style=flat-square&logo=zig&logoColor=white)
![ESP32-S3](https://img.shields.io/badge/ESP32--S3-N16R8-E7352C?style=flat-square&logo=espressif&logoColor=white)
![ESP-IDF](https://img.shields.io/badge/ESP--IDF-v6.1.1-2563EB?style=flat-square)
![License](https://img.shields.io/badge/License-Apache--2.0-10B981?style=flat-square)

专为 **ESP32-S3-N16R8**（16MB Flash + 8MB Octal PSRAM）打造的 **纯 Zig 极简底座** 智能家居 AI 语音桌宠固件。

零 CMake、零 Kconfig、零 LwIP、零 `esp_driver_i2s` / `esp_http_server` / `esp_transport` / NVS 应用层依赖，实机压缩固件仅 **1.05 MB**，全仓 `src/**/*.zig` 严格控制在 **≤ 500 行/文件**，日常增量编译 **~2 秒出固件**。

📖 **在线文档与浏览器工具**：[minibot-docs.pages.dev](https://minibot-docs.pages.dev/) ｜ [一键刷机](https://minibot-docs.pages.dev/flash) ｜ [蓝牙配网](https://minibot-docs.pages.dev/setup)

---

## 核心特性

- **纯 Zig 裸机外设 HAL（`src/hal/`）**：直接操作 ESP32-S3 寄存器实现 GPIO、40MHz SPI2 彩屏、LEDC 5kHz 无频闪背光调光、38kHz RMT 红外收发、**裸机 I2S0 RX + I2S1 TX + GDMA CH0 双通道音频**、硬件 TRNG 与 Systimer。
- **纯 Zig 极简网络协议栈（`src/net/`）**：直连 Wi-Fi 原始二层帧，自研 Ethernet II / ARP / IPv4 / ICMP / UDP / DHCP / DNS / **RFC 6762 mDNS (`minibot.local`)** / **TCP（32KB PSRAM 窗口 + 乱序重组 + 事件唤醒）** / **RFC 8446 TLS 1.3（优先 ChaCha20-Poly1305）** / **RFC 6455 WebSocket**，彻底剥离 LwIP 与 `esp_netif`。
- **端侧自研 AI 音频引擎（`src/audio/`）**：
  - **Tiny-VAD + 双通道 DTD（`vad_dtd.zig` + `vad_dtd.bin`，5.5 KB INT8）**：自研空洞 1D DS-CNN，同时比对麦克风与喇叭参考 Log-Mel 频谱，单次推理 `< 0.6ms`，支持长故事零自打断与随时开口打断，附完整训练脚本（`tools/train_vad_dtd.py`）。
  - **离线唤醒词双引擎**：内置 4 KB INT8 1D DS-CNN（`MiniBot`，60ms 滑窗快响应）+ 支持在 Web 控制台录 3 遍任意中/英/方言自定义唤醒词（MFCC + DTW）。
  - **声学前端（`dsp.zig`）**：HPF 去直流 + 160ms 对齐 `RefRing` + NLMS 回声消除。
- **双协议 AI 语音客户端（`src/voice/`）**：基于纯 Zig TLS 1.3 + WebSocket 支持 `ws://` / `wss://`，内置 **小智协议（Xiaozhi WebSocket + MCP）** 与 **OpenAI Realtime（24kHz PCM16 + 原生 Function Calling）**，支持表情联动、红外指令执行与热重连。
- **商业同款纯 BLE 配网 & 安全加固（`src/storage/` + `src/web/`）**：
  - 首次开机或长按 `BOOT` 键 3 秒自动开启 3 分钟 BLE 配网窗口，浏览器打开 [minibot-docs.pages.dev/setup](https://minibot-docs.pages.dev/setup) 即可扫描附近 Wi-Fi 配网；
  - 局域网访问 `http://minibot.local/`，强制 **6 位随机 Web PIN 鉴权**，支持 TLS 证书指纹 Pinning；
  - 纯 Zig **2×12KB A/B 双区掉电安全 Flash KV**，Wi-Fi 密码与 API Token 经 **eFuse 硬件密钥 + ChaCha20-Poly1305** 密文落盘。
- **程序化动态表情 & 万能红外库**：黑白极简几何大眼（9 种表情 + 平滑 Lerp），支持格力/美的/海尔/小米/奥克斯/大金等主流空调、电视与风扇红外控制。

---

## 目录结构

```text
├── build.zig                # 纯 Zig 构建、烧录、预览与 SDK 同步脚本
├── docs/                    # VitePress 文档站、浏览器一键刷机 (/flash) 与蓝牙配网 (/setup)
├── src/
│   ├── app.zig              # 主循环（30 FPS 表情渲染、按键/触摸、业务调度）
│   ├── board.zig            # ESP32-S3-N16R8 引脚与硬件参数总表
│   ├── os.zig               # 纯 Zig 双核运行时抽象（SpinLock / Waiter 事件唤醒）
│   ├── idf_min.zig          # 最小 ESP-IDF FFI 胶水（仅 Wi-Fi / BLE 射频、FreeRTOS、Flash）
│   ├── hal/                 # 纯 Zig 裸机外设 HAL (gpio / spi / rmt / i2s / rng / timer / sys)
│   ├── storage/             # 纯 Zig A/B 掉电安全 KV 与 eFuse 加密 (kv / secret / config)
│   ├── net/                 # 纯 Zig 协议栈 (l2 / proto / dhcp_dns / mdns / tcp / tcp_ooo / stack / tls13 / ws / wifi / ble)
│   ├── web/                 # 内嵌 HTTP :80 控制台与 PIN 鉴权 (server / auth / status / util / web_ui.html)
│   ├── drivers/             # 外设驱动 (st7789 / audio / ir / ir_proto)
│   ├── audio/               # 声学前端、离线唤醒与双通道 DTD (dsp / kws / kws_cnn / vad_dtd / opus)
│   ├── models/              # 离线 INT8 模型权重 (minibot.kws 4KB / vad_dtd.bin 5.5KB)
│   ├── voice/               # AI 语音会话 (client / session / realtime / xiaozhi / tools / json)
│   └── ui/                  # 程序化渲染 (pet_face / pin_overlay)
├── tools/
│   ├── train_vad_dtd.py     # Tiny-VAD + 双通道 DTD PyTorch 训练与 INT8 导出脚本
│   ├── preview_face.zig     # 本机软件渲染表情 GIF 预览工具
│   └── sync_idf.zig         # 纯 Zig ESP-IDF 底座静态库同步工具
└── libs/esp32s3/            # 精简预编译 ESP-IDF v6.1.1 底层静态库与引导文件
```

---

## 快速开始

需要提前准备 `zig 0.17.0-xtensa`、`xtensa-esp32s3-elf-g++` 与 `esptool`（可配合 `.envrc` / `direnv` 自动加载 PATH）：

```bash
# 编译生成 Release 固件 zig-out/minibot.bin (~2s)
zig build -Drelease=true

# 一键烧录 bootloader + 分区表 + 固件到 ESP32-S3-N16R8
zig build flash -Drelease=true -Dport=/dev/cu.usbmodemXXXX

# 运行核心纯 Zig 模块本机单元测试
zig test src/audio/dsp.zig && zig test src/hal/i2s.zig && zig test src/net/proto.zig && zig test src/net/mdns.zig

# (可选) 重新训练 Tiny-VAD + 双通道 DTD INT8 模型 (Apple Silicon MPS / CUDA / CPU)
uv run --with torch --with numpy --with scipy python3 tools/train_vad_dtd.py

# 本机软件渲染表情动效预览 (zig-out/pet_preview.gif)
zig build preview
```

### 首次蓝牙配网
1. 上电后（或随时**长按板载 `BOOT` 键 3 秒**），屏幕提示进入 BLE 配网并显示 6 位配对/Web PIN 码。
2. 用电脑 Chrome / Edge 打开 [minibot-docs.pages.dev/setup](https://minibot-docs.pages.dev/setup)，点击连接 **`MiniBot`**，选择家庭 **2.4GHz** Wi-Fi 并输入密码（也可同步填入语音服务地址与 Token）。
3. 连网成功后自动关闭 BLE 省电，局域网浏览器访问 `http://minibot.local/` 输入屏幕 PIN 码即可管理设备。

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

本项目采用 [Apache-2.0](LICENSE) 协议开源，第三方组件声明见 [NOTICE](NOTICE)，参与贡献请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。
