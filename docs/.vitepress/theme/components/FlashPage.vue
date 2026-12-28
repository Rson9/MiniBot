<script setup>
import { onMounted, ref } from 'vue'

const props = defineProps({ en: { type: Boolean, default: false } })

const ready = ref(false)
const supported = ref(true)
const loadErr = ref('')

onMounted(async () => {
  supported.value = typeof navigator !== 'undefined' && 'serial' in navigator
  if (!supported.value) return
  try {
    await import('esp-web-tools')
    ready.value = true
  } catch {
    loadErr.value = props.en
      ? 'Failed to load flasher. Please refresh.'
      : '刷机组件加载失败，请刷新重试。'
  }
})
</script>

<template>
  <div class="tool-page">
    <header class="tool-header">
      <div class="tool-eyebrow">
        <span class="tool-dot"></span>
        <span>Web Serial · ESP32-S3-N16R8</span>
      </div>
      <h1>{{ en ? 'Web Flasher' : '一键刷机' }}</h1>
      <p>{{ en ? 'Connect via USB and flash the latest pure-Zig firmware directly in your browser.' : 'USB 连接开发板，在浏览器直接烧录最新纯 Zig 固件。' }}</p>
    </header>

    <section class="tool-panel">
      <div class="spec-grid">
        <div class="spec-item">
          <span class="spec-label">{{ en ? 'Firmware' : '固件版本' }}</span>
          <strong class="spec-val">v1.0.0</strong>
        </div>
        <div class="spec-item">
          <span class="spec-label">{{ en ? 'Image Size' : '压缩体积' }}</span>
          <strong class="spec-val">1.05 MB</strong>
        </div>
        <div class="spec-item">
          <span class="spec-label">{{ en ? 'Target' : '目标芯片' }}</span>
          <strong class="spec-val">ESP32-S3</strong>
        </div>
      </div>

      <ClientOnly>
        <div class="panel-body">
          <div v-if="!supported" class="notice">
            {{ en ? 'Web Serial requires desktop Chrome or Edge.' : '当前浏览器不支持 Web Serial，请使用桌面端 Chrome 或 Edge。' }}
          </div>
          <div v-else-if="loadErr" class="notice">{{ loadErr }}</div>
          <div v-else class="action-group">
            <button v-if="!ready" class="btn-solid" disabled>
              {{ en ? 'Loading...' : '加载中...' }}
            </button>
            <esp-web-install-button v-else manifest="/firmware/manifest.json">
              <button slot="activate" class="btn-solid">
                {{ en ? 'Connect & Flash' : '连接并烧录' }}
              </button>
            </esp-web-install-button>
            <a class="btn-outline" :href="en ? '/en/setup' : '/setup'">
              {{ en ? 'BLE Setup' : '蓝牙配网' }}
            </a>
          </div>
        </div>
      </ClientOnly>
    </section>

    <footer class="tool-foot">
      <a :href="en ? '/en/guide/getting-started' : '/guide/getting-started'">
        {{ en ? '← Back to Quick Start' : '← 返回快速上手' }}
      </a>
      <a :href="en ? '/en/setup' : '/setup'">
        {{ en ? 'Next: BLE Setup →' : '下一步：蓝牙配网 →' }}
      </a>
    </footer>
  </div>
</template>

<style scoped>
.tool-page {
  max-width: 640px;
  margin: 0 auto;
  padding: 56px 24px 88px;
}
.tool-header {
  padding-bottom: 24px;
  margin-bottom: 24px;
  border-bottom: 1px solid var(--vp-c-divider);
}
.tool-eyebrow {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  color: var(--vp-c-text-3);
  margin-bottom: 12px;
}
.tool-dot {
  width: 6px;
  height: 6px;
  border-radius: 50%;
  background: var(--vp-c-text-1);
}
.tool-header h1 {
  font-size: 32px;
  font-weight: 700;
  line-height: 1.25;
  letter-spacing: -0.025em;
  color: var(--vp-c-text-1);
  margin: 0 0 8px;
}
.tool-header p {
  font-size: 15px;
  line-height: 1.6;
  color: var(--vp-c-text-2);
  margin: 0;
}
.tool-panel {
  border: 1px solid var(--vp-c-border);
  border-radius: 12px;
  background: var(--vp-c-bg-soft);
  overflow: hidden;
}
.spec-grid {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  border-bottom: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg);
}
.spec-item {
  padding: 16px 20px;
  display: flex;
  flex-direction: column;
  gap: 4px;
  border-right: 1px solid var(--vp-c-divider);
}
.spec-item:last-child {
  border-right: none;
}
.spec-label {
  font-size: 12px;
  color: var(--vp-c-text-3);
}
.spec-val {
  font-family: var(--vp-font-family-mono);
  font-size: 14px;
  font-weight: 600;
  color: var(--vp-c-text-1);
}
.panel-body {
  padding: 20px;
}
.action-group {
  display: grid;
  grid-template-columns: 1fr auto;
  gap: 10px;
}
.action-group esp-web-install-button {
  display: block;
  width: 100%;
}
.btn-solid {
  width: 100%;
  min-height: 42px;
  padding: 0 20px;
  border: 1px solid transparent;
  border-radius: 10px;
  background: var(--vp-button-brand-bg);
  color: var(--vp-button-brand-text);
  font-size: 14px;
  font-weight: 500;
  cursor: pointer;
  transition: background 0.15s;
}
.btn-solid:hover:not(:disabled) {
  background: var(--vp-button-brand-hover-bg);
}
.btn-solid:disabled {
  opacity: 0.55;
  cursor: not-allowed;
}
.btn-outline {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-height: 42px;
  padding: 0 18px;
  border: 1px solid var(--vp-c-border);
  border-radius: 10px;
  background: var(--vp-c-bg);
  color: var(--vp-c-text-1);
  font-size: 14px;
  font-weight: 500;
  text-decoration: none;
  white-space: nowrap;
  transition: border-color 0.15s, background 0.15s;
}
.btn-outline:hover {
  border-color: var(--vp-c-text-3);
  background: var(--vp-c-bg-mute);
}
.notice {
  padding: 12px 14px;
  border-radius: 10px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
  font-size: 13.5px;
  color: var(--vp-c-text-2);
}
.tool-foot {
  margin-top: 20px;
  display: flex;
  justify-content: space-between;
  font-size: 13px;
}
.tool-foot a {
  color: var(--vp-c-text-2);
  text-decoration: none;
  transition: color 0.15s;
}
.tool-foot a:hover {
  color: var(--vp-c-text-1);
}
@media (max-width: 640px) {
  .tool-page { padding: 32px 16px 64px; }
  .tool-header h1 { font-size: 26px; }
  .spec-grid { grid-template-columns: 1fr; }
  .spec-item {
    flex-direction: row;
    justify-content: space-between;
    align-items: center;
    padding: 12px 16px;
    border-right: none;
    border-bottom: 1px solid var(--vp-c-divider);
  }
  .spec-item:last-child { border-bottom: none; }
  .panel-body { padding: 16px; }
  .action-group { grid-template-columns: 1fr; }
}
</style>
