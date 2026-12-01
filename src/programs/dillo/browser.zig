const std = @import("std");
const http = @import("../../net/http.zig");
const response = @import("../../net/http_response.zig");
const vfs = @import("../../fs/vfs.zig");
const serial = @import("../../system/serial.zig");
const url = @import("url.zig");
const layout = @import("layout.zig");
const html = @import("html.zig");

pub const HISTORY_MAX: usize = 16;
pub const MAX_URL = url.MAX_URL;

const Address = struct {
    bytes: [MAX_URL]u8 = undefined,
    len: usize = 0,

    fn set(self: *Address, value: []const u8) void {
        self.len = @min(value.len, self.bytes.len);
        std.mem.copyForwards(u8, self.bytes[0..self.len], value[0..self.len]);
    }

    fn text(self: *const Address) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const DilloBrowser = struct {
    raw_url_buf: [MAX_URL]u8 = undefined,
    raw_url_len: usize = 0,
    title_buf: [80]u8 = undefined,
    title_len: usize = 0,
    status_buf: [96]u8 = undefined,
    status_len: usize = 0,
    doc: layout.Document = .{},

    scroll_row: usize = 0,
    selected_link: ?usize = null,
    current: Address = .{},
    history: [HISTORY_MAX]Address = undefined,
    history_count: usize = 0,
    history_pos: usize = 0,
    receive_buffer: [128 * 1024]u8 = undefined,
    response_limit_hit: bool = false,

    fn setAddressField(self: *DilloBrowser) void {
        self.raw_url_len = self.current.len;
        @memcpy(self.raw_url_buf[0..self.raw_url_len], self.current.text());
    }

    pub fn restoreAddress(self: *DilloBrowser) void {
        self.setAddressField();
    }

    pub fn title(self: *const DilloBrowser) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setStatus(self: *DilloBrowser, value: []const u8) void {
        self.status_len = @min(value.len, self.status_buf.len);
        @memcpy(self.status_buf[0..self.status_len], value[0..self.status_len]);
    }

    fn setTitle(self: *DilloBrowser, value: []const u8) void {
        self.title_len = @min(value.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], value[0..self.title_len]);
    }

    pub fn loadUrl(self: *DilloBrowser, value: []const u8) void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        const input = if (trimmed.len == 0) "about:dillo" else trimmed;
        if (input.len > MAX_URL) {
            self.setStatus("Address is too long");
            return;
        }
        self.navigate(input);

        if (self.history_count > 0) {
            if (std.mem.eql(u8, self.current.text(), self.history[self.history_pos].text())) return;
            self.history_count = self.history_pos + 1;
        }
        if (self.history_count == HISTORY_MAX) {
            std.mem.copyForwards(Address, self.history[0 .. HISTORY_MAX - 1], self.history[1..]);
            self.history_count -= 1;
        }
        self.history_pos = self.history_count;
        self.history[self.history_pos] = self.current;
        self.history_count += 1;
    }

    pub fn canBack(self: *const DilloBrowser) bool {
        return self.history_pos > 0;
    }

    pub fn canForward(self: *const DilloBrowser) bool {
        return self.history_pos + 1 < self.history_count;
    }

    pub fn back(self: *DilloBrowser) void {
        if (!self.canBack()) return;
        self.history_pos -= 1;
        self.navigate(self.history[self.history_pos].text());
    }

    pub fn forward(self: *DilloBrowser) void {
        if (!self.canForward()) return;
        self.history_pos += 1;
        self.navigate(self.history[self.history_pos].text());
    }

    pub fn reload(self: *DilloBrowser) void {
        self.navigate(self.current.text());
    }

    fn showError(self: *DilloBrowser, message: []const u8) void {
        self.setTitle("Page unavailable");
        self.doc.appendLine(message, 0xEDA496);
        self.setStatus(message);
    }

    fn navigate(self: *DilloBrowser, value: []const u8) void {
        self.current.set(value);
        self.setAddressField();
        self.doc.reset();
        self.scroll_row = 0;
        self.selected_link = null;
        self.setTitle("Web");
        self.renderPage() catch |err| self.showError(switch (err) {
            error.InvalidAddress => "Invalid or unsupported address",
            error.SecureRandomUnavailable => "HTTPS requires CPU support for RDRAND",
            error.ClockUnavailable => "Set the hardware clock before opening an HTTPS page",
            error.CertificateHostMismatch => "Certificate does not match the address",
            error.TlsCertificateNotVerified => "Certificate authority is not trusted",
            error.CertificateExpired => "Certificate is outside its validity period",
            error.InsecureRedirect => "An HTTPS page redirected to an unencrypted address",
            error.HostNotFound => "Host name could not be resolved",
            error.ConnectionFailed => "Could not connect to the server",
            error.NoResponse => "Server did not respond",
            error.IncompleteResponse => if (self.response_limit_hit) "Page exceeds the response limit" else "Server response is incomplete",
            error.InvalidHttpResponse => "Invalid HTTP response",
            error.UnsupportedEncoding => "Unsupported HTTP encoding",
            error.UnsupportedMedia => "This browser displays HTML and plain text",
            error.TooManyRedirects => "Too many HTTP redirects",
            error.InvalidRedirect => "Invalid or unsupported HTTP redirect",
            error.FileNotFound => "Local file was not found",
            else => @errorName(err),
        });
        serial.serialWrite("[BROWSER] ");
        serial.serialWrite(self.status_buf[0..self.status_len]);
        serial.serialWrite("\n");
    }

    fn renderPage(self: *DilloBrowser) !void {
        self.response_limit_hit = false;
        for (0..9) |hop| {
            const parsed = url.Url.parse(self.current.text()) orelse return error.InvalidAddress;
            switch (parsed.scheme) {
                .about => return self.showAbout(parsed.target()),
                .file => return self.readLocal(&parsed),
                .https, .http => {},
            }
            serial.serialWrite("[BROWSER] GET ");
            serial.serialWrite(parsed.hostname());
            serial.serialWrite("\n");
            const received = try http.fetchBuffer(parsed.hostname(), parsed.target(), parsed.port, parsed.scheme == .https, &self.receive_buffer);
            self.response_limit_hit = received.len == self.receive_buffer.len;
            const page = try response.parse(self.receive_buffer[0..received.len], received.clean_eof);
            var status: [24]u8 = undefined;
            self.setStatus(std.fmt.bufPrint(&status, "{s} {d}", .{ if (parsed.scheme == .https) "HTTPS" else "HTTP", page.status }) catch unreachable);

            if (page.isRedirect()) {
                const location = page.location orelse return error.InvalidRedirect;
                if (hop == 8) return error.TooManyRedirects;
                var target: [MAX_URL]u8 = undefined;
                const resolved = url.Url.resolveRelative(&parsed, location, &target) orelse return error.InvalidRedirect;
                const next = url.Url.parse(resolved) orelse return error.InvalidRedirect;
                if (next.scheme != .http and next.scheme != .https) return error.InvalidRedirect;
                if (parsed.scheme == .https and next.scheme == .http) return error.InsecureRedirect;
                self.current.set(resolved);
                self.setAddressField();
                continue;
            }

            self.setTitle(parsed.hostname());
            const media = page.media_type orelse "text/html";
            if (std.ascii.eqlIgnoreCase(media, "text/html") or std.ascii.eqlIgnoreCase(media, "application/xhtml+xml")) {
                self.renderHtml(page.body, &parsed);
            } else if (std.ascii.eqlIgnoreCase(media, "text/plain")) {
                self.renderPlain(page.body);
            } else if (page.body.len != 0) {
                return error.UnsupportedMedia;
            }
            if (self.doc.line_count == 0) self.doc.appendLine("This page is empty.", 0xA0ADA3);
            if (self.doc.line_count == layout.MAX_LINES) self.setStatus("Page display limit reached");
            return;
        }
    }

    fn showAbout(self: *DilloBrowser, page: []const u8) !void {
        if (std.mem.eql(u8, page, "home") or std.mem.eql(u8, page, "dillo")) {
            self.setTitle("Home");
            self.doc.appendLine("Zirconium Web", 0xDDB574);
            self.doc.appendLine("Enter an address with Ctrl+L.", 0xE1E7DE);
            self.doc.appendLine("Tab selects links. Enter opens the selected link.", 0xA0ADA3);
            self.doc.appendLine("", 0);
            self.doc.appendLine("Example domain", 0x79C9BC);
            self.doc.registerLink("Example domain", "https://example.com/", self.doc.line_count - 1);
            self.doc.appendLine("About Zirconium Web", 0x79C9BC);
            self.doc.registerLink("About Zirconium Web", "about:kernel", self.doc.line_count - 1);
            self.setStatus("Ready");
        } else if (std.mem.eql(u8, page, "kernel")) {
            self.setTitle("About Zirconium Web");
            self.doc.appendLine("Zirconium Web", 0xDDB574);
            self.doc.appendLine("HTML and plain text over HTTP(S) or from local files.", 0xE1E7DE);
            self.doc.appendLine("Back and forward: Left / Right. Reload: Ctrl+R.", 0xE1E7DE);
            self.doc.appendLine("Use the mouse wheel, arrows or Page Up / Down to scroll.", 0xE1E7DE);
            self.setStatus("About");
        } else return error.InvalidAddress;
    }

    fn readLocal(self: *DilloBrowser, parsed: *const url.Url) !void {
        const file = vfs.open(parsed.target(), .{ .read = true }) orelse return error.FileNotFound;
        defer vfs.close(file);
        var count: usize = 0;
        while (count < self.receive_buffer.len) {
            const n = vfs.read(file, self.receive_buffer[count..]);
            if (n == 0) break;
            count += n;
        }
        self.setTitle(parsed.target());
        if (std.ascii.endsWithIgnoreCase(parsed.target(), ".html") or std.ascii.endsWithIgnoreCase(parsed.target(), ".htm")) {
            self.renderHtml(self.receive_buffer[0..count], parsed);
        } else {
            self.renderPlain(self.receive_buffer[0..count]);
        }
        self.setStatus(if (count == self.receive_buffer.len or self.doc.line_count == layout.MAX_LINES) "File display limit reached" else "Local file");
    }

    fn renderHtml(self: *DilloBrowser, data: []const u8, parsed: *const url.Url) void {
        var parser = html.HtmlParser.init(&self.doc, parsed);
        parser.parse(data);
        if (parser.page_title_len > 0) self.setTitle(parser.page_title[0..parser.page_title_len]);
    }

    fn renderPlain(self: *DilloBrowser, data: []const u8) void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (self.doc.line_count == layout.MAX_LINES) return;
            var rest = std.mem.trimEnd(u8, line, "\r");
            while (rest.len > layout.LINE_LEN) {
                if (self.doc.line_count == layout.MAX_LINES) return;
                self.doc.appendLine(rest[0..layout.LINE_LEN], 0xE1E7DE);
                rest = rest[layout.LINE_LEN..];
            }
            self.doc.appendLine(rest, 0xE1E7DE);
        }
    }
};

var browser: DilloBrowser = .{};
var initialized = false;

pub fn getBrowser() *DilloBrowser {
    if (!initialized) {
        initialized = true;
        browser.loadUrl("about:dillo");
    }
    return &browser;
}
