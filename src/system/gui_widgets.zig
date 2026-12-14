//! Immediate-mode controls. Use the same bounds for painting and hit testing.
const fb = @import("framebuffer.zig");
pub const paper = 0x152225;
pub const panel = 0x223438;
pub const ink = 0xe5f0ee;
pub const muted = 0x9bb6b7;
pub const accent = 0x74dfc5;
pub const selected = 0x30575b;
pub const warning = 0xffbf81;
pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    pub fn sub(r: Rect, x: i32, y: i32, w: i32, h: i32) Rect {
        return .{ .x = r.x + x, .y = r.y + y, .w = w, .h = h };
    }
    pub fn hit(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    pub fn fill(r: Rect, c: u32) void {
        if (r.w <= 0 or r.h <= 0) return;
        fb.fillRect(@intCast(r.x), @intCast(r.y), @intCast(r.w), @intCast(r.h), @truncate(c >> 16), @truncate(c >> 8), @truncate(c));
    }
    pub fn text(r: Rect, s: []const u8, c: u32, b: u32) void {
        if (r.w < 8 or r.h < 16) return;
        const len = @min(s.len, @as(usize, @intCast(@divTrunc(r.w, 8))));
        fb.drawString(@intCast(r.x), @intCast(r.y + @divTrunc(r.h - 16, 2)), s[0..len], @truncate(c >> 16), @truncate(c >> 8), @truncate(c), @truncate(b >> 16), @truncate(b >> 8), @truncate(b));
    }
    pub fn button(r: Rect, s: []const u8, enabled: bool, focus: bool) void {
        const bg: u32 = if (focus) accent else if (enabled) selected else panel;
        r.fill(bg);
        const pad = @max(2, @divTrunc(r.w - @as(i32, @intCast(s.len * 8)), 2));
        r.sub(pad, 0, r.w - pad, r.h).text(s, if (focus) paper else if (enabled) ink else muted, bg);
    }
    pub fn progress(r: Rect, done: u32, total: u32) void {
        r.fill(selected);
        if (total != 0) r.sub(0, 0, @intCast(@as(u64, @intCast(r.w)) * @min(done, total) / total), r.h).fill(accent);
    }
};
pub const List = struct {
    bounds: Rect,
    height: i32,
    first: usize = 0,
    pub fn capacity(l: List) usize {
        return @intCast(@divTrunc(l.bounds.h, l.height));
    }
    pub fn reveal(l: *List, index: usize) void {
        l.first = @min(l.first, index);
        if (index >= l.first + l.capacity()) l.first = index + 1 - l.capacity();
    }
    pub fn row(l: List, i: usize) Rect {
        return l.bounds.sub(0, @as(i32, @intCast(i - l.first)) * l.height, l.bounds.w, l.height);
    }
    pub fn at(l: List, x: i32, y: i32) ?usize {
        if (!l.bounds.hit(x, y)) return null;
        const i: usize = @intCast(@divTrunc(y - l.bounds.y, l.height));
        return if (i < l.capacity()) l.first + i else null;
    }
};
pub const Input = struct {
    data: [32]u8 = undefined,
    len: usize = 0,
    pub fn value(i: *const Input) []const u8 {
        return i.data[0..i.len];
    }
    pub fn key(i: *Input, k: u8) void {
        if (k == 8) i.len -|= 1 else if (k >= 32 and k < 127 and i.len < i.data.len) {
            i.data[i.len] = k;
            i.len += 1;
        }
    }
    pub fn draw(i: *const Input, r: Rect) void {
        r.fill(paper);
        r.sub(6, 0, r.w - 6, r.h).text(i.value(), ink, paper);
        r.sub(6 + @as(i32, @intCast(i.len)) * 8, 5, 2, 16).fill(accent);
    }
};
pub const Dialog = struct {
    box: Rect,
    field: Rect,
    ok: Rect,
    cancel: Rect,
    pub fn init(parent: Rect) Dialog {
        const box = parent.sub(@divTrunc(parent.w - 440, 2), @divTrunc(parent.h - 160, 2), 440, 160);
        return .{ .box = box, .field = box.sub(16, 54, 408, 28), .ok = box.sub(304, 116, 120, 28), .cancel = box.sub(180, 116, 114, 28) };
    }
    pub fn draw(d: Dialog, title: []const u8, msg: []const u8, action: []const u8, cancel: bool) void {
        d.box.fill(accent);
        d.box.sub(2, 2, 436, 156).fill(panel);
        d.box.sub(16, 10, 408, 32).text(title, ink, panel);
        d.box.sub(16, 84, 408, 24).text(msg, warning, panel);
        d.ok.button(action, true, !cancel);
        d.cancel.button("Cancel", true, cancel);
    }
};
