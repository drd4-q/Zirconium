//! Read-only disk snapshot and replayable editor state. Keep these large
//! objects in caller-owned storage, never on the kernel interrupt stack.
const std = @import("std");
const mem = std.mem;
const crc = std.hash.Crc32.hash;
pub const Guid = [16]u8;
pub const Sector = [512]u8;
const Entry = [128]u8;
const zero: Guid = @splat(0);
pub const esp_start_lba = 2048;
pub const esp_type_guid = [16]u8{
    0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
    0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b,
};

pub const basic_data: Guid = .{ 0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7 };
pub const Fs = enum { unknown, empty, fat16, fat32, ext4 };
pub const Range = struct {
    first: u64,
    last: u64,
    pub fn overlaps(a: Range, b: Range) bool {
        return a.first <= b.last and b.first <= a.last;
    }
};
pub const Key = struct { guid: Guid, range: Range };
pub const Part = struct {
    key: Key,
    fs: Fs,
    label: [11]u8 = @splat(' '),
};
fn get(comptime T: type, bytes: []const u8, at: usize) T {
    return mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}
fn put(bytes: []u8, at: usize, value: anytype) void {
    mem.writeInt(@TypeOf(value), bytes[at..][0..@sizeOf(@TypeOf(value))], value, .little);
}
fn same(a: Guid, b: Guid) bool {
    return mem.eql(u8, &a, &b);
}
pub const Table = struct {
    disk: Guid = zero,
    usable: Range = .{ .first = 34, .last = 0 },
    count: usize = 128,
    entries: [128]Entry = @splat(@splat(0)),
    parts: [128]?Part = @splat(null),

    pub fn bytes(t: *const Table) []const u8 {
        return mem.asBytes(&t.entries)[0 .. t.count * 128];
    }
    fn check(t: *const Table, key: Key) !void {
        const r = key.range;
        if (r.first > r.last or r.first < t.usable.first or r.last > t.usable.last) return error.OutOfBounds;
        if (same(key.guid, zero) or same(key.guid, t.disk)) return error.InvalidGuid;
        for (&t.parts) |slot| if (slot) |p| {
            if (same(key.guid, p.key.guid)) return error.DuplicateGuid;
            if (r.overlaps(p.key.range)) return error.Overlap;
        };
    }
    pub fn find(t: *const Table, key: Key) !usize {
        for (&t.parts, 0..) |slot, i| if (slot) |p| {
            if (std.meta.eql(key, p.key)) return i;
        };
        return error.StaleTarget;
    }
    /// First free interval at or after cursor, independent of GPT slot order.
    pub fn gap(t: *const Table, cursor: u64) ?Range {
        var start = @max(cursor, t.usable.first);
        while (start <= t.usable.last) {
            var end = t.usable.last;
            for (&t.parts) |slot| {
                const p = slot orelse continue;
                const r = p.key.range;
                if (r.last < start) continue;
                if (r.first <= start) {
                    start = r.last + 1;
                    break;
                }
                end = @min(end, r.first - 1);
            } else return .{ .first = start, .last = end };
        }
        return null;
    }
    pub fn header(t: *const Table, sectors: u64, backup: bool) Sector {
        var h: Sector = @splat(0);
        @memcpy(h[0..8], "EFI PART");
        put(&h, 8, @as(u32, 0x10000));
        put(&h, 12, @as(u32, 92));
        put(&h, 24, if (backup) sectors - 1 else @as(u64, 1));
        put(&h, 32, if (backup) @as(u64, 1) else sectors - 1);
        put(&h, 40, t.usable.first);
        put(&h, 48, t.usable.last);
        h[56..72].* = t.disk;
        put(&h, 72, if (backup) sectors - 1 - (t.count + 3) / 4 else @as(u64, 2));
        put(&h, 80, @as(u32, @intCast(t.count)));
        put(&h, 84, @as(u32, 128));
        put(&h, 88, crc(t.bytes()));
        put(&h, 16, crc(h[0..92]));
        return h;
    }
};

