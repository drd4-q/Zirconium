const std = @import("std");
const root = @import("root");
const config = @import("config");
const vga = root.vga;
const gfx = vga.gfx_mod;
const smp = @import("../arch/smp.zig");
const timer = @import("../drivers/timer.zig");

const logo = [_][]const u8{
    "   +--------+   ",
    "   |ZZZZZZZZ|   ",
    "   |     ZZ |   ",
    "   |   ZZ   |   ",
    "   | ZZ     |   ",
    "   |ZZZZZZZZ|   ",
    "   +--------+   ",
};

// Source: https://ru.hello-neighbor-game.fandom.com/wiki/Файл:Neighbor_render_5.png
// Cropped and resampled for 8x16 terminal cells, one RGB332 byte per cell.
const portrait_width = 28;
const portrait_height = 16;
const portrait: *const [portrait_width * portrait_height:0]u8 = @embedFile("assets/theodore-peterson.rgb332");
const shades = " .:-=+*#%@";

pub fn run(raw_args: []const u8) void {
    const args = std.mem.trim(u8, raw_args, " \t");
    const secret = std.mem.eql(u8, args, "--secret");
    if (args.len != 0 and !secret) {
        vga.write("Usage: fastfetch [--secret]\n");
        return;
    }

    const cols = vga.getCols();
    const art_width: usize = if (secret) portrait_width else logo[0].len;
    const info_width = 34;
    const min_art_width = 16;
    const side_by_side = cols > min_art_width + info_width;
    const reserved_columns: usize = if (side_by_side) info_width + 1 else 1;
    const width = @min(art_width, @max(1, cols -| reserved_columns));
    const height = if (secret) @max(1, portrait_height * width / portrait_width) else logo.len;
    const info_rows: usize = 7;

    for (0..height) |row| {
        if (secret) {
            drawPortraitRow(row, width, height);
        } else {
            vga.setColor(.light_cyan, .black);
            vga.write(logo[row][0..width]);
        }
        vga.setColor(.light_gray, .black);
        if (side_by_side and row < info_rows) {
            vga.write("  ");
            writeInfoRow(row);
        }
        vga.putChar('\n');
    }

    if (!side_by_side) {
        for (0..info_rows) |row| {
            writeInfoRow(row);
            vga.putChar('\n');
        }
    }
    vga.setColor(.white, .black);
}

fn drawPortraitRow(row: usize, width: usize, height: usize) void {
    const pixels = portrait[(row * portrait_height / height) * portrait_width ..][0..portrait_width];
    for (0..width) |col| {
        const pixel = pixels[col * portrait_width / width];
        const fg: u8 = pixel & 0x0F;
        const bg: u8 = pixel >> 4;
        const rgb = gfx.palette.split(gfx.palette.rgb332(fg, bg));
        const luma = (@as(usize, rgb.r) * 299 + @as(usize, rgb.g) * 587 + @as(usize, rgb.b) * 114) / 1000;
        const shade = shades[luma * shades.len / 256];
        vga.setColor(@fromBackingInt(fg), @fromBackingInt(bg));
        gfx.putCharMirrored(gfx.palette.rgb_cell, shade);
    }
}

fn writeInfoRow(row: usize) void {
    var buf: [64]u8 = undefined;
    switch (row) {
        0 => vga.write(config.kernel_name ++ " " ++ config.kernel_version),
        1 => vga.write("Shell: zirconium"),
        2 => vga.write(std.fmt.bufPrint(&buf, "CPU: x86_64 ({d} online)", .{smp.cpuOnline() + 1}) catch unreachable),
        3 => {
            const total = root.pmm.total_pages;
            const pages_per_mib = (1024 * 1024) / root.pmm.PAGE_SIZE;
            vga.write(std.fmt.bufPrint(&buf, "Memory: {d} / {d} MiB", .{
                (total -| root.pmm.free_pages) / pages_per_mib,
                total / pages_per_mib,
            }) catch unreachable);
        },
        4 => {
            const seconds = timer.tickCount() / config.timer_hz;
            vga.write(std.fmt.bufPrint(&buf, "Uptime: {d}h {d:0>2}m {d:0>2}s", .{
                seconds / 3600, (seconds / 60) % 60, seconds % 60,
            }) catch unreachable);
        },
        5 => {
            if (gfx.terminal != null) {
                vga.write("Terminal: GUI");
            } else if (gfx.serialConsole()) {
                vga.write("Terminal: console + serial");
            } else {
                vga.write("Terminal: console");
            }
        },
        6 => vga.write(std.fmt.bufPrint(&buf, "Text grid: {d} columns", .{vga.getCols()}) catch unreachable),
        else => unreachable,
    }
}
