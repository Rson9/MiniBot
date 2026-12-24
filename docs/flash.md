---
layout: page
title: 浏览器一键刷机
---

<script setup>
import { onMounted, ref } from 'vue'

const ready = ref(false)
const supported = ref(true)

onMounted(() => {
  supported.value = typeof navigator !== 'undefined' && 'serial' in navigator
  if (!document.querySelector('script[data-esp-web-tools]')) {
    const s = document.createElement('script')
    s.type = 'module'
    s.dataset.espWebTools = '1'
    s.src = 'https://unpkg.com/esp-web-tools@10/dist/web/install-button.js?module'
    s.onload = () => { ready.value = true }
    document.head.appendChild(s)
  } else {
    ready.value = true
  }
})
</script>

<div class="mb-flash-wrap">
  <div class="mb-flash-head">
    <div class="mb-badge">ESP32-S3-N16R8 · Pure Zig 1.0.0</div>
    <h1>浏览器一键刷机</h1>
    <p>无需安装 Zig、ESP-IDF 或 Python，连接 USB 即可直接烧录最新固件。</p>
  </div>

  <div class="mb-card">
    <div class="mb-meta">
      <div><span>固件版本</span><strong>1.0.0-pure-zig</strong></div>
      <div><span>压缩体积</span><strong>1.05 MB</strong></div>
      <div><span>烧录内容</span><strong>Boot + 分区 + 固件</strong></div>
    </div>

    <ClientOnly>
      <div class="mb-action">
        <esp-web-install-button v-if="supported" manifest="/firmware/manifest.json">
          <button slot="activate" class="mb-btn-primary">连接并一键烧录</button>
          <span slot="unsupported" class="mb-warn">请使用桌面 Chrome 或 Edge 浏览器打开</span>
          <span slot="not-allowed" class="mb-warn">需要 HTTPS 环境才能访问串口</span>
        </esp-web-install-button>
        <div v-else class="mb-warn">
          当前浏览器不支持 Web Serial（移动端暂不支持串口烧录），请在电脑端使用 Chrome / Edge 打开本页。
        </div>
        <a class="mb-btn-alt" href="/setup.html">刷完后去蓝牙配网 →</a>
      </div>
    </ClientOnly>

    <ul class="mb-tips">
      <li>使用支持数据传输的 Type-C 线连接开发板 USB 口；未识别时按住 <code>BOOT</code> 键再插线。</li>
      <li>首次刷机建议勾选「清除设备数据（Erase device）」，约 20 秒完成后自动重启。</li>
    </ul>
  </div>
</div>

<style scoped>
.mb-flash-wrap {
  max-width: 560px;
  margin: 0 auto;
  padding: 48px 20px 80px;
}
.mb-flash-head {
  text-align: center;
  margin-bottom: 28px;
}
.mb-badge {
  display: inline-block;
  font-size: 12px;
  font-weight: 600;
  color: var(--vp-c-brand-1);
  background: var(--vp-c-brand-soft);
  padding: 4px 12px;
  border-radius: 999px;
  margin-bottom: 14px;
}
.mb-flash-head h1 {
  font-size: 28px;
  font-weight: 700;
  line-height: 1.3;
  letter-spacing: -0.02em;
  color: var(--vp-c-text-1);
  margin: 0 0 10px;
}
.mb-flash-head p {
  font-size: 15px;
  color: var(--vp-c-text-2);
  margin: 0;
  line-height: 1.6;
}
.mb-card {
  background: var(--vp-c-bg-soft);
  border: 1px solid var(--vp-c-divider);
  border-radius: 16px;
  padding: 24px;
}
.mb-meta {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  gap: 10px;
  padding-bottom: 20px;
  margin-bottom: 20px;
  border-bottom: 1px solid var(--vp-c-divider);
}
.mb-meta div {
  display: flex;
  flex-direction: column;
  gap: 4px;
}
.mb-meta span {
  font-size: 12px;
  color: var(--vp-c-text-3);
}
.mb-meta strong {
  font-size: 13.5px;
  font-weight: 600;
  color: var(--vp-c-text-1);
}
.mb-action {
  display: flex;
  flex-direction: column;
  gap: 10px;
}
.mb-action esp-web-install-button {
  display: block;
  width: 100%;
}
.mb-btn-primary {
  width: 100%;
  appearance: none;
  border: none;
  border-radius: 10px;
  padding: 12px 20px;
  font-size: 15px;
  font-weight: 600;
  color: var(--vp-button-brand-text);
  background: var(--vp-button-brand-bg);
  cursor: pointer;
  transition: background 0.15s;
}
.mb-btn-primary:hover {
  background: var(--vp-button-brand-hover-bg);
}
.mb-btn-alt {
  display: block;
  width: 100%;
  text-align: center;
  border-radius: 10px;
  padding: 11px 20px;
  font-size: 14px;
  font-weight: 500;
  color: var(--vp-button-alt-text);
  background: var(--vp-button-alt-bg);
  border: 1px solid var(--vp-c-divider);
  text-decoration: none;
  transition: background 0.15s;
}
.mb-btn-alt:hover {
  background: var(--vp-button-alt-hover-bg);
}
.mb-warn {
  display: block;
  font-size: 13px;
  line-height: 1.6;
  color: var(--vp-c-warning-1);
  background: var(--vp-c-warning-soft);
  padding: 10px 14px;
  border-radius: 10px;
  text-align: center;
}
.mb-tips {
  margin: 18px 0 0;
  padding: 0 0 0 18px;
  font-size: 13px;
  line-height: 1.7;
  color: var(--vp-c-text-2);
}
.mb-tips code {
  font-size: 12px;
  padding: 1px 5px;
  border-radius: 4px;
  background: var(--vp-c-bg-mute);
}
@media (max-width: 520px) {
  .mb-flash-wrap { padding: 28px 16px 64px; }
  .mb-flash-head h1 { font-size: 24px; }
  .mb-card { padding: 18px; }
  .mb-meta { grid-template-columns: 1fr; gap: 10px; }
  .mb-meta div { flex-direction: row; justify-content: space-between; align-items: center; }
}
</style>