fn probe(part: *Part, b: *const Sector) void {
    // Treat unrecognised contents conservatively, including zero boot sectors.
    if (get(u16, b, 510) != 0xaa55 or get(u16, b, 11) != 512 or b[13] == 0 or !std.math.isPowerOfTwo(b[13]) or b[13] > 128 or b[16] == 0 or get(u16, b, 14) == 0) return;
    const size16 = get(u16, b, 19);
    const size: u64 = if (size16 != 0) size16 else get(u32, b, 32);
    const fat16 = get(u16, b, 22);
    const fat: u64 = if (fat16 != 0) fat16 else get(u32, b, 36);
    const root = get(u16, b, 17);
    const data = get(u16, b, 14) + fat * b[16] + (@as(u64, root) + 15) / 16;
    if (size <= data or size > part.key.range.last - part.key.range.first + 1) return;
    const clusters = (size - data) / b[13];
    if (clusters >= 4085 and clusters < 65525 and fat16 != 0 and root != 0 and fat * 256 >= clusters + 2) {
        part.fs = .fat16;
        part.label = b[43..54].*;
    } else if (clusters >= 65525 and clusters <= 0xfffffee and fat16 == 0 and root == 0 and fat * 128 >= clusters + 2 and get(u32, b, 44) >= 2) {
        part.fs = .fat32;
        part.label = b[71..82].*;
    }
}

pub const Copy = enum { primary, backup };
pub const Health = enum { blank, mbr, unsupported, damaged, divergent, healthy };
pub const Guard = struct {
    // Supply physical boot identity as well as any installed-system ID.
    boot_device: bool,
    read_only: bool,
    boot_id: ?[32]u8,
    mounted: []const Range,
};
pub const Snapshot = struct {
    sectors: u64,
    fingerprint: [32]u8 = @splat(0),
    registration: u64 = 0,
    health: Health = .unsupported,
    tables: [2]Table = .{ .{}, .{} },
    valid: [2]bool = .{ false, false },
    locked: bool = false,
    // MBR slots have no partition GUID and never become editable keys.
    legacy: [4]?Range = @splat(null),
    mounts: [128]Range = undefined,
    nmounts: usize = 0,

    /// Reader supplies read(lba, *Sector) !void on the whole device.
    pub noinline fn load(s: *Snapshot, reader: anytype, sectors: u64, sector_size: u32, guard: Guard) !void {
        s.* = .{ .sectors = sectors, .locked = guard.boot_device or guard.read_only };
        if (sector_size != 512 or sectors < 68) return;
        if (guard.mounted.len > s.mounts.len) return error.TooManyMounts;
        s.nmounts = guard.mounted.len;
        @memcpy(s.mounts[0..s.nmounts], guard.mounted);
        var mbr: Sector = undefined;
        try reader.read(0, &mbr);
        var protective = false;
        var legacy = false;
        for (0..4) |i| {
            const kind = mbr[450 + 16 * i];
            if (kind == 0xee) protective = true else if (kind != 0) legacy = true;
        }
        var signature = false;
        var unsupported = false;
        for (0..2) |i| {
            var h: Sector = undefined;
            try reader.read(if (i == 0) 1 else sectors - 1, &h);
            if (guard.boot_id) |id| if (std.ascii.eqlIgnoreCase(&id, &std.fmt.bytesToHex(h[56..72], .lower))) {
                s.locked = true;
            };
            if (!mem.eql(u8, h[0..8], "EFI PART")) continue;
            signature = true;
            s.valid[i] = try s.decode(reader, &h, i, &unsupported);
            if (guard.boot_id) |id| {
                for (&s.tables[i].parts) |slot| if (slot) |part| {
                    if (std.ascii.eqlIgnoreCase(&id, &std.fmt.bytesToHex(part.key.guid, .lower))) s.locked = true;
                };
            }
        }
        if (unsupported or (legacy and (signature or protective))) return;
        if (!signature and !protective) {
            s.health = if (mem.allEqual(u8, &mbr, 0)) .blank else .mbr;
            if (get(u16, &mbr, 510) == 0xaa55) {
                for (&s.legacy, 0..) |*slot, i| {
                    const off = 446 + i * 16;
                    const start: u64 = get(u32, &mbr, off + 8);
                    const size: u64 = get(u32, &mbr, off + 12);
                    if (mbr[off + 4] != 0 and start > 0 and size > 0 and start + size <= sectors)
                        slot.* = .{ .first = start, .last = start + size - 1 };
                }
            }
            return;
        }
        s.health = .damaged;
        if (!s.valid[0] or !s.valid[1] or !protective or get(u16, &mbr, 510) != 0xaa55) return;
        const a = &s.tables[0];
        const b = &s.tables[1];
        s.health = if (same(a.disk, b.disk) and std.meta.eql(a.usable, b.usable) and mem.eql(u8, a.bytes(), b.bytes())) .healthy else .divergent;
    }
    fn decode(s: *Snapshot, reader: anytype, h: *Sector, i: usize, unsupported: *bool) !bool {
        const checksum = get(u32, h, 16);
        put(h, 16, @as(u32, 0));
        const len = get(u32, h, 12);
        if (len < 92 or len > 512 or checksum != crc(h[0..len])) return false;
        const t = &s.tables[i];
        t.count = get(u32, h, 80);
        const n = s.sectors;
        if (t.count == 0) return false;
        if (len != 92 or get(u32, h, 8) != 0x10000 or t.count > 128 or get(u32, h, 84) != 128) {
            unsupported.* = true;
            return false;
        }
        const blocks = (t.count + 3) / 4;
        const start = get(u64, h, 72);
        if (get(u64, h, 24) != (if (i == 0) @as(u64, 1) else n - 1) or get(u64, h, 32) != (if (i == 0) n - 1 else @as(u64, 1))) return false;
        if (start != (if (i == 0) @as(u64, 2) else n - 1 - blocks)) {
            unsupported.* = true;
            return false;
        }
        t.disk = h[56..72].*;
        t.usable = .{ .first = get(u64, h, 40), .last = get(u64, h, 48) };
        if (same(t.disk, zero) or t.usable.first < 34 or t.usable.last > n - 34 or t.usable.first > t.usable.last) return false;
        const raw = mem.asBytes(&t.entries);
        for (0..blocks) |k| try reader.read(start + k, raw[k * 512 ..][0..512]);
        if (crc(t.bytes()) != get(u32, h, 88)) return false;
        for (t.entries[0..t.count], 0..) |*e, j| {
            if (same(e[0..16].*, zero)) continue;
            const key: Key = .{ .guid = e[16..32].*, .range = .{ .first = get(u64, e, 32), .last = get(u64, e, 40) } };
            t.check(key) catch return false;
            t.parts[j] = .{ .key = key, .fs = .unknown };
        }
        for (&t.parts) |*slot| if (slot.*) |*p| {
            var boot: Sector = undefined;
            try reader.read(p.key.range.first, &boot);
            probe(p, &boot);
            // The ext superblock starts 1024 bytes into the partition.
            if (p.fs == .unknown and p.key.range.last - p.key.range.first >= 3) {
                try reader.read(p.key.range.first + 2, &boot);
                if (get(u16, &boot, 56) == 0xef53 and get(u32, &boot, 96) & 0x40 != 0) {
                    p.fs = .ext4;
                    for (&p.label, boot[120..131]) |*c, byte| {
                        if (byte == 0) break;
                        c.* = if (std.ascii.isPrint(byte)) byte else '?';
                    }
                }
            }
        };
        return true;
    }
};

