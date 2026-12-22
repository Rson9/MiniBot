//! 精简纯 Zig libopus 封装 (定点模式，零内部 SRAM 占用，状态放 PSRAM)
//!
//! 专为小智协议 (XiaoZhi WebSocket / EchoMe /xiaozhi/ws) 设计：
//!   - 编码器: 16kHz 单声道 VOIP，60ms 帧 (960 样本)，复杂度 3，24kbps
//!   - 解码器: 16kHz 单声道，可原生解码服务端发来的 16kHz / 24kHz / 48kHz Opus 帧并直接输出 16kHz PCM16

const std = @import("std");

const OPUS_OK: c_int = 0;
const OPUS_APPLICATION_VOIP: c_int = 2048;
const OPUS_SET_BITRATE_REQUEST: c_int = 4002;
const OPUS_SET_COMPLEXITY_REQUEST: c_int = 4010;
const OPUS_SET_SIGNAL_REQUEST: c_int = 4024;
const OPUS_SIGNAL_VOICE: i32 = 3001;

extern fn opus_encoder_get_size(channels: c_int) c_int;
extern fn opus_encoder_init(st: *anyopaque, fs: i32, channels: c_int, application: c_int) c_int;
extern fn opus_encoder_ctl(st: *anyopaque, request: c_int, ...) c_int;
extern fn opus_encode(st: *anyopaque, pcm: [*]const i16, frame_size: c_int, data: [*]u8, max_data_bytes: i32) i32;

extern fn opus_decoder_get_size(channels: c_int) c_int;
extern fn opus_decoder_init(st: *anyopaque, fs: i32, channels: c_int) c_int;
extern fn opus_decode(st: *anyopaque, data: ?[*]const u8, len: i32, pcm: [*]i16, frame_size: c_int, decode_fec: c_int) c_int;

pub const sample_rate: i32 = 16_000;
pub const frame_samples_60ms: usize = 960; // 60ms @ 16kHz

pub const Encoder = struct {
    mem: []align(8) u8,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) !Encoder {
        const sz_c = opus_encoder_get_size(1);
        if (sz_c <= 0) return error.OpusInitFailed;
        const mem = try alloc.alignedAlloc(u8, .@"8", @intCast(sz_c));
        errdefer alloc.free(mem);

        if (opus_encoder_init(mem.ptr, sample_rate, 1, OPUS_APPLICATION_VOIP) != OPUS_OK) {
            return error.OpusInitFailed;
        }
        // 针对 ESP32-S3 优化：复杂度 3（单帧 60ms 编码 < 4ms），语音模式 24kbps
        _ = opus_encoder_ctl(mem.ptr, OPUS_SET_COMPLEXITY_REQUEST, @as(i32, 3));
        _ = opus_encoder_ctl(mem.ptr, OPUS_SET_BITRATE_REQUEST, @as(i32, 24000));
        _ = opus_encoder_ctl(mem.ptr, OPUS_SET_SIGNAL_REQUEST, OPUS_SIGNAL_VOICE);

        return .{ .mem = mem, .alloc = alloc };
    }

    pub fn deinit(self: *Encoder) void {
        self.alloc.free(self.mem);
    }

    /// 编码 1 帧 16kHz PCM16 (支持 320 / 640 / 960 样本)，返回编码后的 Opus 字节切片
    pub fn encode(self: *Encoder, pcm: []const i16, out: []u8) ?[]const u8 {
        if (pcm.len == 0 or out.len == 0) return null;
        const n = opus_encode(self.mem.ptr, pcm.ptr, @intCast(pcm.len), out.ptr, @intCast(out.len));
        if (n <= 0) return null;
        return out[0..@intCast(n)];
    }
};

pub const Decoder = struct {
    mem: []align(8) u8,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) !Decoder {
        const sz_c = opus_decoder_get_size(1);
        if (sz_c <= 0) return error.OpusInitFailed;
        const mem = try alloc.alignedAlloc(u8, .@"8", @intCast(sz_c));
        errdefer alloc.free(mem);

        if (opus_decoder_init(mem.ptr, sample_rate, 1) != OPUS_OK) {
            return error.OpusInitFailed;
        }
        return .{ .mem = mem, .alloc = alloc };
    }

    pub fn deinit(self: *Decoder) void {
        self.alloc.free(self.mem);
    }

    /// 解码一帧任意采样率 (16k/24k/48k) 的 Opus 包，直接输出 16kHz PCM16
    pub fn decode(self: *Decoder, packet: []const u8, out_pcm: []i16) ?[]const i16 {
        if (packet.len == 0 or out_pcm.len == 0) return null;
        const n = opus_decode(self.mem.ptr, packet.ptr, @intCast(packet.len), out_pcm.ptr, @intCast(out_pcm.len), 0);
        if (n <= 0) return null;
        return out_pcm[0..@intCast(n)];
    }
};
