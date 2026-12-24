# Security

MiniBot implements 5 layers of defense within a minimal firmware footprint:

## 1. TLS 1.3 Leaf Certificate Pinning

- `src/net/tls13.zig` streams the server leaf certificate DER through a zero-allocation SHA-256 hasher during the handshake.
- When `cert_sha256` is configured, a constant-time check runs before sending `Finished` or any `Authorization` header, blocking MITM attacks without a 66 KB root CA bundle.

```bash
openssl s_client -connect your-server.com:443 -servername your-server.com </dev/null 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256
```

## 2. 6-Digit Web PIN & Brute-Force Lockout

- A random 6-digit PIN is generated on first boot using hardware TRNG (`hal/rng.zig`).
- All `/api/*` endpoints require authentication (`HttpOnly; SameSite=Strict` cookie, `X-MiniBot-Pin`, or `Authorization: Bearer`).
- Constant-time comparison with a 10-second lockout (`429`) after 5 consecutive failures.

## 3. Gated BLE Provisioning Window

- BLE provisioning closes automatically after 3 minutes of inactivity, or 5 seconds after Wi-Fi connects.
- Writes to `0xFFF1` are rejected outside an active provisioning window.

## 4. Chip-Bound Encrypted KV Storage

- `src/storage/secret.zig` derives a per-chip key from the ESP32-S3 eFuse chip ID and encrypts `wifi_pass`, `srv_tok`, and `web_pin` with `ChaCha20-Poly1305`.

## 5. Hardware TRNG TCP ISN

- TCP initial sequence numbers and ephemeral ports are generated from the ESP32-S3 hardware TRNG (`0x6003_507C`).
