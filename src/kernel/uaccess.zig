//! Access to user memory from kernel context.
//!
//! All of these run while the *current* CR3 is the task's own address space
//! (syscalls are entered from ring 3), so user pointers can be dereferenced
//! directly. What they add is a bounds check against the user address range, so
//! a bad pointer from a program returns EFAULT instead of letting a program read
//! or corrupt kernel memory through a kernel-mode access.

const AddressSpace = @import("address_space.zig").AddressSpace;

fn mapped(addr: u64, len: u64, write: bool) bool {
    if (len == 0) return true;
    const space = AddressSpace{ .pml4_phys = @import("vmm.zig").getCurrentCr3() };
    return space.userRange(addr, len, write);
}

/// Highest address a user program may pass us. Everything above the user stack
/// belongs to the kernel identity map.
const USER_ADDR_MAX: u64 = 0x80000000;
/// The first page is never mapped for user code, so a null-ish pointer is caught.
const USER_ADDR_MIN: u64 = 0x1000;

pub fn validRange(addr: u64, len: u64) bool {
    if (len == 0) return true;
    if (addr < USER_ADDR_MIN) return false;
    const end = addr +% len;
    if (end < addr) return false; // overflow
    return end <= USER_ADDR_MAX;
}

pub fn userSlice(addr: u64, len: u64) ?[]u8 {
    if (!mapped(addr, len, true)) return null;
    if (len == 0) return &[_]u8{};
    const ptr: [*]u8 = @ptrFromInt(addr);
    return ptr[0..@intCast(len)];
}

pub fn userSliceConst(addr: u64, len: u64) ?[]const u8 {
    if (!mapped(addr, len, false)) return null;
    if (len == 0) return &[_]u8{};
    const ptr: [*]const u8 = @ptrFromInt(addr);
    return ptr[0..@intCast(len)];
}

/// Copy a NUL-terminated user string into `buf`, returning the slice without the
/// terminator. Fails on unterminated strings rather than reading past the buffer.
pub fn readCStr(addr: u64, buf: []u8) ?[]const u8 {
    if (!validRange(addr, 1)) return null;
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if ((i == 0 or (addr + i) & 4095 == 0) and !mapped(addr + i, 1, false)) return null;
        const p: [*]const u8 = @ptrFromInt(addr + i);
        const ch = p[0];
        if (ch == 0) return buf[0..i];
        buf[i] = ch;
    }
    return null; // no terminator within buf.len
}

pub fn readU8(addr: u64) ?u8 {
    if (!mapped(addr, 1, false)) return null;
    return @as(*align(1) const u8, @ptrFromInt(addr)).*;
}

pub fn readU16(addr: u64) ?u16 {
    if (!mapped(addr, 2, false)) return null;
    return @as(*align(1) const u16, @ptrFromInt(addr)).*;
}

pub fn readU32(addr: u64) ?u32 {
    if (!mapped(addr, 4, false)) return null;
    return @as(*align(1) const u32, @ptrFromInt(addr)).*;
}

pub fn readU64(addr: u64) ?u64 {
    if (!mapped(addr, 8, false)) return null;
    return @as(*align(1) const u64, @ptrFromInt(addr)).*;
}

pub fn writeU8(addr: u64, value: u8) bool {
    if (!mapped(addr, 1, true)) return false;
    @as(*align(1) u8, @ptrFromInt(addr)).* = value;
    return true;
}

pub fn writeU16(addr: u64, value: u16) bool {
    if (!mapped(addr, 2, true)) return false;
    @as(*align(1) u16, @ptrFromInt(addr)).* = value;
    return true;
}

pub fn writeU32(addr: u64, value: u32) bool {
    if (!mapped(addr, 4, true)) return false;
    @as(*align(1) u32, @ptrFromInt(addr)).* = value;
    return true;
}

pub fn writeU64(addr: u64, value: u64) bool {
    if (!mapped(addr, 8, true)) return false;
    @as(*align(1) u64, @ptrFromInt(addr)).* = value;
    return true;
}

pub fn writeBytes(addr: u64, src: []const u8) bool {
    const dst = userSlice(addr, src.len) orelse return false;
    @memcpy(dst, src);
    return true;
}

/// UTF-16LE copy for the Win32 personality's wide-string APIs.
pub fn writeUtf16(addr: u64, src: []const u8, max_chars: usize) ?usize {
    var i: usize = 0;
    while (i < src.len and i + 1 < max_chars) : (i += 1) {
        if (!writeU16(addr + i * 2, src[i])) return null;
    }
    if (!writeU16(addr + i * 2, 0)) return null;
    return i;
}
