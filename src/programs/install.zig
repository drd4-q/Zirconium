//! Install the running distribution to a whole disk for x86-64 UEFI boot.
const std = @import("std");
const vga = @import("root").vga;
const blockdev = @import("../fs/blockdev.zig");
const partition = @import("../fs/partition.zig");
const fat32 = @import("../fs/fat32.zig");
const modules = @import("../kernel/boot_modules.zig");

fn payload(name: []const u8) ![]const u8 {
    var found: ?[]const u8 = null;
    for (modules.list()) |mod| {
        if (!std.mem.eql(u8, name, mod.name)) continue;
        if (found != null) return error.DuplicateModule;
        if (mod.bytes.len == 0) return error.EmptyModule;
        found = mod.bytes;
    }
    return found orelse error.MissingModule;
}

fn fail(step: []const u8, err: anyerror) void {
    vga.write("install: ");
    vga.write(step);
    vga.write(": ");
    vga.write(switch (err) {
        error.NotDisk => "select a whole disk",
        error.Mounted => "mounted filesystem overlaps the target",
        error.ReadOnly => "disk is read-only",
        error.UnsupportedGeometry => "disk too small or unsupported geometry",
        error.NoSpace => "not enough space",
        else => @errorName(err),
    });
    vga.write("\n");
}

pub fn run(args: []const u8, confirm: *const fn () bool) void {
    const name = std.mem.trim(u8, args, " \t");
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null)
        return vga.write("Usage: install <disk> (UEFI only, see lsblk)\n");
    if (!@import("../kernel/multiboot2.zig").uefi) return vga.write("install: boot in UEFI mode first\n");
    const dev = blockdev.findByName(name) orelse return vga.write("install: disk not found\n");
    const esp_sectors = partition.plannedEspSectors(dev) catch |err| return fail("disk check", err);
    if (!std.mem.startsWith(u8, name, "virtio-blk") and !std.mem.startsWith(u8, name, "ahci") and
        !std.mem.startsWith(u8, name, "usb-disk")) return vga.write("install: unsupported disk type\n");

    const files = [_]fat32.EspFile{
        .{ .path = "/EFI/BOOT/BOOTX64.EFI", .bytes = payload("BOOTX64.EFI") catch |err| return fail("BOOTX64.EFI", err) },
        .{ .path = "/limine.conf", .bytes = payload("limine.conf") catch |err| return fail("limine.conf", err) },
        .{ .path = "/boot/kernel.bin", .bytes = payload("kernel.bin") catch |err| return fail("kernel.bin", err) },
    };
    fat32.checkEspSpace(esp_sectors, &files) catch |err| return fail("FAT32 capacity", err);
    const registration = dev.registration;
    const sectors = blockdev.totalSectors(dev);
    vga.write("Erase all partitions and data on ");
    vga.write(name);
    vga.write(" (");
    vga.writeDec(sectors * dev.sector_size);
    vga.write(" bytes) and install Zirconium (GPT, FAT32, UEFI). Type yes: ");
    if (!confirm()) return vga.write("install: cancelled\n");

    const disk = blockdev.findByName(name) orelse return vga.write("install: disk changed\n");
    if (disk.registration != registration or blockdev.totalSectors(disk) != sectors)
        return vga.write("install: disk changed\n");
    vga.write("install: writing GPT\n");
    const esp = partition.writeEspGpt(disk) catch |err| return fail("GPT", err);
    vga.write("install: formatting FAT32\n");
    fat32.format(&esp.block_dev) catch |err| return fail("FAT32 format", err);
    vga.write("install: copying and verifying files\n");
    var step: []const u8 = undefined;
    fat32.populateEsp(&esp.block_dev, &files, &step) catch |err| return fail(step, err);
    vga.write("install: SHA-256 verified for all 3 files. UEFI installation complete.\n");
}
