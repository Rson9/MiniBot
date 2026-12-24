# Contributing

Contributions to **MiniBot** are welcome — bug fixes, new board definitions, audio improvements, and docs.

## 1. Test & Build

```bash
# Run host unit tests
for f in \
  src/os.zig \
  src/hal/i2s.zig \
  src/storage/secret.zig \
  src/storage/kv_test.zig \
  src/web/auth.zig \
  src/net/proto.zig \
  src/net/dhcp_dns.zig \
  src/net/mdns.zig \
  src/net/tcp_ooo.zig \
  src/net/tcp_test.zig \
  src/net/tls13.zig \
  src/net/ws_frame.zig \
  src/ui/pin_overlay.zig \
  src/audio/dsp.zig
do
  zig test "$f" || exit 1
done

# Cross-compile ESP32-S3 ReleaseSafe firmware
zig build --release=safe
```

## 2. Guidelines

1. **≤ 500 lines per file** under `src/**/*.zig`.
2. **Keep it lean**: avoid dead code, redundant fallbacks, and unnecessary C bindings.
3. **Strict layering**: `src/hal/` for bare-metal registers, `src/idf_min.zig` for minimal FFI, and platform-independent logic in `src/net/`, `src/storage/`, `src/web/`, `src/audio/`, and `src/ui/`.
4. **Security & memory**: place large buffers in PSRAM; never echo secrets in logs, HTTP JSON, or BLE notifications.

## 3. Pull Requests

- Branch from `main`; PRs are squash-merged.
- Use Conventional Commits (`feat`, `fix`, `perf`, `sec`, `refactor`, `docs`).
- Ensure all host `zig test` suites, `zig build --release=safe`, and the `≤ 500` lines check pass.
