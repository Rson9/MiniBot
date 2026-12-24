# 纯 Zig 技术架构

MiniBot 从最初的 ESP-IDF 绑定原型演进为 **100% 纯 Zig 裸机外设 + 自研协议栈 + 自研掉电安全存储** 架构，仅保留闭源 Wi-Fi/BLE 射频库、FreeRTOS 内核与 SPI Flash/RMT 最小 FFI 胶水（`src/idf_min.zig` 约 180 行）。

<ArchDiagram />

## 重构前后核心指标对比

| 指标 | 重构前（重度依赖 ESP-IDF） | 重构后（纯 Zig 自研底座） |
| :--- | :--- | :--- |
| **固件体积 (`minibot.bin`)** | `1,964,544 B` (1.96 MB) | **`1,729,584 B` (压缩 1.05 MB，净省 ~235 KB)** |
| **仓库冗余体积** | 2.35 MB `imports/` + 124 个 `.a` | 删 `imports/` + 删 20 个 `.a`（**净省 11.46 MB**） |
| **TCP/IP 协议栈** | `liblwip.a` + `libesp_netif.a` | 纯 Zig `src/net/`（32KB 窗口 + 乱序重组 + 事件唤醒） |
| **TLS & WebSocket** | `mbedTLS` + `esp_transport_ws` + 66KB CA | 纯 Zig RFC 8446 TLS 1.3 + RFC 6455 WS |
| **配置存储** | `nvs_flash` (C++) | 纯 Zig 2×12KB A/B 双区掉电安全 KV + ChaCha20 加密 |
| **音频驱动与 AI 前端** | `esp_driver_i2s` + 能量打断 | 纯 Zig 裸机 I2S0/I2S1 + GDMA CH0 + **5.5KB INT8 Tiny-VAD/DTD** |

## 目录分层（全仓单文件 ≤ 500 行）

```text
src/
├── app.zig          # 主循环（30 FPS 表情渲染、按键/触摸、业务调度）
├── board.zig        # ESP32-S3-N16R8 引脚与硬件参数总表
├── os.zig           # 纯 Zig 双核运行时抽象（SpinLock / Waiter 事件唤醒）
├── idf_min.zig      # ~180 行最小 ESP-IDF FFI 胶水（Wi-Fi/BLE/Flash）
├── hal/             # 纯 Zig 裸机外设 HAL（gpio / spi / rmt / i2s / rng / timer / sys）
├── storage/         # 纯 Zig A/B 掉电安全 KV（kv.zig / secret.zig / config.zig）
├── net/             # 纯 Zig 协议栈（l2 / proto / dhcp_dns / mdns / tcp / tcp_ooo / stack / tls13 / ws / wifi / ble）
├── web/             # 内嵌 HTTP :80 控制台（server / auth / status / util / web_ui.html）
├── drivers/         # 外设驱动（st7789 / audio / ir / ir_proto）
├── audio/           # 声学前端、离线唤醒与双通道 DTD（dsp / kws / kws_cnn / vad_dtd / opus）
├── models/          # 离线 INT8 权重（minibot.kws 4KB / vad_dtd.bin 5.5KB）
├── voice/           # AI 语音会话（client / session / realtime / xiaozhi / tools / json）
└── ui/              # 程序化渲染（pet_face / pin_overlay）
```

## 关键底层亮点

1. **零 10ms Tick 轮询延迟**：`wifiRxCallback` 收到 Wi-Fi 以太网帧后通过 `os.Waiter`（底层映射 FreeRTOS 任务通知）`<0.1ms` 唤醒 `netTask` 与等待中的 `tcpRecv` / `tcpPollRead` / `resolve`。
2. **抗公网抖动的极简 TCP**：每连接在 PSRAM 分配 **32 KB 接收环 + 4×1400B 乱序重组队列**（零内部 SRAM 占用），内建 `TCP_NODELAY`，彻底解决大音频包零窗口回压与跨运营商乱序。
3. **无硬件 AES-NI 优化**：TLS 1.3 优先协商 **`TLS_CHACHA20_POLY1305_SHA256` (`0x1303`)**，在 32-bit Xtensa LX7 上软件吞吐较 AES-GCM 提升 3–4 倍，并兼容回退 `AES-128-GCM`。
4. **双核物理隔离**：Core 0 专注 Wi-Fi/BLE、纯 Zig 网络协议栈与 30 FPS 屏幕刷新；Core 1 专注裸机 I2S/GDMA 音频、DSP 回声消除、离线 KWS、双通道 Tiny-VAD/DTD 与流式播音。
5. **自研端侧双通道 DTD 打断（`src/audio/vad_dtd.zig`）**：复用 `kws.FeatureExtractor` 20 维 Log-Mel 特征，40×15（麦克风+喇叭参考，300ms）空洞 1D DS-CNN 吸收 0–200ms I2S DMA 延迟，单次推理 `< 0.6ms`，训练脚本见 `tools/train_vad_dtd.py`。
