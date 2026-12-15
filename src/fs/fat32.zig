const std = @import("std");
const root = @import("root");
const serial = root.serial;
const blockdev = @import("blockdev.zig");
const vfs = @import("vfs.zig");
const lfn = @import("fat32_name.zig");
const partition = @import("partition.zig");

const SECTOR_SIZE: usize = 512;
const DIR_ENTRY_SIZE: usize = 32;
const MAX_FAT32_FILES: usize = 128;
const MAX_OPEN_HANDLES: usize = 32;
const ATTR_VOLUME_ID: u8 = 0x08;
const ATTR_DIRECTORY: u8 = 0x10;
const FAT32_EOC: u32 = 0x0FFFFFFF;
const FAT32_MASK: u32 = 0x0FFFFFFF;
const MAX_U32: u64 = 0xFFFFFFFF;
const VOLUME_LABEL_LEN: usize = 11;

const RawEntry = [DIR_ENTRY_SIZE]u8;

const FileInfo = struct {
    slot: DirSlot = undefined,
    is_dir: bool = false,
    first_cluster: u32 = 0,
    file_size: u32 = 0,
    used: bool = false,
    ref_count: u32 = 0,
};

const DirSlot = struct {
    sector: u64,
    offset: usize,
};

const ResolvedPath = struct {
    dir_cluster: u32,
    name: []const u8,
};

const Volume = struct {
    fat_dev: ?*blockdev.BlockDevice = null,
    bytes_per_sector: u32 = SECTOR_SIZE,
    sectors_per_cluster: u32 = 0,
    reserved_sectors: u32 = 0,
    num_fats: u32 = 0,
    fat_size_sectors: u32 = 0,
    total_sectors: u64 = 0,
    fat_start_sector: u64 = 0,
    data_start_sector: u64 = 0,
    root_cluster: u32 = 0,
    cluster_count: u32 = 0,
    next_alloc_hint: u32 = 2,
    volume_label: [VOLUME_LABEL_LEN]u8 = @splat(' '),
};
var volume: Volume = .{};
var fs_mounted: bool = false;
var mount_point_buf: [64]u8 = undefined;
var mount_point_len: usize = 0;

var file_cache: [MAX_FAT32_FILES]FileInfo = @splat(.{});
var file_count: usize = 0;
var root_handle: vfs.FileHandle = undefined;
var open_handles: [MAX_OPEN_HANDLES]vfs.FileHandle = undefined;
var open_handle_used: [MAX_OPEN_HANDLES]bool = @splat(false);

fn readU16(buf: []const u8, off: usize) u16 {
    return @as(u16, buf[off]) | (@as(u16, buf[off + 1]) << 8);
}

fn readU32(buf: []const u8, off: usize) u32 {
    return @as(u32, buf[off]) |
        (@as(u32, buf[off + 1]) << 8) |
        (@as(u32, buf[off + 2]) << 16) |
        (@as(u32, buf[off + 3]) << 24);
}

fn writeU16(buf: []u8, off: usize, value: u16) void {
    buf[off] = @intCast(value & 0xFF);
    buf[off + 1] = @intCast((value >> 8) & 0xFF);
}

fn writeU32(buf: []u8, off: usize, value: u32) void {
    buf[off] = @intCast(value & 0xFF);
    buf[off + 1] = @intCast((value >> 8) & 0xFF);
    buf[off + 2] = @intCast((value >> 16) & 0xFF);
    buf[off + 3] = @intCast((value >> 24) & 0xFF);
}

fn readSector(sector: u64, buf: *[SECTOR_SIZE]u8) bool {
    const dev = volume.fat_dev orelse return false;
    return blockdev.readSectors(dev, sector, 1, buf);
}

fn writeSector(sector: u64, buf: *const [SECTOR_SIZE]u8) bool {
    const dev = volume.fat_dev orelse return false;
    return blockdev.writeSectors(dev, sector, 1, buf);
}

fn clusterToSector(cluster: u32) u64 {
    return volume.data_start_sector + @as(u64, cluster - 2) * volume.sectors_per_cluster;
}

fn parseBootSector(buf: *const [SECTOR_SIZE]u8) bool {
    if (buf[510] != 0x55 or buf[511] != 0xAA) return false;

    volume.bytes_per_sector = readU16(buf, 11);
    volume.sectors_per_cluster = buf[13];
    volume.reserved_sectors = readU16(buf, 14);
    volume.num_fats = buf[16];
    const root_entries = readU16(buf, 17);
    const total16 = readU16(buf, 19);
    const fat_size16 = readU16(buf, 22);
    volume.fat_size_sectors = readU32(buf, 36);
    volume.total_sectors = if (total16 != 0) total16 else readU32(buf, 32);
    volume.root_cluster = readU32(buf, 44);
    volume.volume_label = buf[71..82].*;

    // FAT32 has no fixed root directory and normally has zero root entries.
    if (volume.bytes_per_sector != SECTOR_SIZE or volume.sectors_per_cluster == 0 or
        volume.reserved_sectors == 0 or volume.num_fats == 0 or volume.num_fats > 4 or root_entries != 0 or
        total16 != 0 or fat_size16 != 0 or volume.fat_size_sectors == 0 or
        volume.total_sectors == 0 or volume.root_cluster < 2 or volume.sectors_per_cluster > 128 or
        (volume.sectors_per_cluster & (volume.sectors_per_cluster - 1)) != 0)
    {
        return false;
    }

    volume.fat_start_sector = volume.reserved_sectors;
    volume.data_start_sector = volume.fat_start_sector + @as(u64, volume.num_fats) * volume.fat_size_sectors;
    if (volume.data_start_sector >= volume.total_sectors) return false;
    volume.cluster_count = @intCast((volume.total_sectors - volume.data_start_sector) / volume.sectors_per_cluster);
    if (volume.cluster_count < 65525 or volume.cluster_count > 0x0FFFFFEF) return false;
    if (volume.root_cluster >= volume.cluster_count + 2) return false;
    return true;
}

fn fatEntry(cluster: u32) ?u32 {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return null;
    const offset = @as(u64, cluster) * 4;
    const sector = volume.fat_start_sector + offset / SECTOR_SIZE;
    const within: usize = @intCast(offset % SECTOR_SIZE);
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(sector, &buf)) return null;
    return readU32(&buf, within) & FAT32_MASK;
}

fn writeFatEntry(cluster: u32, value: u32) bool {
    if (cluster < 2 or cluster >= volume.cluster_count + 2) return false;
    const offset = @as(u64, cluster) * 4;
    const sector = volume.fat_start_sector + offset / SECTOR_SIZE;
    const within: usize = @intCast(offset % SECTOR_SIZE);
    var copy: u32 = 0;
    while (copy < volume.num_fats) : (copy += 1) {
        var buf: [SECTOR_SIZE]u8 = undefined;
        if (!readSector(sector + @as(u64, copy) * volume.fat_size_sectors, &buf)) return false;
        writeU32(&buf, within, value & FAT32_MASK);
        if (!writeSector(sector + @as(u64, copy) * volume.fat_size_sectors, &buf)) return false;
    }
    return true;
}

fn zeroCluster(cluster: u32) bool {
    var zero: [SECTOR_SIZE]u8 = @splat(0);
    var sector: u32 = 0;
    while (sector < volume.sectors_per_cluster) : (sector += 1) {
        if (!writeSector(clusterToSector(cluster) + sector, &zero)) return false;
    }
    return true;
}

fn nextCluster(cluster: u32) ?u32 {
    const value = fatEntry(cluster) orelse return null;
    if (value < 2 or value >= volume.cluster_count + 2 or value >= 0x0FFFFFF8) return null;
    return value;
}

