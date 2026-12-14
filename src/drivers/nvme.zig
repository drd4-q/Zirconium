//! NVM Express over PCI. One synchronous I/O queue pair per controller.
//! Queue pages, PRP lists and bounce buffers live in identity-mapped BSS.
const std = @import("std");
const serial = @import("root").serial;
const pci = @import("pci.zig");
const driver = @import("driver.zig");
const block = @import("../fs/blockdev.zig");
const tsc = @import("../arch/tsc.zig");

const page = 4096;
const depth = 16;
const Command = extern struct {
    opcode: u8,
    flags: u8 = 0,
    cid: u16 = 0,
    nsid: u32 = 0,
    reserved: u64 = 0,
    metadata: u64 = 0,
    prp1: u64 = 0,
    prp2: u64 = 0,
    cdw10: u32 = 0,
    cdw11: u32 = 0,
    cdw12: u32 = 0,
    cdw13: u32 = 0,
    cdw14: u32 = 0,
    cdw15: u32 = 0,
};
const Entry = extern struct {
    result: u32,
    reserved: u32,
    sq_head: u16,
    sq_id: u16,
    cid: u16,
    status: u16,
};
comptime {
    if (@sizeOf(Command) != 64 or @sizeOf(Entry) != 16) @compileError("invalid NVMe queue layout");
}

const Queue = struct {
    sq: [depth]Command align(page) = undefined,
    cq: [depth]Entry align(page) = undefined,
    tail: u16 = 0,
    head: u16 = 0,
    phase: u16 = 1,
    cid: u16 = 0,

    fn reset(self: *Queue) void {
        @memset(std.mem.asBytes(&self.cq), 0);
        self.head = 0;
        self.tail = 0;
        self.phase = 1;
        self.cid = 0;
    }
};

const Controller = struct {
    base: u64,
    stride: u32,
    limit: usize = driver.Dma.sectors,
    admin: Queue = .{},
    io: Queue = .{},
    completion: driver.Completion = .{},
    data: driver.Dma = .{},
    list: [page / 8]u64 align(page) = undefined,
    failed: bool = false,
    busy: bool = false,

    fn reg(c: *Controller, offset: u32) *volatile u32 {
        return @ptrFromInt(c.base + offset);
    }
    fn address(c: *Controller, offset: u32, addr: u64) void {
        c.reg(offset).* = @truncate(addr);
        c.reg(offset + 4).* = @truncate(addr >> 32);
    }
    fn ready(c: *Controller, want: bool, budget: u64) bool {
        const start = tsc.read();
        while (tsc.read() -% start < budget) {
            const status = c.reg(0x1c).*;
            if (want and status & 2 != 0) return false;
            if ((status & 1 != 0) == want) return true;
            asm volatile ("pause");
        }
        return false;
    }

    fn submit(c: *Controller, qid: u16, cmd: Command) bool {
        if (c.failed) return false;
        const q = if (qid == 0) &c.admin else &c.io;
        q.cid +%= 1;
        q.sq[q.tail] = cmd;
        q.sq[q.tail].cid = q.cid;
        q.tail = (q.tail + 1) % depth;
        const doorbell = 0x1000 + 2 * @as(u32, qid) * c.stride;
        asm volatile ("sfence" ::: .{ .memory = true });
        c.reg(doorbell).* = q.tail;

        const entry: *const volatile Entry = &q.cq[q.head];
        const start = tsc.read();
        const budget = @max(tsc.frequency, 1_000_000_000) * 5;
        while (true) {
            const prior = c.completion.snapshot();
            if (entry.status & 1 == q.phase) break;
            if (c.reg(0x1c).* & 2 != 0 or tsc.read() -% start >= budget) {
                // A late DMA must never land in another command's buffer.
                c.failed = true;
                if (tsc.read() -% start >= budget) for (namespaces[0..namespace_count]) |*ns| if (ns.ctrl == c) {
                    ns.dev.timed_out = true;
                };
                serial.serialWrite("[NVME] fatal status or command timeout\n");
                return false;
            }
            if (qid == 0) asm volatile ("pause") else c.completion.wait(prior);
        }
        asm volatile ("lfence" ::: .{ .memory = true });
        if (entry.cid != q.cid or entry.sq_id != qid) {
            c.failed = true;
            serial.serialWrite("[NVME] unexpected completion\n");
            return false;
        }
        const status = entry.status >> 1;
        q.head = (q.head + 1) % depth;
        if (q.head == 0) q.phase ^= 1;
        asm volatile ("mfence" ::: .{ .memory = true });
        c.reg(doorbell + c.stride).* = q.head;
        if (status != 0) {
            serial.serialWrite("[NVME] command failed, status=");
            serial.serialWriteHex(status);
            serial.serialWrite("\n");
            return false;
        }
        return true;
    }

    fn identify(c: *Controller, nsid: u32, cns: u32) bool {
        return c.submit(0, .{ .opcode = 6, .nsid = nsid, .prp1 = c.data.address(), .cdw10 = cns });
    }

    fn startController(c: *Controller, dev: *const pci.PciDevice, cap: u64) bool {
        const budget = ((cap >> 24) & 255) + 1;
        const cycles = budget * (@max(tsc.frequency, 1_000_000_000) / 2);
        c.reg(0x14).* = 0;
        if (!c.ready(false, cycles)) return false;
        c.admin.reset();
        c.io.reset();
        c.reg(0x24).* = ((depth - 1) << 16) | (depth - 1);
        c.address(0x28, @intFromPtr(&c.admin.sq));
        c.address(0x30, @intFromPtr(&c.admin.cq));
        asm volatile ("sfence" ::: .{ .memory = true });
        c.reg(0x14).* = 1 | (6 << 16) | (4 << 20); // 4 KiB pages, 64/16 byte entries
        if (!c.ready(true, cycles)) return false;
        c.reg(0x0c).* = 0xffffffff; // mask legacy interrupts during setup
        if (!c.identify(0, 1)) return false;
        const mdts = c.data.bytes[77];
        if (mdts != 0 and mdts < 3) c.limit = @as(usize, 8) << @as(u6, @intCast(mdts));
        // Number of Queues is zero based. Request one SQ and one CQ.
        if (!c.submit(0, .{ .opcode = 9, .cdw10 = 7 })) return false;
        c.completion.mode = driver.interrupt(dev, .msix, c, onInterrupt);
        const cq_flags: u32 = if (c.completion.mode == .msix) 3 else 1;
        const spec = ((depth - 1) << 16) | 1;
        if (!c.submit(0, .{ .opcode = 5, .prp1 = @intFromPtr(&c.io.cq), .cdw10 = spec, .cdw11 = cq_flags })) return false;
        return c.submit(0, .{ .opcode = 1, .prp1 = @intFromPtr(&c.io.sq), .cdw10 = spec, .cdw11 = (1 << 16) | 1 });
    }

    fn secondPrp(c: *Controller, len: usize) u64 {
        if (len <= page) return 0;
        if (len <= 2 * page) return c.data.address() + page;
        const extra = (len - 1) / page;
        for (0..extra) |i| c.list[i] = c.data.address() + (i + 1) * page;
        return @intFromPtr(&c.list);
    }
};

