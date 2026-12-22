//! 100% 纯 Zig 微型双通道 1D DS-CNN 人声检测 (VAD) + 双讲打断 (DTD) 推理引擎
//!
//! 特点:
//!   - 复用 `kws.FeatureExtractor.computeLogMel` (20 维 Log-Mel 能量谱，与训练脚本逐字节对齐)
//!   - 双通道输入 (40 × 15): 20 维原始麦克风频谱 + 20 维喇叭参考频谱，300ms 滑动窗自动吸收 0..200ms DMA 延迟
//!   - 模型权重存放在 `src/models/vad_dtd.bin` (5544 字节 INT8)，`@embedFile` 零拷贝加载
//!   - 零堆/栈分配 (所有推理暂存位于 PSRAM 结构体中)，ESP32-S3 单次推理 < 0.6ms

const std = @import("std");
const kws = @import("kws.zig");

pub const win_frames: usize = 15; // 15 * 20ms = 300ms 滑窗
pub const mel_dim: usize = kws.num_mel_bins; // 20
pub const in_channels: usize = mel_dim * 2; // 40 (mic + ref)
pub const pool_last: usize = 8; // 池化最近 160ms
pub const stride_frames: usize = 2; // 每 40ms 推理一次 (~1.2% CPU)

pub const model_magic = [4]u8{ 'M', 'V', 'A', 'D' };
pub const model_version: u16 = 1;

/// 标准 MiniBot VAD+DTD 二进制模型格式 (小端序，固定 5544 字节)
pub const VadDtdModelBlob = extern struct {
    // 32B header
    magic: [4]u8,
    version: u16,
    flags: u16, // bit0 = 1 表示有效权重
    vad_threshold: f32,
    barge_threshold: f32,
    _reserved: [16]u8,

    // 32B scales + fc bias
    conv1_scale: f32,
    dw2_scale: f32,
    pw2_scale: f32,
    dw3_scale: f32,
    pw3_scale: f32,
    fc_scale: f32,
    fc_b: [2]f32,

    // 576B conv biases
    conv1_b: [24]f32,
    dw2_b: [24]f32,
    pw2_b: [32]f32,
    dw3_b: [32]f32,
    pw3_b: [32]f32,

    // 4904B int8 symmetric weights
    conv1_w: [24 * 40 * 3]i8,
    dw2_w: [24 * 3]i8,
    pw2_w: [32 * 24]i8,
    dw3_w: [32 * 3]i8,
    pw3_w: [32 * 32]i8,
    fc_w: [2 * 32]i8,

    pub fn isValid(self: *const VadDtdModelBlob) bool {
        return std.mem.eql(u8, &self.magic, &model_magic) and
            self.version == model_version and
            (self.flags & 1) != 0;
    }
};

comptime {
    if (@sizeOf(VadDtdModelBlob) != 5544) {
        @compileError("VadDtdModelBlob size must be exactly 5544 bytes");
    }
}

const builtin_model_bytes align(@alignOf(VadDtdModelBlob)) = @embedFile("../models/vad_dtd.bin").*;
pub const builtin_model: *const VadDtdModelBlob = @ptrCast(&builtin_model_bytes);

pub fn isBuiltinReady() bool {
    return builtin_model.isValid();
}

pub const DetectResult = struct {
    speech: bool,
    barge_in: bool,
    vad_prob: f32,
    barge_prob: f32,
};

/// 推理复用暂存缓冲（随 VadDtdDetector 位于 PSRAM，避免占用 zig_voice 任务栈）
const InferScratch = struct {
    x_in: [in_channels][win_frames]f32 = undefined,
    h1: [24][win_frames]f32 = undefined,
    h2_dw: [24][win_frames]f32 = undefined,
    h2: [32][win_frames]f32 = undefined,
    h3_dw: [32][win_frames]f32 = undefined,
    h3: [32][win_frames]f32 = undefined,
};

