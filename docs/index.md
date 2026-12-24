---
layout: home

hero:
  name: MiniBot
  text: 纯 Zig ESP32-S3 AI 语音桌宠
  tagline: 零 LwIP · 零 mbedTLS · 零 NVS，全栈纯 Zig 实现。
  actions:
    - theme: brand
      text: 快速上手
      link: /guide/getting-started
    - theme: alt
      text: GitHub
      link: https://github.com/Rson9/MiniBot

features:
  - icon: ⚡
    title: 纯 Zig 极简底座
    details: 压缩固件仅 1.05 MB，增量编译约 2 秒。
  - icon: 🎙️
    title: 裸机音频与端侧 AI
    details: 裸机 I2S/GDMA，内置 5.5KB INT8 打断检测与离线唤醒。
  - icon: 🌐
    title: 自研 TCP/IP + TLS 1.3
    details: 直连 Wi-Fi L2 帧，支持乱序重组、ChaCha20-Poly1305 与证书 Pinning。
  - icon: 📡
    title: 蓝牙配网 + mDNS
    details: 浏览器蓝牙扫描 Wi-Fi 配网，联网后直访 minibot.local。
  - icon: 🔒
    title: 硬件级加密与鉴权
    details: 6 位随机 Web PIN 鉴权，eFuse 密钥加密存储敏感配置。
  - icon: 📺
    title: 动态表情 + 万能红外
    details: 240×240 程序化大眼表情，内置主流空调、电视与风扇红外库。
---

<div class="mb-tools">
  <a class="mb-tool" href="/flash">
    <strong>一键刷机</strong>
    <span>USB 直连烧录固件</span>
  </a>
  <a class="mb-tool" href="/setup">
    <strong>蓝牙配网</strong>
    <span>配置 Wi-Fi 与语音服务</span>
  </a>
</div>

<style scoped>
.mb-tools {
  max-width: 1152px; margin: 48px auto 0; padding: 0 24px;
  display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px;
}
.mb-tool {
  display: flex; flex-direction: column; gap: 4px; padding: 20px 24px;
  border-radius: 12px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg-soft); text-decoration: none;
  transition: border-color 0.2s, background 0.2s;
}
.mb-tool:hover { border-color: var(--vp-c-brand-1); }
.mb-tool strong { font-size: 16px; font-weight: 600; color: var(--vp-c-text-1); }
.mb-tool span { font-size: 14px; color: var(--vp-c-text-2); }
@media (max-width: 640px) {
  .mb-tools { grid-template-columns: 1fr; padding: 0 16px; margin-top: 32px; }
}
</style>
