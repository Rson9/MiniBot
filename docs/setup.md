---
layout: page
title: 浏览器蓝牙配网
---

<script setup>
import { onMounted, ref } from 'vue'

const SVC_UUID = '0000fff0-0000-1000-8000-00805f9b34fb'
const CHR_WRITE = '0000fff1-0000-1000-8000-00805f9b34fb'
const CHR_STATUS = '0000fff2-0000-1000-8000-00805f9b34fb'

const supported = ref(true)
const step = ref(1) // 1=connect, 2=wifi, 3=done
const statusText = ref('未连接')
const scanning = ref(false)
const sending = ref(false)
const ssid = ref('')
const pass = ref('')
const serverUrl = ref('')
const serverToken = ref('')
const certPin = ref('')
const proto = ref(1) // 1=realtime, 0=xiaozhi
const rtMode = ref(0) // 0=pipeline, 1=realtime
const aps = ref([])
const wifiErr = ref('')
const webPin = ref('')
const deviceIp = ref('')
const connectedSsid = ref('')
const toast = ref('')
const logs = ref(['就绪，等待连接 MiniBot (Service 0xFFF0)...'])

let bleDev = null
let chrWrite = null
let chrStatus = null
let toastTimer = null
const enc = new TextEncoder()
const dec = new TextDecoder()

onMounted(() => {
  supported.value = typeof navigator !== 'undefined' && 'bluetooth' in navigator
})

function showToast(msg) {
  toast.value = msg
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => { toast.value = '' }, 2400)
}

function addLog(msg) {
  logs.value.push(`[${new Date().toLocaleTimeString()}] ${msg}`)
}

async function writeJson(obj) {
  if (!chrWrite) throw new Error('蓝牙未连接')
  const bytes = enc.encode(JSON.stringify(obj))
  if (chrWrite.writeValueWithoutResponse && bytes.length <= 180) {
    await chrWrite.writeValueWithoutResponse(bytes)
  } else if (chrWrite.writeValueWithResponse) {
    await chrWrite.writeValueWithResponse(bytes)
  } else {
    await chrWrite.writeValue(bytes)
  }
}

async function connectBle() {
  try {
    statusText.value = '搜索中...'
    bleDev = await navigator.bluetooth.requestDevice({
      filters: [{ services: [SVC_UUID] }, { namePrefix: 'MiniBot' }],
      optionalServices: [SVC_UUID]
    })
    bleDev.addEventListener('gattserverdisconnected', () => {
      statusText.value = '已断开'
      chrWrite = null
      chrStatus = null
      addLog('蓝牙已断开')
      if (step.value !== 3) step.value = 1
    })
    statusText.value = '连接中...'
    const server = await bleDev.gatt.connect()
    const svc = await server.getPrimaryService(SVC_UUID)
    chrWrite = await svc.getCharacteristic(CHR_WRITE)
    chrStatus = await svc.getCharacteristic(CHR_STATUS)
    await chrStatus.startNotifications()
    chrStatus.addEventListener('characteristicvaluechanged', e => handleStatus(dec.decode(e.target.value)))

    statusText.value = bleDev.name || 'MiniBot'
    step.value = 2
    addLog('蓝牙已连接')
    handleStatus(dec.decode(await chrStatus.readValue()))
    await scanWifi()
  } catch (err) {
    statusText.value = '未连接'
    addLog('连接取消或失败: ' + err.message)
  }
}

async function scanWifi() {
  scanning.value = true
  try {
    await writeJson({ cmd: 'scan' })
    addLog('请求扫描 Wi-Fi')
  } catch (e) {
    addLog('扫描失败: ' + e.message)
  }
  setTimeout(() => { scanning.value = false }, 3200)
}

