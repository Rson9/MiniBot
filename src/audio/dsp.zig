//! 纯 Zig 声学前端 DSP 模块 (16kHz 单声道，专为 ESP32-S3 硬件 FPU 优化)
//!
//! 包含完整的自研声学链路：
//!   1. 高通滤波器 (HPF ~118Hz): 去除麦克风直流偏置与桌面低频嗡嗡声
//!   2. 无锁环形参考缓冲 (RefRing): 同步采集功放输出波形作为回声消除参考
//!   3. NLMS 自适应回声消除 (AEC) + 双讲检测 (DTD) + 残余回声抑制 (NLP): 支持外放随时开口打断
//!   4. 自适应底噪跟踪 VAD + 软门限降噪: 过滤环境杂音，精准判断人声起止

const std = @import("std");

pub const sample_rate: u32 = 16_000;

/// 单帧处理结果
pub const FrameResult = struct {
    /// 检测到人声活动
    speech: bool,
    /// 喇叭正在播音期间检测到近端用户插话打断
    barge_in: bool,
    /// 处理后干净人声的 RMS 能量
    rms: f32,
    /// 当前自适应估计的环境底噪 RMS
    noise_floor: f32,
    /// 当前帧是否存在远端喇叭播放参考信号
    far_end_active: bool,
};

// ======================== 1. 无锁 SPSC 参考音频环形缓冲 ========================

/// 供 audio.zig (播音线程) 与 voice.zig (收音 DSP 线程) 跨任务共享
pub const RefRing = struct {
    const cap: usize = 4096; // 256ms @ 16kHz，必须为 2 的幂
    const mask: usize = cap - 1;

    buf: [cap]i16 = @splat(0),
    w_idx: usize = 0,
    r_idx: usize = 0,

    /// 功放写入音频时同步压入参考信号（满时丢弃最旧样本，永不阻塞）
    pub fn push(self: *RefRing, samples: []const i16) void {
        var w = @atomicLoad(usize, &self.w_idx, .monotonic);
        for (samples) |s| {
            self.buf[w & mask] = s;
            w +%= 1;
        }
        @atomicStore(usize, &self.w_idx, w, .release);
    }

    /// 取出与当前麦克风帧等长的参考信号；若喇叭当前静音则填 0
    pub fn pop(self: *RefRing, out: []i16) bool {
        const w = @atomicLoad(usize, &self.w_idx, .acquire);
        var r = @atomicLoad(usize, &self.r_idx, .monotonic);
        const avail = w -% r;
        if (avail == 0) {
            @memset(out, 0);
            return false;
        }
        // 保留 I2S TX DMA (160ms = 2560 样本) 自然延迟对齐，仅在积压超过 220ms 时裁回 160ms 对齐点（严禁裁到 20ms 导致参考信号超前喇叭！）
        const max_lag: usize = 3520;
        const target_lag: usize = 2560;
        if (avail > max_lag) {
            r = w -% target_lag;
        }
        const n = @min(out.len, w -% r);
        for (0..n) |i| {
            out[i] = self.buf[(r +% i) & mask];
        }
        if (n < out.len) {
            @memset(out[n..], 0);
        }
        @atomicStore(usize, &self.r_idx, r +% n, .release);
        return true;
    }

    /// 说话被打断或切换会话时清空残余参考
    pub fn clear(self: *RefRing) void {
        const w = @atomicLoad(usize, &self.w_idx, .acquire);
        @atomicStore(usize, &self.r_idx, w, .release);
    }
};

// ======================== 2. 一阶高通去直流滤波器 ========================

pub const HighPassFilter = struct {
    prev_in: f32 = 0,
    prev_out: f32 = 0,
    /// alpha = 0.955 -> fc ≈ 118 Hz @ 16 kHz
    alpha: f32 = 0.955,

    pub inline fn step(self: *HighPassFilter, x: f32) f32 {
        const y = self.alpha * (self.prev_out + x - self.prev_in);
        self.prev_in = x;
        self.prev_out = y;
        return y;
    }
};

// ======================== 3. NLMS 自适应回声消除器 ========================

