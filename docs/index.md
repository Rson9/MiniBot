---
layout: home

hero:
  name: MiniBot
  text: 纯 Zig ESP32-S3 AI 语音桌宠
  tagline: 零 LwIP · 零 mbedTLS · 零 NVS · 零 C/C++ 应用代码。从裸机 I2S/GDMA 到 TLS 1.3 与 TCP/IP 协议栈全栈纯 Zig 实现。
  actions:
    - theme: brand
      text: ⚡ 浏览器一键刷机
      link: /flash.html
      target: _self
    - theme: alt
      text: 浏览器蓝牙配网
      link: /setup.html
      target: _self
    - theme: alt
      text: 快速上手
      link: /guide/getting-started
    - theme: alt
      text: GitHub 仓库
      link: https://github.com/Rson9/MiniBot

features:
  - icon: ⚡
    title: 全栈纯 Zig 极简底座
    details: 彻底剥离 LwIP、mbedTLS、NVS、esp_driver_i2s 与 66KB 根证书包，整机压缩固件仅 1.05 MB，增量编译约 2 秒。
  - icon: 🎙️
    title: 裸机 I2S + GDMA 与自研 AI 前端
    details: 纯 Zig 直接操作 ESP32-S3 I2S0/I2S1 与 GDMA CH0 循环环，内置 5.5KB INT8 双通道 Tiny-VAD/DTD 打断与 60ms 步长离线唤醒。
  - icon: 🌐
    title: 自研事件驱动 TCP/IP + TLS 1.3
    details: 直连 Wi-Fi L2 帧，32KB PSRAM 窗口 + 乱序重组 + FreeRTOS 任务通知唤醒；TLS 1.3 优先 ChaCha20-Poly1305 并支持叶证书 Pinning。
  - icon: 📡
    title: 商业同款纯 BLE 配网 + mDNS
    details: 开机或长按 BOOT 3 秒呼出 3 分钟蓝牙配网窗口，屏幕直接显示 6 位 PIN；联网后自动关闭蓝牙释放 2.4GHz 射频，直访 minibot.local。
  - icon: 🔒
    title: 多层安全加固
    details: Web 控制台 6 位 PIN 鉴权与防爆破锁定、eFuse 芯片 ID + ChaCha20-Poly1305 KV 密文存储、硬件真随机 TCP ISN。
  - icon: 📺
    title: 极简动态表情 + 万能红外
    details: 240×240 程序化几何大眼 9 种表情平滑插值，内置 38kHz RMT 万能红外收发与主流空调/电视/风扇协议库。
---
