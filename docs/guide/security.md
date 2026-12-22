# 安全防线设计

MiniBot 面向开源社区与真实局域网/公网使用场景，在极小固件体积内实现了 5 层纵深安全防护：

## 1. TLS 1.3 叶证书 SHA-256 指纹 Pinning（防公网 MITM）

- `src/net/tls13.zig` 内置零额外内存流式 `LeafCertHasher`，在握手阶段解析 RFC 8446 `Certificate` 消息并计算服务端叶证书 DER 的 SHA-256 摘要。
- 当配置了 `cert_sha256` 后，客户端会在发送 `Finished` 和任何 `Authorization: Bearer` Token **之前** 执行恒定时间比对；若不匹配立即以 `error.TlsCertPinMismatch` 阻断连接。
- 无需携带 66 KB 根证书包即可彻底抵御中间人攻击。

```bash
# 获取你自建 WSS 服务器的叶证书 SHA-256 指纹
openssl s_client -connect your-server.com:443 -servername your-server.com </dev/null 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256
```

## 2. Web 控制台 6 位 PIN 鉴权与防暴力破解

- 首次开机由硬件真随机数（`hal/rng.zig`）自动生成随机 **6 位数字 PIN**。
- 除首页与 `POST /api/login` 外，所有 `/api/*` 接口均强制校验 PIN（支持 `HttpOnly; SameSite=Strict` Cookie、`X-MiniBot-Pin` 与 `Authorization: Bearer`）。
- 全程使用恒定时间比对，**连续 5 次输错触发 10 秒锁定（`429 Too Many Requests`）**。
- **物理临近获取**：未配网开机或随时**长按 `BOOT` 键 3 秒**，240×240 屏幕底部直接显示大号 6 位 `PIN XXXXXX` 胶囊条。

## 3. BLE 配网窗口门控

- 开机配网或长按 `BOOT` 呼出的蓝牙配网窗口默认 **3 分钟无连接自动关闭**。
- 连上 Wi-Fi 5 秒后自动退出配网并停止广播，释放 2.4GHz 射频。
- 已联网且处于非配网窗口时，固件直接拒绝 GATT `0xFFF1` 写入请求。

## 4. KV 敏感凭据芯片级密文存储

- `src/storage/secret.zig` 读取 ESP32-S3 出厂唯一 eFuse 芯片 ID，配合 `ChaCha20-Poly1305` 认证加密存储 `wifi_pass`、`srv_tok`、`web_pin`。
- 避免 Flash 中明文残留密码与 API Key，并透明向后兼容旧版明文 KV 记录。

## 5. 硬件真随机 TCP ISN 与量产建议

- TCP 协议栈使用硬件 TRNG (`0x6003_507C`) 生成真随机初始序列号（ISN）与随机临时源端口，抵御同网段盲注 RST。
- **量产物理防拆机建议**：开源开发固件默认不熔断 eFuse（方便随时调试刷机）；如面向商业量产，可在最终产线烧录时开启 ESP32-S3 硬件 **Flash Encryption + Secure Boot v2**。
