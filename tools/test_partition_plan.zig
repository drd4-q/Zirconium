//! Run through test_partitions.py. All mutations are confined to RAM.
const std = @import("std");
const m = @import("plan");
const expect = std.testing.expect;
const fails = std.testing.expectError;
const io = std.Options.debug_io;
const cwd = std.Io.Dir.cwd();
const guard: m.Guard = .{ .boot_device = false, .read_only = false, .boot_id = null, .mounted = &.{} };
const n = 262144;
const Image = struct {
    data: []u8,
    pub fn read(a: Image, lba: u64, out: *m.Sector) !void {
        if (lba >= n) return error.BadRead;
        out.* = a.data[lba * 512 ..][0..512].*;
    }
    fn load(a: Image, name: []const u8) !void {
        const file = try cwd.openFile(io, name, .{});
        defer file.close(io);
        try expect(try file.readPositionalAll(io, a.data, 0) == a.data.len);
    }
};
fn key(p: *m.Plan, first: u64, last: u64) m.Key {
    return .{ .guid = p.nextGuid(), .range = .{ .first = first, .last = last } };
}
const seed: m.Guid = @splat(42);
pub fn main(init: std.process.Init) !void {
    const a: Image = .{ .data = try init.arena.allocator().alloc(u8, n * 512) };
    var s: m.Snapshot = undefined;
    var p: m.Plan = undefined;
    for ([_][]const u8{ "blank.img", "mbr.img", "one.img", "gap.img", "unknown.img", "4k.img" }, [_]m.Health{ .blank, .mbr, .healthy, .healthy, .healthy, .unsupported }) |name, health| {
        try a.load(name);
        try s.load(a, n, if (health == .unsupported) 4096 else 512, guard);
        try expect(s.health == health);
        p.init(&s, seed);
        if (health == .unsupported) {
            try fails(error.Unsupported, p.push(.{ .fresh = p.nextGuid() }));
            continue;
        }
        if (health == .mbr) try expect(s.legacy[0].?.first == 2048);
        if (health == .healthy) {
            const t = &p.preview;
            try expect(t.parts[0].?.fs == .unknown);
            const k = t.parts[0].?.key;
            try fails(error.Overlap, p.push(.{ .free_esp = key(&p, 2048, 133119) }));
            try fails(error.InvalidEsp, p.push(.{ .free_esp = key(&p, 16384, 18431) }));
            const free = key(&p, 16384, 147455);
            try p.push(.{ .free_esp = free });
            try p.validate();
            const index = try t.find(free);
            try expect(std.mem.eql(u8, t.entries[index][0..16], &m.esp_type_guid));
            try expect(std.mem.eql(u8, &t.entries[0], &s.tables[0].entries[0]));
            try fails(error.InvalidGuid, p.push(.{ .system_root = free.guid }));
            const root_guid = p.nextGuid();
            try p.push(.{ .system_root = root_guid });
            try p.validate();
            const split = free.range.first + 40 * 2048;
            const sys = try t.find(.{ .guid = root_guid, .range = .{ .first = split, .last = free.range.last } });
            try expect(t.parts[sys].?.fs == .ext4);
            try expect(t.parts[index].?.key.range.last == split - 1);
            try expect(std.mem.eql(u8, &t.entries[0], &s.tables[0].entries[0]));
            try p.undo();
            try expect(try t.find(free) == index);
            try p.undo();
            // Fixture entries have attribute bit 48, even when unformatted.
            try fails(error.ProtectedPartition, p.push(.{ .dedicated_esp = k }));
            try fails(error.UnknownFilesystem, p.push(.{ .format = .{ .key = k, .fs = .fat32 } }));
            try fails(error.UnknownFilesystem, p.push(.{ .label = .{ .key = k, .text = "TEST       ".* } }));
            if (t.parts[1] != null) {
                const r = t.gap(2048).?;
                try expect(r.first == 4096 and r.last == 8191);
                try p.push(.{ .create = key(&p, r.first, r.last) });
                try p.undo();
            }
            try p.push(.{ .delete = k });
            try p.undo();
            try expect(try t.find(k) == 0);
        }
        try p.push(.{ .fresh = p.nextGuid() });
        try fails(error.InvalidEsp, p.push(.{ .install_esp = key(&p, 2048, 133119) }));
        try p.push(.{ .install_esp = key(&p, 2048, p.preview.usable.last) });
        try p.validate();
        try expect(p.preview.parts[0].?.fs == .fat32);
        try expect(std.mem.eql(u8, p.preview.entries[0][0..16], &m.esp_type_guid));
        try p.undo();
        const k = key(&p, 2048, 133119);
        try expect(!std.meta.eql(k.guid, p.preview.disk));
        try p.push(.{ .create = k });
        try fails(error.Unaligned, p.push(.{ .create = key(&p, 133121, 135167) }));
        try fails(error.OutOfBounds, p.push(.{ .create = key(&p, 0, 2047) }));
        try fails(error.Overlap, p.push(.{ .create = key(&p, 4096, 8191) }));
        try fails(error.DuplicateGuid, p.push(.{ .create = k }));
        try fails(error.FormatFirst, p.push(.{ .label = .{ .key = k, .text = "DATA       ".* } }));
        try p.push(.{ .format = .{ .key = k, .fs = .fat16 } });
        try p.push(.{ .format = .{ .key = k, .fs = .fat32 } });
        try p.push(.{ .label = .{ .key = k, .text = "DATA       ".* } });
        try p.validate();
        try expect(std.mem.eql(u8, &p.preview.parts[0].?.label, "DATA       "));
        try p.undo();
        try p.undo();
        try expect(p.preview.parts[0].?.fs == .fat16);
        try expect(std.mem.eql(u8, p.preview.entries[0][0..16], &m.basic_data));
        p.clear();
        try expect(p.ready == (health == .healthy));
    }
    try a.load("one.img");
    const sb = a.data[(2048 + 2) * 512 ..][0..512];
    std.mem.writeInt(u16, sb[56..58], 0xef53, .little);
    std.mem.writeInt(u32, sb[96..100], 0x42, .little);
    @memcpy(sb[120..124], "DATA");
    try s.load(a, n, 512, guard);
    p.init(&s, seed);
    const ext = p.preview.parts[0].?;
    try expect(ext.fs == .ext4 and std.mem.eql(u8, &ext.label, "DATA       "));
    try fails(error.UnknownFilesystem, p.push(.{ .format = .{ .key = ext.key, .fs = .fat32 } }));
    try fails(error.UnknownFilesystem, p.push(.{ .label = .{ .key = ext.key, .text = "OTHER      ".* } }));
    try a.load("slot128.img");
    try s.load(a, n, 512, guard);
    try expect(s.health == .healthy and s.tables[0].parts[127] != null);
    const slot = &s.tables[0].entries[127];
    slot[0..16].* = m.basic_data;
    const selected = s.tables[0].parts[127].?.key;
    p.init(&s, seed);
    var moved = selected;
    moved.range.last -= 1;
    try fails(error.StaleTarget, p.push(.{ .dedicated_esp = moved }));
    try p.push(.{ .dedicated_esp = selected });
    try expect(std.mem.eql(u8, p.preview.entries[127][0..16], &m.esp_type_guid));
    try expect(std.mem.eql(u8, p.preview.entries[127][16..], slot[16..]));
    try p.undo();
    try expect(std.mem.eql(u8, &p.preview.entries[127], slot));
    try a.load("many.img");
    try s.load(a, n, 512, guard);
    try expect(s.health == .healthy);
    p.init(&s, seed);
    const first = p.preview.parts[0].?.key;
    const last = p.preview.parts[11].?.key;
    try expect(p.preview.parts[0].?.fs == .fat16);
    try expect(p.preview.parts[1].?.fs == .fat32);
    try expect(p.needsConfirmation(.{ .delete = first }));
    try p.push(.{ .delete = first });
    var stale = last;
    stale.range.last -= 1;
    try fails(error.StaleTarget, p.push(.{ .delete = stale }));
    stale = last;
    stale.guid = first.guid;
    try fails(error.StaleTarget, p.push(.{ .delete = stale }));
    try p.push(.{ .delete = last });
    try p.undo();
    try p.undo();
    try expect(std.mem.eql(u8, p.preview.bytes(), s.tables[0].bytes()));
    var g = guard;
    g.boot_id = std.fmt.bytesToHex(s.tables[0].disk, .lower);
    try s.load(a, n, 512, g);
    p.init(&s, seed);
    try fails(error.ProtectedDisk, p.push(.{ .delete = last }));
    g = guard;
    g.boot_device = true;
    try s.load(a, n, 512, g);
    p.init(&s, seed);
    try fails(error.ProtectedDisk, p.push(.{ .fresh = p.nextGuid() }));
    g = guard;
    g.mounted = &.{first.range};
    try s.load(a, n, 512, g);
    p.init(&s, seed);
    try fails(error.Mounted, p.push(.{ .delete = first }));
    try fails(error.Mounted, p.push(.{ .fresh = p.nextGuid() }));
    for ([_]usize{ 1, 2, n - 1, n - 33 }) |lba| {
        a.data[lba * 512 + 20] ^= 1;
        try s.load(a, n, 512, guard);
        try expect(s.health == .damaged);
        p.init(&s, seed);
        try fails(error.NeedsTable, p.push(.{ .delete = first }));
        try fails(error.InvalidRecovery, p.push(.{ .recover = if (lba < 3) .primary else .backup }));
        try p.push(.{ .recover = if (lba < 3) .backup else .primary });
        try expect(p.repairPrimaryFirst() == (lba < 3));
        try p.push(.{ .delete = first });
        try p.undo();
        try p.undo();
        try expect(!p.ready);
        a.data[lba * 512 + 20] ^= 1;
    }
    try s.load(a, n, 512, guard);
    p.init(&s, seed);
    a.data[512 + 16] ^= 1;
    a.data[(n - 1) * 512 + 16] ^= 1;
    var broken: m.Snapshot = undefined;
    try broken.load(a, n, 512, guard);
    try expect(broken.health == .damaged);
    p.init(&broken, seed);
    try fails(error.InvalidRecovery, p.push(.{ .recover = .primary }));
    try fails(error.InvalidRecovery, p.push(.{ .recover = .backup }));
    try fails(error.NeedsTable, p.push(.{ .delete = first }));
    try p.push(.{ .fresh = p.nextGuid() });
    try p.undo();
    try expect(!p.ready);
    a.data[512 + 16] ^= 1;
    a.data[(n - 1) * 512 + 16] ^= 1;
    p.init(&s, seed);
    try p.push(.{ .create = key(&p, 196608, 198655) });
    try p.validate();
    const t = &p.preview;
    try expect(t.parts[12] != null);
    try expect(std.mem.eql(u8, t.bytes()[0 .. 12 * 128], s.tables[0].bytes()[0 .. 12 * 128]));
    // Stop at every sector boundary, including partial arrays and both barriers.
    var check: m.Snapshot = undefined;
    for (try p.metadataPhases()) |phase| {
        const backup = phase == .backup_array or phase == .backup_header;
        const start: usize = if (backup) n - 33 else 2;
        switch (phase) {
            .backup_array, .primary_array => for (0..32) |j| {
                @memcpy(a.data[(start + j) * 512 ..][0..512], t.bytes()[j * 512 ..][0..512]);
                try check.load(a, n, 512, guard);
                try expect(check.valid[0] or check.valid[1]);
            },
            .backup_header, .primary_header => {
                const pos: usize = if (backup) n - 1 else 1;
                a.data[pos * 512 ..][0..512].* = t.header(n, backup);
            },
            else => {},
        }
        try check.load(a, n, 512, guard);
        try expect(check.valid[0] or check.valid[1]);
        if (phase == .flush_backup) {
            try expect(check.health == .divergent);
            var blocked: m.Plan = undefined;
            blocked.init(&check, seed);
            try fails(error.NeedsTable, blocked.push(.{ .delete = first }));
        }
    }
    try expect(check.health == .healthy);
    // Export only metadata for independent host verification.
    const out = try cwd.createFile(io, "metadata.bin", .{});
    defer out.close(io);
    try out.writePositionalAll(io, a.data[512 .. 34 * 512], 0);
    try out.writePositionalAll(io, a.data[(n - 33) * 512 ..], 33 * 512);
}
