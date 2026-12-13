//! Adapt Limine's Multiboot 2 tags to the Multiboot 1 fields consumed by
//! framebuffer, PMM and boot_modules. No allocator exists at this point.
const std = @import("std");
const acpi = @import("../arch/acpi.zig");

pub var uefi = false;
pub const magic = 0x36d76289;

var info: [144]u8 align(8) = @splat(0);
var mmap: [1024][24]u8 = undefined;
var modules: [256][4]u32 = undefined;

fn word(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn put(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

pub fn convert(address: u32) ?u32 {
    if (address == 0 or address % 8 != 0) return null;
    const ptr: [*]const u8 = @ptrFromInt(address);
    const size: usize = word(ptr[0..8], 0);
    if (size < 16 or size % 8 != 0 or size + address > 1 << 32) return null;

    var flags: u32 = 0;
    var count: u32 = 0;
    var pos: usize = 8;
    while (pos + 8 <= size) {
        const len: usize = word(ptr[0..size], pos + 4);
        if (len < 8 or len > size - pos) return null;
        const tag = ptr[pos..][0..len];
        const kind = word(tag, 0);
        switch (kind) {
            0 => {
                if (len != 8 or pos + len != size or flags & (1 << 6) == 0) return null;
                put(&info, 0, flags);
                return @intCast(@intFromPtr(&info));
            },
            3 => {
                if (len < 17 or count == modules.len or
                    std.mem.indexOfScalar(u8, tag[16..], 0) == null) return null;
                // boot_modules reserves the original name and payload pages.
                modules[count] = .{ word(tag, 8), word(tag, 12), @intCast(@intFromPtr(&tag[16])), 0 };
                count += 1;
                put(&info, 20, count);
                put(&info, 24, @intCast(@intFromPtr(&modules)));
                flags |= 1 << 3;
            },
            6 => {
                if (len < 16) return null;
                const stride: usize = word(tag, 8);
                if (stride < 24 or (len - 16) % stride != 0) return null;
                const entries = (len - 16) / stride;
                if (entries == 0 or entries > mmap.len) return null;
                for (mmap[0..entries], 0..) |*entry, i| {
                    // MB1 prefixes each base/length/type tuple with its size.
                    put(entry, 0, 20);
                    @memcpy(entry[4..], tag[16 + i * stride ..][0..20]);
                }
                put(&info, 44, @intCast(entries * 24));
                put(&info, 48, @intCast(@intFromPtr(&mmap)));
                flags |= 1 << 6;
            },
            8 => {
                if (len < 32) return null;
                if (tag[29] == 1) {
                    if (len < 38) return null;
                    @memcpy(info[88..118], tag[8..38]);
                    flags |= 1 << 12;
                }
            },
            12 => uefi = len >= 16 and std.mem.readInt(u64, tag[8..16], .little) != 0,
            14, 15 => acpi.offerRsdp(tag[8..], kind == 15),
            else => {},
        }
        pos += std.mem.alignForward(usize, len, 8);
    }
    return null;
}
