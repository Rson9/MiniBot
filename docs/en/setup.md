---
layout: page
title: BLE Setup
---

<script setup>
import { onMounted, ref } from 'vue'

const SVC_UUID = 0xfff0
const CHR_WRITE_UUID = 0xfff1
const CHR_STATUS_UUID = 0xfff2

const supported = ref(true)
const step = ref(1)
const statusText = ref('Disconnected')
const toast = ref('')
const scanning = ref(false)
const sending = ref(false)
const aps = ref([])
const ssid = ref('')
const pass = ref('')
const proto = ref(1)
const rtMode = ref(0)
const serverUrl = ref('')
const serverToken = ref('')
const certPin = ref('')
const wifiErr = ref('')
const connectedSsid = ref('')
const deviceIp = ref('')
const webPin = ref('')

let bleDevice = null
let chrWrite = null
let chrStatus = null
let toastTimer = null

const ERR_MAP = {
  auth_fail: 'Incorrect Wi-Fi password.',
  no_ap_found: 'Network not found (2.4GHz only).',
  timeout: 'Connection timed out.',
  beacon_timeout: 'Weak Wi-Fi signal.',
  assoc_fail: 'Association failed.',
  handshake_timeout: 'WPA handshake timed out.'
}

function showToast(msg) {
  toast.value = msg
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => { toast.value = '' }, 3200)
}

onMounted(() => {
  supported.value = typeof navigator !== 'undefined' && 'bluetooth' in navigator
})

async function writeJson(obj) {
  if (!chrWrite) throw new Error('Not connected')
  const bytes = new TextEncoder().encode(JSON.stringify(obj))
  if (chrWrite.writeValueWithoutResponse) {
    await chrWrite.writeValueWithoutResponse(bytes)
  } else {
    await chrWrite.writeValue(bytes)
  }
}

function handleNotify(e) {
  const raw = new TextDecoder().decode(e.target.value)
  let msg
  try { msg = JSON.parse(raw) } catch { return }

  if (msg.aps) {
    scanning.value = false
    aps.value = msg.aps
    return
  }
  if (msg.web_pin) webPin.value = msg.web_pin

  if (msg.state === 'connected') {
    sending.value = false
    wifiErr.value = ''
    connectedSsid.value = msg.ssid || ssid.value
    deviceIp.value = msg.ip || 'minibot.local'
    statusText.value = 'Online'
    step.value = 3
  } else if (msg.state === 'connecting') {
    sending.value = true
    wifiErr.value = ''
    statusText.value = 'Connecting...'
  } else if (msg.state === 'failed') {
    sending.value = false
    wifiErr.value = ERR_MAP[msg.err] || ('Failed: ' + (msg.err || 'unknown'))
    statusText.value = 'Failed'
    step.value = 2
  }
}

async function connectBle() {
  if (!supported.value) return
  try {
    statusText.value = 'Scanning...'
    bleDevice = await navigator.bluetooth.requestDevice({
      filters: [{ namePrefix: 'MiniBot' }, { services: [SVC_UUID] }],
      optionalServices: [SVC_UUID]
    })
    bleDevice.addEventListener('gattserverdisconnected', () => {
      chrWrite = null
      chrStatus = null
      if (step.value !== 3) {
        statusText.value = 'Disconnected'
        step.value = 1
      }
    })
    const server = await bleDevice.gatt.connect()
    const service = await server.getPrimaryService(SVC_UUID)
    chrWrite = await service.getCharacteristic(CHR_WRITE_UUID)
    chrStatus = await service.getCharacteristic(CHR_STATUS_UUID)
    await chrStatus.startNotifications()
    chrStatus.addEventListener('characteristicvaluechanged', handleNotify)

    statusText.value = 'Connected'
    step.value = 2
    await writeJson({ cmd: 'status' })
    setTimeout(() => scanWifi(), 400)
  } catch (e) {
    statusText.value = 'Disconnected'
    if (e.name !== 'NotFoundError') showToast(e.message)
  }
}

