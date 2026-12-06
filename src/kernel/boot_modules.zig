//! Multiboot 1 modules stay in their original physical pages. Reserve both
//! the payload and all data that describes it before the first PMM allocation.
const std = @import("std");
const serial = @import("../system/serial.zig");

const physical_limit = @as(usize, 1) << 32;
const modules_flag = 1 << 3;
const max_modules = 256;
const max_string_bytes = 4096;

const RawModule = extern struct {
    start: u32,
    end: u32,
    string: u32,
    reserved: u32,
};

pub const Module = struct {
    bytes: []const u8,
    name: []const u8,
};

var modules: [max_modules]Module = undefined;
var module_count: usize = 0;

fn readWord(addr: usize) u32 {
    const word: *align(1) const u32 = @ptrFromInt(addr);
    return word.*;
}

pub fn init(mbi: usize, reserve: *const fn (usize, usize) void) error{InvalidModules}!void {
    module_count = 0;
    if (mbi == 0) return;
    if (mbi > physical_limit - 128) return error.InvalidModules;
    reserve(mbi, mbi + 128);
    if (readWord(mbi) & modules_flag == 0) return;

    const count = readWord(mbi + 20);
    if (count == 0) return;
    const table: usize = readWord(mbi + 24);
    if (count > modules.len or table == 0 or
        table > physical_limit - @as(usize, count) * @sizeOf(RawModule))
        return error.InvalidModules;

    reserve(table, table + @as(usize, count) * @sizeOf(RawModule));
    const records: [*]align(1) const RawModule = @ptrFromInt(table);
    for (records[0..count], 0..) |record, index| {
        if (record.start == 0 or record.start > record.end) return error.InvalidModules;
        reserve(record.start, record.end);
        const bytes: [*]const u8 = @ptrFromInt(record.start);
        var name: []const u8 = "";
        if (record.string != 0) {
            const address: usize = record.string;
            const ptr: [*]const u8 = @ptrFromInt(address);
            const limit = @min(max_string_bytes, physical_limit - address);
            const len = std.mem.indexOfScalar(u8, ptr[0..limit], 0) orelse return error.InvalidModules;
            reserve(address, address + len + 1);
            name = ptr[0..len];
        }
        modules[index] = .{ .bytes = bytes[0 .. record.end - record.start], .name = name };
    }
    module_count = count;
}

pub fn list() []const Module {
    return modules[0..module_count];
}

pub fn report() void {
    const loaded = list();
    serial.serialWrite("[MODULE] count=");
    serial.serialWriteDec(loaded.len);
    serial.serialWrite("\n");
    for (loaded) |module| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(module.bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        serial.serialWrite("[MODULE] ");
        serial.serialWrite(if (module.name.len == 0) "(unnamed)" else module.name);
        serial.serialWrite(" bytes=");
        serial.serialWriteDec(module.bytes.len);
        serial.serialWrite(" sha256=");
        serial.serialWrite(&hex);
        serial.serialWrite("\n");
    }
}
