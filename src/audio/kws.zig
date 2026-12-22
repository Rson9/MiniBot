//! 100% 纯 Zig 自定义离线唤醒词引擎 (KWS: MFCC + 余弦 DTW 模板匹配)
//!
//! 特点:
//!   - 零外部库 / 零预训练模型依赖 / 零云端训练，任何用户录 3 遍任意名字（中/英/方言）即可离线唤醒
//!   - 512 点原地 Radix-2 FFT -> 20 组 Mel 滤波器 -> 12 维 MFCC (去 C0 + CMVN + L2 归一化，抗音量变化)
//!   - Sakoe-Chiba 带宽约束 DTW：支持 ±30% 语速弹性，单条模板量化后仅 724 字节，可直接存 NVS Flash

const std = @import("std");

pub const sample_rate: u32 = 16_000;
pub const fft_size: usize = 512; // 32ms @ 16kHz
pub const hop_size: usize = 320; // 20ms 步长 -> 50 帧/秒
pub const num_mel_bins: usize = 20;
pub const mfcc_dim: usize = 12; // C1..C12 (跳过 C0 能量项，抗音量大小差异)
pub const max_frames: usize = 60; // 1.2 秒最大唤醒词长度
pub const min_frames: usize = 12; // 0.24 秒最小唤醒词长度
pub const max_templates: usize = 3;

/// 可直接持久化到 NVS Flash 的紧凑量化唤醒词模板 (724 字节)
pub const WakeTemplate = extern struct {
    used: u8 = 0,
    frame_count: u8 = 0,
    _pad: u16 = 0,
    /// 每帧 12 维 L2 归一化 MFCC 量化为 i8 ([-127, 127])
    feats: [max_frames * mfcc_dim]i8 = @splat(0),

    pub fn frameSlice(self: *const WakeTemplate, idx: usize) []const i8 {
        const off = idx * mfcc_dim;
        return self.feats[off .. off + mfcc_dim];
    }
};

/// MFCC 提取器（预计算 Hann 窗、Mel 滤波器边界与 DCT 余弦表，一次初始化复用）
pub const FeatureExtractor = struct {
    hann: [fft_size]f32 = undefined,
    mel_bins: [num_mel_bins + 2]u16 = undefined,
    dct_cos: [mfcc_dim][num_mel_bins]f32 = undefined,

    pub fn init() FeatureExtractor {
        var self: FeatureExtractor = undefined;
        self.initInPlace();
        return self;
    }

    pub fn initInPlace(self: *FeatureExtractor) void {
        // 1. Hann 窗
        const inv_n = 2.0 * std.math.pi / @as(f32, @floatFromInt(fft_size - 1));
        for (0..fft_size) |i| {
            self.hann[i] = 0.5 * (1.0 - @cos(inv_n * @as(f32, @floatFromInt(i))));
        }

        // 2. Mel 频率刻度 (150 Hz .. 7200 Hz)
        const mel_lo = hzToMel(150.0);
        const mel_hi = hzToMel(7200.0);
        const step = (mel_hi - mel_lo) / @as(f32, @floatFromInt(num_mel_bins + 1));
        for (0..num_mel_bins + 2) |m| {
            const hz = melToHz(mel_lo + step * @as(f32, @floatFromInt(m)));
            const bin_f = @floor((@as(f32, @floatFromInt(fft_size + 1)) * hz) / @as(f32, @floatFromInt(sample_rate)));
            self.mel_bins[m] = @intCast(std.math.clamp(@as(i32, @intFromFloat(bin_f)), 1, @as(i32, fft_size / 2)));
        }

        // 3. DCT-II 矩阵 (跳过 k=0，取 k=1..mfcc_dim)
        const m_f: f32 = @floatFromInt(num_mel_bins);
        for (0..mfcc_dim) |k| {
            const kf: f32 = @floatFromInt(k + 1);
            for (0..num_mel_bins) |n| {
                const nf: f32 = @floatFromInt(n);
                self.dct_cos[k][n] = @cos((std.math.pi * kf * (nf + 0.5)) / m_f);
            }
        }
    }

    /// 从 512 点 16-bit PCM 计算一帧 20 维浮点 Log-Mel 能量谱（与 tools/train_vad_dtd.py 逐行对齐）
    pub fn computeLogMel(self: *const FeatureExtractor, pcm: []const i16, log_mel: *[num_mel_bins]f32) void {
        var re: [fft_size]f32 = undefined;
        var im: [fft_size]f32 = @splat(0);

        const inv_i16: f32 = 1.0 / 32768.0;
        const n = @min(pcm.len, fft_size);
        for (0..n) |i| {
            // 简单预加重 (0.97) 突出高频辅音，提升中英文唤醒词与人声区分度
            const cur = @as(f32, @floatFromInt(pcm[i])) * inv_i16;
            const prev = if (i > 0) @as(f32, @floatFromInt(pcm[i - 1])) * inv_i16 else cur;
            re[i] = (cur - 0.97 * prev) * self.hann[i];
        }
        if (n < fft_size) {
            @memset(re[n..], 0);
        }

        fftRadix2(&re, &im);

        // 功率谱 -> 20 通道三角形 Mel 能量 -> log
        for (0..num_mel_bins) |m| {
            const left = self.mel_bins[m];
            const center = self.mel_bins[m + 1];
            const right = self.mel_bins[m + 2];
            var energy: f32 = 0;

            if (center > left) {
                var k: usize = left;
                const span: f32 = @floatFromInt(center - left);
                while (k < center) : (k += 1) {
                    const w = @as(f32, @floatFromInt(k - left)) / span;
                    energy += (re[k] * re[k] + im[k] * im[k]) * w;
                }
            }
            if (right > center) {
                var k: usize = center;
                const span: f32 = @floatFromInt(right - center);
                while (k <= right and k <= fft_size / 2) : (k += 1) {
                    const w = @as(f32, @floatFromInt(right - k)) / span;
                    energy += (re[k] * re[k] + im[k] * im[k]) * w;
                }
            }
            log_mel[m] = @log(energy + 1e-6);
        }
    }

    /// 从 512 点 16-bit PCM 计算一帧 12 维浮点 MFCC
    pub fn computeFrame(self: *const FeatureExtractor, pcm: []const i16, out: *[mfcc_dim]f32) void {
        var log_mel: [num_mel_bins]f32 = undefined;
        self.computeLogMel(pcm, &log_mel);

        // DCT-II -> 12 维 MFCC
        for (0..mfcc_dim) |k| {
            var sum: f32 = 0;
            for (0..num_mel_bins) |m| {
                sum += log_mel[m] * self.dct_cos[k][m];
            }
            out[k] = sum;
        }
    }
};

