//! Set WC only on complete pages of a verified, prefetchable display BAR.
//! Plan once on the BSP before SIPIs. APs install the same ranges before
//! going online. A single covering UC range may be split into equivalent
//! UC pieces on either side. Other overlaps are left untouched.
const msr = @import("msr.zig");
const serial = @import("root").serial;
const pci = @import("../drivers/pci.zig");
const valid: u64 = 1 << 11;
const def_type = 0x2ff;
const Range = struct { reg: u32, base: u64, mask: u64 };
var plan: [16]Range = undefined;
var used: usize = 0;

fn cpuid(leaf: u32) struct { a: u32, d: u32 } {
    var a: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (leaf),
        : .{ .rbx = true, .rcx = true });
    return .{ .a = a, .d = d };
}

fn aperture(start: u64, bytes: u64) ?u64 {
    for (pci.devices[0..pci.device_count]) |*dev| {
        if (dev.class != 3) continue;
        for (0..6) |i| {
            if (!dev.barPrefetchable(i) or dev.barAddressRaw(i) != start) continue;
            // QEMU standard VGA has a dedicated VRAM BAR. Size it with
            // memory decoding off, before other CPUs or drivers use it.
            if (i == 0 and dev.vendor_id == 0x1234 and dev.device_id == 0x1111) {
                const flags = asm volatile ("pushfq; popq %[f]; cli"
                    : [f] "=r" (-> u64),
                    :
                    : .{ .memory = true });
                defer if (flags & 512 != 0) asm volatile ("sti" ::: .{ .memory = true });
                const command = pci.readConfig(dev.bus, dev.dev, dev.func, 4) & 0xffff;
                pci.writeConfig(dev.bus, dev.dev, dev.func, 4, command & ~@as(u32, 2));
                const size = pci.getBarSize(dev.bus, dev.dev, dev.func, 0);
                pci.writeConfig(dev.bus, dev.dev, dev.func, 4, command);
                if (size < bytes or size > 256 << 20 or start % size != 0) return null;
                return size;
            }
            return bytes & ~@as(u64, 4095);
        }
    }
    return null;
}

fn append(regs: []const u32, limit: u64, start: u64, end: u64, kind: u64) bool {
    var at = start;
    while (at < end) {
        if (used >= regs.len) return false;
        var size = if (at == 0) limit else at & (0 -% at);
        while (size > end - at) size >>= 1;
        plan[used] = .{ .reg = regs[used], .base = at | kind, .mask = (limit - size) | valid };
        used += 1;
        at += size;
    }
    return true;
}

pub fn init(start: u64, bytes: u64) void {
    if (start < 0x100000 or start % 4096 != 0 or bytes < 4096) return;
    if (cpuid(1).d & (1 << 12) == 0 or cpuid(0x80000000).a < 0x80000008) return;
    const width = cpuid(0x80000008).a & 255;
    if (width < 32 or width > 52) return;
    const limit = @as(u64, 1) << @intCast(width);
    const span = aperture(start, bytes) orelse return;
    if (start >= limit or span > limit - start) return;
    const end = start + span;
    const cap = msr.read(0xfe);
    if (cap & (1 << 10) == 0 or msr.read(def_type) & valid == 0) {
        serial.serialWrite("[MTRR] WC unavailable or MTRRs disabled\n");
        return;
    }
    var free: [16]u32 = undefined;
    var n: usize = 0;
    var lower = start;
    var upper = end;
    var covering: ?u32 = null;
    for (0..cap & 255) |i| {
        const reg: u32 = @intCast(0x200 + i * 2);
        const mask = msr.read(reg + 1);
        if (mask & valid == 0) {
            if (n < free.len) {
                free[n] = reg;
                n += 1;
            }
            continue;
        }
        const bits = mask & (limit - 4096);
        const lo = msr.read(reg) & bits;
        const hi = lo + (limit - bits);
        if (start < hi and lo < end) {
            if (covering != null or msr.read(reg) & 255 != 0 or lo > start or hi < end) {
                serial.serialWrite("[MTRR] keeping firmware framebuffer range\n");
                return;
            }
            lower = lo;
            upper = hi;
            covering = reg;
        }
    }
    if (covering) |r| {
        if (n == free.len) n -= 1;
        free[n] = r;
        n += 1;
    }
    const regs = free[0..n];
    if (!append(regs, limit, lower, start, 0) or !append(regs, limit, start, end, 1) or !append(regs, limit, end, upper, 0)) {
        used = 0;
        serial.serialWrite("[MTRR] insufficient free ranges\n");
        return;
    }
    // The original UC range must be replaced even when spare slots remain.
    if (covering) |r| plan[used - 1].reg = r;
    if (!apply()) {
        used = 0;
        serial.serialWrite("[MTRR] WC readback failed\n");
        return;
    }
    serial.serialWrite("[MTRR] framebuffer WC bytes=");
    serial.serialWriteDec(end - start);
    serial.serialWrite(" ranges=");
    serial.serialWriteDec(used);
    serial.serialWrite("\n");
}

pub fn apply() bool {
    if (used == 0) return true;
    const flags = asm volatile ("pushfq; popq %[f]; cli"
        : [f] "=r" (-> u64),
        :
        : .{ .memory = true });
    defer if (flags & 512 != 0) asm volatile ("sti" ::: .{ .memory = true });
    const original = msr.read(def_type);
    const cr0 = asm volatile ("mov %%cr0,%[r]"
        : [r] "=r" (-> u64),
    );
    const cr4 = asm volatile ("mov %%cr4,%[r]"
        : [r] "=r" (-> u64),
    );
    const uncached = (cr0 | (1 << 30)) & ~@as(u64, 1 << 29);
    asm volatile ("mov %[a],%%cr0; wbinvd; mov %[b],%%cr4; mov %%cr3,%%rax; mov %%rax,%%cr3"
        :
        : [a] "r" (uncached),
          [b] "r" (cr4 & ~@as(u64, 128)),
        : .{ .rax = true, .memory = true });
    msr.write(def_type, original & ~valid);
    var ok = true;
    var saved: [plan.len]Range = undefined;
    for (plan[0..used], 0..) |r, i| {
        saved[i] = .{ .reg = r.reg, .base = msr.read(r.reg), .mask = msr.read(r.reg + 1) };
        msr.write(r.reg + 1, 0);
        msr.write(r.reg, r.base);
        msr.write(r.reg + 1, r.mask);
        if (msr.read(r.reg) != r.base or msr.read(r.reg + 1) != r.mask) ok = false;
    }
    if (!ok) {
        for (saved[0..used]) |r| {
            msr.write(r.reg + 1, 0);
            msr.write(r.reg, r.base);
            msr.write(r.reg + 1, r.mask);
        }
    }
    msr.write(def_type, original);
    asm volatile ("wbinvd; mov %%cr3,%%rax; mov %%rax,%%cr3; mov %[b],%%cr4; mov %[a],%%cr0"
        :
        : [a] "r" (cr0),
          [b] "r" (cr4),
        : .{ .rax = true, .memory = true });
    return ok;
}
