const std = @import("std");
const root = @import("root");
const vga = root.vga;
const port = root.serial;
const pci = @import("pci.zig");
const blockdev = @import("../fs/blockdev.zig");

// Global HBA registers (ABAR)
const HOST_CAP: u32 = 0x00;
const HOST_CTL: u32 = 0x04;
const HOST_IRQ_STAT: u32 = 0x08;
const HOST_PORTS_IMPL: u32 = 0x0C;
const HOST_VERSION: u32 = 0x10;

const HOST_CTL_AHCI_EN: u32 = 1 << 31;
const HOST_CTL_RESET: u32 = 1 << 0;

// Port registers
const PORT_CLB: u32 = 0x00;
const PORT_CLBU: u32 = 0x04;
const PORT_FB: u32 = 0x08;
const PORT_FBU: u32 = 0x0C;
const PORT_IS: u32 = 0x10;
const PORT_IE: u32 = 0x14;
const PORT_CMD: u32 = 0x18;
const PORT_TFD: u32 = 0x20;
const PORT_SIG: u32 = 0x24;
const PORT_SSTS: u32 = 0x28;
const PORT_SCTL: u32 = 0x2C;
const PORT_SERR: u32 = 0x30;
const PORT_SACT: u32 = 0x34;
const PORT_CI: u32 = 0x38;

const PORT_CMD_ST: u32 = 1 << 0;
const PORT_CMD_FRE: u32 = 1 << 4;
const PORT_CMD_FR: u32 = 1 << 14;
const PORT_CMD_CR: u32 = 1 << 15;
/// Upper bound on a bounded port-status wait. Every other wait in this driver
/// uses the same 100k bound; an unbounded one in the boot path is a hang.
const PORT_BUSY_LIMIT: u32 = 100_000;

const SATA_SIG_ATA: u32 = 0x00000101;
const ATA_DEV_BUSY: u8 = 0x80;
const ATA_DEV_DRQ: u8 = 0x08;
const ATA_DEV_ERR: u8 = 0x01;
const ATA_DEV_FAULT: u8 = 0x20;

const ATA_CMD_READ_DMA_EXT: u8 = 0x25;
const ATA_CMD_WRITE_DMA_EXT: u8 = 0x35;
const ATA_CMD_IDENTIFY: u8 = 0xEC;
const ATA_CMD_FLUSH_CACHE_EXT: u8 = 0xEA;

const FIS_TYPE_REG_H2D: u8 = 0x27;

const MAX_AHCI_PORTS: usize = 4;

// 32-byte Command Header
const HbaCmdHeader = extern struct {
    flags: u16,
    prdtl: u16,
    prdbc: u32,
    ctba: u32,
    ctbau: u32,
    reserved: [4]u32,
};

// 16-byte PRD Entry
const HbaPrdtEntry = extern struct {
    dba: u32,
    dbau: u32,
    reserved: u32,
    dbc: u32, // Bit 31: Interrupt on completion, Bits 21:0 byte count (0-based)
};

// Command Table
const HbaCmdTable = extern struct {
    cfis: [64]u8,
    acmd: [16]u8,
    reserved: [48]u8,
    prdt_entry: [1]HbaPrdtEntry,
    padding: [112]u8, // 256-byte stride keeps every command table 128-byte aligned.
};

var cmd_headers: [MAX_AHCI_PORTS][32]HbaCmdHeader align(1024) = undefined;
var received_fis: [MAX_AHCI_PORTS][256]u8 align(256) = undefined;
var cmd_tables: [MAX_AHCI_PORTS]HbaCmdTable align(128) = undefined;

const driver = @import("driver.zig");
var dma_buffers: [MAX_AHCI_PORTS]driver.Dma = undefined;
var completion: driver.Completion = .{};
var errors: [32]u32 = @splat(0);

