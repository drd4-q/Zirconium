const std = @import("std");

pub const attribute = 0x0f;
pub const max_units = 255;
const positions = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
pub const max_entries = (max_units + positions.len - 1) / positions.len;

pub fn encode(name: []const u8, units: *[max_units]u16) ?[]const u16 {
    if (name.len == 0 or name.len > max_units or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return null;
    for (name) |byte| {
        if (byte < 0x20 or std.mem.indexOfScalar(u8, "\"*/:<>?\\|", byte) != null) return null;
    }
    const len = std.unicode.utf8ToUtf16Le(units, name) catch return null;
    return units[0..len];
}

pub fn entryCount(units: []const u16) usize {
    return (units.len + positions.len - 1) / positions.len;
}

pub fn checksum(alias: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (alias) |byte| sum = ((sum >> 1) | (sum << 7)) +% byte;
    return sum;
}

pub fn makeEntry(units: []const u16, order: usize, last: bool, sum: u8) [32]u8 {
    var entry: [32]u8 = @splat(0);
    entry[0] = @as(u8, @intCast(order)) | (if (last) @as(u8, 0x40) else 0);
    entry[11] = attribute;
    entry[13] = sum;
    const start = (order - 1) * positions.len;
    for (positions, start..) |offset, i| {
        if (i < units.len) {
            entry[offset..][0..2].* = @bitCast(units[i]); // x86 holds the encoded LE units
        } else {
            std.mem.writeInt(u16, entry[offset..][0..2], if (i == units.len) 0 else 0xffff, .little);
        }
    }
    return entry;
}

pub const Chain = struct {
    units: [max_entries * positions.len]u16 = undefined,
    count: usize = 0,
    remaining: usize = 0,
    sum: u8 = 0,

    pub fn push(self: *Chain, entry: *const [32]u8) bool {
        const order = entry[0] & 0x1f;
        const last = entry[0] & 0x40 != 0;
        if (last) {
            self.count = order;
            self.remaining = order;
            self.sum = entry[13];
        }
        if (order == 0 or order > max_entries or order != self.remaining or
            entry[0] & 0xa0 != 0 or entry[12] != 0 or entry[13] != self.sum or
            entry[26] != 0 or entry[27] != 0)
        {
            self.count = 0;
            self.remaining = 0;
            return false;
        }
        const start = (@as(usize, order) - 1) * positions.len;
        for (positions, start..) |offset, i| self.units[i] = @bitCast(entry[offset..][0..2].*);
        self.remaining -= 1;
        return true;
    }

    pub fn name(self: *const Chain, alias: *const [11]u8, out: []u8) error{NameTooLong}!?[]const u8 {
        if (self.count == 0 or self.remaining != 0 or self.sum != checksum(alias)) return null;
        const units = self.units[0 .. self.count * positions.len];
        const len = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
        if (len <= units.len - positions.len or len > max_units) return null;
        if (len < units.len) {
            for (units[len + 1 ..]) |pad| if (pad != 0xffff) return null;
        }
        var it = std.unicode.Utf16LeIterator.init(units[0..len]);
        var bytes: usize = 0;
        while (it.nextCodepoint() catch return null) |codepoint| {
            const size = std.unicode.utf8CodepointSequenceLength(codepoint) catch return null;
            if (bytes + size <= out.len) _ = std.unicode.utf8Encode(codepoint, out[bytes..]) catch unreachable;
            bytes += size;
        }
        if (bytes > out.len) return error.NameTooLong;
        return out[0..bytes];
    }
};
