# Contributing to MiniBot

感谢你关注并参与 **MiniBot**！

完整的开发环境、目录分层红线、单测命令与提交规范请查看文档站：
- 中文贡献指南：[docs/guide/contributing.md](docs/guide/contributing.md)（在线阅读：https://minibot-docs.pages.dev/guide/contributing ）

## 快速规范摘要

1. **单文件限制**：`src/` 下所有 `.zig` 文件均须 **`≤ 500` 行**。
2. **提交前必测**：通过所有相关 `zig test` 原生单元测试 + `zig build --release=safe`（ESP32-S3 Xtensa）。
3. **Commit 风格**：使用 Conventional Commits（`feat` / `fix` / `perf` / `sec` / `refactor` / `docs`），主干统一 Squash Merge。
4. **安全底线**：禁止打印或接口回显明文密码/Token，新增敏感配置须使用 `src/storage/secret.zig` 加密存储。
