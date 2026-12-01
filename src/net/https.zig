//! BearSSL TLS 1.2 client over the kernel's polled TCP stream.
const std = @import("std");
const tcp = @import("tcp.zig");
const net = @import("mod.zig");
const http = @import("http.zig");
const vfs = @import("../fs/vfs.zig");
const timer = @import("../drivers/timer.zig");

pub const Result = struct { len: usize, clean_eof: bool };

extern fn browser_tls_reset_trust() void;
extern fn browser_tls_add_root(bytes: [*]const u8, length: usize) c_int;
extern fn browser_tls_start(host: [*:0]const u8, ipv4: ?[*]const u8, days: u32, seconds: u32, entropy: [*]const u8, length: usize) c_int;
extern fn browser_tls_finish() void;
extern fn browser_tls_state() c_uint;
extern fn browser_tls_error() c_int;
extern fn browser_tls_buffer(kind: c_uint, length: *usize) ?[*]u8;
extern fn browser_tls_ack(kind: c_uint, length: usize) void;

const closed = 1;
const send_record = 2;
const recv_record = 4;
const send_application = 8;
const recv_application = 16;

var extra_pem: [96 * 1024]u8 = undefined;
var root_der: [4096]u8 = undefined;

pub fn fetch(conn: *tcp.Connection, host: []const u8, request: []const u8, output: []u8) !Result {
    var seed: [48]u8 = undefined;
    if (!random(&seed)) return error.SecureRandomUnavailable;
    defer std.crypto.secureZero(u8, &seed);
    const now = wallClock() orelse return error.ClockUnavailable;

    browser_tls_reset_trust();
    try appendPem(@embedFile("web_roots.pem"));
    if (vfs.open("/mnt/disk/cabundle.pem", .{ .read = true })) |file| {
        defer vfs.close(file);
        var len: usize = 0;
        while (len < extra_pem.len) {
            const n = vfs.read(file, extra_pem[len..]);
            if (n == 0) break;
            len += n;
        }
        if (len == extra_pem.len) return error.TrustBundleTooLarge;
        try appendPem(extra_pem[0..len]);
    }

    var host_buf: [254]u8 = undefined;
    if (host.len >= host_buf.len) return error.InvalidAddress;
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;
    const hostname = host_buf[0..host.len :0];
    const ipv4 = http.parseIp(host);
    const address: ?[*]const u8 = if (ipv4) |*bytes| bytes else null;
    const days: u32 = @intCast(@divTrunc(now, 86400) + 719528);
    const seconds: u32 = @intCast(@mod(now, 86400));
    defer browser_tls_finish();
    if (browser_tls_start(hostname, address, days, seconds, &seed, seed.len) == 0) return tlsError();

    const start = timer.tickCount();
    var last_data = start;
    var sent: usize = 0;
    var count: usize = 0;
    while (count < output.len) {
        const state = browser_tls_state();
        if (state & closed != 0) {
            if (browser_tls_error() != 0) return tlsError();
            return .{ .len = count, .clean_eof = true };
        }
        const now_tick = timer.tickCount();
        if (now_tick -% start >= 2000 or now_tick -% last_data >= 500) return error.NoResponse;
        if (state & send_record != 0) {
            const record = buffer(send_record);
            if (conn.state == .close_wait and count > 0) return .{ .len = count, .clean_eof = false };
            if (conn.state != .established) return error.ConnectionFailed;
            tcp.send(conn, record);
            browser_tls_ack(send_record, record.len);
            continue;
        }
        if (state & recv_application != 0) {
            const data = buffer(recv_application);
            const n = @min(data.len, output.len - count);
            @memcpy(output[count..][0..n], data[0..n]);
            count += n;
            browser_tls_ack(recv_application, n);
            continue;
        }
        if (state & send_application != 0 and sent < request.len) {
            const data = buffer(send_application);
            const n = @min(data.len, request.len - sent);
            @memcpy(data[0..n], request[sent..][0..n]);
            sent += n;
            browser_tls_ack(send_application, n);
            continue;
        }
        if (state & recv_record != 0) {
            const n = tcp.receive(conn, buffer(recv_record));
            if (n > 0) {
                last_data = now_tick;
                browser_tls_ack(recv_record, n);
                continue;
            }
        }
        if (conn.state == .close_wait) {
            // If no TLS close notification arrived, HTTP must prove completeness
            // with Content-Length or a terminating chunk.
            if (count == 0) return error.IncompleteResponse;
            return .{ .len = count, .clean_eof = false };
        }
        if (conn.state != .established) return error.ConnectionFailed;
        net.poll();
    }
    return .{ .len = count, .clean_eof = false };
}

fn buffer(kind: c_uint) []u8 {
    var length: usize = 0;
    const bytes = browser_tls_buffer(kind, &length) orelse unreachable;
    return bytes[0..length];
}

fn tlsError() error{ CertificateHostMismatch, TlsCertificateNotVerified, CertificateExpired, TlsHandshakeFailed } {
    return switch (browser_tls_error()) {
        1 => error.CertificateHostMismatch,
        2 => error.TlsCertificateNotVerified,
        3 => error.CertificateExpired,
        else => error.TlsHandshakeFailed,
    };
}