/// 离线唤醒词捕获与匹配器（放在堆/PSRAM 中，约 12KB RAM）
pub const WakeDetector = struct {
    fe: FeatureExtractor,
    /// 滚动帧特征累积缓冲（捕获一段完整说话的 MFCC 序列）
    raw_frames: [max_frames][mfcc_dim]f32 = undefined,
    frame_count: usize = 0,
    /// 512 点滑动 PCM 拼帧缓冲
    pcm_ring: [fft_size]i16 = @splat(0),
    pcm_fill: usize = 0,

    pub fn init() WakeDetector {
        var d: WakeDetector = undefined;
        d.initInPlace();
        return d;
    }

    pub fn initInPlace(self: *WakeDetector) void {
        self.fe.initInPlace();
        self.frame_count = 0;
        @memset(&self.pcm_ring, 0);
        self.pcm_fill = 0;
    }

    pub fn resetUtterance(self: *WakeDetector) void {
        self.frame_count = 0;
        self.pcm_fill = 0;
    }

    /// 持续喂入 VAD 判定为“正在说话”的干净 PCM 音频，自动按 20ms 步长提取 MFCC 帧
    pub fn feedSpeechPcm(self: *WakeDetector, samples: []const i16) void {
        var idx: usize = 0;
        while (idx < samples.len and self.frame_count < max_frames) {
            const need = fft_size - self.pcm_fill;
            const take = @min(need, samples.len - idx);
            @memcpy(self.pcm_ring[self.pcm_fill .. self.pcm_fill + take], samples[idx .. idx + take]);
            self.pcm_fill += take;
            idx += take;

            if (self.pcm_fill == fft_size) {
                self.fe.computeFrame(&self.pcm_ring, &self.raw_frames[self.frame_count]);
                self.frame_count += 1;
                // 滑窗前移 hop_size (320 样本 = 20ms)
                const keep = fft_size - hop_size;
                std.mem.copyForwards(i16, self.pcm_ring[0..keep], self.pcm_ring[hop_size..fft_size]);
                self.pcm_fill = keep;
            }
        }
    }

    /// 把当前已捕获的语音段做 CMVN + L2 归一化，打包成量化 WakeTemplate（供录制保存或实时匹配）
    pub fn buildTemplate(self: *const WakeDetector) ?WakeTemplate {
        if (self.frame_count < min_frames) return null;

        var tmpl = WakeTemplate{
            .used = 1,
            .frame_count = @intCast(self.frame_count),
        };

        // 1. 片段级均值归一化 (CMVN)，消除麦克风频响与房间染色差异
        var mean: [mfcc_dim]f32 = @splat(0);
        for (0..self.frame_count) |f| {
            for (0..mfcc_dim) |d| mean[d] += self.raw_frames[f][d];
        }
        const inv_f = 1.0 / @as(f32, @floatFromInt(self.frame_count));
        for (0..mfcc_dim) |d| mean[d] *= inv_f;

        // 2. 逐帧 L2 归一化并量化为 i8
        for (0..self.frame_count) |f| {
            var centered: [mfcc_dim]f32 = undefined;
            var norm_sq: f32 = 1e-6;
            for (0..mfcc_dim) |d| {
                const v = self.raw_frames[f][d] - mean[d];
                centered[d] = v;
                norm_sq += v * v;
            }
            const inv_norm = 127.0 / @sqrt(norm_sq);
            const off = f * mfcc_dim;
            for (0..mfcc_dim) |d| {
                const q = std.math.clamp(centered[d] * inv_norm, -127.0, 127.0);
                tmpl.feats[off + d] = @intFromFloat(@round(q));
            }
        }
        return tmpl;
    }

    /// 将当前捕获语音与已保存的 1~3 个模板做余弦 DTW 匹配，返回最佳距离（越小越像）
    pub fn matchTemplates(self: *const WakeDetector, templates: []const WakeTemplate, threshold: f32) struct { matched: bool, best_dist: f32 } {
        const cand = self.buildTemplate() orelse return .{ .matched = false, .best_dist = 2.0 };
        var best: f32 = 2.0;
        var valid_count: usize = 0;

        for (templates) |*t| {
            if (t.used == 0 or t.frame_count < min_frames) continue;
            valid_count += 1;
            const dist = dtwCosineDistance(&cand, t);
            if (dist < best) best = dist;
        }
        if (valid_count == 0) return .{ .matched = false, .best_dist = 2.0 };
        return .{ .matched = best <= threshold, .best_dist = best };
    }
};