fn allocateCluster() ?u32 {
    if (volume.next_alloc_hint < 2) volume.next_alloc_hint = 2;
    var candidate = volume.next_alloc_hint;
    var scanned: u32 = 0;
    const limit = volume.cluster_count + 2;
    while (scanned < volume.cluster_count) : (scanned += 1) {
        if (candidate >= limit) candidate = 2;
        if ((fatEntry(candidate) orelse return null) == 0) {
            if (!writeFatEntry(candidate, FAT32_EOC)) return null;
            if (!zeroCluster(candidate)) {
                _ = writeFatEntry(candidate, 0);
                return null;
            }
            volume.next_alloc_hint = candidate + 1;
            if (volume.next_alloc_hint >= limit) volume.next_alloc_hint = 2;
            return candidate;
        }
        candidate += 1;
    }
    return null;
}

fn freeChain(first: u32) void {
    var current = first;
    var guard: u32 = 0;
    while (current >= 2 and current < 0x0FFFFFF8 and guard < volume.cluster_count + 2) : (guard += 1) {
        const next = fatEntry(current);
        _ = writeFatEntry(current, 0);
        current = next orelse 0;
    }
}

fn clusterAtIndex(first: u32, wanted: u32, allocate: bool) ?u32 {
    if (first == 0) return null;
    var current = first;
    var index: u32 = 0;
    while (index < wanted) : (index += 1) {
        if (nextCluster(current)) |next| {
            current = next;
        } else if (allocate) {
            const fresh = allocateCluster() orelse return null;
            if (!writeFatEntry(current, fresh)) {
                _ = writeFatEntry(fresh, 0);
                return null;
            }
            current = fresh;
        } else {
            return null;
        }
    }
    return current;
}

fn entryAttr(entry: *const RawEntry) u8 {
    return entry[11];
}

fn entryFirst(entry: *const RawEntry) u32 {
    // FAT stores FstClusLO at 0x1A and FstClusHI at 0x14.
    return @as(u32, readU16(entry, 26)) | (@as(u32, readU16(entry, 20)) << 16);
}

fn entrySize(entry: *const RawEntry) u32 {
    return readU32(entry, 28);
}

fn lower(value: u8) u8 {
    return if (value >= 'A' and value <= 'Z') value + 32 else value;
}

fn buildShortName(entry: *const RawEntry, out: []u8) usize {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < 8 and entry[i] != ' ' and entry[i] != 0) : (i += 1) {
        if (pos < out.len) {
            const ch = if (i == 0 and entry[0] == 0x05) 0xe5 else entry[i];
            out[pos] = if (entry[12] & 0x08 != 0) lower(ch) else ch;
            pos += 1;
        }
    }
    if (entry[8] != ' ' and entry[8] != 0) {
        if (pos < out.len) {
            out[pos] = '.';
            pos += 1;
        }
        i = 0;
        while (i < 3 and entry[8 + i] != ' ' and entry[8 + i] != 0) : (i += 1) {
            if (pos < out.len) {
                out[pos] = if (entry[12] & 0x10 != 0) lower(entry[8 + i]) else entry[8 + i];
                pos += 1;
            }
        }
    }
    return pos;
}

fn namesEqual(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        if (a != b and lower(a) != lower(b)) return false;
    }
    return true;
}

fn isLogVolume() bool {
    var len: usize = 0;
    while (len < volume.volume_label.len and volume.volume_label[len] != ' ' and volume.volume_label[len] != 0) : (len += 1) {}
    return namesEqual(volume.volume_label[0..len], "ZLOG");
}

fn validShortChar(ch: u8) bool {
    return (ch >= 'A' and ch <= 'Z') or
        (ch >= 'a' and ch <= 'z') or
        (ch >= '0' and ch <= '9') or
        ch == '$' or ch == '%' or ch == '\'' or ch == '-' or
        ch == '_' or ch == '@' or ch == '~' or ch == '`' or
        ch == '!' or ch == '(' or ch == ')' or ch == '{' or
        ch == '}' or ch == '^' or ch == '#';
}

fn toShortName(name: []const u8, short_name: *[8]u8, short_ext: *[3]u8) bool {
    @memset(short_name, ' ');
    @memset(short_ext, ' ');
    var dot: usize = name.len;
    for (name, 0..) |c, i| {
        if (c == '.') dot = i;
    }
    const base = name[0..dot];
    const ext = if (dot < name.len) name[dot + 1 ..] else "";
    if (base.len == 0 or base.len > 8 or ext.len > 3) return false;
    for (base) |ch| if (!validShortChar(ch)) return false;
    for (ext) |ch| if (!validShortChar(ch)) return false;
    for (base, 0..) |c, i| short_name[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
    for (ext, 0..) |c, i| short_ext[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
    return true;
}

const max_directory_entries = 65536;

const DirCursor = struct {
    cluster: u32,
    index: usize = 0,
    sector_in_cluster: u32 = 0,
    offset: usize = 0,
    buf: [SECTOR_SIZE]u8 = undefined,

    fn next(self: *DirCursor, grow: bool) error{Io}!?struct { slot: DirSlot, raw: RawEntry } {
        if (self.index == max_directory_entries) return null;
        if (self.offset == SECTOR_SIZE) {
            self.offset = 0;
            self.sector_in_cluster += 1;
            if (self.sector_in_cluster == volume.sectors_per_cluster) {
                self.sector_in_cluster = 0;
                const link = fatEntry(self.cluster) orelse return error.Io;
                if (link >= 0x0ffffff8) {
                    if (!grow) return null;
                    const fresh = allocateCluster() orelse return error.Io;
                    if (!writeFatEntry(self.cluster, fresh)) {
                        _ = writeFatEntry(fresh, 0);
                        return error.Io;
                    }
                    self.cluster = fresh;
                } else {
                    self.cluster = link;
                }
            }
        }
        if (self.cluster < 2 or self.cluster >= volume.cluster_count + 2) return error.Io;
        const sector = clusterToSector(self.cluster) + self.sector_in_cluster;
        if (self.offset == 0 and !readSector(sector, &self.buf)) return error.Io;
        const offset = self.offset;
        self.offset += DIR_ENTRY_SIZE;
        self.index += 1;
        return .{
            .slot = .{ .sector = sector, .offset = offset },
            .raw = self.buf[offset..][0..DIR_ENTRY_SIZE].*,
        };
    }
};

const LocatedEntry = struct {
    raw: RawEntry,
    slot: DirSlot,
    long_slots: [lfn.max_entries]DirSlot = undefined,
    long_count: usize = 0,
};

const DirReader = struct {
    cursor: DirCursor,

    fn next(self: *DirReader, name: []u8, name_len: *usize) error{Io}!?LocatedEntry {
        var chain: lfn.Chain = .{};
        var slots: [lfn.max_entries]DirSlot = undefined;
        while (try self.cursor.next(false)) |item| {
            const raw = item.raw;
            if (raw[0] == 0) return null;
            if (raw[0] == 0xe5) {
                chain = .{};
                continue;
            }
            if (entryAttr(&raw) == lfn.attribute) {
                if (chain.push(&raw)) slots[chain.remaining] = item.slot;
                continue;
            }
            if (entryAttr(&raw) & ATTR_VOLUME_ID != 0) {
                chain = .{};
                continue;
            }
            const long_name = chain.name(raw[0..11], name) catch {
                // An external name can exceed the VFS UTF-8 limit. Retain
                // its slot locations so unlink by alias still removes it.
                name_len.* = buildShortName(&raw, name);
                return .{ .raw = raw, .slot = item.slot, .long_slots = slots, .long_count = chain.count };
            };
            name_len.* = if (long_name) |display| display.len else buildShortName(&raw, name);
            return .{
                .raw = raw,
                .slot = item.slot,
                .long_slots = slots,
                .long_count = if (long_name != null) chain.count else 0,
            };
        }
        return null;
    }
};

fn lookup(dir_cluster: u32, name: []const u8) error{Io}!?LocatedEntry {
    var reader: DirReader = .{ .cursor = .{ .cluster = dir_cluster } };
    var display: [vfs.MAX_NAME_BYTES]u8 = undefined;
    var len: usize = 0;
    while (try reader.next(&display, &len)) |entry| {
        if (namesEqual(name, display[0..len])) return entry;
        var short: [13]u8 = undefined;
        const short_len = buildShortName(&entry.raw, &short);
        if (namesEqual(name, short[0..short_len])) return entry;
    }
    return null;
}

fn findInDir(dir_cluster: u32, name: []const u8) ?RawEntry {
    const entry = (lookup(dir_cluster, name) catch return null) orelse return null;
    return entry.raw;
}

fn findFreeDirSlots(dir_cluster: u32, slots: []DirSlot) bool {
    var cursor: DirCursor = .{ .cluster = dir_cluster };
    var count: usize = 0;
    var past_end = false;
    while ((cursor.next(true) catch return false)) |item| {
        if (item.raw[0] == 0) past_end = true;
        if (past_end or item.raw[0] == 0xe5) {
            slots[count] = item.slot;
            count += 1;
        } else {
            count = 0;
        }
        if (count == slots.len) {
            // Keep an end marker if the new entry consumes the original one.
            if (past_end) {
                if (cursor.next(false) catch return false) |following| {
                    if (following.raw[0] != 0 and !writeRawEntry(following.slot, &@as(RawEntry, @splat(0)))) return false;
                }
            }
            return true;
        }
    }
    return false;
}

fn writeRawEntry(slot: DirSlot, entry: *const RawEntry) bool {
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(slot.sector, &buf)) return false;
    buf[slot.offset..][0..DIR_ENTRY_SIZE].* = entry.*;
    return writeSector(slot.sector, &buf);
}

fn deleteSlot(slot: DirSlot) bool {
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(slot.sector, &buf)) return false;
    buf[slot.offset] = 0xe5;
    return writeSector(slot.sector, &buf);
}