fn onInterrupt(_: *anyopaque) void {
    const ports = readReg(HOST_IRQ_STAT);
    for (0..32) |i| {
        if (ports & (@as(u32, 1) << @intCast(i)) == 0) continue;
        const n: u32 = @intCast(i);
        const status = portRead(n, PORT_IS);
        if (status & (1 << 30) != 0) @atomicStore(u32, &errors[i], 1, .release);
        portWrite(n, PORT_IS, status);
    }
    writeReg(HOST_IRQ_STAT, ports);
    completion.notify();
}
var slot_count: usize = 0;
var failed: [MAX_AHCI_PORTS]bool = @splat(false);
const tsc = @import("../arch/tsc.zig");

pub const AhciDrive = struct {
    port_no: u32,
    slot_idx: usize,
    sector_count: u64,
    block_dev: blockdev.BlockDevice,
};

pub var drives: [MAX_AHCI_PORTS]AhciDrive = undefined;
pub var drive_count: usize = 0;
var abar: u64 = 0;

fn readReg(offset: u32) u32 {
    const ptr: *volatile u32 = @ptrFromInt(abar + @as(u64, offset));
    return ptr.*;
}

fn writeReg(offset: u32, val: u32) void {
    const ptr: *volatile u32 = @ptrFromInt(abar + @as(u64, offset));
    ptr.* = val;
}

fn portBase(port_no: u32) u32 {
    return 0x100 + port_no * 0x80;
}

fn portRead(port_no: u32, offset: u32) u32 {
    return readReg(portBase(port_no) + offset);
}

fn portWrite(port_no: u32, offset: u32, val: u32) void {
    writeReg(portBase(port_no) + offset, val);
}

fn stopPort(port_no: u32) void {
    // PxCI.FRE must only be written after PxCI.CR has read 0, so clear ST first,
    // wait for the controller to go idle, and only then release the interface.
    var cmd = portRead(port_no, PORT_CMD);
    cmd &= ~PORT_CMD_ST;
    portWrite(port_no, PORT_CMD, cmd);

    var timeout: u32 = 0;
    while ((portRead(port_no, PORT_CMD) & PORT_CMD_CR) != 0 and timeout < PORT_BUSY_LIMIT) : (timeout += 1) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    cmd = portRead(port_no, PORT_CMD);
    cmd &= ~PORT_CMD_FRE;
    portWrite(port_no, PORT_CMD, cmd);

    timeout = 0;
    while ((portRead(port_no, PORT_CMD) & PORT_CMD_FR) != 0 and timeout < PORT_BUSY_LIMIT) : (timeout += 1) {
        asm volatile ("pause" ::: .{ .memory = true });
    }
}

/// Returns false when the controller never released the port. `stopPort`
/// already bounds the identical CR wait, so an unbounded loop here was pure
/// asymmetry - and it sits in the boot path (main.zig -> ahci.init), so a
/// controller that refuses to clear CR hangs the whole boot with no log line.
fn startPort(port_no: u32) bool {
    var spins: u32 = 0;
    while ((portRead(port_no, PORT_CMD) & PORT_CMD_CR) != 0) : (spins += 1) {
        if (spins > PORT_BUSY_LIMIT) {
            port.serialWrite("[AHCI] port ");
            port.serialWriteDec(port_no);
            port.serialWrite(" stuck busy (CR never cleared); not starting it\n");
            return false;
        }
        asm volatile ("pause" ::: .{ .memory = true });
    }
    var cmd = portRead(port_no, PORT_CMD);
    cmd |= PORT_CMD_FRE;
    cmd |= PORT_CMD_ST;
    portWrite(port_no, PORT_CMD, cmd);
    return true;
}

pub fn init() bool {
    driver.probe(matches, attach);
    if (abar == 0) port.serialWrite("[AHCI] No AHCI controller found\n");
    return drive_count > 0;
}

fn matches(d: *const pci.PciDevice) bool {
    return d.class == 1 and d.subclass == 6 and abar == 0;
}

