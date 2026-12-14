//! Synchronous virtio-blk over the legacy PCI I/O transport.
const std = @import("std");
const root = @import("root");
const serial = root.serial;
const pci = @import("pci.zig");
const port = @import("../arch/port.zig");
const tsc = @import("../arch/tsc.zig");
const blockdev = @import("../fs/blockdev.zig");

const host_features = 0;
const guest_features = 4;
const queue_pfn = 8;
const queue_size = 12;
const queue_select = 14;
const queue_notify = 16;
const device_status = 18;
const config_offset = 20; // Read capacity before enabling MSI-X.
const driver = @import("driver.zig");

const status_ack = 1;
const status_driver = 2;
const status_driver_ok = 4;
const status_failed = 128;
const feature_ro = 1 << 5;
const feature_flush = 1 << 9;

const desc_next = 1;
const desc_write = 2;
const Operation = enum(u32) { read = 0, write = 1, flush = 4 };

const Descriptor = extern struct { address: u64, len: u32, flags: u16, next: u16 };
const Used = extern struct { id: u32, len: u32 };
const Header = extern struct { kind: Operation, reserved: u32 = 0, sector: u64 };
const Request = struct {
    header: Header,
    data: driver.Dma,
    status: u8,
};

const Disk = struct {
    dev: blockdev.BlockDevice,
    base: u16,
    sectors: u64,
    features: u32,
    size: u16,
    descriptors: [*]Descriptor,
    available: [*]volatile u16,
    used_index: *const volatile u16,
    used_ring: [*]const volatile Used,
    request: Request,
    failed: bool = false,
    completion: driver.Completion = .{},

    fn submit(self: *Disk, operation: Operation, sector: u64, data: []u8) bool {
        if (self.failed) return false;
        self.request.header = .{ .kind = operation, .sector = sector };
        self.request.status = 0xff;
        const has_data = operation != .flush;
        const status_index: u16 = if (has_data) 2 else 1;
        if (operation == .write) @memcpy(self.request.data.bytes[0..data.len], data);
        self.descriptors[0] = .{
            .address = @intFromPtr(&self.request.header),
            .len = @sizeOf(Header),
            .flags = desc_next,
            .next = 1,
        };
        if (has_data) self.descriptors[1] = .{
            .address = self.request.data.address(),
            .len = @intCast(data.len),
            .flags = desc_next | (if (operation == .read) @as(u16, desc_write) else 0),
            .next = status_index,
        };
        self.descriptors[status_index] = .{
            .address = @intFromPtr(&self.request.status),
            .len = 1,
            .flags = desc_write,
            .next = 0,
        };

        const index = self.available[1];
        self.available[2 + index % self.size] = 0;
        asm volatile ("sfence" ::: .{ .memory = true });
        const expected = index +% 1;
        self.available[1] = expected;
        asm volatile ("mfence" ::: .{ .memory = true });
        port.outw(self.base + queue_notify, 0);

        const start = tsc.read();
        const deadline_cycles = @max(tsc.frequency, 1_000_000_000) * (if (has_data) @as(u64, 1) else 5);
        while (true) {
            const prior = self.completion.snapshot();
            if (self.used_index.* == expected) break;
            if (tsc.read() -% start >= deadline_cycles) {
                // The device can still own this chain. Keep its DMA buffers
                // reserved and reject subsequent requests to this disk.
                self.failed = true;
                port.outb(self.base + device_status, status_ack | status_driver | status_driver_ok | status_failed);
                self.dev.timed_out = true;
                serial.serialWrite("[VIRTIO-BLK] request timed out\n");
                return false;
            }
            self.completion.wait(prior);
        }
        asm volatile ("lfence" ::: .{ .memory = true });
        const used = self.used_ring[index % self.size];
        const status = @as(*volatile u8, &self.request.status).*;
        const expected_len: u32 = if (operation == .read) @intCast(data.len + 1) else 1;
        if (status != 0 or used.id != 0 or used.len != expected_len) {
            serial.serialWrite("[VIRTIO-BLK] request failed, status=");
            serial.serialWriteDec(status);
            serial.serialWrite("\n");
            return false;
        }
        if (operation == .read) @memcpy(data, self.request.data.bytes[0..data.len]);
        self.completion.report(operation == .write, data.len);
        return true;
    }
};

// The transitional device uses a single physically contiguous ring per disk.
var queue_memory: [blockdev.MAX_DEVICES][32768]u8 align(4096) = undefined;
var disks: [blockdev.MAX_DEVICES]Disk = undefined;
var disk_count: usize = 0;

fn inl(addr: u16) u32 {
    return asm volatile ("inl %%dx, %%eax"
        : [val] "={eax}" (-> u32),
        : [port] "{dx}" (addr),
    );
}

fn outl(addr: u16, value: u32) void {
    asm volatile ("outl %%eax, %%dx"
        :
        : [val] "{eax}" (value),
          [port] "{dx}" (addr),
    );
}

fn diskFor(dev: *blockdev.BlockDevice) *Disk {
    return @alignCast(@fieldParentPtr("dev", dev));
}

