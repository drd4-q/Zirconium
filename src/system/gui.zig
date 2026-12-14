const std = @import("std");
const root = @import("root");
const vga = root.vga;
const fb = @import("framebuffer.zig");
const mouse = @import("../drivers/mouse.zig");
const kb = @import("../drivers/keyboard.zig");
const timer = @import("../drivers/timer.zig");
const pmm = root.pmm;
const tty_mod = @import("tty.zig");
const installer = @import("gui_install.zig");
const editor = @import("gui_partitions.zig");
const browser_view = @import("gui_browser.zig");

const TITLE_H: i32 = 24;
const BORDER: i32 = 1;
const TASKBAR_H: i32 = 32;
const WORKSPACE_COUNT = 4;
const GAP: i32 = 10;
const MAX_WINDOWS: usize = 12;

const ContentType = enum(u8) {
    clock,
    system,
    about,
    terminal,
    calculator,
    notepad,
    launcher,
    dillo,
    partitions,
    install,
};

const Window = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    workspace: usize = 0,
    title: []const u8 = "",
    content: ContentType = .about,
    tty_id: u8 = 0,
    open: bool = false,
    focused: bool = false,
    visible: bool = false,
};

const Workspace = struct {
    focus: ?usize = null,
    zoom: bool = false,
};

var windows: [MAX_WINDOWS]Window = @splat(.{});
var workspaces: [WORKSPACE_COUNT]Workspace = @splat(.{});
var workspace: usize = 0;
var initialized = false;
var cursor_drawn = false;
var cursor_x: i32 = 0;
var cursor_y: i32 = 0;
var start_menu_open = false;
var status_message: ?[]const u8 = null;

fn activeWorkspace() *Workspace {
    return &workspaces[workspace];
}

const MENU_ITEM_H: i32 = 24;
const MENU_W: i32 = 232;
const MenuItem = struct { key: u8, label: []const u8, content: ContentType };
const install_item = if (@import("config").features.fat32) [_]MenuItem{.{ .key = 'i', .label = "I  Install Zirconium", .content = .install }} else [_]MenuItem{};
const menu_items = [_]MenuItem{
    .{ .key = 't', .label = "T  Terminal", .content = .terminal },
} ++ install_item ++ [_]MenuItem{
    .{ .key = 'z', .label = "Z  ZParted", .content = .partitions },
    .{ .key = 'b', .label = "B  Web browser", .content = .dillo },
    .{ .key = 'n', .label = "N  Notes", .content = .notepad },
    .{ .key = 's', .label = "S  System monitor", .content = .system },
    .{ .key = 'k', .label = "K  Clock", .content = .clock },
    .{ .key = 'c', .label = "C  Calculator", .content = .calculator },
    .{ .key = 'p', .label = "P  Program paths", .content = .launcher },
    .{ .key = 'h', .label = "H  Workspace shortcuts", .content = .about },
};

// Calculator window state
var calc_display: [32]u8 = undefined;
var calc_len: usize = 0;
var calc_val1: i64 = 0;
var calc_op: u8 = 0;
var calc_new_num: bool = true;

// Notepad window state
const NOTE_MAX_LINES: usize = 12;
const NOTE_LINE_LEN: usize = 40;
var note_lines: [NOTE_MAX_LINES][NOTE_LINE_LEN]u8 = undefined;
var note_lens: [NOTE_MAX_LINES]usize = @splat(0);
var note_cur_line: usize = 0;

// ----- Window management -----

fn createWindow(content: ContentType, title: []const u8, tty_id: u8) void {
    for (&windows, 0..) |*win, i| {
        if (win.open) continue;
        win.* = .{ .open = true, .workspace = workspace, .content = content, .title = title, .tty_id = tty_id };
        activeWorkspace().zoom = content == .partitions or content == .install;
        if (content == .install) installer.open();
        if (content == .partitions) editor.open();
        focusPane(i);
        return;
    }
}

const terminal_titles = [_][]const u8{ "Terminal / tty1", "Terminal / tty2", "Terminal / tty3" };

fn openOrCreateWindow(content: ContentType) void {
    if (content == .terminal) {
        for (1..tty_mod.MAX_TTYS) |id| {
            for (&windows) |*win| {
                if (win.open and win.content == .terminal and win.tty_id == id) break;
            } else {
                createWindow(.terminal, terminal_titles[id - 1], @intCast(id));
                return;
            }
        }
        status_message = "All terminal panes are in use";
        return;
    }

    for (&windows, 0..) |*win, i| {
        if (win.open and win.content == content) {
            switchWorkspace(win.workspace);
            focusPane(i);
            if (content == .install) {
                installer.open();
                activeWorkspace().zoom = true;
            }
            return;
        }
    }

    createWindow(content, switch (content) {
        .terminal => unreachable,
        .install => "Install Zirconium",
        .partitions => "ZParted / Partition Editor",
        .dillo => "Web browser",
        .calculator => "Calculator",
        .notepad => "Notes",
        .launcher => "Program paths",
        .system => "System Monitor",
        .clock => "Clock",
        .about => "Workspace shortcuts",
    }, 0);
}