const Namespace = struct {
    dev: block.BlockDevice,
    ctrl: *Controller,
    id: u32,
    sectors: u64,

    fn from(dev: *block.BlockDevice) *Namespace {
        return @fieldParentPtr("dev", dev);
    }
    fn transfer(ns: *Namespace, lba: u64, buf: []u8, writing: bool) bool {
        const c = ns.ctrl;
        if (c.failed or c.busy or !driver.Dma.valid(buf.len, lba, ns.sectors) or buf.len / 512 > c.limit or (writing and ns.dev.read_only)) return false;
        c.busy = true;
        defer c.busy = false;
        const dma = c.data.bytes[0..buf.len];
        if (writing) @memcpy(dma, buf);
        if (!c.submit(1, .{ .opcode = if (writing) 1 else 2, .nsid = ns.id, .prp1 = c.data.address(), .prp2 = c.secondPrp(buf.len), .cdw10 = @truncate(lba), .cdw11 = @truncate(lba >> 32), .cdw12 = @intCast(buf.len / 512 - 1) })) return false;
        if (!writing) @memcpy(buf, dma);
        c.completion.report(writing, buf.len);
        return true;
    }
    fn read(dev: *block.BlockDevice, lba: u64, buf: []u8) bool {
        return from(dev).transfer(lba, buf, false);
    }
    fn write(dev: *block.BlockDevice, lba: u64, buf: []const u8) bool {
        return from(dev).transfer(lba, @constCast(buf), true);
    }
    fn size(dev: *block.BlockDevice) u64 {
        return from(dev).sectors;
    }
    fn flush(dev: *block.BlockDevice) bool {
        const ns = from(dev);
        if (ns.ctrl.busy) return false;
        ns.ctrl.busy = true;
        defer ns.ctrl.busy = false;
        return ns.ctrl.submit(1, .{ .opcode = 0, .nsid = ns.id });
    }
};