pub const AecFilter = struct {
    pub const taps: usize = 64; // 4ms 桌面近场声学路径

    weights: [taps]f32 = @splat(0),
    x_hist: [taps]f32 = @splat(0),
    hist_pos: usize = 0,
    mu: f32 = 0.25,
    ref_peak_hist: [16]f32 = @splat(0), // 覆盖 320ms (I2S TX DMA 160ms + RX 20ms + 腔体余振) 喇叭峰值包络
    ref_peak_idx: u8 = 0,

    /// 处理单帧：in_out 为麦克风输入（原地输出回声消除后的干净信号），ref 为喇叭参考
    /// 返回: .{ far_active, barge_in }
    pub fn processFrame(self: *AecFilter, in_out: []f32, ref: []const f32) struct { far_active: bool, barge_in: bool } {
        const n = @min(in_out.len, ref.len);
        if (n == 0) return .{ .far_active = false, .barge_in = false };

        var ref_pow_sum: f32 = 0;
        var mic_pow_sum: f32 = 0;
        for (0..n) |i| {
            ref_pow_sum += ref[i] * ref[i];
            mic_pow_sum += in_out[i] * in_out[i];
        }
        const nf: f32 = @floatFromInt(n);
        const ref_rms = @sqrt(ref_pow_sum / nf);
        const mic_rms = @sqrt(mic_pow_sum / nf);

        self.ref_peak_hist[self.ref_peak_idx] = ref_rms;
        self.ref_peak_idx = (self.ref_peak_idx + 1) % @as(u8, @intCast(self.ref_peak_hist.len));
        var recent_ref_peak: f32 = ref_rms;
        for (self.ref_peak_hist) |p| {
            if (p > recent_ref_peak) recent_ref_peak = p;
        }

        const ref_now_active = ref_rms > 0.008;
        const far_active = ref_now_active or (recent_ref_peak > 0.012);

        // 远端完全静音（含 DMA 尾音已排空）时直接旁路，零开销
        if (!far_active) {
            return .{ .far_active = false, .barge_in = false };
        }

        // 近端插话初判：避开 95%~100% 高音量 MAX98357A (+12dB) 喇叭回声包络，杜绝自说自断
        const prelim_double_talk = mic_rms > @max(recent_ref_peak * 3.2, 0.24);
        if (!ref_now_active) {
            if (!prelim_double_talk) {
                for (0..n) |i| {
                    in_out[i] *= 0.16;
                }
            }
            return .{ .far_active = true, .barge_in = prelim_double_talk };
        }

        // 先跑一轮自适应滤波得到残差，并统计残差能量判断是否发生双讲（用户插话）
        var err_pow_sum: f32 = 0;

        for (0..n) |i| {
            self.x_hist[self.hist_pos] = ref[i];

            var y_hat: f32 = 0;
            var norm: f32 = 1e-4;
            var p = self.hist_pos;
            for (0..taps) |k| {
                const xk = self.x_hist[p];
                y_hat += self.weights[k] * xk;
                norm += xk * xk;
                p = if (p == 0) taps - 1 else p - 1;
            }

            const err = in_out[i] - y_hat;
            err_pow_sum += err * err;

            // 仅在非双讲时更新滤波器系数，防止用户插话把回声模型带偏
            if (!prelim_double_talk) {
                const step_gain = (self.mu * err) / norm;
                p = self.hist_pos;
                for (0..taps) |k| {
                    self.weights[k] = std.math.clamp(self.weights[k] + step_gain * self.x_hist[p], -2.0, 2.0);
                    p = if (p == 0) taps - 1 else p - 1;
                }
            }

            in_out[i] = err;
            self.hist_pos = (self.hist_pos + 1) % taps;
        }

        const err_rms = @sqrt(err_pow_sum / nf);
        // 双讲打断判定：高音量播报期间屏蔽纯能量误触，待双通道 Tiny-DTD 模型上线后再开放低音量自由插话
        const barge_in = (err_rms > 0.19 and err_rms > recent_ref_peak * 2.8) or prelim_double_talk;

        // 单讲播音期间（无用户插话），对微弱残余回声做平滑压制 (-16 dB)
        if (!barge_in) {
            for (0..n) |i| {
                in_out[i] *= 0.16;
            }
        }

        return .{ .far_active = true, .barge_in = barge_in };
    }
};

// ======================== 4. 完整前端处理器 (HPF + AEC + 自适应降噪 VAD) ========================