fn focusPane(index: usize) void {
    activeWorkspace().focus = index;
}

fn switchWorkspace(target: usize) void {
    workspace = target;
    start_menu_open = false;
    status_message = null;
}

fn closePane(index: usize) void {
    windows[index].open = false;
    activeWorkspace().focus = null;
    activeWorkspace().zoom = false;
}

fn cycleFocus() void {
    const previous = activeWorkspace().focus orelse MAX_WINDOWS - 1;
    for (1..MAX_WINDOWS + 1) |step| {
        const index = (previous + step) % MAX_WINDOWS;
        if (windows[index].open and windows[index].workspace == workspace) {
            focusPane(index);
            return;
        }
    }
}

fn movePane() void {
    const index = activeWorkspace().focus orelse return;
    const target = (workspace + 1) % workspaces.len;
    windows[index].workspace = target;
    activeWorkspace().focus = null;
    activeWorkspace().zoom = false;
    switchWorkspace(target);
    focusPane(index);
}

fn arrangePanes() void {
    const state = activeWorkspace();
    var members: [MAX_WINDOWS]usize = undefined;
    var count: usize = 0;
    for (&windows, 0..) |*win, index| {
        win.visible = false;
        win.focused = false;
        if (!win.open or win.workspace != workspace) continue;
        members[count] = index;
        count += 1;
    }
    if (count == 0) return;
    const focused = state.focus orelse members[0];
    state.focus = focused;

    const width: i32 = @intCast(fb.fb_width);
    const height: i32 = @as(i32, @intCast(fb.fb_height)) - TASKBAR_H;
    const max_cols = @max(1, @divTrunc(width - GAP, 232 + GAP));
    const max_rows = @max(1, @divTrunc(height - GAP, 184 + GAP));
    const capacity: usize = @intCast(max_cols * max_rows);
    const focus_position = std.mem.indexOfScalar(usize, members[0..count], focused) orelse unreachable;
    const page = focus_position / capacity * capacity;
    const shown = if (state.zoom) members[focus_position..][0..1] else members[page..@min(page + capacity, count)];
    const cells: i32 = @intCast(shown.len);
    var cols: i32 = 1;
    while (cols * cols < cells and cols < max_cols) cols += 1;
    cols = @max(cols, @divTrunc(cells + max_rows - 1, max_rows));
    const rows = @divTrunc(cells + cols - 1, cols);
    const vertical_space = height - GAP * (rows + 1);

    for (shown, 0..) |index, order| {
        const i: i32 = @intCast(order);
        const row = @divTrunc(i, cols);
        const col = @mod(i, cols);
        const row_cols = @min(cols, cells - row * cols);
        const horizontal_space = width - GAP * (row_cols + 1);
        const win = &windows[index];
        const split = cells == 2 and row_cols == 2 and width >= 780;
        const main_width = @divTrunc(horizontal_space * 2, 3);
        const left = if (split and col == 1) main_width else @divTrunc(col * horizontal_space, row_cols);
        const right = if (split and col == 0) main_width else @divTrunc((col + 1) * horizontal_space, row_cols);
        win.x = GAP * (col + 1) + left;
        win.y = GAP * (row + 1) + @divTrunc(row * vertical_space, rows);
        win.w = right - left;
        win.h = @divTrunc((row + 1) * vertical_space, rows) - @divTrunc(row * vertical_space, rows);
        win.visible = true;
        win.focused = index == focused;
    }
}

fn paneAt(x: i32, y: i32) ?usize {
    for (&windows, 0..) |*win, i| {
        if (win.visible and x >= win.x and x < win.x + win.w and y >= win.y and y < win.y + win.h) return i;
    }
    return null;
}

// ----- Cursor (High-Contrast Arrow Pointer with Crisp Border) -----

const CURSOR_W: usize = 12;
const CURSOR_H: usize = 18;