async function scanWifi() {
  if (!chrWrite) return
  scanning.value = true
  try {
    await writeJson({ cmd: 'scan' })
  } catch (e) {
    scanning.value = false
    showToast('Scan failed')
  }
}

async function sendProvision() {
  const s = ssid.value.trim()
  if (!s) { showToast('Enter Wi-Fi SSID'); return }
  const payload = { ssid: s, pass: pass.value }
  if (serverUrl.value.trim() || serverToken.value.trim()) {
    payload.server_proto = proto.value
    payload.realtime_mode = rtMode.value
  }
  if (serverUrl.value.trim()) payload.server_url = serverUrl.value.trim()
  if (serverToken.value.trim()) payload.server_token = serverToken.value.trim()
  if (certPin.value.trim()) payload.cert_sha256 = certPin.value.trim()

  wifiErr.value = ''
  sending.value = true
  try {
    await writeJson(payload)
  } catch (e) {
    sending.value = false
    showToast('Send failed')
  }
}

function copyPin() {
  if (!webPin.value) return
  navigator.clipboard.writeText(webPin.value).then(() => showToast('PIN copied'))
}
</script>

<div class="mb-wrap">
  <div class="mb-head">
    <div class="mb-badge">BLE · {{ statusText }}</div>
    <h1>BLE Setup</h1>
    <p>Configure 2.4GHz Wi-Fi and voice server for MiniBot.</p>
  </div>
  <div v-if="toast" class="mb-toast">{{ toast }}</div>
  <ClientOnly>
    <div class="mb-card">
      <div class="mb-steps">
        <span :class="{ active: step === 1, done: step > 1 }">1. Connect</span>
        <span :class="{ active: step === 2, done: step > 2 }">2. Wi-Fi</span>
        <span :class="{ active: step === 3 }">3. Done</span>
      </div>
      <div v-if="step === 1" class="mb-pane">
        <div v-if="!supported" class="mb-warn">
          Use Chrome, Edge, or Bluefy on iOS.
        </div>
        <button class="mb-btn-primary" :disabled="!supported" @click="connectBle">Connect MiniBot</button>
      </div>
      <div v-else-if="step === 2" class="mb-pane">
        <div class="mb-row-head">
          <span>Nearby Wi-Fi</span>
          <button class="mb-link-btn" :disabled="scanning" @click="scanWifi">
            {{ scanning ? 'Scanning...' : 'Refresh' }}
          </button>
        </div>
        <div v-if="aps.length" class="mb-ap-list">
          <button
            v-for="ap in aps"
            :key="ap.s"
            type="button"
            class="mb-ap-item"
            :class="{ sel: ssid === ap.s }"
            @click="ssid = ap.s"
          >
            <span class="mb-ap-name">{{ ap.s }}</span>
            <span class="mb-ap-meta">{{ ap.o ? 'Open' : 'Secured' }} · {{ ap.r }}dBm</span>
          </button>
        </div>
        <label class="mb-field">
          <span>Wi-Fi SSID</span>
          <input v-model="ssid" type="text" placeholder="2.4GHz SSID" />
        </label>
        <label class="mb-field">
          <span>Wi-Fi Password</span>
          <input v-model="pass" type="password" placeholder="Leave blank if open" />
        </label>
        <details class="mb-adv">
          <summary>Advanced</summary>
          <div class="mb-adv-body">
            <div class="mb-seg">
              <button type="button" :class="{ on: proto === 1 }" @click="proto = 1">OpenAI Realtime</button>
              <button type="button" :class="{ on: proto === 0 }" @click="proto = 0">Xiaozhi</button>
            </div>
            <div v-if="proto === 1" class="mb-seg">
              <button type="button" :class="{ on: rtMode === 0 }" @click="rtMode = 0">Pipeline</button>
              <button type="button" :class="{ on: rtMode === 1 }" @click="rtMode = 1">Full-Duplex</button>
            </div>
            <label class="mb-field">
              <span>Voice Server URL</span>
              <input v-model="serverUrl" type="text" placeholder="ws://192.168.1.8:3000/v1/realtime" />
            </label>
            <label class="mb-field">
              <span>API Key</span>
              <input v-model="serverToken" type="password" placeholder="sk-..." />
            </label>
            <label class="mb-field">
              <span>TLS Fingerprint</span>
              <input v-model="certPin" type="text" placeholder="SHA-256 (optional)" />
            </label>
          </div>
        </details>
        <div v-if="wifiErr" class="mb-err">{{ wifiErr }}</div>
        <button class="mb-btn-primary" :disabled="sending" @click="sendProvision">
          {{ sending ? 'Connecting...' : 'Connect Wi-Fi' }}
        </button>
      </div>
      <div v-else class="mb-pane">
        <div class="mb-ok">
          <strong>Connected to {{ connectedSsid || 'Wi-Fi' }}</strong>
          <span>{{ deviceIp }}</span>
        </div>
        <div v-if="webPin" class="mb-pin-box">
          <div>
            <span>Console PIN</span>
            <strong>{{ webPin }}</strong>
          </div>
          <button class="mb-btn-sm" @click="copyPin">Copy</button>
        </div>
        <a class="mb-btn-primary mb-btn-link" href="http://minibot.local/" target="_blank" rel="noopener">
          Open minibot.local
        </a>
        <div class="mb-btn-row">
          <a class="mb-btn-alt" :href="`http://${deviceIp}/`" target="_blank" rel="noopener">{{ deviceIp }}</a>
          <button class="mb-btn-alt" @click="step = chrWrite ? 2 : 1">Reconfigure</button>
        </div>
      </div>
    </div>
  </ClientOnly>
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
.mb-toast {
  margin-bottom: 14px; padding: 10px 14px; border-radius: 10px; font-size: 13px; text-align: center;
  background: var(--vp-c-brand-soft); color: var(--vp-c-brand-1); font-weight: 500;
}
.mb-card { background: var(--vp-c-bg-soft); border: 1px solid var(--vp-c-divider); border-radius: 16px; padding: 24px; }
.mb-steps {
  display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px;
  padding-bottom: 18px; margin-bottom: 20px; border-bottom: 1px solid var(--vp-c-divider);
  font-size: 12.5px; text-align: center; color: var(--vp-c-text-3);
}
.mb-steps .active { color: var(--vp-c-brand-1); font-weight: 600; }
.mb-steps .done { color: var(--vp-c-green-1); }
.mb-pane { display: flex; flex-direction: column; gap: 14px; }
.mb-row-head { display: flex; justify-content: space-between; align-items: center; font-size: 13px; color: var(--vp-c-text-2); }
.mb-link-btn { background: none; border: none; color: var(--vp-c-brand-1); font-size: 13px; font-weight: 500; cursor: pointer; padding: 4px 0; }
.mb-link-btn:disabled { opacity: 0.5; cursor: not-allowed; }
.mb-ap-list { max-height: 180px; overflow-y: auto; display: flex; flex-direction: column; gap: 6px; }
.mb-ap-item {
  display: flex; justify-content: space-between; align-items: center; width: 100%; box-sizing: border-box;
  padding: 10px 12px; border-radius: 10px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg); color: var(--vp-c-text-1); font-size: 13.5px; cursor: pointer; text-align: left;
}
.mb-ap-item.sel { border-color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft); }
.mb-ap-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.mb-ap-meta { font-size: 12px; color: var(--vp-c-text-3); flex-shrink: 0; margin-left: 8px; }
.mb-field { display: flex; flex-direction: column; gap: 6px; font-size: 13px; color: var(--vp-c-text-2); }
.mb-field input {
  width: 100%; box-sizing: border-box; padding: 10px 12px; border-radius: 10px;
  border: 1px solid var(--vp-c-divider); background: var(--vp-c-bg); color: var(--vp-c-text-1); font-size: 14px;
}
.mb-field input:focus { outline: none; border-color: var(--vp-c-brand-1); }
.mb-adv { border: 1px solid var(--vp-c-divider); border-radius: 10px; padding: 10px 12px; font-size: 13px; color: var(--vp-c-text-2); }
.mb-adv summary { cursor: pointer; font-weight: 500; }
.mb-adv-body { display: flex; flex-direction: column; gap: 12px; margin-top: 12px; }
.mb-seg { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; }
.mb-seg button {
  min-height: 38px; padding: 8px 10px; border-radius: 8px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg); color: var(--vp-c-text-2); font-size: 13px; cursor: pointer;
}
.mb-seg button.on { border-color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft); color: var(--vp-c-brand-1); font-weight: 600; }
.mb-btn-primary {
  width: 100%; min-height: 44px; box-sizing: border-box; appearance: none; border: none; border-radius: 10px;
  padding: 11px 20px; font-size: 15px; font-weight: 600;
  color: var(--vp-button-brand-text); background: var(--vp-button-brand-bg);
  cursor: pointer; display: flex; align-items: center; justify-content: center; text-decoration: none;
}
.mb-btn-primary:hover:not(:disabled) { background: var(--vp-button-brand-hover-bg); }
.mb-btn-primary:disabled { opacity: 0.55; cursor: not-allowed; }
.mb-btn-row { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.mb-btn-alt {
  display: flex; align-items: center; justify-content: center; width: 100%; min-height: 42px;
  box-sizing: border-box; border-radius: 10px; padding: 10px 14px;
  font-size: 13.5px; font-weight: 500; color: var(--vp-button-alt-text);
  background: var(--vp-button-alt-bg); border: 1px solid var(--vp-c-divider);
  text-decoration: none; cursor: pointer;
}
.mb-btn-alt:hover { background: var(--vp-button-alt-hover-bg); }
.mb-btn-sm {
  padding: 7px 14px; border-radius: 8px; border: none; font-size: 13px; font-weight: 600;
  background: var(--vp-button-brand-bg); color: var(--vp-button-brand-text); cursor: pointer;
}
.mb-ok {
  display: flex; flex-direction: column; gap: 4px; text-align: center;
  padding: 14px; border-radius: 10px; background: var(--vp-c-green-soft); color: var(--vp-c-green-1);
}
.mb-ok span { font-size: 12.5px; color: var(--vp-c-text-2); }
.mb-pin-box {
  display: flex; justify-content: space-between; align-items: center;
  padding: 12px 14px; border-radius: 10px; border: 1px solid var(--vp-c-divider); background: var(--vp-c-bg);
}
.mb-pin-box div { display: flex; flex-direction: column; gap: 2px; }
.mb-pin-box span { font-size: 12px; color: var(--vp-c-text-3); }
.mb-pin-box strong { font-size: 20px; letter-spacing: 0.14em; font-family: ui-monospace, monospace; color: var(--vp-c-text-1); }
.mb-warn {
  font-size: 13px; line-height: 1.6; color: var(--vp-c-warning-1);
  background: var(--vp-c-warning-soft); padding: 10px 14px; border-radius: 10px; text-align: center;
}
.mb-err {
  font-size: 13px; line-height: 1.6; color: var(--vp-c-danger-1);
  background: var(--vp-c-danger-soft); padding: 10px 14px; border-radius: 10px;
}
@media (max-width: 640px) {
  .mb-wrap { padding: 28px 16px 64px; }
  .mb-head h1 { font-size: 24px; }
  .mb-card { padding: 18px; }
  .mb-field input { font-size: 16px; }
  .mb-btn-row { grid-template-columns: 1fr; }
}
</style>
