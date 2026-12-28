const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const board_name = b.option([]const u8, "board", "目标开发板配置 (默认 esp32s3_n16r8，可选 esp32s3_devkitc)") orelse "esp32s3_n16r8";
    const sched_backend = b.option([]const u8, "sched", "任务调度后端 (默认 freertos，可选 native 实验性纯 Zig 调度器)") orelse "freertos";

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "board_name", board_name);
    build_options.addOption([]const u8, "sched_backend", sched_backend);

    // 固定目标：ESP32-S3 (Xtensa LX7)
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .xtensa,
        .cpu_model = .{ .explicit = &std.Target.xtensa.cpu.esp32s3 },
        .os_tag = .freestanding,
        .abi = .none,
    });

    // 1. 用 Zig 编译桌宠目标文件 app_zig.o（零外部 IDF 绑定模块，2.35 MB imports/ 已彻底移除）
    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app_mod.addOptions("build_options", build_options);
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
        "--chip",
        "esp32s3",
        "elf2image",
        "--flash-mode",
        "dio",
        "--flash-freq",
        "80m",
        "--flash-size",
        "16MB",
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
        "--chip",
        "esp32s3",
        "-b",
        "921600",
        "--before",
        "default-reset",
        "--after",
        "hard-reset",
    });
    if (port) |p| {
        flash_cmd.addArgs(&.{ "-p", p });
    }
    flash_cmd.addArgs(&.{
        "write-flash",
        "--flash-mode",
        "dio",
        "--flash-freq",
        "80m",
        "--flash-size",
        "16MB",
        "0x0",
        "libs/esp32s3/boot/bootloader.bin",
        "0x8000",
        "libs/esp32s3/boot/partition-table.bin",
        "0x10000",
    });
    flash_cmd.addFileArg(bin_file);

    const flash_step = b.step("flash", "编译并烧录固件到 ESP32-S3-N16R8");
    flash_step.dependOn(&flash_cmd.step);

    // 5. `zig build preview` 本机软件测试：直接渲染 5 种桌宠表情到 zig-out/pet_preview.bmp
    const pet_face_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/pet_face.zig"),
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

    // 7. `zig build check-c6` 验证多芯片 HAL + Core 在 ESP32-C6 (RISC-V RV32IMAC) 下的交叉编译
    const c6_target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c }),
        .os_tag = .freestanding,
        .abi = .none,
    });
    const c6_opts = b.addOptions();
    c6_opts.addOption([]const u8, "board_name", "esp32c6_devkit");
    c6_opts.addOption([]const u8, "sched_backend", "native");
    const c6_mod = b.createModule(.{
        .root_source_file = b.path("src/esp32c6_smoke.zig"),
        .target = c6_target,
        .optimize = .ReleaseSafe,
    });
    c6_mod.addOptions("build_options", c6_opts);
    const c6_obj = b.addObject(.{
        .name = "esp32c6_smoke",
        .root_module = c6_mod,
    });
    const check_c6_step = b.step("check-c6", "验证 ESP32-C6 (RISC-V RV32IMAC) 多芯片 HAL 交叉编译");
    check_c6_step.dependOn(&c6_obj.step);
}
