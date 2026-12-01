const std = @import("std");
const fb = @import("framebuffer.zig");
const kb = @import("../drivers/keyboard.zig");
const browser = @import("../programs/dillo.zig");

const paper = 0x18201E;
const toolbar = 0x25302D;
const field = 0x101715;
const foreground = 0xE1E7DE;
const muted = 0xA0ADA3;
const accent = 0xDDB574;
const link_color = 0x79C9BC;
const ROW_HEIGHT = 18;

pub const Bounds = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    focused: bool,
};

var address_focus = false;
var address_selected = false;
var caret: usize = 0;

fn rectangle(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    fb.fillRect(@intCast(x), @intCast(y), @intCast(w), @intCast(h), @truncate(color >> 16), @truncate(color >> 8), @truncate(color));
}

fn text(x: i32, y: i32, value: []const u8, fg: u32, bg: u32) void {
    fb.drawString(@intCast(x), @intCast(y), value, @truncate(fg >> 16), @truncate(fg >> 8), @truncate(fg), @truncate(bg >> 16), @truncate(bg >> 8), @truncate(bg));
}

fn button(x: i32, y: i32, value: []const u8, enabled: bool) void {
    rectangle(x, y, 22, 24, if (enabled) field else toolbar);
    text(x + 7, y + 4, value, if (enabled) accent else muted, if (enabled) field else toolbar);
}

fn contentTop(bounds: Bounds) i32 {
    return bounds.y + 54;
}

fn columns(bounds: Bounds) usize {
    return @intCast(@divTrunc(bounds.w - 28, 8));
}

fn visibleRows(bounds: Bounds) usize {
    return @intCast(@max(1, @divTrunc(bounds.h - 78, ROW_HEIGHT)));
}

const VisualRow = struct { line: usize, value: []const u8 };
const Rows = struct {
    page: *const browser.DilloState,
    width: usize,
    line: usize = 0,
    offset: usize = 0,

    fn next(self: *Rows) ?VisualRow {
        if (self.line >= self.page.doc.line_count) return null;
        const current = self.line;
        const remaining = self.page.doc.lines[current][self.offset..self.page.doc.line_lens[current]];
        if (remaining.len <= self.width) {
            self.line += 1;
            self.offset = 0;
            return .{ .line = current, .value = remaining };
        }

        const split = std.mem.lastIndexOfScalar(u8, remaining[0 .. self.width + 1], ' ');
        const end = if (split != null and split.? != 0) split.? else self.width;
        self.offset += end;
        if (remaining[end] == ' ') self.offset += 1;
        return .{ .line = current, .value = remaining[0..end] };
    }
};

fn rowCount(page: *const browser.DilloState, bounds: Bounds) usize {
    var rows: Rows = .{ .page = page, .width = columns(bounds) };
    var count: usize = 0;
    while (rows.next() != null) count += 1;
    return count;
}

fn maxScroll(page: *const browser.DilloState, bounds: Bounds) usize {
    return rowCount(page, bounds) -| visibleRows(bounds);
}

fn linkOnLine(page: *const browser.DilloState, line: usize) ?usize {
    for (page.doc.links[0..page.doc.link_count], 0..) |*link, idx| {
        if (link.line_idx == line) return idx;
    }
    return null;
}

