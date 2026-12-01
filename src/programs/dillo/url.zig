const std = @import("std");

pub const MAX_URL = 512;

pub const Url = struct {
    scheme: enum { http, https, file, about },
    host: [253]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,
    path: [MAX_URL]u8 = undefined,
    path_len: usize = 0,

    pub fn hostname(self: *const Url) []const u8 {
        return self.host[0..self.host_len];
    }

    pub fn target(self: *const Url) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn parse(input: []const u8) ?Url {
        if (input.len == 0 or input.len > MAX_URL) return null;
        for (input) |c| {
            if (c <= 0x20 or c >= 0x7f or c == '\\') return null;
        }
        const raw = input[0 .. std.mem.indexOfScalar(u8, input, '#') orelse input.len];
        if (std.ascii.startsWithIgnoreCase(raw, "about:")) {
            var result: Url = .{ .scheme = .about };
            result.setPath(raw[6..]);
            return result;
        }
        if (std.ascii.startsWithIgnoreCase(raw, "file:///")) {
            var result: Url = .{ .scheme = .file };
            result.setPath(raw[7..]);
            return result;
        }

        var rest = raw;
        var result: Url = .{ .scheme = .http, .port = 80 };
        if (std.ascii.startsWithIgnoreCase(raw, "http://")) {
            rest = raw[7..];
        } else if (std.ascii.startsWithIgnoreCase(raw, "https://")) {
            rest = raw[8..];
            result.scheme = .https;
            result.port = 443;
        } else if (std.mem.indexOf(u8, raw, "://") != null) {
            return null;
        }

        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        const authority = rest[0..end];
        const colon = std.mem.indexOfScalar(u8, authority, ':');
        const raw_host = authority[0 .. colon orelse authority.len];
        const host = if (std.mem.endsWith(u8, raw_host, ".")) raw_host[0 .. raw_host.len - 1] else raw_host;
        if (host.len == 0 or host.len > result.host.len) return null;
        var labels = std.mem.splitScalar(u8, host, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return null;
            for (label) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '-') return null;
            }
        }
        @memcpy(result.host[0..host.len], host);
        result.host_len = host.len;

        if (colon) |index| {
            const digits = authority[index + 1 ..];
            if (digits.len == 0) return null;
            for (digits) |digit| {
                if (!std.ascii.isDigit(digit)) return null;
            }
            result.port = std.fmt.parseInt(u16, digits, 10) catch return null;
            if (result.port == 0) return null;
        }

        if (end == rest.len) {
            result.setPath("/");
        } else if (rest[end] == '?') {
            result.path[0] = '/';
            @memcpy(result.path[1..][0 .. rest.len - end], rest[end..]);
            result.path_len = 1 + rest.len - end;
        } else {
            result.setPath(rest[end..]);
        }
        return result;
    }

    fn setPath(self: *Url, path: []const u8) void {
        @memcpy(self.path[0..path.len], path);
        self.path_len = path.len;
    }

    pub fn resolveRelative(base: *const Url, reference: []const u8, out: []u8) ?[]const u8 {
        const rel = std.mem.trim(u8, reference, " \t\r\n");
        const first = std.mem.indexOfAny(u8, rel, "/?#") orelse rel.len;
        if (std.mem.indexOfScalar(u8, rel[0..first], ':') != null) {
            if (!std.ascii.startsWithIgnoreCase(rel, "http://") and
                !std.ascii.startsWithIgnoreCase(rel, "https://") and
                !std.ascii.startsWithIgnoreCase(rel, "file:///") and
                !std.ascii.startsWithIgnoreCase(rel, "about:")) return null;
            if (rel.len > out.len or parse(rel) == null) return null;
            @memcpy(out[0..rel.len], rel);
            return out[0..rel.len];
        }
        if (base.scheme == .about) return null;
        if (std.mem.startsWith(u8, rel, "//")) {
            if (base.scheme == .file) return null;
            const resolved = std.fmt.bufPrint(out, "{s}:{s}", .{ @tagName(base.scheme), rel }) catch return null;
            _ = parse(resolved) orelse return null;
            return resolved;
        }

        const prefix = switch (base.scheme) {
            .http, .https => blk: {
                const standard: u16 = if (base.scheme == .http) 80 else 443;
                break :blk if (base.port == standard)
                    std.fmt.bufPrint(out, "{s}://{s}", .{ @tagName(base.scheme), base.hostname() }) catch return null
                else
                    std.fmt.bufPrint(out, "{s}://{s}:{d}", .{ @tagName(base.scheme), base.hostname(), base.port }) catch return null;
            },
            .file => std.fmt.bufPrint(out, "file://", .{}) catch return null,
            .about => unreachable,
        };
        const path = base.target();
        const base_path = path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
        if (rel.len == 0 or rel[0] == '#' or rel[0] == '?') {
            const stem = if (rel.len > 0 and rel[0] == '?') base_path else path;
            const suffix = std.fmt.bufPrint(out[prefix.len..], "{s}{s}", .{ stem, rel }) catch return null;
            return out[0 .. prefix.len + suffix.len];
        }
        const directory_end = if (std.mem.lastIndexOfScalar(u8, base_path, '/')) |idx| idx + 1 else 0;
        const directory = if (rel[0] == '/') "" else base_path[0..directory_end];
        var combined: [MAX_URL]u8 = undefined;
        const joined = std.fmt.bufPrint(&combined, "{s}{s}", .{ directory, rel }) catch return null;
        const end = std.mem.indexOfAny(u8, joined, "?#") orelse joined.len;
        const normalized = normalizePath(joined[0..end], out[prefix.len..]) orelse return null;
        const len = prefix.len + normalized;
        if (joined.len - end > out.len - len) return null;
        @memcpy(out[len..][0 .. joined.len - end], joined[end..]);
        const resolved = out[0 .. len + joined.len - end];
        _ = parse(resolved) orelse return null;
        return resolved;
    }

    fn normalizePath(path: []const u8, out: []u8) ?usize {
        if (out.len == 0) return null;
        out[0] = '/';
        var len: usize = 1;
        var segments = std.mem.splitScalar(u8, path[1..], '/');
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, ".")) continue;
            if (std.mem.eql(u8, segment, "..")) {
                const end = len -| 1;
                len = (std.mem.lastIndexOfScalar(u8, out[0..end], '/') orelse 0) + 1;
                continue;
            }
            if (segment.len > out.len - len) return null;
            @memcpy(out[len..][0..segment.len], segment);
            len += segment.len;
            if (segments.peek() != null) {
                if (len == out.len) return null;
                out[len] = '/';
                len += 1;
            }
        }
        return len;
    }
};

test "resolve relative references using the final page address" {
    const base = Url.parse("http://example.test:8080/docs/sub/index.html?x#old").?;
    var out: [MAX_URL]u8 = undefined;
    try std.testing.expectEqualStrings("http://example.test:8080/docs/page.html", Url.resolveRelative(&base, "../page.html", &out).?);
    try std.testing.expectEqualStrings("http://example.test:8080/docs/sub/index.html?new", Url.resolveRelative(&base, "?new", &out).?);
    try std.testing.expectEqualStrings("http://cdn.test/a", Url.resolveRelative(&base, "//cdn.test/a", &out).?);
    try std.testing.expect(Url.parse("http://example.test:123x/") == null);
    try std.testing.expect(Url.parse("http://example.test/\r\n") == null);
}