fn attach(dev: *const pci.PciDevice) void {
    port.serialWrite("[AHCI] Found SATA AHCI controller on PCI ");
    port.serialWriteDec(dev.bus);
    port.serialWrite(":");
    port.serialWriteDec(dev.dev);
    port.serialWrite("\n");

    pci.enableBusMaster(dev.bus, dev.dev, dev.func);

    // BAR5 holds ABAR; it can be a 64-bit BAR on real hardware placed above
    // 4GB. Truncating to 32 bits would alias RAM and corrupt memory on MMIO
    // access, so combine with BAR6 when 64-bit.
    const bar5_lo = pci.readBar(dev.bus, dev.dev, dev.func, 5);
    if (bar5_lo == 0 or bar5_lo == 0xFFFFFFFF or (bar5_lo & 1) != 0) {
        port.serialWrite("[AHCI] Error: invalid ABAR (BAR5)\n");
        return;
    }
    if ((bar5_lo & 0x06) == 0x04) {
        const bar5_hi = pci.readConfig(dev.bus, dev.dev, dev.func, 0x28);
        abar = (@as(u64, bar5_hi) << 32) | (@as(u64, bar5_lo) & 0xFFFFFFF0);
    } else {
        abar = @as(u64, bar5_lo & 0xFFFFFFF0);
    }
    if (abar == 0) {
        port.serialWrite("[AHCI] Error: ABAR is 0\n");
        return;
    }
    if (abar >= 0x1000000000) {
        port.serialWrite("[AHCI] Error: ABAR above identity map, skipping\n");
        abar = 0;
        return;
    }
    port.serialWrite("[AHCI] ABAR base: 0x");
    port.serialWriteHex(abar);
    port.serialWrite("\n");

    // Sanity: unmapped MMIO reads as all-ones. Bail instead of programming
    // a dead controller (writes would land in RAM aliases on truncated BARs).
    const cap_probe = readReg(HOST_CAP);
    if (cap_probe == 0 or cap_probe == 0xFFFFFFFF) {
        port.serialWrite("[AHCI] Error: ABAR not responding, skipping\n");
        abar = 0;
        return;
    }

    // Enable AHCI Mode
    writeReg(HOST_CTL, (readReg(HOST_CTL) | HOST_CTL_AHCI_EN) & ~@as(u32, 2));

    const pi = readReg(HOST_PORTS_IMPL);
    port.serialWrite("[AHCI] Implemented ports bitmap: 0x");
    port.serialWriteHex(pi);
    port.serialWrite("\n");

    drive_count = 0;
    var p: u32 = 0;
    while (p < 32 and drive_count < MAX_AHCI_PORTS) : (p += 1) {
        if ((pi & (@as(u32, 1) << @intCast(p))) != 0) {
            probePort(p);
        }
    }

    port.serialWrite("[AHCI] Detected ");
    port.serialWriteDec(drive_count);
    port.serialWrite(" SATA drive(s)\n");

    if (drive_count == 0) return;
    completion.mode = driver.interrupt(dev, .msi, &completion, onInterrupt);
    if (completion.mode == .msi) {
        for (drives[0..drive_count]) |d| {
            portWrite(d.port_no, PORT_IS, 0xffffffff);
            portWrite(d.port_no, PORT_IE, (1 << 30) | 1);
        }
        writeReg(HOST_IRQ_STAT, 0xffffffff);
        writeReg(HOST_CTL, readReg(HOST_CTL) | 2);
    }
}

