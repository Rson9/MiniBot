//! HTTP 控制台辅助工具（JSON 拼接、HTTP 响应、表单 URL 解码与表情解析）

const std = @import("std");
const net = @import("../net/stack.zig");
const pet_face = @import("../ui/pet_face.zig");

pub fn appendSlice(out: []u8, pos: *usize, s: []const u8) void {
    const avail = out.len - pos.*;
    const n = @min(avail, s.len);
    @memcpy(out[pos.* .. pos.* + n], s[0..n]);
    pos.* += n;
}

pub fn appendFmt(out: []u8, pos: *usize, comptime fmt: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(out[pos.*..], fmt, args) catch return;
    pos.* += written.len;
}

pub fn appendJsonEscaped(out: []u8, pos: *usize, s: []const u8) void {
    for (s) |c| {
        switch (c) {
            '"' => appendSlice(out, pos, "\\\""),
            '\\' => appendSlice(out, pos, "\\\\"),
            '\n' => appendSlice(out, pos, "\\n"),
            '\r' => {},
            else => if (c >= 0x20) appendSlice(out, pos, &.{c}),
        }
    }
}

pub fn sendResponse(fd: usize, status: []const u8, content_type: []const u8, body: []const u8) void {
    sendResponseWithHeaders(fd, status, content_type, "", body);
}

pub fn sendResponseWithHeaders(fd: usize, status: []const u8, content_type: []const u8, extra_hdrs: []const u8, body: []const u8) void {
    var hdr_buf: [384]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\n{s}Connection: close\r\n\r\n",
        .{ status, content_type, body.len, extra_hdrs },
    ) catch return;
    net.tcpSendAll(fd, hdr, 3000) catch {};
    net.tcpSendAll(fd, body, 3000) catch {};
}

pub fn extractFormField(body: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, body, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], key)) continue;
        return urlDecode(pair[eq + 1 ..], out);
    }
    return null;
}

pub fn urlDecode(src: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len and o < out.len) {
        if (src[i] == '+') {
            out[o] = ' ';
            i += 1;
            o += 1;
        } else if (src[i] == '%' and i + 2 < src.len) {
            const hi = hexVal(src[i + 1]);
            const lo = hexVal(src[i + 2]);
            if (hi != null and lo != null) {
                out[o] = (hi.? << 4) | lo.?;
                i += 3;
                o += 1;
                continue;
            }
            out[o] = src[i];
            i += 1;
            o += 1;
        } else {
            out[o] = src[i];
            i += 1;
            o += 1;
        }
    }
    return out[0..o];
}

fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub fn parseMood(s: []const u8) ?pet_face.Mood {
    if (std.mem.eql(u8, s, "idle")) return .idle;
    if (std.mem.eql(u8, s, "happy")) return .happy;
    if (std.mem.eql(u8, s, "angry")) return .angry;
    if (std.mem.eql(u8, s, "shy")) return .shy;
    if (std.mem.eql(u8, s, "shocked")) return .shocked;
    if (std.mem.eql(u8, s, "sleepy")) return .sleepy;
    if (std.mem.eql(u8, s, "thinking")) return .thinking;
    if (std.mem.eql(u8, s, "listening")) return .listening;
    if (std.mem.eql(u8, s, "speaking")) return .speaking;
    return null;
}
