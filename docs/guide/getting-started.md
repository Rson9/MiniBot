# 快速上手

MiniBot 专为 **ESP32-S3-N16R8**（16MB Flash + 8MB Octal PSRAM）设计，零 CMake、零 Kconfig，日常修改约 **2 秒** 编译出固件。

## 0. 零环境浏览器一键刷机（推荐）

不想在本地安装 Zig 或 ESP-IDF 工具链？直接用桌面 Chrome / Edge 插上 USB 线打开 **[浏览器一键刷机](/flash.html)**，约 20 秒即可完成 bootloader + 分区表 + 最新纯 Zig 固件烧录，刷完直接跳转蓝牙配网！

---

## 1. 本地源码编译与烧录

如需二次开发，请准备以下工具并加入 `PATH`：
- `zig 0.17.0-xtensa`（支持 Xtensa LX7 后端）
- `xtensa-esp32s3-elf-g++`（ESP-IDF 工具链链接器）
- `esptool`（用于生成镜像与串口烧录）

```bash
# 克隆仓库
git clone https://github.com/Rson9/MiniBot.git
cd MiniBot

# 编译生成 zig-out/minibot.bin (~2 秒)
zig build -Drelease=true

# 一键烧录 bootloader + 分区表 + 固件到 ESP32-S3-N16R8
zig build flash -Drelease=true -Dport=/dev/cu.usbmodemXXXX
```

::: tip 本机表情与单测验证
无需连接硬件，也可以直接在本机运行 14 组纯 Zig 协议与存储单元测试，或生成 240×240 表情 GIF 预览：
```bash
zig build preview
```
:::

## 3. 首次蓝牙配网（3 步上线）

1. **进入配网窗口**：首次上电（未配置 Wi-Fi）自动开启 3 分钟 BLE 配网广播 `MiniBot`，同时屏幕底部会显示 **6 位数字 PIN**（随时**长按板载 `BOOT` 键 3 秒**也可重新呼出）。
2. **打开浏览器配网页**：使用桌面 Chrome / Edge 或安卓 Chrome（iPhone 请使用免费浏览器 Bluefy）打开本网站的 **[浏览器蓝牙配网](/setup.html)** 页面：
   - 点击「连接 MiniBot」
   - 自动扫描周边 2.4GHz Wi-Fi 并输入密码
   - 可选一并填入 EchoMe / 小智语音服务地址、API Key 与 TLS 证书指纹
3. **进入 Web 控制台**：联网成功后蓝牙自动关闭以释放 2.4GHz 射频。浏览器打开 `http://minibot.local/`，输入屏幕或蓝牙配网时显示的 **6 位 PIN** 解锁，即可调亮度、音量、录制自定义唤醒词与绑定红外家电。

## 4. 日常交互

- **唤醒对话**：对着板子喊 **`MiniBot`**，或短按 **`BOOT`** 键。
- **随时打断**：播音期间凑近说话、摸头（TTP223 触摸传感器）或短按 `BOOT` 键立即打断闭嘴。
- **重配网络 / 查看 PIN**：长按 `BOOT` 键 3 秒（听到提示音），屏幕下方显示 6 位 PIN 并开启 3 分钟蓝牙配网窗口。
