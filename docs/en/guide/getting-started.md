# Quick Start

MiniBot targets **ESP32-S3-N16R8** (16MB Flash + 8MB Octal PSRAM) with zero CMake, zero Kconfig, and ~2-second incremental builds.

## 1. Web Flasher (Recommended)

No local toolchain required. Connect your board via USB and open the **[Web Flasher](/en/flash)** in desktop Chrome or Edge to flash bootloader, partition table, and firmware in ~20 seconds.

## 2. Build from Source

Install the following tools into `PATH`:
- `zig 0.17.0-xtensa`
- `xtensa-esp32s3-elf-g++`
- `esptool`

```bash
git clone https://github.com/Rson9/MiniBot.git
cd MiniBot

# Build release firmware (~2s)
zig build -Drelease=true

# Flash bootloader + partition table + app
zig build flash -Drelease=true -Dport=/dev/cu.usbmodemXXXX
```

::: tip Host Tests & Preview
Run native unit tests or render the 240×240 animated face preview without hardware:
```bash
zig build preview
```
:::

## 3. BLE Wi-Fi Setup

1. On first boot (or hold `BOOT` for 3 seconds), MiniBot advertises `MiniBot` over BLE for 3 minutes and displays its 6-digit Web PIN on screen.
2. Open **[BLE Setup](/en/setup)** in Chrome, Edge, or Bluefy (iOS), connect to `MiniBot`, select a 2.4GHz Wi-Fi network, and optionally configure an OpenAI Realtime or Xiaozhi voice server.
3. Once connected, BLE stops automatically to free the 2.4GHz radio. Open `http://minibot.local/` and unlock with the 6-digit PIN.

## 4. Daily Controls

- **Wake**: Say `MiniBot` or short-press `BOOT`.
- **Barge-in**: Speak during playback, tap the touch sensor (TTP223), or short-press `BOOT`.
- **Re-provision / Show PIN**: Hold `BOOT` for 3 seconds.