function wifiReasonMsg(r) {
  if ([1, 14, 15, 202, 204].includes(r)) return 'Wi-Fi 密码错误或认证失败，请核对密码后重试'
  if (r === 201) return '未找到该 2.4GHz 热点，请确认名称或路由器距离'
  return `Wi-Fi 连接失败 (错误码 ${r})，请检查密码后重试`
}

function handleStatus(txt) {
  addLog('Notify: ' + txt)
  let d
  try { d = JSON.parse(txt) } catch { return }

  if (d.state === 'scan_start') { aps.value = []; return }
  if (d.state === 'scan_ap' && d.s) {
    if (!aps.value.some(x => x.s === d.s)) aps.value.push({ s: d.s, r: d.r, o: !!d.o })
    return
  }
  if (d.state === 'scan_done') {
    scanning.value = false
    if (Array.isArray(d.aps)) aps.value = d.aps
    return
  }
  if (d.web_pin) webPin.value = d.web_pin
  if (d.state === 'disconnected' && d.reason) {
    wifiErr.value = wifiReasonMsg(d.reason)
    sending.value = false
    showToast(wifiErr.value)
    return
  }
  if (d.state === 'connected' && d.ip) {
    wifiErr.value = ''
    sending.value = false
    deviceIp.value = d.ip
    connectedSsid.value = d.ssid || ssid.value
    step.value = 3
  }
}

async function sendProvision() {
  if (!ssid.value.trim() && !serverUrl.value.trim() && !serverToken.value.trim() && !certPin.value.trim()) {
    showToast('请先选择或输入 Wi-Fi 名称')
    return
  }
  const payload = {}
  if (ssid.value.trim()) { payload.ssid = ssid.value.trim(); payload.pass = pass.value }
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
    addLog('已下发配网配置，等待联网...')
  } catch (e) {
    sending.value = false
    showToast('下发失败')
    addLog('下发失败: ' + e.message)
  }
}

function copyPin() {
  if (!webPin.value) return
  navigator.clipboard.writeText(webPin.value).then(() => showToast('已复制 6 位 PIN'))
}
</script>

