<script setup>
import { computed, onMounted, ref } from 'vue'

const props = defineProps({ en: { type: Boolean, default: false } })

const SVC_UUID = 0xfff0
const CHR_WRITE_UUID = 0xfff1
const CHR_STATUS_UUID = 0xfff2

const supported = ref(true)
const step = ref(1)
const connState = ref('idle') // idle | scanning | connected | connecting | online | failed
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
const prefilled = ref(false)
const wifiErr = ref('')
const connectedSsid = ref('')
const deviceIp = ref('')
const webPin = ref('')

let bleDevice = null
let chrWrite = null
let chrStatus = null
let toastTimer = null

const statusLabel = computed(() => {
  const m = props.en
    ? { idle: 'Disconnected', scanning: 'Scanning', connected: 'Connected', connecting: 'Connecting', online: 'Online', failed: 'Failed' }
    : { idle: '未连接', scanning: '搜索中', connected: '已连接', connecting: '配网中', online: '已联网', failed: '连接失败' }
  return m[connState.value] || m.idle
})

function errText(code) {
  const zh = {
    auth_fail: 'Wi-Fi 密码错误',
    no_ap_found: '未找到该网络（仅支持 2.4GHz）',
    timeout: '连接超时',
    beacon_timeout: '信号过弱',
    assoc_fail: '关联失败',
    handshake_timeout: '握手超时'
  }
  const en = {
    auth_fail: 'Incorrect Wi-Fi password',
    no_ap_found: 'Network not found (2.4GHz only)',
    timeout: 'Connection timed out',
    beacon_timeout: 'Weak Wi-Fi signal',
    assoc_fail: 'Association failed',
    handshake_timeout: 'WPA handshake timed out'
  }
  const map = props.en ? en : zh
  return map[code] || (props.en ? `Failed: ${code || 'unknown'}` : `连接失败：${code || '未知错误'}`)
}

function showToast(msg) {
  toast.value = msg
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => { toast.value = '' }, 2800)
}

onMounted(() => {
  supported.value = typeof navigator !== 'undefined' && 'bluetooth' in navigator
  if (typeof window === 'undefined') return

  const q = new URLSearchParams(window.location.search)
  const h = new URLSearchParams(window.location.hash.replace(/^#/, ''))
  let hit = false

  const url = (q.get('server_url') || '').trim()
  if (/^wss?:\/\//i.test(url)) {
    serverUrl.value = url
    hit = true
  }
  const p = q.get('server_proto')
  if (p === '0' || p === '1') {
    proto.value = Number(p)
    hit = true
  }
  const m = q.get('realtime_mode')
  if (m === '0' || m === '1') {
    rtMode.value = Number(m)
    hit = true
  }
  const pin = (q.get('cert_sha256') || '').trim()
  if (/^[0-9a-fA-F]{64}$/.test(pin)) {
    certPin.value = pin.toLowerCase()
    hit = true
  }
  const tok = (h.get('server_token') || h.get('token') || '').trim()
  if (tok) {
    serverToken.value = tok
    hit = true
    window.history.replaceState(null, '', window.location.pathname + window.location.search)
  }
  prefilled.value = hit
})

async function writeJson(obj) {
  if (!chrWrite) throw new Error('BLE not connected')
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
    connState.value = 'online'
    step.value = 3
  } else if (msg.state === 'connecting') {
    sending.value = true
    wifiErr.value = ''
    connState.value = 'connecting'
  } else if (msg.state === 'failed') {
    sending.value = false
    wifiErr.value = errText(msg.err)
    connState.value = 'failed'
    step.value = 2
  }
}

async function connectBle() {
  if (!supported.value) return
  try {
    connState.value = 'scanning'
    bleDevice = await navigator.bluetooth.requestDevice({
      filters: [{ namePrefix: 'MiniBot' }, { services: [SVC_UUID] }],
      optionalServices: [SVC_UUID]
    })
    bleDevice.addEventListener('gattserverdisconnected', () => {
      chrWrite = null
      chrStatus = null
      if (step.value !== 3) {
        connState.value = 'idle'
        step.value = 1
      }
    })
    const server = await bleDevice.gatt.connect()
    const service = await server.getPrimaryService(SVC_UUID)
    chrWrite = await service.getCharacteristic(CHR_WRITE_UUID)
    chrStatus = await service.getCharacteristic(CHR_STATUS_UUID)
    await chrStatus.startNotifications()
    chrStatus.addEventListener('characteristicvaluechanged', handleNotify)

    connState.value = 'connected'
    step.value = 2
    await writeJson({ cmd: 'status' })
    setTimeout(() => scanWifi(), 400)
  } catch (e) {
    connState.value = 'idle'
    if (e.name !== 'NotFoundError') showToast(e.message)
  }
}

async function scanWifi() {
  if (!chrWrite) return
  scanning.value = true
  try {
    await writeJson({ cmd: 'scan' })
  } catch {
    scanning.value = false
    showToast(props.en ? 'Scan failed' : '扫描失败')
  }
}

async function sendProvision() {
  const s = ssid.value.trim()
  if (!s) { showToast(props.en ? 'Enter Wi-Fi SSID' : '请输入 Wi-Fi 名称'); return }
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
  } catch {
    sending.value = false
    showToast(props.en ? 'Send failed' : '发送失败')
  }
}