/// Sakoe-Chiba 带宽约束的归一化余弦 DTW 距离 (范围 0.0 .. 2.0，越小越相似)
pub fn dtwCosineDistance(a: *const WakeTemplate, b: *const WakeTemplate) f32 {
    const n: usize = a.frame_count;
    const m: usize = b.frame_count;
    if (n < min_frames or m < min_frames) return 2.0;

    // 长度比相差过大直接拒绝（避免短噪声或长句子误唤醒）
    if (n * 100 < m * 55 or n * 100 > m * 185) return 2.0;

    const band: usize = @max(@max(n, m) / 3, 8);
    const inf: f32 = 1e9;

    // 仅使用两行滚动数组 (2 * 61 * 4 = 488 字节，零堆分配)
    var prev: [max_frames + 1]f32 = @splat(inf);
    var curr: [max_frames + 1]f32 = @splat(inf);
    prev[0] = 0;

    for (1..n + 1) |i| {
        @memset(&curr, inf);
        const expected_j = (i * m) / n;
        const j_start = if (expected_j > band) expected_j - band else 1;
        const j_end = @min(m, expected_j + band);
        const fa = a.frameSlice(i - 1);

        var j = j_start;
        while (j <= j_end) : (j += 1) {
            const cost = frameCosineDist(fa, b.frameSlice(j - 1));
            const best_prev = @min(prev[j - 1], @min(prev[j], curr[j - 1]));
            curr[j] = cost + best_prev;
        }
        @memcpy(&prev, &curr);
    }

    const total = prev[m];
    if (total >= inf * 0.5) return 2.0;
    return total / @as(f32, @floatFromInt(n + m)) * 2.0;
}

inline fn frameCosineDist(a: []const i8, b: []const i8) f32 {
    var dot: i32 = 0;
    for (0..mfcc_dim) |k| {
        dot += @as(i32, a[k]) * @as(i32, b[k]);
    }
    // 两个向量均已 L2 归一化到长度 127，dot / 16129 ≈ cos(theta)
    const cos_sim = std.math.clamp(@as(f32, @floatFromInt(dot)) / 16129.0, -1.0, 1.0);
    return 1.0 - cos_sim;
}