fn probePort(port_no: u32) void {
    if (slot_count == MAX_AHCI_PORTS or blockdev.device_count == blockdev.MAX_DEVICES) return;
    const ssts = portRead(port_no, PORT_SSTS);
    const ipm = (ssts >> 8) & 0x0F;
    const det = ssts & 0x0F;

    if (det != 3 or ipm != 1) {
        return; // Device not present or not active
    }

    const sig = portRead(port_no, PORT_SIG);
    if (sig != SATA_SIG_ATA) {
        return; // Not standard SATA hard drive (e.g. ATAPI CD-ROM)
    }

    port.serialWrite("[AHCI] Port ");
    port.serialWriteDec(port_no);
    port.serialWrite(": SATA drive detected, initializing...\n");

    const slot = slot_count;
    slot_count += 1;
    stopPort(port_no);

    const clb_phys = @intFromPtr(&cmd_headers[slot]);
    const fb_phys = @intFromPtr(&received_fis[slot]);
    const ctba_phys = @intFromPtr(&cmd_tables[slot]);

    @memset(@as([*]u8, @ptrCast(&cmd_headers[slot]))[0..@sizeOf(@TypeOf(cmd_headers[0]))], 0);
    @memset(@as([*]u8, @ptrCast(&received_fis[slot]))[0..256], 0);
    @memset(@as([*]u8, @ptrCast(&cmd_tables[slot]))[0..@sizeOf(HbaCmdTable)], 0);

    portWrite(port_no, PORT_CLB, @intCast(clb_phys & 0xFFFFFFFF));
    portWrite(port_no, PORT_CLBU, @intCast((clb_phys >> 32) & 0xFFFFFFFF));
    portWrite(port_no, PORT_FB, @intCast(fb_phys & 0xFFFFFFFF));
    portWrite(port_no, PORT_FBU, @intCast((fb_phys >> 32) & 0xFFFFFFFF));

    // Setup command header 0 to point to command table
    cmd_headers[slot][0].ctba = @intCast(ctba_phys & 0xFFFFFFFF);
    cmd_headers[slot][0].ctbau = @intCast((ctba_phys >> 32) & 0xFFFFFFFF);
    cmd_headers[slot][0].prdtl = 1;

    // Clear error & interrupt status
    portWrite(port_no, PORT_SERR, 0xFFFFFFFF);
    portWrite(port_no, PORT_IS, 0xFFFFFFFF);

    // A port that never releases CR must not be registered: returning early
    // keeps the boot path responsive instead of spinning forever.
    if (!startPort(port_no)) return;

    // Identify drive to get sector count
    const sectors = identifyDrive(port_no, slot);
    if (sectors == 0) return;

    const d = &drives[drive_count];
    d.port_no = port_no;
    d.slot_idx = slot;
    d.sector_count = sectors;
    var name: [32]u8 = @splat(0);
    name[0..4].* = "ahci".*;
    name[4] = @intCast('0' + drive_count);
    d.block_dev = .{
        .name = name,
        .readFn = readSectorWrapper,
        .max_sectors = driver.Dma.sectors,
        .writeFn = writeSectorWrapper,
        .totalSectorsFn = totalSectorsWrapper,
        .flushFn = flushWrapper,
    };
    if (!blockdev.register(&d.block_dev)) return;

    port.serialWrite("[AHCI] Drive registered as ");
    port.serialWrite(blockdev.name(&d.block_dev));
    port.serialWrite(" (");
    port.serialWriteDec(d.sector_count * 512 / (1024 * 1024));
    port.serialWrite(" MB)\n");

    drive_count += 1;
}