pub fn draw(bounds: Bounds) void {
    const page = browser.getDillo();
    const x = bounds.x;
    const y = bounds.y;
    rectangle(x, y, bounds.w, bounds.h, paper);
    rectangle(x, y, bounds.w, 35, toolbar);
    button(x + 6, y + 5, "<", page.canBack());
    button(x + 32, y + 5, ">", page.canForward());
    button(x + 58, y + 5, "R", true);
    button(x + 84, y + 5, "H", true);

    const address_x = x + 112;
    const address_width = bounds.w - 158;
    const editing = address_focus and bounds.focused;
    const address_bg: u32 = if (editing and address_selected) 0x4A4031 else field;
    rectangle(address_x, y + 5, address_width, 24, address_bg);
    const chars: usize = @intCast(@divTrunc(address_width - 10, 8));
    const cursor = @min(caret, page.raw_url_len);
    const start = if (editing and !address_selected) (cursor + 1) -| chars else 0;
    const end = @min(start + chars, page.raw_url_len);
    text(address_x + 5, y + 9, page.raw_url_buf[start..end], foreground, address_bg);
    if (editing and !address_selected) rectangle(address_x + 5 + @as(i32, @intCast((cursor - start) * 8)), y + 9, 1, 16, accent);
    rectangle(x + bounds.w - 41, y + 5, 35, 24, accent);
    text(x + bounds.w - 31, y + 9, "Go", field, accent);

    const title = page.title();
    text(x + 10, y + 36, title[0..@min(title.len, columns(bounds))], accent, paper);
    const top = contentTop(bounds);
    const visible = visibleRows(bounds);
    const total = rowCount(page, bounds);
    page.scroll_row = @min(page.scroll_row, total -| visible);
    var rows: Rows = .{ .page = page, .width = columns(bounds) };
    for (0..page.scroll_row) |_| _ = rows.next();
    for (0..visible) |index| {
        const row = rows.next() orelse break;
        const line_y = top + @as(i32, @intCast(index)) * ROW_HEIGHT;
        const link = linkOnLine(page, row.line);
        const selected = link != null and link == page.selected_link and bounds.focused and !address_focus;
        const row_bg: u32 = if (selected) 0x34443B else paper;
        if (selected) rectangle(x + 7, line_y, bounds.w - 18, ROW_HEIGHT, row_bg);
        const color = if (link != null) link_color else page.doc.line_colors[row.line];
        text(x + 10, line_y, row.value, color, row_bg);
    }

    if (total > visible) {
        const track: usize = visible * ROW_HEIGHT;
        const thumb = @max(8, track * visible / total);
        const offset = (track - thumb) * page.scroll_row / (total - visible);
        rectangle(x + bounds.w - 7, top, 2, @intCast(track), toolbar);
        rectangle(x + bounds.w - 7, top + @as(i32, @intCast(offset)), 2, @intCast(thumb), muted);
    }
    const bottom = bounds.y + bounds.h - 21;
    rectangle(x, bottom, bounds.w, 21, toolbar);
    const status = page.status_buf[0..page.status_len];
    text(x + 10, bottom + 2, status[0..@min(status.len, columns(bounds))], muted, toolbar);
}

fn focusAddress(page: *const browser.DilloState) void {
    address_focus = true;
    address_selected = true;
    caret = page.raw_url_len;
}

fn navigate(page: *browser.DilloState, bounds: Bounds, action: enum { open, go_back, go_forward, reload, home, link }) void {
    address_focus = false;
    address_selected = false;
    page.setStatus("Loading...");
    draw(bounds);
    fb.flush();
    switch (action) {
        .open => page.loadUrl(page.raw_url_buf[0..page.raw_url_len]),
        .go_back => page.back(),
        .go_forward => page.forward(),
        .reload => page.reload(),
        .home => page.loadUrl("about:home"),
        .link => {
            const link = &page.doc.links[page.selected_link.?];
            page.loadUrl(link.url[0..link.url_len]);
        },
    }
    caret = page.raw_url_len;
}

fn editAddress(page: *browser.DilloState, key: u8) bool {
    caret = @min(caret, page.raw_url_len);
    switch (key) {
        kb.KEY_LEFT, kb.KEY_RIGHT, kb.KEY_HOME, kb.KEY_END => {
            caret = switch (key) {
                kb.KEY_LEFT => if (address_selected) 0 else caret -| 1,
                kb.KEY_RIGHT => if (address_selected) page.raw_url_len else @min(caret + 1, page.raw_url_len),
                kb.KEY_HOME => 0,
                else => page.raw_url_len,
            };
            address_selected = false;
        },
        0x08, kb.KEY_DELETE, 0x20...0x7E => {
            const erase = key == 0x08 or key == kb.KEY_DELETE;
            if (address_selected) {
                page.raw_url_len = 0;
                caret = 0;
                address_selected = false;
                if (erase) return true;
            }
            if (erase) {
                if (key == 0x08) {
                    if (caret == 0) return false;
                    caret -= 1;
                }
                if (caret == page.raw_url_len) return false;
                std.mem.copyForwards(u8, page.raw_url_buf[caret..][0 .. page.raw_url_len - caret - 1], page.raw_url_buf[caret + 1 .. page.raw_url_len]);
                page.raw_url_len -= 1;
            } else {
                if (page.raw_url_len == page.raw_url_buf.len) return false;
                std.mem.copyBackwards(u8, page.raw_url_buf[caret + 1 ..][0 .. page.raw_url_len - caret], page.raw_url_buf[caret..page.raw_url_len]);
                page.raw_url_buf[caret] = key;
                page.raw_url_len += 1;
                caret += 1;
            }
        },
        else => return false,
    }
    return true;
}

