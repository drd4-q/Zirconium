const std = @import("std");
const root = @import("root");
const port = root.serial;
const blockdev = @import("blockdev.zig");
const tsc = @import("../arch/tsc.zig");
const timer = @import("../drivers/timer.zig");

pub const MAX_PARTITIONS: usize = 8;

pub const Partition = struct {
    online: bool,
    gpt_guid: ?[16]u8 = null,
    parent_dev: *blockdev.BlockDevice,
    start_lba: u64,
    sector_count: u64,
    block_dev: blockdev.BlockDevice,
};

pub var partitions: [MAX_PARTITIONS]Partition = undefined;
pub var partition_count: usize = 0;

var sector_buf: [512]u8 align(16) = undefined;

fn readU16(buf: []const u8, off: usize) u16 {
    return @as(u16, buf[off]) | (@as(u16, buf[off + 1]) << 8);
}

fn readU32(buf: []const u8, off: usize) u32 {
    return @as(u32, buf[off]) |
        (@as(u32, buf[off + 1]) << 8) |
        (@as(u32, buf[off + 2]) << 16) |
        (@as(u32, buf[off + 3]) << 24);
}

fn readU64(buf: []const u8, off: usize) u64 {
    const lo = @as(u64, readU32(buf, off));
    const hi = @as(u64, readU32(buf, off + 4));
    return (hi << 32) | lo;
}

fn readPartSector(dev: *blockdev.BlockDevice, sector: u64, buf: []u8) bool {
    const p = getPartitionFromDev(dev) orelse return false;
    if (sector >= p.sector_count or buf.len % dev.sector_size != 0 or buf.len / dev.sector_size > p.sector_count - sector) return false;
    return p.parent_dev.readFn(p.parent_dev, p.start_lba + sector, buf);
}

fn writePartSector(dev: *blockdev.BlockDevice, sector: u64, buf: []const u8) bool {
    const p = getPartitionFromDev(dev) orelse return false;
    if (sector >= p.sector_count or buf.len % dev.sector_size != 0 or buf.len / dev.sector_size > p.sector_count - sector) return false;
    return p.parent_dev.writeFn(p.parent_dev, p.start_lba + sector, buf);
}

fn totalPartSectors(dev: *blockdev.BlockDevice) u64 {
    const p = getPartitionFromDev(dev) orelse return 0;
    return p.sector_count;
}

fn flushPartition(dev: *blockdev.BlockDevice) bool {
    const p = getPartitionFromDev(dev) orelse return false;
    return blockdev.flush(p.parent_dev);
}

pub fn getPartitionFromDev(dev: *blockdev.BlockDevice) ?*Partition {
    if (dev.readFn != readPartSector) return null;
    const part: *Partition = @fieldParentPtr("block_dev", dev);
    return if (part.online) part else null;
}

/// A bounded view for the formatters, independent of the discovery slots.
pub fn view(parent: *blockdev.BlockDevice, start: u64, count: u64) !Partition {
    const total = blockdev.totalSectors(parent);
    if (count == 0 or start >= total or count > total - start) return error.OutOfBounds;
    return .{ .online = true, .parent_dev = parent, .start_lba = start, .sector_count = count, .block_dev = .{
        .name = @splat(0),
        .sector_size = parent.sector_size,
        .max_sectors = parent.max_sectors,
        .read_only = parent.read_only,
        .readFn = readPartSector,
        .writeFn = writePartSector,
        .totalSectorsFn = totalPartSectors,
        .flushFn = flushPartition,
    } };
}

/// A mounted device blocks writes to every overlapping disk extent.
pub fn overlapsMount(dev: *blockdev.BlockDevice) bool {
    const target = getPartitionFromDev(dev);
    const disk = if (target) |p| p.parent_dev else dev;
    if (disk.retained or dev.retained) return true;
    for (partitions[0..partition_count]) |*p| {
        if (!p.online or p.parent_dev != disk or !p.block_dev.retained) continue;
        const extent = target orelse return true;
        if (extent.start_lba < p.start_lba + p.sector_count and
            p.start_lba < extent.start_lba + extent.sector_count) return true;
    }
    return false;
}

