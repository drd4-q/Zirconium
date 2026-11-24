const std = @import("std");
const root = @import("root");
const vga = root.vga;
const port = root.serial;
const pci = @import("pci.zig");

const CTRL: u32 = 0x0000;
const STATUS: u32 = 0x0008;
const RCTL: u32 = 0x0100;
const TCTL: u32 = 0x0400;
const ICR: u32 = 0x00C0;
const IMC: u32 = 0x00D8;
const RDBAL: u32 = 0x02800;
const RDBAH: u32 = 0x02804;
const RDLEN: u32 = 0x02808;
const RDH: u32 = 0x02810;
const RDT: u32 = 0x02818;
const TDBAL: u32 = 0x03800;
const TDBAH: u32 = 0x03804;
const TDLEN: u32 = 0x03808;
const TDH: u32 = 0x03810;
const TDT: u32 = 0x03818;
const RAL: u32 = 0x05400;
const RAH: u32 = 0x05404;
const RLPML: u32 = 0x05004;
const RFCTL: u32 = 0x05008;
const EERD: u32 = 0x00014;

const RX_DESC_COUNT: u32 = 32;
const TX_DESC_COUNT: u32 = 8;
const PKT_SIZE: usize = 2048;

// RCTL bits (Intel 8254x SDM 13.4.22)
const RCTL_EN: u32 = 1 << 1; // Receiver enable
const RCTL_UPE: u32 = 1 << 3; // Unicast promiscuous
const RCTL_MPE: u32 = 1 << 4; // Multicast promiscuous
const RCTL_BAM: u32 = 1 << 15; // Broadcast accept mode
const RCTL_BSIZE_2048: u32 = 0 << 16; // BSIZE=00 + BSEX=0 → 2048 bytes
const RCTL_SECRC: u32 = 1 << 26; // Strip Ethernet CRC

// TCTL bits
const TCTL_EN: u32 = 1 << 1; // Transmit enable
const TCTL_PSP: u32 = 1 << 3; // Pad short packets

var mmio_base: u64 = 0;
pub var initialized: bool = false;

// Descriptor rings must be 16-byte aligned, placed in a static buffer.
// extern struct: guaranteed C ABI layout (exact e1000 descriptor bit layout).
const RxDesc = extern struct {
    addr: u64,
    length: u16,
    checksum: u16,
    status: u16,
    special: u16,
};

const TxDesc = extern struct {
    addr: u64,
    length: u16,
    cso: u8,
    cmd: u8,
    status: u8,
    css: u8,
    special: u16,
};

var rx_ring: [RX_DESC_COUNT]RxDesc align(16) = undefined;
var tx_ring: [TX_DESC_COUNT]TxDesc align(16) = undefined;
var rx_bufs: [RX_DESC_COUNT][PKT_SIZE]u8 align(16) = undefined;
var tx_bufs: [TX_DESC_COUNT][PKT_SIZE]u8 align(16) = undefined;
var rx_cur: u32 = 0;
var tx_cur: u32 = 0;
pub var mac: [6]u8 = undefined;

pub fn mmioRead(offset: u32) u32 {
    const ptr: *volatile u32 = @ptrFromInt(mmio_base + @as(u64, offset));
    return ptr.*;
}

fn mmioWrite(offset: u32, val: u32) void {
    const ptr: *volatile u32 = @ptrFromInt(mmio_base + @as(u64, offset));
    ptr.* = val;
}

fn readMmioBar(dev: *pci.PciDevice, bar_num: u8) u64 {
    const reg: u8 = @intCast(0x10 + @as(u16, bar_num) * 4);
    const lo = pci.readConfig(dev.bus, dev.dev, dev.func, reg);
    if (lo == 0 or lo == 0xFFFFFFFF) return 0;
    if ((lo & 1) != 0) return 0;
    const IDENTITY_LIMIT: u64 = 0x1000000000; // 64GB boot map
    if ((lo & 0x06) == 0x04) {
        const hi = pci.readConfig(dev.bus, dev.dev, dev.func, reg + 4);
        const full = (@as(u64, hi) << 32) | (@as(u64, lo) & 0xFFFFFFF0);
        if (full == 0 or full == 0xFFFFFFFFFFFFFFFF) return 0;
        if (full >= IDENTITY_LIMIT) return 0;
        return full;
    }
    const base = lo & 0xFFFFFFF0;
    if (base == 0) return 0;
    if (@as(u64, base) >= IDENTITY_LIMIT) return 0;
    return @as(u64, base);
}

