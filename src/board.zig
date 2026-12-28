//! 编译期开发板分发入口（默认 esp32s3_n16r8，可通过 `zig build -Dboard=...` 切换）

const std = @import("std");
pub const types = @import("boards/types.zig");

pub const BoardKind = enum {
    esp32s3_n16r8,
    esp32s3_devkitc,
    esp32c6_devkit,
};

fn selectedBoard() type {
    const kind: BoardKind = if (@hasDecl(@import("root"), "board_override"))
        @import("root").board_override
    else if (hasBuildOptions())
        @field(BoardKind, @import("build_options").board_name)
    else
        .esp32s3_n16r8;

    return switch (kind) {
        .esp32s3_n16r8 => @import("boards/esp32s3_n16r8.zig"),
        .esp32s3_devkitc => @import("boards/esp32s3_devkitc.zig"),
        .esp32c6_devkit => @import("boards/esp32c6_devkit.zig"),
    };
}

fn hasBuildOptions() bool {
    return @import("builtin").is_test == false;
}

const active = selectedBoard();

comptime {
    types.validateBoard(active);
}

pub const name = active.name;
pub const capabilities = active.capabilities;
pub const display = active.display;
pub const mic = active.mic;
pub const speaker = active.speaker;
pub const ir = active.ir;
pub const input = active.input;
pub const wifi = active.wifi;

test "all board profiles pass comptime validation and capability sizing" {
    const s3 = @import("boards/esp32s3_n16r8.zig");
    const devkitc = @import("boards/esp32s3_devkitc.zig");
    const c6 = @import("boards/esp32c6_devkit.zig");

    comptime {
        types.validateBoard(s3);
        types.validateBoard(devkitc);
        types.validateBoard(c6);
    }

    try std.testing.expectEqual(types.Chip.esp32s3, s3.capabilities.chip);
    try std.testing.expectEqual(@as(usize, 32 * 1024), s3.capabilities.tcpRxBufSize());
    try std.testing.expectEqual(@as(usize, 256), s3.capabilities.audioRingFrames());

    try std.testing.expectEqual(types.Chip.esp32c6, c6.capabilities.chip);
    try std.testing.expectEqual(false, c6.capabilities.has_psram);
    try std.testing.expectEqual(@as(usize, 8 * 1024), c6.capabilities.tcpRxBufSize());
    try std.testing.expectEqual(@as(usize, 64), c6.capabilities.audioRingFrames());
}
