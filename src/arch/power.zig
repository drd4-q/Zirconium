const std = @import("std");
const acpi = @import("acpi.zig");
const port = @import("port.zig");
const tsc = @import("tsc.zig");

pub fn reboot() noreturn {
    asm volatile ("cli");
    if (acpi.powerTable()) |fadt| {
        if (fadt.len >= 129 and fadt[113] & 4 != 0 and fadt[116] == 1 and fadt[117] == 8 and fadt[118] == 0) {
            const reg = std.mem.readInt(u64, fadt[120..128], .little);
            if (reg > 0 and reg <= 0xffff) port.outb(@intCast(reg), fadt[128]);
        }
    }
    port.outb(0xcf9, 2);
    port.outb(0xcf9, 6);
    for (0..10000) |_| {
        const status = port.inb(0x64);
        if (status == 0xff) break;
        if (status & 2 == 0) {
            port.outb(0x64, 0xfe);
            break;
        }
    }
    const empty_idt: [10]u8 = @splat(0);
    asm volatile ("lidt (%[idtr]); int3"
        :
        : [idtr] "r" (&empty_idt),
        : .{ .memory = true });
    while (true) asm volatile ("hlt");
}

pub fn poweroff() void {
    if (acpi.powerTable()) |fadt| {
        if (sleepS5(fadt)) tsc.delayUs(100_000);
    }
    const features = asm volatile ("cpuid"
        : [out] "={ecx}" (-> u32),
        : [leaf] "{eax}" (@as(u32, 1)),
        : .{ .rax = true, .rbx = true, .rdx = true });
    if (features & (1 << 31) != 0) {
        port.outw(0x604, 0x2000);
        tsc.delayUs(100_000);
    }
}

fn sleepS5(fadt: []const u8) bool {
    if (fadt.len < 116 or fadt[114] & 0x10 != 0 or fadt[89] < 2) return false;
    const a = std.mem.readInt(u32, fadt[64..68], .little);
    const b = std.mem.readInt(u32, fadt[68..72], .little);
    if (a == 0 or a > 0xfffe or b > 0xfffe) return false;
    const extended = if (fadt.len >= 148) std.mem.readInt(u64, fadt[140..148], .little) else 0;
    const dsdt = acpi.readTable(if (extended != 0) extended else std.mem.readInt(u32, fadt[40..44], .little), "DSDT") orelse return false;
    const types = sleepTypes(dsdt[36..]) orelse return false;
    const pm_a: u16 = @intCast(a);
    if (port.inw(pm_a) & 1 == 0) {
        const smi = std.mem.readInt(u32, fadt[48..52], .little);
        if (smi == 0 or smi > 0xffff or fadt[52] == 0) return false;
        port.outb(@intCast(smi), fadt[52]);
        for (0..100) |_| {
            if (port.inw(pm_a) & 1 != 0) break;
            tsc.delayUs(1000);
        }
        if (port.inw(pm_a) & 1 == 0) return false;
    }
    setSleep(pm_a, types[0], false);
    if (b != 0) setSleep(@intCast(b), types[1], false);
    setSleep(pm_a, types[0], true);
    if (b != 0) setSleep(@intCast(b), types[1], true);
    return true;
}

fn setSleep(reg: u16, value: u3, enable: bool) void {
    port.outw(reg, (port.inw(reg) & ~@as(u16, 0x3c00)) | (@as(u16, value) << 10) | (if (enable) @as(u16, 0x2000) else 0));
}

// The common static Name(_S5, Package(...)) declaration.
fn sleepTypes(aml: []const u8) ?[2]u3 {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, aml, cursor, "_S5_")) |pos| {
        cursor = pos + 4;
        if (cursor + 3 > aml.len or aml[cursor] != 0x12) continue;
        if (!(pos >= 1 and aml[pos - 1] == 0x08) and
            !(pos >= 2 and aml[pos - 2] == 0x08 and aml[pos - 1] == 0x5c)) continue;
        const lead = aml[cursor + 1];
        const extra: usize = lead >> 6;
        if (cursor + 3 + extra > aml.len) continue;
        var length: usize = lead & @as(u8, if (extra == 0) 63 else 15);
        for (0..extra) |i| length |= @as(usize, aml[cursor + 2 + i]) << @as(u6, @intCast(4 + 8 * i));
        const count = cursor + 2 + extra;
        if (length < 4 + extra or length > aml.len - cursor - 1 or aml[count] < 2) continue;
        var values = aml[count + 1 .. cursor + 1 + length];
        const a = integer(&values) orelse continue;
        const b = integer(&values) orelse continue;
        return .{ a, b };
    }
    return null;
}

fn integer(values: *[]const u8) ?u3 {
    if (values.*.len == 0) return null;
    const opcode = values.*[0];
    values.* = values.*[1..];
    if (opcode <= 1) return @intCast(opcode);
    if (opcode != 0x0a or values.*.len == 0 or values.*[0] > 7) return null;
    const value: u3 = @intCast(values.*[0]);
    values.* = values.*[1..];
    return value;
}
