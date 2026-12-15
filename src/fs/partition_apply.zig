//! Synchronous, single-editor executor. Keep snapshots outside the BSP stack.
//! A failed write is never retried as a new transaction.
const std = @import("std");
const mem = std.mem;
const m = @import("partition_plan.zig");
const block = @import("blockdev.zig");
const partition = @import("partition.zig");
const fat16 = @import("fat16.zig");
const fat32 = @import("fat32.zig");
const Device = block.BlockDevice;
const Sector = m.Sector;

fn read(d: *Device, lba: u64, out: *Sector) !void {
    if (!block.readSectors(d, lba, 1, out)) return error.ReadFailed;
}
fn write(d: *Device, lba: u64, data: *const Sector) !void {
    if (!block.writeSectors(d, lba, 1, data)) return error.WriteFailed;
}
fn flush(d: *Device) !void {
    if (!block.flush(d)) return error.FlushFailed;
}
const Reader = struct {
    dev: *Device,
    hash: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    pub fn read(r: *Reader, lba: u64, out: *Sector) !void {
        if (!block.readSectors(r.dev, lba, 1, out)) return if (r.dev.timed_out) error.Timeout else error.DiskReadFailed;
        r.hash.update(mem.asBytes(&lba));
        r.hash.update(out);
    }
};

pub noinline fn inspect(d: *Device, s: *m.Snapshot) !void {
    if (partition.getPartitionFromDev(d) != null) return error.NotDisk;
    var mounts: [partition.MAX_PARTITIONS]m.Range = undefined;
    var used: usize = 0;
    for (partition.partitions[0..partition.partition_count]) |*p| {
        if (!p.online or p.parent_dev != d or !p.block_dev.retained) continue;
        mounts[used] = .{ .first = p.start_lba, .last = p.start_lba + p.sector_count - 1 };
        used += 1;
    }
    var reader: Reader = .{ .dev = d };
    try s.load(&reader, block.totalSectors(d), @intCast(d.sector_size), .{
        .boot_device = d.retained,
        .read_only = d.read_only,
        .boot_id = fat32.bootSystemId(),
        .mounted = mounts[0..used],
    });
    // create_usb.sh uses a primary MBR FAT32 partition, without the
    // installed-system GUID. Match the retained Limine config in its root.
    if (s.health == .mbr) {
        for (s.legacy) |slot| if (slot) |extent| {
            if (try liveUsb(&reader, extent)) s.locked = true;
        };
    }
    reader.hash.final(&s.fingerprint);
    s.registration = d.registration;
}

fn u16le(b: *const Sector, pos: usize) u16 {
    return mem.readInt(u16, b[pos..][0..2], .little);
}
fn u32le(b: *const Sector, pos: usize) u32 {
    return mem.readInt(u32, b[pos..][0..4], .little);
}

fn liveUsb(reader: *Reader, extent: m.Range) !bool {
    var buf: Sector = undefined;
    try reader.read(extent.first, &buf);
    if (u16le(&buf, 510) != 0xaa55 or u16le(&buf, 11) != 512 or u16le(&buf, 22) != 0 or
        u16le(&buf, 17) != 0 or buf[13] == 0 or buf[13] > 128 or buf[16] == 0) return false;
    const spc: u64 = buf[13];
    const data = u16le(&buf, 14) + @as(u64, buf[16]) * u32le(&buf, 36);
    const root: u64 = u32le(&buf, 44);
    const length = extent.last - extent.first + 1;
    if (root < 2 or data + (root - 1) * spc > length) return false;
    for (0..spc) |i| {
        try reader.read(extent.first + data + (root - 2) * spc + i, &buf);
        for (0..16) |j| {
            const e = buf[j * 32 ..][0..32];
            if (e[0] == 0) return false;
            if (e[11] & 0x18 != 0 or !mem.eql(u8, e[0..6], "LIMINE") or !mem.eql(u8, e[8..11], "CON")) continue;
            const cluster = (@as(u64, mem.readInt(u16, e[20..22], .little)) << 16) | mem.readInt(u16, e[26..28], .little);
            if (cluster < 2 or data + (cluster - 2) * spc >= length) continue;
            for (@import("../kernel/boot_modules.zig").list()) |mod| {
                if (!mem.eql(u8, mod.name, "limine.conf") or mod.bytes.len != mem.readInt(u32, e[28..32], .little)) continue;
                var first: Sector = undefined;
                try reader.read(extent.first + data + (cluster - 2) * spc, &first);
                const n = @min(first.len, mod.bytes.len);
                if (n != 0 and mem.eql(u8, first[0..n], mod.bytes[0..n])) return true;
            }
        }
    }
    return false;
}

