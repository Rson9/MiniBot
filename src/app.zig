//! ESP32-S3-N16R8 纯 Zig 桌宠主入口

const std = @import("std");
const builtin = @import("builtin");
const idf = @import("idf_min.zig");
const hal_sys = @import("hal/sys.zig");

const board = @import("board.zig");
const os = @import("os.zig");
const gpio = @import("hal/gpio.zig");
const st7789 = @import("drivers/st7789.zig");
const pet_face = @import("ui/pet_face.zig");
const pin_overlay = @import("ui/pin_overlay.zig");
const ir = @import("drivers/ir.zig");
const audio = @import("drivers/audio.zig");
const kv = @import("storage/kv.zig");
const config = @import("storage/config.zig");
const wifi = @import("net/wifi.zig");
const ble = @import("net/ble.zig");
const web = @import("web/server.zig");
const mdns = @import("net/mdns.zig");
const net = @import("net/stack.zig");
const voice = @import("voice/client.zig");

comptime {
    @export(&appMain, .{ .name = "app_main" });
}

fn appMain() callconv(.c) void {
    run() catch |err| {
        log.err("桌宠启动失败: {s}", .{@errorName(err)});
    };
}

fn run() !void {
    const rst = hal_sys.resetReasonCode();
    web.setResetReason(@intCast(rst));
    log.info("=== MiniBot 启动 (reset={s}/{d}) ===", .{ hal_sys.resetReasonName(@intCast(rst)), rst });
    log.info("Zig {s} | CPU: {s}", .{ @as([]const u8, builtin.zig_version_string), builtin.cpu.model.name });

    // 1. 初始化纯 Zig 掉电安全 Flash KV 并加载持久化配置 (蓝牙/亮度/音量/AI/红外码本)
    try kv.init();
    config.loadAll();

    // 2. 强制从 8MB Octal PSRAM 分配 240x240 RGB565 帧缓冲 (115 KB)，把宝贵的内部 SRAM 全留给 Wi-Fi / BLE / DMA
    const allocator = idf.PsramAllocator.allocator();
    const fb = try allocator.alloc(u16, st7789.pixel_count);
    defer allocator.free(fb);
    log.info("帧缓冲就绪 (115 KB)，剩余可用内存: {d} KB", .{idf.PsramAllocator.freeSize() / 1024});

    // 3. 初始化 1.54 寸 ST7789 彩屏 (纯 Zig 裸机 SPI2 + LEDC 5kHz PWM 调光)
    const screen = st7789.St7789.init();
    screen.setBrightness(config.settings.brightness);
    var face = pet_face.PetFace{ .mood = .happy };
    face.render(fb);
    screen.flush(fb);
    log.info("ST7789 彩屏已点亮 (亮度 {d}%)", .{config.settings.brightness});

    // 4. 初始化音频 (ICS-43434 + MAX98357A) 并播放开机提示音
    var snd = try audio.Audio.init();
    try snd.playStartupChime();
    try snd.startBeepWorker();
    log.info("I2S 音频就绪 (音量 {d}%)", .{config.settings.volume});

    // 5. 初始化红外收发 (纯 Zig 裸机 RMT 38kHz)
    const ir_dev = ir.IrTransceiver.init();
    log.info("红外裸机 RMT 就绪 (TX=GPIO{d}, RX=GPIO{d})", .{ board.ir.pin_tx, board.ir.pin_rx });

    // 6. 连接 Wi-Fi (优先 NVS -> 回退 board.zig -> 无配置时保持待 BLE 配网态)
    wifi.initAndConnect() catch |err| {
        log.warn("Wi-Fi 初始化失败: {s}", .{@errorName(err)});
    };

    // 7. 启动纯 Zig 局域网 Web 控制台 (HTTP :80) 与 mDNS 响应器 (http://minibot.local/)
    web.start() catch |err| {
        log.warn("Web 控制台启动失败: {s}", .{@errorName(err)});
    };
    mdns.start() catch |err| {
        log.warn("mDNS 启动失败: {s}", .{@errorName(err)});
    };

    // 8. 启动蓝牙 BLE (NimBLE)：未配网时自动开启商业级纯 BLE 配网；已配网时按配置按需启动
    if (wifi.getState() == .unconfigured) {
        ble.enterProvisioning();
    } else {
        ble.init(config.settings.ble_enabled) catch |err| {
            log.warn("BLE 蓝牙初始化失败: {s}", .{@errorName(err)});
        };
    }

    // 9. 启动双协议语音客户端 (小智协议 & OpenAI Realtime)
    voice.start(&snd, &ir_dev) catch |err| {
        log.warn("语音客户端启动失败: {s}", .{@errorName(err)});
    };

    // 9. 纯 Zig 裸机初始化 BOOT 按键 (低电平有效) 和 TTP223 触摸引脚 (高电平有效)
    const boot_btn = gpio.Pin.initInput(@intCast(board.input.pin_boot_btn), .up);
    const touch_pin = gpio.Pin.initInput(@intCast(board.input.pin_touch), .down);

    // 10. 主循环：30 FPS 刷新动效 + 响应 Web 控制台、BLE、红外学习/发射、摸头与按键
    const moods = [_]pet_face.Mood{ .idle, .happy, .angry, .shy, .shocked, .sleepy, .thinking, .listening, .speaking };
    var mood_idx: usize = 0;
    var was_boot = !boot_btn.read();
    var boot_hold_frames: u32 = 0;
    var boot_long_triggered = false;
    var was_touch = touch_pin.read();
    var ble_prov_close_countdown: u32 = 0;
    var basic_save_countdown: u32 = 0;

    // 红外学习状态机 (10 秒窗口)
    var learning_slot: ?usize = null;
    var learning_name: [24]u8 = @splat(0);
    var learning_name_len: usize = 0;
    var learning_timeout_frames: u32 = 0;

    var ir_buf: [config.max_ir_symbols]ir.Symbol = undefined;
    var tx_buf: [config.max_ir_symbols]ir.Symbol = undefined;
    var loop_frames: u32 = 0;

    while (true) {
        loop_frames +%= 1;
        if (loop_frames % 30 == 0) {
            web.setUptimeSeconds(loop_frames / 30);
        }

        // 处理 Web 控制台发起的红外学习请求
        var req_name_buf: [24]u8 = undefined;
        if (web.takePendingLearn(&req_name_buf)) |req| {
            learning_slot = req.slot;
            learning_name_len = req.name.len;
            @memcpy(learning_name[0..req.name.len], req.name);
            learning_timeout_frames = 300; // 300 * 33ms ≈ 10 秒
            web.setLearningSlot(@intCast(req.slot));
            face.mood = .listening;
            log.info("进入红外学习模式: 槽位#{d} \"{s}\" (等待 10 秒)", .{ req.slot + 1, req.name });
        }

        // 轮询红外接收
        if (ir_dev.pollReceive(&ir_buf)) |sym_count| {
            if (learning_slot) |slot_idx| {
                config.saveIrSlot(slot_idx, learning_name[0..learning_name_len], ir_buf[0..sym_count]) catch |err| {
                    log.err("保存红外波形失败: {s}", .{@errorName(err)});
                };
                learning_slot = null;
                learning_timeout_frames = 0;
                web.setLearningSlot(-1);
                face.mood = .happy;
            } else {
                if (ir.IrTransceiver.decodeNec(ir_buf[0..sym_count])) |nec| {
                    log.info("收到 NEC 红外码: addr=0x{X:0>2}, cmd=0x{X:0>2}", .{ nec.address, nec.command });
                } else {
                    log.info("收到原始红外波形: {d} 个符号", .{sym_count});
                }
                face.mood = .happy;
            }
        }

        // 红外学习超时处理
        if (learning_timeout_frames > 0) {
            learning_timeout_frames -= 1;
            if (learning_timeout_frames == 0) {
                learning_slot = null;
                web.setLearningSlot(-1);
                face.mood = .idle;
                log.info("红外学习超时退出", .{});
            }
        }

        // 响应 Web 控制台发来的红外发射（槽位原始波形 / NEC 快捷测试）
        if (web.takePendingIrSlot()) |slot_idx| {
            if (slot_idx < config.max_ir_slots and config.ir_slots[slot_idx].used != 0) {
                const slot = &config.ir_slots[slot_idx];
                const cnt = @min(@as(usize, slot.sym_count), tx_buf.len);
                for (0..cnt) |i| tx_buf[i] = @bitCast(slot.symbols[i]);
                ir_dev.sendRawSymbols(tx_buf[0..cnt]);
                log.info("发射已学习红外槽位 #{d} \"{s}\" ({d} 脉冲)", .{ slot_idx + 1, slot.nameSlice(), cnt });
            }
        }
        if (web.takePendingIrNec()) |cmd| {
            ir_dev.sendNec(.{ .address = cmd.addr, .command = cmd.cmd });
            log.info("Web 触发 NEC 红外发射: addr=0x{X:0>2}, cmd=0x{X:0>2}", .{ cmd.addr, cmd.cmd });
        }
        if (web.takePendingIrTest()) |t| {
            const kind = std.enums.fromInt(ir.DeviceKind, t.kind) orelse .ac;
            if (kind == .ac) {
                const brand = std.enums.fromInt(ir.AcBrand, t.brand) orelse .gree;
                ir_dev.sendAc(brand, .{ .power = true, .mode = .cool, .temp = 26 });
            } else {
                ir_dev.sendPresetKey(kind, t.brand, .power);
            }
            log.info("红外配对测试发射: kind={s}, brand={d}", .{ @tagName(kind), t.brand });
        }

        // 响应屏幕 PWM 亮度调节 & 音量调节提示音（异步不阻塞）+ 延迟 2 秒落盘 NVS
        if (web.takePendingBrightness()) |br| {
            screen.setBrightness(br);
            log.info("屏幕亮度已调整为 {d}%", .{br});
        }
        if (web.takePendingVolumeBeep()) {
            snd.triggerBeep();
            log.info("喇叭音量已调整为 {d}%", .{config.settings.volume});
        }
        if (web.takePendingBasicSave()) {
            basic_save_countdown = 60; // 停手 2 秒后再统一写一次 Flash
        }
        if (basic_save_countdown > 0) {
            basic_save_countdown -= 1;
            if (basic_save_countdown == 0) {
                config.saveBasic() catch {};
            }
        }

        // 响应 BLE / Web / 语音服务表情切换，以及 BLE 异步 Wi-Fi 扫描/状态推送
        ble.pollTasks();
        if (ble.takePendingMood()) |m| face.mood = m;
        if (web.takePendingMood()) |m| face.mood = m;
        if (voice.takePendingMood()) |m| face.mood = m;

        // 响应系统维护指令 (重启 / 恢复出厂)
        switch (web.takePendingSysAction()) {
            .none => {},
            .reboot => {
                log.warn("收到 Web 重启指令，即将重启...", .{});
                os.sleepMs(300);
                hal_sys.reboot();
            },
            .factory_reset => {
                os.sleepMs(300);
                config.factoryReset();
            },
        }

        // 刚连上家庭 Wi-Fi：切开心表情、广播 mDNS (minibot.local) 并经由 BLE 实时推送局域网 IP，5 秒后自动退出 BLE 配网
        if (wifi.takeJustConnected()) {
            face.mood = .happy;
            net.sendMdnsAnnounce();
            ble.notifyStatus();
            if (ble.isProvisioning()) ble_prov_close_countdown = 150;
        }
        if (wifi.takeJustFailed()) |_| {
            if (ble.isProvisioning()) {
                ble.notifyStatus();
            } else {
                // 连网连续失败 3 次（如换了路由器/密码错误）：自动呼出 3 分钟 BLE 配网窗口并显示屏幕 PIN
                ble.enterProvisioning();
                face.mood = .listening;
            }
        }
        if (ble_prov_close_countdown > 0) {
            ble_prov_close_countdown -= 1;
            if (ble_prov_close_countdown == 0) {
                ble.exitProvisioning(config.settings.ble_enabled);
            }
        }

        // BOOT 键：长按 3 秒进入商业级 BLE 配网模式，短按唤醒/切表情
        const boot_now = !boot_btn.read();
        if (boot_now) {
            boot_hold_frames += 1;
            if (boot_hold_frames == 90 and !boot_long_triggered) {
                boot_long_triggered = true;
                ble_prov_close_countdown = 0;
                ble.enterProvisioning();
                face.mood = .listening;
                snd.triggerBeep();
            }
        } else {
            if (was_boot and !boot_long_triggered and boot_hold_frames >= 1) {
                if (voice.isConnected()) {
                    voice.toggleListen();
                } else {
                    mood_idx = (mood_idx + 1) % moods.len;
                    face.mood = moods[mood_idx];
                    snd.triggerBeep();
                }
            }
            boot_hold_frames = 0;
            boot_long_triggered = false;
        }
        was_boot = boot_now;

        // TTP223 摸头互动（说话中摸头可直接打断闭嘴；待机时摸头切换表情）
        const touch_now = touch_pin.read();
        if (touch_now and !was_touch) {
            if (voice.isConnected() and snd.isPlaying()) {
                voice.toggleListen();
            } else {
                mood_idx = (mood_idx + 1) % moods.len;
                face.mood = moods[mood_idx];
            }
        }
        was_touch = touch_now;

        web.setCurrentMood(face.mood);
        face.render(fb);
        if (ble.isProvisioning()) {
            pin_overlay.drawPinBanner(fb, config.settings.webPin());
        }
        screen.flush(fb);

        os.sleepMs(33);
    }
}

pub const panic = idf.panic;
const log = std.log.scoped(.pet);
pub const std_options: std.Options = .{
    .log_level = .info,
    .logFn = idf.stdLogFn,
};