/// 实时流式双通道 VAD + DTD 检测器（放置于 PSRAM，约 15 KB）
pub const VadDtdDetector = struct {
    ring: [win_frames][in_channels]f32 = undefined,
    write_pos: usize = 0,
    filled: usize = 0,
    since_infer: usize = 0,
    barge_streak: u8 = 0,
    speech_hangover: u8 = 0,
    last_vad_prob: f32 = 0.0,
    last_barge_prob: f32 = 0.0,
    mic_pcm: [kws.fft_size]i16 = @splat(0),
    ref_pcm: [kws.fft_size]i16 = @splat(0),
    pcm_fill: usize = 0,
    scratch: InferScratch = undefined,

    pub fn initInPlace(self: *VadDtdDetector) void {
        @memset(std.mem.asBytes(self), 0);
    }

    pub fn resetBarge(self: *VadDtdDetector) void {
        self.barge_streak = 0;
        self.last_barge_prob = 0.0;
    }

    /// 喂入一对同步的原始麦克风 PCM 与喇叭参考 PCM（每帧 20ms = 320 样本）
    pub fn feedPcm(
        self: *VadDtdDetector,
        fe: *const kws.FeatureExtractor,
        mic: []const i16,
        ref: []const i16,
        far_active: bool,
    ) DetectResult {
        return self.feedPcmWithModel(fe, builtin_model, mic, ref, far_active);
    }

    pub fn feedPcmWithModel(
        self: *VadDtdDetector,
        fe: *const kws.FeatureExtractor,
        m: *const VadDtdModelBlob,
        mic: []const i16,
        ref: []const i16,
        far_active: bool,
    ) DetectResult {
        if (!m.isValid()) {
            return .{ .speech = false, .barge_in = false, .vad_prob = 0, .barge_prob = 0 };
        }

        const total = @min(mic.len, ref.len);
        var idx: usize = 0;
        var barge_triggered = false;

        while (idx < total) {
            const need = kws.fft_size - self.pcm_fill;
            const take = @min(need, total - idx);
            @memcpy(self.mic_pcm[self.pcm_fill .. self.pcm_fill + take], mic[idx .. idx + take]);
            @memcpy(self.ref_pcm[self.pcm_fill .. self.pcm_fill + take], ref[idx .. idx + take]);
            self.pcm_fill += take;
            idx += take;

            if (self.pcm_fill == kws.fft_size) {
                var mic_mel: [mel_dim]f32 = undefined;
                var ref_mel: [mel_dim]f32 = undefined;
                fe.computeLogMel(&self.mic_pcm, &mic_mel);
                fe.computeLogMel(&self.ref_pcm, &ref_mel);

                for (0..mel_dim) |b| {
                    self.ring[self.write_pos][b] = std.math.clamp((mic_mel[b] + 13.815511) / 14.0, 0.0, 1.5);
                    self.ring[self.write_pos][mel_dim + b] = std.math.clamp((ref_mel[b] + 13.815511) / 14.0, 0.0, 1.5);
                }

                self.write_pos = (self.write_pos + 1) % win_frames;
                if (self.filled < win_frames) self.filled += 1;
                self.since_infer += 1;

                const keep = kws.fft_size - kws.hop_size;
                std.mem.copyForwards(i16, self.mic_pcm[0..keep], self.mic_pcm[kws.hop_size..kws.fft_size]);
                std.mem.copyForwards(i16, self.ref_pcm[0..keep], self.ref_pcm[kws.hop_size..kws.fft_size]);
                self.pcm_fill = keep;

                if (self.filled >= win_frames and self.since_infer >= stride_frames) {
                    self.since_infer = 0;
                    const probs = self.inferCurrentWindow(m);
                    self.last_vad_prob = probs[0];
                    self.last_barge_prob = probs[1];

                    if (probs[0] >= m.vad_threshold) {
                        self.speech_hangover = 4;
                    } else if (self.speech_hangover > 0) {
                        self.speech_hangover -= 1;
                    }

                    const eff_barge_th = @max(m.barge_threshold, 0.75);
                    if (far_active and probs[1] >= eff_barge_th) {
                        self.barge_streak = @min(self.barge_streak + 2, 12);
                        // 连续 4 次推理 (~160ms) 高置信度确认双讲：纯喇叭回声实测 0%，开口插话 0.16s 即断
                        if (self.barge_streak >= 8) {
                            barge_triggered = true;
                        }
                    } else if (self.barge_streak > 0) {
                        self.barge_streak -= 1;
                    }
                }
            }
        }

        return .{
            .speech = (self.last_vad_prob >= m.vad_threshold) or (self.speech_hangover > 0),
            .barge_in = far_active and barge_triggered,
            .vad_prob = self.last_vad_prob,
            .barge_prob = self.last_barge_prob,
        };
    }

    fn inferCurrentWindow(self: *VadDtdDetector, m: *const VadDtdModelBlob) [2]f32 {
        // 1. 按时间顺序展开环形窗 (in_channels × win_frames)
        const x_in = &self.scratch.x_in;
        for (0..win_frames) |t| {
            const slot = (self.write_pos + t) % win_frames;
            for (0..in_channels) |c| {
                x_in[c][t] = self.ring[slot][c];
            }
        }

        // 2. Layer 1: Conv1D(40 -> 24, k=3, pad=1) + ReLU
        const h1 = &self.scratch.h1;
        for (0..24) |oc| {
            const bias = m.conv1_b[oc];
            const oc_off = oc * in_channels * 3;
            for (0..win_frames) |t| {
                var acc: f32 = 0;
                for (0..in_channels) |ic| {
                    const ic_off = oc_off + ic * 3;
                    inline for (0..3) |k| {
                        const ti = @as(isize, @intCast(t)) + @as(isize, k) - 1;
                        if (ti >= 0 and ti < win_frames) {
                            acc += x_in[ic][@intCast(ti)] * @as(f32, @floatFromInt(m.conv1_w[ic_off + k]));
                        }
                    }
                }
                const v = acc * m.conv1_scale + bias;
                h1[oc][t] = if (v > 0) v else 0;
            }
        }

        // 3. Layer 2: DW-Conv1D(24, k=3, dilation=2) -> PW-Conv1D(24 -> 32) + ReLU
        const h2_dw = &self.scratch.h2_dw;
        for (0..24) |c| {
            const bias = m.dw2_b[c];
            const c_off = c * 3;
            for (0..win_frames) |t| {
                var acc: f32 = 0;
                inline for (0..3) |k| {
                    const ti = @as(isize, @intCast(t)) + (@as(isize, k) - 1) * 2;
                    if (ti >= 0 and ti < win_frames) {
                        acc += h1[c][@intCast(ti)] * @as(f32, @floatFromInt(m.dw2_w[c_off + k]));
                    }
                }
                h2_dw[c][t] = acc * m.dw2_scale + bias;
            }
        }
        const h2 = &self.scratch.h2;
        for (0..32) |oc| {
            const bias = m.pw2_b[oc];
            const oc_off = oc * 24;
            for (0..win_frames) |t| {
                var acc: f32 = 0;
                for (0..24) |ic| {
                    acc += h2_dw[ic][t] * @as(f32, @floatFromInt(m.pw2_w[oc_off + ic]));
                }
                const v = acc * m.pw2_scale + bias;
                h2[oc][t] = if (v > 0) v else 0;
            }
        }

        // 4. Layer 3: DW-Conv1D(32, k=3, dilation=3) -> PW-Conv1D(32 -> 32) + ReLU
        const h3_dw = &self.scratch.h3_dw;
        for (0..32) |c| {
            const bias = m.dw3_b[c];
            const c_off = c * 3;
            for (0..win_frames) |t| {
                var acc: f32 = 0;
                inline for (0..3) |k| {
                    const ti = @as(isize, @intCast(t)) + (@as(isize, k) - 1) * 3;
                    if (ti >= 0 and ti < win_frames) {
                        acc += h2[c][@intCast(ti)] * @as(f32, @floatFromInt(m.dw3_w[c_off + k]));
                    }
                }
                h3_dw[c][t] = acc * m.dw3_scale + bias;
            }
        }
        const h3 = &self.scratch.h3;
        for (0..32) |oc| {
            const bias = m.pw3_b[oc];
            const oc_off = oc * 32;
            for (0..win_frames) |t| {
                var acc: f32 = 0;
                for (0..32) |ic| {
                    acc += h3_dw[ic][t] * @as(f32, @floatFromInt(m.pw3_w[oc_off + ic]));
                }
                const v = acc * m.pw3_scale + bias;
                h3[oc][t] = if (v > 0) v else 0;
            }
        }

        // 5. 最近 8 帧均值池化 + Linear(32 -> 2) + Sigmoid
        const inv_pool: f32 = 1.0 / @as(f32, @floatFromInt(pool_last));
        var pooled: [32]f32 = undefined;
        for (0..32) |c| {
            var s: f32 = 0;
            for (win_frames - pool_last .. win_frames) |t| s += h3[c][t];
            pooled[c] = s * inv_pool;
        }

        var out: [2]f32 = undefined;
        for (0..2) |o| {
            var acc: f32 = 0;
            const off = o * 32;
            for (0..32) |c| {
                acc += pooled[c] * @as(f32, @floatFromInt(m.fc_w[off + c]));
            }
            const logit = std.math.clamp(acc * m.fc_scale + m.fc_b[o], -20.0, 20.0);
            out[o] = 1.0 / (1.0 + @exp(-logit));
        }
        return out;
    }
};

test "VadDtdModelBlob layout and silence inference" {
    try std.testing.expectEqual(@as(usize, 5544), @sizeOf(VadDtdModelBlob));
    try std.testing.expect(isBuiltinReady());

    var fe: kws.FeatureExtractor = undefined;
    fe.initInPlace();
    var det: VadDtdDetector = undefined;
    det.initInPlace();

    const silence: [320]i16 = @splat(0);
    var res: DetectResult = undefined;
    for (0..20) |_| {
        res = det.feedPcm(&fe, &silence, &silence, false);
    }
    try std.testing.expect(!res.speech);
    try std.testing.expect(!res.barge_in);
}
