# BLE & Voice Protocols

<FlowDiagram en />

## 1. BLE Provisioning Protocol

MiniBot advertises as **`MiniBot`** with GATT Service **`0xFFF0`**:

| Characteristic | Access | Purpose |
| :--- | :--- | :--- |
| **`0xFFF1`** | Write / Write No Rsp | JSON provisioning & Wi-Fi scan commands (active window only) |
| **`0xFFF2`** | Read / Notify | Connection state, Wi-Fi scan results, IP, and 6-digit `web_pin` |
| **`0xFFF3`** | Write / Write No Rsp | Expression override (`idle / happy / angry / shy / shocked / sleepy / thinking / listening / speaking`) |

### Commands (`0xFFF1`)

```json
{"cmd":"scan"}
{"cmd":"status"}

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

### Notifications (`0xFFF2`)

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

## 2. Voice Protocols

### URL Parameter Prefill (`/setup`)

Any OpenAI Realtime or Xiaozhi compatible backend can link directly to `/en/setup` (or `/setup`) with prefilled server parameters:

```text
https://minibot-docs.pages.dev/en/setup?server_url=wss://example.com/v1/realtime&server_proto=1&realtime_mode=0#token=sk-xxxx
```

| Parameter | Location | Description |
| :--- | :--- | :--- |
| `server_url` | Query | `ws://` or `wss://` voice server endpoint |
| `server_proto` | Query | `1` (OpenAI Realtime) or `0` (Xiaozhi) |
| `realtime_mode` | Query | `0` (Pipeline) or `1` (Full-Duplex), when `server_proto=1` |
| `cert_sha256` | Query | Optional 64-hex leaf certificate SHA-256 fingerprint |
| `token` / `server_token` | **Hash (`#`)** | API key (stays client-side and is cleared from the URL immediately on load) |

Both protocols run over the pure-Zig WebSocket + TLS 1.3 stack:

- **OpenAI Realtime (`server_proto = 1`)**:
  - Supports both `pipeline` (ASR+LLM+TTS) and `realtime` (full-duplex) modes;
  - 16kHz mic uplink + 24kHz PCM16 streaming playback;
  - Native Function Calling for brightness, volume, expressions, IR control, and status.
- **Xiaozhi (`server_proto = 0`)**:
  - Fixed-point `libopus` audio (16kHz / 24kHz) and MCP hardware tool calls.