fn revealSelection(page: *browser.DilloState, bounds: Bounds) void {
    const target = page.doc.links[page.selected_link.?].line_idx;
    var rows: Rows = .{ .page = page, .width = columns(bounds) };
    var index: usize = 0;
    while (rows.next()) |row| : (index += 1) {
        if (row.line != target) continue;
        if (index < page.scroll_row) {
            page.scroll_row = index;
        } else if (index >= page.scroll_row + visibleRows(bounds)) {
            page.scroll_row = index + 1 - visibleRows(bounds);
        }
        break;
    }
}

pub fn scroll(bounds: Bounds, amount: i32) bool {
    const page = browser.getDillo();
    const before = page.scroll_row;
    page.scroll_row = if (amount < 0)
        page.scroll_row -| @abs(amount)
    else
        @min(page.scroll_row +| @as(usize, @intCast(amount)), maxScroll(page, bounds));
    return before != page.scroll_row;
}

pub fn cancelAddress() bool {
    if (!address_focus) return false;
    const page = browser.getDillo();
    page.restoreAddress();
    address_focus = false;
    address_selected = false;
    caret = page.raw_url_len;
    return true;
}

pub fn handleKey(bounds: Bounds, key: u8) bool {
    const page = browser.getDillo();
    switch (key) {
        0x0c => focusAddress(page), // Ctrl+L
        0x12 => navigate(page, bounds, .reload), // Ctrl+R
        '\r', '\n' => {
            if (address_focus) {
                navigate(page, bounds, .open);
            } else if (page.selected_link != null) {
                navigate(page, bounds, .link);
            } else return false;
        },
        '\t', kb.KEY_TAB => {
            address_focus = false;
            if (page.doc.link_count == 0) return true;
            page.selected_link = if (page.selected_link) |idx| (idx + 1) % page.doc.link_count else 0;
            revealSelection(page, bounds);
        },
        else => {
            if (address_focus) return editAddress(page, key);
            switch (key) {
                kb.KEY_LEFT => if (page.canBack()) navigate(page, bounds, .go_back),
                kb.KEY_RIGHT => if (page.canForward()) navigate(page, bounds, .go_forward),
                kb.KEY_UP => return scroll(bounds, -1),
                kb.KEY_DOWN => return scroll(bounds, 1),
                kb.KEY_PAGE_UP => return scroll(bounds, -@as(i32, @intCast(visibleRows(bounds)))),
                kb.KEY_PAGE_DOWN, ' ' => return scroll(bounds, @intCast(visibleRows(bounds))),
                kb.KEY_HOME => page.scroll_row = 0,
                kb.KEY_END => page.scroll_row = maxScroll(page, bounds),
                0x21...0x7E => {
                    focusAddress(page);
                    return editAddress(page, key);
                },
                else => return false,
            }
        },
    }
    return true;
}

pub fn click(bounds: Bounds, x: i32, y: i32) void {
    const page = browser.getDillo();
    const local_x = x - bounds.x;
    const local_y = y - bounds.y;
    if (local_y >= 5 and local_y < 29) {
        if (local_x >= 6 and local_x < 28) {
            if (page.canBack()) navigate(page, bounds, .go_back);
        } else if (local_x >= 32 and local_x < 54) {
            if (page.canForward()) navigate(page, bounds, .go_forward);
        } else if (local_x >= 58 and local_x < 80) {
            navigate(page, bounds, .reload);
        } else if (local_x >= 84 and local_x < 106) {
            navigate(page, bounds, .home);
        } else if (local_x >= 112 and local_x < bounds.w - 46) {
            focusAddress(page);
        } else if (local_x >= bounds.w - 41 and local_x < bounds.w - 6) {
            navigate(page, bounds, .open);
        }
        return;
    }
    address_focus = false;
    if (local_x < 10 or y < contentTop(bounds)) return;
    const row: usize = @intCast(@divTrunc(y - contentTop(bounds), ROW_HEIGHT));
    if (row >= visibleRows(bounds)) return;
    var rows: Rows = .{ .page = page, .width = columns(bounds) };
    for (0..page.scroll_row + row) |_| _ = rows.next();
    const item = rows.next() orelse return;
    if (@divTrunc(local_x - 10, 8) >= @as(i32, @intCast(item.value.len))) return;
    page.selected_link = linkOnLine(page, item.line);
    if (page.selected_link != null) navigate(page, bounds, .link);
}
