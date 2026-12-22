//! Web 控制台 PIN 鉴权与防暴力破解限流（独立可测）
//! 支持 Cookie (mb_pin=...) / X-MiniBot-Pin / Authorization: Bearer <pin>，
//! 恒定时间比对防时序侧信道，连续 5 次错误触发 10 秒锁定。

const std = @import("std");

pub const max_failures: u8 = 5;
pub const lockout_ms: u32 = 10_000;

pub const RateLimiter = struct {
    fails: u8 = 0,
    lock_until_ms: u32 = 0,
    locked: bool = false,

    pub fn isLocked(self: *RateLimiter, now_ms: u32) bool {
        if (!self.locked) return false;
        const diff: i32 = @bitCast(now_ms -% self.lock_until_ms);
        if (diff >= 0) {
            self.locked = false;
            self.fails = 0;
            return false;
        }
        return true;
    }

    pub fn recordFailure(self: *RateLimiter, now_ms: u32) void {
        self.fails +|= 1;
        if (self.fails >= max_failures) {
            self.locked = true;
            self.lock_until_ms = now_ms +% lockout_ms;
        }
    }

    pub fn recordSuccess(self: *RateLimiter) void {
        self.fails = 0;
        self.locked = false;
    }
};

/// 恒定时间字符串比对（防 PIN 时序侧信道攻击）
pub fn verifyPin(candidate: []const u8, expected: []const u8) bool {
    if (expected.len == 0 or candidate.len != expected.len) return false;
    var diff: u8 = 0;
    for (candidate, expected) |a, b| diff |= a ^ b;
    return diff == 0;
}

/// 从 HTTP 请求头中提取 PIN（按 X-MiniBot-Pin -> Authorization: Bearer -> Cookie: mb_pin= 优先级）
pub fn extractPin(req: []const u8) ?[]const u8 {
    const hdr_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse req.len;
    var lines = std.mem.splitSequence(u8, req[0..hdr_end], "\r\n");
    _ = lines.next(); // 跳过请求行
    var cookie_pin: ?[]const u8 = null;

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "X-MiniBot-Pin")) {
            return val;
        }
        if (std.ascii.eqlIgnoreCase(name, "Authorization")) {
            if (val.len > 7 and std.ascii.eqlIgnoreCase(val[0..7], "Bearer ")) {
                return std.mem.trim(u8, val[7..], " \t");
            }
        }
        if (std.ascii.eqlIgnoreCase(name, "Cookie")) {
            var pairs = std.mem.splitScalar(u8, val, ';');
            while (pairs.next()) |pair| {
                const trimmed = std.mem.trim(u8, pair, " \t");
                if (std.mem.startsWith(u8, trimmed, "mb_pin=")) {
                    cookie_pin = trimmed["mb_pin=".len..];
                }
            }
        }
    }
    return cookie_pin;
}

pub fn isAuthorized(req: []const u8, expected_pin: []const u8) bool {
    const got = extractPin(req) orelse return false;
    return verifyPin(got, expected_pin);
}

test "web/auth: header/cookie extraction, constant-time verify, and brute-force lockout" {
    const req_cookie = "GET /api/status HTTP/1.1\r\nHost: minibot.local\r\nCookie: foo=1; mb_pin=482913; bar=2\r\n\r\n";
    try std.testing.expect(isAuthorized(req_cookie, "482913"));
    try std.testing.expect(!isAuthorized(req_cookie, "000000"));

    const req_bearer = "POST /api/reboot HTTP/1.1\r\nAuthorization: Bearer 654321\r\n\r\n";
    try std.testing.expect(isAuthorized(req_bearer, "654321"));

    const req_hdr = "GET /api/status HTTP/1.1\r\nx-minibot-pin: 998877\r\n\r\n";
    try std.testing.expect(isAuthorized(req_hdr, "998877"));

    const req_none = "GET /api/status HTTP/1.1\r\nHost: minibot.local\r\n\r\n";
    try std.testing.expect(!isAuthorized(req_none, "482913"));

    var rl: RateLimiter = .{};
    for (0..4) |_| rl.recordFailure(1000);
    try std.testing.expect(!rl.isLocked(1000));
    rl.recordFailure(1000);
    try std.testing.expect(rl.isLocked(1000));
    try std.testing.expect(rl.isLocked(10999));
    try std.testing.expect(!rl.isLocked(11000));
}
