//! BSP PCI drivers. Each message vector has a single owner. Completion
//! callbacks acknowledge hardware only, never allocate or start another I/O.
const pci = @import("pci.zig");
const sched = @import("../kernel/scheduler.zig");
const serial = @import("root").serial;
const Device = pci.PciDevice;
pub const first_vector = 80;
pub const slots = 9;
const Handler = *const fn (*anyopaque) void;
const Binding = struct { context: *anyopaque, handler: Handler };
var bindings: [slots]Binding = undefined;
var count: usize = 0;

pub fn probe(matches: *const fn (*const Device) bool, attach: *const fn (*const Device) void) void {
    for (pci.devices[0..pci.device_count]) |*d| if (matches(d)) attach(d);
}

// Static kernel storage is contiguous and identity mapped, including when
// a user CR3 is active. Never use a caller's virtual buffer for DMA.
pub const Dma = struct {
    pub const sectors = 64;
    bytes: [sectors * 512]u8 align(4096) = undefined,
    pub fn address(self: *Dma) u64 {
        return @intFromPtr(&self.bytes);
    }
    pub fn valid(len: usize, lba: u64, capacity: u64) bool {
        return len != 0 and len % 512 == 0 and len <= sectors * 512 and lba < capacity and len / 512 <= capacity - lba;
    }
};

pub fn dispatch(vector: usize) void {
    const i = vector - first_vector;
    if (i >= count) return;
    const binding = bindings[i];
    binding.handler(binding.context);
    sched.diskInterrupt();
}

pub const Mode = enum { poll, msi, msix };
fn read(d: *const Device, reg: u8) u32 {
    return pci.readConfig(d.bus, d.dev, d.func, reg);
}
fn write(d: *const Device, reg: u8, value: u32) void {
    pci.writeConfig(d.bus, d.dev, d.func, reg, value);
}

pub fn interrupt(d: *const Device, mode: Mode, context: *anyopaque, handler: Handler) Mode {
    if (count == slots or !@import("apic.zig").isEnabled() or read(d, 4) & (1 << 20) == 0) return .poll;
    const addr = 0xfee00000 | (@import("../arch/smp.zig").getLapicId() << 12);
    const vector: u32 = @intCast(first_vector + count);
    var cap: u8 = @truncate(read(d, 0x34) & 0xfc);
    for (0..48) |_| {
        if (cap < 0x40) break;
        const header = read(d, cap);
        const id = header & 255;
        if ((mode == .msix and id == 17) or (mode == .msi and id == 5)) {
            if (cap > 0xf0) break;
            bindings[count] = .{ .context = context, .handler = handler };
            if (mode == .msix) {
                const location = read(d, cap + 4);
                const bar = d.barAddress(location & 7) orelse break;
                const table = bar + (location & ~@as(u32, 7));
                if (table + 16 > 0x1000000000) break;
                const entry: [*]volatile u32 = @ptrFromInt(table);
                write(d, cap, header | 0xc0000000);
                entry[3] = 1;
                entry[0] = addr;
                entry[1] = 0;
                entry[2] = vector;
                entry[3] = 0;
                _ = entry[3];
                count += 1;
                write(d, cap, (header | 0x80000000) & ~@as(u32, 0x40000000));
            } else {
                const wide = header & (1 << 23) != 0;
                write(d, cap, header & ~@as(u32, 0x710000));
                write(d, cap + 4, addr);
                if (wide) write(d, cap + 8, 0);
                const data_reg = cap + @as(u8, if (wide) 12 else 8);
                write(d, data_reg, (read(d, data_reg) & 0xffff0000) | vector);
                count += 1;
                write(d, cap, (header & ~@as(u32, 0x700000)) | 0x10000);
            }
            return mode;
        }
        cap = @truncate((header >> 8) & 0xfc);
    }
    return .poll;
}

pub const Completion = struct {
    mode: Mode = .poll,
    events: u64 = 0,
    reported: [2]bool = @splat(false),

    pub fn notify(self: *Completion) void {
        _ = @atomicRmw(u64, &self.events, .Add, 1, .release);
    }

    pub fn snapshot(self: *Completion) u64 {
        return @atomicLoad(u64, &self.events, .acquire);
    }

    // Disable interrupts around the last event check. STI's shadow makes
    // HLT atomic with enabling interrupts. LAPIC ticks bound lost messages.
    pub fn wait(self: *Completion, prior: u64) void {
        if (self.mode == .poll) {
            asm volatile ("pause");
            return;
        }
        const flags = asm volatile ("pushfq; popq %[f]; cli"
            : [f] "=r" (-> u64),
            :
            : .{ .memory = true });
        defer if (flags & 512 != 0) asm volatile ("sti" ::: .{ .memory = true });
        if (self.snapshot() != prior) return;
        if (sched.disk_reader >= 0 and sched.current_task == sched.disk_reader) {
            sched.waitDisk();
        } else asm volatile ("sti; hlt; cli" ::: .{ .memory = true });
    }

    pub fn report(self: *Completion, write_op: bool, len: usize) void {
        const i = @intFromBool(write_op);
        if (len <= 512 or self.reported[i]) return;
        self.reported[i] = true;
        serial.serialWrite(if (write_op) "[DMA] write sectors=" else "[DMA] read sectors=");
        serial.serialWriteDec(len / 512);
        serial.serialWrite(" mode=");
        serial.serialWrite(@tagName(self.mode));
        serial.serialWrite(" irqs=");
        serial.serialWriteDec(self.snapshot());
        serial.serialWrite("\n");
    }
};
