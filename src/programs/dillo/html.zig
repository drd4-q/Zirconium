const std = @import("std");
const layout = @import("layout.zig");
const css = @import("css.zig");
const entities = @import("entities.zig");
const url_mod = @import("url.zig");

const default_color = 0xE1E7DE;
const link_color = 0x79C9BC;
const heading_color = 0xDDB574;

pub const HtmlParser = struct {
    doc: *layout.Document,
    base_url: *const url_mod.Url,
    page_title: [80]u8 = undefined,
    page_title_len: usize = 0,
    pending: [layout.LINE_LEN]u8 = undefined,
    pending_len: usize = 0,
    href: [url_mod.MAX_URL]u8 = undefined,
    href_len: usize = 0,
    color: u32 = default_color,
    preformatted: bool = false,

    pub fn init(doc: *layout.Document, base_url: *const url_mod.Url) HtmlParser {
        return .{ .doc = doc, .base_url = base_url };
    }

    pub fn parse(self: *HtmlParser, html: []const u8) void {
        var cursor: usize = 0;
        while (cursor < html.len and self.doc.line_count < layout.MAX_LINES) {
            const rest = html[cursor..];
            if (rest[0] != '<') {
                const count = std.mem.indexOfScalar(u8, rest, '<') orelse rest.len;
                self.appendText(rest[0..count]);
                cursor += count;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!--")) {
                cursor += if (std.mem.indexOf(u8, rest[4..], "-->")) |n| n + 7 else rest.len;
                continue;
            }

            const end = tagEnd(rest) orelse break;
            cursor += end + 1;
            var tag = std.mem.trim(u8, rest[1..end], " \t\r\n");
            const closing = tag.len > 0 and tag[0] == '/';
            if (closing) tag = std.mem.trimStart(u8, tag[1..], " \t\r\n");
            const name_end = std.mem.indexOfAny(u8, tag, " \t\r\n/") orelse tag.len;
            const name = tag[0..name_end];
            const attrs = tag[name_end..];

            if (!closing and (named(name, "script") or named(name, "style") or named(name, "title"))) {
                const remaining = html[cursor..];
                const raw_end = closingTag(remaining, name) orelse break;
                if (named(name, "title")) {
                    const title = std.mem.trim(u8, remaining[0..raw_end], " \t\r\n");
                    self.page_title_len = @min(title.len, self.page_title.len);
                    for (self.page_title[0..self.page_title_len], title[0..self.page_title_len]) |*out, byte|
                        out.* = if (byte >= 32 and byte < 127) byte else ' ';
                }
                cursor += raw_end + (tagEnd(remaining[raw_end..]) orelse break) + 1;
                continue;
            }
            self.renderTag(name, attrs, closing);
        }
        self.flush();
    }

    fn renderTag(self: *HtmlParser, name: []const u8, attrs: []const u8, closing: bool) void {
        if (named(name, "a")) {
            self.flush();
            self.href_len = 0;
            self.color = default_color;
            if (!closing) {
                if (attribute(attrs, "href")) |raw| {
                    var decoded: [url_mod.MAX_URL]u8 = undefined;
                    const href = decodeAttribute(raw, &decoded) orelse return;
                    if (url_mod.Url.resolveRelative(self.base_url, href, &self.href)) |resolved| {
                        self.href_len = resolved.len;
                        self.color = link_color;
                    }
                }
            }
        } else if (named(name, "pre")) {
            self.flush();
            self.preformatted = !closing;
        } else if (named(name, "h1") or named(name, "h2") or named(name, "h3") or named(name, "h4")) {
            self.flush();
            self.color = if (closing) default_color else heading_color;
        } else if (named(name, "p") or named(name, "div") or named(name, "br") or named(name, "main") or
            named(name, "section") or named(name, "article") or named(name, "nav") or named(name, "tr"))
        {
            self.flush();
            if (closing and self.href_len == 0) self.color = default_color;
        } else if (named(name, "li")) {
            self.flush();
            if (!closing) self.appendText("- ");
        } else if (named(name, "img") and !closing) {
            if (attribute(attrs, "alt")) |alt| self.appendText(alt);
        } else if (named(name, "hr")) {
            self.flush();
            self.doc.appendLine("----------------------------------------", 0x687972);
        }
        if (!closing and self.href_len == 0) {
            if (attribute(attrs, "style")) |style| self.color = css.Style.parseInline(style).fg_color;
        }
    }

    pub fn appendText(self: *HtmlParser, text: []const u8) void {
        var at: usize = 0;
        while (at < text.len and self.doc.line_count < layout.MAX_LINES) : (at += 1) {
            const c = text[at];
            if (c == '&') {
                if (std.mem.indexOfScalar(u8, text[at..@min(at + 16, text.len)], ';')) |len| {
                    var scratch: [1]u8 = undefined;
                    if (decodeEntity(text[at + 1 .. at + len], &scratch)) |decoded| {
                        for (decoded) |part| self.appendChar(part);
                        at += len;
                        continue;
                    }
                }
            }
            self.appendChar(c);
        }
    }

    fn appendChar(self: *HtmlParser, byte: u8) void {
        if (self.preformatted and (byte == '\n' or byte == '\r')) {
            if (byte == '\n') self.flush();
            return;
        }
        var c = byte;
        if (std.ascii.isWhitespace(c)) {
            c = ' ';
            if (!self.preformatted and (self.pending_len == 0 or self.pending[self.pending_len - 1] == ' ')) return;
        } else if (c < 32 or c >= 127) {
            if (c < 0xC0) return; // ASCII controls and UTF-8 continuation bytes
            c = '?'; // Current framebuffer font is single byte.
        }
        if (self.pending_len == self.pending.len) {
            const split = if (self.preformatted) null else std.mem.lastIndexOfScalar(u8, &self.pending, ' ');
            if (split) |end| {
                const old_len = self.pending_len;
                self.pending_len = end;
                self.flush();
                const tail = self.pending[end + 1 .. old_len];
                std.mem.copyForwards(u8, self.pending[0..tail.len], tail);
                self.pending_len = tail.len;
            } else {
                self.flush();
            }
        }
        self.pending[self.pending_len] = c;
        self.pending_len += 1;
    }

    fn flush(self: *HtmlParser) void {
        const line = if (self.preformatted) self.pending[0..self.pending_len] else std.mem.trimEnd(u8, self.pending[0..self.pending_len], " ");
        self.pending_len = 0;
        if (line.len == 0 or self.doc.line_count == layout.MAX_LINES) return;
        const index = self.doc.line_count;
        self.doc.appendLine(line, self.color);
        if (self.href_len != 0) self.doc.registerLink(line, self.href[0..self.href_len], index);
    }
};

