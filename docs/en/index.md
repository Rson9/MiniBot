---
layout: home

hero:
  name: MiniBot
  text: Pure-Zig ESP32-S3 AI Voice Pet
  tagline: Zero LwIP · Zero mbedTLS · Zero NVS. Full-stack pure Zig firmware.
  actions:
    - theme: brand
      text: Quick Start
      link: /en/guide/getting-started
    - theme: alt
      text: GitHub
      link: https://github.com/Rson9/MiniBot

features:
  - icon: ⚡
    title: Minimal Pure-Zig Base
    details: 1.05 MB compressed firmware, ~2s incremental builds.
  - icon: 🎙️
    title: Bare-Metal Audio & Edge AI
    details: Bare-metal I2S/GDMA with 5.5 KB INT8 barge-in detection and offline wake word.
  - icon: 🌐
    title: Custom TCP/IP + TLS 1.3
    details: Direct Wi-Fi L2 frames, out-of-order TCP, ChaCha20-Poly1305 & cert pinning.
  - icon: 📡
    title: BLE Setup + mDNS
    details: Provision Wi-Fi via Web Bluetooth and access locally at minibot.local.
  - icon: 🔒
    title: Hardware-Backed Security
    details: 6-digit random Web PIN auth and eFuse-encrypted KV storage.
  - icon: 📺
    title: Procedural Face + IR Control
    details: 240×240 animated eyes with 38kHz RMT IR blaster for AC, TV & fans.
---

<div class="mb-tools">
  <a class="mb-tool" href="/en/flash">
    <strong>Web Flasher</strong>
    <span>Flash firmware over USB</span>
  </a>
  <a class="mb-tool" href="/en/setup">
    <strong>BLE Setup</strong>
    <span>Configure Wi-Fi &amp; voice server</span>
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