pub const AudioFrontEnd = struct {
    hpf: HighPassFilter = .{},
    aec: AecFilter = .{},
    noise_floor: f32 = 0.012,
    speech_hangover: u8 = 0,
    barge_in_streak: u8 = 0,
    gain_smooth: f32 = 1.0,
    mic_f: [960]f32 = @splat(0),
    ref_f: [960]f32 = @splat(0),

    /// 原地初始化（零栈临时结构体开销，适合直接初始化 PSRAM 中的实例）
    pub fn initInPlace(self: *AudioFrontEnd) void {
        @memset(std.mem.asBytes(self), 0);
        self.hpf.alpha = 0.955;
        self.aec.mu = 0.25;
        self.noise_floor = 0.012;
        self.gain_smooth = 1.0;
    }

    /// 原地处理一帧 16-bit PCM 麦克风音频（推荐 20ms~60ms = 320~960 样本）
    /// mic_pcm: 输入原始麦波形，输出去直流+回声消除+清晰增益后的干净 PCM
    /// ref_pcm: 同步从 RefRing 取出的喇叭参考波形
    pub fn process(self: *AudioFrontEnd, mic_pcm: []i16, ref_pcm: []const i16) FrameResult {
        const n = @min(mic_pcm.len, ref_pcm.len);
        if (n == 0) {
            return .{ .speech = false, .barge_in = false, .rms = 0, .noise_floor = self.noise_floor, .far_end_active = false };
        }

        const max_chunk = 960;
        const cnt = @min(n, max_chunk);
        const mic_f = self.mic_f[0..cnt];
        const ref_f = self.ref_f[0..cnt];

        const inv_i16: f32 = 1.0 / 32768.0;
        for (0..cnt) |i| {
            mic_f[i] = self.hpf.step(@as(f32, @floatFromInt(mic_pcm[i])) * inv_i16);
            ref_f[i] = @as(f32, @floatFromInt(ref_pcm[i])) * inv_i16;
        }

        // 1. 回声消除 + 双讲检测
        const aec_res = self.aec.processFrame(mic_f[0..cnt], ref_f[0..cnt]);

        // 2. 计算残差 RMS 与过零率 (ZCR)
        var pow_sum: f32 = 0;
        var zero_crossings: u32 = 0;
        for (0..cnt) |i| {
            const v = mic_f[i];
            pow_sum += v * v;
            if (i > 0 and ((mic_f[i - 1] >= 0) != (v >= 0))) {
                zero_crossings += 1;
            }
        }
        const rms = @sqrt(pow_sum / @as(f32, @floatFromInt(cnt)));
        const zcr = @as(f32, @floatFromInt(zero_crossings)) / @as(f32, @floatFromInt(cnt));

        // 3. 自适应底噪跟踪（放宽过零率上限至 0.78，完整覆盖普通话 x/sh/s/q/c 清擦音辅音！）
        const snr_thresh = @max(self.noise_floor * 2.5, 0.016);
        const voice_zcr_ok = zcr >= 0.010 and zcr <= 0.78;
        const raw_speech = (rms > snr_thresh) and voice_zcr_ok;

        if (!aec_res.far_active) {
            if (rms < self.noise_floor) {
                self.noise_floor = self.noise_floor * 0.85 + rms * 0.15;
            } else if (!raw_speech) {
                self.noise_floor = self.noise_floor * 0.985 + rms * 0.015;
            }
            self.noise_floor = std.math.clamp(self.noise_floor, 0.004, 0.05);
        }

        // 4. 挂起平滑（防止字间短停顿误切断）& 连续双讲防抖
        if (raw_speech) {
            self.speech_hangover = 5;
        } else if (self.speech_hangover > 0) {
            self.speech_hangover -= 1;
        }
        const speech = raw_speech or (self.speech_hangover > 0);

        // 漏积分双讲确认 (+2 / -1, 阈值 14 ≈ 140ms 人声)：杜绝长故事播报期间自打断
        if (aec_res.far_active and aec_res.barge_in) {
            self.barge_in_streak = @min(self.barge_in_streak + 2, 16);
        } else if (self.barge_in_streak > 0) {
            self.barge_in_streak -= 1;
        }
        const confirmed_barge_in = aec_res.far_active and (self.barge_in_streak >= 14);

        // 5. 输出增益：单讲收音时保持连续自然波形（1.35x 清晰度增益，严禁 0.18 硬门限切碎辅音导致 ASR 误识！）；
        //    仅在远端喇叭播音且无插话时配合 AEC 进一步压低残余回声。
        const target_gain: f32 = if (!aec_res.far_active or confirmed_barge_in) 1.35 else 0.18;
        for (0..cnt) |i| {
            self.gain_smooth = self.gain_smooth * 0.95 + target_gain * 0.05;
            const out_val = std.math.clamp(mic_f[i] * self.gain_smooth * 32767.0, -32768.0, 32767.0);
            mic_pcm[i] = @intFromFloat(out_val);
        }

        return .{
            .speech = speech,
            .barge_in = confirmed_barge_in,
            .rms = rms,
            .noise_floor = self.noise_floor,
            .far_end_active = aec_res.far_active,
        };
    }
};

// ======================== 本机单元测试 (zig test src/dsp.zig) ========================