fn aliasPart(name: []const u8, out: []u8) usize {
    var len: usize = 0;
    for (name) |byte| {
        if (len == out.len) break;
        if (byte == ' ' or byte == '.') continue;
        out[len] = if (validShortChar(byte)) std.ascii.toUpper(byte) else '_';
        len += 1;
    }
    return len;
}

fn makeAlias(dir_cluster: u32, name: []const u8) ?[11]u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var base: [8]u8 = undefined;
    const base_len = aliasPart(name[0..dot], &base);
    if (base_len == 0) base[0] = '_';
    var sequence: usize = 1;
    while (sequence <= 999999) : (sequence += 1) {
        var short: RawEntry = @splat(' ');
        const tail = std.fmt.bufPrint(short[0..8], "~{d}", .{sequence}) catch unreachable;
        const prefix = @min(8 - tail.len, @max(base_len, 1));
        std.mem.copyBackwards(u8, short[prefix..][0..tail.len], tail);
        @memcpy(short[0..prefix], base[0..prefix]);
        if (dot < name.len) _ = aliasPart(name[dot + 1 ..], short[8..11]);
        var display: [13]u8 = undefined;
        const len = buildShortName(&short, &display);
        if ((lookup(dir_cluster, display[0..len]) catch return null) == null) return short[0..11].*;
    }
    return null;
}

fn createDirEntry(dir_cluster: u32, name: []const u8, attributes: u8, first_cluster: u32) ?LocatedEntry {
    var units_buf: [lfn.max_units]u16 = undefined;
    const units = lfn.encode(name, &units_buf) orelse return null;
    var raw: RawEntry = @splat(0);
    const valid_short = toShortName(name, raw[0..8], raw[8..11]);
    var display: [13]u8 = undefined;
    const short_len = if (valid_short) buildShortName(&raw, &display) else 0;
    const long_count = if (std.mem.eql(u8, name, display[0..short_len])) 0 else lfn.entryCount(units);
    if (!valid_short) raw[0..11].* = makeAlias(dir_cluster, name) orelse return null;
    raw[11] = attributes;
    writeU16(&raw, 20, @intCast(first_cluster >> 16));
    writeU16(&raw, 26, @truncate(first_cluster));

    var slots: [lfn.max_entries + 1]DirSlot = undefined;
    if (!findFreeDirSlots(dir_cluster, slots[0 .. long_count + 1])) return null;
    const sum = lfn.checksum(raw[0..11]);
    var written: usize = 0;
    while (written < long_count) : (written += 1) {
        const entry = lfn.makeEntry(units, long_count - written, written == 0, sum);
        if (!writeRawEntry(slots[written], &entry)) break;
    }
    const short_slot = slots[long_count];
    if (written == long_count and writeRawEntry(short_slot, &raw)) return .{ .raw = raw, .slot = short_slot };

    for (slots[0..written]) |slot| _ = deleteSlot(slot);
    return null;
}

fn makeDirEntry(cluster: u32, parent: u32, dotdot: bool) RawEntry {
    var entry: RawEntry = @splat(0);
    @memset(entry[0..11], ' ');
    if (dotdot) {
        entry[0] = '.';
        entry[1] = '.';
        entry[11] = ATTR_DIRECTORY;
        writeU16(&entry, 20, @intCast((parent >> 16) & 0xFFFF));
        writeU16(&entry, 26, @intCast(parent & 0xFFFF));
    } else {
        entry[0] = '.';
        entry[11] = ATTR_DIRECTORY;
        writeU16(&entry, 20, @intCast((cluster >> 16) & 0xFFFF));
        writeU16(&entry, 26, @intCast(cluster & 0xFFFF));
    }
    return entry;
}

fn initDirCluster(cluster: u32, parent: u32) bool {
    var zero: [SECTOR_SIZE]u8 = @splat(0);
    var s: u32 = 1;
    while (s < volume.sectors_per_cluster) : (s += 1) {
        if (!writeSector(clusterToSector(cluster) + s, &zero)) return false;
    }
    var first: [SECTOR_SIZE]u8 = @splat(0);
    const dot = makeDirEntry(cluster, parent, false);
    const dotdot = makeDirEntry(cluster, if (parent == volume.root_cluster) 0 else parent, true);
    @memcpy(first[0..32], &dot);
    @memcpy(first[32..64], &dotdot);
    return writeSector(clusterToSector(cluster), &first);
}

fn resolvePath(path: []const u8) ?ResolvedPath {
    if (path.len < 1 or path[0] != '/') return null;
    var dir_cluster = volume.root_cluster;
    var start: usize = 1;
    while (start < path.len) {
        var end = start;
        while (end < path.len and path[end] != '/') : (end += 1) {}
        if (end == start) {
            start = end + 1;
            continue;
        }
        const component = path[start..end];
        if (component.len > vfs.MAX_NAME_BYTES) return null;
        if (end == path.len) return .{ .dir_cluster = dir_cluster, .name = component };
        const entry = findInDir(dir_cluster, component) orelse return null;
        if (entryAttr(&entry) & ATTR_DIRECTORY == 0) return null;
        const child = entryFirst(&entry);
        if (child < 2 or child >= volume.cluster_count + 2) return null;
        dir_cluster = child;
        start = end + 1;
    }
    return null;
}

