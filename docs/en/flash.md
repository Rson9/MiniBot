---
layout: page
title: Web Flasher
---

<script setup>
import { onMounted, ref } from 'vue'

const ready = ref(false)
const supported = ref(true)
const loadErr = ref('')

onMounted(async () => {
  supported.value = typeof navigator !== 'undefined' && 'serial' in navigator
  if (!supported.value) return
  try {
    await import('esp-web-tools')
    ready.value = true
  } catch (e) {
    loadErr.value = 'Failed to load flasher component. Please refresh.'
  }
})
</script>

<div class="mb-wrap">
  <div class="mb-head">
    <div class="mb-badge">ESP32-S3-N16R8 · v1.0.0</div>
    <h1>Web Flasher</h1>
    <p>Connect via USB and flash the latest firmware in your browser.</p>
  </div>
  <div class="mb-card">
    <div class="mb-meta">
      <div><span>Version</span><strong>1.0.0</strong></div>
      <div><span>Size</span><strong>1.05 MB</strong></div>
      <div><span>Chip</span><strong>ESP32-S3</strong></div>
    </div>
    <ClientOnly>
      <div class="mb-action">
        <template v-if="!supported">
          <div class="mb-warn">Please open in desktop Chrome or Edge.</div>
        </template>
        <template v-else-if="loadErr">
          <div class="mb-warn">{{ loadErr }}</div>
        </template>
        <template v-else-if="!ready">
          <button class="mb-btn-primary" disabled>Loading...</button>
        </template>
        <esp-web-install-button v-else manifest="/firmware/manifest.json">
          <button slot="activate" class="mb-btn-primary">Connect &amp; Flash</button>
        </esp-web-install-button>
        <a class="mb-btn-alt" href="/en/setup">BLE Setup</a>
      </div>
    </ClientOnly>
  </div>
</div>

<style scoped>
.mb-wrap { max-width: 520px; margin: 0 auto; padding: 48px 20px 80px; }
.mb-head { text-align: center; margin-bottom: 28px; }
.mb-badge {
  display: inline-block; font-size: 12px; font-weight: 600;
  color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft);
  padding: 4px 12px; border-radius: 999px; margin-bottom: 14px;
}
.mb-head h1 { font-size: 28px; font-weight: 700; line-height: 1.3; letter-spacing: -0.02em; color: var(--vp-c-text-1); margin: 0 0 8px; }
.mb-head p { font-size: 15px; color: var(--vp-c-text-2); margin: 0; line-height: 1.6; }
.mb-card { background: var(--vp-c-bg-soft); border: 1px solid var(--vp-c-divider); border-radius: 16px; padding: 24px; }
.mb-meta { display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; padding-bottom: 20px; margin-bottom: 20px; border-bottom: 1px solid var(--vp-c-divider); }
.mb-meta div { display: flex; flex-direction: column; gap: 4px; }
.mb-meta span { font-size: 12px; color: var(--vp-c-text-3); }
.mb-meta strong { font-size: 14px; font-weight: 600; color: var(--vp-c-text-1); }
.mb-action { display: flex; flex-direction: column; gap: 10px; }
.mb-action esp-web-install-button { display: block; width: 100%; }
.mb-btn-primary {
  width: 100%; min-height: 44px; appearance: none; border: none; border-radius: 10px;
  padding: 11px 20px; font-size: 15px; font-weight: 600;
  color: var(--vp-button-brand-text); background: var(--vp-button-brand-bg);
  cursor: pointer; transition: background 0.15s;
}
.mb-btn-primary:hover:not(:disabled) { background: var(--vp-button-brand-hover-bg); }
.mb-btn-primary:disabled { opacity: 0.6; cursor: not-allowed; }
.mb-btn-alt {
  display: flex; align-items: center; justify-content: center; width: 100%; min-height: 44px;
  border-radius: 10px; padding: 10px 20px; font-size: 14px; font-weight: 500;
  color: var(--vp-button-alt-text); background: var(--vp-button-alt-bg);
  border: 1px solid var(--vp-c-divider); text-decoration: none; transition: background 0.15s;
}
.mb-btn-alt:hover { background: var(--vp-button-alt-hover-bg); }
.mb-warn {
  font-size: 13px; line-height: 1.6; color: var(--vp-c-warning-1);
  background: var(--vp-c-warning-soft); padding: 10px 14px; border-radius: 10px; text-align: center;
}
@media (max-width: 640px) {
  .mb-wrap { padding: 28px 16px 64px; }
  .mb-head h1 { font-size: 24px; }
  .mb-card { padding: 18px; }
  .mb-meta { grid-template-columns: 1fr; gap: 8px; }
  .mb-meta div { flex-direction: row; justify-content: space-between; align-items: center; }
}
</style>