fn read(dev: *blockdev.BlockDevice, sector: u64, buf: []u8) bool {
    const disk = diskFor(dev);
    if (!driver.Dma.valid(buf.len, sector, disk.sectors)) return false;
    return disk.submit(.read, sector, buf);
}

fn write(dev: *blockdev.BlockDevice, sector: u64, buf: []const u8) bool {
    const disk = diskFor(dev);
    if (dev.read_only or !driver.Dma.valid(buf.len, sector, disk.sectors)) return false;
    return disk.submit(.write, sector, @constCast(buf));
}

fn totalSectors(dev: *blockdev.BlockDevice) u64 {
    return diskFor(dev).sectors;
}

fn flush(dev: *blockdev.BlockDevice) bool {
    const disk = diskFor(dev);
    if (disk.failed) return false;
    if (disk.features & feature_flush == 0) return true;
    return disk.submit(.flush, 0, &.{});
}

pub fn init() void {
    if (disk_count != 0) return;
    driver.probe(matches, initDisk);
}

fn matches(dev: *const pci.PciDevice) bool {
    return dev.vendor_id == 0x1af4 and (dev.device_id == 0x1042 or (dev.device_id == 0x1001 and dev.bar0 & 1 != 0));
}

fn onInterrupt(ctx: *anyopaque) void {
    const disk: *Disk = @ptrCast(@alignCast(ctx));
    disk.completion.notify();
}

fn initDisk(pci_dev: *const pci.PciDevice) void {
    if (blockdev.device_count == blockdev.MAX_DEVICES) return;
    if (pci_dev.device_id == 0x1042) {
        serial.serialWrite("[VIRTIO-BLK] modern (MMIO) virtio-blk is unsupported, skipping\n");
        return;
    }
    const bar = pci_dev.bar0 & ~@as(u32, 3);
    if (bar == 0 or bar > 0xffe0) return;
    const base: u16 = @intCast(bar);
    pci.enableBusMaster(pci_dev.bus, pci_dev.dev, pci_dev.func);
    port.outb(base + device_status, 0);
    if (port.inb(base + device_status) != 0) return;
    port.outb(base + device_status, status_ack);
    port.outb(base + device_status, status_ack | status_driver);

    const features = inl(base + host_features) & (feature_ro | feature_flush);
    outl(base + guest_features, features);
    port.outw(base + queue_select, 0);
    const size = port.inw(base + queue_size);
    const desc_bytes = @as(usize, size) * @sizeOf(Descriptor);
    const used_offset = std.mem.alignForward(usize, desc_bytes + 4 + 2 * @as(usize, size), 4096);
    const ring = &queue_memory[disk_count];
    if (size < 3 or used_offset + 4 + @as(usize, size) * @sizeOf(Used) > ring.len) {
        port.outb(base + device_status, status_ack | status_driver | status_failed);
        return;
    }
    const sectors = @as(u64, inl(base + config_offset + 4)) << 32 | inl(base + config_offset);
    if (sectors == 0) {
        port.outb(base + device_status, status_ack | status_driver | status_failed);
        return;
    }

    var name: [32]u8 = @splat(0);
    _ = if (disk_count == 0)
        std.fmt.bufPrint(&name, "virtio-blk", .{}) catch unreachable
    else
        std.fmt.bufPrint(&name, "virtio-blk{d}", .{disk_count}) catch unreachable;
    @memset(ring, 0);
    const disk = &disks[disk_count];
    disk.* = .{
        .dev = .{
            .name = name,
            .readFn = read,
            .max_sectors = driver.Dma.sectors,
            .writeFn = write,
            .totalSectorsFn = totalSectors,
            .flushFn = flush,
            .read_only = features & feature_ro != 0,
        },
        .base = base,
        .sectors = sectors,
        .features = features,
        .size = size,
        .descriptors = @ptrFromInt(@intFromPtr(ring)),
        .available = @ptrFromInt(@intFromPtr(ring) + desc_bytes),
        .used_index = @ptrFromInt(@intFromPtr(ring) + used_offset + 2),
        .used_ring = @ptrFromInt(@intFromPtr(ring) + used_offset + 4),
        .request = undefined,
    };

    if (!blockdev.register(&disk.dev)) return;
    asm volatile ("sfence" ::: .{ .memory = true });
    outl(base + queue_pfn, @intCast(@intFromPtr(ring) / 4096));
    disk.completion.mode = driver.interrupt(pci_dev, .msix, disk, onInterrupt);
    if (disk.completion.mode == .msix) {
        port.outw(base + 22, 0); // queue 0 uses table entry 0
        if (port.inw(base + 22) != 0) disk.completion.mode = .poll;
    }
    disk.available[0] = @intFromBool(disk.completion.mode == .poll);
    port.outb(base + device_status, status_ack | status_driver | status_driver_ok);
    disk_count += 1;

    serial.serialWrite("[VIRTIO-BLK] Found device, queue size=");
    serial.serialWriteDec(size);
    serial.serialWrite("\n[VIRTIO-BLK] Registered as block device ");
    serial.serialWrite(blockdev.name(&disk.dev));
    serial.serialWrite("\n");
    root.vga.write("  [VIRTIO-BLK] Disk: ");
    root.vga.writeDec(sectors / 2);
    root.vga.write(" KB\n");
}
