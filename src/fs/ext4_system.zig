//! Writable subset for Installer-created ext4 volumes only. Fixed geometry,
//! no journal, lazy group initialization, inline extent roots. All writes
//! go through a partition view. Foreign ext4 stays on the read-only path.
const std = @import("std");
const block = @import("blockdev.zig");
const Device = block.BlockDevice;
const B = [4096]u8;
const group_blocks = 32768;
const per = 256;
const tables = per / 16;
const metadata = 2 + tables;
const Guid = [16]u8;
const all = std.mem.eql;
fn get(comptime T: type, b: []const u8, o: usize) usize {
    return std.mem.readInt(T, b[o..][0..@sizeOf(T)], .little);
}
fn put(comptime T: type, b: []u8, o: usize, x: usize) void {
    std.mem.writeInt(T, b[o..][0..@sizeOf(T)], @truncate(x), .little);
}
fn crc(seed: u16, b: []const u8) u16 {
    var c = seed;
    for (b) |byte| {
        c ^= byte;
        for (0..8) |_| c = (c >> 1) ^ (if (c & 1 != 0) @as(u16, 0xa001) else 0);
    }
    return c;
}
fn mark(b: []u8, i: usize, set: bool) void {
    const mask = @as(u8, 1) << @intCast(i % 8);
    if (set) b[i / 8] |= mask else b[i / 8] &= ~mask;
}
fn bit(b: []const u8, i: usize) bool {
    return b[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
}
fn bitmap(b: *B, used: usize, total: usize) void {
    @memset(b, 0);
    for (0..used) |i| mark(b, i, true);
    @memset(b[(total + 7) / 8 ..], 255);
    for (total..(total + 7) / 8 * 8) |i| mark(b, i, true);
}
fn sum(uuid: Guid, g: usize, d: []const u8) u16 {
    var idx: [4]u8 = undefined;
    put(u32, &idx, 0, g);
    return crc(crc(crc(crc(0xffff, &uuid), &idx), d[0..30]), d[32..64]);
}

pub fn geometry(sectors: usize) !usize {
    var n = sectors / 8;
    // A short final group cannot contain even its own metadata.
    if (n % group_blocks < metadata + 1) n -= n % group_blocks;
    if (n < 2048 or n > group_blocks * 1024 * 1024) return error.UnsupportedGeometry;
    return n;
}
const Record = [256]u8;
fn fresh(directory: bool) Record {
    var r: Record = @splat(0);
    put(u16, &r, 0, if (directory) 0o40755 else 0o100644);
    put(u16, &r, 26, if (directory) 2 else 1);
    put(u32, &r, 32, 0x80000);
    put(u16, &r, 40, 0xf30a);
    put(u16, &r, 44, 4);
    put(u16, &r, 128, 32);
    return r;
}
fn length(r: *const Record) usize {
    return get(u32, r, 4) | (get(u32, r, 108) << 32);
}
fn resize(r: *Record, n: usize) void {
    put(u32, r, 4, n);
    put(u32, r, 108, n >> 32);
    put(u32, r, 28, ((n + 4095) / 4096) * 8);
}
fn extent(r: *Record, i: usize) []u8 {
    return r[52 + i * 12 ..][0..12];
}
fn addr(e: []const u8) usize {
    return get(u32, e, 8) | (get(u16, e, 6) << 32);
}
fn addExtent(r: *Record, logical: usize, p: usize) !void {
    const count = get(u16, r, 42);
    if (count > 0) {
        const e = extent(r, count - 1);
        const len = get(u16, e, 4);
        if (addr(e) + len == p and len < 32768) {
            put(u16, e, 4, len + 1);
            return;
        }
    }
    if (count == 4) return error.ExtentLimit;
    const e = extent(r, count);
    put(u32, e, 0, logical);
    put(u16, e, 4, 1);
    put(u16, e, 6, p >> 32);
    put(u32, e, 8, p);
    put(u16, r, 42, count + 1);
}
fn entry(b: []u8, id: usize, len: usize, name: []const u8, directory: bool) void {
    put(u32, b, 0, id);
    put(u16, b, 4, len);
    b[6] = @intCast(name.len);
    b[7] = if (directory) 2 else 1;
    @memcpy(b[8..][0..name.len], name);
}
fn initDir(b: *B, id: usize, parent: usize) void {
    @memset(b, 0);
    entry(b, id, 12, ".", true);
    entry(b[12..], parent, 4084, "..", true);
}
fn validName(name: []const u8) bool {
    return name.len > 0 and name.len <= 255 and !all(u8, name, ".") and !all(u8, name, "..") and std.mem.indexOfAny(u8, name, "/\x00") == null;
}

pub const Writer = struct {
    dev: *Device,
    registration: u64,
    uuid: Guid,
    blocks: usize,
    groups: usize,
    gdt: usize,
    failed: bool = false,
    super: B = undefined,
    desc: B = undefined,
    bits: B = undefined,
    data: B = undefined,
    directory: B = undefined,
    pub fn init(w: *Writer, dev: *Device, uuid: Guid) !void {
        if (dev.read_only or dev.sector_size != 512) return error.ReadOnly;
        w.dev = dev;
        w.registration = dev.registration;
        w.uuid = uuid;
        w.blocks = try geometry(block.totalSectors(dev));
        w.groups = (w.blocks + group_blocks - 1) / group_blocks;
        w.gdt = (w.groups + 63) / 64;
        w.failed = false;
    }
    fn read(w: *Writer, p: usize, b: *B) !void {
        if (p >= w.blocks or w.dev.registration != w.registration or !block.readSectors(w.dev, p * 8, 8, b)) return error.ReadFailed;
    }
    fn store(w: *Writer, p: usize, b: *const B) !void {
        if (w.failed or p >= w.blocks or w.dev.registration != w.registration or !block.writeSectors(w.dev, p * 8, 8, b)) {
            w.failed = true;
            return error.WriteFailed;
        }
    }
    fn sync(w: *Writer) !void {
        if (!block.flush(w.dev)) {
            w.failed = true;
            return error.FlushFailed;
        }
    }
    fn base(w: *Writer, g: usize) usize {
        return if (g == 0) 1 + w.gdt else g * group_blocks;
    }
    fn groupSize(w: *Writer, g: usize) usize {
        return @min(group_blocks, w.blocks - g * group_blocks);
    }
    fn descriptor(w: *Writer, g: usize) ![]u8 {
        if (g >= w.groups) return error.BadGroup;
        try w.read(1 + g / 64, &w.desc);
        const d = w.desc[g % 64 * 64 ..][0..64];
        if (get(u16, d, 30) != sum(w.uuid, g, d)) return error.BadGroup;
        for (0..3) |i| if ((get(u32, d, i * 4) | (get(u32, d, 32 + i * 4) << 32)) != w.base(g) + i) return error.BadGroup;
        return d;
    }
    fn commitGroup(w: *Writer, g: usize, d: []u8) !void {
        put(u16, d, 30, sum(w.uuid, g, d));
        try w.store(1 + g / 64, &w.desc);
    }
    pub fn format(w: *Writer) !void {
        @memset(&w.super, 0);
        const s = w.super[1024..];
        put(u32, s, 0, w.groups * per);
        put(u32, s, 4, w.blocks);
        put(u32, s, 336, w.blocks >> 32);
        const free = w.blocks - w.groups * metadata - 1 - w.gdt - 1;
        put(u32, s, 12, free);
        put(u32, s, 344, free >> 32);
        put(u32, s, 16, w.groups * per - 10);
        put(u32, s, 24, 2);
        put(u32, s, 28, 2);
        put(u32, s, 32, group_blocks);
        put(u32, s, 36, group_blocks);
        put(u32, s, 40, per);
        put(u16, s, 54, 0xffff);
        put(u16, s, 56, 0xef53);
        put(u16, s, 60, 2);
        put(u32, s, 76, 1);
        put(u32, s, 84, 11);
        put(u16, s, 88, 256);
        put(u32, s, 92, 0x200); // sparse_super2, no secondary copies
        put(u32, s, 96, 0xc2); // filetype, extents, 64bit
        put(u32, s, 100, 0x13); // sparse_super, large_file, gdt_csum
        @memcpy(s[104..120], &w.uuid);
        @memcpy(s[120..129], "ZIRCONIUM");
        put(u16, s, 254, 64);
        try w.store(0, &w.super);
        try w.sync();
        for (0..w.groups) |g| {
            if (g % 64 == 0) @memset(&w.desc, 0);
            const d = w.desc[g % 64 * 64 ..][0..64];
            const start = w.base(g);
            for (0..3) |i| {
                put(u32, d, i * 4, start + i);
                put(u32, d, 32 + i * 4, (start + i) >> 32);
            }
            const used_blocks = start % group_blocks + metadata + @as(usize, @intFromBool(g == 0));
            const used_inodes: usize = if (g == 0) 10 else 0;
            put(u16, d, 12, w.groupSize(g) - used_blocks);
            put(u16, d, 14, per - used_inodes);
            put(u16, d, 16, @intFromBool(g == 0));
            put(u16, d, 28, per - used_inodes);
            // Lazy bitmap/table initialization is described by the checksummed
            // descriptor. The final block bitmap must include tail padding.
            const lazy = g != 0 and g + 1 < w.groups;
            put(u16, d, 18, if (g == 0) 4 else if (lazy) 3 else 1);
            if (!lazy) {
                bitmap(&w.bits, used_blocks, w.groupSize(g));
                try w.store(start, &w.bits);
            }
            put(u16, d, 30, sum(w.uuid, g, d));
            if (g % 64 == 63 or g + 1 == w.groups) try w.store(1 + g / 64, &w.desc);
        }
        const start = w.base(0);
        bitmap(&w.bits, 10, per);
        try w.store(start + 1, &w.bits);
        @memset(&w.data, 0);
        for (0..tables) |i| try w.store(start + 2 + i, &w.data);
        var root = fresh(true);
        try addExtent(&root, 0, start + metadata);
        resize(&root, 4096);
        try w.save(2, &root);
        initDir(&w.data, 2, 2);
        try w.store(start + metadata, &w.data);
    }
    pub fn check(w: *Writer) !void {
        try w.read(0, &w.super);
        const s = w.super[1024..];
        if (get(u16, s, 58) != 1) return error.NeedsRecovery;
        if (!all(u8, s[104..120], &w.uuid) or !all(u8, s[120..129], "ZIRCONIUM") or get(u32, s, 0) != w.groups * per or
            (get(u32, s, 4) | (get(u32, s, 336) << 32)) != w.blocks or get(u32, s, 24) != 2 or get(u32, s, 32) != group_blocks or
            get(u32, s, 40) != per or get(u16, s, 88) != 256 or get(u16, s, 254) != 64 or get(u32, s, 92) != 0x200 or
            get(u32, s, 96) != 0xc2 or get(u32, s, 100) != 0x13) return error.WrongVolume;
        _ = try w.descriptor(0);
    }
    pub fn begin(w: *Writer) !void {
        if (w.failed) return error.NeedsRecovery;
        put(u16, &w.super, 1024 + 58, 0);
        try w.store(0, &w.super);
        try w.sync();
    }
    pub fn finish(w: *Writer) !void {
        try w.sync();
        put(u16, &w.super, 1024 + 58, 1);
        try w.store(0, &w.super);
        try w.sync();
    }
    fn save(w: *Writer, id: usize, r: *const Record) !void {
        if (id == 0 or id > w.groups * per) return error.BadInode;
        const idx = id - 1;
        const p = w.base(idx / per) + 2 + idx % per / 16;
        try w.read(p, &w.data);
        @memcpy(w.data[idx % 16 * 256 ..][0..256], r);
        try w.store(p, &w.data);
    }
    fn load(w: *Writer, id: usize) !Record {
        if (id == 0 or id > w.groups * per) return error.BadInode;
        const idx = id - 1;
        const g = idx / per;
        _ = try w.descriptor(g);
        try w.read(w.base(g) + 2 + idx % per / 16, &w.data);
        var r = w.data[idx % 16 * 256 ..][0..256].*;
        if (get(u32, &r, 32) != 0x80000 or get(u16, &r, 40) != 0xf30a or get(u16, &r, 42) > 4 or get(u16, &r, 46) != 0) return error.UnsupportedInode;
        var total: usize = 0;
        for (0..get(u16, &r, 42)) |i| {
            const e = extent(&r, i);
            const p = addr(e);
            const n = get(u16, e, 4);
            if (n == 0 or p + n > w.blocks or p < w.base(p / group_blocks) + metadata or p % group_blocks + n > group_blocks or get(u32, e, 0) != total) return error.BadExtent;
            total += n;
        }
        if (length(&r) > total * 4096 or total != (length(&r) + 4095) / 4096) return error.BadExtent;
        return r;
    }
    fn adjust(w: *Writer, d: []u8, is_inode: bool, allocating: bool, directory: bool) !void {
        const s = w.super[1024..];
        const off: usize = if (is_inode) 14 else 12;
        const so: usize = if (is_inode) 16 else 12;
        const n = get(u16, d, off);
        const total = get(u32, s, so) | (if (is_inode) 0 else get(u32, s, 344) << 32);
        if (allocating and (n == 0 or total == 0)) return error.NoSpace;
        const next = if (allocating) total - 1 else total + 1;
        put(u16, d, off, if (allocating) n - 1 else n + 1);
        put(u32, s, so, next);
        if (!is_inode) put(u32, s, 344, next >> 32);
        if (directory) {
            const dirs = get(u16, d, 16);
            if (!allocating and dirs == 0) return error.BadGroup;
            put(u16, d, 16, if (allocating) dirs + 1 else dirs - 1);
        }
    }
    fn allocate(w: *Writer, is_inode: bool, directory: bool, preferred: usize) !usize {
        for (0..w.groups) |step| {
            const g = (preferred + step) % w.groups;
            const d = try w.descriptor(g);
            if (get(u16, d, if (is_inode) 14 else 12) == 0) continue;
            const start = w.base(g);
            const p = start + @as(usize, @intFromBool(is_inode));
            const flag: usize = if (is_inode) 1 else 2;
            const flags = get(u16, d, 18);
            const first: usize = if (is_inode) (if (g == 0) 10 else 0) else start % group_blocks + metadata;
            const count = if (is_inode) per else w.groupSize(g);
            if (flags & flag != 0) {
                bitmap(&w.bits, first, count);
                if (is_inode) {
                    @memset(&w.data, 0);
                    for (0..tables) |i| try w.store(start + 2 + i, &w.data);
                }
                put(u16, d, 18, (flags & ~flag) | (if (is_inode) @as(usize, 4) else 0));
            } else try w.read(p, &w.bits);
            for (first..count) |i| {
                if (bit(&w.bits, i)) continue;
                mark(&w.bits, i, true);
                try w.adjust(d, is_inode, true, directory);
                if (is_inode) put(u16, d, 28, @min(get(u16, d, 28), per - i - 1));
                try w.store(p, &w.bits);
                try w.commitGroup(g, d);
                return if (is_inode) g * per + i + 1 else g * group_blocks + i;
            }
            return error.BadGroup;
        }
        return error.NoSpace;
    }
    fn release(w: *Writer, id: usize, is_inode: bool, directory: bool) !void {
        const g = if (is_inode) (id - 1) / per else id / group_blocks;
        const i = if (is_inode) (id - 1) % per else id % group_blocks;
        const d = try w.descriptor(g);
        const p = w.base(g) + @as(usize, @intFromBool(is_inode));
        try w.read(p, &w.bits);
        if (!bit(&w.bits, i)) return error.BadBitmap;
        mark(&w.bits, i, false);
        try w.adjust(d, is_inode, false, directory);
        try w.store(p, &w.bits);
        try w.commitGroup(g, d);
    }
    fn mapped(r: *Record, index: usize) !usize {
        for (0..get(u16, r, 42)) |i| {
            const e = extent(r, i);
            const start = get(u32, e, 0);
            if (index >= start and index - start < get(u16, e, 4)) return addr(e) + index - start;
        }
        return error.BadExtent;
    }
    fn dirBlock(w: *Writer, r: *Record) !usize {
        if (get(u16, r, 0) >> 12 != 4 or length(r) != 4096) return error.UnsupportedDirectory;
        const p = try mapped(r, 0);
        try w.read(p, &w.directory);
        return p;
    }
    fn itemLen(item: []const u8) !usize {
        if (item.len < 8) return error.BadDirectory;
        const n = get(u16, item, 4);
        if (n > item.len or n % 4 != 0 or n < 8 + @as(usize, item[6])) return error.BadDirectory;
        return n;
    }
    pub fn create(w: *Writer, parent: usize, name: []const u8, directory: bool) !usize {
        if (!validName(name)) return error.BadName;
        var pr = try w.load(parent);
        const p = try w.dirBlock(&pr);
        var off: usize = 0;
        var found: ?usize = null;
        while (off < 4096) {
            const item = w.directory[off..];
            const n = try itemLen(item);
            if (get(u32, item, 0) != 0 and all(u8, item[8..][0..item[6]], name)) return error.Exists;
            const used = if (get(u32, item, 0) == 0) 0 else std.mem.alignForward(usize, 8 + @as(usize, item[6]), 4);
            if (n - used >= 8 + name.len and found == null) found = off;
            off += n;
        }
        const item = w.directory[found orelse return error.DirectoryFull ..];
        const n = try itemLen(item);
        const used = if (get(u32, item, 0) == 0) 0 else std.mem.alignForward(usize, 8 + @as(usize, item[6]), 4);
        const id = try w.allocate(true, directory, (parent - 1) / per);
        var r = fresh(directory);
        if (directory) {
            const data = w.allocate(false, false, (id - 1) / per) catch |err| {
                try w.release(id, true, true);
                return err;
            };
            initDir(&w.data, id, parent);
            try w.store(data, &w.data);
            try addExtent(&r, 0, data);
            resize(&r, 4096);
            put(u16, &pr, 26, get(u16, &pr, 26) + 1);
            try w.save(parent, &pr);
        }
        try w.save(id, &r);
        if (used > 0) put(u16, item, 4, used);
        entry(item[used..], id, n - used, name, directory);
        try w.store(p, &w.directory);
        return id;
    }
    pub fn shorten(w: *Writer, id: usize, size: usize) !void {
        var r = try w.load(id);
        if (get(u16, &r, 0) >> 12 != 8 or size > length(&r)) return error.UnsupportedSize;
        const needed = (size + 4095) / 4096;
        var count = get(u16, &r, 42);
        while (count > 0) {
            const e = extent(&r, count - 1);
            const keep = needed -| get(u32, e, 0);
            const n = get(u16, e, 4);
            if (keep >= n) break;
            for (keep..n) |i| try w.release(addr(e) + i, false, false);
            if (keep > 0) {
                put(u16, e, 4, keep);
                break;
            }
            @memset(e, 0);
            count -= 1;
        }
        put(u16, &r, 42, count);
        resize(&r, size);
        try w.save(id, &r);
    }
    pub fn remove(w: *Writer, parent: usize, name: []const u8, id: usize) !void {
        if (id < 11 or !validName(name)) return error.BadName;
        var pr = try w.load(parent);
        const p = try w.dirBlock(&pr);
        var off: usize = 0;
        while (off < 4096) {
            const item = w.directory[off..];
            const n = try itemLen(item);
            if (get(u32, item, 0) == id and all(u8, item[8..][0..item[6]], name)) {
                const child = try w.load(id);
                if (get(u16, &child, 26) != 1) return error.UnsupportedInode;
                try w.shorten(id, 0);
                @memset(item[0..n], 0);
                put(u16, item, 4, n);
                try w.store(p, &w.directory);
                const zero: Record = @splat(0);
                try w.save(id, &zero);
                return w.release(id, true, false);
            }
            off += n;
        }
        return error.NotFound;
    }
    pub fn writeAt(w: *Writer, id: usize, offset: usize, bytes: []const u8) !usize {
        var r = try w.load(id);
        const size = length(&r);
        if (get(u16, &r, 0) >> 12 != 8 or offset > size) return error.UnsupportedSize;
        var n: usize = 0;
        while (n < bytes.len) {
            const pos = offset + n;
            const index = pos / 4096;
            const at = pos % 4096;
            const take = @min(4096 - at, bytes.len - n);
            var p: usize = undefined;
            if (index >= (size + 4095) / 4096) {
                p = w.allocate(false, false, if (index == 0) (id - 1) / per else (try mapped(&r, index - 1)) / group_blocks) catch |err| switch (err) {
                    error.NoSpace => break,
                    else => return err,
                };
                addExtent(&r, index, p) catch {
                    try w.release(p, false, false);
                    break;
                };
                @memset(&w.data, 0);
            } else {
                p = try mapped(&r, index);
                try w.read(p, &w.data);
            }
            @memcpy(w.data[at..][0..take], bytes[n..][0..take]);
            try w.store(p, &w.data);
            n += take;
        }
        if (offset + n > size) {
            resize(&r, offset + n);
            try w.save(id, &r);
        }
        return n;
    }
    pub fn verify(w: *Writer, id: usize, bytes: []const u8) !void {
        var r = try w.load(id);
        if (length(&r) != bytes.len) return error.WrongSize;
        const SHA = std.crypto.hash.sha2.Sha256;
        var expected: [32]u8 = undefined;
        SHA.hash(bytes, &expected, .{});
        var h = SHA.init(.{});
        var pos: usize = 0;
        while (pos < bytes.len) : (pos += 4096) {
            try w.read(try mapped(&r, pos / 4096), &w.data);
            h.update(w.data[0..@min(bytes.len - pos, 4096)]);
        }
        if (!all(u8, &expected, &h.finalResult())) return error.VerifyFailed;
    }
};