fn delay() void {
    var i: u32 = 0;
    while (i < 100000) : (i += 1) {
        asm volatile ("nop");
    }
}

fn delayMs(ms: u32) void {
    var i: u32 = 0;
    while (i < ms) : (i += 1) {
        var j: u32 = 0;
        while (j < 1000) : (j += 1) {
            asm volatile ("nop");
        }
    }
}

fn readEeprom(addr: u32, device_id: u16) u16 {
    const pcie = switch (device_id) {
        0x10D3, 0x10EA, 0x1539, 0x1502, 0x1503 => true,
        else => false,
    };
    const addr_shift: u5 = if (pcie) 2 else 8;
    const done: u32 = if (pcie) 1 << 1 else 1 << 4;
    mmioWrite(EERD, (addr << addr_shift) | 1);
    var timeout: u32 = 0;
    while (timeout < 10000) : (timeout += 1) {
        const val = mmioRead(EERD);
        if ((val & done) != 0) {
            return @intCast((val >> 16) & 0xFFFF);
        }
    }
    return 0;
}

pub fn init(dev: *pci.PciDevice) bool {
    if (dev.vendor_id != 0x8086) {
        return false;
    }
    // Check for e1000-family device IDs (82540EM=0x100E, 82545EM=0x100F, 82543GC=0x1004, 82544EI=0x1008, 82574L=0x10D3, etc.)
    switch (dev.device_id) {
        0x100E, 0x100F, 0x1004, 0x1008, 0x107C, 0x10D3, 0x10EA, 0x1539, 0x1502, 0x1503 => {},
        else => {
            port.serialWrite("[E1000] Non-e1000 Intel device ID 0x");
            port.serialWriteHex(dev.device_id);
            port.serialWrite("\n");
            return false;
        },
    }

    mmio_base = readMmioBar(dev, 0);
    if (mmio_base == 0) {
        port.serialWrite("[E1000] Error: no usable MMIO BAR0\n");
        return false;
    }
    if (mmio_base >= 0x1000000000) {
        port.serialWrite("[E1000] Error: MMIO above identity map, skipping\n");
        mmio_base = 0;
        return false;
    }
    port.serialWrite("[E1000] MMIO base: 0x");
    port.serialWriteHex(mmio_base);
    port.serialWrite("\n");

    pci.enableBusMaster(dev.bus, dev.dev, dev.func);

    // Sanity: dead/unmapped BAR reads back all-ones.
    if (mmioRead(STATUS) == 0xFFFFFFFF) {
        port.serialWrite("[E1000] Error: MMIO not responding, skipping\n");
        mmio_base = 0;
        return false;
    }

    // Mask all interrupts first
    mmioWrite(IMC, 0xFFFFFFFF);

    // Clear any pending interrupts
    _ = mmioRead(ICR);

    // Disable RX and TX
    mmioWrite(RCTL, 0);
    mmioWrite(TCTL, 0);

    // Reset the device
    mmioWrite(CTRL, 0x04000000);
    delayMs(5);

    // Wait for reset to complete
    var timeout: u32 = 0;
    while ((mmioRead(STATUS) & 0x100) != 0 and timeout < 100) : (timeout += 1) {
        delayMs(1);
    }
    port.serialWrite("[E1000] Reset complete\n");

    // Try reading MAC from EEPROM
    const w0 = readEeprom(0, dev.device_id);
    const w1 = readEeprom(1, dev.device_id);
    const w2 = readEeprom(2, dev.device_id);

    if (w0 != 0 or w1 != 0 or w2 != 0) {
        mac[0] = @intCast(w0 & 0xFF);
        mac[1] = @intCast((w0 >> 8) & 0xFF);
        mac[2] = @intCast(w1 & 0xFF);
        mac[3] = @intCast((w1 >> 8) & 0xFF);
        mac[4] = @intCast(w2 & 0xFF);
        mac[5] = @intCast((w2 >> 8) & 0xFF);
        port.serialWrite("[E1000] MAC from EEPROM\n");
    } else {
        // QEMU default e1000 MAC
        mac = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
        port.serialWrite("[E1000] MAC hardcoded (QEMU default)\n");
    }

    // Set link up
    mmioWrite(CTRL, mmioRead(CTRL) | 0x40);
    delayMs(50);

    port.serialWrite("[E1000] MAC: ");
    printMac();
    port.serialWrite("\n");

    // Set RAL/RAH from MAC
    const ral_val: u32 = @intCast(@as(u32, mac[0]) | (@as(u32, mac[1]) << 8) | (@as(u32, mac[2]) << 16) | (@as(u32, mac[3]) << 24));
    const rah_val: u32 = @intCast(@as(u32, mac[4]) | (@as(u32, mac[5]) << 8));
    mmioWrite(RAL, ral_val);
    mmioWrite(RAH, rah_val | 0x80000000); // Address valid

    // Set link up
    mmioWrite(CTRL, mmioRead(CTRL) | 0x40);
    delayMs(50);

    port.serialWrite("[E1000] Setting up RX\n");
    setupRx();
    port.serialWrite("[E1000] Setting up TX\n");
    setupTx();

    // Configure RX. The previous bit values were wrong on every flag:
    //   0x40 was labelled "BSIZE=2048" but bit 6 is LBM[0] (loopback mode);
    //   0x08 was labelled "BAM" but bit 3 is UPE (unicast promiscuous).
    // Real broadcast accept is bit 15, and BSIZE=2048 is bits 17:16 == 00 with
    // BSEX clear, i.e. the default. Because BAM was never set, the NIC silently
    // dropped every broadcast frame — which is exactly what a DHCP OFFER is, so
    // `dhcp` could never get a lease.
    mmioWrite(RCTL, RCTL_EN | RCTL_BAM | RCTL_SECRC | RCTL_BSIZE_2048);

    // Configure TX: enable + pad short packets (the NIC pads to the 60-byte
    // Ethernet minimum, which ARP frames need).
    mmioWrite(TCTL, TCTL_EN | TCTL_PSP |
        (0x0F << 12) | // COLD = collision distance
        (0x10 << 4)); // CT = collision threshold

    // Leave RX interrupts masked: the stack polls (net.poll) and an unhandled
    // RXDW interrupt on a vector with no handler just burns time.
    mmioWrite(IMC, 0xFFFFFFFF);

    initialized = true;
    port.serialWrite("[E1000] Init complete, link up\n");
    return true;
}