fn updateFileEntry(fi: *const FileInfo) bool {
    const slot = fi.slot;
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(slot.sector, &buf)) return false;
    writeU16(buf[slot.offset..], 20, @intCast((fi.first_cluster >> 16) & 0xFFFF));
    writeU16(buf[slot.offset..], 26, @intCast(fi.first_cluster & 0xFFFF));
    writeU32(buf[slot.offset..], 28, fi.file_size);
    return writeSector(slot.sector, &buf);
}

fn fat32Open(fs: *vfs.FileSystem, path: []const u8, flags: vfs.OpenFlags) ?*vfs.FileHandle {
    if (path.len == 0 or (path.len == 1 and path[0] == '/')) {
        if (flags.create or flags.write or flags.truncate or flags.append) return null;
        root_handle = .{ .fs = fs, .inode = file_cache.len, .offset = 0, .flags = flags, .data = null };
        return &root_handle;
    }
    const resolved = resolvePath(path) orelse return null;
    const entry = lookup(resolved.dir_cluster, resolved.name) catch return null;
    const found = entry orelse blk: {
        if (!flags.create or flags.directory) return null;
        break :blk createDirEntry(resolved.dir_cluster, resolved.name, 0x20, 0) orelse return null;
    };
    const is_dir = entryAttr(&found.raw) & ATTR_DIRECTORY != 0;
    if ((is_dir and (flags.write or flags.create or flags.truncate or flags.append)) or
        (!is_dir and flags.directory)) return null;

    var idx: ?usize = null;
    var free_idx: ?usize = null;
    var i: usize = 0;
    while (i < file_cache.len) : (i += 1) {
        if (file_cache[i].used) {
            if (std.meta.eql(file_cache[i].slot, found.slot)) {
                idx = i;
                break;
            }
        } else if (free_idx == null) free_idx = i;
    }
    const cache_idx = idx orelse free_idx orelse return null;
    if (idx == null) {
        file_cache[cache_idx] = .{};
        file_cache[cache_idx].slot = found.slot;
        file_cache[cache_idx].is_dir = is_dir;
        file_cache[cache_idx].first_cluster = entryFirst(&found.raw);
        file_cache[cache_idx].file_size = entrySize(&found.raw);
        file_cache[cache_idx].used = true;
        file_cache[cache_idx].ref_count = 1;
        if (cache_idx >= file_count) file_count = cache_idx + 1;
    } else {
        file_cache[cache_idx].first_cluster = entryFirst(&found.raw);
        file_cache[cache_idx].file_size = entrySize(&found.raw);
        file_cache[cache_idx].ref_count += 1;
    }

    if (flags.write and flags.truncate and !file_cache[cache_idx].is_dir) {
        freeChain(file_cache[cache_idx].first_cluster);
        file_cache[cache_idx].first_cluster = 0;
        file_cache[cache_idx].file_size = 0;
        _ = updateFileEntry(&file_cache[cache_idx]);
    }

    var h: usize = 0;
    while (h < open_handles.len) : (h += 1) {
        if (!open_handle_used[h]) {
            open_handles[h] = .{ .fs = fs, .inode = cache_idx, .offset = 0, .flags = flags, .data = null };
            if (flags.append and !flags.truncate and !file_cache[cache_idx].is_dir) {
                open_handles[h].offset = file_cache[cache_idx].file_size;
            }
            open_handle_used[h] = true;
            return &open_handles[h];
        }
    }
    if (file_cache[cache_idx].ref_count > 0) file_cache[cache_idx].ref_count -= 1;
    if (file_cache[cache_idx].ref_count == 0) file_cache[cache_idx].used = false;
    return null;
}

fn fat32Close(fs: *vfs.FileSystem, handle: *vfs.FileHandle) void {
    _ = fs;
    if (handle == &root_handle) return;
    var i: usize = 0;
    while (i < open_handles.len) : (i += 1) {
        if (&open_handles[i] == handle) {
            if (open_handle_used[i]) {
                open_handle_used[i] = false;
                const idx = open_handles[i].inode;
                if (idx < file_cache.len and file_cache[idx].used) {
                    if (file_cache[idx].ref_count > 0) file_cache[idx].ref_count -= 1;
                    if (file_cache[idx].ref_count == 0) file_cache[idx].used = false;
                }
            }
            return;
        }
    }
}

fn fat32Read(fs: *vfs.FileSystem, handle: *vfs.FileHandle, buf: []u8) usize {
    _ = fs;
    if (!handle.flags.read or handle.inode >= file_count) return 0;
    const fi = &file_cache[handle.inode];
    if (!fi.used or fi.is_dir or fi.file_size == 0 or handle.offset >= fi.file_size) return 0;
    const remaining = fi.file_size - @as(u32, @intCast(handle.offset));
    var wanted: usize = @intCast(remaining);
    if (wanted > buf.len) wanted = buf.len;
    const cluster_size = @as(u64, volume.sectors_per_cluster) * SECTOR_SIZE;
    var pos = handle.offset;
    var written: usize = 0;
    if (wanted == 0) return 0;
    var current = clusterAtIndex(fi.first_cluster, @intCast(pos / cluster_size), false) orelse return 0;
    while (written < wanted) {
        if (written != 0 and pos % cluster_size == 0) current = nextCluster(current) orelse break;
        const in_cluster: usize = @intCast(pos % cluster_size);
        const sector_in_cluster = in_cluster / SECTOR_SIZE;
        const within: usize = in_cluster % SECTOR_SIZE;
        const full = @min(wanted - written, cluster_size - in_cluster) / SECTOR_SIZE;
        if (within == 0 and full != 0) {
            const bytes = full * SECTOR_SIZE;
            if (!blockdev.readSectors(volume.fat_dev orelse break, clusterToSector(current) + sector_in_cluster, full, buf[written..][0..bytes])) break;
            written += bytes;
            pos += bytes;
            continue;
        }
        var sector_buf: [SECTOR_SIZE]u8 = undefined;
        if (!readSector(clusterToSector(current) + sector_in_cluster, &sector_buf)) break;
        const chunk = @min(wanted - written, SECTOR_SIZE - within);
        @memcpy(buf[written..][0..chunk], sector_buf[within..][0..chunk]);
        written += chunk;
        pos += chunk;
    }
    handle.offset = pos;
    return written;
}

fn fat32Write(fs: *vfs.FileSystem, handle: *vfs.FileHandle, buf: []const u8) usize {
    _ = fs;
    if (!handle.flags.write or handle.inode >= file_count or buf.len == 0) return 0;
    const fi = &file_cache[handle.inode];
    if (handle.flags.append) handle.offset = fi.file_size;
    if (handle.offset > MAX_U32 or handle.offset + buf.len > MAX_U32) return 0;
    if (fi.is_dir) return 0;
    var new_file = false;
    if (fi.first_cluster == 0) {
        const first = allocateCluster() orelse return 0;
        fi.first_cluster = first;
        new_file = true;
    }
    const cluster_size = @as(u64, volume.sectors_per_cluster) * SECTOR_SIZE;
    var pos = handle.offset;
    var written: usize = 0;
    while (written < buf.len) {
        const cluster_index: u32 = @intCast(pos / cluster_size);
        const current = clusterAtIndex(fi.first_cluster, cluster_index, true) orelse break;
        const in_cluster: usize = @intCast(pos % cluster_size);
        const sector_in_cluster = in_cluster / SECTOR_SIZE;
        const within = in_cluster % SECTOR_SIZE;
        const full = @min(buf.len - written, cluster_size - in_cluster) / SECTOR_SIZE;
        if (within == 0 and full != 0) {
            const bytes = full * SECTOR_SIZE;
            if (!blockdev.writeSectors(volume.fat_dev orelse break, clusterToSector(current) + sector_in_cluster, full, buf[written..][0..bytes])) break;
            written += bytes;
            pos += bytes;
            continue;
        }
        var sector_buf: [SECTOR_SIZE]u8 = undefined;
        if (!readSector(clusterToSector(current) + sector_in_cluster, &sector_buf)) break;
        const chunk = @min(buf.len - written, SECTOR_SIZE - within);
        @memcpy(sector_buf[within..][0..chunk], buf[written..][0..chunk]);
        if (!writeSector(clusterToSector(current) + sector_in_cluster, &sector_buf)) break;
        written += chunk;
        pos += chunk;
    }
    if (written == 0) {
        if (new_file) {
            freeChain(fi.first_cluster);
            fi.first_cluster = 0;
        }
        return 0;
    }
    handle.offset = pos;
    if (pos > fi.file_size) {
        if (pos > MAX_U32) return written;
        fi.file_size = @intCast(pos);
    }
    _ = updateFileEntry(fi);
    return written;
}

