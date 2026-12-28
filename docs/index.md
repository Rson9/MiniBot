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
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>'
    title: 纯 Zig 极简底座
    details: 压缩固件仅 1.05 MB，增量编译约 2 秒。
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3Z"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><line x1="12" y1="19" x2="12" y2="22"/></svg>'
    title: 裸机音频与端侧 AI
    details: 裸机 I2S/GDMA，内置 5.5KB INT8 打断检测与离线唤醒。
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/></svg>'
    title: 自研 TCP/IP + TLS 1.3
    details: 直连 Wi-Fi L2 帧，支持乱序重组、ChaCha20-Poly1305 与证书 Pinning。
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="m7 7 10 10-5 5V2l5 5L7 17"/></svg>'
    title: 蓝牙配网 + mDNS
    details: 浏览器蓝牙扫描 Wi-Fi 配网，联网后直访 minibot.local。
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect width="18" height="11" x="3" y="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>'
    title: 硬件级加密与鉴权
    details: 6 位随机 Web PIN 鉴权，eFuse 密钥加密存储敏感配置。
  - icon: '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect width="20" height="14" x="2" y="5" rx="4"/><line x1="9" y1="10" x2="9" y2="14"/><line x1="15" y1="10" x2="15" y2="14"/></svg>'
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
