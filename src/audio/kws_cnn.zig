//! 100% 纯 Zig 微型 1D DS-CNN 离线唤醒词推理引擎 (支持标准 .kws 二进制模型零拷贝加载)
//!
//! 特点:
//!   - 直接复用 `kws.FeatureExtractor` 的 12 维 MFCC 特征，与训练端逐行对齐
//!   - 1.0 秒滑动窗 (50 帧 × 12 维) -> Conv1D -> 2×DS-Conv1D -> GAP -> Linear -> Sigmoid
//!   - 模型权重存放在独立二进制文件 `src/models/minibot.kws` (4120 字节)，通过 `@embedFile` 零拷贝映射
//!   - 零堆分配，ESP32-S3 单次推理 < 1.5ms

const std = @import("std");
const kws = @import("kws.zig");

pub const win_frames: usize = 50; // 50 * 20ms = 1.0s 滑动窗
pub const mfcc_dim: usize = kws.mfcc_dim; // 12
pub const stride_frames: usize = 3; // 每 3 帧 (60ms) 运行一次推理，提升快语速唤醒命中率

pub const model_magic = [4]u8{ 'M', 'K', 'W', 'S' };
pub const model_version: u16 = 1;

/// 标准 MiniBot KWS 二进制模型格式 (.kws，小端序，固定 4120 字节，零隐式对齐填充)
pub const KwsModelBlob = extern struct {
    // 32 字节文件头
    magic: [4]u8,
    version: u16,
    flags: u16, // bit0 = 1 表示已包含有效训练权重
    threshold: f32,
    name_len: u8,
    name: [19]u8,

    // 32 字节各层量化缩放系数与输出偏置
    conv1_scale: f32,
    dw2_scale: f32,
    pw2_scale: f32,
    dw3_scale: f32,
    pw3_scale: f32,
    fc_scale: f32,
    fc_b: f32,
    _reserved: u32,

    // 576 字节各层卷积偏置
    conv1_b: [24]f32,
    dw2_b: [24]f32,
    pw2_b: [32]f32,
    dw3_b: [32]f32,
    pw3_b: [32]f32,

    // 3480 字节 int8 对称量化权重
    conv1_w: [24 * 12 * 5]i8,
    dw2_w: [24 * 5]i8,
    pw2_w: [32 * 24]i8,
    dw3_w: [32 * 3]i8,
    pw3_w: [32 * 32]i8,
    fc_w: [32]i8,

    pub fn isValid(self: *const KwsModelBlob) bool {
        return std.mem.eql(u8, &self.magic, &model_magic) and
            self.version == model_version and
            (self.flags & 1) != 0;
    }

    pub fn nameSlice(self: *const KwsModelBlob) []const u8 {
        const n = @min(@as(usize, self.name_len), self.name.len);
        return self.name[0..n];
    }
};

const raw_minibot_bytes align(@alignOf(KwsModelBlob)) = @embedFile("../models/minibot.kws").*;
comptime {
    if (@sizeOf(KwsModelBlob) != 4120) {
        @compileError("KwsModelBlob layout size must be 4120 bytes");
    }
    if (raw_minibot_bytes.len != @sizeOf(KwsModelBlob)) {
        @compileError("src/models/minibot.kws binary size mismatch");
    }
}

/// 内置默认唤醒词 ("MiniBot") 零拷贝只读模型指针（位于 Flash .rodata）
pub const builtin_model: *const KwsModelBlob = @ptrCast(&raw_minibot_bytes);

pub fn isBuiltinReady() bool {
    return builtin_model.isValid();
}

pub fn builtinName() []const u8 {
    return builtin_model.nameSlice();
}

pub const DetectResult = struct {
    triggered: bool,
    score: f32,
};