fn fat32Readdir(fs: *vfs.FileSystem, path: []const u8, entries: []vfs.DirEntry) usize {
    _ = fs;
    var dir_cluster = volume.root_cluster;
    if (path.len > 1) {
        const resolved = resolvePath(path) orelse return 0;
        const entry = findInDir(resolved.dir_cluster, resolved.name) orelse return 0;
        if (entryAttr(&entry) & ATTR_DIRECTORY == 0) return 0;
        dir_cluster = entryFirst(&entry);
    }

    var out_count: usize = 0;
    var reader: DirReader = .{ .cursor = .{ .cluster = dir_cluster } };
    while (out_count < entries.len) {
        const out = &entries[out_count];
        const entry = (reader.next(&out.name, &out.name_len) catch break) orelse break;
        if (std.mem.eql(u8, out.name[0..out.name_len], ".")) continue;
        out.file_type = if (entryAttr(&entry.raw) & ATTR_DIRECTORY != 0) .directory else .file;
        out.size = entrySize(&entry.raw);
        out_count += 1;
    }
    return out_count;
}

fn fat32Mkdir(fs: *vfs.FileSystem, path: []const u8) bool {
    _ = fs;
    return makeDirectory(path);
}

fn makeDirectory(path: []const u8) bool {
    const parent = resolvePath(path) orelse return false;
    if ((lookup(parent.dir_cluster, parent.name) catch return false) != null) return false;
    const cluster = allocateCluster() orelse return false;
    if (!initDirCluster(cluster, parent.dir_cluster) or
        createDirEntry(parent.dir_cluster, parent.name, ATTR_DIRECTORY, cluster) == null)
    {
        freeChain(cluster);
        return false;
    }
    return true;
}

fn fat32Unlink(fs: *vfs.FileSystem, path: []const u8) bool {
    _ = fs;
    const resolved = resolvePath(path) orelse return false;
    const entry = (lookup(resolved.dir_cluster, resolved.name) catch return false) orelse return false;
    if (entryAttr(&entry.raw) & ATTR_DIRECTORY != 0) return false;
    for (file_cache[0..file_count]) |cached| {
        if (cached.used and cached.ref_count > 0 and std.meta.eql(cached.slot, entry.slot)) return false;
    }
    if (!deleteSlot(entry.slot)) return false;
    var ok = true;
    for (entry.long_slots[0..entry.long_count]) |slot| {
        if (!deleteSlot(slot)) ok = false;
    }
    freeChain(entryFirst(&entry.raw));
    return ok;
}

fn fat32Stat(fs: *vfs.FileSystem, path: []const u8) ?vfs.StatInfo {
    _ = fs;
    if (path.len == 0 or (path.len == 1 and path[0] == '/')) return .{ .file_type = .directory, .size = 0, .inode = volume.root_cluster };
    const resolved = resolvePath(path) orelse return null;
    const entry = findInDir(resolved.dir_cluster, resolved.name) orelse return null;
    return .{
        .file_type = if (entryAttr(&entry) & ATTR_DIRECTORY != 0) .directory else .file,
        .size = entrySize(&entry),
        .inode = entryFirst(&entry),
    };
}

fn fat32Truncate(fs: *vfs.FileSystem, handle: *vfs.FileHandle, size: u64) bool {
    _ = fs;
    if (handle.inode >= file_count or size > MAX_U32) return false;
    const fi = &file_cache[handle.inode];
    if (fi.is_dir) return false;

    if (size == 0) {
        freeChain(fi.first_cluster);
        fi.first_cluster = 0;
        fi.file_size = 0;
        handle.offset = 0;
        return updateFileEntry(fi);
    }

    const cluster_size = @as(u64, volume.sectors_per_cluster) * SECTOR_SIZE;
    const wanted: u32 = @intCast((size + cluster_size - 1) / cluster_size);
    if (fi.first_cluster == 0) {
        var previous: u32 = 0;
        var i: u32 = 0;
        while (i < wanted) : (i += 1) {
            const fresh = allocateCluster() orelse return false;
            if (previous == 0) {
                fi.first_cluster = fresh;
            } else if (!writeFatEntry(previous, fresh)) {
                freeChain(fi.first_cluster);
                fi.first_cluster = 0;
                return false;
            }
            previous = fresh;
        }
        if (!writeFatEntry(previous, FAT32_EOC)) {
            freeChain(fi.first_cluster);
            fi.first_cluster = 0;
            return false;
        }
    } else {
        const last = clusterAtIndex(fi.first_cluster, wanted - 1, true) orelse return false;
        const old_next = fatEntry(last);
        if (!writeFatEntry(last, FAT32_EOC)) return false;
        if (old_next) |tail| {
            if (tail >= 2 and tail < 0x0FFFFFF8) freeChain(tail);
        }
    }

    fi.file_size = @intCast(size);
    if (handle.offset > size) handle.offset = size;
    return updateFileEntry(fi);
}

fn fat32Seek(fs: *vfs.FileSystem, handle: *vfs.FileHandle, offset: u64) bool {
    _ = fs;
    if (handle.inode >= file_count or offset > MAX_U32) return false;
    handle.offset = offset;
    return true;
}

fn mountFs(fs_name: []const u8, mount_point: []const u8) bool {
    if (fs_mounted) return true;
    var fs = vfs.FileSystem{
        .name = undefined,
        .mount_point = undefined,
        .mount_point_len = 0,
        .@"opaque" = null,
        .openFn = fat32Open,
        .closeFn = fat32Close,
        .readFn = fat32Read,
        .writeFn = fat32Write,
        .readdirFn = fat32Readdir,
        .mkdirFn = fat32Mkdir,
        .unlinkFn = fat32Unlink,
        .statFn = fat32Stat,
        .truncateFn = fat32Truncate,
        .seekFn = fat32Seek,
    };
    @memset(&fs.name, 0);
    @memcpy(fs.name[0..@min(fs_name.len, fs.name.len)], fs_name[0..@min(fs_name.len, fs.name.len)]);
    @memset(&fs.mount_point, 0);
    @memcpy(fs.mount_point[0..@min(mount_point.len, fs.mount_point.len)], mount_point[0..@min(mount_point.len, fs.mount_point.len)]);
    fs.mount_point_len = @min(mount_point.len, fs.mount_point.len);
    if (!vfs.mount("fat32", mount_point, &fs)) return false;
    fs_mounted = true;
    if (volume.fat_dev) |dev| dev.retained = true;
    mount_point_len = @min(mount_point.len, mount_point_buf.len);
    @memcpy(mount_point_buf[0..mount_point_len], mount_point[0..mount_point_len]);
    serial.serialWrite("[FAT32] Mounted at ");
    serial.serialWrite(mount_point);
    serial.serialWrite("\n");
    return true;
}