test "NLMS AEC cancels simulated speaker echo" {
    var aec = AecFilter{};
    var ref: [320]f32 = undefined;
    var mic: [320]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(42);
    const rand = rng.random();

    var final_err_pow: f32 = 0;
    var final_mic_pow: f32 = 0;

    // 模拟 20 帧（400ms）单讲播音回声：房间回声路径 = 0.6 * ref[n-5] + 0.25 * ref[n-12]
    var hist: [32]f32 = @splat(0);
    for (0..20) |frame| {
        final_mic_pow = 0;
        for (0..ref.len) |i| {
            const s = (rand.float(f32) * 2.0 - 1.0) * 0.35;
            ref[i] = s;
            // 移位模拟延迟回声
            var j: usize = hist.len - 1;
            while (j > 0) : (j -= 1) hist[j] = hist[j - 1];
            hist[0] = s;
            mic[i] = 0.6 * hist[5] + 0.25 * hist[12];
            final_mic_pow += mic[i] * mic[i];
        }
        const res = aec.processFrame(&mic, &ref);
        try std.testing.expect(res.far_active);
        if (frame == 19) {
            final_err_pow = 0;
            for (mic) |v| final_err_pow += v * v;
        }
    }
    // 收敛后回声能量应至少衰减 95% 以上 (> 13 dB)
    try std.testing.expect(final_err_pow < final_mic_pow * 0.05);
}

test "AudioFrontEnd detects speech over ambient noise and ignores silence" {
    var fe = AudioFrontEnd{};
    var ref: [320]i16 = @splat(0);
    var mic: [320]i16 = undefined;

    // 1. 稳定微弱底噪不应触发人声
    for (0..10) |_| {
        for (0..mic.len) |i| {
            mic[i] = if ((i & 1) == 0) 120 else -120;
        }
        const r = fe.process(&mic, &ref);
        try std.testing.expect(!r.speech);
    }

    // 2. 400Hz 模拟人声（明显高于底噪且过零率合理）应触发人声检测
    for (0..mic.len) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sample_rate));
        mic[i] = @intFromFloat(@sin(2.0 * std.math.pi * 400.0 * t) * 6000.0);
    }
    const r2 = fe.process(&mic, &ref);
    try std.testing.expect(r2.speech);
}

// ======================== 16kHz <-> 24kHz 纯整数线性重采样 ========================

/// 将 16kHz mono PCM16 上采样至 24kHz (精确 2:3 比例，用于 OpenAI Realtime / EchoMe 上行)
pub fn upsample16kTo24k(in_16k: []const i16, out_24k: []i16) []i16 {
    const out_len = @min((in_16k.len * 3) / 2, out_24k.len);
    if (in_16k.len == 0 or out_len == 0) return out_24k[0..0];

    var oi: usize = 0;
    var ii: usize = 0;
    while (oi < out_len and ii < in_16k.len) {
        const s0: i32 = in_16k[ii];
        const s1: i32 = in_16k[@min(ii + 1, in_16k.len - 1)];
        const s2: i32 = in_16k[@min(ii + 2, in_16k.len - 1)];

        out_24k[oi] = @intCast(s0);
        oi += 1;
        if (oi < out_len) {
            out_24k[oi] = @intCast(@divTrunc(s0 + 2 * s1, 3));
            oi += 1;
        }
        if (oi < out_len) {
            out_24k[oi] = @intCast(@divTrunc(2 * s1 + s2, 3));
            oi += 1;
        }
        ii += 2;
    }
    return out_24k[0..oi];
}

/// 将 24kHz mono PCM16 降采样至 16kHz (精确 3:2 比例 + 3-tap 抗混叠低通滤波，支持原地复用同一缓冲区)
pub fn downsample24kTo16k(in_24k: []const i16, out_16k: []i16) []i16 {
    const out_len = @min((in_24k.len * 2) / 3, out_16k.len);
    if (in_24k.len == 0 or out_len == 0) return out_16k[0..0];

    var oi: usize = 0;
    var ii: usize = 0;
    while (oi < out_len and ii < in_24k.len) {
        const s_prev: i32 = if (ii > 0) in_24k[ii - 1] else in_24k[0];
        const s0: i32 = in_24k[ii];
        const s1: i32 = in_24k[@min(ii + 1, in_24k.len - 1)];
        const s2: i32 = in_24k[@min(ii + 2, in_24k.len - 1)];

        out_16k[oi] = @intCast(@divTrunc(s_prev + 2 * s0 + s1, 4));
        oi += 1;
        if (oi < out_len) {
            out_16k[oi] = @intCast(@divTrunc(s1 + s2, 2));
            oi += 1;
        }
        ii += 3;
    }
    return out_16k[0..oi];
}
