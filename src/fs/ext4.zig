//! One ext4 volume. Only a verified Zirconium installation can be writable.
//! All disk addresses are block numbers until the last conversion to LBA.
const std = @import("std");
const block = @import("blockdev.zig");
const vfs = @import("vfs.zig");
const FS = vfs.FileSystem;
const Handle = vfs.FileHandle;
const Device = block.BlockDevice;
const Node = struct {
    id: usize,
    size: u64,
    kind: vfs.FileType,
    tree: [60]u8,
};
const Volume = struct {
    dev: *Device,
    registration: u64,
    blocks: u64,
    bs: usize,
    inodes: usize,
    per_group: usize,
    inode_size: usize,
    desc_size: usize,
    table: usize,
    seed: ?u32,
};

var vol: Volume = undefined;
var mounted = false;
// Keep large buffers off task stacks. Refuse reentry instead of waiting
// while another task is blocked on I/O.
var busy: bool = false;
var buf: [4096]u8 align(16) = undefined;
var dir: [4096]u8 align(16) = undefined;
var handles: [32]Handle = undefined;
var used: [32]bool = @splat(false);
fn lock() bool {
    return @cmpxchgStrong(bool, &busy, false, true, .acquire, .monotonic) == null;
}
fn unlock() void {
    @atomicStore(bool, &busy, false, .release);
}
fn u16le(b: []const u8, off: usize) usize {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn u32le(b: []const u8, off: usize) usize {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
// ext4 stores the running CRC32C without a final inversion.
fn checksum(seed: u32, bytes: []const u8) u32 {
    var c = seed;
    for (bytes) |byte| {
        c ^= byte;
        for (0..8) |_| c = (c >> 1) ^ (if (c & 1 != 0) @as(u32, 0x82f63b78) else 0);
    }
    return c;
}
fn blockRead(n: u64, dest: *[4096]u8) !void {
    if (n >= vol.blocks or vol.dev.registration != vol.registration or block.findByName(block.name(vol.dev)) != vol.dev) return error.InvalidBlock;
    const sectors = vol.bs / 512;
    if (!block.readSectors(vol.dev, n * sectors, sectors, dest)) return error.ReadFailed;
}
fn inode(id: usize) !Node {
    if (id == 0 or id > vol.inodes) return error.BadInode;
    const group = (id - 1) / vol.per_group;
    const pos = group * vol.desc_size;
    try blockRead(vol.table + pos / vol.bs, &buf);
    const desc = buf[pos % vol.bs ..][0..vol.desc_size];
    var table = u32le(desc, 8);
    if (vol.desc_size == 64) table |= u32le(desc, 40) << 32;
    if (table == 0 or table >= vol.blocks) return error.BadGroup;
    const off = ((id - 1) % vol.per_group) * vol.inode_size;
    try blockRead(table + off / vol.bs, &buf);
    const raw = buf[off % vol.bs ..][0..vol.inode_size];
    if (vol.seed) |seed| {
        var num: [4]u8 = undefined;
        std.mem.writeInt(u32, &num, @intCast(id), .little);
        const initial = checksum(checksum(seed, &num), raw[100..104]);
        const high = raw.len > 128 and u16le(raw, 128) >= 4;
        const stored = u16le(raw, 124) | (if (high) u16le(raw, 130) << 16 else 0);
        @memset(raw[124..126], 0);
        if (high) @memset(raw[130..132], 0);
        const value = checksum(initial, raw);
        if (stored != (if (high) value else value & 0xffff)) return error.InodeChecksum;
    }
    const kind: vfs.FileType = switch (u16le(raw, 0) >> 12) {
        4 => .directory,
        8 => .file,
        else => return error.UnsupportedInode,
    };
    const flags = u32le(raw, 32);
    if (flags & 0x80000 == 0 or flags & 0x10100804 != 0 or u16le(raw, 26) == 0) return error.UnsupportedInode;
    const size = u32le(raw, 4) | (u32le(raw, 108) << 32);
    if (size > (@as(u64, 1) << 32) * vol.bs) return error.InvalidSize;
    return .{ .id = id, .kind = kind, .size = size, .tree = raw[40..100].* };
}

// A null mapping denotes a sparse hole or an unwritten extent.
fn physical(node: *const Node, logical: u64) !?u64 {
    var tree: []const u8 = &node.tree;
    var depth = u16le(tree, 6);
    if (depth > 5) return error.BadTree;
    while (true) {
        const count = u16le(tree, 2);
        const max = u16le(tree, 4);
        if (u16le(tree, 0) != 0xf30a or u16le(tree, 6) != depth or count > max or max > (tree.len - 12) / 12) return error.BadTree;
        var selected: ?[]const u8 = null;
        for (0..count) |i| {
            const entry = tree[12 + i * 12 ..][0..12];
            if (u32le(entry, 0) > logical) break;
            selected = entry;
        }
        const e = selected orelse return null;
        if (depth == 0) {
            const len = u16le(e, 4);
            const delta = logical - u32le(e, 0);
            if (len == 0) return error.BadTree;
            if (len > 32768 or delta >= len) return null;
            const start = u32le(e, 8) | (u16le(e, 6) << 32);
            if (start == 0 or start + len > vol.blocks) return error.InvalidBlock;
            return start + delta;
        }
        const child = u32le(e, 4) | (u16le(e, 8) << 32);
        if (child == 0) return error.BadTree;
        try blockRead(child, &buf);
        tree = buf[0..vol.bs];
        depth -= 1;
    }
}

fn scan(parent: *const Node, wanted: ?[]const u8, out: []vfs.DirEntry) !usize {
    if (parent.kind != .directory or parent.size % vol.bs != 0 or parent.size > vol.blocks * vol.bs) return error.BadDirectory;
    var n: usize = 0;
    for (0..parent.size / vol.bs) |i| {
        const p = try physical(parent, i) orelse return error.BadDirectory;
        try blockRead(p, &dir);
        var off: usize = 0;
        while (off < vol.bs) {
            const rec = dir[off..vol.bs];
            if (rec.len < 8) return error.BadDirectory;
            const len = u16le(rec, 4);
            const bytes: usize = rec[6];
            if (len < 8 + bytes or len > rec.len or len % 4 != 0) return error.BadDirectory;
            off += len;
            const id = u32le(rec, 0);
            if (id == 0 or bytes == 0) continue;
            const name = rec[8..][0..bytes];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (wanted) |w| {
                if (std.mem.eql(u8, name, w)) return id;
                continue;
            }
            if (n == out.len) return n;
            const child = inode(id) catch |err| switch (err) {
                error.UnsupportedInode => continue,
                else => return err,
            };
            out[n] = .{ .name = @splat(0), .name_len = bytes, .file_type = child.kind, .size = child.size };
            @memcpy(out[n].name[0..bytes], name);
            n += 1;
        }
    }
    if (wanted != null) return error.NotFound;
    return n;
}
fn resolve(path: []const u8) !Node {
    var node = try inode(2);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |name| node = try inode(try scan(&node, name, &.{}));
    return node;
}

var writer: @import("ext4_system.zig").Writer = undefined;
var writable = false;
const Parent = struct { id: usize, name: []const u8 };
fn parentOf(path: []const u8) !Parent {
    const sep = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.BadName;
    const node = try resolve(path[0..sep]);
    if (node.kind != .directory) return error.BadDirectory;
    return .{ .id = node.id, .name = path[sep + 1 ..] };
}
fn startWrite() !void {
    if (!writable or vol.dev.registration != vol.registration or block.findByName(block.name(vol.dev)) != vol.dev) return error.ReadOnly;
    try writer.begin();
}
fn writeError(err: anyerror) void {
    switch (err) {
        error.NoSpace, error.DirectoryFull, error.Exists, error.BadName, error.UnsupportedSize, error.UnsupportedInode, error.NotFound => writer.finish() catch {
            writer.failed = true;
        },
        else => writer.failed = true,
    }
}
fn createAt(path: []const u8, directory: bool) !usize {
    const p = try parentOf(path);
    try startWrite();
    const id = writer.create(p.id, p.name, directory) catch |err| {
        writeError(err);
        return err;
    };
    try writer.finish();
    return id;
}
fn shrink(id: usize, size: usize) bool {
    startWrite() catch return false;
    writer.shorten(id, size) catch |err| {
        writeError(err);
        return false;
    };
    writer.finish() catch return false;
    return true;
}
fn open(fs: *FS, path: []const u8, flags: vfs.OpenFlags) ?*Handle {
    if (!lock()) return null;
    defer unlock();
    if ((!writable or flags.directory) and (flags.write or flags.create or flags.truncate or flags.append)) return null;
    if (flags.truncate and !flags.write) return null;
    const i = std.mem.indexOfScalar(bool, &used, false) orelse return null;
    const node = resolve(path) catch |err| blk: {
        if (err != error.NotFound or !flags.create) return null;
        break :blk inode(createAt(path, false) catch return null) catch return null;
    };
    if (flags.directory != (node.kind == .directory)) return null;
    if (flags.truncate and node.size != 0 and !shrink(node.id, 0)) return null;
    used[i] = true;
    handles[i] = .{ .fs = fs, .inode = node.id, .flags = flags, .offset = if (flags.append and !flags.truncate) node.size else 0, .data = null };
    return &handles[i];
}
fn close(_: *FS, h: *Handle) void {
    for (&handles, 0..) |*item, i| if (item == h) {
        used[i] = false;
        return;
    };
}
fn read(_: *FS, h: *Handle, out: []u8) usize {
    if (!lock()) return 0;
    defer unlock();
    const node = inode(h.inode) catch return 0;
    if (node.kind != .file) return 0;
    var n: usize = 0;
    while (n < out.len and h.offset < node.size) {
        const off = h.offset % vol.bs;
        const len = @min(vol.bs - off, out.len - n, node.size - h.offset);
        if (physical(&node, h.offset / vol.bs) catch break) |p| {
            blockRead(p, &buf) catch break;
            @memcpy(out[n..][0..len], buf[off..][0..len]);
        } else @memset(out[n..][0..len], 0);
        n += len;
        h.offset += len;
    }
    return n;
}
fn readdir(_: *FS, path: []const u8, out: []vfs.DirEntry) usize {
    if (!lock()) return 0;
    defer unlock();
    const node = resolve(path) catch return 0;
    return scan(&node, null, out) catch 0;
}
fn stat(_: *FS, path: []const u8) ?vfs.StatInfo {
    if (!lock()) return null;
    defer unlock();
    const node = resolve(path) catch return null;
    return .{ .inode = node.id, .file_type = node.kind, .size = node.size };
}
fn seek(_: *FS, h: *Handle, offset: u64) bool {
    h.offset = offset;
    return true;
}
fn mkdir(_: *FS, path: []const u8) bool {
    if (!writable or !lock()) return false;
    defer unlock();
    _ = createAt(path, true) catch return false;
    return true;
}
fn unlink(_: *FS, path: []const u8) bool {
    if (!writable or !lock()) return false;
    defer unlock();
    const p = parentOf(path) catch return false;
    const n = resolve(path) catch return false;
    if (n.kind != .file) return false;
    for (used, 0..) |active, i| if (active and handles[i].inode == n.id) return false;
    startWrite() catch return false;
    writer.remove(p.id, p.name, n.id) catch |err| {
        writeError(err);
        return false;
    };
    writer.finish() catch return false;
    return true;
}
fn truncate(_: *FS, h: *Handle, size: u64) bool {
    if (!writable or !h.flags.write or !lock()) return false;
    defer unlock();
    return shrink(h.inode, size);
}
fn write(_: *FS, h: *Handle, data: []const u8) usize {
    if (!writable or !h.flags.write or !lock()) return 0;
    defer unlock();
    const pos = if (h.flags.append) (inode(h.inode) catch return 0).size else h.offset;
    startWrite() catch return 0;
    const n = writer.writeAt(h.inode, pos, data) catch |err| {
        writeError(err);
        return 0;
    };
    writer.finish() catch return 0;
    h.offset = pos + n;
    return n;
}
pub fn replaceVerified(path: []const u8, data: []const u8) !void {
    if (!writable or !lock()) return error.Busy;
    defer unlock();
    const id = if (resolve(path)) |node| node.id else |err| switch (err) {
        error.NotFound => try createAt(path, false),
        else => return err,
    };
    try startWrite();
    errdefer writer.failed = true;
    if (try writer.writeAt(id, 0, data) != data.len) return error.ShortWrite;
    try writer.shorten(id, data.len);
    try writer.finish();
    try writer.verify(id, data);
}

pub fn mount(dev: *Device) !u64 {
    return attach(dev, null);
}
pub const system_path = "/mnt/system";
var layout: @import("partition_plan.zig").Snapshot = undefined;
pub fn mountSystem(id: [32]u8) !void {
    const esp = @import("fat32.zig").systemPartition() orelse return error.SystemDiskMissing;
    try @import("partition_apply.zig").inspect(esp.parent_dev, &layout);
    if (layout.health != .healthy or esp.parent_dev.read_only) return error.InvalidGpt;
    const t = &layout.tables[0];
    const parts = @import("partition.zig");
    for (parts.partitions[0..parts.partition_count]) |*p| {
        if (!p.online or p.parent_dev != esp.parent_dev or p == esp) continue;
        const guid = p.gpt_guid orelse continue;
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(guid, .lower), &id)) continue;
        const idx = try t.find(.{ .guid = guid, .range = .{ .first = p.start_lba, .last = p.start_lba + p.sector_count - 1 } });
        if (!std.mem.eql(u8, t.entries[idx][0..16], &@import("partition_plan.zig").linux_data)) return error.WrongVolume;
        _ = try attach(&p.block_dev, guid);
        return;
    }
    return error.SystemDiskMissing;
}
fn attach(dev: *Device, uuid: ?[16]u8) !u64 {
    if (!lock()) return error.Busy;
    defer unlock();
    if (mounted or @import("partition.zig").overlapsMount(dev)) return error.Mounted;
    if (dev.sector_size != 512 or !block.readSectors(dev, 2, 2, &buf)) return error.ReadFailed;
    const s = buf[0..1024];
    if (u16le(s, 56) != 0xef53) return error.NotExt4;
    const incompat = u32le(s, 96);
    const ro = u32le(s, 100);
    if (u16le(s, 58) != 1 or incompat & 4 != 0 or ro & 0x10000 != 0) return error.NeedsRecovery;
    if (incompat & 0x42 != 0x42 or incompat & ~@as(usize, 0x22c2) != 0 or ro & 0x200 != 0) return error.UnsupportedFeatures;
    var seed: ?u32 = null;
    if (ro & 0x400 != 0) {
        if (s[373] != 1 or checksum(0xffffffff, s[0..1020]) != u32le(s, 1020)) return error.SuperChecksum;
        seed = if (incompat & 0x2000 != 0) @intCast(u32le(s, 624)) else checksum(0xffffffff, s[104..120]);
    }
    const shift = u32le(s, 24);
    if (shift > 2) return error.UnsupportedBlockSize;
    const bs = @as(usize, 1024) << @intCast(shift);
    const wide = incompat & 0x80 != 0;
    const blocks = u32le(s, 4) | (if (wide) u32le(s, 336) << 32 else 0);
    const desc = if (wide) u16le(s, 254) else 32;
    const size = u16le(s, 88);
    const per = u32le(s, 40);
    if (blocks == 0 or blocks > block.totalSectors(dev) / (bs / 512) or blocks > 1 << 48 or per == 0 or size < 128 or size > bs or !std.math.isPowerOfTwo(size) or (wide and desc != 64)) return error.BadGeometry;
    vol = .{ .dev = dev, .registration = dev.registration, .blocks = blocks, .bs = bs, .inodes = u32le(s, 0), .per_group = per, .inode_size = size, .desc_size = desc, .table = if (bs == 1024) 2 else 1, .seed = seed };
    const root = try inode(2);
    if (root.kind != .directory) return error.BadDirectory;
    var fs: FS = .{ .name = @splat(0), .mount_point = @splat(0), .mount_point_len = 0, .@"opaque" = null, .openFn = open, .closeFn = close, .readFn = read, .writeFn = write, .readdirFn = readdir, .mkdirFn = mkdir, .unlinkFn = unlink, .statFn = stat, .truncateFn = truncate, .seekFn = seek };
    if (uuid) |guid| {
        try writer.init(dev, guid);
        try writer.check();
    }
    if (!vfs.mount("ext4", if (uuid != null) system_path else "/mnt/ext4", &fs)) return error.MountFailed;
    writable = uuid != null;
    dev.retained = true;
    mounted = true;
    return blocks * bs;
}

pub const Usage = struct {
    path: []const u8,
    total: u64,
    free: u64,
    free_inodes: u64,
};
pub fn usage() ?Usage {
    if (!mounted or !lock()) return null;
    defer unlock();
    blockRead(1024 / vol.bs, &buf) catch return null;
    const s = buf[1024 % vol.bs ..][0..1024];
    const free = u32le(s, 12) | (if (vol.desc_size == 64) u32le(s, 344) << 32 else 0);
    if (free > vol.blocks) return null;
    return .{
        .path = if (writable) system_path else "/mnt/ext4",
        .total = vol.blocks * vol.bs,
        .free = free * vol.bs,
        .free_inodes = u32le(s, 16),
    };
}