var controllers: [block.MAX_DEVICES]Controller = undefined;
var namespaces: [block.MAX_DEVICES]Namespace = undefined;
var controller_count: usize = 0;
var namespace_count: usize = 0;

fn onInterrupt(context: *anyopaque) void {
    const c: *Controller = @ptrCast(@alignCast(context));
    c.completion.notify();
}

// Discovery only. Never publish a namespace with unsupported geometry as a block device.
pub var unsupported_4k: [block.MAX_DEVICES][32]u8 = undefined;
pub var unsupported_count: usize = 0;

fn register(c: *Controller, index: usize, id: u32) void {
    if (namespace_count == namespaces.len or block.device_count == block.MAX_DEVICES or !c.identify(id, 0)) return;
    const data = &c.data.bytes;
    const sectors = std.mem.readInt(u64, data[0..8], .little);
    if (sectors == 0 or sectors > std.math.maxInt(u64) / 512) return;
    var name: [32]u8 = @splat(0);
    _ = std.fmt.bufPrint(&name, "nvme{d}n{d}", .{ index, id }) catch return;
    // FLBAS selects one of the LBA format descriptors at byte 128.
    // Reject extended indices, metadata and non-512-byte logical sectors.
    const format = data[26] & 15;
    const off = 128 + @as(usize, format) * 4;
    if (data[26] & 0x60 != 0 or format > data[25] or data[off + 2] != 9 or data[off] != 0 or data[off + 1] != 0) {
        if (format <= data[25] and data[26] & 0x60 == 0 and data[off + 2] == 12 and unsupported_count < unsupported_4k.len) {
            unsupported_4k[unsupported_count] = name;
            unsupported_count += 1;
        }
        serial.serialWrite("[NVME] unsupported LBA format, skipping namespace\n");
        return;
    }
    const ns = &namespaces[namespace_count];
    ns.* = .{
        .ctrl = c,
        .id = id,
        .sectors = sectors,
        .dev = .{
            .name = name,
            .readFn = Namespace.read,
            .writeFn = Namespace.write,
            .flushFn = Namespace.flush,
            .totalSectorsFn = Namespace.size,
            .max_sectors = c.limit,
            .read_only = data[99] & 1 != 0, // NSATTR write protection
        },
    };
    if (!block.register(&ns.dev)) return;
    namespace_count += 1;
    serial.serialWrite("[NVME] Registered ");
    serial.serialWrite(block.name(&ns.dev));
    serial.serialWrite(" sectors=");
    serial.serialWriteDec(sectors);
    serial.serialWrite("\n");
}

fn matches(d: *const pci.PciDevice) bool {
    return d.class == 1 and d.subclass == 8 and d.prog_if == 2;
}

fn attach(dev: *const pci.PciDevice) void {
    if (controller_count == controllers.len or block.device_count == block.MAX_DEVICES) return;
    const base = dev.barAddressRaw(0) orelse return;
    if (base >= (1 << 47) - 0x100000 or base % page != 0) return;
    pci.enableBusMaster(dev.bus, dev.dev, dev.func);
    const vmm = @import("../kernel/vmm.zig");
    if (!vmm.mapRange(base, page)) return;
    const cap = @as(*const volatile u64, @ptrFromInt(base)).*;
    if (cap & 65535 < depth - 1 or cap & (1 << 37) == 0 or (cap >> 48) & 15 != 0) return;
    const stride = @as(u32, 4) << @as(u5, @intCast((cap >> 32) & 15));
    if (!vmm.mapRange(base, page + 4 * stride)) return;
    const index = controller_count;
    controller_count += 1;
    const c = &controllers[index];
    c.base = base;
    c.stride = stride;
    c.limit = driver.Dma.sectors;
    c.completion = .{};
    c.failed = false;
    c.busy = false;
    if (!c.startController(dev, cap)) {
        serial.serialWrite("[NVME] controller setup failed\n");
        return;
    }
    // Copy IDs before Identify Namespace reuses the data page.
    if (c.reg(8).* < 0x10100 or !c.identify(0, 2)) return register(c, index, 1);
    var ids: [block.MAX_DEVICES]u32 = undefined;
    @memcpy(std.mem.asBytes(&ids), c.data.bytes[0..@sizeOf(@TypeOf(ids))]);
    for (ids) |id| {
        if (id == 0) break;
        register(c, index, id);
    }
}

pub fn init() void {
    if (controller_count == 0) driver.probe(matches, attach);
}
