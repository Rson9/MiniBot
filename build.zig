const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    // 固定目标：ESP32-S3 (Xtensa LX7)
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .xtensa,
        .cpu_model = .{ .explicit = &std.Target.xtensa.cpu.esp32s3 },
        .os_tag = .freestanding,
        .abi = .none,
    });

    // 构建精简的 esp_idf Zig 绑定模块 (GPIO / SPI / RMT 已改为自研纯 Zig 裸机 HAL)
    const sys_mod = b.createModule(.{
        .root_source_file = b.path("imports/idf-sys.zig"),
    });
    const err_mod = b.createModule(.{
        .root_source_file = b.path("imports/error.zig"),
        .imports = &.{.{ .name = "sys", .module = sys_mod }},
    });
    const log_mod = b.createModule(.{
        .root_source_file = b.path("imports/logger.zig"),
        .imports = &.{.{ .name = "sys", .module = sys_mod }},
    });
    const heap_mod = b.createModule(.{
        .root_source_file = b.path("imports/heap.zig"),
        .imports = &.{.{ .name = "sys", .module = sys_mod }},
    });
    const hw_support_mod = b.createModule(.{
        .root_source_file = b.path("imports/hw_support.zig"),
        .imports = &.{.{ .name = "sys", .module = sys_mod }},
    });
    const panic_mod = b.createModule(.{
        .root_source_file = b.path("imports/panic.zig"),
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "hw_support", .module = hw_support_mod },
        },
    });
    const rtos_mod = b.createModule(.{
        .root_source_file = b.path("imports/rtos.zig"),
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "error", .module = err_mod },
        },
    });
    const i2s_mod = b.createModule(.{
        .root_source_file = b.path("imports/i2s.zig"),
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "error", .module = err_mod },
        },
    });

    const esp_idf_mod = b.createModule(.{
        .root_source_file = b.path("src/esp_idf.zig"),
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "error", .module = err_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "heap", .module = heap_mod },
            .{ .name = "panic", .module = panic_mod },
            .{ .name = "rtos", .module = rtos_mod },
            .{ .name = "i2s", .module = i2s_mod },
        },
    });

    // 1. 用 Zig 编译桌宠目标文件 app_zig.o
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "esp_idf", .module = esp_idf_mod },
        },
    });
    const app_obj = b.addObject(.{
        .name = "app_zig",
        .root_module = app_mod,
    });
    app_obj.link_function_sections = true;
    app_obj.link_data_sections = true;

    // 2. 链接 ESP32-S3 预编译底座静态库 -> minibot.elf
    const link_cmd = b.addSystemCommand(&.{
        "xtensa-esp32s3-elf-g++",
        "-o",
    });
    const elf_file = link_cmd.addOutputFileArg("minibot.elf");
    link_cmd.addArtifactArg(app_obj);
    link_cmd.addFileArg(b.path("libs/esp32s3/libopus.a"));
    link_cmd.addArg("@libs/esp32s3/link_flags.rsp");
    link_cmd.addFileInput(b.path("libs/esp32s3/link_flags.rsp"));

    // 3. 用 esptool 生成 ESP32-S3 固件 minibot.bin
    const bin_cmd = b.addSystemCommand(&.{
        "esptool",
        "--chip",       "esp32s3",
        "elf2image",
        "--flash-mode", "dio",
        "--flash-freq", "80m",
        "--flash-size", "16MB",
        "-o",
    });
    const bin_file = bin_cmd.addOutputFileArg("minibot.bin");
    bin_cmd.addFileArg(elf_file);

    const install_elf = b.addInstallFile(elf_file, "minibot.elf");
    const install_bin = b.addInstallFile(bin_file, "minibot.bin");
    b.getInstallStep().dependOn(&install_elf.step);
    b.getInstallStep().dependOn(&install_bin.step);

    // 4. `zig build flash` 一键烧录到 ESP32-S3-N16R8
    const port = b.option([]const u8, "port", "串口设备路径，如 /dev/cu.usbmodem1101");
    const flash_cmd = b.addSystemCommand(&.{
        "esptool",
        "--chip",   "esp32s3",
        "-b",       "460800",
        "--before", "default-reset",
        "--after",  "hard-reset",
    });
    if (port) |p| {
        flash_cmd.addArgs(&.{ "-p", p });
    }
    flash_cmd.addArgs(&.{
        "write-flash",
        "--flash-mode", "dio",
        "--flash-freq", "80m",
        "--flash-size", "16MB",
        "0x0",          "libs/esp32s3/boot/bootloader.bin",
        "0x8000",       "libs/esp32s3/boot/partition-table.bin",
        "0x10000",
    });
    flash_cmd.addFileArg(bin_file);

    const flash_step = b.step("flash", "编译并烧录固件到 ESP32-S3-N16R8");
    flash_step.dependOn(&flash_cmd.step);

    // 5. `zig build preview` 本机软件测试：直接渲染 5 种桌宠表情到 zig-out/pet_preview.bmp
    const pet_face_mod = b.createModule(.{
        .root_source_file = b.path("src/pet_face.zig"),
    });
    const preview_exe = b.addExecutable(.{
        .name = "preview_face",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/preview_face.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "pet_face", .module = pet_face_mod }},
        }),
    });
    const preview_run = b.addRunArtifact(preview_exe);
    const preview_step = b.step("preview", "本机软件渲染桌宠动态表情预览图 (zig-out/pet_preview.gif)");
    preview_step.dependOn(&preview_run.step);

    // 6. `zig build update-idf [-Didf=v6.2.0]` 纯 Zig 原生工具：升级并同步 ESP32-S3 底座静态库
    const idf_version = b.option([]const u8, "idf", "指定要升级并同步的 ESP-IDF 版本号，如 v6.2.0");
    const sync_exe = b.addExecutable(.{
        .name = "sync_idf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sync_idf.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        }),
    });
    const sync_run = b.addRunArtifact(sync_exe);
    if (idf_version) |ver| {
        sync_run.addArg(ver);
    }
    const update_idf_step = b.step("update-idf", "纯 Zig 工具：同步或升级 ESP-IDF（例: zig build update-idf -Didf=v6.2.0）");
    update_idf_step.dependOn(&sync_run.step);
}
