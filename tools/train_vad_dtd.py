#!/usr/bin/env python3
"""
MiniBot Tiny-VAD + Dual-Channel DTD (人声检测 + 双讲打断) 训练与 INT8 导出脚本

用法:
    uv run --with torch --with numpy --with scipy python3 tools/train_vad_dtd.py

输出:
    src/models/vad_dtd.bin (5544 字节，纯 Zig 零拷贝加载，与 src/audio/vad_dtd.zig 逐字节对齐)
"""

from __future__ import annotations

import concurrent.futures
import math
import os
import random
import re
import struct
import subprocess
import tempfile
import wave
from pathlib import Path

import numpy as np
import scipy.signal as sig
import torch
import torch.nn as nn
import torch.nn.functional as F
from torch.utils.data import DataLoader, TensorDataset

# ======================== 与 src/audio/kws.zig 逐行对齐的声学参数 ========================

SAMPLE_RATE = 16000
FFT_SIZE = 512
HOP_SIZE = 320  # 20ms
NUM_MEL_BINS = 20
WIN_FRAMES = 15  # 300ms 滑窗 (覆盖 0..200ms DMA+声学延迟)
POOL_LAST = 8    # 池化最近 8 帧 (160ms) 兼顾低延迟与稳定性

MODEL_MAGIC = b"MVAD"
MODEL_VERSION = 1

CORPUS_DIR = Path(tempfile.gettempdir()) / "minibot_vad_corpus_v1"
OUT_PATH = Path(__file__).resolve().parent.parent / "src" / "models" / "vad_dtd.bin"

ZH_SENTENCES = [
    "你好，今天天气怎么样，适合出去散步吗？",
    "从前有只小猫，住在一栋老楼的楼顶，每天看人来来往往。",
    "等一下，别说了，我想问你另一个问题。",
    "停一下，暂停，换个话题吧，讲个笑话。",
    "帮我查一下明天的日程安排，顺便定个八点的闹钟。",
    "算了算了，你别讲了，我已经知道了。",
    "你能听懂我在说什么吗？声音大一点好不好。",
    "我想了解一下嵌入式人工智能和语音唤醒的原理。",
    "好呀，那就换一个新的故事，从前有盏路灯站在小巷口。",
    "小猫每天傍晚趁着风起来之前，把快掉的衣服拨回栏杆里。",
    "喂，你在听吗？快帮我把客厅空调打开。",
    "不对不对，我说的不是这个意思，重新来一遍。",
    "太长了，简单总结一下重点就行，不用展开。",
    "哈哈，这个真有意思，继续说下去吧。",
    "现在几点了？外面好像开始下雨了。",
    "麻烦帮我翻译一下这句话，用更自然一点的口语。",
]

EN_SENTENCES = [
    "Hey stop right there, I want to ask something else.",
    "Hold on a second, let me interrupt you real quick.",
    "Tell me a short story about a little robot on a desk.",
    "Wait a minute, can you speak a bit louder please?",
    "Okay never mind, forget about that and check the weather.",
    "Once upon a time there was a tiny cat living on the roof.",
    "Hello MiniBot, are you listening to me right now?",
    "No no no, that is not what I meant, try again.",
]


def hz_to_mel(hz: float) -> float:
    return 2595.0 * math.log10(1.0 + hz / 700.0)


def mel_to_hz(mel: float) -> float:
    return 700.0 * (10.0 ** (mel / 2595.0) - 1.0)