const LabelMode = enum { check, update, verify };
/// Locate the root volume entry without mounting the volume. Refuse an
/// occupied first FAT32 cluster rather than guessing the next cluster.
noinline fn volumeLabel(dev: *Device, part: m.Part, mode: LabelMode) !void {
    var boot: Sector = undefined;
    try read(dev, 0, &boot);
    const wide = part.fs == .fat32;
    const offset: usize = if (wide) 71 else 43;
    const reserved = u16le(&boot, 14);
    const fat: u64 = if (wide) u32le(&boot, 36) else u16le(&boot, 22);
    const data = reserved + fat * boot[16];
    const size: u64 = if (u16le(&boot, 19) != 0) u16le(&boot, 19) else u32le(&boot, 32);
    if (size > block.totalSectors(dev) or reserved == 0 or fat == 0 or boot[16] == 0 or boot[16] > 2 or boot[13] == 0 or u16le(&boot, 510) != 0xaa55) return error.BadVolume;
    const root_cluster: u64 = if (wide) u32le(&boot, 44) else 2;
    if (root_cluster < 2) return error.BadVolume;
    const root = data + (root_cluster - 2) * boot[13];
    const length: u64 = if (wide) boot[13] else u16le(&boot, 17) / 16;
    if (length == 0 or root + length > size) return error.BadRoot;
    const backup = if (wide) u16le(&boot, 50) else 0;
    const has_backup = backup != 0 and backup != 0xffff;
    var copy: Sector = undefined;
    if (has_backup) {
        if (backup >= reserved or backup == u16le(&boot, 48)) return error.BadBackup;
        try read(dev, backup, &copy);
        if (!mem.eql(u8, copy[11..71], boot[11..71]) or u16le(&copy, 510) != 0xaa55) return error.BadBackup;
    }
    var dir: Sector = undefined;
    for (0..length) |i| {
        try read(dev, root + i, &dir);
        for (0..16) |j| {
            const entry = dir[j * 32 ..][0..32];
            if (entry[0] != 0 and (entry[0] == 0xe5 or entry[11] != 8)) continue;
            // Do not expose stale directory entries in the following sector
            // when replacing the last end marker of this sector.
            if (entry[0] == 0 and j == 15 and (i + 1 < length or wide)) return error.NoSafeLabelSlot;
            switch (mode) {
                .check => return,
                .verify => {
                    if (entry[11] != 8 or !mem.eql(u8, entry[0..11], &part.label) or
                        !mem.eql(u8, boot[offset..][0..11], &part.label) or
                        (has_backup and !mem.eql(u8, copy[71..82], &part.label))) return error.LabelMismatch;
                    return;
                },
                .update => {
                    if (entry[0] == 0) {
                        @memset(entry, 0);
                        entry[11] = 8;
                        if (j < 15) dir[(j + 1) * 32] = 0;
                    }
                    entry[0..11].* = part.label;
                    try write(dev, root + i, &dir);
                    if (has_backup) {
                        copy[71..82].* = part.label;
                        try write(dev, backup, &copy);
                    }
                    boot[offset..][0..11].* = part.label;
                    try write(dev, 0, &boot);
                    return;
                },
            }
        }
    }
    return error.NoSafeLabelSlot;
}

