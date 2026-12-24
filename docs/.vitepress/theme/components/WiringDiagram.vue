<script setup>
defineProps({ en: { type: Boolean, default: false } })
</script>

<template>
  <figure class="mb-fig">
    <svg viewBox="0 0 760 310" fill="none" xmlns="http://www.w3.org/2000/svg" role="img">
      <rect x="12" y="12" width="736" height="286" rx="14" class="box-bg" />

      <!-- Center MCU -->
      <rect x="290" y="42" width="180" height="226" rx="12" class="box-mcu" />
      <text x="380" y="142" text-anchor="middle" class="t-mcu">ESP32-S3</text>
      <text x="380" y="162" text-anchor="middle" class="t-mcu-sub">N16R8 · 16MB / 8MB</text>

      <!-- Left side modules -->
      <!-- ST7789 -->
      <rect x="34" y="42" width="194" height="96" rx="10" class="box-card" />
      <text x="48" y="66" class="t-head">ST7789 1.54" SPI</text>
      <text x="48" y="86" class="t-pin">SCL / SDA → GPIO 12 / 11</text>
      <text x="48" y="104" class="t-pin">CS / DC / RES → 10 / 13 / 14</text>
      <text x="48" y="122" class="t-pin">BLK (PWM) → GPIO 9 · 3.3V</text>
      <line x1="228" y1="90" x2="290" y2="90" class="wire" />
      <circle cx="290" cy="90" r="3.5" class="dot" />

      <!-- I2S Mic -->
      <rect x="34" y="154" width="194" height="54" rx="10" class="box-card" />
      <text x="48" y="176" class="t-head">{{ en ? 'I2S Mic (INMP441)' : 'I2S 麦克风 (INMP441)' }}</text>
      <text x="48" y="195" class="t-pin">SCK/WS/SD → GPIO 4 / 5 / 6</text>
      <line x1="228" y1="181" x2="290" y2="181" class="wire" />
      <circle cx="290" cy="181" r="3.5" class="dot" />

      <!-- Touch -->
      <rect x="34" y="222" width="194" height="46" rx="10" class="box-card" />
      <text x="48" y="242" class="t-head">{{ en ? 'Touch & BOOT' : '触摸与按键' }}</text>
      <text x="48" y="259" class="t-pin">TTP223 → GPIO 2 · BOOT → 0</text>
      <line x1="228" y1="245" x2="290" y2="245" class="wire" />
      <circle cx="290" cy="245" r="3.5" class="dot" />

      <!-- Right side modules -->
      <!-- I2S Amp -->
      <rect x="532" y="42" width="194" height="72" rx="10" class="box-card" />
      <text x="546" y="66" class="t-head">{{ en ? 'I2S Amp (MAX98357A)' : 'I2S 功放 (MAX98357A)' }}</text>
      <text x="546" y="86" class="t-pin">BCLK / LRC → GPIO 15 / 16</text>
      <text x="546" y="103" class="t-pin">DIN → GPIO 7 · 4Ω 3W</text>
      <line x1="470" y1="78" x2="532" y2="78" class="wire" />
      <circle cx="470" cy="78" r="3.5" class="dot" />

      <!-- IR TX -->
      <rect x="532" y="132" width="194" height="60" rx="10" class="box-card" />
      <text x="546" y="155" class="t-head">{{ en ? 'IR Blaster (38kHz)' : '红外发射 (38kHz)' }}</text>
      <text x="546" y="176" class="t-pin">DAT → GPIO 17 · 5V</text>
      <line x1="470" y1="162" x2="532" y2="162" class="wire" />
      <circle cx="470" cy="162" r="3.5" class="dot" />

      <!-- IR RX -->
      <rect x="532" y="208" width="194" height="60" rx="10" class="box-card" />
      <text x="546" y="231" class="t-head">{{ en ? 'IR Receiver (VS1838B)' : '红外接收 (VS1838B)' }}</text>
      <text x="546" y="252" class="t-pin">DAT → GPIO 18 · 3.3V</text>
      <line x1="470" y1="238" x2="532" y2="238" class="wire" />
      <circle cx="470" cy="238" r="3.5" class="dot" />
    </svg>
  </figure>
</template>

<style scoped>
.mb-fig { margin: 20px 0 28px; }
svg { width: 100%; height: auto; display: block; }
.box-bg { fill: var(--vp-c-bg-soft); stroke: var(--vp-c-border); stroke-width: 1.2; }
.box-card { fill: var(--vp-c-bg); stroke: var(--vp-c-border); stroke-width: 1; }
.box-mcu { fill: var(--vp-button-brand-bg); }
.t-mcu { fill: var(--vp-button-brand-text); font-size: 18px; font-weight: 700; font-family: var(--vp-font-family-base); }
.t-mcu-sub { fill: var(--vp-button-brand-text); opacity: 0.78; font-size: 11px; font-family: var(--vp-font-family-mono); }
.t-head { fill: var(--vp-c-text-1); font-size: 12.5px; font-weight: 600; font-family: var(--vp-font-family-base); }
.t-pin { fill: var(--vp-c-text-2); font-size: 11px; font-family: var(--vp-font-family-mono); }
.wire { stroke: var(--vp-c-text-3); stroke-width: 1.5; stroke-dasharray: 4 3; }
.dot { fill: var(--vp-c-text-1); }
</style>