<div class="mb-wrap">
  <div class="mb-head">
    <div class="mb-badge">Web Bluetooth · {{ statusText }}</div>
    <h1>浏览器蓝牙配网</h1>
    <p>通过蓝牙为 MiniBot 配置 2.4GHz Wi-Fi 与语音服务，联网后自动关闭蓝牙释放射频。</p>
  </div>
  <div v-if="toast" class="mb-toast">{{ toast }}</div>
  <ClientOnly>
    <div class="mb-card">
      <div class="mb-steps">
        <span :class="{ active: step === 1, done: step > 1 }">1. 连接蓝牙</span>
        <span :class="{ active: step === 2, done: step > 2 }">2. 配置网络</span>
        <span :class="{ active: step === 3 }">3. 联网就绪</span>
      </div>
      <div v-if="step === 1" class="mb-pane">
        <div v-if="!supported" class="mb-warn">
          当前浏览器不支持 Web Bluetooth。请使用桌面端 <strong>Chrome / Edge</strong> 或安卓 Chrome（iOS 请使用 Bluefy）。
        </div>
        <button class="mb-btn-primary" :disabled="!supported" @click="connectBle">搜索并连接 MiniBot</button>
        <ul class="mb-tips">
          <li>首次上电会自动开启 3 分钟蓝牙配网；随时长按板载 <code>BOOT</code> 键 3 秒也可重新呼出。</li>
          <li>配网期间屏幕底部会同步显示 6 位 Web 控制台 PIN 码。</li>
        </ul>
      </div>
      <div v-else-if="step === 2" class="mb-pane">
        <div class="mb-row-head">
          <span>附近 2.4GHz Wi-Fi</span>
          <button class="mb-link-btn" :disabled="scanning" @click="scanWifi">
            {{ scanning ? '扫描中...' : '重新扫描' }}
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
            <span class="mb-ap-meta">{{ ap.o ? '开放' : '加密' }} · {{ ap.r }}dBm</span>
          </button>
        </div>
        <label class="mb-field">
          <span>Wi-Fi 名称 (仅支持 2.4GHz)</span>
          <input v-model="ssid" type="text" placeholder="选择上方列表或手动输入" />
        </label>
        <label class="mb-field">
          <span>Wi-Fi 密码</span>
          <input v-model="pass" type="password" placeholder="开放网络可留空" />
        </label>
        <details class="mb-adv">
          <summary>高级选项：语音服务与 TLS 指纹（可选）</summary>
          <div class="mb-adv-body">
            <div class="mb-seg">
              <button type="button" :class="{ on: proto === 1 }" @click="proto = 1">EchoMe / Realtime</button>
              <button type="button" :class="{ on: proto === 0 }" @click="proto = 0">小智协议</button>
            </div>
            <div v-if="proto === 1" class="mb-seg">
              <button type="button" :class="{ on: rtMode === 0 }" @click="rtMode = 0">三段式 Pipeline</button>
              <button type="button" :class="{ on: rtMode === 1 }" @click="rtMode = 1">原生全双工</button>
            </div>
            <label class="mb-field">
              <span>语音服务地址</span>
              <input v-model="serverUrl" type="text" placeholder="ws://192.168.1.8:3000/v1/realtime" />
            </label>
            <label class="mb-field">
              <span>API Key / Token</span>
              <input v-model="serverToken" type="password" placeholder="em_..." />
            </label>
            <label class="mb-field">
              <span>TLS 证书 SHA-256 指纹 (可选)</span>
              <input v-model="certPin" type="text" placeholder="64 位十六进制指纹" />
            </label>
          </div>
        </details>
        <div v-if="wifiErr" class="mb-err">{{ wifiErr }}</div>
        <button class="mb-btn-primary" :disabled="sending" @click="sendProvision">
          {{ sending ? '正在连接 Wi-Fi...' : '连接此 Wi-Fi' }}
        </button>
      </div>
      <div v-else class="mb-pane">
        <div class="mb-ok">
          <strong>MiniBot 已接入 {{ connectedSsid || 'Wi-Fi' }}</strong>
          <span>IP: {{ deviceIp }} · 蓝牙将在 5 秒后自动关闭释放射频</span>
        </div>
        <div v-if="webPin" class="mb-pin-box">
          <div>
            <span>Web 控制台 6 位 PIN</span>
            <strong>{{ webPin }}</strong>
          </div>
          <button class="mb-btn-sm" @click="copyPin">复制 PIN</button>
        </div>
        <a class="mb-btn-primary mb-btn-link" href="http://minibot.local/" target="_blank" rel="noopener">
          打开控制台 minibot.local
        </a>
        <div class="mb-btn-row">
          <a class="mb-btn-alt" :href="`http://${deviceIp}/`" target="_blank" rel="noopener">打开 {{ deviceIp }}</a>
          <button class="mb-btn-alt" @click="step = chrWrite ? 2 : 1">重新配置</button>
        </div>
      </div>
      <details class="mb-dbg">
        <summary>蓝牙调试日志</summary>
        <pre>{{ logs.join('\n') }}</pre>
      </details>
    </div>
  </ClientOnly>
</div>

