<script setup>
defineProps({ en: { type: Boolean, default: false } })
</script>

<template>
  <figure class="mb-fig">
    <svg viewBox="0 0 760 360" fill="none" xmlns="http://www.w3.org/2000/svg" role="img">
      <!-- Outer ESP32-S3 chip frame -->
      <rect x="12" y="12" width="736" height="336" rx="14" class="box-bg" />
      <text x="32" y="40" class="t-title">ESP32-S3-N16R8 · Pure Zig Runtime</text>
      <text x="728" y="40" text-anchor="end" class="t-sub">16MB Flash · 8MB Octal PSRAM</text>

      <!-- Core 0 -->
      <rect x="30" y="58" width="340" height="196" rx="10" class="box-card" />
      <text x="46" y="82" class="t-head">Core 0 · {{ en ? 'Network & UI' : '网络协议栈与渲染' }}</text>

      <rect x="46" y="96" width="308" height="36" rx="7" class="box-node" />
      <text x="200" y="119" text-anchor="middle" class="t-node">{{ en ? 'Pure-Zig TLS 1.3 · WebSocket · HTTP :80 (PIN)' : '纯 Zig TLS 1.3 · WebSocket · HTTP :80 (PIN)' }}</text>

      <rect x="46" y="142" width="308" height="36" rx="7" class="box-node" />
      <text x="200" y="165" text-anchor="middle" class="t-node">{{ en ? 'Pure-Zig L2 · DHCP · DNS · mDNS · TCP (32KB OOO)' : '纯 Zig L2 · DHCP · DNS · mDNS · TCP (32KB 乱序重组)' }}</text>

      <rect x="46" y="188" width="148" height="50" rx="7" class="box-node" />
      <text x="120" y="210" text-anchor="middle" class="t-node">ST7789 240×240</text>
      <text x="120" y="227" text-anchor="middle" class="t-small">SPI2 40MHz · 30 FPS</text>

      <rect x="206" y="188" width="148" height="50" rx="7" class="box-node" />
      <text x="280" y="210" text-anchor="middle" class="t-node">BLE GATT 0xFFF0</text>
      <text x="280" y="227" text-anchor="middle" class="t-small">{{ en ? '3-min Provisioning' : '3 分钟配网窗口' }}</text>

      <!-- Core 1 -->
      <rect x="390" y="58" width="340" height="196" rx="10" class="box-card" />
      <text x="406" y="82" class="t-head">Core 1 · {{ en ? 'Real-Time Audio & Edge AI' : '实时音频与端侧 AI' }}</text>

      <rect x="406" y="96" width="308" height="36" rx="7" class="box-node" />
      <text x="560" y="119" text-anchor="middle" class="t-node">{{ en ? 'Bare-Metal I2S0 RX (16kHz) + I2S1 TX (24kHz) · GDMA' : '裸机 I2S0 采麦 (16k) + I2S1 播音 (24k) · GDMA' }}</text>

      <rect x="406" y="142" width="308" height="36" rx="7" class="box-node" />
      <text x="560" y="165" text-anchor="middle" class="t-node">{{ en ? 'DSP Front-End · HPF · 160ms RefRing · NLMS AEC' : '声学前端 · HPF 去直流 · 160ms 对齐 · NLMS 回声消除' }}</text>

      <rect x="406" y="188" width="148" height="50" rx="7" class="box-accent" />
      <text x="480" y="210" text-anchor="middle" class="t-accent">Tiny-VAD + DTD</text>
      <text x="480" y="227" text-anchor="middle" class="t-accent-sub">5.5KB INT8 · &lt;0.6ms</text>

      <rect x="566" y="188" width="148" height="50" rx="7" class="box-node" />
      <text x="640" y="210" text-anchor="middle" class="t-node">{{ en ? 'Offline KWS + DTW' : '离线唤醒 KWS + DTW' }}</text>
      <text x="640" y="227" text-anchor="middle" class="t-small">4KB INT8 · 60ms stride</text>

      <!-- Bottom Hardware / Storage Layer -->
      <rect x="30" y="270" width="224" height="60" rx="8" class="box-card" />
      <text x="142" y="295" text-anchor="middle" class="t-node">{{ en ? 'Power-Safe A/B Flash KV' : 'A/B 双区掉电安全 KV' }}</text>
      <text x="142" y="314" text-anchor="middle" class="t-small">eFuse + ChaCha20-Poly1305</text>

      <rect x="268" y="270" width="224" height="60" rx="8" class="box-card" />
      <text x="380" y="295" text-anchor="middle" class="t-node">{{ en ? 'Bare-Metal HAL (src/hal/)' : '纯 Zig 裸机外设 (src/hal/)' }}</text>
      <text x="380" y="314" text-anchor="middle" class="t-small">GPIO · SPI · RMT 38kHz · TRNG</text>

      <rect x="506" y="270" width="224" height="60" rx="8" class="box-card" />
      <text x="618" y="295" text-anchor="middle" class="t-node">{{ en ? 'Minimal FFI (idf_min.zig)' : '最小 FFI 胶水 (idf_min.zig)' }}</text>
      <text x="618" y="314" text-anchor="middle" class="t-small">Wi-Fi/BLE PHY · FreeRTOS · ~180 LOC</text>
    </svg>

    <!-- Firmware size comparison bar chart -->
    <div class="mb-bars">
      <div class="mb-bar-row">
        <div class="mb-bar-lbl">
          <span>{{ en ? 'Before (ESP-IDF + LwIP + mbedTLS + NVS)' : '重构前 (ESP-IDF + LwIP + mbedTLS + NVS)' }}</span>
          <strong>1.96 MB</strong>
        </div>
        <div class="mb-track"><div class="mb-fill muted" style="width: 100%"></div></div>
      </div>
      <div class="mb-bar-row">
        <div class="mb-bar-lbl">
          <span>{{ en ? 'After (Pure Zig Uncompressed)' : '重构后 (纯 Zig 未压缩固件)' }}</span>
          <strong>1.73 MB</strong>
        </div>
        <div class="mb-track"><div class="mb-fill mid" style="width: 88%"></div></div>
      </div>
      <div class="mb-bar-row">
        <div class="mb-bar-lbl">
          <span>{{ en ? 'After (Compressed Flash Image)' : '重构后 (实机压缩烧录镜像)' }}</span>
          <strong>1.05 MB</strong>
        </div>
        <div class="mb-track"><div class="mb-fill solid" style="width: 53.5%"></div></div>
      </div>
    </div>
  </figure>