fn sameTable(a: *const m.Table, b: *const m.Table) bool {
    return mem.eql(u8, &a.disk, &b.disk) and std.meta.eql(a.usable, b.usable) and mem.eql(u8, a.bytes(), b.bytes());
}
fn array(d: *Device, t: *const m.Table, backup: bool) !void {
    const sectors = (t.count + 3) / 4;
    const base = if (backup) block.totalSectors(d) - 1 - sectors else 2;
    const raw = mem.asBytes(&t.entries);
    for (0..sectors) |i| try write(d, base + i, raw[i * 512 ..][0..512]);
}
fn pmbr(d: *Device, reset: bool) !void {
    var data: Sector = @splat(0);
    if (!reset) {
        try read(d, 0, &data);
        @memset(data[446..], 0);
    }
    const last = block.totalSectors(d) - 1;
    data[447..450].* = .{ 0, 2, 0 };
    data[450] = 0xee;
    data[451..454].* = @splat(0xff);
    mem.writeInt(u32, data[454..458], 1, .little);
    mem.writeInt(u32, data[458..462], @intCast(@min(last, 0xffffffff)), .little);
    data[510..512].* = .{ 0x55, 0xaa };
    try write(d, 0, &data);
}

var blank_buffer: [64 * 512]u8 align(16) = undefined;
fn requireBlank(d: *Device, range: m.Range) !void {
    var pos = range.first;
    while (pos <= range.last) {
        const count: usize = @min(range.last - pos + 1, blank_buffer.len / 512);
        const bytes = blank_buffer[0 .. count * 512];
        if (!block.readSectors(d, pos, count, bytes)) return error.ReadFailed;
        if (!mem.allEqual(u8, bytes, 0)) return error.PartitionNotEmpty;
        pos += count;
    }
}

const Job = struct { format: bool = false, label: bool = false };
var live: m.Snapshot = undefined;
pub const Report = struct {
    step: []const u8 = "Preflight",
    slot: usize = 0,
    started: bool = false,
    on_format: ?*const fn () void = null,
};
pub noinline fn execute(name: []const u8, p: *m.Plan, report: *Report) !void {
    report.* = .{ .on_format = report.on_format };
    const d = block.findByName(name) orelse return error.DiskRemoved;
    if (d.registration != p.source.registration or d.registration == 0) return error.DiskChanged;
    apply(d, p, report) catch |e| {
        if (d.timed_out) return error.Timeout;
        return e;
    };
}

