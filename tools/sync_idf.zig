//! 纯 Zig 编写的 ESP-IDF 底座同步工具
//! 用法: zig build update-idf
//! 自动在 /tmp 临时目录中调用本机 ~/esp/esp-idf 为 ESP32-S3-N16R8 编译并提取静态库到 libs/esp32s3/

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

const cmake_root =
    \\cmake_minimum_required(VERSION 3.16)
    \\include($ENV{IDF_PATH}/tools/cmake/project.cmake)
    \\project(esp32s3_sdk_sync)
    \\
;

const cmake_main =
    \\idf_component_register(
    \\    SRCS "dummy.c"
    \\    REQUIRES
    \\        nvs_flash
    \\        esp_wifi
    \\        esp_netif
    \\        esp_event
    \\        bt
    \\        esp_driver_i2s
    \\        esp_http_client
    \\)
    \\
;

const dummy_c = "void app_main(void) {}\n";

const partitions_csv =
    \\# Name,   Type, SubType, Offset,  Size, Flags
    \\nvs,      data, nvs,     0x9000,  0x6000,
    \\phy_init, data, phy,     0xf000,  0x1000,
    \\factory,  app,  factory, 0x10000, 4M,
    \\
;

const sdkconfig_defaults =
    \\CONFIG_IDF_TARGET="esp32s3"
    \\CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ_240=y
    \\CONFIG_ESPTOOLPY_FLASHSIZE_16MB=y
    \\CONFIG_ESPTOOLPY_FLASHMODE_QIO=y
    \\CONFIG_ESPTOOLPY_FLASHFREQ_80M=y
    \\CONFIG_PARTITION_TABLE_CUSTOM=y
    \\CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions.csv"
    \\CONFIG_SPIRAM=y
    \\CONFIG_SPIRAM_MODE_OCT=y
    \\CONFIG_SPIRAM_SPEED_80M=y
    \\CONFIG_SPIRAM_BOOT_INIT=y
    \\CONFIG_SPIRAM_USE_MALLOC=y
    \\CONFIG_ESP_WIFI_ENABLED=y
    \\CONFIG_BT_ENABLED=y
    \\CONFIG_BT_NIMBLE_ENABLED=y
    \\CONFIG_BT_NIMBLE_ROLE_CENTRAL=n
    \\CONFIG_BT_NIMBLE_ROLE_OBSERVER=n
    \\CONFIG_BT_NIMBLE_ROLE_PERIPHERAL=y
    \\CONFIG_BT_NIMBLE_ROLE_BROADCASTER=y
    \\CONFIG_BT_NIMBLE_NVS_PERSIST=y
    \\CONFIG_BT_NIMBLE_PINNED_TO_CORE=0
    \\CONFIG_ESP_COEX_SW_COEXIST_ENABLE=y
    \\CONFIG_ESP_MAIN_TASK_STACK_SIZE=16384
    \\CONFIG_FREERTOS_HZ=1000
    \\CONFIG_COMPILER_OPTIMIZATION_PERF=y
    \\
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;
    const cwd = Dir.cwd();

    const home = init.environ_map.get("HOME") orelse return error.MissingHome;
    const idf_path = init.environ_map.get("IDF_PATH") orelse
        try std.fs.path.join(allocator, &.{ home, "esp", "esp-idf" });

    // 检查是否传入了目标版本号（例: zig build update-idf -- v6.2.0）
    var target_version: ?[]const u8 = null;
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    _ = arg_it.next(); // skip argv[0]
    if (arg_it.next()) |ver| {
        target_version = ver;
    }

    if (target_version) |ver| {
        std.debug.print("==> 正在从乐鑫官方 CDN 下载并安装 ESP-IDF {s} 到 {s}...\n", .{ ver, idf_path });
        const upgrade_cmd = try std.fmt.allocPrint(
            allocator,
            "set -e; " ++
                "VER=\"{s}\"; IDF_DIR=\"{s}\"; ESP_ROOT=\"$(dirname \"$IDF_DIR\")\"; " ++
                "ZIP=\"$ESP_ROOT/esp-idf-$VER.zip\"; " ++
                "mkdir -p \"$ESP_ROOT\"; " ++
                "rm -rf \"$IDF_DIR\" \"$ESP_ROOT/esp-idf-$VER\" \"$ZIP\"; " ++
                "curl -fL --progress-bar \"https://dl.espressif.cn/github_assets/espressif/esp-idf/releases/download/$VER/esp-idf-$VER.zip\" -o \"$ZIP\"; " ++
                "unzip -q \"$ZIP\" -d \"$ESP_ROOT\"; " ++
                "mv \"$ESP_ROOT/esp-idf-$VER\" \"$IDF_DIR\"; " ++
                "rm -f \"$ZIP\"; " ++
                "export IDF_GITHUB_ASSETS=\"dl.espressif.cn/github_assets\"; " ++
                "export IDF_PATH=\"$IDF_DIR\"; " ++
                "PY=\"$HOME/.local/bin/python3.12\"; [ -x \"$PY\" ] || PY=\"$(which python3)\"; " ++
                "\"$PY\" \"$IDF_DIR/tools/idf_tools.py\" install --targets=esp32s3; " ++
                "\"$PY\" \"$IDF_DIR/tools/idf_tools.py\" install-python-env",
            .{ ver, idf_path },
        );
        var up_child = try std.process.spawn(io, .{ .argv = &.{ "bash", "-c", upgrade_cmd } });
        const up_term = try up_child.wait(io);
        switch (up_term) {
            .exited => |code| if (code != 0) return error.IdfUpgradeFailed,
            else => return error.IdfUpgradeFailed,
        }

        // 自动刷新 .envrc 中的工具链与 Python 虚拟环境路径
        const envrc_cmd = try std.fmt.allocPrint(
            allocator,
            "set -e; " ++
                "GCC_DIR=$(dirname \"$(ls -1 \"$HOME/.espressif/tools/xtensa-esp-elf\"/*/xtensa-esp-elf/bin/xtensa-esp32s3-elf-g++ | sort -r | head -n 1)\"); " ++
                "PY_DIR=$(dirname \"$(ls -1 \"$HOME/.espressif/python_env\"/idf*_env/bin/esptool | sort -r | head -n 1)\"); " ++
                "cat > .envrc <<EOF\n" ++
                "# ESP32-S3 纯 Zig 开发环境 (ESP-IDF {s}, 零 CMake / 零 idf.py)\n" ++
                "PATH_add \"\\$HOME/.espressif/tools/zig-xtensa/0.17.0-xtensa\"\n" ++
                "PATH_add \"$GCC_DIR\"\n" ++
                "PATH_add \"$PY_DIR\"\n" ++
                "EOF\n" ++
                "command -v direnv >/dev/null && direnv allow . || true",
            .{ver},
        );
        var rc_child = try std.process.spawn(io, .{ .argv = &.{ "bash", "-c", envrc_cmd } });
        _ = try rc_child.wait(io);
    }

    std.debug.print("==> 使用 ESP-IDF: {s}\n", .{idf_path});

    const tmp_path = "/tmp/esp32s3-idf-sync";
    cwd.deleteTree(io, tmp_path) catch {};
    defer cwd.deleteTree(io, tmp_path) catch {};

    const tmp_main = try std.fs.path.join(allocator, &.{ tmp_path, "main" });
    try cwd.createDirPath(io, tmp_main);

    var tmp_dir = try Dir.openDirAbsolute(io, tmp_path, .{});
    defer tmp_dir.close(io);

    try tmp_dir.writeFile(io, .{ .sub_path = "CMakeLists.txt", .data = cmake_root });
    try tmp_dir.writeFile(io, .{ .sub_path = "main/CMakeLists.txt", .data = cmake_main });
    try tmp_dir.writeFile(io, .{ .sub_path = "main/dummy.c", .data = dummy_c });
    try tmp_dir.writeFile(io, .{ .sub_path = "partitions.csv", .data = partitions_csv });
    try tmp_dir.writeFile(io, .{ .sub_path = "sdkconfig.defaults", .data = sdkconfig_defaults });

    // 调用本机 ESP-IDF 完成一次 ESP32-S3-N16R8 编译
    std.debug.print("==> 正在为 ESP32-S3-N16R8 构建底座静态库...\n", .{});
    const shell_cmd = try std.fmt.allocPrint(
        allocator,
        "export IDF_PATH=\"{s}\" && " ++
            "PY=$(ls -1 \"$HOME/.espressif/python_env\"/idf*_env/bin/python 2>/dev/null | sort -r | head -n 1) && " ++
            "eval \"$(\"$PY\" \"$IDF_PATH/tools/idf_tools.py\" export --format=shell 2>/dev/null | grep '^export ')\" && " ++
            "idf.py set-target esp32s3 && idf.py build",
        .{idf_path},
    );

    var child = try std.process.spawn(io, .{
        .argv = &.{ "bash", "-c", shell_cmd },
        .cwd = .{ .path = tmp_path },
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.IdfBuildFailed,
        else => return error.IdfBuildFailed,
    }

    // 重建 libs/esp32s3/
    cwd.deleteTree(io, "libs/esp32s3") catch {};
    try cwd.createDirPath(io, "libs/esp32s3/a");
    try cwd.createDirPath(io, "libs/esp32s3/ld");
    try cwd.createDirPath(io, "libs/esp32s3/boot");

    const build_path = try std.fs.path.join(allocator, &.{ tmp_path, "build" });

    try copyAbsToRel(io, try std.fs.path.join(allocator, &.{ build_path, "bootloader/bootloader.bin" }), "libs/esp32s3/boot/bootloader.bin");
    try copyAbsToRel(io, try std.fs.path.join(allocator, &.{ build_path, "partition_table/partition-table.bin" }), "libs/esp32s3/boot/partition-table.bin");
    try copyAbsToRel(io, try std.fs.path.join(allocator, &.{ build_path, "CMakeFiles/esp32s3_sdk_sync.elf.dir/project_elf_src_esp32s3.c.obj" }), "libs/esp32s3/project_elf_src_esp32s3.o");

    // 解析 build.ninja 中的链接规则
    const ninja_data = try tmp_dir.readFileAlloc(io, "build/build.ninja", allocator, .unlimited);
    const elf_marker = "build esp32s3_sdk_sync.elf:";
    const rule_start = std.mem.indexOf(u8, ninja_data, elf_marker) orelse return error.NinjaRuleNotFound;
    const after_header = std.mem.indexOfScalarPos(u8, ninja_data, rule_start, '\n') orelse return error.NinjaRuleNotFound;

    var flags_str: []const u8 = "";
    var link_flags_str: []const u8 = "";
    var link_libs_str: []const u8 = "";
    var link_path_str: []const u8 = "";

    var lines = std.mem.splitScalar(u8, ninja_data[after_header + 1 ..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ")) break;
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (std.mem.startsWith(u8, trimmed, "FLAGS = ")) {
            flags_str = trimmed["FLAGS = ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "LINK_FLAGS = ")) {
            link_flags_str = trimmed["LINK_FLAGS = ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "LINK_LIBRARIES = ")) {
            link_libs_str = trimmed["LINK_LIBRARIES = ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "LINK_PATH = ")) {
            link_path_str = trimmed["LINK_PATH = ".len..];
        }
    }

    // 拷贝所有 -L 目录下的 .ld 链接脚本
    var ld_count: usize = 0;
    var path_it = std.mem.tokenizeAny(u8, link_path_str, " \t");
    while (path_it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "-L")) {
            ld_count += try copyAllLdFiles(allocator, io, tok[2..]);
        }
    }

    var rsp: std.ArrayList(u8) = .empty;
    try rsp.appendSlice(allocator, "-nostartfiles\n--specs=picolibc.specs\n-fno-rtti\n");

    // 写入 FLAGS（过滤临时 build 路径）
    var flags_it = std.mem.tokenizeAny(u8, flags_str, " \t");
    while (flags_it.next()) |tok| {
        if (std.mem.indexOf(u8, tok, build_path) != null) continue;
        try rsp.appendSlice(allocator, tok);
        try rsp.append(allocator, '\n');
    }

    try rsp.appendSlice(allocator, "-Llibs/esp32s3/ld\n");

    // 处理 LINK_FLAGS
    var lf_tokens: std.ArrayList([]const u8) = .empty;
    var lf_it = std.mem.tokenizeAny(u8, link_flags_str, " \t");
    while (lf_it.next()) |tok| try lf_tokens.append(allocator, tok);

    var i: usize = 0;
    while (i < lf_tokens.items.len) : (i += 1) {
        const tok = lf_tokens.items[i];
        if (std.mem.startsWith(u8, tok, "-Wl,-Map=") or std.mem.startsWith(u8, tok, "-Wl,--Map=")) continue;
        if (std.mem.indexOf(u8, tok, build_path) != null) continue;
        if (std.mem.startsWith(u8, tok, "-L")) {
            ld_count += try copyAllLdFiles(allocator, io, tok[2..]);
            continue;
        }
        if (std.mem.eql(u8, tok, "-T") and i + 1 < lf_tokens.items.len) {
            const next = lf_tokens.items[i + 1];
            i += 1;
            if (std.fs.path.isAbsolute(next)) {
                const base = std.fs.path.basename(next);
                try copyAbsToRel(io, next, try std.fmt.allocPrint(allocator, "libs/esp32s3/ld/{s}", .{base}));
                try rsp.appendSlice(allocator, "-T\n");
                try rsp.appendSlice(allocator, base);
                try rsp.append(allocator, '\n');
            } else {
                try rsp.appendSlice(allocator, "-T\n");
                try rsp.appendSlice(allocator, next);
                try rsp.append(allocator, '\n');
            }
            continue;
        }
        try rsp.appendSlice(allocator, tok);
        try rsp.append(allocator, '\n');
    }

    try rsp.appendSlice(allocator, "libs/esp32s3/project_elf_src_esp32s3.o\n-Wl,--start-group\n");

    // 拷贝所有 .a 静态库（自动去重并避免同名冲突）
    var copied_map = std.StringHashMap([]const u8).init(allocator);
    var name_counts = std.StringHashMap(usize).init(allocator);
    var lib_count: usize = 0;

    var lib_it = std.mem.tokenizeAny(u8, link_libs_str, " \t");
    while (lib_it.next()) |tok| {
        if (std.mem.indexOf(u8, tok, "libmain.a") != null) continue;
        if (std.mem.endsWith(u8, tok, ".a") or std.mem.endsWith(u8, tok, ".o") or std.mem.endsWith(u8, tok, ".obj")) {
            const src_abs = if (std.fs.path.isAbsolute(tok))
                tok
            else
                try std.fs.path.join(allocator, &.{ build_path, tok });

            const rel_dst = if (copied_map.get(src_abs)) |existing|
                existing
            else blk: {
                const orig_base = std.fs.path.basename(src_abs);
                const gop = try name_counts.getOrPut(orig_base);
                const final_base = if (!gop.found_existing) b2: {
                    gop.value_ptr.* = 0;
                    break :b2 orig_base;
                } else b2: {
                    gop.value_ptr.* += 1;
                    const ext = std.fs.path.extension(orig_base);
                    const stem = orig_base[0 .. orig_base.len - ext.len];
                    break :b2 try std.fmt.allocPrint(allocator, "{s}_{d}{s}", .{ stem, gop.value_ptr.*, ext });
                };
                const dst = try std.fmt.allocPrint(allocator, "libs/esp32s3/a/{s}", .{final_base});
                try copyAbsToRel(io, src_abs, dst);
                try copied_map.put(src_abs, dst);
                lib_count += 1;
                break :blk dst;
            };

            try rsp.appendSlice(allocator, rel_dst);
            try rsp.append(allocator, '\n');
        } else {
            try rsp.appendSlice(allocator, tok);
            try rsp.append(allocator, '\n');
        }
    }

    try rsp.appendSlice(allocator, "-Wl,--end-group\n");
    try cwd.writeFile(io, .{ .sub_path = "libs/esp32s3/link_flags.rsp", .data = rsp.items });

    std.debug.print("==> 同步完成！已更新 {d} 个静态库与 {d} 个链接脚本。\n", .{ lib_count, ld_count });
}

fn copyAbsToRel(io: Io, src_abs: []const u8, dst_rel: []const u8) !void {
    const cwd = Dir.cwd();
    const src_dir_path = std.fs.path.dirname(src_abs) orelse "/";
    const src_base = std.fs.path.basename(src_abs);
    var src_dir = try Dir.openDirAbsolute(io, src_dir_path, .{});
    defer src_dir.close(io);
    try src_dir.copyFile(src_base, cwd, dst_rel, io, .{});
}

fn copyAllLdFiles(allocator: std.mem.Allocator, io: Io, dir_path: []const u8) !usize {
    const cwd = Dir.cwd();
    var dir = Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".ld")) {
            const dst = try std.fmt.allocPrint(allocator, "libs/esp32s3/ld/{s}", .{entry.name});
            try dir.copyFile(entry.name, cwd, dst, io, .{});
            count += 1;
        }
    }
    return count;
}
