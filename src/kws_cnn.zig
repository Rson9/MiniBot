//! 100% 纯 Zig 微型 1D DS-CNN 离线唤醒词推理引擎 (专为内置 "MiniBot" 设计)
//!
//! 特点:
//!   - 直接复用 `kws.FeatureExtractor` 的 12 维 MFCC 特征，与 Colab 训练端逐行对齐
//!   - 1.0 秒滑动窗 (50 帧 × 12 维) -> Conv1D -> 2×DS-Conv1D -> GAP -> Linear -> Sigmoid
//!   - 总参数量 ~3.6K (int8 权重仅 ~4KB Flash)，零堆分配，ESP32-S3 单次推理 < 1.5ms

const std = @import("std");
const kws = @import("kws.zig");
pub const model = @import("kws_model_minibot.zig");

pub const win_frames: usize = 50; // 50 * 20ms = 1.0s 滑动窗
pub const mfcc_dim: usize = kws.mfcc_dim; // 12
pub const stride_frames: usize = 5; // 每 5 帧 (100ms) 运行一次推理

/// 实时滑动窗 CNN 唤醒检测器（约 5KB RAM，建议与 WakeDetector 同放 PSRAM/堆）
pub const CnnWakeDetector = struct {
    /// 环形 MFCC 历史帧（保存最近 1.0 秒的原始 12 维 MFCC）
    ring: [win_frames][mfcc_dim]f32 = @splat(@splat(0)),
    write_pos: usize = 0,
    filled: usize = 0,
    since_infer: usize = 0,
    /// 连续命中计数（防单帧偶发尖峰误唤醒）
    hit_streak: u8 = 0,
    /// 512 点滑动 PCM 拼帧缓冲
    pcm_ring: [kws.fft_size]i16 = @splat(0),
    pcm_fill: usize = 0,

    pub fn reset(self: *CnnWakeDetector) void {
        self.write_pos = 0;
        self.filled = 0;
        self.since_infer = 0;
        self.hit_streak = 0;
        self.pcm_fill = 0;
    }

    /// 喂入麦克风 PCM（16kHz mono i16），每满 100ms (5 帧) 推理一次，返回是否唤醒及当前置信度
    pub fn feedPcm(
        self: *CnnWakeDetector,
        fe: *const kws.FeatureExtractor,
        samples: []const i16,
    ) struct { triggered: bool, score: f32 } {
        if (!model.is_trained) return .{ .triggered = false, .score = 0.0 };

        var idx: usize = 0;
        var last_score: f32 = 0.0;
        var triggered = false;

        while (idx < samples.len) {
            const need = kws.fft_size - self.pcm_fill;
            const take = @min(need, samples.len - idx);
            @memcpy(self.pcm_ring[self.pcm_fill .. self.pcm_fill + take], samples[idx .. idx + take]);
            self.pcm_fill += take;
            idx += take;

            if (self.pcm_fill == kws.fft_size) {
                fe.computeFrame(&self.pcm_ring, &self.ring[self.write_pos]);
                self.write_pos = (self.write_pos + 1) % win_frames;
                if (self.filled < win_frames) self.filled += 1;
                self.since_infer += 1;

                // 滑窗前移 20ms (320 样本)
                const keep = kws.fft_size - kws.hop_size;
                std.mem.copyForwards(i16, self.pcm_ring[0..keep], self.pcm_ring[kws.hop_size..kws.fft_size]);
                self.pcm_fill = keep;

                if (self.filled >= win_frames and self.since_infer >= stride_frames) {
                    self.since_infer = 0;
                    const prob = self.inferCurrentWindow();
                    if (prob > last_score) last_score = prob;
                    if (prob >= model.default_threshold) {
                        self.hit_streak +|= 1;
                        if (self.hit_streak >= 2) {
                            triggered = true;
                            self.reset();
                            break;
                        }
                    } else {
                        self.hit_streak = 0;
                    }
                }
            }
        }
        return .{ .triggered = triggered, .score = last_score };
    }

    /// 对当前 50 帧滑动窗做 CMVN + L2 归一化并执行前向推理
    pub fn inferCurrentWindow(self: *const CnnWakeDetector) f32 {
        var norm_in: [win_frames][mfcc_dim]f32 = undefined;

        // 1. 窗口级均值归一化 (CMVN)
        var mean: [mfcc_dim]f32 = @splat(0);
        for (0..win_frames) |t| {
            const src_idx = (self.write_pos + t) % win_frames;
            for (0..mfcc_dim) |d| mean[d] += self.ring[src_idx][d];
        }
        const inv_t: f32 = 1.0 / @as(f32, @floatFromInt(win_frames));
        for (0..mfcc_dim) |d| mean[d] *= inv_t;

        // 2. 逐帧 L2 归一化（与训练端 i8 量化输入保持完全一致）
        for (0..win_frames) |t| {
            const src_idx = (self.write_pos + t) % win_frames;
            var centered: [mfcc_dim]f32 = undefined;
            var norm_sq: f32 = 1e-6;
            for (0..mfcc_dim) |d| {
                const v = self.ring[src_idx][d] - mean[d];
                centered[d] = v;
                norm_sq += v * v;
            }
            const inv_norm = 1.0 / @sqrt(norm_sq);
            for (0..mfcc_dim) |d| {
                norm_in[t][d] = std.math.clamp(centered[d] * inv_norm, -1.0, 1.0);
            }
        }

        return forward(&norm_in);
    }
};

