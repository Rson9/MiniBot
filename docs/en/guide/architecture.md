# Architecture

MiniBot is built on a **pure-Zig bare-metal HAL + custom network stack + power-safe KV storage** architecture, retaining only the closed-source Wi-Fi/BLE radio blobs, FreeRTOS kernel, and a ~180-line FFI glue (`src/idf_min.zig`).

<ArchDiagram en />

## Key Metrics

| Metric | Before (ESP-IDF Heavy) | After (Pure Zig) |
| :--- | :--- | :--- |
| **Binary (`minibot.bin`)** | `1,964,544 B` (1.96 MB) | **`1,729,584 B` (1.05 MB compressed)** |
| **TCP/IP Stack** | `liblwip.a` + `libesp_netif.a` | Pure-Zig `src/net/` (32KB window + OOO + event wakeup) |
| **TLS & WebSocket** | `mbedTLS` + `esp_transport_ws` + 66KB CA | Pure-Zig RFC 8446 TLS 1.3 + RFC 6455 WS |
| **Storage** | `nvs_flash` (C++) | Pure-Zig 2×12KB A/B KV + ChaCha20-Poly1305 |
| **Audio & Edge AI** | `esp_driver_i2s` | Bare-metal I2S0/I2S1 + GDMA CH0 + **5.5KB INT8 Tiny-VAD/DTD** |

## Source Layout (≤ 500 lines/file)

```text
src/
├── app.zig          # Main loop (30 FPS UI, buttons/touch, scheduling)
├── board.zig        # ESP32-S3-N16R8 pinout & hardware constants
├── os.zig           # Dual-core runtime primitives (SpinLock / Waiter)
├── idf_min.zig      # Minimal ESP-IDF FFI glue (~180 lines)
├── hal/             # Bare-metal HAL (gpio / spi / rmt / i2s / rng / timer / sys)
├── storage/         # Power-safe A/B KV & eFuse encryption (kv / secret / config)
├── net/             # Custom stack (l2 / proto / dhcp_dns / mdns / tcp / tcp_ooo / stack / tls13 / ws / wifi / ble)
├── web/             # Embedded HTTP :80 console & PIN auth
├── drivers/         # Peripherals (st7789 / audio / ir / ir_proto)
├── audio/           # DSP, offline KWS & dual-channel DTD (dsp / kws / kws_cnn / vad_dtd / opus)
├── models/          # INT8 weights (minibot.kws 4KB / vad_dtd.bin 5.5KB)
├── voice/           # Voice clients (OpenAI Realtime & Xiaozhi)
└── ui/              # Procedural renderer (pet_face / pin_overlay)
```

## Highlights

1. **Sub-millisecond Event Wakeup**: `wifiRxCallback` wakes `netTask` and blocked TCP readers via FreeRTOS task notifications (`os.Waiter`) instead of 10ms tick polling.
2. **PSRAM-Backed TCP**: 32 KB RX ring + 4×1400B out-of-order reassembly queue per socket in PSRAM, with `TCP_NODELAY`.
3. **ChaCha20-Poly1305 First**: TLS 1.3 prefers `0x1303` (3–4× faster than software AES-GCM on Xtensa LX7) with `AES-128-GCM` fallback.
4. **Dual-Core Isolation**: Core 0 handles Wi-Fi/BLE, networking, and 30 FPS display; Core 1 handles bare-metal I2S/GDMA, AEC, KWS, Tiny-VAD/DTD, and audio playback.