</template>

<style scoped>
.mb-fig { margin: 20px 0 28px; display: flex; flex-direction: column; gap: 16px; }
svg { width: 100%; height: auto; display: block; }
.box-bg { fill: var(--vp-c-bg-soft); stroke: var(--vp-c-border); stroke-width: 1.2; }
.box-card { fill: var(--vp-c-bg); stroke: var(--vp-c-border); stroke-width: 1; }
.box-node { fill: var(--vp-c-bg-soft); stroke: var(--vp-c-divider); stroke-width: 1; }
.box-accent { fill: var(--vp-button-brand-bg); stroke: none; }
.t-title { fill: var(--vp-c-text-1); font-size: 14px; font-weight: 700; font-family: var(--vp-font-family-base); }
.t-sub { fill: var(--vp-c-text-3); font-size: 12px; font-family: var(--vp-font-family-mono); }
.t-head { fill: var(--vp-c-text-1); font-size: 13px; font-weight: 600; font-family: var(--vp-font-family-base); }
.t-node { fill: var(--vp-c-text-1); font-size: 11.5px; font-weight: 500; font-family: var(--vp-font-family-base); }
.t-small { fill: var(--vp-c-text-3); font-size: 10.5px; font-family: var(--vp-font-family-mono); }
.t-accent { fill: var(--vp-button-brand-text); font-size: 12px; font-weight: 600; font-family: var(--vp-font-family-base); }
.t-accent-sub { fill: var(--vp-button-brand-text); opacity: 0.8; font-size: 10.5px; font-family: var(--vp-font-family-mono); }

.mb-bars {
  padding: 16px 18px; border-radius: 12px; border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg-soft); display: flex; flex-direction: column; gap: 12px;
}
.mb-bar-row { display: flex; flex-direction: column; gap: 6px; }
.mb-bar-lbl { display: flex; justify-content: space-between; font-size: 12.5px; color: var(--vp-c-text-2); }
.mb-bar-lbl strong { color: var(--vp-c-text-1); font-family: var(--vp-font-family-mono); }
.mb-track { height: 8px; border-radius: 999px; background: var(--vp-c-bg-mute); overflow: hidden; }
.mb-fill { height: 100%; border-radius: 999px; }
.mb-fill.muted { background: var(--vp-c-text-3); opacity: 0.45; }
.mb-fill.mid { background: var(--vp-c-text-2); opacity: 0.7; }
.mb-fill.solid { background: var(--vp-c-text-1); }
</style>