/// 实时滑动窗 CNN 唤醒检测器（约 5KB RAM，建议与 WakeDetector 同放 PSRAM/堆）
pub const CnnWakeDetector = struct {
    /// 环形 MFCC 历史帧（保存最近 1.0 秒的原始 12 维 MFCC）
    ring: [win_frames][mfcc_dim]f32 = @splat(@splat(0)),
    /// 对应每帧是否为 VAD 判定的人声（防止安静底噪经 L2 归一化后误触发）
    speech_ring: [win_frames]u8 = @splat(0),
    write_pos: usize = 0,
    filled: usize = 0,
    since_infer: usize = 0,
    /// 连续命中计数（防单帧偶发尖峰误唤醒）
    hit_streak: u8 = 0,
    /// 512 点滑动 PCM 拼帧缓冲
    pcm_ring: [kws.fft_size]i16 = @splat(0),
    pcm_fill: usize = 0,
    /// 推理复用暂存缓冲（随 CnnWakeDetector 位于 PSRAM，避免占用 zig_voice 任务栈 ~8.6 KB）
    scratch: InferScratch = undefined,

    pub fn reset(self: *CnnWakeDetector) void {
        self.write_pos = 0;
        self.filled = 0;
        self.since_infer = 0;
        self.hit_streak = 0;
        self.pcm_fill = 0;
        @memset(&self.speech_ring, 0);
    }

    /// 喂入麦克风 PCM（16kHz mono i16）与 VAD 人声标志，每满 100ms (5 帧) 推理一次
    pub fn feedPcm(
        self: *CnnWakeDetector,
        fe: *const kws.FeatureExtractor,
        samples: []const i16,
        is_speech: bool,
    ) DetectResult {
        return self.feedPcmWithModel(fe, builtin_model, samples, is_speech);
    }

    pub fn feedPcmWithModel(
        self: *CnnWakeDetector,
        fe: *const kws.FeatureExtractor,
        m: *const KwsModelBlob,
        samples: []const i16,
        is_speech: bool,
    ) DetectResult {
        if (!m.isValid()) return .{ .triggered = false, .score = 0.0 };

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
                self.speech_ring[self.write_pos] = if (is_speech) 1 else 0;
                self.write_pos = (self.write_pos + 1) % win_frames;
                if (self.filled < win_frames) self.filled += 1;
                self.since_infer += 1;

                // 滑窗前移 20ms (320 样本)
                const keep = kws.fft_size - kws.hop_size;
                std.mem.copyForwards(i16, self.pcm_ring[0..keep], self.pcm_ring[kws.hop_size..kws.fft_size]);
                self.pcm_fill = keep;

                if (self.filled >= win_frames and self.since_infer >= stride_frames) {
                    self.since_infer = 0;
                    // 门控：1.0s 窗口内至少包含 12 帧 (~240ms) VAD 人声才跑 CNN，彻底杜绝安静底噪误唤醒
                    var speech_frames: usize = 0;
                    for (self.speech_ring) |s| speech_frames += s;
                    if (speech_frames < 12) {
                        self.hit_streak = 0;
                        continue;
                    }
                    const prob = self.inferCurrentWindow(m);
                    if (prob > last_score) last_score = prob;
                    if (prob >= 0.93) {
                        triggered = true;
                        self.reset();
                        break;
                    } else if (prob >= m.threshold * 0.92) {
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
    pub fn inferCurrentWindow(self: *CnnWakeDetector, m: *const KwsModelBlob) f32 {
        const norm_in = &self.scratch.norm_in;

        // 1. 窗口级均值归一化 (CMVN)
        var mean: [mfcc_dim]f32 = @splat(0);
        for (0..win_frames) |t| {
            const src_idx = (self.write_pos + t) % win_frames;
            for (0..mfcc_dim) |d| mean[d] += self.ring[src_idx][d];
        }
        const inv_t: f32 = 1.0 / @as(f32, @floatFromInt(win_frames));
        for (0..mfcc_dim) |d| mean[d] *= inv_t;

        // 2. 逐帧 L2 归一化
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

        return forwardWithScratch(m, norm_in, &self.scratch);
    }
};

pub const InferScratch = struct {
    norm_in: [win_frames][mfcc_dim]f32,
    h1: [25][24]f32,
    h2_dw: [13][24]f32,
    h2: [13][32]f32,
    h3_dw: [7][32]f32,
};

/// 纯 Zig 1D DS-CNN 前向推理: [50][12]f32 -> sigmoid 概率 [0, 1]
pub fn forward(m: *const KwsModelBlob, x: *const [win_frames][mfcc_dim]f32) f32 {
    var scratch: InferScratch = undefined;
    return forwardWithScratch(m, x, &scratch);
}

fn forwardWithScratch(m: *const KwsModelBlob, x: *const [win_frames][mfcc_dim]f32, s: *InferScratch) f32 {
    // Layer 1: Conv1D (50x12 -> 25x24, k=5, s=2, p=2) + ReLU
    const h1 = &s.h1;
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
                        const w = @as(f32, @floatFromInt(m.conv1_w[w_ic_off + k]));
                        acc += x[@intCast(ti)][ic] * w;
                    }
                }
            }
            const v = acc * m.conv1_scale + m.conv1_b[oc];
            h1[t][oc] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 2a: Depthwise Conv1D (25x24 -> 13x24, k=5, s=2, p=2) + ReLU
    const h2_dw = &s.h2_dw;
    for (0..13) |t| {
        const t_center: isize = @intCast(t * 2);
        for (0..24) |c| {
            var acc: f32 = 0.0;
            const w_off = c * 5;
            for (0..5) |k| {
                const ti = t_center + @as(isize, @intCast(k)) - 2;
                if (ti >= 0 and ti < 25) {
                    const w = @as(f32, @floatFromInt(m.dw2_w[w_off + k]));
                    acc += h1[@intCast(ti)][c] * w;
                }
            }
            const v = acc * m.dw2_scale + m.dw2_b[c];
            h2_dw[t][c] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 2b: Pointwise Conv1D (13x24 -> 13x32, k=1) + ReLU
    const h2 = &s.h2;
    for (0..13) |t| {
        for (0..32) |oc| {
            var acc: f32 = 0.0;
            const w_off = oc * 24;
            for (0..24) |ic| {
                acc += h2_dw[t][ic] * @as(f32, @floatFromInt(m.pw2_w[w_off + ic]));
            }
            const v = acc * m.pw2_scale + m.pw2_b[oc];
            h2[t][oc] = if (v > 0.0) v else 0.0;
        }
    }

    // Layer 3a: Depthwise Conv1D (13x32 -> 7x32, k=3, s=2, p=1) + ReLU
    const h3_dw = &s.h3_dw;
    for (0..7) |t| {
        const t_center: isize = @intCast(t * 2);
        for (0..32) |c| {
            var acc: f32 = 0.0;
            const w_off = c * 3;
            for (0..3) |k| {
                const ti = t_center + @as(isize, @intCast(k)) - 1;
                if (ti >= 0 and ti < 13) {
                    const w = @as(f32, @floatFromInt(m.dw3_w[w_off + k]));
                    acc += h2[@intCast(ti)][c] * w;
                }
            }
            const v = acc * m.dw3_scale + m.dw3_b[c];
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
                acc += h3_dw[t][ic] * @as(f32, @floatFromInt(m.pw3_w[w_off + ic]));
            }
            const v = acc * m.pw3_scale + m.pw3_b[oc];
            if (v > 0.0) gap[oc] += v;
        }
    }

    // Linear Head (32 -> 1) + Sigmoid
    const inv_7: f32 = 1.0 / 7.0;
    var acc: f32 = 0.0;
    for (0..32) |c| {
        acc += (gap[c] * inv_7) * @as(f32, @floatFromInt(m.fc_w[c]));
    }
    const logit = std.math.clamp(acc * m.fc_scale + m.fc_b, -20.0, 20.0);
    return 1.0 / (1.0 + @exp(-logit));
}

// ======================== 本机单元测试 (zig test src/kws_cnn.zig) ========================

test "builtin minibot.kws binary header is valid and silent input does not trigger" {
    try std.testing.expect(isBuiltinReady());
    try std.testing.expectEqualStrings("MiniBot", builtinName());
    try std.testing.expect(builtin_model.threshold >= 0.5 and builtin_model.threshold <= 0.99);

    const zeros: [win_frames][mfcc_dim]f32 = @splat(@splat(0));
    const p = forward(builtin_model, &zeros);
    try std.testing.expect(p >= 0.0 and p < builtin_model.threshold);
}
