//! Web 控制台 /api/status JSON 序列化

const std = @import("std");
const sys = @import("../idf_min.zig");
const hal_sys = @import("../hal/sys.zig");
const wifi = @import("../net/wifi.zig");
const ble = @import("../net/ble.zig");
const voice = @import("../voice/client.zig");
const kws_cnn = @import("../audio/kws_cnn.zig");
const config = @import("../storage/config.zig");
const pet_face = @import("../ui/pet_face.zig");
const util = @import("util.zig");

const appendSlice = util.appendSlice;
const appendFmt = util.appendFmt;
const appendJsonEscaped = util.appendJsonEscaped;

pub fn buildStatusJson(out: []u8, mood_raw: u8, up_s: u32, rst_r: i32, learn_slot: i8) []const u8 {
    var pos: usize = 0;
    const mood_enum = std.enums.fromInt(pet_face.Mood, mood_raw) orelse .idle;
    const heap_kb = sys.esp_get_free_heap_size() / 1024;

    appendFmt(out, &pos, "{{\"wifi\":\"{s}\",\"reset\":\"{s}\",\"ssid\":\"", .{ @tagName(wifi.getState()), hal_sys.resetReasonName(rst_r) });
    appendJsonEscaped(out, &pos, wifi.getCurrentSsid());
    appendFmt(out, &pos, "\",\"ip\":\"{s}\",\"host\":\"minibot.local\",\"ble\":{s},\"brightness\":{d},\"volume\":{d},\"mood\":\"{s}\",\"heap_kb\":{d},\"uptime_s\":{d},\"ir_learning\":{d},\"server_proto\":{d},\"realtime_mode\":{d},\"tls_pinned\":{s},\"server_url\":\"", .{
        wifi.getIpStr(),
        if (ble.isEnabled()) "true" else "false",
        config.settings.brightness,
        config.settings.volume,
        @tagName(mood_enum),
        heap_kb,
        up_s,
        learn_slot,
        @backingInt(config.settings.server_proto),
        @backingInt(config.settings.realtime_mode),
        if (config.settings.tls_pin_enabled) "true" else "false",
    });
    appendJsonEscaped(out, &pos, config.settings.serverUrl());
    appendFmt(out, &pos, "\",\"server_has_token\":{s},\"voice_connected\":{s},\"wake_count\":{d},\"wake_enrolling\":{d},\"wake_builtin\":{s},\"ir_slots\":[", .{
        if (config.settings.server_token_len > 0) "true" else "false",
        if (voice.isConnected()) "true" else "false",
        config.wakeTemplateCount(),
        voice.getEnrollStep(),
        if (kws_cnn.isBuiltinReady()) "true" else "false",
    });

    for (0..config.max_ir_slots) |i| {
        if (i > 0) appendSlice(out, &pos, ",");
        const slot = &config.ir_slots[i];
        appendFmt(out, &pos, "{{\"id\":{d},\"used\":{s},\"syms\":{d},\"name\":\"", .{
            i,
            if (slot.used != 0) "true" else "false",
            slot.sym_count,
        });
        appendJsonEscaped(out, &pos, slot.nameSlice());
        appendSlice(out, &pos, "\"}");
    }
    appendSlice(out, &pos, "],\"ir_devices\":[");
    var first_dev = true;
    for (0..config.max_ir_devices) |i| {
        const dev = &config.ir_devices[i];
        if (dev.used == 0) continue;
        if (!first_dev) appendSlice(out, &pos, ",");
        first_dev = false;
        appendFmt(out, &pos, "{{\"id\":{d},\"kind\":{d},\"brand\":{d},\"name\":\"", .{ i, dev.kind, dev.brand });
        appendJsonEscaped(out, &pos, dev.nameSlice());
        appendSlice(out, &pos, "\"}");
    }
    appendSlice(out, &pos, "]}");
    return out[0..pos];
}
