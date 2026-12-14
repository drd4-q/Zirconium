//! Install the running distribution to a whole disk or a dedicated GPT partition for x86-64 UEFI boot.
const std = @import("std");
const vga = @import("root").vga;
const blockdev = @import("../fs/blockdev.zig");
const partition = @import("../fs/partition.zig");
const fat32 = @import("../fs/fat32.zig");
const modules = @import("../kernel/boot_modules.zig");

pub fn payload(name: []const u8) ![]const u8 {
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

const model = @import("../fs/partition_plan.zig");
const executor = @import("../fs/partition_apply.zig");
pub fn loaderPath(dedicated: bool) []const u8 {
    return if (dedicated) "/EFI/ZIRCONIUM/BOOTX64.EFI" else "/EFI/BOOT/BOOTX64.EFI";
}
pub const Progress = struct {
    formatting: *const fn () void,
    copying: *const fn () void,
    verifying: *const fn () void,
};

// Contains references into its own buffers. Keep it in stable, static storage.
pub const Session = struct {
    snapshot: model.Snapshot = undefined,
    plan: model.Plan = undefined,
    menu: [16384]u8 = undefined,
    files: [7]fat32.EspFile = undefined,
    slot: ?usize = null,
    target_name: [40]u8 = undefined,
    grub: [512]u8 = undefined,
    device: [32]u8 = undefined,
    step: []const u8 = "disk check",
    report: executor.Report = .{},
    ready: bool = false,

    pub fn targetName(s: *const Session) []const u8 {
        return if (s.slot != null) std.mem.sliceTo(&s.target_name, 0) else s.name();
    }
    fn payloads(s: *const Session) []const fat32.EspFile {
        return s.files[0..if (s.slot != null) @as(usize, 7) else 6];
    }
    pub fn name(s: *const Session) []const u8 {
        return std.mem.sliceTo(&s.device, 0);
    }
    pub fn prepare(s: *Session, d: *blockdev.BlockDevice) !void {
        return s.prepareTarget(d, null);
    }
    pub noinline fn prepareTarget(s: *Session, d: *blockdev.BlockDevice, selection: ?model.Key) !void {
        s.slot = null;
        s.ready = false;
        s.report = .{};
        s.step = "disk check";
        if (!@import("../kernel/multiboot2.zig").uefi) return error.UefiRequired;
        s.device = d.name;
        var sectors: u64 = if (selection == null) try partition.plannedEspSectors(d) else 0;
        const target = s.name();
        if (!std.mem.startsWith(u8, target, "virtio-blk") and !std.mem.startsWith(u8, target, "ahci") and !std.mem.startsWith(u8, target, "nvme") and !std.mem.startsWith(u8, target, "usb-disk")) return error.UnsupportedDisk;
        try executor.inspect(d, &s.snapshot);
        if (s.snapshot.locked) return error.ProtectedDisk;
        var seed: model.Guid = undefined;
        std.mem.writeInt(u64, seed[0..8], @import("../arch/tsc.zig").read(), .little);
        std.mem.writeInt(u64, seed[8..16], d.registration, .little);
        s.plan.init(&s.snapshot, seed);
        if (selection) |key| {
            try s.plan.push(.{ .dedicated_esp = key });
            s.slot = try s.plan.preview.find(key);
            sectors = key.range.last - key.range.first + 1;
            @memset(&s.target_name, 0);
            _ = try std.fmt.bufPrint(&s.target_name, "{s}p{d}", .{ target, s.slot.? + 1 });
        } else {
            try s.plan.push(.{ .fresh = s.plan.nextGuid() });
            const first = model.esp_start_lba;
            try s.plan.push(.{ .install_esp = .{ .guid = s.plan.nextGuid(), .range = .{ .first = first, .last = first + sectors - 1 } } });
        }
        s.step = "limine.conf";
        const source = try payload("limine.conf");
        if (std.mem.indexOf(u8, source, "path: boot():/boot/kernel.bin") == null) return error.InvalidMenu;
        const guid = std.fmt.bytesToHex(if (selection) |key| key.guid else s.plan.preview.disk, .lower);
        const config = if (selection != null or fat32.bootSystemId() != null)
            try @import("update.zig").menu(&s.menu, guid, 'A', false, selection != null)
        else
            std.fmt.bufPrint(&s.menu, fat32.id_prefix ++ "{s} A\n{s}", .{ guid, source }) catch return error.TooLarge;
        s.step = "BOOTX64.EFI";
        const loader = try payload("BOOTX64.EFI");
        s.step = "kernel.bin";
        s.files = .{
            .{ .path = loaderPath(selection != null), .bytes = loader },
            .{ .path = "/limine.conf", .bytes = config },
            .{ .path = "/boot/kernel.bin", .bytes = try payload("kernel.bin") },
            .{ .path = "/bin/user_test", .bytes = &@import("user_test_bin").data },
            .{ .path = "/etc/zirconium.conf", .bytes = "first-boot\n" },
            .{ .path = "/etc/os-release", .bytes = "NAME=Zirconium\nPRETTY_NAME=\"Zirconium OS\"\nID=zirconium\n" },
            undefined,
        };
        if (selection) |key| {
            // Match the FAT serial assigned by fat32.format. Keep the entry on
            // our own volume for GRUB users who opt in to importing it.
            const serial: u32 = @truncate(sectors ^ key.range.first ^ 0x5a495243);
            const grub = try std.fmt.bufPrint(&s.grub, "menuentry 'Zirconium' {{\n    insmod part_gpt\n    insmod fat\n    search --no-floppy --fs-uuid --set=root {X:0>4}-{X:0>4}\n    chainloader /EFI/ZIRCONIUM/BOOTX64.EFI\n}}\n", .{ serial >> 16, serial & 0xffff });
            s.files[6] = .{ .path = "/EFI/ZIRCONIUM/grub.cfg", .bytes = grub };
        }
        s.step = "FAT32 capacity";
        try fat32.checkEspSpace(sectors, s.payloads());
        s.ready = true;
    }

    pub noinline fn execute(s: *Session, progress: Progress) !void {
        if (!s.ready) return error.NoPlan;
        s.ready = false;
        s.step = "disk check";
        const d = blockdev.findByName(s.name()) orelse return error.DiskChanged;
        if (d.registration != s.snapshot.registration or blockdev.totalSectors(d) != s.snapshot.sectors) return error.DiskChanged;
        if (s.slot == null) try partition.checkWriteEspGpt(d);
        s.step = "GPT";
        s.report.on_format = progress.formatting;
        executor.execute(s.name(), &s.plan, &s.report) catch |err| {
            if (s.report.slot != 0 and s.report.started) s.step = "FAT32 format";
            return err;
        };
        const range = s.plan.preview.parts[s.slot orelse 0].?.key.range;
        var esp = try partition.view(d, range.first, range.last - range.first + 1);
        progress.copying();
        fat32.populateEsp(&esp.block_dev, s.payloads(), &s.step, progress.verifying) catch |err| {
            if (d.timed_out) return error.Timeout;
            return err;
        };
    }
};

var cli: Session = .{};
fn formatting() void {
    vga.write("install: formatting FAT32\n");
}
fn copying() void {
    vga.write("install: copying and verifying files\n");
}
fn verifying() void {}

pub fn run(args: []const u8, confirm: *const fn () bool) void {
    const name = std.mem.trim(u8, args, " \t");
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null)
        return vga.write("Usage: install <disk> (UEFI only, see lsblk)\n");
    if (!@import("../kernel/multiboot2.zig").uefi) return vga.write("install: boot in UEFI mode first\n");
    const dev = blockdev.findByName(name) orelse return vga.write("install: disk not found\n");
    cli.prepare(dev) catch |err| {
        if (err == error.UnsupportedDisk) return vga.write("install: unsupported disk type\n");
        return fail(cli.step, err);
    };
    vga.write("Erase all partitions and data on ");
    vga.write(name);
    vga.write(" (");
    vga.writeDec(cli.snapshot.sectors * dev.sector_size);
    vga.write(" bytes) and install Zirconium (GPT, FAT32, UEFI). Type yes: ");
    if (!confirm()) return vga.write("install: cancelled\n");
    vga.write("install: writing GPT\n");
    cli.execute(.{ .formatting = formatting, .copying = copying, .verifying = verifying }) catch |err| {
        if (err == error.DiskChanged) return vga.write("install: disk changed\n");
        return fail(cli.step, err);
    };
    vga.write("install: SHA-256 verified for all installed files. UEFI installation complete.\n");
}