fn registerPartition(parent: *blockdev.BlockDevice, start_lba: u64, count: u64, part_num: usize, guid: ?[16]u8) void {
    const parent_sectors = parent.totalSectorsFn(parent);
    if (count == 0 or start_lba >= parent_sectors) return;
    if (count > parent_sectors - start_lba) return;
    var index = partition_count;
    for (partitions[0..partition_count], 0..) |*p, i| {
        if (!p.online) {
            if (!p.block_dev.retained) index = i;
            continue;
        }
        if (p.parent_dev == parent and p.start_lba == start_lba and p.sector_count == count) return;
    }
    if (index == MAX_PARTITIONS) return;

    const p = &partitions[index];
    p.* = view(parent, start_lba, count) catch return;
    p.gpt_guid = guid;
    const parent_name_len = std.mem.indexOfScalar(u8, &parent.name, 0) orelse parent.name.len;
    var suffix_buf: [3]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "{d}", .{part_num + 1}) catch unreachable;
    const p_len = @min(parent_name_len, p.block_dev.name.len - 4);
    @memcpy(p.block_dev.name[0..p_len], parent.name[0..p_len]);
    p.block_dev.name[p_len] = 'p';
    @memcpy(p.block_dev.name[p_len + 1 ..][0..suffix.len], suffix);
    if (!blockdev.register(&p.block_dev)) {
        p.online = false;
        return;
    }

    port.serialWrite("[PART] Registered partition ");
    port.serialWrite(p.block_dev.name[0 .. p_len + 1 + suffix.len]);
    port.serialWrite(" (LBA ");
    port.serialWriteDec(start_lba);
    port.serialWrite("..");
    port.serialWriteDec(start_lba + count);
    port.serialWrite(", ");
    port.serialWriteDec(count * 512 / (1024 * 1024));
    port.serialWrite(" MB)\n");

    if (index == partition_count) partition_count += 1;
}

/// Remove the parent's partitions from discovery and report whether a
/// filesystem still references a partition backed by this device.
pub fn disconnect(parent: *blockdev.BlockDevice) bool {
    var retained = false;
    for (partitions[0..partition_count]) |*entry| {
        if (!entry.online or entry.parent_dev != parent) continue;
        blockdev.unregister(&entry.block_dev);
        entry.online = false;
        retained = retained or entry.block_dev.retained;
    }
    return retained;
}

/// Keep retained siblings alive when the editor changes other extents.
pub fn forgetUnmounted(parent: *blockdev.BlockDevice) void {
    for (partitions[0..partition_count]) |*p| {
        if (!p.online or p.parent_dev != parent or p.block_dev.retained) continue;
        blockdev.unregister(&p.block_dev);
        p.online = false;
    }
}

pub fn scanAll() void {
    const orig_dev_count = blockdev.device_count;
    var i: usize = 0;
    while (i < orig_dev_count) : (i += 1) {
        const dev = blockdev.devices[i];
        if (getPartitionFromDev(dev) != null) continue;
        scanDevice(dev);
    }
}

pub fn scanDevice(dev: *blockdev.BlockDevice) void {
    if (dev.sector_size != sector_buf.len) return;
    // Read MBR sector 0
    if (!dev.readFn(dev, 0, &sector_buf)) {
        return;
    }

    if (sector_buf[510] != 0x55 or sector_buf[511] != 0xAA) {
        return; // No valid MBR signature
    }

    // Check for Protective MBR (indicates GPT table)
    var is_gpt = false;
    var p_idx: usize = 0;
    while (p_idx < 4) : (p_idx += 1) {
        const entry_off = 446 + p_idx * 16;
        const part_type = sector_buf[entry_off + 4];
        if (part_type == 0xEE) {
            is_gpt = true;
            break;
        }
    }

    if (is_gpt) {
        scanGpt(dev);
    } else {
        scanMbr(dev);
    }
}

fn scanMbr(dev: *blockdev.BlockDevice) void {
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const off = 446 + i * 16;
        const part_type = sector_buf[off + 4];
        const lba_start = readU32(&sector_buf, off + 8);
        const sector_count = readU32(&sector_buf, off + 12);

        if (part_type != 0 and sector_count > 0) {
            registerPartition(dev, lba_start, sector_count, i, null);
        }
    }
}

