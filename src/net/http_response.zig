//! Framing and metadata for a complete HTTP/1.x response.
const std = @import("std");

pub const Response = struct {
    status: u16,
    location: ?[]const u8,
    media_type: ?[]const u8,
    body: []const u8,

    pub fn isRedirect(self: Response) bool {
        return switch (self.status) {
            301, 302, 303, 307, 308 => true,
            else => false,
        };
    }
};

pub const Error = error{ InvalidHttpResponse, IncompleteResponse, UnsupportedEncoding };

fn parseNumber(comptime T: type, value: []const u8, base: u8) Error!T {
    if (value.len == 0) return error.InvalidHttpResponse;
    for (value) |c| {
        if (std.fmt.charToDigit(c, base) catch null == null) return error.InvalidHttpResponse;
    }
    return std.fmt.parseInt(T, value, base) catch error.InvalidHttpResponse;
}

pub fn parse(bytes: []u8, clean_eof: bool) Error!Response {
    var offset: usize = 0;
    while (true) {
        const separator = std.mem.indexOf(u8, bytes[offset..], "\r\n\r\n") orelse return error.IncompleteResponse;
        const headers = bytes[offset..][0..separator];
        offset += separator + 4;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        const status_line = lines.next().?;
        if ((!std.mem.startsWith(u8, status_line, "HTTP/1.0 ") and
            !std.mem.startsWith(u8, status_line, "HTTP/1.1 ")) or status_line.len < 12 or
            (status_line.len > 12 and status_line[12] != ' '))
            return error.InvalidHttpResponse;
        const code = try parseNumber(u16, status_line[9..12], 10);
        if (code < 100 or code > 599 or code == 101) return error.InvalidHttpResponse;
        if (code < 200) continue;

        var response: Response = .{ .status = code, .location = null, .media_type = null, .body = "" };
        var content_length: ?usize = null;
        var chunked = false;
        var content_encoding: ?[]const u8 = null;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHttpResponse;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                const length = try parseNumber(usize, value, 10);
                if (content_length != null and content_length != length) return error.InvalidHttpResponse;
                content_length = length;
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (chunked or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnsupportedEncoding;
                chunked = true;
            } else if (std.ascii.eqlIgnoreCase(name, "content-encoding")) {
                if (content_encoding != null) return error.UnsupportedEncoding;
                content_encoding = value;
            } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                response.media_type = std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len], " \t");
            } else if (std.ascii.eqlIgnoreCase(name, "location")) {
                if (response.location != null) return error.InvalidHttpResponse;
                response.location = value;
            }
        }

        if (code == 204 or code == 304 or (response.isRedirect() and response.location != null)) return response;
        if (content_encoding) |encoding| {
            if (!std.ascii.eqlIgnoreCase(encoding, "identity")) return error.UnsupportedEncoding;
        }
        const body = bytes[offset..];
        if (chunked) {
            if (content_length != null) return error.InvalidHttpResponse;
            response.body = try dechunk(body);
        } else if (content_length) |length| {
            if (length > body.len) return error.IncompleteResponse;
            response.body = body[0..length];
        } else {
            if (!clean_eof) return error.IncompleteResponse;
            response.body = body;
        }
        return response;
    }
}

fn dechunk(body: []u8) Error![]const u8 {
    var read: usize = 0;
    var written: usize = 0;
    while (true) {
        const line_len = std.mem.indexOf(u8, body[read..], "\r\n") orelse return error.IncompleteResponse;
        const line = body[read..][0..line_len];
        const extension = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
        const count = try parseNumber(usize, line[0..extension], 16);
        read += line_len + 2;
        if (count == 0) {
            const trailers = body[read..];
            if (!std.mem.startsWith(u8, trailers, "\r\n") and std.mem.indexOf(u8, trailers, "\r\n\r\n") == null)
                return error.IncompleteResponse;
            return body[0..written];
        }
        if (count > body.len - read or body.len - read - count < 2) return error.IncompleteResponse;
        if (!std.mem.eql(u8, body[read + count ..][0..2], "\r\n")) return error.InvalidHttpResponse;
        std.mem.copyForwards(u8, body[written..][0..count], body[read..][0..count]);
        written += count;
        read += count + 2;
    }
}

test "decode chunked and reject a truncated response" {
    var raw = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nfoo\r\n3;x=y\r\nbar\r\n0\r\n\r\n".*;
    const page = try parse(&raw, false);
    try std.testing.expectEqualStrings("foobar", page.body);
    try std.testing.expectEqualStrings("text/html", page.media_type.?);
    var short = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nabc".*;
    try std.testing.expectError(error.IncompleteResponse, parse(&short, true));
}