fn probeVolume(dev: *blockdev.BlockDevice) bool {
    if (dev.sector_size != SECTOR_SIZE) return false;
    volume.fat_dev = dev;
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(0, &buf) or !parseBootSector(&buf) or volume.total_sectors > blockdev.totalSectors(dev)) {
        volume.fat_dev = null;
        return false;
    }
    return true;
}

fn tryMount(dev: *blockdev.BlockDevice, mount_point: []const u8) bool {
    if (!probeVolume(dev)) return false;
    if (!mountFs("fat32", mount_point)) {
        volume.fat_dev = null;
        return false;
    }
    serial.serialWrite("[FAT32] ");
    serial.serialWrite(dev.name[0 .. std.mem.indexOfScalar(u8, &dev.name, 0) orelse dev.name.len]);
    serial.serialWrite(" sectors/cluster=");
    serial.serialWriteDec(volume.sectors_per_cluster);
    serial.serialWrite(" FAT sectors=");
    serial.serialWriteDec(volume.fat_size_sectors);
    serial.serialWrite(" root cluster=");
    serial.serialWriteDec(volume.root_cluster);
    if (isLogVolume()) serial.serialWrite(" label=ZLOG");
    serial.serialWrite("\n");
    return true;
}

pub fn init() void {
    if (fs_mounted) return;
    // The installed Limine config identifies its GPT. Prefer that partition
    // over a log volume or another installation, regardless of PCI order.
    const boot_id = bootSystemId();
    var fallback_dev: ?*blockdev.BlockDevice = null;
    var fallback_point: []const u8 = "";
    var i: usize = 0;
    while (i < blockdev.device_count) : (i += 1) {
        const dev = blockdev.devices[i];
        const point: ?[]const u8 = if (!vfs.isMountedAt("/mnt/disk"))
            "/mnt/disk"
        else if (!vfs.isMountedAt("/log"))
            "/log"
        else
            null;
        if (point == null or !probeVolume(dev)) continue;

        if (boot_id) |id| {
            const candidate = systemId() orelse continue;
            if (std.mem.eql(u8, &id, &candidate)) {
                fallback_dev = dev;
                fallback_point = point.?;
                break;
            }
            continue;
        }

        // Prefer a deliberately labelled log volume. If no label exists,
        // retain the first valid FAT32 volume for backwards compatibility.
        if (isLogVolume()) {
            fallback_dev = dev;
            fallback_point = point.?;
            break;
        }
        if (fallback_dev == null) {
            fallback_dev = dev;
            fallback_point = point.?;
        }
    }

    if (fallback_dev) |dev| {
        if (tryMount(dev, fallback_point)) return;
    }
    serial.serialWrite("[FAT32] No FAT32 filesystem found\n");
}

pub fn isMounted() bool {
    return fs_mounted;
}

// Only release our own idle GPT automount from live setup. Raw and MBR
// volumes may host the live USB or the running kernel log.
pub fn installerCanUnmount(disk: *blockdev.BlockDevice) bool {
    if (!fs_mounted or disk.retained or disk.read_only or bootSystemId() != null) return false;
    const dev = volume.fat_dev orelse return false;
    const part = partition.getPartitionFromDev(dev) orelse return false;
    if (!part.online or part.parent_dev != disk or part.gpt_guid == null or !dev.retained) return false;
    for (partition.partitions[0..partition.partition_count]) |*other| {
        if (other.online and other.parent_dev == disk and other != part and other.block_dev.retained) return false;
    }
    for (open_handle_used) |busy| if (busy) return false;
    return true;
}

pub fn installerUnmount(disk: *blockdev.BlockDevice) !void {
    if (!installerCanUnmount(disk)) return error.Mounted;
    // Keep unmarked Limine media protected even on a GPT USB stick.
    if ((try lookup(volume.root_cluster, "limine.conf")) != null and systemId() == null) return error.ProtectedDisk;
    if (!sync()) return error.FlushFailed;
    if (!vfs.unmount(mountPoint())) return error.Mounted;
    volume.fat_dev.?.retained = false;
    fs_mounted = false;
    volume = .{};
    file_count = 0;
    mount_point_len = 0;
}

pub fn allowAutomaticLog() bool {
    const part = partition.getPartitionFromDev(volume.fat_dev orelse return false) orelse return true;
    return part.gpt_guid == null or (bootSystemId() != null and bootRootId() == null);
}

pub fn dedicatedSystem(id: SystemId) bool {
    const part = partition.getPartitionFromDev(volume.fat_dev orelse return false) orelse return false;
    const guid = part.gpt_guid orelse return false;
    return std.mem.eql(u8, &id, &std.fmt.bytesToHex(guid, .lower));
}

pub fn mountPoint() []const u8 {
    return mount_point_buf[0..mount_point_len];
}

const format_reserved = 32;
const format_fats = 2;
const format_backup = 6;
const FormatLayout = struct {
    sectors_per_cluster: u8,
    fat_sectors: u32,
    sectors: u32,
    hidden: u32,
};

fn formatLayout(dev: *blockdev.BlockDevice) ?FormatLayout {
    if (dev.sector_size != SECTOR_SIZE) return null;
    const sectors = std.math.cast(u32, blockdev.totalSectors(dev)) orelse return null;

    const hidden = if (partition.getPartitionFromDev(dev)) |part|
        std.math.cast(u32, part.start_lba) orelse return null
    else
        0;

    return layoutFor(sectors, hidden);
}

fn layoutFor(sectors: u32, hidden: u32) ?FormatLayout {
    if (sectors < format_reserved + 65525) return null;
    const available = sectors - format_reserved;
    // Use 512-byte clusters on small volumes and 4 KiB once the volume is
    // large enough. Increase the size further if cluster numbers would overflow.
    var spc: u8 = if (sectors <= 1024 * 1024) 1 else 8;
    while (spc <= 64) : (spc *= 2) {
        var low: u32 = 1;
        var high: u32 = @intCast((@as(u64, available / spc) + 2 + 127) / 128);
        // Smallest FAT that can address the clusters left after both FAT copies.
        while (low < high) {
            const fat = low + (high - low) / 2;
            const clusters = (available - fat * format_fats) / spc;
            if (@as(u64, fat) * 128 >= @as(u64, clusters) + 2) high = fat else low = fat + 1;
        }
        const clusters = (available - low * format_fats) / spc;
        if (clusters < 65525) return null;
        if (clusters <= 0x0fffffee) return .{
            .sectors_per_cluster = spc,
            .fat_sectors = low,
            .sectors = sectors,
            .hidden = hidden,
        };
    }
    return null;
}

pub fn checkFormat(dev: *blockdev.BlockDevice) error{ Mounted, ReadOnly, UnsupportedGeometry }!void {
    if (partition.overlapsMount(dev)) return error.Mounted;
    if (dev.read_only) return error.ReadOnly;
    if (formatLayout(dev) == null) return error.UnsupportedGeometry;
}