<style scoped>
.mb-wrap { max-width: 560px; margin: 0 auto; padding: 48px 20px 80px; }
.mb-head { text-align: center; margin-bottom: 28px; }
.mb-badge {
  display: inline-block; font-size: 12px; font-weight: 600;
  color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft);
  padding: 4px 12px; border-radius: 999px; margin-bottom: 14px;
}
.mb-head h1 { font-size: 28px; font-weight: 700; line-height: 1.3; letter-spacing: -0.02em; color: var(--vp-c-text-1); margin: 0 0 10px; }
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
.mb-link-btn { background: none; border: none; color: var(--vp-c-brand-1); font-size: 13px; font-weight: 500; cursor: pointer; padding: 0; }
.mb-link-btn:disabled { opacity: 0.5; cursor: not-allowed; }
.mb-ap-list { max-height: 180px; overflow-y: auto; display: flex; flex-direction: column; gap: 6px; }
.mb-ap-item {
  display: flex; justify-content: space-between; align-items: center; width: 100%;
  padding: 10px 12px; border-radius: 10px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg); color: var(--vp-c-text-1); font-size: 13.5px; cursor: pointer; text-align: left;
}
.mb-ap-item.sel { border-color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft); }
.mb-ap-meta { font-size: 12px; color: var(--vp-c-text-3); flex-shrink: 0; margin-left: 8px; }
.mb-field { display: flex; flex-direction: column; gap: 6px; font-size: 13px; color: var(--vp-c-text-2); }
.mb-field input {
  width: 100%; padding: 10px 12px; border-radius: 10px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg); color: var(--vp-c-text-1); font-size: 14px;
}
.mb-field input:focus { outline: none; border-color: var(--vp-c-brand-1); }
.mb-adv { border: 1px solid var(--vp-c-divider); border-radius: 10px; padding: 10px 12px; font-size: 13px; color: var(--vp-c-text-2); }
.mb-adv summary { cursor: pointer; font-weight: 500; }
.mb-adv-body { display: flex; flex-direction: column; gap: 12px; margin-top: 12px; }
.mb-seg { display: grid; grid-template-columns: 1fr 1fr; gap: 6px; }
.mb-seg button {
  padding: 8px 10px; border-radius: 8px; border: 1px solid var(--vp-c-divider);
  background: var(--vp-c-bg); color: var(--vp-c-text-2); font-size: 13px; cursor: pointer;
}
.mb-seg button.on { border-color: var(--vp-c-brand-1); background: var(--vp-c-brand-soft); color: var(--vp-c-brand-1); font-weight: 600; }
.mb-btn-primary {
  width: 100%; appearance: none; border: none; border-radius: 10px;
  padding: 12px 20px; font-size: 15px; font-weight: 600;
  color: var(--vp-button-brand-text); background: var(--vp-button-brand-bg);
  cursor: pointer; text-align: center; text-decoration: none; display: block;
}
.mb-btn-primary:hover:not(:disabled) { background: var(--vp-button-brand-hover-bg); }
.mb-btn-primary:disabled { opacity: 0.55; cursor: not-allowed; }
.mb-btn-row { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.mb-btn-alt {
  display: block; width: 100%; text-align: center; border-radius: 10px; padding: 10px 14px;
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
  background: var(--vp-c-warning-soft); padding: 10px 14px; border-radius: 10px;
}
.mb-err {
  font-size: 13px; line-height: 1.6; color: var(--vp-c-danger-1);
  background: var(--vp-c-danger-soft); padding: 10px 14px; border-radius: 10px;
}
.mb-tips { margin: 4px 0 0; padding: 0 0 0 18px; font-size: 13px; line-height: 1.7; color: var(--vp-c-text-2); }
.mb-tips code { font-size: 12px; padding: 1px 5px; border-radius: 4px; background: var(--vp-c-bg-mute); }
.mb-dbg { margin-top: 18px; font-size: 12px; color: var(--vp-c-text-3); }
.mb-dbg summary { cursor: pointer; }
.mb-dbg pre {
  margin: 8px 0 0; padding: 10px; border-radius: 8px; background: var(--vp-c-bg);
  border: 1px solid var(--vp-c-divider); max-height: 140px; overflow: auto;
  font-size: 11.5px; line-height: 1.5; white-space: pre-wrap; word-break: break-all;
}
@media (max-width: 520px) {
  .mb-wrap { padding: 28px 16px 64px; }
  .mb-head h1 { font-size: 24px; }
  .mb-card { padding: 18px; }
  .mb-btn-row { grid-template-columns: 1fr; }
}
</style>