fn scanGpt(dev: *blockdev.BlockDevice) void {
    // Read GPT Header at LBA 1
    if (!dev.readFn(dev, 1, &sector_buf)) return;

    if (!std.mem.eql(u8, sector_buf[0..8], "EFI PART")) {
        return;
    }

    port.serialWrite("[GPT] Valid GPT header detected on device\n");

    const entry_lba = readU64(&sector_buf, 72);
    const num_entries = @min(readU32(&sector_buf, 80), 128);
    const entry_size = readU32(&sector_buf, 84);
    if (entry_size < 128 or entry_size > 512 or 512 % entry_size != 0) return;

    // Register our dedicated ESP first even if its slot is beyond the
    // discovery limit. The normal pass de-duplicates an identical extent.
    const boot_id = @import("fat32.zig").bootSystemId();
    const root_id = @import("fat32.zig").bootRootId();
    if (boot_id) |id| {
        if (entry_size == 128 and entry_lba == 2) {
            for (0..num_entries) |i| {
                if (i % 4 == 0 and !dev.readFn(dev, entry_lba + i / 4, &sector_buf)) return;
                const off = (i % 4) * 128;
                const guid = sector_buf[off + 16 ..][0..16].*;
                const hex = std.fmt.bytesToHex(guid, .lower);
                const is_root = if (root_id) |rid| std.mem.eql(u8, &hex, &rid) and std.mem.eql(u8, sector_buf[off..][0..16], &@import("partition_plan.zig").linux_data) else false;
                if (!is_root and (!std.mem.eql(u8, &hex, &id) or !std.mem.eql(u8, sector_buf[off..][0..16], &esp_type_guid))) continue;
                const start = readU64(&sector_buf, off + 32);
                const last = readU64(&sector_buf, off + 40);
                if (start > 0 and last >= start and last < blockdev.totalSectors(dev)) registerPartition(dev, start, last - start + 1, i, guid);
            }
        }
    }
    var cur_entry: usize = 0;
    var cur_sector = entry_lba;

    while (cur_entry < num_entries) {
        if (!dev.readFn(dev, cur_sector, &sector_buf)) break;

        const entries_per_sector = 512 / entry_size;
        var s_idx: usize = 0;
        while (s_idx < entries_per_sector and cur_entry < num_entries) : (s_idx += 1) {
            const off = s_idx * entry_size;
            // Check if GUID is non-zero
            var guid_sum: u32 = 0;
            for (sector_buf[off .. off + 16]) |b| guid_sum += b;

            const start_lba = readU64(&sector_buf, off + 32);
            const end_lba = readU64(&sector_buf, off + 40);

            if (guid_sum > 0 and start_lba > 0 and end_lba >= start_lba and end_lba < blockdev.totalSectors(dev)) {
                const count = end_lba - start_lba + 1;
                registerPartition(dev, start_lba, count, cur_entry, sector_buf[off + 16 ..][0..16].*);
            }
            cur_entry += 1;
        }
        cur_sector += 1;
    }
}

const gpt_entry_count = 128;
const gpt_entry_size = 128;
const gpt_table_sectors = gpt_entry_count * gpt_entry_size / blockdev.SECTOR_SIZE;
const gpt_header_size = 92;
const esp_start_lba = @import("partition_plan.zig").esp_start_lba;
pub const esp_type_guid = @import("partition_plan.zig").esp_type_guid;

const GptCheckError = error{ NotDisk, Mounted, ReadOnly, UnsupportedGeometry, NoPartitionSlot };

pub fn checkWriteEspGpt(dev: *blockdev.BlockDevice) GptCheckError!void {
    if (getPartitionFromDev(dev) != null) return error.NotDisk;
    if (overlapsMount(dev)) return error.Mounted;
    if (dev.read_only) return error.ReadOnly;
    if (dev.sector_size != blockdev.SECTOR_SIZE or
        blockdev.totalSectors(dev) < esp_start_lba + gpt_table_sectors + 2)
        return error.UnsupportedGeometry;

    var occupied: usize = 0;
    var replaced: usize = 0;
    for (partitions[0..partition_count]) |*part| {
        if (part.online and part.parent_dev == dev) {
            replaced += 1;
        } else if (part.online or part.block_dev.retained) {
            occupied += 1;
        }
    }
    if (occupied == partitions.len or blockdev.device_count - replaced == blockdev.devices.len)
        return error.NoPartitionSlot;
}

/// Size of the partition writeEspGpt will create, excluding both GPTs.
pub fn plannedEspSectors(dev: *blockdev.BlockDevice) GptCheckError!u64 {
    try checkWriteEspGpt(dev);
    return blockdev.totalSectors(dev) - 1 - gpt_table_sectors - esp_start_lba;
}

fn newGuid(random: std.Random) [16]u8 {
    var guid: [16]u8 = undefined;
    random.bytes(&guid);
    // GPT stores Data1, Data2 and Data3 in little endian order.
    guid[7] = (guid[7] & 0x0f) | 0x40;
    guid[8] = (guid[8] & 0x3f) | 0x80;
    return guid;
}