/// Format a whole disk or one partition. The normal boot scan mounts it.
pub fn format(dev: *blockdev.BlockDevice) error{ Mounted, ReadOnly, UnsupportedGeometry, WriteFailed, FlushFailed }!void {
    try checkFormat(dev);
    const layout = formatLayout(dev) orelse return error.UnsupportedGeometry;
    if (partition.getPartitionFromDev(dev) == null) _ = partition.disconnect(dev);

    var boot: [SECTOR_SIZE]u8 = @splat(0);
    boot[0..3].* = .{ 0xeb, 0x58, 0x90 };
    @memcpy(boot[3..11], "ZIRCOS  ");
    writeU16(&boot, 11, SECTOR_SIZE);
    boot[13] = layout.sectors_per_cluster;
    writeU16(&boot, 14, format_reserved);
    boot[16] = format_fats;
    boot[21] = 0xf8;
    writeU16(&boot, 24, 63);
    writeU16(&boot, 26, 255);
    writeU32(&boot, 28, layout.hidden);
    writeU32(&boot, 32, layout.sectors);
    writeU32(&boot, 36, layout.fat_sectors);
    writeU32(&boot, 44, 2);
    writeU16(&boot, 48, 1);
    writeU16(&boot, 50, format_backup);
    boot[64] = 0x80;
    boot[66] = 0x29;
    writeU32(&boot, 67, layout.sectors ^ layout.hidden ^ 0x5a495243);
    @memcpy(boot[71..82], "NO NAME    ");
    @memcpy(boot[82..90], "FAT32   ");
    boot[90..92].* = .{ 0xeb, 0xfe }; // The filesystem has no BIOS boot program.
    writeU16(&boot, 510, 0xaa55);

    var info: [SECTOR_SIZE]u8 = @splat(0);
    writeU32(&info, 0, 0x41615252);
    writeU32(&info, 484, 0x61417272);
    // The driver allocates by reading the FAT and does not track an FSInfo count.
    writeU32(&info, 488, 0xffffffff);
    writeU32(&info, 492, 0xffffffff);
    writeU32(&info, 508, 0xaa550000);

    const data = format_reserved + @as(u64, format_fats) * layout.fat_sectors;
    var sector: u64 = 1;
    var buf: [SECTOR_SIZE]u8 = @splat(0);
    while (sector < data + layout.sectors_per_cluster) : (sector += 1) {
        const contents: *const [SECTOR_SIZE]u8 = switch (sector) {
            1, format_backup + 1 => &info,
            format_backup => &boot,
            else => blk: {
                const first_fat = sector >= format_reserved and sector < data and
                    (sector - format_reserved) % layout.fat_sectors == 0;
                writeU32(&buf, 0, if (first_fat) 0x0ffffff8 else 0);
                writeU32(&buf, 4, if (first_fat) FAT32_EOC else 0);
                writeU32(&buf, 8, if (first_fat) FAT32_EOC else 0);
                writeU16(&buf, 510, if (sector == 2 or sector == format_backup + 2) 0xaa55 else 0);
                break :blk &buf;
            },
        };
        // Pack zero runs without crossing the start of either FAT.
        if (sector >= format_reserved and sector < data and (sector - format_reserved) % layout.fat_sectors != 0) {
            const n = layout.fat_sectors - (sector - format_reserved) % layout.fat_sectors;
            if (!blockdev.writeZeros(dev, sector, n)) return error.WriteFailed;
            sector += n - 1;
        } else if (!blockdev.writeSectors(dev, sector, 1, contents)) return error.WriteFailed;
    }
    if (!blockdev.writeSectors(dev, 0, 1, &boot)) return error.WriteFailed;
    if (!blockdev.flush(dev)) return error.FlushFailed;
}

pub const EspFile = struct {
    path: []const u8,
    bytes: []const u8,
};

const esp_dirs = [_][]const u8{ "/EFI", "/EFI/BOOT", "/boot" };

pub fn checkEspSpace(sectors: u64, files: []const EspFile) !void {
    const layout = layoutFor(std.math.cast(u32, sectors) orelse return error.UnsupportedGeometry, 0) orelse return error.UnsupportedGeometry;
    const clusters = (layout.sectors - format_reserved - format_fats * layout.fat_sectors) / layout.sectors_per_cluster;
    const size = @as(usize, layout.sectors_per_cluster) * SECTOR_SIZE;
    // The fixed ESP tree fits each directory in one cluster, including LFNs.
    var needed: usize = 1 + esp_dirs.len;
    for (files) |file| {
        if (file.bytes.len == 0 or file.bytes.len > MAX_U32) return error.InvalidFileSize;
        needed += (file.bytes.len + size - 1) / size;
    }
    if (needed > clusters) return error.NoSpace;
}

/// Shell-only synchronous operation on a newly formatted ESP. No VFS handles
/// or mounts are created. Restore the mounted volume before returning to the
/// shell (including on errors). Do not service deferred VFS work in this scope.
pub fn populateEsp(dev: *blockdev.BlockDevice, files: []const EspFile, step: *[]const u8, on_verify: *const fn () void) !void {
    const saved = volume;
    defer volume = saved;
    volume = .{};
    step.* = "read FAT32 boot sector";
    if (!probeVolume(dev) or volume.root_cluster != 2) return error.InvalidVolume;
    for (esp_dirs) |dir| {
        const path = if (std.mem.eql(u8, dir, "/EFI/BOOT") and std.mem.startsWith(u8, files[0].path, "/EFI/ZIRCONIUM/")) "/EFI/ZIRCONIUM" else dir;
        step.* = path;
        if (!makeDirectory(path)) return error.CreateDirectoryFailed;
    }
    for (files) |file| {
        step.* = file.path;
        try writeFreshFile(file);
    }
    step.* = "flush ESP";
    if (!blockdev.flush(dev)) return error.FlushFailed;
    on_verify();
    step.* = "reread FAT32 boot sector";
    if (!probeVolume(dev)) return error.InvalidVolume;
    for (files) |file| {
        step.* = file.path;
        try verifyFile(file);
    }
}

fn writeFreshFile(file: EspFile) !void {
    const parent = resolvePath(file.path) orelse return error.PathNotFound;
    const first = volume.next_alloc_hint;
    try writeRun(first, file.bytes);
    const entry = createDirEntry(parent.dir_cluster, parent.name, 0x20, first) orelse return error.CreateEntryFailed;
    if (!updateFileEntry(&.{ .slot = entry.slot, .first_cluster = first, .file_size = @intCast(file.bytes.len) }))
        return error.UpdateEntryFailed;
}

// Write consecutive clusters in one forward pass, without publishing a name.
fn writeRun(first: u32, bytes: []const u8) !void {
    const cluster_bytes = @as(usize, volume.sectors_per_cluster) * SECTOR_SIZE;
    const count: u32 = @intCast((bytes.len + cluster_bytes - 1) / cluster_bytes);
    if (count > volume.cluster_count + 2 - first) return error.NoSpace;
    const end = first + count;
    var cluster = first;
    while (cluster < end) {
        const index = cluster / 128;
        const sector = volume.fat_start_sector + index;
        var fat: [SECTOR_SIZE]u8 = undefined;
        if (!readSector(sector, &fat)) return error.ReadFatFailed;
        while (cluster < end and cluster / 128 == index) : (cluster += 1) {
            const offset = (cluster % 128) * 4;
            if (readU32(&fat, offset) != 0) return error.ClusterInUse;
            writeU32(&fat, offset, if (cluster + 1 == end) FAT32_EOC else cluster + 1);
        }
        for (0..volume.num_fats) |copy| {
            if (!writeSector(sector + copy * volume.fat_size_sectors, &fat)) return error.WriteFatFailed;
        }
    }
    volume.next_alloc_hint = end;

    const full = bytes.len / SECTOR_SIZE;
    if (!blockdev.writeSectors(volume.fat_dev orelse return error.WriteFailed, clusterToSector(first), full, bytes)) return error.WriteFailed;
    var remaining = bytes[full * SECTOR_SIZE ..];
    for (full..@as(usize, count) * volume.sectors_per_cluster) |i| {
        var sector: [SECTOR_SIZE]u8 = @splat(0);
        const n = @min(remaining.len, sector.len);
        @memcpy(sector[0..n], remaining[0..n]);
        if (!writeSector(clusterToSector(first) + i, &sector)) return error.WriteFailed;
        remaining = remaining[n..];
    }
}

