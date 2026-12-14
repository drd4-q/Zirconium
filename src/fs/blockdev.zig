const std = @import("std");

pub const SECTOR_SIZE: usize = 512;

pub const BlockDevice = struct {
    readFn: *const fn (self: *BlockDevice, sector: u64, buf: []u8) bool,
    writeFn: *const fn (self: *BlockDevice, sector: u64, buf: []const u8) bool,
    totalSectorsFn: *const fn (self: *BlockDevice) u64,
    flushFn: *const fn (self: *BlockDevice) bool,
    name: [32]u8,
    sector_size: usize = SECTOR_SIZE,
    max_sectors: usize = 1,
    read_only: bool = false,
    registration: u64 = 0,
    timed_out: bool = false,
    // A mounted filesystem can retain this pointer after device removal.
    retained: bool = false,
};

pub const MAX_DEVICES = 8;
pub var devices: [MAX_DEVICES]*BlockDevice = undefined;
pub var device_count: usize = 0;
var next_registration: u64 = 0;

pub fn register(dev: *BlockDevice) bool {
    if (device_count == devices.len or findByName(name(dev)) != null) return false;
    next_registration += 1;
    dev.registration = next_registration;
    devices[device_count] = dev;
    device_count += 1;
    return true;
}

pub fn unregister(dev: *BlockDevice) void {
    for (devices[0..device_count], 0..) |entry, i| {
        if (entry != dev) continue;
        for (i + 1..device_count) |j| devices[j - 1] = devices[j];
        device_count -= 1;
        return;
    }
}

pub fn getDevice(index: usize) ?*BlockDevice {
    if (index < device_count) return devices[index];
    return null;
}

pub fn name(dev: *const BlockDevice) []const u8 {
    return std.mem.sliceTo(&dev.name, 0);
}

pub fn findByName(device_name: []const u8) ?*BlockDevice {
    for (devices[0..device_count]) |dev| {
        if (std.mem.eql(u8, name(dev), device_name)) return dev;
    }
    return null;
}

pub fn readSectors(dev: *BlockDevice, sector: u64, count: usize, buf: []u8) bool {
    if (!validRange(dev, sector, count, buf.len)) return false;
    var i: usize = 0;
    while (i < count) {
        const n = @min(count - i, dev.max_sectors);
        const offset = i * dev.sector_size;
        if (!dev.readFn(dev, sector + @as(u64, @intCast(i)), buf[offset..][0 .. n * dev.sector_size])) return false;
        i += n;
    }
    return true;
}

pub fn writeSectors(dev: *BlockDevice, sector: u64, count: usize, buf: []const u8) bool {
    if (dev.read_only or !validRange(dev, sector, count, buf.len)) return false;
    var i: usize = 0;
    while (i < count) {
        const n = @min(count - i, dev.max_sectors);
        const offset = i * dev.sector_size;
        if (!dev.writeFn(dev, sector + @as(u64, @intCast(i)), buf[offset..][0 .. n * dev.sector_size])) return false;
        i += n;
    }
    return true;
}

const zeros: [64 * SECTOR_SIZE]u8 = @splat(0);
pub fn writeZeros(dev: *BlockDevice, sector: u64, count: usize) bool {
    if (dev.sector_size != SECTOR_SIZE or sector > totalSectors(dev) or count > totalSectors(dev) - sector) return false;
    var pos: usize = 0;
    while (pos < count) {
        const n = @min(count - pos, zeros.len / SECTOR_SIZE);
        if (!writeSectors(dev, sector + pos, n, &zeros)) return false;
        pos += n;
    }
    return true;
}

fn validRange(dev: *BlockDevice, sector: u64, count: usize, buf_len: usize) bool {
    const sectors = totalSectors(dev);
    return dev.max_sectors != 0 and dev.sector_size != 0 and count <= buf_len / dev.sector_size and
        sector <= sectors and count <= sectors - sector;
}

pub fn flush(dev: *BlockDevice) bool {
    return dev.flushFn(dev);
}

pub fn totalSectors(dev: *BlockDevice) u64 {
    return dev.totalSectorsFn(dev);
}