fn setupRx() void {
    var i: u32 = 0;
    while (i < RX_DESC_COUNT) : (i += 1) {
        rx_ring[i].addr = @intFromPtr(&rx_bufs[@as(usize, @intCast(i))]);
        rx_ring[i].length = 0;
        rx_ring[i].checksum = 0;
        rx_ring[i].status = 0;
        rx_ring[i].special = 0;
    }

    rx_cur = 0;

    const ring_addr = @intFromPtr(&rx_ring);
    mmioWrite(RDBAL, @intCast(ring_addr & 0xFFFFFFFF));
    mmioWrite(RDBAH, @intCast(ring_addr >> 32));
    mmioWrite(RDLEN, RX_DESC_COUNT * @sizeOf(RxDesc));
    mmioWrite(RDH, 0);
    mmioWrite(RDT, RX_DESC_COUNT - 1);

    port.serialWrite("[E1000] RX ring at 0x");
    port.serialWriteHex(ring_addr);
    port.serialWrite("\n");
}

fn setupTx() void {
    var i: u32 = 0;
    while (i < TX_DESC_COUNT) : (i += 1) {
        tx_ring[i].addr = @intFromPtr(&tx_bufs[@as(usize, @intCast(i))]);
        tx_ring[i].length = 0;
        tx_ring[i].cso = 0;
        tx_ring[i].cmd = 0;
        tx_ring[i].status = 0;
        tx_ring[i].css = 0;
        tx_ring[i].special = 0;
    }

    tx_cur = 0;

    const ring_addr = @intFromPtr(&tx_ring);
    mmioWrite(TDBAL, @intCast(ring_addr & 0xFFFFFFFF));
    mmioWrite(TDBAH, @intCast(ring_addr >> 32));
    mmioWrite(TDLEN, TX_DESC_COUNT * @sizeOf(TxDesc));
    mmioWrite(TDH, 0);
    mmioWrite(TDT, 0);

    port.serialWrite("[E1000] TX ring at 0x");
    port.serialWriteHex(ring_addr);
    port.serialWrite("\n");
}

/// Verbose per-packet serial tracing. Off by default: it emitted ~15 lines per
/// frame at 115200 baud, which is slower than the network itself and turned
/// every TCP timeout into a self-fulfilling prophecy.
pub var debug_trace: bool = false;

/// Descriptor fields are owned by the NIC between doorbell and DD. They are
/// DMA-updated plain memory, so every read has to go through a volatile
/// pointer: a normal load may be hoisted out of a spin loop, which would turn
/// the "wait for DD" into a no-op and let us overwrite a live descriptor.
fn txDescStatus(idx: usize) u8 {
    return @as(*const volatile u8, @ptrCast(&tx_ring[idx].status)).*;
}