fn verifyFile(file: EspFile) !void {
    const parent = resolvePath(file.path) orelse return error.VerifyPathFailed;
    const entry = (try lookup(parent.dir_cluster, parent.name)) orelse return error.VerifyEntryFailed;
    if (entryAttr(&entry.raw) & ATTR_DIRECTORY != 0 or entrySize(&entry.raw) != file.bytes.len)
        return error.VerifySizeFailed;
    try verifyChain(entryFirst(&entry.raw), file.bytes);
}

// Only the shell installer and updater use this scratch space. Both
// write consecutive clusters. Validate every link before reading runs.
var verify_buffer: [64 * SECTOR_SIZE]u8 = undefined;
fn verifyChain(first: u32, bytes: []const u8) !void {
    const Sha = std.crypto.hash.sha2.Sha256;
    var hash = Sha.init(.{});
    const cluster_bytes = @as(usize, volume.sectors_per_cluster) * SECTOR_SIZE;
    const count = (bytes.len + cluster_bytes - 1) / cluster_bytes;
    const limit = volume.cluster_count + 2;
    if (first < 2 or first >= limit or count > limit - first) return error.VerifyChainFailed;
    var fat: [SECTOR_SIZE]u8 = undefined;
    for (0..count) |i| {
        const cluster = first + @as(u32, @intCast(i));
        if (i == 0 or cluster % 128 == 0) {
            if (!readSector(volume.fat_start_sector + cluster / 128, &fat)) return error.VerifyFatFailed;
        }
        const link = readU32(&fat, cluster % 128 * 4) & FAT32_MASK;
        if (if (i + 1 == count) link < 0x0ffffff8 else link != cluster + 1) return error.VerifyChainFailed;
    }
    const dev = volume.fat_dev orelse return error.VerifyReadFailed;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = @min(bytes.len - offset, verify_buffer.len);
        if (!blockdev.readSectors(dev, clusterToSector(first) + offset / SECTOR_SIZE, (n + SECTOR_SIZE - 1) / SECTOR_SIZE, &verify_buffer)) return error.VerifyReadFailed;
        hash.update(verify_buffer[0..n]);
        offset += n;
    }
    var expected: [32]u8 = undefined;
    Sha.hash(bytes, &expected, .{});
    if (!std.mem.eql(u8, &expected, &hash.finalResult())) return error.Sha256Mismatch;
}

// The installer prefixes limine.conf with the disk GUID. The copy supplied
// by the loader distinguishes booting the installed system from a live ISO.
pub const id_prefix = "# zirconium-esp ";
pub const SystemId = [32]u8;

pub fn diskId(dev: *blockdev.BlockDevice) ?SystemId {
    var header: [SECTOR_SIZE]u8 = undefined;
    if (!blockdev.readSectors(dev, 1, 1, &header) or !std.mem.eql(u8, header[0..8], "EFI PART")) return null;
    return std.fmt.bytesToHex(header[56..72].*, .lower);
}

fn configId(bytes: []const u8) ?SystemId {
    if (bytes.len < id_prefix.len + 33 or !std.mem.startsWith(u8, bytes, id_prefix)) return null;
    return bytes[id_prefix.len..][0..32].*;
}

pub const root_prefix = "# zirconium-root ";
pub fn rootFromMenu(bytes: []const u8) ?SystemId {
    const off = id_prefix.len + 35;
    if (bytes.len < off + root_prefix.len + 32 or !std.mem.startsWith(u8, bytes[off..], root_prefix)) return null;
    return bytes[off + root_prefix.len ..][0..32].*;
}
pub fn bootRootId() ?SystemId {
    for (@import("../kernel/boot_modules.zig").list()) |mod| {
        if (std.mem.eql(u8, mod.name, "limine.conf")) return rootFromMenu(mod.bytes);
    }
    return null;
}
pub fn systemPartition() ?*partition.Partition {
    return partition.getPartitionFromDev(volume.fat_dev orelse return null);
}
pub fn bootSystemId() ?SystemId {
    for (@import("../kernel/boot_modules.zig").list()) |mod| {
        if (std.mem.eql(u8, mod.name, "limine.conf")) return configId(mod.bytes);
    }
    return null;
}

pub fn systemId() ?SystemId {
    const part = partition.getPartitionFromDev(volume.fat_dev orelse return null) orelse return null;
    const entry = findInDir(volume.root_cluster, "limine.conf") orelse return null;
    const first = entryFirst(&entry);
    if (first < 2 or first >= volume.cluster_count + 2 or entrySize(&entry) < id_prefix.len + 33) return null;
    var buf: [SECTOR_SIZE]u8 = undefined;
    if (!readSector(clusterToSector(first), &buf)) return null;
    const id = configId(&buf) orelse return null;
    if (part.gpt_guid) |g| if (std.mem.eql(u8, &id, &std.fmt.bytesToHex(g, .lower))) return id;
    const guid = diskId(part.parent_dev) orelse return null;
    if (!std.mem.eql(u8, &id, &guid)) return null;
    return id;
}

pub fn sync() bool {
    return fs_mounted and blockdev.flush(volume.fat_dev orelse return false);
}

fn freeRun(count: usize) !u32 {
    var buf: [SECTOR_SIZE]u8 = undefined;
    var run: u32 = 0;
    var cluster: u32 = 2;
    while (cluster < volume.cluster_count + 2) : (cluster += 1) {
        if (cluster == 2 or cluster % 128 == 0) {
            if (!readSector(volume.fat_start_sector + cluster / 128, &buf)) return error.ReadFatFailed;
        }
        if (readU32(&buf, cluster % 128 * 4) == 0) run += 1 else run = 0;
        if (run == count) return cluster + 1 - run;
    }
    return error.NoContiguousSpace;
}

/// Publish only after the new chain has been flushed and read back. An
/// ambiguous directory write must never free a potentially live chain.
pub fn replaceVerified(path: []const u8, bytes: []const u8) !void {
    if (!fs_mounted or bytes.len == 0 or bytes.len > MAX_U32) return error.InvalidFile;
    const parent = resolvePath(path) orelse return error.PathNotFound;
    const old = try lookup(parent.dir_cluster, parent.name);
    if (old) |entry| {
        if (entryAttr(&entry.raw) & ATTR_DIRECTORY != 0) return error.IsDirectory;
        for (file_cache[0..file_count]) |cached| {
            if (cached.used and std.meta.eql(cached.slot, entry.slot)) return error.FileBusy;
        }
    }
    const size = @as(usize, volume.sectors_per_cluster) * SECTOR_SIZE;
    const first = try freeRun((bytes.len + size - 1) / size);
    {
        // The run was entirely free before this operation. Until a directory
        // write is attempted we can reclaim it even after a partial write.
        errdefer freeChain(first);
        try writeRun(first, bytes);
        if (!sync()) return error.FlushFailed;
        try verifyChain(first, bytes);
    }
    const entry = old orelse createDirEntry(parent.dir_cluster, parent.name, 0x20, first) orelse return error.CreateEntryFailed;
    if (!updateFileEntry(&.{ .slot = entry.slot, .first_cluster = first, .file_size = @intCast(bytes.len) }))
        return error.UpdateEntryFailed;
    if (!sync()) return error.FlushFailed;
    try verifyFile(.{ .path = path, .bytes = bytes });
    if (old) |previous| {
        freeChain(entryFirst(&previous.raw));
        if (!sync()) return error.FlushFailed;
    }
}