// ======================== 纯 Zig 512 点原地 Radix-2 FFT ========================

fn fftRadix2(re: *[fft_size]f32, im: *[fft_size]f32) void {
    // 1. 位反转重排
    var j: usize = 0;
    for (0..fft_size) |i| {
        if (i < j) {
            std.mem.swap(f32, &re[i], &re[j]);
            std.mem.swap(f32, &im[i], &im[j]);
        }
        var bit: usize = fft_size >> 1;
        while (bit > 0 and (j & bit) != 0) : (bit >>= 1) {
            j ^= bit;
        }
        j |= bit;
    }

    // 2. Cooley-Tukey 蝶形运算
    var len: usize = 2;
    while (len <= fft_size) : (len <<= 1) {
        const half = len >> 1;
        const ang = -2.0 * std.math.pi / @as(f32, @floatFromInt(len));
        const wlen_re = @cos(ang);
        const wlen_im = @sin(ang);

        var i: usize = 0;
        while (i < fft_size) : (i += len) {
            var w_re: f32 = 1.0;
            var w_im: f32 = 0.0;
            for (0..half) |k| {
                const u_re = re[i + k];
                const u_im = im[i + k];
                const v_re = re[i + k + half] * w_re - im[i + k + half] * w_im;
                const v_im = re[i + k + half] * w_im + im[i + k + half] * w_re;
                re[i + k] = u_re + v_re;
                im[i + k] = u_im + v_im;
                re[i + k + half] = u_re - v_re;
                im[i + k + half] = u_im - v_im;

                const next_w_re = w_re * wlen_re - w_im * wlen_im;
                w_im = w_re * wlen_im + w_im * wlen_re;
                w_re = next_w_re;
            }
        }
    }
}

inline fn hzToMel(hz: f32) f32 {
    return 2595.0 * std.math.log10(1.0 + hz / 700.0);
}

inline fn melToHz(mel: f32) f32 {
    return 700.0 * (std.math.pow(f32, 10.0, mel / 2595.0) - 1.0);
}

// ======================== 本机单元测试 (zig test src/kws.zig) ========================

fn synthChirp(out: []i16, f_start: f32, f_end: f32, amp: f32) void {
    var phase: f32 = 0;
    const sr: f32 = @floatFromInt(sample_rate);
    const n_f: f32 = @floatFromInt(out.len);
    for (0..out.len) |i| {
        const frac = @as(f32, @floatFromInt(i)) / n_f;
        const freq = f_start + (f_end - f_start) * frac;
        phase += 2.0 * std.math.pi * freq / sr;
        out[i] = @intFromFloat(@sin(phase) * amp);
    }
}

test "KWS DTW matches same phrase at different speed and volume, rejects different phrase" {
    var det = WakeDetector.init();

    // 1. 录制模板：0.5s 上行扫频模拟唤醒词（音量 8000）
    var enroll_pcm: [8000]i16 = undefined;
    synthChirp(&enroll_pcm, 350.0, 1400.0, 8000.0);
    det.resetUtterance();
    det.feedSpeechPcm(&enroll_pcm);
    const tmpl = det.buildTemplate() orelse return error.TemplateFailed;
    const templates = [_]WakeTemplate{tmpl};

    // 2. 相同词但语速慢 20% + 音量减半（0.6s，音量 3500）：应高相似度匹配
    var test_same: [9600]i16 = undefined;
    synthChirp(&test_same, 350.0, 1400.0, 3500.0);
    det.resetUtterance();
    det.feedSpeechPcm(&test_same);
    const res_same = det.matchTemplates(&templates, 0.38);
    try std.testing.expect(res_same.matched);

    // 3. 完全不同的词（下行扫频 2200 -> 400 Hz）：应拒绝
    var test_diff: [8000]i16 = undefined;
    synthChirp(&test_diff, 2200.0, 400.0, 8000.0);
    det.resetUtterance();
    det.feedSpeechPcm(&test_diff);
    const res_diff = det.matchTemplates(&templates, 0.38);
    try std.testing.expect(!res_diff.matched);
    try std.testing.expect(res_diff.best_dist > res_same.best_dist * 2.0);
}
