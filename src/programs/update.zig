//! Write the inactive kernel first. Switch the default only after readback.
const std = @import("std");
const root = @import("root");
const vga = root.vga;
const fat = @import("../fs/fat32.zig");
const vfs = @import("../fs/vfs.zig");
const install = @import("install.zig");
const pmm = root.pmm;

const slot_a = "/boot/kernel.bin";
const slot_b = "/boot/kernel2.bin";

fn entry(loader: []const u8, buf: []u8, name: []const u8, path: []const u8, mode: []const u8) !usize {
    const text = try std.fmt.bufPrint(buf, "\n/{s}\nprotocol: multiboot2\npath: boot():{s}\n" ++
        "module_path: boot():{s}\nmodule_string: kernel.bin\n" ++
        "module_path: boot():{s}\nmodule_string: BOOTX64.EFI\n" ++
        "module_path: boot():/limine.conf\nmodule_string: limine.conf\n{s}\n", .{ name, path, path, loader, mode });
    return text.len;
}

pub fn menu(buf: []u8, id: fat.SystemId, slot: u8, previous: bool, dedicated: bool, root_id: ?fat.SystemId) ![]const u8 {
    const loader = install.loaderPath(dedicated);
    const current = if (slot == 'A') slot_a else slot_b;
    const old = if (slot == 'A') slot_b else slot_a;
    var tag: [64]u8 = undefined;
    const marker = if (root_id) |rid| try std.fmt.bufPrint(&tag, fat.root_prefix ++ "{s}\n", .{rid}) else "";
    const header = try std.fmt.bufPrint(buf, fat.id_prefix ++ "{s} {c}\n{s}timeout: {d}\nserial: yes\nserial_baudrate: 115200\n", .{ id, slot, marker, @as(u8, if (previous) 3 else 0) });
    var n = header.len;
    n += try entry(loader, buf[n..], "Zirconium", current, "resolution: 1024x768x32");
    if (previous) n += try entry(loader, buf[n..], "Zirconium previous kernel", old, "resolution: 1024x768x32");
    n += try entry(loader, buf[n..], "Zirconium 1920x1080", current, "resolution: 1920x1080x32");
    n += try entry(loader, buf[n..], "Zirconium 800x600", current, "resolution: 800x600x32");
    n += try entry(loader, buf[n..], "Zirconium text mode", current, "textmode: yes");
    return buf[0..n];
}

fn validKernel(bytes: []const u8) bool {
    if (bytes.len < 64 or !std.mem.startsWith(u8, bytes, "\x7fELF\x02\x01") or
        std.mem.readInt(u16, bytes[18..20], .little) != 62) return false;
    const ph = std.mem.readInt(u64, bytes[32..40], .little);
    const count = std.mem.readInt(u16, bytes[56..58], .little);
    if (ph > bytes.len or count == 0 or std.mem.readInt(u16, bytes[54..56], .little) != 56 or count > (bytes.len - ph) / 56) return false;
    for (0..count) |i| {
        const hdr = bytes[ph + i * 56 ..][0..56];
        const off = std.mem.readInt(u64, hdr[8..16], .little);
        if (off > bytes.len or std.mem.readInt(u64, hdr[32..40], .little) > bytes.len - off) return false;
    }
    var pos: usize = 0;
    const limit = @min(32768, bytes.len);
    while (pos + 16 <= limit) : (pos += 8) {
        const hdr = bytes[pos..][0..16];
        const magic = std.mem.readInt(u32, hdr[0..4], .little);
        if (magic != 0xe85250d6 or std.mem.readInt(u32, hdr[4..8], .little) != 0) continue;
        const len = std.mem.readInt(u32, hdr[8..12], .little);
        if (len >= 24 and len <= limit - pos and magic +% len +% std.mem.readInt(u32, hdr[12..16], .little) == 0) return true;
    }
    return false;
}

fn apply(args: []const u8, confirm: *const fn () bool) !void {
    if (!@import("../kernel/multiboot2.zig").uefi) return error.UefiRequired;
    if (!fat.isMounted()) return error.NoInstallation;
    const id = fat.systemId() orelse return error.NoInstallation;
    var buf: [2048]u8 = undefined;
    const config = try std.fmt.bufPrint(&buf, "{s}/limine.conf", .{fat.mountPoint()});
    var root_id: ?fat.SystemId = null;
    const slot = blk: {
        const f = vfs.open(config, .{}) orelse return error.ReadMenuFailed;
        defer vfs.close(f);
        var prefix: [128]u8 = undefined;
        if (vfs.read(f, &prefix) != prefix.len) return error.InvalidMenu;
        root_id = fat.rootFromMenu(&prefix);
        break :blk prefix[fat.id_prefix.len + 33];
    };
    if (slot != 'A' and slot != 'B') return error.InvalidMenu;
    const current_path = try std.fmt.bufPrint(&buf, "{s}{s}", .{ fat.mountPoint(), if (slot == 'A') slot_a else slot_b });
    const st_old = vfs.stat(current_path) orelse return error.CurrentKernelMissing;
    if (st_old.file_type != .file or st_old.size == 0) return error.CurrentKernelMissing;
    const next: u8 = if (slot == 'A') 'B' else 'A';
    const path = std.mem.trim(u8, args, " \t");
    var allocation: ?usize = null;
    var pages: usize = 0;
    defer if (allocation) |addr| pmm.freePages(addr, pages);
    const bytes = if (path.len == 0 and fat.bootSystemId() == null)
        try install.payload("kernel.bin")
    else blk: {
        const source = if (path.len == 0) "/home/kernel.bin" else path;
        const st = vfs.stat(source) orelse return error.SupplyKernelPathOrBootNewISO;
        if (st.file_type != .file or st.size == 0 or st.size > 64 * 1024 * 1024) return error.InvalidSize;
        const f = vfs.open(source, .{}) orelse return error.OpenFailed;
        defer vfs.close(f);
        pages = (st.size + pmm.PAGE_SIZE - 1) / pmm.PAGE_SIZE;
        allocation = pmm.allocPages(pages) orelse return error.OutOfMemory;
        const data = @as([*]u8, @ptrFromInt(allocation.?))[0..st.size];
        if (vfs.read(f, data) != data.len) return error.ShortRead;
        break :blk data;
    };
    if (!validKernel(bytes)) return error.InvalidMultibootKernel;
    const next_menu = try menu(&buf, id, next, true, fat.dedicatedSystem(id), root_id);
    vga.write("Update Zirconium at ");
    vga.write(fat.mountPoint());
    vga.write(" and keep the current kernel as previous. Type yes: ");
    if (!confirm()) return vga.write("update: cancelled\n");
    const check = fat.systemId() orelse return error.DiskChanged;
    if (!std.mem.eql(u8, &id, &check)) return error.DiskChanged;
    vga.write("update: staging kernel\n");
    try fat.replaceVerified(if (next == 'A') slot_a else slot_b, bytes);
    vga.write("update: switching Limine menu\n");
    try fat.replaceVerified("/limine.conf", next_menu);
    vga.write("update: SHA-256 verified. Previous kernel available in Limine.\n");
}

pub fn run(args: []const u8, confirm: *const fn () bool) void {
    apply(args, confirm) catch |err| {
        vga.write("update: ");
        vga.write(@errorName(err));
        vga.write("\n");
    };
}
