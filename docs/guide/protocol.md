# BLE 与语音协议

<FlowDiagram />

## 1. 商业级 BLE JSON 配网协议

MiniBot 广播名称为 **`MiniBot`**，暴露自定义 GATT Service **`0xFFF0`**：

| 特征 UUID | 权限 | 用途 |
| :--- | :--- | :--- |
| **`0xFFF1`** | Write / Write No Rsp | 下发 JSON 配网与扫描指令（仅在活跃配网窗口内接受写入） |
| **`0xFFF2`** | Read / Notify | 读取或实时订阅设备联网状态、Wi-Fi 扫描列表、IP 与 6 位 `web_pin` |
| **`0xFFF3`** | Write / Write No Rsp | 远程切换表情（`idle / happy / angry / shy / shocked / sleepy / thinking / listening / speaking`） |

### 指令示例（写入 `0xFFF1`）

```json
// 1. 扫描周边 2.4GHz Wi-Fi
{"cmd":"scan"}

// 2. 查询当前状态
{"cmd":"status"}

// 3. 一键下发 Wi-Fi + 语音服务 + 可选 TLS 证书指纹
{
  "ssid": "MyHome-2.4G",
  "pass": "your-wifi-password",
  "server_proto": 1,
  "realtime_mode": 0,
  "server_url": "ws://192.168.1.8:3000/v1/realtime",
  "server_token": "sk-xxxx",
  "cert_sha256": ""
}
```

### 状态推送示例（`0xFFF2` Notify）

```json
{
  "state": "connected",
  "prov": true,
  "ip": "192.168.1.5",
  "host": "minibot.local",
  "ssid": "MyHome-2.4G",
  "mac": "aa:bb:cc:dd:ee:ff",
  "url": "http://minibot.local/",
  "web_pin": "482913",
  "voice": true
}
```

> `web_pin` 仅在活跃配网窗口（`prov: true`）内返回，配网关闭后自动置空。

### 浏览器配网页 URL 参数预填

任意兼容 OpenAI Realtime 或小智协议的服务端，均可通过标准链接跳转至 `/setup` 并预填语音服务配置：

```text
https://minibot-docs.pages.dev/setup?server_url=wss://example.com/v1/realtime&server_proto=1&realtime_mode=0#token=sk-xxxx
```

| 参数 | 位置 | 说明 |
| :--- | :--- | :--- |
| `server_url` | Query | `ws://` 或 `wss://` 语音服务地址 |
| `server_proto` | Query | `1`（OpenAI Realtime）或 `0`（小智协议） |
| `realtime_mode` | Query | `0`（Pipeline）或 `1`（全双工），仅 `server_proto=1` 生效 |
| `cert_sha256` | Query | 可选，64 位十六进制叶证书 SHA-256 指纹 |
| `token` / `server_token` | **Hash (`#`)** | API Key（仅走 URL Hash，不发往服务器且读取后立即从地址栏清除） |

---

## 2. 双语音服务协议

MiniBot 原生支持两套主流 AI 实时语音协议，均走纯 Zig WebSocket + TLS 1.3：

- **OpenAI Realtime 协议 (`server_proto = 1`)**：
  - 支持 `pipeline`（三段式 ASR+LLM+TTS）与 `realtime`（端到端全双工）模式；
  - 16kHz 麦克风上行 + 24kHz 高清 PCM16 流式播音；
  - 内置 `gorilla/websocket` 4KB `FIN=0` + 0 字节 `FIN=1` 结束续帧完整重组；
  - 自动上报硬件 Function Calling 工具集（亮度、音量、表情、红外控制、设备状态查询）。
- **小智协议 (`server_proto = 0`)**：
  - 基于定点 `libopus` 音频编解码（16kHz / 24kHz 自适应）与 MCP 硬件工具调用。