const CURSOR_PIXELS = [CURSOR_H][CURSOR_W]u8{
    [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 1, 0, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 2, 1, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 2, 2, 1, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 2, 2, 2, 1, 0, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 2, 2, 2, 2, 1, 0, 0 },
    [_]u8{ 1, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 0 },
    [_]u8{ 1, 2, 2, 1, 2, 2, 1, 0, 0, 0, 0, 0 },
    [_]u8{ 1, 2, 1, 0, 1, 2, 2, 1, 0, 0, 0, 0 },
    [_]u8{ 1, 1, 0, 0, 1, 2, 2, 1, 0, 0, 0, 0 },
    [_]u8{ 1, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0, 0 },
    [_]u8{ 0, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0, 0 },
    [_]u8{ 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0 },
    [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
};
var cursor_bg: [CURSOR_W * CURSOR_H]u32 = undefined;

// The cursor is drawn straight into the LFB (it moves faster than the text
// pipeline), so every access must go through the framebuffer's byte-aware
// helpers: the real LFB may be 24bpp, where indexing it as u32 walks the wrong
// stride and mixes neighbouring pixels.
fn saveCursorBg(x: i32, y: i32) void {
    const sw = fb.fb_width;
    const sh = fb.fb_height;
    var cy: usize = 0;
    while (cy < CURSOR_H) : (cy += 1) {
        const py = y + @as(i32, @intCast(cy));
        var cx: usize = 0;
        while (cx < CURSOR_W) : (cx += 1) {
            const px = x + @as(i32, @intCast(cx));
            if (py >= 0 and py < sh and px >= 0 and px < sw) {
                cursor_bg[cy * CURSOR_W + cx] = fb.rawPixel(@intCast(px), @intCast(py));
            } else {
                cursor_bg[cy * CURSOR_W + cx] = 0;
            }
        }
    }
}

fn restoreCursorBg() void {
    const sw = fb.fb_width;
    const sh = fb.fb_height;
    var cy: usize = 0;
    while (cy < CURSOR_H) : (cy += 1) {
        const py = cursor_y + @as(i32, @intCast(cy));
        if (py < 0 or py >= sh) continue;
        var cx: usize = 0;
        while (cx < CURSOR_W) : (cx += 1) {
            const px = cursor_x + @as(i32, @intCast(cx));
            if (px < 0 or px >= sw) continue;
            const c = cursor_bg[cy * CURSOR_W + cx];
            fb.rawPutPixel(@intCast(px), @intCast(py), @intCast((c >> 16) & 0xFF), @intCast((c >> 8) & 0xFF), @intCast(c & 0xFF));
        }
    }
}

fn drawCursorShape() void {
    const sw = fb.fb_width;
    const sh = fb.fb_height;
    var cy: usize = 0;
    while (cy < CURSOR_H) : (cy += 1) {
        const py = cursor_y + @as(i32, @intCast(cy));
        if (py < 0 or py >= sh) continue;
        var cx: usize = 0;
        while (cx < CURSOR_W) : (cx += 1) {
            const px = cursor_x + @as(i32, @intCast(cx));
            if (px < 0 or px >= sw) continue;
            const code = CURSOR_PIXELS[cy][cx];
            if (code == 1) {
                fb.rawPutPixel(@intCast(px), @intCast(py), 0, 0, 0);
            } else if (code == 2) {
                fb.rawPutPixel(@intCast(px), @intCast(py), 255, 255, 255);
            }
        }
    }
}

fn restoreCursor() void {
    if (!cursor_drawn) return;
    restoreCursorBg();
    cursor_drawn = false;
}

fn drawCursor() void {
    if (cursor_drawn) restoreCursorBg();
    cursor_x = mouse.mx;
    cursor_y = mouse.my;
    saveCursorBg(cursor_x, cursor_y);
    drawCursorShape();
    cursor_drawn = true;
    fb.present();
}

// ----- Drawing Helpers -----

fn fmtDec(val: u64, buf: []u8) []const u8 {
    if (val == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var i: usize = buf.len;
    var v = val;
    while (v > 0 and i > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
    return buf[i..];
}

fn drawPaneText(win: *const Window, x: u32, y: u32, value: []const u8, fr: u8, fg: u8, blue: u8, br: u8, bg: u8, bb: u8) void {
    const right: u32 = @intCast(win.x + win.w - BORDER);
    const bottom: u32 = @intCast(win.y + win.h - BORDER);
    if (x >= right or y + 16 > bottom) return;
    fb.drawString(x, y, value[0..@min(value.len, (right - x) / 8)], fr, fg, blue, br, bg, bb);
}

fn editorBounds(w: *const Window) @import("gui_widgets.zig").Rect {
    return .{ .x = w.x + BORDER, .y = w.y + TITLE_H, .w = w.w - 2 * BORDER, .h = w.h - TITLE_H - BORDER };
}

fn browserBounds(win: *const Window) browser_view.Bounds {
    return .{
        .x = win.x + BORDER,
        .y = win.y + TITLE_H,
        .w = win.w - 2 * BORDER,
        .h = win.h - TITLE_H - BORDER,
        .focused = win.focused,
    };
}

fn drawWindowBody(win: *Window) void {
    const body_y = win.y + TITLE_H;
    const body_h = win.h - TITLE_H - BORDER;
    const body_color: u32 = 0x1A201E;
    fb.fillRect(@intCast(win.x + BORDER), @intCast(body_y), @intCast(win.w - 2 * BORDER), @intCast(body_h), @intCast((body_color >> 16) & 0xFF), @intCast((body_color >> 8) & 0xFF), @intCast(body_color & 0xFF));

    const tx = win.x + 8;
    var line_y = body_y + 6;

    switch (win.content) {
        .install => installer.draw(editorBounds(win)),
        .partitions => editor.draw(editorBounds(win)),
        .dillo => browser_view.draw(browserBounds(win)),
        .clock => {
            var tbuf: [32]u8 = undefined;
            timer.formatTime(tbuf[0..9]);
            drawPaneText(win, @intCast(tx), @intCast(line_y), tbuf[0..8], 240, 240, 240, 26, 32, 30);
            line_y += 22;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Uptime: ", 170, 170, 170, 26, 32, 30);
            const up = fmtDec(timer.ticks / 100, tbuf[0..]);
            drawPaneText(win, @intCast(tx + 64), @intCast(line_y), up, 140, 220, 140, 26, 32, 30);
            drawPaneText(win, @intCast(tx + 64 + @as(i32, @intCast(up.len)) * 8), @intCast(line_y), " sec", 120, 120, 120, 26, 32, 30);
            line_y += 22;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Timer: 100 Hz LAPIC", 150, 180, 200, 26, 32, 30);
        },
        .system => {
            var tbuf: [32]u8 = undefined;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Pages Free: ", 180, 180, 180, 26, 32, 30);
            const free = fmtDec(pmm.free_pages, tbuf[0..]);
            drawPaneText(win, @intCast(tx + 96), @intCast(line_y), free, 120, 220, 120, 26, 32, 30);
            line_y += 20;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Total Pages:", 180, 180, 180, 26, 32, 30);
            const total = fmtDec(pmm.total_pages, tbuf[0..]);
            drawPaneText(win, @intCast(tx + 96), @intCast(line_y), total, 140, 180, 240, 26, 32, 30);
            line_y += 20;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Resolution: ", 180, 180, 180, 26, 32, 30);
            const rw = fmtDec(fb.fb_width, tbuf[0..]);
            drawPaneText(win, @intCast(tx + 96), @intCast(line_y), rw, 220, 220, 120, 26, 32, 30);
            line_y += 20;
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Mouse: (", 180, 180, 180, 26, 32, 30);
            const mxv = fmtDec(@as(u64, @intCast(mouse.mx)), tbuf[0..]);
            var ybuf: [32]u8 = undefined;
            const myv = fmtDec(@as(u64, @intCast(mouse.my)), &ybuf);
            var xpos = tx + 64;
            drawPaneText(win, @intCast(xpos), @intCast(line_y), mxv, 220, 220, 120, 26, 32, 30);
            xpos += @as(i32, @intCast(mxv.len)) * 8;
            drawPaneText(win, @intCast(xpos), @intCast(line_y), ",", 180, 180, 180, 26, 32, 30);
            xpos += 8;
            drawPaneText(win, @intCast(xpos), @intCast(line_y), myv, 220, 220, 120, 26, 32, 30);
            xpos += @as(i32, @intCast(myv.len)) * 8;
            drawPaneText(win, @intCast(xpos), @intCast(line_y), ")", 180, 180, 180, 26, 32, 30);
        },
        .terminal => {
            fb.fillRect(@intCast(win.x + BORDER), @intCast(body_y), @intCast(win.w - 2 * BORDER), @intCast(body_h), 12, 14, 18);
            const cur_tty = tty_mod.get(win.tty_id);

            const vis_cols = @min(cur_tty.cols, @as(usize, @intCast(@divTrunc(win.w - 8 - BORDER, 8))));
            const vis_rows = @min(cur_tty.rows, @as(usize, @intCast(@divTrunc(body_h - 8, 16))));

            const row_start = (cur_tty.cursor_row + 1) -| vis_rows;
            const col_start = @min(cur_tty.cursor_col, cur_tty.cols - 1) + 1 -| vis_cols;

            const vga_colors = [_]u32{
                0x000000, 0x0000AA, 0x00AA00, 0x00AAAA,
                0xAA0000, 0xAA00AA, 0xAA5500, 0xAAAAAA,
                0x555555, 0x5555FF, 0x55FF55, 0x55FFFF,
                0xFF5555, 0xFF55FF, 0xFFFF55, 0xFFFFFF,
            };

            var r: usize = 0;
            while (r < vis_rows) : (r += 1) {
                const py = body_y + 4 + @as(i32, @intCast(r * 16));
                var c: usize = 0;
                while (c < vis_cols) : (c += 1) {
                    const entry = cur_tty.buffer[row_start + r][col_start + c];
                    const ch: u8 = @intCast(entry & 0xFF);
                    const fg_idx: usize = @intCast((entry >> 8) & 0x0F);
                    const bg_idx: usize = @intCast((entry >> 12) & 0x0F);
                    const px = tx + @as(i32, @intCast(c * 8));

                    const palette = root.vga.gfx_mod.palette;
                    if (ch == palette.rgb_cell) {
                        const rgb = palette.split(palette.rgb332(@intCast(fg_idx), @intCast(bg_idx)));
                        fb.fillRect(@intCast(px), @intCast(py), 8, 16, rgb.r, rgb.g, rgb.b);
                        continue;
                    }

                    const fg_col = vga_colors[fg_idx];
                    const bg_col = if (bg_idx == 0) 0x0C0E12 else vga_colors[bg_idx];

                    fb.drawGlyph(@intCast(px), @intCast(py), if (ch == 0) ' ' else ch, @intCast((fg_col >> 16) & 0xFF), @intCast((fg_col >> 8) & 0xFF), @intCast(fg_col & 0xFF), @intCast((bg_col >> 16) & 0xFF), @intCast((bg_col >> 8) & 0xFF), @intCast(bg_col & 0xFF));
                }
            }

            // Draw cursor in TTY terminal
            if (win.focused and cur_tty.cursor_row < row_start + vis_rows and cur_tty.cursor_col < col_start + vis_cols) {
                const cpx = tx + @as(i32, @intCast((cur_tty.cursor_col - col_start) * 8));
                const cpy = body_y + 4 + @as(i32, @intCast((cur_tty.cursor_row - row_start) * 16));
                drawPaneText(win, @intCast(cpx), @intCast(cpy), "_", 240, 240, 240, 12, 14, 18);
            }
        },
        .calculator => {
            fb.fillRect(@intCast(win.x + 8), @intCast(body_y + 6), @intCast(win.w - 16), 24, 10, 12, 16);
            fb.drawRectBorder(@intCast(win.x + 8), @intCast(body_y + 6), @intCast(win.w - 16), 24, 1, 60, 80, 120);
            if (calc_len > 0) {
                drawPaneText(win, @intCast(win.x + 14), @intCast(body_y + 10), calc_display[0..calc_len], 240, 240, 140, 10, 12, 16);
            } else {
                drawPaneText(win, @intCast(win.x + 14), @intCast(body_y + 10), "0", 180, 180, 180, 10, 12, 16);
            }

            const btn_labels = [_][]const u8{
                "7", "8", "9", "/",
                "4", "5", "6", "*",
                "1", "2", "3", "-",
                "C", "0", "=", "+",
            };

            var row: usize = 0;
            while (row < 4) : (row += 1) {
                var col: usize = 0;
                while (col < 4) : (col += 1) {
                    const bx = win.x + 10 + @as(i32, @intCast(col * 38));
                    const by = body_y + 36 + @as(i32, @intCast(row * 28));
                    fb.fillRect(@intCast(bx), @intCast(by), 32, 22, 40, 48, 62);
                    fb.drawRectBorder(@intCast(bx), @intCast(by), 32, 22, 1, 70, 85, 110);
                    const idx = row * 4 + col;
                    drawPaneText(win, @intCast(bx + 12), @intCast(by + 3), btn_labels[idx], 240, 240, 240, 40, 48, 62);
                }
            }
        },
        .notepad => {
            fb.fillRect(@intCast(win.x + BORDER), @intCast(body_y), @intCast(win.w - 2 * BORDER), @intCast(body_h), 18, 22, 28);
            var i: usize = 0;
            while (i <= note_cur_line and i < NOTE_MAX_LINES) : (i += 1) {
                const ny = body_y + 6 + @as(i32, @intCast(i * 18));
                if (note_lens[i] > 0) {
                    drawPaneText(win, @intCast(tx), @intCast(ny), note_lines[i][0..note_lens[i]], 230, 230, 230, 18, 22, 28);
                }
                if (i == note_cur_line and win.focused) {
                    drawPaneText(win, @intCast(tx + @as(i32, @intCast(note_lens[i])) * 8), @intCast(ny), "|", 140, 200, 255, 18, 22, 28);
                }
            }
        },
        .launcher => {
            drawPaneText(win, @intCast(tx), @intCast(line_y), "Run with exec from a terminal", 120, 200, 255, 26, 32, 30);
            line_y += 20;

            const progs = [_][]const u8{
                "/mnt/disk/hello.exe",
                "/mnt/disk/hello_linux",
                "/mnt/disk/busybox",
            };
            for (progs) |p| {
                drawPaneText(win, @intCast(tx), @intCast(line_y), p, 200, 200, 200, 26, 32, 30);
                line_y += 18;
            }
        },
        .about => {
            const shortcuts = [_][]const u8{
                "F1-F4  Switch workspace",
                "F5     Next pane",
                "F6     Zoom or restore",
                "F7     Close pane",
                "F8     Applications",
                "F9     Open terminal",
                "F10    Move to next workspace",
                "Esc    Return to shell",
            };
            for (shortcuts) |line| {
                drawPaneText(win, @intCast(tx), @intCast(line_y), line, 225, 231, 222, 26, 32, 30);
                line_y += 18;
            }
        },
    }
}

const background: u32 = 0x151918;
const panel: u32 = 0x202725;
const ink: u32 = 0xE1E7DE;
const muted: u32 = 0xA0ADA3;
const accent: u32 = 0xDDB574;
const border: u32 = 0x4B5D53;

fn rgbR(rgb: u32) u8 {
    return @truncate(rgb >> 16);
}
fn rgbG(rgb: u32) u8 {
    return @truncate(rgb >> 8);
}
fn rgbB(rgb: u32) u8 {
    return @truncate(rgb);
}

fn fill(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    fb.fillRect(@intCast(x), @intCast(y), @intCast(w), @intCast(h), rgbR(color), rgbG(color), rgbB(color));
}

fn label(x: i32, y: i32, value: []const u8, fg: u32, bg: u32) void {
    fb.drawString(@intCast(x), @intCast(y), value, rgbR(fg), rgbG(fg), rgbB(fg), rgbR(bg), rgbG(bg), rgbB(bg));
}

fn drawWindow(win: *Window) void {
    const frame = if (win.focused) accent else border;
    const title_bg: u32 = if (win.focused) 0x393124 else panel;
    fill(win.x, win.y, win.w, win.h, frame);
    fill(win.x + BORDER, win.y + BORDER, win.w - 2 * BORDER, TITLE_H - BORDER, title_bg);
    const title_chars: usize = @intCast(@divTrunc(win.w - 66, 8));
    label(win.x + 10, win.y + 4, win.title[0..@min(win.title.len, title_chars)], if (win.focused) accent else ink, title_bg);
    label(win.x + win.w - 44, win.y + 4, if (activeWorkspace().zoom) "-" else "+", muted, title_bg);
    label(win.x + win.w - 20, win.y + 4, "x", muted, title_bg);
    drawWindowBody(win);
}

fn menuTop() i32 {
    return barY() - @as(i32, @intCast(menu_items.len)) * MENU_ITEM_H - 12;
}

fn menuLeft() i32 {
    return @min(START_BTN_X, @as(i32, @intCast(fb.fb_width)) - MENU_W - GAP);
}

fn drawStartMenu() void {
    if (!start_menu_open) return;
    const y = menuTop();
    const height = barY() - y - 4;
    const x = menuLeft();
    fill(x, y, MENU_W, height, border);
    fill(x + 1, y + 1, MENU_W - 2, height - 2, panel);
    for (menu_items, 0..) |item, i| {
        const item_y = y + 4 + @as(i32, @intCast(i)) * MENU_ITEM_H;
        const hovered = mouse.mx >= x and mouse.mx < x + MENU_W and mouse.my >= item_y and mouse.my < item_y + MENU_ITEM_H;
        const bg = if (hovered) 0x39433D else panel;
        fill(x + 1, item_y, MENU_W - 2, MENU_ITEM_H, bg);
        label(x + 10, item_y + 2, item.label, ink, bg);
    }
}

fn barY() i32 {
    return @as(i32, @intCast(fb.fb_height)) - TASKBAR_H;
}

const WORKSPACE_X: i32 = 12;
const WORKSPACE_W: i32 = 36;
const START_BTN_X: i32 = WORKSPACE_X + WORKSPACE_W * WORKSPACE_COUNT + 12;
const START_BTN_W: i32 = 72;

fn drawTaskbar() void {
    const y = barY();
    const width: i32 = @intCast(fb.fb_width);
    fill(0, y, width, TASKBAR_H, panel);
    fill(0, y, width, 1, border);

    for (workspaces, 0..) |_, i| {
        const x = WORKSPACE_X + @as(i32, @intCast(i)) * WORKSPACE_W;
        var occupied = false;
        for (&windows) |*win| {
            if (win.open and win.workspace == i) {
                occupied = true;
                break;
            }
        }
        const bg = if (workspace == i) accent else panel;
        const fg = if (workspace == i) background else ink;
        fill(x, y + 5, WORKSPACE_W - 4, TASKBAR_H - 10, bg);
        const caption = [2]u8{ '1' + @as(u8, @intCast(i)), if (occupied) '.' else ' ' };
        label(x + 8, y + 8, &caption, fg, bg);
    }
    const apps_bg = if (start_menu_open) accent else panel;
    label(START_BTN_X + 4, y + 8, "F8 Apps", if (start_menu_open) background else accent, apps_bg);

    const hint_x = START_BTN_X + START_BTN_W + 8;
    const hints = status_message orelse "F5 Focus  F6 Zoom  F7 Close  F9 Terminal  F10 Move";
    const available = @max(0, @divTrunc(width - hint_x - 88, 8));
    label(hint_x, y + 8, hints[0..@min(hints.len, @as(usize, @intCast(available)))], muted, panel);

    var clock: [9]u8 = undefined;
    timer.formatTime(&clock);
    label(width - 76, y + 8, clock[0..8], ink, panel);
    drawStartMenu();
}

fn redrawAll() void {
    restoreCursor();
    arrangePanes();
    fill(0, 0, @intCast(fb.fb_width), @intCast(fb.fb_height), background);
    for (&windows) |*win| {
        if (win.visible) drawWindow(win);
    }
    if (activeWorkspace().focus == null) {
        const height = @divTrunc(barY(), 2);
        label(@divTrunc(@as(i32, @intCast(fb.fb_width)) - 240, 2), height, "F9 Terminal  /  F8 Apps", muted, background);
    }
    drawTaskbar();
    fb.flush();
    drawCursor();
}

fn redrawWindowOnly(win: *Window) void {
    restoreCursor();
    drawWindow(win);
    drawStartMenu();
    fb.flush();
    drawCursor();
}

fn handlePaneKey(fwin: *Window, k: u8) void {
    if (fwin.content == .terminal) {
        const cur_tty = tty_mod.get(fwin.tty_id);
        cur_tty.view_cols = @min(cur_tty.cols, @as(usize, @intCast(@divTrunc(fwin.w - 8 - BORDER, 8))));
        if (k == '\n' or k == '\r') restoreCursor();
        if (cur_tty.handleKey(k)) {
            if (k == '\n' or k == '\r') redrawAll() else redrawWindowOnly(fwin);
        }
    } else if (fwin.content == .install) {
        restoreCursor();
        installer.key(editorBounds(fwin), k);
        redrawWindowOnly(fwin);
    } else if (fwin.content == .partitions) {
        if (fwin.w < 574 or fwin.h < 405) return;
        editor.key(k);
        redrawWindowOnly(fwin);
    } else if (fwin.content == .dillo) {
        restoreCursor();
        _ = browser_view.handleKey(browserBounds(fwin), k);
        redrawWindowOnly(fwin);
    } else if (fwin.content == .notepad) {
        if (k == '\n' or k == '\r') {
            if (note_cur_line < NOTE_MAX_LINES - 1) {
                note_cur_line += 1;
                redrawWindowOnly(fwin);
            }
        } else if (k == 0x08) {
            if (note_lens[note_cur_line] > 0) {
                note_lens[note_cur_line] -= 1;
                redrawWindowOnly(fwin);
            } else if (note_cur_line > 0) {
                note_cur_line -= 1;
                redrawWindowOnly(fwin);
            }
        } else if (k >= 0x20 and k < 0x7F and note_lens[note_cur_line] < NOTE_LINE_LEN - 1) {
            note_lines[note_cur_line][note_lens[note_cur_line]] = k;
            note_lens[note_cur_line] += 1;
            redrawWindowOnly(fwin);
        }
    }
}

fn clickPane(w: *Window, px: i32, py: i32) void {
    if (w.content == .install) return installer.click(editorBounds(w), px, py);
    if (w.content == .partitions) return editor.click(editorBounds(w), px, py);
    if (w.content == .dillo) {
        restoreCursor();
        browser_view.click(browserBounds(w), px, py);
    } else if (w.content == .calculator) {
        const body_y = w.y + TITLE_H;
        var row: usize = 0;
        while (row < 4) : (row += 1) {
            var col: usize = 0;
            while (col < 4) : (col += 1) {
                const bx = w.x + 10 + @as(i32, @intCast(col * 38));
                const by = body_y + 36 + @as(i32, @intCast(row * 28));
                if (px >= bx and px < bx + 32 and py >= by and py < by + 22) {
                    const bidx = row * 4 + col;
                    handleCalcClick(bidx);
                }
            }
        }
    }
}

fn toggleZoom() void {
    const state = activeWorkspace();
    if (state.focus != null) state.zoom = !state.zoom;
}

fn handleShortcut(key: u8) bool {
    status_message = null;
    switch (key) {
        kb.KEY_F1...kb.KEY_F4 => switchWorkspace(key - kb.KEY_F1),
        kb.KEY_F5 => cycleFocus(),
        kb.KEY_F6 => toggleZoom(),
        kb.KEY_F7 => if (activeWorkspace().focus) |index| closePane(index),
        kb.KEY_F8 => start_menu_open = !start_menu_open,
        kb.KEY_F9 => {
            start_menu_open = false;
            openOrCreateWindow(.terminal);
        },
        kb.KEY_F10 => movePane(),
        else => return false,
    }
    redrawAll();
    return true;
}

fn handleClick(px: i32, py: i32) void {
    status_message = null;
    if (activeWorkspace().focus) |i| {
        const w = &windows[i];
        if (w.content == .install and installer.modal()) {
            restoreCursor();
            installer.click(editorBounds(w), px, py);
            redrawWindowOnly(w);
            return;
        }
        if (w.content == .partitions and editor.inDialog()) {
            editor.click(editorBounds(w), px, py);
            redrawWindowOnly(w);
            return;
        }
    }
    if (py >= barY()) {
        if (px >= WORKSPACE_X and px < WORKSPACE_X + WORKSPACE_W * WORKSPACE_COUNT) {
            switchWorkspace(@intCast(@divTrunc(px - WORKSPACE_X, WORKSPACE_W)));
        } else if (px >= START_BTN_X and px < START_BTN_X + START_BTN_W) {
            start_menu_open = !start_menu_open;
        }
        redrawAll();
        return;
    }
    if (start_menu_open) {
        start_menu_open = false;
        const first_y = menuTop() + 4;
        if (px >= menuLeft() and px < menuLeft() + MENU_W and py >= first_y) {
            const index: usize = @intCast(@divTrunc(py - first_y, MENU_ITEM_H));
            if (index < menu_items.len) openOrCreateWindow(menu_items[index].content);
        }
        redrawAll();
        return;
    }

    if (paneAt(px, py)) |index| {
        const w = &windows[index];
        focusPane(index);
        if (py < w.y + TITLE_H) {
            if (px >= w.x + w.w - 28) {
                closePane(index);
            } else if (px >= w.x + w.w - 52) {
                toggleZoom();
            }
        } else {
            clickPane(w, px, py);
        }
        redrawAll();
    }
}

fn initializeWorkspace() void {
    if (initialized) return;
    initialized = true;
    tty_mod.init();

    openOrCreateWindow(.terminal);
    openOrCreateWindow(.system);
    cycleFocus();
    switchWorkspace(1);
    openOrCreateWindow(.dillo);
    switchWorkspace(2);
    openOrCreateWindow(.notepad);
    switchWorkspace(0);
}

pub fn openInstaller(already_open: bool) void {
    initializeWorkspace();
    openOrCreateWindow(.install);
    activeWorkspace().zoom = true;
    if (!already_open) run();
}

pub fn runEditor() void {
    if (fb.active and fb.fb_width >= 320 and fb.fb_height >= 240) {
        initializeWorkspace();
        openOrCreateWindow(.partitions);
        activeWorkspace().zoom = true;
    }
    run();
}

pub fn run() void {
    if (!fb.active or fb.fb_width < 320 or fb.fb_height < 240) {
        vga.write("  GUI requires a framebuffer of at least 320x240.\n");
        return;
    }

    initializeWorkspace();
    start_menu_open = false;
    status_message = null;
    var prev_left = mouse.left_button;
    var prev_wheel = mouse.wheel;
    const old_mouse_debug = mouse.debug_log;
    mouse.debug_log = false;
    defer mouse.debug_log = old_mouse_debug;

    redrawAll();
    var next_clock_tick = timer.tickCount() + 100;
    while (true) {
        mouse.poll();
        const wheel = mouse.wheel;
        if (wheel != prev_wheel) {
            if (paneAt(mouse.mx, mouse.my)) |index| {
                const win = &windows[index];
                if (!start_menu_open and win.content == .partitions) {
                    editor.wheel(editorBounds(win), mouse.my, std.math.clamp(prev_wheel -% wheel, -32, 32));
                    redrawWindowOnly(win);
                }
                if (!start_menu_open and win.content == .dillo and
                    browser_view.scroll(browserBounds(win), std.math.clamp(prev_wheel -% wheel, -32, 32) * 3))
                    redrawWindowOnly(win);
            }
            prev_wheel = wheel;
        }
        if (kb.pollKey()) |key| {
            if (!start_menu_open) if (activeWorkspace().focus) |i| {
                if ((windows[i].content == .install and (installer.modal() or (key == 27 and installer.reviewing()))) or (windows[i].content == .partitions and editor.inDialog())) {
                    handlePaneKey(&windows[i], key);
                    continue;
                }
            };
            if (key == 0x1B) {
                if (!start_menu_open) {
                    if (activeWorkspace().focus) |index| {
                        if (windows[index].content == .dillo and browser_view.cancelAddress()) {
                            redrawWindowOnly(&windows[index]);
                            continue;
                        }
                    }
                    break;
                }
                start_menu_open = false;
                redrawAll();
            } else if (!handleShortcut(key)) {
                if (start_menu_open) {
                    for (menu_items) |item| {
                        if (std.ascii.toLower(key) != item.key) continue;
                        start_menu_open = false;
                        openOrCreateWindow(item.content);
                        redrawAll();
                        break;
                    }
                } else if (activeWorkspace().focus) |index| {
                    handlePaneKey(&windows[index], key);
                }
            }
        }

        if (mouse.mx != cursor_x or mouse.my != cursor_y) {
            restoreCursor();
            if (start_menu_open) {
                drawStartMenu();
                fb.flush();
            }
            drawCursor();
        }
        if (mouse.left_button and !prev_left) handleClick(mouse.mx, mouse.my);
        prev_left = mouse.left_button;

        const now = timer.tickCount();
        if (now >= next_clock_tick) {
            next_clock_tick = now + 100;
            restoreCursor();
            for (&windows) |*win| {
                if (win.visible and win.content == .clock) drawWindow(win);
            }
            drawTaskbar();
            fb.flush();
            drawCursor();
        }

        asm volatile ("pause" ::: .{ .memory = true });
    }

    restoreCursor();
    vga.clear();
}

fn handleCalcClick(bidx: usize) void {
    const chars = "789/456*123-C0=+";
    if (bidx >= chars.len) return;
    const ch = chars[bidx];

    if (ch >= '0' and ch <= '9') {
        if (calc_new_num or calc_len == 0) {
            calc_display[0] = ch;
            calc_len = 1;
            calc_new_num = false;
        } else if (calc_len < 10) {
            calc_display[calc_len] = ch;
            calc_len += 1;
        }
    } else if (ch == 'C') {
        calc_len = 0;
        calc_val1 = 0;
        calc_op = 0;
        calc_new_num = true;
    } else if (ch == '+' or ch == '-' or ch == '*' or ch == '/') {
        calc_val1 = parseCalc();
        calc_op = ch;
        calc_new_num = true;
    } else if (ch == '=') {
        const val2 = parseCalc();
        var res: i64 = val2;
        if (calc_op == '+') res = calc_val1 + val2;
        if (calc_op == '-') res = calc_val1 - val2;
        if (calc_op == '*') res = calc_val1 * val2;
        if (calc_op == '/' and val2 != 0) res = @divTrunc(calc_val1, val2);

        var buf: [32]u8 = undefined;
        const ures: u64 = if (res < 0) @intCast(-res) else @intCast(res);
        const sres = fmtDec(ures, buf[0..]);
        var off: usize = 0;
        if (res < 0) {
            calc_display[0] = '-';
            off = 1;
        }
        @memcpy(calc_display[off..][0..sres.len], sres);
        calc_len = off + sres.len;
        calc_new_num = true;
        calc_op = 0;
    }
}

fn parseCalc() i64 {
    if (calc_len == 0) return 0;
    var v: i64 = 0;
    for (calc_display[0..calc_len]) |c| {
        if (c >= '0' and c <= '9') {
            v = v * 10 + @as(i64, @intCast(c - '0'));
        }
    }
    return v;
}