noinline fn apply(d: *Device, p: *m.Plan, r: *Report) !void {
    try inspect(d, &live);
    const old = p.source;
    if (live.locked or old.locked) return error.ProtectedDisk;
    if (live.health != old.health or live.sectors != old.sectors or !mem.eql(u8, &live.fingerprint, &old.fingerprint)) return error.DiskChanged;
    if (live.nmounts != old.nmounts or
        !mem.eql(u8, mem.sliceAsBytes(live.mounts[0..live.nmounts]), mem.sliceAsBytes(old.mounts[0..old.nmounts]))) return error.MountsChanged;
    try p.validate();
    const phases = try p.metadataPhases();
    const t = &p.preview;
    // Only the final surviving extent may be formatted. Never execute a
    // stale job against the replacement of a deleted partition.
    var jobs: [128]Job = @splat(.{});
    const split = p.queue[p.len - 1] == .system_root;
    for (p.queue[0..p.len], 0..) |op, index| {
        if (op == .system_root) {
            if (index + 1 != p.len) return error.InvalidEsp;
            continue;
        }
        var key = switch (op) {
            .format => op.format.key,
            .install_esp => op.install_esp,
            .free_esp => op.free_esp,
            .dedicated_esp => op.dedicated_esp,
            .label => op.label.key,
            else => continue,
        };
        if (split and index + 2 == p.len) {
            // The full original range is still checked for blankness below.
            for (&t.parts) |slot| if (slot) |part| {
                if (mem.eql(u8, &part.key.guid, &key.guid)) key = part.key;
            };
        }
        const i = t.find(key) catch {
            if (split) return error.StaleTarget;
            continue;
        };
        if (op == .format or op == .install_esp or op == .free_esp or op == .dedicated_esp) jobs[i] = .{ .format = true } else jobs[i].label = true;
    }
    for (jobs, 0..) |job, i| {
        if (!job.format and !job.label) continue;
        r.slot = i + 1;
        const part = t.parts[i].?;
        const range = part.key.range;
        var v = try partition.view(d, range.first, range.last - range.first + 1);
        if (partition.overlapsMount(&v.block_dev)) return error.Mounted;
        if (job.format) {
            if (part.fs == .fat16) try fat16.checkFormat(&v.block_dev) else try fat32.checkFormat(&v.block_dev);
        } else try volumeLabel(&v.block_dev, part, .check);
    }
    const expected_len: usize = if (split) 2 else 1;
    if (p.queue[0] == .free_esp and p.len != expected_len) return error.InvalidEsp;
    if (p.queue[0] == .dedicated_esp) {
        if (p.len != expected_len) return error.InvalidEsp;
        r.step = "Check empty partition";
        try requireBlank(d, p.queue[0].dedicated_esp.range);
    }
    r.slot = 0;
    const changed = old.health != .healthy or !sameTable(t, &old.tables[0]);
    const n = live.sectors;
    if (changed) {
        r.started = true;
        partition.forgetUnmounted(d);
        if (p.repairPrimaryFirst()) {
            r.step = "Restore primary";
            const good = &old.tables[1];
            try array(d, good, false);
            try write(d, 1, &good.header(n, false));
            try flush(d);
            try inspect(d, &live);
            if (!live.valid[0] or !sameTable(&live.tables[0], good)) return error.RecoveryFailed;
        }
        for (phases) |phase| {
            r.step = @tagName(phase);
            switch (phase) {
                .backup_array => try array(d, t, true),
                .backup_header => try write(d, n - 1, &t.header(n, true)),
                .flush_backup => {
                    try flush(d);
                    r.step = "Verify backup";
                    try inspect(d, &live);
                    if (!live.valid[1] or !sameTable(&live.tables[1], t)) return error.BackupMismatch;
                    if (p.queue[0] == .fresh or old.health == .damaged) {
                        r.step = "Protective MBR";
                        try pmbr(d, p.queue[0] == .fresh);
                    }
                },
                .primary_array => try array(d, t, false),
                .primary_header => try write(d, 1, &t.header(n, false)),
                .flush_primary => try flush(d),
            }
        }
        r.step = "Verify GPT";
        try inspect(d, &live);
        if (live.health != .healthy or !sameTable(t, &live.tables[0])) return error.TableMismatch;
        partition.scanDevice(d);
    }
    for (jobs, 0..) |job, i| {
        if (!job.format and !job.label) continue;
        r.slot = i + 1;
        const part = t.parts[i].?;
        const range = part.key.range;
        var v = try partition.view(d, range.first, range.last - range.first + 1);
        r.started = true;
        if (job.format) {
            r.step = "Format";
            if (r.on_format) |notify| notify();
            if (part.fs == .fat16) try fat16.format(&v.block_dev) else try fat32.format(&v.block_dev);
        }
        if (job.label) {
            r.step = "Label";
            try volumeLabel(&v.block_dev, part, .update);
            try flush(d);
            r.step = "Check label";
            try volumeLabel(&v.block_dev, part, .verify);
        }
    }
    r.step = "Final readback";
    r.slot = 0;
    try inspect(d, &live);
    if (live.health != .healthy or !sameTable(t, &live.tables[0])) return error.TableMismatch;
    for (jobs, 0..) |job, i| {
        if (!job.format and !job.label) continue;
        r.slot = i + 1;
        const actual = live.tables[0].parts[i] orelse return error.MissingPartition;
        const expected = t.parts[i].?;
        if (actual.fs != expected.fs or !mem.eql(u8, &actual.label, &expected.label)) return error.VolumeMismatch;
    }
}