class ZigAlignedFeatureExtractor:
    """与 src/audio/kws.zig FeatureExtractor.computeLogMel 完全一致的向量化实现"""

    def __init__(self) -> None:
        i = np.arange(FFT_SIZE, dtype=np.float32)
        self.hann = 0.5 * (1.0 - np.cos(2.0 * math.pi * i / (FFT_SIZE - 1)))

        mel_lo = hz_to_mel(150.0)
        mel_hi = hz_to_mel(7200.0)
        step = (mel_hi - mel_lo) / (NUM_MEL_BINS + 1)
        bins = []
        for m in range(NUM_MEL_BINS + 2):
            hz = mel_to_hz(mel_lo + step * m)
            b = int(math.floor(((FFT_SIZE + 1) * hz) / SAMPLE_RATE))
            bins.append(max(1, min(FFT_SIZE // 2, b)))
        self.mel_bins = bins

        # 预构造 20 x 257 Mel 权重矩阵（精确复现 Zig 中的三角加权循环）
        fb = np.zeros((NUM_MEL_BINS, FFT_SIZE // 2 + 1), dtype=np.float32)
        for m in range(NUM_MEL_BINS):
            left, center, right = bins[m], bins[m + 1], bins[m + 2]
            if center > left:
                span = float(center - left)
                for k in range(left, center):
                    fb[m, k] += (k - left) / span
            if right > center:
                span = float(right - center)
                for k in range(center, min(right, FFT_SIZE // 2) + 1):
                    fb[m, k] += (right - k) / span
        self.fb = fb

    def extract(self, pcm_f32: np.ndarray) -> np.ndarray:
        """输入 [-1, 1] float32 波形，返回 (T, 20) 归一化 Log-Mel 特征"""
        n_frames = (len(pcm_f32) - FFT_SIZE) // HOP_SIZE + 1
        if n_frames <= 0:
            return np.zeros((0, NUM_MEL_BINS), dtype=np.float32)

        idx = np.arange(FFT_SIZE)[None, :] + np.arange(n_frames)[:, None] * HOP_SIZE
        frames = pcm_f32[idx].astype(np.float32)
        # 精确对齐 Zig: prev = i > 0 ? cur[i-1] : cur[0]
        prev = np.concatenate([frames[:, :1], frames[:, :-1]], axis=1)
        frames = (frames - 0.97 * prev) * self.hann[None, :]

        spec = np.fft.rfft(frames, n=FFT_SIZE, axis=1)
        power = (spec.real ** 2 + spec.imag ** 2).astype(np.float32)
        mel_e = power @ self.fb.T
        log_mel = np.log(mel_e + 1e-6)
        return np.clip((log_mel + 13.815511) / 14.0, 0.0, 1.5).astype(np.float32)


# ======================== 语料准备 (macOS 多音色真实语音) ========================

def discover_voices() -> tuple[list[str], list[str]]:
    out = subprocess.check_output(["say", "-v", "?"], text=True)
    zh_voices, en_voices = [], []
    skip = {"Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos",
            "Good News", "Jester", "Organ", "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox"}
    for line in out.splitlines():
        m = re.match(r"^(.+?)\s{2,}([a-z]{2}_[A-Z]{2})\s+#", line)
        if not m:
            continue
        name, locale = m.group(1).strip(), m.group(2)
        if name in skip:
            continue
        if locale == "zh_CN":
            zh_voices.append(name)
        elif locale == "en_US":
            en_voices.append(name)
    return zh_voices[:10], en_voices[:8]


def _synth_one(args: tuple[str, str, int, Path]) -> Path | None:
    voice, text, rate, out_wav = args
    if out_wav.exists() and out_wav.stat().st_size > 4000:
        return out_wav
    try:
        subprocess.run(
            ["say", "-v", voice, "-r", str(rate), "-o", str(out_wav),
             "--file-format=WAVE", "--data-format=LEI16@16000", text],
            check=True, timeout=15, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        return out_wav
    except Exception:
        return None


def build_speech_corpus() -> list[tuple[str, np.ndarray]]:
    CORPUS_DIR.mkdir(parents=True, exist_ok=True)
    zh_voices, en_voices = discover_voices()
    print(f"[Corpus] 发现中文音色 {len(zh_voices)} 个, 英文音色 {len(en_voices)} 个")

    jobs = []
    for vi, v in enumerate(zh_voices):
        for si, s in enumerate(ZH_SENTENCES):
            rate = 165 + ((vi * 17 + si * 13) % 70)
            jobs.append((v, s, rate, CORPUS_DIR / f"zh_{vi:02d}_{si:02d}.wav"))
    for vi, v in enumerate(en_voices):
        for si, s in enumerate(EN_SENTENCES):
            rate = 160 + ((vi * 19 + si * 11) % 60)
            jobs.append((v, s, rate, CORPUS_DIR / f"en_{vi:02d}_{si:02d}.wav"))

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        paths = [p for p in ex.map(_synth_one, jobs) if p is not None]

    clips: list[tuple[str, np.ndarray]] = []
    for p in sorted(paths):
        try:
            with wave.open(str(p), "rb") as wf:
                pcm = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
        except Exception:
            continue
        if len(pcm) < SAMPLE_RATE // 2:
            continue
        rms_max = float(np.max(np.abs(pcm)) + 1e-6)
        pcm = pcm / rms_max * 0.85
        speaker_id = "_".join(p.stem.split("_")[:2])
        clips.append((speaker_id, pcm))
    print(f"[Corpus] 已加载 {len(clips)} 条语音片段 (共 {sum(len(c) for _, c in clips)/SAMPLE_RATE:.1f}s)")
    return clips


# ======================== 物理声学仿真 (回声 + 噪音 + 削波 + 延迟) ========================

def make_noise(n: int, rng: np.random.Generator) -> np.ndarray:
    kind = rng.integers(0, 6)
    if kind == 0:  # 白噪
        x = rng.standard_normal(n).astype(np.float32)
    elif kind == 1:  # 粉噪/棕噪 (空调/风扇/环境底噪)
        x = np.cumsum(rng.standard_normal(n)).astype(np.float32)
        x -= np.mean(x)
    elif kind == 2:  # 敲键盘/桌面撞击短脉冲
        x = rng.standard_normal(n).astype(np.float32) * 0.05
        for _ in range(rng.integers(2, 10)):
            pos = int(rng.integers(0, max(1, n - 400)))
            dur = int(rng.integers(40, 320))
            t = np.arange(dur, dtype=np.float32)
            imp = rng.standard_normal(dur).astype(np.float32) * np.exp(-t / rng.uniform(12.0, 65.0))
            x[pos : pos + dur] += imp * rng.uniform(1.5, 5.0)
    elif kind == 3:  # 50~400Hz 电源/风扇/电机嗡嗡声
        t = np.arange(n, dtype=np.float32) / SAMPLE_RATE
        f0 = rng.uniform(50.0, 260.0)
        x = (np.sin(2 * math.pi * f0 * t) + 0.5 * np.sin(4 * math.pi * f0 * t) +
             0.25 * np.sin(6 * math.pi * f0 * t)).astype(np.float32)
    elif kind == 4:  # 音乐和弦/铃声 (纯谐波非人声)
        t = np.arange(n, dtype=np.float32) / SAMPLE_RATE
        f0 = rng.uniform(220.0, 880.0)
        x = (np.sin(2 * math.pi * f0 * t) + 0.7 * np.sin(2 * math.pi * f0 * 1.25 * t) +
             0.6 * np.sin(2 * math.pi * f0 * 1.5 * t)).astype(np.float32)
    else:  # 极安静底噪
        x = rng.standard_normal(n).astype(np.float32) * 0.02
    rms = float(np.sqrt(np.mean(x ** 2)) + 1e-6)
    return (x / rms).astype(np.float32)


def simulate_speaker_echo(ref_raw: np.ndarray, rng: np.random.Generator) -> tuple[np.ndarray, np.ndarray]:
    """
    精准模拟 MiniBot ESP32-S3 声学回声链路:
      - ref_sig: audio.zig 缩放到 6%~30% 后送入 RefRing 的信号
      - echo_sig: 经过 0..200ms I2S DMA+声学延迟、MAX98357A +12dB 增益、
                  3W 小喇叭非线性削波、250Hz~5.5kHz 频响、桌面短混响后的麦克风回声
    """
    n = len(ref_raw)
    ref_scale = float(rng.uniform(0.06, 0.30))
    ref_sig = np.clip(ref_raw * ref_scale, -0.26, 0.26).astype(np.float32)

    # 1. 小喇叭非线性软削波 + 谐波失真
    drive = float(rng.uniform(1.0, 3.8))
    spkr = np.tanh(ref_sig * drive * 3.0) / max(1.0, drive * 1.2)

    # 2. 小喇叭带通频响 (随机 180~450Hz 高通 + 4200~6800Hz 低通)
    lo_hz = float(rng.uniform(180.0, 450.0))
    hi_hz = float(rng.uniform(4200.0, 6800.0))
    sos = sig.butter(2, [lo_hz, hi_hz], btype="bandpass", fs=SAMPLE_RATE, output="sos")
    spkr = sig.sosfilt(sos, spkr).astype(np.float32)

    # 3. 桌面近场房间脉冲响应 (15~55ms 指数衰减多径反射)
    rir_len = int(rng.integers(240, 880))
    t = np.arange(rir_len, dtype=np.float32)
    rir = rng.standard_normal(rir_len).astype(np.float32) * np.exp(-t / rng.uniform(50.0, 220.0))
    rir[0] = rng.uniform(1.5, 3.5)  # 直达声主峰
    rir /= float(np.sqrt(np.sum(rir ** 2)) + 1e-6)
    echo = sig.fftconvolve(spkr, rir, mode="full")[:n].astype(np.float32)

    # 4. I2S TX DMA + 声学传播延迟 (0..200ms = 0..3200 样本)
    delay = int(rng.integers(0, 3200))
    delayed = np.zeros(n, dtype=np.float32)
    if delay < n:
        delayed[delay:] = echo[: n - delay]

    # 5. 物理耦合增益 (模拟 MAX98357A +12dB: mic_echo / ref_sig = 0.5x .. 4.5x!)
    ref_rms = float(np.sqrt(np.mean(ref_sig ** 2)) + 1e-6)
    echo_rms = float(np.sqrt(np.mean(delayed ** 2)) + 1e-6)
    coupling = float(rng.uniform(0.5, 4.5))
    delayed = delayed * (ref_rms * coupling / echo_rms)

    return ref_sig, np.clip(delayed, -0.95, 0.95).astype(np.float32)


def sample_speech_chunk(clips: list[np.ndarray], n: int, rng: np.random.Generator) -> np.ndarray:
    c = clips[int(rng.integers(0, len(clips)))]
    if len(c) <= n:
        out = np.zeros(n, dtype=np.float32)
        off = int(rng.integers(0, max(1, n - len(c) + 1)))
        out[off : off + len(c)] = c
        return out
    start = int(rng.integers(0, len(c) - n))
    return c[start : start + n].copy()


def build_dataset(
    fe: ZigAlignedFeatureExtractor,
    clips: list[np.ndarray],
    num_samples: int,
    seed: int,
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """
    生成 4 类场景训练样本:
      cat 0: 纯静音/环境噪音/敲击/音乐 (ref=0)         -> y=[0, 0]
      cat 1: 纯近端人声 + 环境噪音 (ref=0)              -> y=[1, 1]
      cat 2: 纯远端喇叭回声 + 噪音 (无用户插话, 高权重) -> y=[0, 0]
      cat 3: 双讲 (喇叭播音 + 用户插话 + 噪音)          -> y=[1, 1]
    """
    rng = np.random.default_rng(seed)
    chunk_len = FFT_SIZE + (WIN_FRAMES + 10) * HOP_SIZE  # 约 530ms，留足随机延迟空间

    xs = np.zeros((num_samples, 2 * NUM_MEL_BINS, WIN_FRAMES), dtype=np.float32)
    ys = np.zeros((num_samples, 2), dtype=np.float32)
    cats = np.zeros(num_samples, dtype=np.int64)

    # 比例: 20% 噪音, 20% 纯人声, 35% 纯回声(重点杜绝自打断!), 25% 双讲插话
    probs = [0.20, 0.20, 0.35, 0.25]

    for i in range(num_samples):
        cat = int(rng.choice(4, p=probs))
        cats[i] = cat

        ambient = make_noise(chunk_len, rng) * float(10 ** rng.uniform(-3.0, -1.3))

        if cat == 0:
            ref = np.zeros(chunk_len, dtype=np.float32)
            # 随机强噪音 (敲键盘/拍桌子/风扇/音乐)
            mic = make_noise(chunk_len, rng) * float(10 ** rng.uniform(-2.8, -0.5))
            y = (0.0, 0.0)
        elif cat == 1:
            ref = np.zeros(chunk_len, dtype=np.float32)
            user = sample_speech_chunk(clips, chunk_len, rng)
            user_gain = float(10 ** rng.uniform(-1.5, -0.25))
            mic = user * user_gain + ambient
            # 确保最后 160ms 确实有人声能量，否则标 0
            tail_rms = float(np.sqrt(np.mean((user[-2560:] * user_gain) ** 2)))
            y = (1.0, 1.0) if tail_rms > 0.012 else (0.0, 0.0)
        elif cat == 2:
            tts = sample_speech_chunk(clips, chunk_len, rng)
            # 25% 概率模拟播音启停边界 (前半静音或后半静音)
            if rng.random() < 0.25:
                cut = int(rng.integers(chunk_len // 4, 3 * chunk_len // 4))
                if rng.random() < 0.5:
                    tts[:cut] = 0.0
                else:
                    tts[cut:] = 0.0
            ref, echo = simulate_speaker_echo(tts, rng)
            mic = echo + ambient
            y = (0.0, 0.0)
        else:  # cat == 3: 双讲插话
            tts = sample_speech_chunk(clips, chunk_len, rng)
            ref, echo = simulate_speaker_echo(tts, rng)
            user = sample_speech_chunk(clips, chunk_len, rng)
            # 覆盖从轻声插话 (-3dB) 到大声插话 (+15dB)
            echo_rms = float(np.sqrt(np.mean(echo[-3200:] ** 2)) + 1e-4)
            user_rms = float(np.sqrt(np.mean(user[-3200:] ** 2)) + 1e-4)
            snr_db = float(rng.uniform(-2.0, 15.0))
            target_user_rms = max(0.035, echo_rms * (10.0 ** (snr_db / 20.0)))
            user_scaled = user * (target_user_rms / user_rms)
            mic = np.clip(echo + user_scaled + ambient, -0.98, 0.98)
            tail_u_rms = float(np.sqrt(np.mean(user_scaled[-2560:] ** 2)))
            y = (1.0, 1.0) if tail_u_rms > 0.02 else (0.0, 0.0)

        # 取最后 WIN_FRAMES 帧 (此时延迟后的回声已完全落入窗口内)
        mic_mel = fe.extract(np.clip(mic, -1.0, 1.0))[-WIN_FRAMES:]
        ref_mel = fe.extract(np.clip(ref, -1.0, 1.0))[-WIN_FRAMES:]
        feat = np.concatenate([mic_mel, ref_mel], axis=1).T  # (40, 15)
        xs[i] = feat
        ys[i] = y

    return xs, ys, cats


# ======================== 1D DS-CNN 模型 (与 src/audio/vad_dtd.zig 一致) ========================

class TinyVadDtdNet(nn.Module):
    def __init__(self) -> None:
        super().__init__()
        self.conv1 = nn.Conv1d(40, 24, kernel_size=3, padding=1)
        self.bn1 = nn.BatchNorm1d(24)

        self.dw2 = nn.Conv1d(24, 24, kernel_size=3, padding=2, dilation=2, groups=24)
        self.bn2_dw = nn.BatchNorm1d(24)
        self.pw2 = nn.Conv1d(24, 32, kernel_size=1)
        self.bn2_pw = nn.BatchNorm1d(32)

        self.dw3 = nn.Conv1d(32, 32, kernel_size=3, padding=3, dilation=3, groups=32)
        self.bn3_dw = nn.BatchNorm1d(32)
        self.pw3 = nn.Conv1d(32, 32, kernel_size=1)
        self.bn3_pw = nn.BatchNorm1d(32)

        self.drop = nn.Dropout(0.15)
        self.fc = nn.Linear(32, 2)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        x = F.relu(self.bn1(self.conv1(x)))
        x = F.relu(self.bn2_pw(self.pw2(self.bn2_dw(self.dw2(x)))))
        x = F.relu(self.bn3_pw(self.pw3(self.bn3_dw(self.dw3(x)))))
        x = x[:, :, -POOL_LAST:].mean(dim=2)
        x = self.drop(x)
        return self.fc(x)


def fold_bn(conv: nn.Conv1d, bn: nn.BatchNorm1d) -> tuple[np.ndarray, np.ndarray]:
    w = conv.weight.detach().cpu().numpy()
    b = conv.bias.detach().cpu().numpy() if conv.bias is not None else np.zeros(conv.out_channels, dtype=np.float32)
    mean = bn.running_mean.detach().cpu().numpy()
    var = bn.running_var.detach().cpu().numpy()
    gamma = bn.weight.detach().cpu().numpy()
    beta = bn.bias.detach().cpu().numpy()
    inv_std = gamma / np.sqrt(var + bn.eps)
    w_folded = w * inv_std.reshape((-1,) + (1,) * (w.ndim - 1))
    b_folded = (b - mean) * inv_std + beta
    return w_folded.astype(np.float32), b_folded.astype(np.float32)


def quantize_i8(w: np.ndarray) -> tuple[np.ndarray, float]:
    max_abs = float(np.max(np.abs(w)))
    scale = max_abs / 127.0 if max_abs > 1e-8 else 1e-8
    q = np.clip(np.round(w / scale), -127, 127).astype(np.int8)
    return q, scale


def export_blob(model: TinyVadDtdNet, out_path: Path, vad_th: float = 0.55, barge_th: float = 0.65) -> dict:
    model.eval()
    c1_w, c1_b = fold_bn(model.conv1, model.bn1)
    dw2_w, dw2_b = fold_bn(model.dw2, model.bn2_dw)
    pw2_w, pw2_b = fold_bn(model.pw2, model.bn2_pw)
    dw3_w, dw3_b = fold_bn(model.dw3, model.bn3_dw)
    pw3_w, pw3_b = fold_bn(model.pw3, model.bn3_pw)
    fc_w = model.fc.weight.detach().cpu().numpy().astype(np.float32)
    fc_b = model.fc.bias.detach().cpu().numpy().astype(np.float32)

    q_c1, s_c1 = quantize_i8(c1_w)
    q_dw2, s_dw2 = quantize_i8(dw2_w)
    q_pw2, s_pw2 = quantize_i8(pw2_w)
    q_dw3, s_dw3 = quantize_i8(dw3_w)
    q_pw3, s_pw3 = quantize_i8(pw3_w)
    q_fc, s_fc = quantize_i8(fc_w)

    # 32B header + 32B scales/fc_b + 576B conv biases + 4904B i8 weights = 5544B
    header = struct.pack("<4sHHff16s", MODEL_MAGIC, MODEL_VERSION, 1, vad_th, barge_th, b"\x00" * 16)
    scales = struct.pack("<8f", s_c1, s_dw2, s_pw2, s_dw3, s_pw3, s_fc, float(fc_b[0]), float(fc_b[1]))
    biases = np.concatenate([c1_b, dw2_b, pw2_b, dw3_b, pw3_b]).astype("<f4").tobytes()
    weights = b"".join([
        q_c1.reshape(-1).tobytes(),
        q_dw2.reshape(-1).tobytes(),
        q_pw2.reshape(-1).tobytes(),
        q_dw3.reshape(-1).tobytes(),
        q_pw3.reshape(-1).tobytes(),
        q_fc.reshape(-1).tobytes(),
    ])
    blob = header + scales + biases + weights
    assert len(blob) == 5544, f"Unexpected blob size: {len(blob)}"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(blob)
    print(f"[Export] 写入 {out_path} ({len(blob)} bytes)")

    return {
        "c1": (q_c1.astype(np.float32) * s_c1, c1_b),
        "dw2": (q_dw2.astype(np.float32) * s_dw2, dw2_b),
        "pw2": (q_pw2.astype(np.float32) * s_pw2, pw2_b),
        "dw3": (q_dw3.astype(np.float32) * s_dw3, dw3_b),
        "pw3": (q_pw3.astype(np.float32) * s_pw3, pw3_b),
        "fc": (q_fc.astype(np.float32) * s_fc, fc_b),
    }


def eval_quantized(q_params: dict, x_val: np.ndarray, y_val: np.ndarray, cat_val: np.ndarray) -> tuple[float, float]:
    with torch.no_grad():
        x = torch.from_numpy(x_val)
        w, b = q_params["c1"]
        x = F.relu(F.conv1d(x, torch.from_numpy(w), torch.from_numpy(b), padding=1))
        w, b = q_params["dw2"]
        x = F.conv1d(x, torch.from_numpy(w), torch.from_numpy(b), padding=2, dilation=2, groups=24)
        w, b = q_params["pw2"]
        x = F.relu(F.conv1d(x, torch.from_numpy(w), torch.from_numpy(b)))
        w, b = q_params["dw3"]
        x = F.conv1d(x, torch.from_numpy(w), torch.from_numpy(b), padding=3, dilation=3, groups=32)
        w, b = q_params["pw3"]
        x = F.relu(F.conv1d(x, torch.from_numpy(w), torch.from_numpy(b)))
        x = x[:, :, -POOL_LAST:].mean(dim=2)
        w, b = q_params["fc"]
        probs = torch.sigmoid(F.linear(x, torch.from_numpy(w), torch.from_numpy(b))).numpy()

    p_vad, p_barge = probs[:, 0], probs[:, 1]
    m_noise = cat_val == 0
    m_speech = (cat_val == 1) & (y_val[:, 0] > 0.5)
    m_echo = cat_val == 2
    m_dt = (cat_val == 3) & (y_val[:, 1] > 0.5)

    # 搜索最佳双讲阈值: 保证纯回声误触率 < 1.0% 的前提下最大化双讲召回
    best_bth = 0.70
    for th in np.linspace(0.50, 0.92, 22):
        echo_fp = float(np.mean(p_barge[m_echo] >= th))
        if echo_fp <= 0.008:
            best_bth = float(th)
            break

    vad_th = 0.55
    print("\n================ INT8 量化模型验证集实测指标 ================")
    print(f"  [VAD]   纯人声召回率     (th={vad_th:.2f}): {np.mean(p_vad[m_speech] >= vad_th)*100:6.2f}%")
    print(f"  [VAD]   非人声噪音误触率 (th={vad_th:.2f}): {np.mean(p_vad[m_noise] >= vad_th)*100:6.2f}%")
    print(f"  [DTD]   纯喇叭回声误触率 (th={best_bth:.2f}): {np.mean(p_barge[m_echo] >= best_bth)*100:6.2f}%  <-- 越低越不自断")
    print(f"  [DTD]   双讲插话召回率   (th={best_bth:.2f}): {np.mean(p_barge[m_dt] >= best_bth)*100:6.2f}%  <-- 越高越好打断")
    print("=============================================================\n")
    return vad_th, best_bth


def main() -> None:
    random.seed(42)
    np.random.seed(42)
    torch.manual_seed(42)

    clips_with_spk = build_speech_corpus()
    speakers = sorted({s for s, _ in clips_with_spk})
    val_spks = set(speakers[::4])  # 25% 未见过的新说话人作为验证集
    train_clips = [c for s, c in clips_with_spk if s not in val_spks]
    val_clips = [c for s, c in clips_with_spk if s in val_spks]
    print(f"[Split] 训练说话人 {len(speakers)-len(val_spks)} ({len(train_clips)}条), "
          f"验证说话人 {len(val_spks)} ({len(val_clips)}条)")

    fe = ZigAlignedFeatureExtractor()
    print("[Data] 正在生成训练集 (28,000 窗口) 与验证集 (4,000 窗口)...")
    x_tr, y_tr, cat_tr = build_dataset(fe, train_clips, 28000, seed=101)
    x_va, y_va, cat_va = build_dataset(fe, val_clips, 4000, seed=202)

    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    print(f"[Train] 使用设备: {device}")

    model = TinyVadDtdNet().to(device)
    # 对纯回声样本施加 2.2x 惩罚权重，确保极低自打断率
    sample_w = np.where(cat_tr == 2, 2.2, 1.0).astype(np.float32)
    ds = TensorDataset(torch.from_numpy(x_tr), torch.from_numpy(y_tr), torch.from_numpy(sample_w))
    dl = DataLoader(ds, batch_size=256, shuffle=True)

    opt = torch.optim.AdamW(model.parameters(), lr=3.0e-3, weight_decay=1e-4)
    epochs = 40
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=epochs)

    for ep in range(1, epochs + 1):
        model.train()
        total_loss = 0.0
        for bx, by, bw in dl:
            bx, by, bw = bx.to(device), by.to(device), bw.to(device)
            logits = model(bx)
            loss_elem = F.binary_cross_entropy_with_logits(logits, by, reduction="none")
            loss = (loss_elem.mean(dim=1) * bw).mean()
            opt.zero_grad()
            loss.backward()
            opt.step()
            total_loss += float(loss.item()) * len(bx)
        sched.step()
        if ep in (1, 6, 12, 18, epochs):
            print(f"  Epoch {ep:02d}/{epochs} | loss={total_loss/len(ds):.4f}")

    q_params = export_blob(model, OUT_PATH)
    vad_th, barge_th = eval_quantized(q_params, x_va, y_va, cat_va)
    # 用校准后的最优阈值重新写入最终模型头
    export_blob(model, OUT_PATH, vad_th=vad_th, barge_th=barge_th)


if __name__ == "__main__":
    main()