pub const linux_data: Guid = .{ 0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4 };
pub const free_esp_sectors: u64 = 64 * 2048;

pub const Operation = union(enum) {
    fresh: Guid,
    recover: Copy,
    create: Key,
    install_esp: Key,
    free_esp: Key,
    dedicated_esp: Key,
    system_root: Guid,
    delete: Key,
    format: struct { key: Key, fs: Fs },
    label: struct { key: Key, text: [11]u8 },
};

// Metadata phases only. The executor must honour each flush barrier.
// If the backup is the only good copy, repair the primary from it before
// starting this sequence. Blank media has no old GPT to preserve.
pub const Phase = enum { backup_array, backup_header, flush_backup, primary_array, primary_header, flush_primary };
const phases = [_]Phase{ .backup_array, .backup_header, .flush_backup, .primary_array, .primary_header, .flush_primary };

pub const Plan = struct {
    source: *const Snapshot,
    preview: Table = .{},
    ready: bool = false,
    queue: [128]Operation = undefined,
    len: usize = 0,
    seed: Guid,
    serial: u64 = 0,

    /// Caller provides fresh per-session entropy. GUIDs are stored in GPT byte order.
    pub fn init(p: *Plan, s: *const Snapshot, seed: Guid) void {
        p.* = .{ .source = s, .seed = seed };
        p.reset();
    }
    fn reset(p: *Plan) void {
        p.ready = p.source.health == .healthy;
        if (p.ready) {
            @memcpy(mem.asBytes(&p.preview), mem.asBytes(&p.source.tables[0]));
        } else p.preview = .{};
    }
    fn used(p: *const Plan, g: Guid) bool {
        if (same(g, zero) or same(g, p.preview.disk)) return true;
        for (&p.source.tables) |*t| {
            if (same(t.disk, g)) return true;
            for (&t.parts) |slot| if (slot) |part| {
                if (same(part.key.guid, g)) return true;
            };
        }
        for (p.queue[0..p.len]) |op| switch (op) {
            .create => |k| if (same(k.guid, g)) return true,
            .fresh => |id| if (same(id, g)) return true,
            else => {},
        };
        return false;
    }
    pub fn nextGuid(p: *Plan) Guid {
        while (true) {
            p.serial += 1;
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            hash.update(&p.seed);
            hash.update(mem.asBytes(&p.serial));
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            var g = digest[0..16].*;
            g[7] = (g[7] & 15) | 0x40;
            g[8] = (g[8] & 63) | 0x80;
            if (!p.used(g)) return g;
        }
    }
    pub fn push(p: *Plan, op: Operation) !void {
        if (p.len == p.queue.len) return error.QueueFull;
        try p.apply(op);
        p.queue[p.len] = op;
        p.len += 1;
    }
    pub fn undo(p: *Plan) !void {
        if (p.len == 0) return error.EmptyQueue;
        p.len -= 1;
        try p.validate();
    }
    pub fn needsConfirmation(p: *const Plan, op: Operation) bool {
        const k = switch (op) {
            .fresh, .recover, .install_esp, .free_esp, .dedicated_esp, .system_root => return true,
            .create => return false,
            .delete => op.delete,
            .format => op.format.key,
            .label => op.label.key,
        };
        for (&p.source.tables, 0..) |*t, i| {
            if (!p.source.valid[i]) continue;
            for (&t.parts) |slot| if (slot) |part| {
                if (k.range.overlaps(part.key.range)) return true;
            };
        }
        return false;
    }
    pub fn clear(p: *Plan) void {
        p.len = 0;
        p.reset();
    }
    pub noinline fn validate(p: *Plan) !void {
        const n = p.len;
        p.clear();
        while (p.len < n) : (p.len += 1) p.apply(p.queue[p.len]) catch |err| {
            p.len = n;
            p.ready = false;
            return err;
        };
    }
    /// Restore from the untouched backup first if the primary failed CRC.
    /// The executor must use source.tables[1] for this prefix, even if the
    /// preview already contains further edits or a new disk GUID.
    pub fn repairPrimaryFirst(p: *const Plan) bool {
        return p.source.valid[1] and (!p.source.valid[0] or (p.len > 0 and p.queue[0] == .recover and p.queue[0].recover == .backup));
    }
    pub fn metadataPhases(p: *const Plan) ![]const Phase {
        if (!p.ready or p.len == 0 or p.source.locked) return error.NoPlan;
        return &phases;
    }
    fn unmounted(p: *const Plan, r: Range) !void {
        for (p.source.mounts[0..p.source.nmounts]) |m| if (r.overlaps(m)) return error.Mounted;
    }
    fn apply(p: *Plan, op: Operation) !void {
        const s = p.source;
        if (s.locked) return error.ProtectedDisk;
        if (s.health == .unsupported) return error.Unsupported;
        const t = &p.preview;
        switch (op) {
            .fresh, .recover => {
                if (p.len != 0) return error.ClearFirst;
                if (s.nmounts != 0) return error.Mounted;
                if (op == .fresh) {
                    if (p.used(op.fresh)) return error.InvalidGuid;
                    t.* = .{ .disk = op.fresh, .usable = .{ .first = 34, .last = s.sectors - 34 } };
                } else {
                    const i = @backingInt(op.recover);
                    if (!s.valid[i] or s.health == .healthy) return error.InvalidRecovery;
                    t.* = s.tables[i];
                }
                p.ready = true;
                return;
            },
            else => if (!p.ready) return error.NeedsTable,
        }
        if (op == .system_root) {
            // Split only the extent already authorized by the installer.
            // No other GPT entry can shrink, even on replay.
            if (p.len == 0) return error.InvalidEsp;
            const original = switch (p.queue[p.len - 1]) {
                .dedicated_esp => |k| k,
                .install_esp => |k| k,
                .free_esp => |k| k,
                else => return error.InvalidEsp,
            };
            const i = try t.find(original);
            const r = original.range;
            const n = r.last - r.first + 1;
            if (n < 48 * 2048) return error.UnsupportedGeometry;
            const start = r.first + (if (n >= 128 * 2048) @as(u64, 64) else 40) * 2048;
            if (p.used(op.system_root) or same(original.guid, op.system_root)) return error.InvalidGuid;
            for (t.parts[0..t.count], 0..) |slot, j| {
                if (slot != null) continue;
                t.parts[i].?.key.range.last = start - 1;
                put(&t.entries[i], 40, start - 1);
                const e = &t.entries[j];
                e.* = @splat(0);
                e[0..16].* = linux_data;
                e[16..32].* = op.system_root;
                put(e, 32, start);
                put(e, 40, r.last);
                for ("Zirconium root", 0..) |ch, k| put(e, 56 + k * 2, @as(u16, ch));
                t.parts[j] = .{ .key = .{ .guid = op.system_root, .range = .{ .first = start, .last = r.last } }, .fs = .ext4, .label = "ZIRCONIUM  ".* };
                return;
            }
            return error.TableFull;
        }
        if (op == .dedicated_esp) {
            if (s.health != .healthy or p.len != 0) return error.InvalidEsp;
            const k = op.dedicated_esp;
            const i = try t.find(k);
            try p.unmounted(k.range);
            const e = &t.entries[i];
            if (!same(e[0..16].*, basic_data) or get(u64, e, 48) != 0 or t.parts[i].?.fs != .unknown) return error.ProtectedPartition;
            if (k.range.first % 2048 != 0) return error.Unaligned;
            // Only the type changes. The executor must prove every sector
            // is zero before committing this conversion.
            e[0..16].* = esp_type_guid;
            t.parts[i] = .{ .key = k, .fs = .fat32, .label = "NO NAME    ".* };
            return;
        }
        const esp = op == .install_esp or op == .free_esp;
        if (op == .create or esp) {
            const k = if (op == .free_esp) op.free_esp else if (esp) op.install_esp else op.create;
            const r = k.range;
            try t.check(k);
            if (p.used(k.guid)) return error.InvalidGuid;
            // The whole-disk installer uses the last usable sector, just
            // before the backup array. Normal editor extents stay MiB aligned.
            if (op == .free_esp) {
                if (s.health != .healthy or p.len != 0 or r.first % 2048 != 0 or (r.last + 1) % 2048 != 0 or r.last - r.first + 1 < free_esp_sectors) return error.InvalidEsp;
            } else if (esp) {
                if (p.len != 1 or p.queue[0] != .fresh or r.first != esp_start_lba or r.last != t.usable.last) return error.InvalidEsp;
            } else if (r.first % 2048 != 0 or (r.last + 1) % 2048 != 0) return error.Unaligned;
            try p.unmounted(r);
            for (t.parts[0..t.count], 0..) |slot, i| {
                if (slot != null) continue;
                const e = &t.entries[i];
                e.* = @splat(0);
                e[0..16].* = if (esp) esp_type_guid else basic_data;
                if (esp) for ("EFI System Partition", 0..) |ch, j| {
                    put(e, 56 + 2 * j, @as(u16, ch));
                };
                e[16..32].* = k.guid;
                put(e, 32, r.first);
                put(e, 40, r.last);
                t.parts[i] = if (esp) .{ .key = k, .fs = .fat32, .label = "NO NAME    ".* } else .{ .key = k, .fs = .empty };
                return;
            }
            return error.TableFull;
        }
        const k = switch (op) {
            .delete => op.delete,
            .format => op.format.key,
            .label => op.label.key,
            else => unreachable,
        };
        const i = try t.find(k);
        try p.unmounted(k.range);
        const part = &t.parts[i].?;
        if (op == .delete) {
            t.parts[i] = null;
            t.entries[i] = @splat(0);
            return;
        }
        if (part.fs == .unknown or part.fs == .ext4) return error.UnknownFilesystem;
        if (op == .format) {
            const size = k.range.last - k.range.first + 1;
            if (k.range.first > 0xffffffff) return error.UnsupportedGeometry;
            switch (op.format.fs) {
                // Minimum sectors including reserved area, FATs and root.
                .fat16 => if (size < 4150 or size > 524288) return error.UnsupportedGeometry,
                .fat32 => if (size < 66581 or size > 0xffffffff) return error.UnsupportedGeometry,
                else => return error.UnknownFilesystem,
            }
            part.fs = op.format.fs;
            part.label = if (part.fs == .fat16) "ZIRCONIUM  ".* else "NO NAME    ".*;
            t.entries[i][0..16].* = basic_data;
        } else {
            if (part.fs == .empty) return error.FormatFirst;
            for (op.label.text) |c| if (c < 32 or c > 126 or mem.findScalar(u8, "\"*+,./:;<=>?[\\]|", c) != null) return error.InvalidLabel;
            if (op.label.text[0] == ' ') return error.InvalidLabel;
            part.label = op.label.text;
            for (&part.label) |*c| c.* = std.ascii.toUpper(c.*);
        }
    }
};
