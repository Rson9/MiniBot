//! 多架构裸机上下文切换原语 (RISC-V RV32IMAC / Xtensa LX7 / Host 测试桩)
//! 为纯 Zig 调度器提供栈帧初始化与 callee-saved 寄存器保存/恢复。

const std = @import("std");
const builtin = @import("builtin");

pub const arch = builtin.cpu.arch;

/// RISC-V RV32IMAC 被调用者保存上下文帧 (ra + s0..s11 = 13 words = 52 bytes)
pub const RiscvFrame = extern struct {
    ra: u32 = 0,
    s0: u32 = 0, // 初始用于传递 entry
    s1: u32 = 0, // 初始用于传递 arg
    s2: u32 = 0,
    s3: u32 = 0,
    s4: u32 = 0,
    s5: u32 = 0,
    s6: u32 = 0,
    s7: u32 = 0,
    s8: u32 = 0,
    s9: u32 = 0,
    s10: u32 = 0,
    s11: u32 = 0,
};

/// Xtensa LX7 Call0 / 协作切换上下文帧 (a0, a12..a15, ps, sar + 对齐填充 = 8 words = 32 bytes)
pub const XtensaFrame = extern struct {
    a0: u32 = 0, // 返回地址 / trampoline
    a12: u32 = 0, // 初始用于传递 entry
    a13: u32 = 0, // 初始用于传递 arg
    a14: u32 = 0,
    a15: u32 = 0,
    ps: u32 = 0,
    sar: u32 = 0,
    _pad: u32 = 0,
};

/// 在任务栈顶构造初始上下文帧（16 字节对齐），返回初始栈指针 sp
pub fn initStackFrame(
    stack_buf: []u8,
    trampoline: usize,
    entry: usize,
    arg: usize,
) usize {
    const raw_top = @intFromPtr(stack_buf.ptr) + stack_buf.len;
    const aligned_top = raw_top & ~@as(usize, 0xF);

    if (arch == .riscv32) {
        const sp = (aligned_top - @sizeOf(RiscvFrame)) & ~@as(usize, 0xF);
        const frame: *RiscvFrame = @ptrFromInt(sp);
        frame.* = .{
            .ra = @truncate(trampoline),
            .s0 = @truncate(entry),
            .s1 = @truncate(arg),
        };
        return sp;
    } else if (arch == .xtensa) {
        const sp = (aligned_top - @sizeOf(XtensaFrame)) & ~@as(usize, 0xF);
        const frame: *XtensaFrame = @ptrFromInt(sp);
        frame.* = .{
            .a0 = @truncate(trampoline),
            .a12 = @truncate(entry),
            .a13 = @truncate(arg),
        };
        return sp;
    } else {
        // Host 单元测试模式：仅返回 16 字节对齐的虚拟栈顶
        return aligned_top - 64;
    }
}

/// 原子切换当前核的上下文：将当前寄存器压栈并把 sp 存入 old_sp，再从 new_sp 恢复寄存器并返回
pub fn switchContext(old_sp: *usize, new_sp: usize) void {
    if (arch == .riscv32) {
        riscvSwitch(old_sp, new_sp);
    } else if (arch == .xtensa) {
        xtensaSwitch(old_sp, new_sp);
    } else {
        // Host 单测不切真实 CPU 栈，仅记录 sp
        old_sp.* = new_sp;
    }
}

fn riscvSwitch(old_sp: *usize, new_sp: usize) callconv(.c) void {
    if (comptime arch != .riscv32) unreachable;
    asm volatile (
        \\addi sp, sp, -52
        \\sw ra,  0(sp)
        \\sw s0,  4(sp)
        \\sw s1,  8(sp)
        \\sw s2,  12(sp)
        \\sw s3,  16(sp)
        \\sw s4,  20(sp)
        \\sw s5,  24(sp)
        \\sw s6,  28(sp)
        \\sw s7,  32(sp)
        \\sw s8,  36(sp)
        \\sw s9,  40(sp)
        \\sw s10, 44(sp)
        \\sw s11, 48(sp)
        \\sw sp,  0(%[old])
        \\mv sp,  %[new]
        \\lw ra,  0(sp)
        \\lw s0,  4(sp)
        \\lw s1,  8(sp)
        \\lw s2,  12(sp)
        \\lw s3,  16(sp)
        \\lw s4,  20(sp)
        \\lw s5,  24(sp)
        \\lw s6,  28(sp)
        \\lw s7,  32(sp)
        \\lw s8,  36(sp)
        \\lw s9,  40(sp)
        \\lw s10, 44(sp)
        \\lw s11, 48(sp)
        \\addi sp, sp, 52
        :
        : [old] "r" (old_sp),
          [new] "r" (new_sp),
        : .{ .memory = true }
    );
}

fn xtensaSwitch(old_sp: *usize, new_sp: usize) callconv(.c) void {
    if (comptime arch != .xtensa) unreachable;
    // Xtensa LX7 callee-saved (a12-a15, sar) 保存/恢复骨架
    asm volatile (
        \\addi a1, a1, -32
        \\s32i a0,  a1, 0
        \\s32i a12, a1, 4
        \\s32i a13, a1, 8
        \\s32i a14, a1, 12
        \\s32i a15, a1, 16
        \\rsr.sar a12
        \\s32i a12, a1, 24
        \\s32i a1,  %[old], 0
        \\mov  a1,  %[new]
        \\l32i a12, a1, 24
        \\wsr.sar a12
        \\l32i a0,  a1, 0
        \\l32i a12, a1, 4
        \\l32i a13, a1, 8
        \\l32i a14, a1, 12
        \\l32i a15, a1, 16
        \\addi a1, a1, 32
        :
        : [old] "r" (old_sp),
          [new] "r" (new_sp),
        : .{ .memory = true }
    );
}

test "context frame sizes and 16-byte stack alignment" {
    try std.testing.expectEqual(@as(usize, 52), @sizeOf(RiscvFrame));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(XtensaFrame));

    var stack: [512]u8 align(16) = @splat(0);
    const sp = initStackFrame(&stack, 0x1000, 0x2000, 0x3000);
    try std.testing.expectEqual(@as(usize, 0), sp & 0xF);
    try std.testing.expect(sp >= @intFromPtr(&stack[0]));
    try std.testing.expect(sp < @intFromPtr(&stack[0]) + stack.len);
}