fn txDescLength(idx: usize) u16 {
    return @as(*const volatile u16, @ptrCast(&tx_ring[idx].length)).*;
}

pub fn transmit(data: []const u8) void {
    if (!initialized or mmio_base == 0) return;
    if (data.len == 0) return;
    const len = @min(data.len, PKT_SIZE);

    // Wait for the descriptor we are about to reuse to be free (DD set or never
    // used). The old code just spun 10k nops and reused the slot regardless,
    // which could clobber a frame the NIC had not sent yet.
    //
    // The status/length words are written by the NIC over DMA, so they must be
    // read through a volatile pointer: a plain load can be hoisted out of the
    // loop, which turns the wait into a single check and lets transmit() return
    // while the controller is still reading the buffer.
    var spins: u32 = 0;
    while (txDescStatus(tx_cur) & 0x01 == 0 and txDescLength(tx_cur) != 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    @memcpy(tx_bufs[tx_cur][0..len], data[0..len]);

    tx_ring[tx_cur].addr = @intFromPtr(&tx_bufs[tx_cur]);
    tx_ring[tx_cur].length = @intCast(len);
    tx_ring[tx_cur].cmd = 0x0B; // EOP + IFCS + RS (report status → DD gets set)
    tx_ring[tx_cur].status = 0;
    tx_ring[tx_cur].cso = 0;
    tx_ring[tx_cur].css = 0;
    tx_ring[tx_cur].special = 0;

    const sent_idx = tx_cur;
    const new_tail = (tx_cur + 1) % TX_DESC_COUNT;
    mmioWrite(TDT, new_tail);
    tx_cur = new_tail;

    // Wait for the NIC to report this descriptor done.
    spins = 0;
    while (txDescStatus(sent_idx) & 0x01 == 0 and spins < 1_000_000) : (spins += 1) {
        asm volatile ("pause" ::: .{ .memory = true });
    }

    if (debug_trace) {
        port.serialWrite("[E1000] TX len=");
        port.serialWriteDec(len);
        port.serialWrite(" desc=");
        port.serialWriteDec(sent_idx);
        port.serialWrite(" status=");
        port.serialWriteHexShort(txDescStatus(sent_idx));
        port.serialWrite("\n");
    }
}

/// RX descriptor fields are owned by the NIC between doorbell and DD.  They
/// are DMA-updated plain memory, so every read has to go through a volatile
/// pointer for the same reason the TX path does: a normal load may be hoisted
/// out of the polling loop, which would make the NIC look permanently idle.
fn rxDescStatus(idx: u32) u8 {
    return @as(*const volatile u8, @ptrCast(&rx_ring[idx].status)).*;
}

fn rxDescLength(idx: u32) u16 {
    return @as(*const volatile u16, @ptrCast(&rx_ring[idx].length)).*;
}

pub fn receive(buf: []u8) ?usize {
    if (!initialized or mmio_base == 0) return null;
    if (rxDescStatus(rx_cur) & 0x01 == 0) { // DD
        return null;
    }

    const len = @as(usize, rxDescLength(rx_cur));
    const copy_len = @min(len, buf.len);
    @memcpy(buf[0..copy_len], rx_bufs[@as(usize, @intCast(rx_cur))][0..copy_len]);

    // Reset descriptor
    rx_ring[rx_cur].status = 0;
    rx_ring[rx_cur].length = 0;
    rx_ring[rx_cur].addr = @intFromPtr(&rx_bufs[@as(usize, @intCast(rx_cur))]);

    // RDT must name the *last* descriptor software has handed back, i.e. the one
    // just recycled. Writing the next index instead handed the NIC a descriptor
    // we were about to read, so under load frames were overwritten mid-parse.
    const recycled = rx_cur;
    rx_cur = (rx_cur + 1) % RX_DESC_COUNT;
    mmioWrite(RDT, recycled);

    if (debug_trace) {
        port.serialWrite("[E1000] RX len=");
        port.serialWriteDec(copy_len);
        port.serialWrite("\n");
    }

    return copy_len;
}

pub fn printMac() void {
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        if (i > 0) port.serialWrite(":");
        const h = "0123456789ABCDEF";
        port.serialWrite(&[_]u8{ h[mac[i] >> 4], h[mac[i] & 0xF] });
    }
}

pub fn printMacVga() void {
    const h = "0123456789ABCDEF";
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        if (i > 0) vga.putChar(':');
        vga.putChar(h[mac[i] >> 4]);
        vga.putChar(h[mac[i] & 0xF]);
    }
}
