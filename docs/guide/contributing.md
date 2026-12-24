# 贡献指南与开发规范

欢迎参与 **MiniBot** 开源项目！无论是提交 Bug、适配新开发板、优化声学算法，还是改进文档，都非常欢迎。

## 1. 开发与测试流程

MiniBot 采用「本机原生单测 + Xtensa 交叉编译」双轨验证，**绝大多数协议、存储、安全与算法改动无需连接实体开发板即可在本机完成测试**：

```bash
# 1. 运行本机原生单元测试（核心协议 / 存储 / 加密 / 鉴权 / UI / DSP）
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

# 2. 编译 ESP32-S3-N16R8 ReleaseSafe 固件
zig build --release=safe
```

## 2. 代码规范与架构红线

1. **单文件长度限制**：`src/` 下每个 `.zig` 文件严格 **`≤ 500` 行**，超过时按职责拆分独立模块。
2. **保持精简，拒绝无意义兜底**：不保留废弃兼容分支或死代码，确保固件体积与内存占用可控。
3. **硬件与协议严格分层**：
   - `src/hal/`：仅放芯片寄存器级裸机驱动（面向未来 ESP32-C6 / P4 多芯片扩展）；
   - `src/net/`、`src/storage/`、`src/web/`、`src/audio/`、`src/ui/`：核心逻辑尽量保持平台无关，可通过原生 `zig test` 离线验证；
   - `src/idf_min.zig`：所有 ESP-IDF 底层 FFI 统一收敛于此，禁止重新引入大型自动生成绑定。
4. **安全与内存纪律**：
   - 大缓冲区（音频环、TCP 接收环、TLS 记录缓冲）优先分配在 8MB PSRAM，避免挤占内部 SRAM；
   - 禁止在日志、HTTP JSON 或 BLE Notify 中明文回显 Wi-Fi 密码或 API Token；
   - 敏感凭据持久化必须经由 `src/storage/secret.zig` 认证加密。

## 3. 提交信息与 PR 规范

- **分支策略**：请从 `main` 拉取功能分支提交 PR，主干采用 **Squash Merge** 保持线性提交历史。
- **Commit 风格**：遵循 Conventional Commits：
  - `feat(net): ...` 新功能
  - `fix(audio): ...` Bug 修复
  - `perf(net): ...` 性能优化
  - `sec: ...` 安全加固
  - `refactor(hal): ...` 结构重构
  - `docs: ...` 文档与配网页更新
- **PR 检查清单**：
  - [ ] 所有相关 `zig test` 原生单元测试通过
  - [ ] `zig build --release=safe` 交叉编译通过且未引入无谓体积膨胀
  - [ ] 修改/新增的所有 `.zig` 文件均 `≤ 500` 行
  - [ ] 涉及硬件行为的改动注明“已真机验证”或“待回板验证项”

## 4. 路线图与欢迎认领的方向

- **多开发板支持**：拆分 `boards/` 配置目录，支持立创实战派、Waveshare 等更多 ESP32-S3 开发板；
- **第二颗芯片验证**：将 `src/hal/` 抽象为 `comptime` 芯片接口，探索 ESP32-C6（RISC-V）移植；
- **生态配套**：微信小程序 BLE 配网壳、Web Serial 浏览器一键烧录、更多 Realtime 服务端适配。