function copyPin() {
  if (!webPin.value) return
  navigator.clipboard.writeText(webPin.value).then(() => {
    showToast(props.en ? 'PIN copied' : '已复制 PIN')
  })
}
</script>

<template>
  <div class="tool-page">
    <header class="tool-header">
      <div class="tool-eyebrow">
        <span class="tool-dot" :class="{ live: connState === 'connected' || connState === 'online' }"></span>
        <span>Web Bluetooth · {{ statusLabel }}</span>
      </div>
      <h1>{{ en ? 'BLE Setup' : '蓝牙配网' }}</h1>
      <p>{{ en ? 'Configure 2.4GHz Wi-Fi and voice server over BLE.' : '通过蓝牙配置 2.4GHz Wi-Fi 与语音服务。' }}</p>
    </header>

    <div v-if="toast" class="toast">{{ toast }}</div>

    <ClientOnly>
      <section class="tool-panel">
        <div class="step-bar">
          <div class="step-item" :class="{ active: step === 1, done: step > 1 }">
            <span class="step-num">01</span>
            <span>{{ en ? 'Connect' : '连接' }}</span>
          </div>
          <div class="step-item" :class="{ active: step === 2, done: step > 2 }">
            <span class="step-num">02</span>
            <span>{{ en ? 'Wi-Fi' : '配网' }}</span>
          </div>
          <div class="step-item" :class="{ active: step === 3 }">
            <span class="step-num">03</span>
            <span>{{ en ? 'Done' : '完成' }}</span>
          </div>
        </div>

        <div v-if="step === 1" class="panel-body">
          <div v-if="!supported" class="notice">
            {{ en ? 'Use Chrome, Edge, or Bluefy on iOS.' : '请使用 Chrome / Edge，或 iOS Bluefy 浏览器。' }}
          </div>
          <div v-if="prefilled" class="prefill-bar">
            <span>{{ en ? 'Voice server prefilled' : '已预填语音服务配置' }}</span>
            <code>{{ serverUrl || (proto === 1 ? 'OpenAI Realtime' : 'Xiaozhi') }}</code>
          </div>
          <button class="btn-solid" :disabled="!supported" @click="connectBle">
            {{ en ? 'Connect MiniBot' : '连接 MiniBot' }}
          </button>
        </div>

        <div v-else-if="step === 2" class="panel-body">
          <div class="row-head">
            <span>{{ en ? 'Nearby 2.4GHz Wi-Fi' : '附近 2.4GHz Wi-Fi' }}</span>
            <button class="text-btn" :disabled="scanning" @click="scanWifi">
              {{ scanning ? (en ? 'Scanning...' : '扫描中...') : (en ? 'Refresh' : '刷新') }}
            </button>
          </div>

          <div v-if="aps.length" class="ap-list">
            <button
              v-for="ap in aps"
              :key="ap.s"
              type="button"
              class="ap-item"
              :class="{ sel: ssid === ap.s }"
              @click="ssid = ap.s"
            >
              <span class="ap-name">{{ ap.s }}</span>
              <span class="ap-meta">{{ ap.o ? (en ? 'Open' : '开放') : (en ? 'Secured' : '加密') }} · {{ ap.r }}dBm</span>
            </button>
          </div>

          <label class="field">
            <span>{{ en ? 'Wi-Fi SSID' : 'Wi-Fi 名称' }}</span>
            <input v-model="ssid" type="text" placeholder="2.4GHz SSID" />
          </label>
          <label class="field">
            <span>{{ en ? 'Wi-Fi Password' : 'Wi-Fi 密码' }}</span>
            <input v-model="pass" type="password" :placeholder="en ? 'Leave blank if open' : '开放网络留空'" />
          </label>

          <details class="adv" :open="prefilled">
            <summary>{{ en ? 'Voice Server & TLS (Optional)' : '语音服务与 TLS（可选）' }}</summary>
            <div class="adv-body">
              <div class="seg">
                <button type="button" :class="{ on: proto === 1 }" @click="proto = 1">OpenAI Realtime</button>
                <button type="button" :class="{ on: proto === 0 }" @click="proto = 0">{{ en ? 'Xiaozhi' : '小智协议' }}</button>
              </div>
              <div v-if="proto === 1" class="seg">
                <button type="button" :class="{ on: rtMode === 0 }" @click="rtMode = 0">Pipeline</button>
                <button type="button" :class="{ on: rtMode === 1 }" @click="rtMode = 1">{{ en ? 'Full-Duplex' : '全双工' }}</button>
              </div>
              <label class="field">
                <span>{{ en ? 'Server URL' : '服务地址' }}</span>
                <input v-model="serverUrl" type="text" placeholder="ws://192.168.1.8:3000/v1/realtime" />
              </label>
              <label class="field">
                <span>API Key</span>
                <input v-model="serverToken" type="password" placeholder="sk-..." />
              </label>
              <label class="field">
                <span>{{ en ? 'TLS Fingerprint' : 'TLS 指纹' }}</span>
                <input v-model="certPin" type="text" :placeholder="en ? 'SHA-256 (optional)' : 'SHA-256（可选）'" />
              </label>
            </div>
          </details>

          <div v-if="wifiErr" class="err-box">{{ wifiErr }}</div>
          <button class="btn-solid" :disabled="sending" @click="sendProvision">
            {{ sending ? (en ? 'Connecting...' : '连接中...') : (en ? 'Connect Wi-Fi' : '连接 Wi-Fi') }}
          </button>
        </div>

        <div v-else class="panel-body">
          <div class="done-box">
            <strong>{{ en ? `Connected to ${connectedSsid || 'Wi-Fi'}` : `已连接 ${connectedSsid || 'Wi-Fi'}` }}</strong>
            <span>{{ deviceIp }}</span>
          </div>
          <div v-if="webPin" class="pin-box">
            <div>
              <span>{{ en ? 'Console PIN' : '控制台 PIN' }}</span>
              <strong>{{ webPin }}</strong>
            </div>
            <button class="btn-sm" @click="copyPin">{{ en ? 'Copy' : '复制' }}</button>
          </div>
          <a class="btn-solid" href="http://minibot.local/" target="_blank" rel="noopener">
            {{ en ? 'Open minibot.local' : '打开 minibot.local' }}
          </a>
          <div class="btn-row">
            <a class="btn-outline" :href="`http://${deviceIp}/`" target="_blank" rel="noopener">{{ deviceIp }}</a>
            <button class="btn-outline" @click="step = chrWrite ? 2 : 1">{{ en ? 'Reconfigure' : '重新配置' }}</button>
          </div>
        </div>
      </section>
    </ClientOnly>

    <footer class="tool-foot">
      <a :href="en ? '/en/flash' : '/flash'">
        {{ en ? '← Web Flasher' : '← 一键刷机' }}
      </a>
      <a :href="en ? '/en/guide/getting-started' : '/guide/getting-started'">
        {{ en ? 'Quick Start →' : '快速上手 →' }}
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
  background: var(--vp-c-text-3);
}
.tool-dot.live {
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
.toast {
  margin-bottom: 14px;
  padding: 10px 14px;
  border-radius: 10px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg-soft);
  color: var(--vp-c-text-1);
  font-size: 13px;
  text-align: center;
}
.tool-panel {
  border: 1px solid var(--vp-c-border);
  border-radius: 12px;
  background: var(--vp-c-bg-soft);
  overflow: hidden;
}
.step-bar {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  border-bottom: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg);
}
.step-item {
  padding: 12px 16px;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  font-size: 13px;
  color: var(--vp-c-text-3);
  border-right: 1px solid var(--vp-c-divider);
}
.step-item:last-child { border-right: none; }
.step-item.active {
  color: var(--vp-c-text-1);
  font-weight: 600;
  background: var(--vp-c-bg-soft);
}
.step-item.done { color: var(--vp-c-text-2); }
.step-num {
  font-family: var(--vp-font-family-mono);
  font-size: 11px;
  opacity: 0.7;
}
.panel-body {
  padding: 20px;
  display: flex;
  flex-direction: column;
  gap: 14px;
}
.row-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  font-size: 13px;
  color: var(--vp-c-text-2);
}
.text-btn {
  background: none;
  border: none;
  color: var(--vp-c-text-1);
  font-size: 13px;
  font-weight: 500;
  cursor: pointer;
  padding: 2px 0;
  text-decoration: underline;
  text-underline-offset: 3px;
}
.text-btn:disabled { opacity: 0.45; cursor: not-allowed; }
.ap-list {
  max-height: 180px;
  overflow-y: auto;
  display: flex;
  flex-direction: column;
  gap: 6px;
}
.ap-item {
  display: flex;
  justify-content: space-between;
  align-items: center;
  width: 100%;
  box-sizing: border-box;
  padding: 10px 12px;
  border-radius: 9px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
  color: var(--vp-c-text-1);
  font-size: 13.5px;
  cursor: pointer;
  text-align: left;
  transition: border-color 0.15s;
}
.ap-item.sel {
  border-color: var(--vp-c-text-1);
}
.ap-name {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.ap-meta {
  font-family: var(--vp-font-family-mono);
  font-size: 11.5px;
  color: var(--vp-c-text-3);
  flex-shrink: 0;
  margin-left: 8px;
}
.field {
  display: flex;
  flex-direction: column;
  gap: 6px;
  font-size: 13px;
  color: var(--vp-c-text-2);
}
.field input {
  width: 100%;
  box-sizing: border-box;
  padding: 10px 12px;
  border-radius: 9px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
  color: var(--vp-c-text-1);
  font-size: 14px;
  transition: border-color 0.15s;
}
.field input:focus {
  outline: none;
  border-color: var(--vp-c-text-1);
}
.adv {
  border: 1px solid var(--vp-c-border);
  border-radius: 10px;
  padding: 10px 12px;
  background: var(--vp-c-bg);
  font-size: 13px;
  color: var(--vp-c-text-2);
}
.adv summary { cursor: pointer; font-weight: 500; color: var(--vp-c-text-1); }
.adv-body { display: flex; flex-direction: column; gap: 12px; margin-top: 12px; }
.seg { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; }
.seg button {
  min-height: 36px;
  padding: 6px 10px;
  border-radius: 8px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg-soft);
  color: var(--vp-c-text-2);
  font-size: 13px;
  cursor: pointer;
}
.seg button.on {
  border-color: var(--vp-c-text-1);
  background: var(--vp-button-brand-bg);
  color: var(--vp-button-brand-text);
  font-weight: 500;
}
.btn-solid {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 100%;
  min-height: 42px;
  box-sizing: border-box;
  padding: 0 20px;
  border: 1px solid transparent;
  border-radius: 10px;
  background: var(--vp-button-brand-bg);
  color: var(--vp-button-brand-text);
  font-size: 14px;
  font-weight: 500;
  text-decoration: none;
  cursor: pointer;
  transition: background 0.15s;
}
.btn-solid:hover:not(:disabled) { background: var(--vp-button-brand-hover-bg); }
.btn-solid:disabled { opacity: 0.5; cursor: not-allowed; }
.btn-row { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.btn-outline {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 100%;
  min-height: 40px;
  box-sizing: border-box;
  padding: 0 14px;
  border: 1px solid var(--vp-c-border);
  border-radius: 10px;
  background: var(--vp-c-bg);
  color: var(--vp-c-text-1);
  font-size: 13.5px;
  font-weight: 500;
  text-decoration: none;
  cursor: pointer;
  transition: border-color 0.15s, background 0.15s;
}
.btn-outline:hover { border-color: var(--vp-c-text-3); background: var(--vp-c-bg-mute); }
.btn-sm {
  padding: 6px 12px;
  border-radius: 8px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg-soft);
  color: var(--vp-c-text-1);
  font-size: 12.5px;
  font-weight: 500;
  cursor: pointer;
}
.done-box {
  display: flex;
  flex-direction: column;
  gap: 2px;
  padding: 14px 16px;
  border-radius: 10px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
}
.done-box strong { font-size: 14px; color: var(--vp-c-text-1); }
.done-box span { font-family: var(--vp-font-family-mono); font-size: 12.5px; color: var(--vp-c-text-2); }
.pin-box {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 12px 16px;
  border-radius: 10px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
}
.pin-box div { display: flex; flex-direction: column; gap: 2px; }
.pin-box span { font-size: 12px; color: var(--vp-c-text-3); }
.pin-box strong { font-size: 20px; letter-spacing: 0.14em; font-family: var(--vp-font-family-mono); color: var(--vp-c-text-1); }
.notice {
  padding: 12px 14px;
  border-radius: 10px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
  font-size: 13.5px;
  color: var(--vp-c-text-2);
}
.prefill-bar {
  display: flex;
  flex-direction: column;
  gap: 4px;
  padding: 10px 12px;
  border-radius: 9px;
  border: 1px solid var(--vp-c-border);
  background: var(--vp-c-bg);
  font-size: 12.5px;
  color: var(--vp-c-text-2);
}
.prefill-bar code {
  font-family: var(--vp-font-family-mono);
  font-size: 12px;
  color: var(--vp-c-text-1);
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.err-box {
  padding: 10px 12px;
  border-radius: 9px;
  border: 1px solid var(--vp-c-danger-2);
  background: var(--vp-c-danger-soft);
  color: var(--vp-c-danger-1);
  font-size: 13px;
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
.tool-foot a:hover { color: var(--vp-c-text-1); }
@media (max-width: 640px) {
  .tool-page { padding: 32px 16px 64px; }
  .tool-header h1 { font-size: 26px; }
  .panel-body { padding: 16px; }
  .field input { font-size: 16px; }
  .btn-row { grid-template-columns: 1fr; }
}
</style>