/// 纯 Zig 1D DS-CNN 前向推理: [50][12]f32 -> sigmoid 概率 [0, 1]
pub fn forward(x: *const [win_frames][mfcc_dim]f32) f32 {
    // Layer 1: Conv1D (50x12 -> 25x24, k=5, s=2, p=2) + ReLU
    var h1: [25][24]f32 = undefined;
    for (0..25) |t| {
        const t_center: isize = @intCast(t * 2);
        for (0..24) |oc| {
            var acc: f32 = 0.0;
            const w_oc_off = oc * 12 * 5;
            for (0..12) |ic| {
                const w_ic_off = w_oc_off + ic * 5;
                for (0..5) |k| {
                    const ti = t_center + @as(isize, @intCast(k)) - 2;
                    if (ti >= 0 and ti < win_frames) {
                        const w = @as(f32, @floatFromInt(model.conv1_w[w_ic_off + k]));
                        acc += x[@intCast(ti)][ic] * w;
                    }
                }
            }
            const v = acc * model.conv1_scale + model.conv1_b[oc];
            h1[t][oc] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 2a: Depthwise Conv1D (25x24 -> 13x24, k=5, s=2, p=2) + ReLU
    var h2_dw: [13][24]f32 = undefined;
    for (0..13) |t| {
        const t_center: isize = @intCast(t * 2);
        for (0..24) |c| {
            var acc: f32 = 0.0;
            const w_off = c * 5;
            for (0..5) |k| {
                const ti = t_center + @as(isize, @intCast(k)) - 2;
                if (ti >= 0 and ti < 25) {
                    const w = @as(f32, @floatFromInt(model.dw2_w[w_off + k]));
                    acc += h1[@intCast(ti)][c] * w;
                }
            }
            const v = acc * model.dw2_scale + model.dw2_b[c];
            h2_dw[t][c] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 2b: Pointwise Conv1D (13x24 -> 13x32, k=1) + ReLU
    var h2: [13][32]f32 = undefined;
    for (0..13) |t| {
        for (0..32) |oc| {
            var acc: f32 = 0.0;
            const w_off = oc * 24;
            for (0..24) |ic| {
                acc += h2_dw[t][ic] * @as(f32, @floatFromInt(model.pw2_w[w_off + ic]));
            }
            const v = acc * model.pw2_scale + model.pw2_b[oc];
            h2[t][oc] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 3a: Depthwise Conv1D (13x32 -> 7x32, k=3, s=2, p=1) + ReLU
    var h3_dw: [7][32]f32 = undefined;
    for (0..7) |t| {
        const t_center: isize = @intCast(t * 2);
        for (0..32) |c| {
            var acc: f32 = 0.0;
            const w_off = c * 3;
            for (0..3) |k| {
                const ti = t_center + @as(isize, @intCast(k)) - 1;
                if (ti >= 0 and ti < 13) {
                    const w = @as(f32, @floatFromInt(model.dw3_w[w_off + k]));
                    acc += h2[@intCast(ti)][c] * w;
                }
            }
            const v = acc * model.dw3_scale + model.dw3_b[c];
            h3_dw[t][c] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 3b: Pointwise Conv1D (7x32 -> 7x32, k=1) + ReLU + Global Average Pooling
    var gap: [32]f32 = @splat(0);
    for (0..7) |t| {
        for (0..32) |oc| {
            var acc: f32 = 0.0;
            const w_off = oc * 32;
            for (0..32) |ic| {
                acc += h3_dw[t][ic] * @as(f32, @floatFromInt(model.pw3_w[w_off + ic]));
            }
            const v = acc * model.pw3_scale + model.pw3_b[oc];
            if (v > 0.0) gap[oc] += v;
        }
    }

    // Linear Head (32 -> 1) + Sigmoid
    const inv_7: f32 = 1.0 / 7.0;
    var acc: f32 = 0.0;
    for (0..32) |c| {
        acc += (gap[c] * inv_7) * @as(f32, @floatFromInt(model.fc_w[c]));
    }
    const logit = std.math.clamp(acc * model.fc_scale + model.fc_b, -20.0, 20.0);
    return 1.0 / (1.0 + @exp(-logit));
}

// ======================== 本机单元测试 (zig test src/kws_cnn.zig) ========================

test "CnnWakeDetector forward pass produces finite probability in [0, 1]" {
    const zeros: [win_frames][mfcc_dim]f32 = @splat(@splat(0));
    const p = forward(&zeros);
    try std.testing.expect(p >= 0.0 and p <= 1.0);
    // 占位权重默认 fc_b = -10.0，应输出接近 0 的静音概率
    if (!model.is_trained) {
        try std.testing.expect(p < 0.01);
    }
}
