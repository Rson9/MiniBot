<script setup>
defineProps({ en: { type: Boolean, default: false } })
</script>

<template>
  <figure class="mb-fig">
    <svg viewBox="0 0 760 190" fill="none" xmlns="http://www.w3.org/2000/svg" role="img">
      <rect x="12" y="12" width="736" height="166" rx="14" class="box-bg" />

      <!-- Step 1: Browser BLE -->
      <rect x="30" y="42" width="150" height="106" rx="10" class="box-card" />
      <text x="105" y="74" text-anchor="middle" class="t-head">{{ en ? '1. Web BLE' : '1. 浏览器配网' }}</text>
      <text x="105" y="96" text-anchor="middle" class="t-small">GATT 0xFFF0</text>
      <text x="105" y="114" text-anchor="middle" class="t-small">0xFFF1 Write</text>
      <text x="105" y="132" text-anchor="middle" class="t-small">0xFFF2 Notify</text>

      <!-- Arrow 1->2 -->
      <line x1="180" y1="95" x2="218" y2="95" class="arrow" />
      <polygon points="218,91 226,95 218,99" class="arrow-head" />

      <!-- Step 2: MiniBot -->
      <rect x="228" y="42" width="166" height="106" rx="10" class="box-accent" />
      <text x="311" y="74" text-anchor="middle" class="t-accent">2. MiniBot</text>
      <text x="311" y="96" text-anchor="middle" class="t-accent-sub">eFuse ChaCha20 KV</text>
      <text x="311" y="114" text-anchor="middle" class="t-accent-sub">mDNS minibot.local</text>
      <text x="311" y="132" text-anchor="middle" class="t-accent-sub">{{ en ? 'BLE Off in 5s' : '联网 5s 自动关蓝牙' }}</text>

      <!-- Arrow 2->3 -->
      <line x1="394" y1="95" x2="432" y2="95" class="arrow" />
      <polygon points="432,91 440,95 432,99" class="arrow-head" />

      <!-- Step 3: TLS 1.3 + WS -->
      <rect x="442" y="42" width="128" height="106" rx="10" class="box-card" />
      <text x="506" y="74" text-anchor="middle" class="t-head">3. TLS 1.3</text>
      <text x="506" y="96" text-anchor="middle" class="t-small">ChaCha20-Poly1305</text>
      <text x="506" y="114" text-anchor="middle" class="t-small">Cert SHA-256 Pin</text>
      <text x="506" y="132" text-anchor="middle" class="t-small">RFC 6455 WS</text>

      <!-- Arrow 3->4 -->
      <line x1="570" y1="95" x2="604" y2="95" class="arrow" />
      <polygon points="604,91 612,95 604,99" class="arrow-head" />

      <!-- Step 4: Voice Backends -->
      <rect x="614" y="42" width="116" height="48" rx="8" class="box-card" />
      <text x="672" y="64" text-anchor="middle" class="t-head">OpenAI Realtime</text>
      <text x="672" y="80" text-anchor="middle" class="t-small">PCM16 · Tools</text>

      <rect x="614" y="100" width="116" height="48" rx="8" class="box-card" />
      <text x="672" y="122" text-anchor="middle" class="t-head">{{ en ? 'Xiaozhi' : '小智协议' }}</text>
      <text x="672" y="138" text-anchor="middle" class="t-small">Opus · MCP</text>
    </svg>
  </figure>
</template>

<style scoped>
.mb-fig { margin: 20px 0 28px; }
svg { width: 100%; height: auto; display: block; }
.box-bg { fill: var(--vp-c-bg-soft); stroke: var(--vp-c-border); stroke-width: 1.2; }
.box-card { fill: var(--vp-c-bg); stroke: var(--vp-c-border); stroke-width: 1; }
.box-accent { fill: var(--vp-button-brand-bg); }
.t-head { fill: var(--vp-c-text-1); font-size: 12px; font-weight: 600; font-family: var(--vp-font-family-base); }
.t-small { fill: var(--vp-c-text-2); font-size: 10.5px; font-family: var(--vp-font-family-mono); }
.t-accent { fill: var(--vp-button-brand-text); font-size: 12.5px; font-weight: 600; font-family: var(--vp-font-family-base); }
.t-accent-sub { fill: var(--vp-button-brand-text); opacity: 0.82; font-size: 10.5px; font-family: var(--vp-font-family-mono); }
.arrow { stroke: var(--vp-c-text-2); stroke-width: 1.5; }
.arrow-head { fill: var(--vp-c-text-2); }
</style>