fn issue(port_no: u32, slot: usize, command: u8, lba: u64, bytes: usize) bool {
    if (failed[slot]) return false;
    const hz = @max(tsc.frequency, 1_000_000_000);
    var start = tsc.read();
    while (portRead(port_no, PORT_TFD) & (ATA_DEV_BUSY | ATA_DEV_DRQ) != 0 or
        portRead(port_no, PORT_CI) & 1 != 0)
    {
        if (tsc.read() -% start >= hz) {
            serialTimeout(slot);
            return false;
        }
        asm volatile ("pause");
    }

    const table = &cmd_tables[slot];
    @memset(&table.cfis, 0);
    table.cfis[0] = FIS_TYPE_REG_H2D;
    table.cfis[1] = 0x80;
    table.cfis[2] = command;
    if (command == ATA_CMD_READ_DMA_EXT or command == ATA_CMD_WRITE_DMA_EXT) {
        for ([_]usize{ 4, 5, 6, 8, 9, 10 }, 0..) |byte, i| {
            table.cfis[byte] = @truncate(lba >> @as(u6, @intCast(i * 8)));
        }
        table.cfis[7] = 0x40;
        table.cfis[12] = @intCast(bytes / 512);
    }

    const header = &cmd_headers[slot][0];
    header.flags = 5 | (if (command == ATA_CMD_WRITE_DMA_EXT) @as(u16, 1 << 6) else 0);
    header.prdbc = 0;
    const has_data = command != ATA_CMD_FLUSH_CACHE_EXT;
    header.prdtl = if (has_data) 1 else 0;
    if (has_data) {
        const addr = dma_buffers[slot].address();
        table.prdt_entry[0] = .{ .dba = @truncate(addr), .dbau = @truncate(addr >> 32), .reserved = 0, .dbc = @intCast(bytes - 1) };
    }

    @atomicStore(u32, &errors[port_no], 0, .release);
    portWrite(port_no, PORT_IS, 0xffffffff);
    asm volatile ("sfence" ::: .{ .memory = true });
    portWrite(port_no, PORT_CI, 1);
    start = tsc.read();
    const budget = if (has_data) hz else hz * 5;
    while (true) {
        const prior = completion.snapshot();
        if (portRead(port_no, PORT_CI) & 1 == 0) break;
        if (@atomicLoad(u32, &errors[port_no], .acquire) != 0 or portRead(port_no, PORT_IS) & (1 << 30) != 0) {
            // The controller can keep PxCI set on an error. Do not reuse DMA buffers.
            failed[slot] = true;
            return false;
        }
        if (tsc.read() -% start >= budget) {
            serialTimeout(slot);
            return false;
        }
        completion.wait(prior);
    }
    asm volatile ("lfence" ::: .{ .memory = true });
    const ok = @atomicLoad(u32, &errors[port_no], .acquire) == 0 and portRead(port_no, PORT_IS) & (1 << 30) == 0 and
        portRead(port_no, PORT_TFD) & (ATA_DEV_ERR | ATA_DEV_FAULT) == 0 and
        (!has_data or @as(*volatile u32, &header.prdbc).* == bytes);
    if (ok) completion.report(command == ATA_CMD_WRITE_DMA_EXT, bytes);
    return ok;
}

fn serialTimeout(slot: usize) void {
    failed[slot] = true;
    for (drives[0..drive_count]) |*d| if (d.slot_idx == slot) {
        d.block_dev.timed_out = true;
    };
    port.serialWrite("[AHCI] request timed out\n");
}

fn identifyDrive(port_no: u32, slot_idx: usize) u64 {
    if (!issue(port_no, slot_idx, ATA_CMD_IDENTIFY, 0, 512)) return 0;
    return @import("std").mem.readInt(u64, dma_buffers[slot_idx].bytes[200..208], .little);
}

fn getDriveFromDev(dev: *blockdev.BlockDevice) ?*AhciDrive {
    var i: usize = 0;
    while (i < drive_count) : (i += 1) {
        if (&drives[i].block_dev == dev) return &drives[i];
    }
    return null;
}

fn readSectorWrapper(dev: *blockdev.BlockDevice, sector: u64, buf: []u8) bool {
    const d = getDriveFromDev(dev) orelse return false;
    if (!driver.Dma.valid(buf.len, sector, d.sector_count)) return false;
    if (!issue(d.port_no, d.slot_idx, ATA_CMD_READ_DMA_EXT, sector, buf.len)) return false;
    @memcpy(buf, dma_buffers[d.slot_idx].bytes[0..buf.len]);
    return true;
}

fn writeSectorWrapper(dev: *blockdev.BlockDevice, sector: u64, buf: []const u8) bool {
    const d = getDriveFromDev(dev) orelse return false;
    if (!driver.Dma.valid(buf.len, sector, d.sector_count) or failed[d.slot_idx]) return false;
    @memcpy(dma_buffers[d.slot_idx].bytes[0..buf.len], buf);
    return issue(d.port_no, d.slot_idx, ATA_CMD_WRITE_DMA_EXT, sector, buf.len);
}

fn totalSectorsWrapper(dev: *blockdev.BlockDevice) u64 {
    const d = getDriveFromDev(dev) orelse return 0;
    return d.sector_count;
}

fn flushWrapper(dev: *blockdev.BlockDevice) bool {
    const d = getDriveFromDev(dev) orelse return false;
    return issue(d.port_no, d.slot_idx, ATA_CMD_FLUSH_CACHE_EXT, 0, 0);
}