fn named(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn tagEnd(text: []const u8) ?usize {
    var quote: ?u8 = null;
    for (text[1..], 1..) |byte, index| {
        if (quote) |delimiter| {
            if (byte == delimiter) quote = null;
        } else {
            switch (byte) {
                '\'', '"' => quote = byte,
                '>' => return index,
                else => {},
            }
        }
    }
    return null;
}

fn closingTag(text: []const u8, name: []const u8) ?usize {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "</")) |start| {
        const next = start + 2 + name.len;
        if (next < text.len and named(text[start + 2 .. next], name) and
            (text[next] == '>' or std.ascii.isWhitespace(text[next]))) return start;
        at = start + 2;
    }
    return null;
}

fn attribute(attrs: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (std.ascii.isWhitespace(attrs[i]) or attrs[i] == '/')) : (i += 1) {}
        const start = i;
        while (i < attrs.len and !std.ascii.isWhitespace(attrs[i]) and attrs[i] != '=') : (i += 1) {}
        const key = attrs[start..i];
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i == attrs.len or attrs[i] != '=') continue;
        i += 1;
        while (i < attrs.len and std.ascii.isWhitespace(attrs[i])) : (i += 1) {}
        if (i == attrs.len) break;
        const quote = if (attrs[i] == '\'' or attrs[i] == '"') attrs[i] else null;
        if (quote != null) i += 1;
        const value_start = i;
        while (i < attrs.len and (if (quote) |q| attrs[i] != q else !std.ascii.isWhitespace(attrs[i]))) : (i += 1) {}
        if (named(key, name)) return attrs[value_start..i];
        if (quote != null and i < attrs.len) i += 1;
    }
    return null;
}

fn decodeEntity(name: []const u8, scratch: *[1]u8) ?[]const u8 {
    if (name.len >= 2 and name[0] == '#') {
        const hex = name.len > 2 and std.ascii.toLower(name[1]) == 'x';
        const code = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
        scratch[0] = if (code >= 32 and code < 127) @intCast(code) else '?';
        return scratch;
    }
    const value = entities.decode(name);
    return if (value.len == 0) null else value;
}

fn decodeAttribute(raw: []const u8, out: []u8) ?[]const u8 {
    if (raw.len > out.len) return null;
    var read: usize = 0;
    var written: usize = 0;
    while (read < raw.len) {
        var scratch: [1]u8 = undefined;
        const semicolon = if (raw[read] == '&') std.mem.indexOfScalar(u8, raw[read..@min(raw.len, read + 16)], ';') else null;
        const replacement = if (semicolon) |n| decodeEntity(raw[read + 1 .. read + n], &scratch) else null;
        const data = replacement orelse raw[read..][0..1];
        if (data.len > out.len - written) return null;
        @memcpy(out[written..][0..data.len], data);
        written += data.len;
        read += if (replacement != null) semicolon.? + 1 else 1;
    }
    return out[0..written];
}

test "quoted links map to their visible lines and scripts are ignored" {
    const base = url_mod.Url.parse("http://example.test/docs/index.html").?;
    var doc: layout.Document = .{};
    var parser = HtmlParser.init(&doc, &base);
    parser.parse("<title>A page</title><script>if (a < b) x = '<p>bad</p>';</script><p>Intro <a href = '../next?a=1&amp;b=2'>Go</a></p>");
    try std.testing.expectEqual(@as(usize, 2), doc.line_count);
    try std.testing.expectEqualStrings("Go", doc.lines[1][0..doc.line_lens[1]]);
    try std.testing.expectEqual(@as(usize, 1), doc.links[0].line_idx);
    try std.testing.expectEqualStrings("http://example.test/next?a=1&b=2", doc.links[0].url[0..doc.links[0].url_len]);
}