fn gptHeader(current: u64, other: u64, table: u64, last_usable: u64, guid: [16]u8, table_crc: u32) [blockdev.SECTOR_SIZE]u8 {
    var header: [blockdev.SECTOR_SIZE]u8 = @splat(0);
    @memcpy(header[0..8], "EFI PART");
    std.mem.writeInt(u32, header[8..12], 0x00010000, .little);
    std.mem.writeInt(u32, header[12..16], gpt_header_size, .little);
    std.mem.writeInt(u64, header[24..32], current, .little);
    std.mem.writeInt(u64, header[32..40], other, .little);
    std.mem.writeInt(u64, header[40..48], 2 + gpt_table_sectors, .little);
    std.mem.writeInt(u64, header[48..56], last_usable, .little);
    header[56..72].* = guid;
    std.mem.writeInt(u64, header[72..80], table, .little);
    std.mem.writeInt(u32, header[80..84], gpt_entry_count, .little);
    std.mem.writeInt(u32, header[84..88], gpt_entry_size, .little);
    std.mem.writeInt(u32, header[88..92], table_crc, .little);
    std.mem.writeInt(u32, header[16..20], std.hash.Crc32.hash(header[0..gpt_header_size]), .little);
    return header;
}

fn writeTable(dev: *blockdev.BlockDevice, start: u64, first: *const [blockdev.SECTOR_SIZE]u8, empty: *const [blockdev.SECTOR_SIZE]u8) bool {
    if (!blockdev.writeSectors(dev, start, 1, first)) return false;
    for (1..gpt_table_sectors) |i| {
        if (!blockdev.writeSectors(dev, start + i, 1, empty)) return false;
    }
    return true;
}

/// Replace the partition map with one ESP. Leave the partition contents alone.
pub fn writeEspGpt(dev: *blockdev.BlockDevice) (GptCheckError || error{ WriteFailed, FlushFailed, RescanFailed })!*Partition {
    try checkWriteEspGpt(dev);
    const last_lba = blockdev.totalSectors(dev) - 1;
    const backup_table = last_lba - gpt_table_sectors;
    const last_usable = backup_table - 1;

    // Use wall-clock and command timing to avoid repeated GUIDs across boots
    // and on two same-sized disks. The GUIDs are identifiers, not secrets.
    var rtc: u64 = 0;
    for ([_]u8{ 0, 2, 4, 7, 8, 9 }) |reg| rtc = (rtc << 8) | timer.readRtcRegister(reg);
    var prng = std.Random.DefaultPrng.init(tsc.read() ^ (rtc << 16) ^ dev.registration ^ last_lba);
    const random = prng.random();
    const disk_guid = newGuid(random);

    var entries: [blockdev.SECTOR_SIZE]u8 = @splat(0);
    entries[0..16].* = esp_type_guid;
    entries[16..32].* = newGuid(random);
    std.mem.writeInt(u64, entries[32..40], esp_start_lba, .little);
    std.mem.writeInt(u64, entries[40..48], last_usable, .little);
    for ("EFI System Partition", 0..) |ch, i| {
        std.mem.writeInt(u16, entries[56 + i * 2 ..][0..2], ch, .little);
    }

    const empty: [blockdev.SECTOR_SIZE]u8 = @splat(0);
    var crc = std.hash.Crc32.init();
    crc.update(&entries);
    for (1..gpt_table_sectors) |_| crc.update(&empty);
    const table_crc = crc.final();
    const primary = gptHeader(1, last_lba, 2, last_usable, disk_guid, table_crc);
    const backup = gptHeader(last_lba, 1, backup_table, last_usable, disk_guid, table_crc);

    var mbr: [blockdev.SECTOR_SIZE]u8 = @splat(0);
    mbr[447..450].* = .{ 0, 2, 0 };
    mbr[450] = 0xee;
    mbr[451..454].* = @splat(0xff);
    std.mem.writeInt(u32, mbr[454..458], 1, .little);
    std.mem.writeInt(u32, mbr[458..462], @intCast(@min(last_lba, std.math.maxInt(u32))), .little);
    mbr[510..512].* = .{ 0x55, 0xaa };

    // Remove stale devices before any write can invalidate their extents.
    _ = disconnect(dev);
    if (!writeTable(dev, backup_table, &entries, &empty) or
        !blockdev.writeSectors(dev, last_lba, 1, &backup)) return error.WriteFailed;
    if (!blockdev.flush(dev)) return error.FlushFailed;
    if (!writeTable(dev, 2, &entries, &empty) or
        !blockdev.writeSectors(dev, 1, 1, &primary) or
        !blockdev.writeSectors(dev, 0, 1, &mbr)) return error.WriteFailed;
    if (!blockdev.flush(dev)) return error.FlushFailed;

    scanDevice(dev);
    for (partitions[0..partition_count]) |*part| {
        if (part.online and part.parent_dev == dev and part.start_lba == esp_start_lba and
            part.sector_count == last_usable - esp_start_lba + 1) return part;
    }
    _ = disconnect(dev);
    return error.RescanFailed;
}