fn appendPem(pem: []const u8) !void {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    const decoder = std.base64.standard.decoderWithIgnore(" \r\n\t");
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, pem, cursor, begin)) |start| {
        const body = start + begin.len;
        const stop = std.mem.indexOfPos(u8, pem, body, end) orelse return error.InvalidTrustBundle;
        const encoded = std.mem.trim(u8, pem[body..stop], " \r\n\t");
        if (decoder.calcSizeUpperBound(encoded.len) > root_der.len) return error.TrustBundleTooLarge;
        const added = decoder.decode(&root_der, encoded) catch return error.InvalidTrustBundle;
        if (browser_tls_add_root(&root_der, added) == 0) return error.InvalidTrustBundle;
        cursor = stop + end.len;
    }
}

const DerField = struct { tag: u8, value: []const u8 };

fn takeField(input: *[]const u8) ?DerField {
    const data = input.*;
    if (data.len < 2) return null;
    var start: usize = 2;
    var length: usize = data[1];
    if (length & 0x80 != 0) {
        const size_bytes = length & 0x7f;
        if (size_bytes == 0 or size_bytes > 4 or size_bytes > data.len - start) return null;
        length = 0;
        for (data[start..][0..size_bytes]) |byte| length = (length << 8) | byte;
        start += size_bytes;
    }
    if (length > data.len - start) return null;
    input.* = data[start + length ..];
    return .{ .tag = data[0], .value = data[start..][0..length] };
}

fn unwrap(input: []const u8, tag: u8) ?[]const u8 {
    var rest = input;
    const field = takeField(&rest) orelse return null;
    if (field.tag != tag or rest.len != 0) return null;
    return field.value;
}

export fn browser_verify_ipv4(certificate: [*]const u8, length: usize, expected: *const [4]u8) c_int {
    var signed = unwrap(certificate[0..length], 0x30) orelse return 0;
    const tbs = takeField(&signed) orelse return 0;
    if (tbs.tag != 0x30) return 0;
    var fields = tbs.value;
    while (takeField(&fields)) |field| {
        if (field.tag != 0xa3) continue;
        var extensions = unwrap(field.value, 0x30) orelse return 0;
        while (takeField(&extensions)) |ext| {
            if (ext.tag != 0x30) return 0;
            var parts = ext.value;
            const oid = takeField(&parts) orelse return 0;
            if (oid.tag != 0x06 or !std.mem.eql(u8, oid.value, &.{ 0x55, 0x1d, 0x11 })) continue;
            var contents = takeField(&parts) orelse return 0;
            if (contents.tag == 0x01) contents = takeField(&parts) orelse return 0;
            if (contents.tag != 0x04) return 0;
            var names = unwrap(contents.value, 0x30) orelse return 0;
            while (takeField(&names)) |name| {
                if (name.tag == 0x87 and std.mem.eql(u8, name.value, expected)) return 1;
            }
            return 0;
        }
    }
    return 0;
}

fn random(output: []u8) bool {
    const features = asm volatile ("cpuid"
        : [out] "={ecx}" (-> u32),
        : [leaf] "{eax}" (@as(u32, 1)),
        : .{ .rax = true, .rbx = true, .rdx = true });
    if (features & (1 << 30) == 0) return false;

    var offset: usize = 0;
    while (offset < output.len) {
        var value: u64 = undefined;
        var ready: u8 = 0;
        for (0..16) |_| {
            asm volatile ("rdrand %[value]; setc %[ready]"
                : [value] "=r" (value),
                  [ready] "=qm" (ready),
                :
                : .{ .cc = true });
            if (ready != 0) break;
        }
        if (ready == 0) return false;
        const n = @min(@sizeOf(u64), output.len - offset);
        @memcpy(output[offset..][0..n], std.mem.asBytes(&value)[0..n]);
        offset += n;
    }
    return true;
}

fn wallClock() ?i64 {
    const rtc = timer.readRtcRegister;
    var previous: [7]u8 = @splat(0xff);
    const deadline = timer.tickCount() + 2;
    while (timer.tickCount() < deadline) {
        if (rtc(0x0A) & 0x80 != 0) continue;
        const sample = [7]u8{ rtc(0), rtc(2), rtc(4), rtc(7), rtc(8), rtc(9), rtc(0x0B) };
        if (rtc(0x0A) & 0x80 != 0) continue;
        if (std.mem.eql(u8, &previous, &sample)) return secondsSinceEpoch(sample);
        previous = sample;
    }
    return null;
}

fn secondsSinceEpoch(sample: [7]u8) ?i64 {
    const mode = sample[6];
    const pm = sample[2] & 0x80 != 0;
    var date = sample;
    date[2] &= 0x7f;
    if (mode & 4 == 0) {
        for (date[0..6]) |*byte| {
            const high = byte.* >> 4;
            const low = byte.* & 15;
            if (high > 9 or low > 9) return null;
            byte.* = high * 10 + low;
        }
    }
    if (mode & 2 == 0) {
        if (date[2] < 1 or date[2] > 12) return null;
        date[2] = date[2] % 12 + @as(u8, if (pm) 12 else 0);
    }
    if (date[0] > 59 or date[1] > 59 or date[2] > 23 or date[3] < 1 or date[4] < 1 or date[4] > 12 or date[5] > 99)
        return null;

    // RTC years are two digits. The browser expects this century (2000–2099).
    const year: usize = 2000 + @as(usize, date[5]);
    var days: i64 = 0;
    for (1970..year) |y| days += if (leap(y)) 366 else 365;
    const months = [12]u8{ 31, if (leap(year)) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (date[3] > months[date[4] - 1]) return null;
    for (months[0 .. date[4] - 1]) |length| days += length;
    days += date[3] - 1;
    return ((days * 24 + date[2]) * 60 + date[1]) * 60 + date[0];
}

fn leap(year: usize) bool {
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
}
