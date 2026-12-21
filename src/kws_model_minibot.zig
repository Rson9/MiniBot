//! 内置唤醒词 "MiniBot" 量化权重数据 (int8 对称量化，约 4KB Flash)
//!
//! 本文件由 Colab 训练脚本自动生成；未导入训练权重前 `is_trained = false`，
//! 固件会自动回退到自定义唤醒词模式。将 Colab 导出的同名文件直接覆盖到此处即可启用。

pub const wake_word_name = "MiniBot";

/// 是否已导入真实训练权重（Colab 导出文件会自动设为 true）
pub const is_trained: bool = false;

/// 触发阈值（sigmoid 概率，Colab 导出时可根据验证集自动填入最佳值）
pub const default_threshold: f32 = 0.85;

// Layer 1: Conv1D(12 -> 24, k=5, s=2, p=2)
pub const conv1_scale: f32 = 0.0;
pub const conv1_w: [24 * 12 * 5]i8 = @splat(0);
pub const conv1_b: [24]f32 = @splat(0);

// Layer 2a: Depthwise Conv1D(24, k=5, s=2, p=2)
pub const dw2_scale: f32 = 0.0;
pub const dw2_w: [24 * 5]i8 = @splat(0);
pub const dw2_b: [24]f32 = @splat(0);

// Layer 2b: Pointwise Conv1D(24 -> 32, k=1)
pub const pw2_scale: f32 = 0.0;
pub const pw2_w: [32 * 24]i8 = @splat(0);
pub const pw2_b: [32]f32 = @splat(0);

// Layer 3a: Depthwise Conv1D(32, k=3, s=2, p=1)
pub const dw3_scale: f32 = 0.0;
pub const dw3_w: [32 * 3]i8 = @splat(0);
pub const dw3_b: [32]f32 = @splat(0);

// Layer 3b: Pointwise Conv1D(32 -> 32, k=1)
pub const pw3_scale: f32 = 0.0;
pub const pw3_w: [32 * 32]i8 = @splat(0);
pub const pw3_b: [32]f32 = @splat(0);

// Linear Head: 32 -> 1
pub const fc_scale: f32 = 0.0;
pub const fc_w: [32]i8 = @splat(0);
pub const fc_b: f32 = -10.0;
