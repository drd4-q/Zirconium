const std = @import("std");
const root = @import("root");
const serial = root.serial;
const timer = @import("../timer.zig");
const types = @import("types.zig");
const dma = @import("dma.zig");
const pci_detect = @import("pci_detect.zig");

pub const UsbSetupPacket = types.UsbSetupPacket;
pub const UsbPortStatus = types.UsbPortStatus;

pub const XhciTrb = extern struct {
    parameter: u64 = 0,
    status: u32 = 0,
    control: u32 = 0, // Bit 0: Cycle bit, bits 15:10: Type
};

const MAX_PENDING_XHCI_EVENTS: usize = 256;
const XHCI_LEGACY_DISABLE_SMI: u32 = (0x7 << 1) | (0xFF << 5) | (0x7 << 17);
const XHCI_LEGACY_SMI_EVENTS: u32 = 0x7 << 29;

pub const ErstEntry = extern struct {
    ring_segment_base_address: u64 = 0,
    ring_segment_size: u16 = 0,
    _reserved: u16 = 0,
    _pad: u32 = 0,
};

pub const TRB_TYPE_NORMAL: u32 = 1;
pub const TRB_TYPE_SETUP_STAGE: u32 = 2;
pub const TRB_TYPE_DATA_STAGE: u32 = 3;
pub const TRB_TYPE_STATUS_STAGE: u32 = 4;
pub const TRB_TYPE_LINK: u32 = 6;
pub const TRB_TYPE_ENABLE_SLOT: u32 = 9;
pub const TRB_TYPE_DISABLE_SLOT: u32 = 10;
pub const TRB_TYPE_ADDRESS_DEVICE: u32 = 11;
pub const TRB_TYPE_CONFIG_ENDPOINT: u32 = 12;
pub const TRB_TYPE_EVAL_CONTEXT: u32 = 13;
pub const TRB_TYPE_RESET_ENDPOINT: u32 = 14;
pub const TRB_TYPE_TRANSFER_EVENT: u32 = 32;

// Normal/Setup/Data/Status TRBs carry Transfer Length in the low 17 bits
// of the status dword.  Bits 17:21 are TD Size; bits 22:31 are the
// interrupter target.  The event TRB is different: its transfer length is
// the low 24 bits, and is decoded separately when polling events.
inline fn trbLength(len: u32) u32 {
    return len & 0x1FFFF;
}
pub const TRB_TYPE_COMMAND_COMPLETION: u32 = 33;
const MAX_SCRATCHPADS: usize = 1024;
const SCRATCHPAD_ENTRY_SIZE: usize = 8;
pub const TRB_TYPE_PORT_STATUS_CHANGE: u32 = 34;
const CMD_RING_TRBS: u64 = 4096 / @sizeOf(XhciTrb);

inline fn readTrbControl(trb: *const XhciTrb) u32 {
    return @as(*const volatile u32, @ptrCast(&trb.control)).*;
}

inline fn readTrbStatus(trb: *const XhciTrb) u32 {
    return @as(*const volatile u32, @ptrCast(&trb.status)).*;
}

inline fn snapshotTrb(trb: *const XhciTrb) XhciTrb {
    return XhciTrb{
        .parameter = @as(*const volatile u64, @ptrCast(&trb.parameter)).*,
        .status = readTrbStatus(trb),
        .control = readTrbControl(trb),
    };
}

inline fn readMmio32(addr: usize) u32 {
    const p: *const volatile u32 = @ptrFromInt(addr);
    return p.*;
}

inline fn writeMmio32(addr: usize, val: u32) void {
    const p: *volatile u32 = @ptrFromInt(addr);
    p.* = val;
}

inline fn readMmio64(addr: usize) u64 {
    return @as(u64, readMmio32(addr)) |
        (@as(u64, readMmio32(addr + 4)) << 32);
}

inline fn writeMmio64(addr: usize, val: u64) void {
    // xHCI registers with 64-bit fields are not required to support an
    // indivisible 64-bit MMIO access.  Use the low/high dword form used by
    // Linux and keep the ordering explicit for real controllers.
    writeMmio32(addr, @truncate(val));
    writeMmio32(addr + 4, @truncate(val >> 32));
}

inline fn readMmio8(addr: usize) u8 {
    const p: *const volatile u8 = @ptrFromInt(addr);
    return p.*;
}

inline fn readMmio16(addr: usize) u16 {
    const p: *const volatile u16 = @ptrFromInt(addr);
    return p.*;
}

fn spinDelayMs(ms: u32) void {
    if (timer.ticks > 0) {
        const needed: u64 = if (ms == 0) 0 else ((@as(u64, ms) + 9) / 10);
        const target = timer.tickCount() + needed;
        while (timer.tickCount() < target) {
            asm volatile ("pause" ::: .{ .memory = true });
        }
    } else {
        var i: u32 = 0;
        while (i < ms * 10000) : (i += 1) {
            asm volatile ("pause" ::: .{ .memory = true });
        }
    }
}

pub const XhciSlot = struct {
    active: bool = false,
    slot_id: u8 = 0,
    port_idx: u8 = 0,
    speed_code: u8 = 0,
    root_port: u8 = 0,
    route_string: u32 = 0,
    parent_slot_id: u8 = 0,
    parent_port: u8 = 0,

    dev_ctx_phys: usize = 0,
    input_ctx_phys: usize = 0,

    ep0_ring_phys: usize = 0,
    ep0_ring: *[16]XhciTrb = undefined,
    ep0_enqueue: usize = 0,
    ep0_cycle: u1 = 1,

    intr_ring_phys: usize = 0,
    intr_ring: *[16]XhciTrb = undefined,
    intr_enqueue: usize = 0,
    intr_cycle: u1 = 1,
    intr_dci: u8 = 0,

    intr2_ring_phys: usize = 0,
    intr2_ring: *[16]XhciTrb = undefined,
    intr2_enqueue: usize = 0,
    intr2_cycle: u1 = 1,
    intr2_dci: u8 = 0,

    // Separate transfer rings for bulk IN/OUT.  A device may use both
    // directions (USB mass storage is the common case), so they cannot share
    // one ring or one DCI state.
    bulk_in_ring_phys: usize = 0,
    bulk_in_ring: *[16]XhciTrb = undefined,
    bulk_in_enqueue: usize = 0,
    bulk_in_cycle: u1 = 1,
    bulk_in_dci: u8 = 0,
    bulk_in_max_packet: u16 = 512,
    bulk_out_ring_phys: usize = 0,
    bulk_out_ring: *[16]XhciTrb = undefined,
    bulk_out_enqueue: usize = 0,
    bulk_out_cycle: u1 = 1,
    bulk_out_dci: u8 = 0,
    bulk_out_max_packet: u16 = 512,
    bulk_buf_phys: usize = 0,
    bulk_buf: *[4096]u8 = undefined,

    ctrl_buf_phys: usize = 0,
    ctrl_buf: *[512]u8 = undefined,

    /// Last dequeue pointer `diagLogState` printed per endpoint, so the
    /// `Output EP` line appears only when the dequeue moves.
    diag_last_deq: [64]u64 = @splat(0),
};

pub const XhciController = struct {
    id: u8,
    bus: u8,
    dev: u8,
    func: u8,
    vendor_id: u16,
    device_id: u16,
    irq: u8,
    mmio_base: usize,
    op_regs: usize = 0,
    rt_regs: usize = 0,
    db_regs: usize = 0,
    num_ports: u8 = 0,
    max_slots: u8 = 0,
    csz_64: bool = false,
    /// HCIVERSION (the xHCI spec revision, 0x0100 = 1.0).  A hub's slot
    /// context is updated with a Configure Endpoint command from 1.0 on and
    /// with an Evaluate Context command before that
    /// (`xhci_update_hub_device()` in Linux's `drivers/usb/host/xhci.c`).
    hci_version: u16 = 0,
    ports: [32]UsbPortStatus = undefined,
    slots: [16]XhciSlot = @splat(.{ .active = false, .slot_id = 0, .port_idx = 0, .speed_code = 0, .root_port = 0, .route_string = 0, .parent_slot_id = 0, .parent_port = 0, .dev_ctx_phys = 0, .input_ctx_phys = 0, .ep0_ring_phys = 0, .ep0_ring = undefined, .ep0_enqueue = 0, .ep0_cycle = 1, .intr_ring_phys = 0, .intr_ring = undefined, .intr_enqueue = 0, .intr_cycle = 1, .intr_dci = 0, .intr2_ring_phys = 0, .intr2_ring = undefined, .intr2_enqueue = 0, .intr2_cycle = 1, .intr2_dci = 0, .bulk_in_ring_phys = 0, .bulk_in_ring = undefined, .bulk_in_enqueue = 0, .bulk_in_cycle = 1, .bulk_in_dci = 0, .bulk_in_max_packet = 512, .bulk_out_ring_phys = 0, .bulk_out_ring = undefined, .bulk_out_enqueue = 0, .bulk_out_cycle = 1, .bulk_out_dci = 0, .bulk_out_max_packet = 512, .bulk_buf_phys = 0, .bulk_buf = undefined, .ctrl_buf_phys = 0, .ctrl_buf = undefined }),

    // PMM DMA Memory
    dcbaa_phys: usize = 0,
    dcbaa: *[32]u64 = undefined,

    cmd_ring_phys: usize = 0,
    cmd_ring: *[256]XhciTrb = undefined,
    cmd_enqueue: usize = 0,
    cmd_cycle: u1 = 1,

    event_ring_phys: usize = 0,
    event_ring: *[256]XhciTrb = undefined,
    erst_phys: usize = 0,
    erst: *ErstEntry = undefined,
    event_dequeue: usize = 0,
    event_cycle: u1 = 1,
    // Synchronous command/control/bulk waits must not discard transfer
    // events belonging to an already-running interrupt endpoint.
    pending_events: [MAX_PENDING_XHCI_EVENTS]XhciTrb = undefined,
    pending_event_head: usize = 0,
    pending_event_tail: usize = 0,
    pending_event_count: usize = 0,

    scratchpad_array_phys: usize = 0,
    scratchpad_array_pages: usize = 0,
    scratchpad_pages: [MAX_SCRATCHPADS]usize = @splat(0),
    scratchpad_count: usize = 0,

    // Bring-up diagnostics.  A real xHCI can enumerate a keyboard, configure
    // its interrupt endpoint and then never deliver a report; the only way to
    // tell "the event never arrives" from "the report arrived and the HID
    // layer dropped it" is a log of what the event ring actually contained.
    diag_polls: u32 = 0,
    diag_transfer_events: u32 = 0,
    diag_logged: [32]u64 = @splat(0),
    diag_port_change_logged: bool = false,

    dma_pool: dma.UsbDmaPool = dma.UsbDmaPool.init(),

    fn queuePendingEvent(self: *XhciController, event: XhciTrb) void {
        if (self.pending_event_count >= self.pending_events.len) {
            // This should only be possible if the host has produced more
            // events than the entire event ring while software is blocked.
            // Do not overwrite an older HID report silently.
            serial.serialWrite("[XHCI] pending event queue full\n");
            return;
        }
        self.pending_events[self.pending_event_tail] = event;
        self.pending_event_tail = (self.pending_event_tail + 1) % self.pending_events.len;
        self.pending_event_count += 1;
    }

    fn popPendingEvent(self: *XhciController) ?XhciTrb {
        if (self.pending_event_count == 0) return null;
        const event = self.pending_events[self.pending_event_head];
        self.pending_event_head = (self.pending_event_head + 1) % self.pending_events.len;
        self.pending_event_count -= 1;
        if (self.pending_event_count == 0) {
            self.pending_event_head = 0;
            self.pending_event_tail = 0;
        }
        return event;
    }

    fn takePendingTransfer(self: *XhciController, slot_id: u8, dci: u8) ?XhciTrb {
        var relative: usize = 0;
        while (relative < self.pending_event_count) : (relative += 1) {
            var index = (self.pending_event_head + relative) % self.pending_events.len;
            const event = self.pending_events[index];
            const event_type = (event.control >> 10) & 0x3F;
            const event_slot: u8 = @intCast((event.control >> 24) & 0xFF);
            const event_dci: u8 = @intCast((event.control >> 16) & 0x1F);
            if (event_type != TRB_TYPE_TRANSFER_EVENT or event_slot != slot_id or event_dci != dci) continue;

            // Remove the matching entry while preserving the order of all
            // other deferred events.
            var move = relative;
            while (move + 1 < self.pending_event_count) : (move += 1) {
                const next = (index + 1) % self.pending_events.len;
                self.pending_events[index] = self.pending_events[next];
                index = next;
            }
            self.pending_event_tail = (self.pending_event_tail + self.pending_events.len - 1) % self.pending_events.len;
            self.pending_event_count -= 1;
            if (self.pending_event_count == 0) {
                self.pending_event_head = 0;
                self.pending_event_tail = 0;
            }
            return event;
        }
        return null;
    }

    fn setInputContextFlags(self: *XhciController, slot: *XhciSlot, add_flags: u32) void {
        const input_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys));
        input_ctx[0] = 0; // Drop Context Flags
        input_ctx[1] = add_flags; // Add Context Flags
        // The remainder of the Input Control Context is reserved in both
        // 32-byte and 64-byte context modes. Clear the full context so a
        // 64-byte-mode controller never observes stale reserved dwords.
        const ctx_size: usize = if (self.csz_64) 64 else 32;
        var i: usize = 2;
        while (i < ctx_size / 4) : (i += 1) input_ctx[i] = 0;
    }

    fn copySlotContextToInput(self: *XhciController, slot: *XhciSlot) void {
        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const input_slot = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        const output_slot = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys));
        var i: usize = 0;
        while (i < 8) : (i += 1) input_slot[i] = output_slot[i];
    }

    fn copyEndpointContextToInput(self: *XhciController, slot: *XhciSlot, dci: u8) void {
        const ctx_size: usize = if (self.csz_64) 64 else 32;
        // The Input Context begins with the Input Control Context, so DCI N
        // is at (N + 1) * ctx_size.  The Output Device Context has no such
        // leading context: DCI N is at N * ctx_size there.  Reading the
        // output with the input's offset copies the *next* endpoint's
        // context - for EP0 that is a context that does not exist at all,
        // so the Evaluate Context command carried a zeroed EP0 context and
        // the controller rejected it on real hardware.
        const input_ep = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + (@as(usize, dci) + 1) * ctx_size));
        const output_ep = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys + @as(usize, dci) * ctx_size));
        const words: usize = ctx_size / 4;
        var i: usize = 0;
        while (i < words) : (i += 1) input_ep[i] = output_ep[i];
    }

    inline fn encodeTrbLength(_: *const XhciController, len: u32) u32 {
        return trbLength(len);
    }

    pub fn init(self: *XhciController, pci_ctrl: *const pci_detect.PciUsbController, id: u8) bool {
        self.id = id;
        self.bus = pci_ctrl.bus;
        self.dev = pci_ctrl.dev;
        self.func = pci_ctrl.func;
        self.vendor_id = pci_ctrl.vendor_id;
        self.device_id = pci_ctrl.device_id;
        self.irq = pci_ctrl.irq;
        self.mmio_base = pci_ctrl.mmio_base;
        self.pending_event_head = 0;
        self.pending_event_tail = 0;
        self.pending_event_count = 0;

        serial.serialWrite("[XHCI] Init: PCI ");
        serial.serialWriteDec(pci_ctrl.bus);
        serial.serialWrite(":");
        serial.serialWriteDec(pci_ctrl.dev);
        serial.serialWrite(".");
        serial.serialWriteDec(pci_ctrl.func);
        serial.serialWrite(" MMIO=0x");
        serial.serialWriteHex(self.mmio_base);
        serial.serialWrite("\n");

        if (self.mmio_base == 0) {
            serial.serialWrite("[XHCI] FAIL: MMIO base is 0\n");
            return false;
        }

        // ─── Read capability registers with sanity checks ───────────
        const cap_len = readMmio8(self.mmio_base + 0x00);
        if (cap_len == 0 or cap_len == 0xFF) {
            serial.serialWrite("[XHCI] FAIL: CAPLENGTH=0x");
            serial.serialWriteHex(cap_len);
            serial.serialWrite(" — MMIO may not be mapped or controller absent\n");
            return false;
        }
        self.op_regs = self.mmio_base + cap_len;
        self.hci_version = readMmio16(self.mmio_base + 0x02);

        const hcs1 = readMmio32(self.mmio_base + 0x04);
        if (hcs1 == 0 or hcs1 == 0xFFFFFFFF) {
            serial.serialWrite("[XHCI] FAIL: HCSPARAMS1=0x");
            serial.serialWriteHex(hcs1);
            serial.serialWrite(" — controller not responding\n");
            return false;
        }
        self.max_slots = @intCast(hcs1 & 0xFF);
        self.num_ports = @intCast(@min((hcs1 >> 24) & 0xFF, 32));

        serial.serialWrite("[XHCI] CAPLENGTH=");
        serial.serialWriteDec(cap_len);
        serial.serialWrite(" OP_REGS=0x");
        serial.serialWriteHex(self.op_regs);
        serial.serialWrite(" MAX_SLOTS=");
        serial.serialWriteDec(self.max_slots);
        serial.serialWrite(" NUM_PORTS=");
        serial.serialWriteDec(self.num_ports);
        serial.serialWrite("\n");

        const hcs2 = readMmio32(self.mmio_base + 0x08);
        // HCSPARAMS2: Max Scratchpad Bypass Hi occupies bits 25:21 and
        // Lo occupies bits 31:27.  The two fields are concatenated as a
        // 10-bit count (Hi << 5 | Lo).
        const max_scratchpads: usize = (((hcs2 >> 21) & 0x1F) << 5) | ((hcs2 >> 27) & 0x1F);
        serial.serialWrite("[XHCI] HCSPARAMS2=0x");
        serial.serialWriteHex(hcs2);
        serial.serialWrite(" scratchpads=");
        serial.serialWriteDec(max_scratchpads);
        serial.serialWrite("\n");

        const hcc1 = readMmio32(self.mmio_base + 0x10);
        self.csz_64 = (hcc1 & (1 << 2)) != 0;
        const xecp = (hcc1 >> 16) & 0xFFFF;

        serial.serialWrite("[XHCI] HCC1=0x");
        serial.serialWriteHex(hcc1);
        serial.serialWrite(" CSZ64=");
        serial.serialWrite(if (self.csz_64) "yes" else "no");
        serial.serialWrite(" XECP=0x");
        serial.serialWriteHex(xecp);
        serial.serialWrite("\n");

        const db_raw = readMmio32(self.mmio_base + 0x14);
        const rt_raw = readMmio32(self.mmio_base + 0x18);
        self.db_regs = self.mmio_base + (db_raw & ~@as(u32, 0x03));
        self.rt_regs = self.mmio_base + (rt_raw & ~@as(u32, 0x1F));

        // ─── BIOS Handoff (USBLEGSUP) ──────────────────────────────
        if (xecp != 0) {
            serial.serialWrite("[XHCI] BIOS handoff: searching extended capabilities...\n");
            var cap_offset = self.mmio_base + (@as(usize, xecp) << 2);
            // Safety: limit traversal to 256 iterations to prevent runaway
            var cap_iter: u32 = 0;
            var bios_handled = false;
            while (cap_iter < 256) : (cap_iter += 1) {
                // Bounds check: cap_offset must be within the mapped MMIO BAR range (256 KB)
                if (cap_offset < self.mmio_base or cap_offset >= self.mmio_base + 0x40000) {
                    serial.serialWrite("[XHCI] BIOS handoff: cap_offset out of MMIO range, aborting\n");
                    break;
                }
                const cap_val = readMmio32(cap_offset);
                if (cap_val == 0xFFFFFFFF) {
                    serial.serialWrite("[XHCI] BIOS handoff: MMIO read returned 0xFFFFFFFF at offset 0x");
                    serial.serialWriteHex(cap_offset - self.mmio_base);
                    serial.serialWrite(" — aborting\n");
                    break;
                }
                const cap_id = cap_val & 0xFF;
                if (cap_id == 1) { // USB Legacy Support
                    serial.serialWrite("[XHCI] Found USBLEGSUP at offset 0x");
                    serial.serialWriteHex(cap_offset - self.mmio_base);
                    serial.serialWrite("\n");
                    // Bit 24 = OS Owned Semaphore, Bit 16 = BIOS Owned Semaphore
                    writeMmio32(cap_offset, cap_val | (1 << 24));
                    var spins: u32 = 0;
                    while (spins < 1000) : (spins += 1) {
                        if ((readMmio32(cap_offset) & (1 << 16)) == 0) break;
                        spinDelayMs(1);
                    }
                    if (spins >= 1000) {
                        serial.serialWrite("[XHCI] WARN: BIOS did not release ownership, forcing claim\n");
                        writeMmio32(cap_offset, (readMmio32(cap_offset) & ~@as(u32, 1 << 16)) | (1 << 24));
                    } else {
                        serial.serialWrite("[XHCI] BIOS handoff OK\n");
                    }
                    // Disable the firmware SMI sources while preserving the
                    // read-only status bits, then clear the RW1C event bits.
                    var legctl = readMmio32(cap_offset + 4);
                    legctl &= ~XHCI_LEGACY_DISABLE_SMI;
                    legctl |= XHCI_LEGACY_SMI_EVENTS;
                    writeMmio32(cap_offset + 4, legctl);
                    bios_handled = true;
                    break;
                }
                const next = (cap_val >> 8) & 0xFF;
                if (next == 0) break;
                cap_offset += (@as(usize, next) << 2);
            }
            if (!bios_handled and cap_iter < 256) {
                serial.serialWrite("[XHCI] BIOS handoff: no USBLEGSUP found, continuing\n");
            }
        }

        // ─── Halt controller ────────────────────────────────────────
        serial.serialWrite("[XHCI] Halting controller...\n");
        var usbcmd = readMmio32(self.op_regs + 0x00);
        writeMmio32(self.op_regs + 0x00, usbcmd & ~@as(u32, 1)); // Clear RS
        var wait_halt: u32 = 0;
        while (wait_halt < 1000) : (wait_halt += 1) {
            if ((readMmio32(self.op_regs + 0x04) & 1) != 0) break; // HCHalted
            spinDelayMs(1);
        }
        if (wait_halt >= 1000) {
            serial.serialWrite("[XHCI] WARN: Controller did not halt after 1s\n");
        }

        // ─── Reset controller ───────────────────────────────────────
        serial.serialWrite("[XHCI] Resetting controller (HCRST)...\n");
        writeMmio32(self.op_regs + 0x00, readMmio32(self.op_regs + 0x00) | 2); // HCRST
        var wait_reset: u32 = 0;
        while (wait_reset < 1000) : (wait_reset += 1) {
            if ((readMmio32(self.op_regs + 0x00) & 2) == 0) break;
            spinDelayMs(1);
        }
        if (wait_reset >= 1000) {
            serial.serialWrite("[XHCI] WARN: HCRST did not clear after 1s\n");
        }

        // Wait for Controller Not Ready (CNR bit 11) to clear
        serial.serialWrite("[XHCI] Waiting for CNR to clear...\n");
        var wait_cnr: u32 = 0;
        while (wait_cnr < 1000) : (wait_cnr += 1) {
            if ((readMmio32(self.op_regs + 0x04) & (1 << 11)) == 0) break;
            spinDelayMs(1);
        }
        if (wait_cnr >= 1000) {
            serial.serialWrite("[XHCI] WARN: CNR did not clear after 1s\n");
        }

        // ─── Configure Max Device Slots Enabled ─────────────────────
        const slots_en = @min(self.max_slots, 16);
        writeMmio32(self.op_regs + 0x38, @as(u32, slots_en)); // CONFIG
        serial.serialWrite("[XHCI] Configured ");
        serial.serialWriteDec(slots_en);
        serial.serialWrite(" device slots\n");

        // ─── Allocate DCBAA ─────────────────────────────────────────
        const dcbaa_page = dma.allocPage() orelse {
            serial.serialWrite("[XHCI] FAIL: Could not allocate DCBAA page\n");
            return false;
        };
        self.dcbaa_phys = dcbaa_page;
        self.dcbaa = @ptrCast(@alignCast(@as([*]u64, @ptrFromInt(dcbaa_page))));

        // Setup scratchpad buffers if required.  The DCBAA scratchpad array
        // itself is an array of 64-bit pointers, not a single 4 KiB page.
        if (max_scratchpads > 0) {
            self.scratchpad_count = @min(max_scratchpads, MAX_SCRATCHPADS);
            serial.serialWrite("[XHCI] Scratchpads requested: ");
            serial.serialWriteDec(max_scratchpads);
            serial.serialWrite(", allocating: ");
            serial.serialWriteDec(self.scratchpad_count);
            serial.serialWrite(" page(s)\n");

            const array_bytes = self.scratchpad_count * SCRATCHPAD_ENTRY_SIZE;
            self.scratchpad_array_pages = (array_bytes + dma.PAGE_SIZE - 1) / dma.PAGE_SIZE;
            const sp_array_base = dma.allocPages(self.scratchpad_array_pages) orelse {
                serial.serialWrite("[XHCI] FAIL: Could not allocate scratchpad array\n");
                self.deinit();
                return false;
            };
            self.scratchpad_array_phys = sp_array_base;
            const sp_array: [*]u64 = @ptrFromInt(sp_array_base);

            var s: usize = 0;
            while (s < self.scratchpad_count) : (s += 1) {
                const sp_buf = dma.allocPage() orelse {
                    serial.serialWrite("[XHCI] FAIL: Could not allocate scratchpad buffer\n");
                    self.deinit();
                    return false;
                };
                self.scratchpad_pages[s] = sp_buf;
                sp_array[s] = @as(u64, sp_buf);
            }
            self.dcbaa[0] = @as(u64, self.scratchpad_array_phys);
        }

        writeMmio64(self.op_regs + 0x30, @as(u64, self.dcbaa_phys)); // DCBAAP

        // ─── Allocate Command Ring ──────────────────────────────────
        const cmd_page = dma.allocPage() orelse {
            serial.serialWrite("[XHCI] FAIL: Could not allocate command ring page\n");
            return false;
        };
        self.cmd_ring_phys = cmd_page;
        self.cmd_ring = @ptrCast(@alignCast(@as([*]XhciTrb, @ptrFromInt(cmd_page))));
        self.cmd_enqueue = 0;
        self.cmd_cycle = 1;

        // Last TRB is Link TRB pointing back to start with Toggle Cycle bit set
        self.cmd_ring[255] = XhciTrb{
            .parameter = @as(u64, self.cmd_ring_phys),
            .status = 0,
            .control = (TRB_TYPE_LINK << 10) | (1 << 1), // Type=Link, TC=1
        };

        // CRCR: RCS = 1.  CSZ (bits 63:32) is deliberately left at 0: the
        // driver only ever enqueues within the first entries of the page and
        // the link TRB at the end closes the ring, and QEMU - the only
        // implementation this driver is tested against - rejects a non-zero
        // CSZ whose ring does not match its own view. See TODO: a validated
        // CSZ + high-dword-first writeMmio64 pair is needed before turning it
        // on, together with a real-hardware test.
        writeMmio64(self.op_regs + 0x18, @as(u64, self.cmd_ring_phys) | 1);

        // ─── Allocate Event Ring ────────────────────────────────────
        const event_page = dma.allocPage() orelse {
            serial.serialWrite("[XHCI] FAIL: Could not allocate event ring page\n");
            return false;
        };
        self.event_ring_phys = event_page;
        self.event_ring = @ptrCast(@alignCast(@as([*]XhciTrb, @ptrFromInt(event_page))));
        self.event_dequeue = 0;
        self.event_cycle = 1;
        // An Event Ring segment has **no Link TRB**.  It is a plain array of
        // 256 TRBs (ERSTSZ = 1, segment size = 256 below): when the xHC
        // reaches the end it wraps to the start of the segment as described
        // by the ERST, not by following a Link TRB.  Linux says the same in
        // xhci_alloc_segments_for_ring() (`drivers/usb/host/xhci-mem.c`):
        // only the command/transfer rings convert their last TRB to a Link
        // TRB, the event ring is left alone.  `dma.allocPage()` already
        // zeroed the page, which is the initial cycle state the HC expects.
        //
        // This used to write a Link TRB at index 255 and wrap the software
        // dequeue at 255, so the event the HC legitimately wrote into slot
        // 255 was skipped and the cycle state flipped one TRB too early -
        // after which *every* following event was invisible.  That is a
        // silently dead interrupt endpoint.

        const erst_page = dma.allocPage() orelse return false;
        self.erst_phys = erst_page;
        self.erst = @ptrCast(@alignCast(@as([*]ErstEntry, @ptrFromInt(erst_page))));
        self.erst.* = ErstEntry{
            .ring_segment_base_address = @as(u64, self.event_ring_phys),
            .ring_segment_size = 256,
        };

        // Initialize Primary Interrupter (Interrupter 0 at rt_regs + 0x20)
        const intr0 = self.rt_regs + 0x20;
        writeMmio32(intr0 + 0x08, 1); // ERSTSZ = 1
        writeMmio64(intr0 + 0x10, @as(u64, self.erst_phys)); // ERSTBA
        writeMmio64(intr0 + 0x18, @as(u64, self.event_ring_phys) | (1 << 3)); // ERDP (EHB bit 3)
        writeMmio32(intr0 + 0x00, 2); // IMAN: Interrupt Enable = 1

        // ─── Start controller before touching PORTSC.PP ─────────────
        // Linux powers root ports only after the controller is running; some
        // xHCI implementations ignore a PP write while HCH is still asserted.
        serial.serialWrite("[XHCI] Starting controller (USBCMD Run/IE)...\n");
        usbcmd = readMmio32(self.op_regs + 0x00);
        writeMmio32(self.op_regs + 0x00, usbcmd | (1 << 0) | (1 << 2));
        spinDelayMs(5);

        var wait_run: u32 = 0;
        while (wait_run < 1000) : (wait_run += 1) {
            if ((readMmio32(self.op_regs + 0x04) & 1) == 0) break; // HCH == 0
            spinDelayMs(0);
        }
        if (wait_run >= 1000) {
            serial.serialWrite("[XHCI] WARN: Controller did not start (HCH still set) after 1s\n");
        } else {
            serial.serialWrite("[XHCI] Controller running\n");
        }

        // ─── Power on root hub ports and verify readback ────────────
        serial.serialWrite("[XHCI] Powering on ");
        serial.serialWriteDec(self.num_ports);
        serial.serialWrite(" root hub ports...\n");
        var p: u8 = 0;
        while (p < self.num_ports) : (p += 1) {
            const portsc_addr = self.op_regs + 0x400 + (@as(usize, p) * 0x10);
            const val = readMmio32(portsc_addr);
            // Neutralize RW1C/RW1S bits and assert Port Power (PP bit 9).
            writeMmio32(portsc_addr, xhciPortStateToNeutral(val) | (1 << 9));
            const powered = readMmio32(portsc_addr);
            if ((powered & (1 << 9)) == 0) {
                serial.serialWrite("[XHCI] Port ");
                serial.serialWriteDec(p + 1);
                serial.serialWrite(": VBUS power did not latch\n");
            }
        }
        spinDelayMs(20);

        // Scan ports and detect connections only after VBUS is enabled.
        self.checkPorts();

        serial.serialWrite("[XHCI] Init complete\n");
        return true;
    }

    pub fn deinit(self: *XhciController) void {
        if (self.op_regs != 0) {
            writeMmio32(self.op_regs + 0x00, 0); // Stop controller
        }
        if (self.dcbaa_phys != 0) {
            dma.freePage(self.dcbaa_phys);
            self.dcbaa_phys = 0;
        }
        if (self.cmd_ring_phys != 0) {
            dma.freePage(self.cmd_ring_phys);
            self.cmd_ring_phys = 0;
        }
        if (self.event_ring_phys != 0) {
            dma.freePage(self.event_ring_phys);
            self.event_ring_phys = 0;
        }
        if (self.erst_phys != 0) {
            dma.freePage(self.erst_phys);
            self.erst_phys = 0;
        }
        var s: usize = 0;
        while (s < self.scratchpad_count) : (s += 1) {
            if (self.scratchpad_pages[s] != 0) {
                dma.freePage(self.scratchpad_pages[s]);
            }
        }
        if (self.scratchpad_array_phys != 0) {
            dma.freePages(self.scratchpad_array_phys, self.scratchpad_array_pages);
            self.scratchpad_array_phys = 0;
            self.scratchpad_array_pages = 0;
        }
        self.scratchpad_count = 0;
        var sl: usize = 0;
        while (sl < self.slots.len) : (sl += 1) {
            if (self.slots[sl].active) {
                if (self.slots[sl].input_ctx_phys != 0) dma.freePage(self.slots[sl].input_ctx_phys);
                if (self.slots[sl].dev_ctx_phys != 0) dma.freePage(self.slots[sl].dev_ctx_phys);
                if (self.slots[sl].bulk_buf_phys != 0) dma.freePage(self.slots[sl].bulk_buf_phys);
                self.slots[sl] = .{};
            }
        }
        self.dma_pool.deinit();
    }

    pub inline fn xhciPortStateToNeutral(portsc: u32) u32 {
        const XHCI_PORT_RO: u32 = (1 << 0) | (1 << 3) | (0xF << 10) | (1 << 30);
        const XHCI_PORT_RWS: u32 = (0xF << 5) | (1 << 9) | (0x3 << 14) | (0x7 << 25);
        return (portsc & XHCI_PORT_RO) | (portsc & XHCI_PORT_RWS);
    }

    pub fn samplePort(self: *XhciController, p: u8) ?struct { connected: bool, changed: bool } {
        const reg = self.op_regs + 0x400 + (@as(usize, p) * 0x10);
        const status = readMmio32(reg);
        if (status == ~@as(u32, 0)) return null;
        const changed = (status & (1 << 17)) != 0;
        const changes = status & 0x00FE0000;
        if (changes != 0) writeMmio32(reg, (xhciPortStateToNeutral(status)) | changes);
        return .{ .connected = (status & 1) != 0, .changed = changed };
    }

    pub fn checkPorts(self: *XhciController) void {
        for (0..self.num_ports) |p| self.checkPort(@intCast(p));
    }

    pub fn checkPort(self: *XhciController, p: u8) void {
        const portsc_addr = self.op_regs + 0x400 + (@as(usize, p) * 0x10);
        var status = readMmio32(portsc_addr);

        serial.serialWrite("[XHCI] Port ");
        serial.serialWriteDec(p + 1);
        serial.serialWrite(" PORTSC=0x");
        serial.serialWriteHex(status);
        serial.serialWrite("\n");

        // Sanity: if MMIO read fails, skip this port
        if (status == 0xFFFFFFFF) {
            serial.serialWrite("[XHCI] Port ");
            serial.serialWriteDec(p + 1);
            serial.serialWrite(": MMIO read failed, skipping\n");
            self.ports[p] = .{
                .port = p + 1,
                .connected = false,
                .enabled = false,
                .powered = false,
                .speed = "Unknown",
                .device_desc = "MMIO error",
            };
            return;
        }

        if ((status & (1 << 9)) == 0) {
            writeMmio32(portsc_addr, xhciPortStateToNeutral(status) | (1 << 9));
            spinDelayMs(2);
            status = readMmio32(portsc_addr);
        }

        const connected = (status & 0x01) != 0;

        if (connected) {
            // If port is not enabled, perform reset (assert PR bit 4)
            if ((status & 0x02) == 0) {
                serial.serialWrite("[XHCI] Port ");
                serial.serialWriteDec(p + 1);
                serial.serialWrite(": Connected but not enabled, resetting...\n");

                // Assert Port Reset (PR bit 4) while preserving neutral state + Port Power (bit 9)
                const neutral = xhciPortStateToNeutral(status);
                writeMmio32(portsc_addr, neutral | (1 << 4) | (1 << 9));

                // Wait for Port Reset (PR bit 4) to deassert
                var reset_wait: u32 = 0;
                while (reset_wait < 100) : (reset_wait += 1) {
                    spinDelayMs(1);
                    status = readMmio32(portsc_addr);
                    if ((status & (1 << 4)) == 0) break;
                }

                // Clear Port Reset Change (PRC bit 21) safely WITHOUT setting bit 1 (PED is RW1CS)
                status = readMmio32(portsc_addr);
                if ((status & (1 << 21)) != 0) {
                    writeMmio32(portsc_addr, xhciPortStateToNeutral(status) | (1 << 21));
                }

                // Recovery delay after reset (USB TRSTRCY = 20ms)
                spinDelayMs(20);

                // Wait up to 100ms for Port Enabled (PED bit 1) to settle (critical for AMD xHCI!)
                var pe_wait: u32 = 0;
                while (pe_wait < 100) : (pe_wait += 1) {
                    status = readMmio32(portsc_addr);
                    if ((status & 0x02) != 0) break;
                    spinDelayMs(1);
                }

                // Clear any lingering change bits (CSC, PEC, PRC) safely
                const chg = status & 0x00FE0000;
                if (chg != 0) {
                    writeMmio32(portsc_addr, xhciPortStateToNeutral(status) | chg);
                }
                status = readMmio32(portsc_addr);
            }

            const enabled = (status & 0x02) != 0;
            const speed_code = (status >> 10) & 0x0F;
            const speed_str: []const u8 = switch (speed_code) {
                1 => "Full-Speed (12 Mbps)",
                2 => "Low-Speed (1.5 Mbps)",
                3 => "High-Speed (480 Mbps)",
                4 => "SuperSpeed (5 Gbps)",
                5 => "SuperSpeed+ (10 Gbps)",
                else => "SuperSpeed (5 Gbps)",
            };
            const desc_str: []const u8 = switch (speed_code) {
                4, 5 => "USB 3.0 SuperSpeed Device",
                3 => "USB 2.0 High-Speed Device",
                2 => "USB Low-Speed HID",
                else => "USB Generic Device",
            };

            serial.serialWrite("[XHCI] Port ");
            serial.serialWriteDec(p + 1);
            serial.serialWrite(": ");
            serial.serialWrite(if (enabled) "ENABLED, Speed=" else "DISABLED, Speed=");
            serial.serialWrite(speed_str);
            serial.serialWrite("\n");

            self.ports[p] = .{
                .port = p + 1,
                .connected = (status & 1) != 0,
                .enabled = enabled,
                .powered = (status & (1 << 9)) != 0,
                .speed = speed_str,
                .device_desc = desc_str,
            };
        } else {
            self.ports[p] = .{
                .port = p + 1,
                .connected = false,
                .enabled = false,
                .powered = (status & (1 << 9)) != 0,
                .speed = "SuperSpeed (5 Gbps)",
                .device_desc = "No device",
            };
        }
    }

    pub fn resetPort(self: *XhciController, port_idx: u8) bool {
        if (port_idx >= self.num_ports or port_idx >= 32) return false;
        const portsc_addr = self.op_regs + 0x400 + (@as(usize, port_idx) * 0x10);
        var status = readMmio32(portsc_addr);

        const neutral = xhciPortStateToNeutral(status);
        writeMmio32(portsc_addr, neutral | (1 << 4) | (1 << 9));

        var reset_wait: u32 = 0;
        while (reset_wait < 100) : (reset_wait += 1) {
            spinDelayMs(1);
            status = readMmio32(portsc_addr);
            if ((status & (1 << 4)) == 0) break;
        }

        status = readMmio32(portsc_addr);
        if ((status & (1 << 21)) != 0) {
            writeMmio32(portsc_addr, xhciPortStateToNeutral(status) | (1 << 21));
        }
        spinDelayMs(20);

        var pe_wait: u32 = 0;
        while (pe_wait < 100) : (pe_wait += 1) {
            status = readMmio32(portsc_addr);
            if ((status & 0x02) != 0) break;
            spinDelayMs(1);
        }

        const chg = status & 0x00FE0000;
        if (chg != 0) {
            writeMmio32(portsc_addr, xhciPortStateToNeutral(status) | chg);
        }
        status = readMmio32(portsc_addr);
        return (status & 0x02) != 0;
    }

    pub fn ringDoorbell(self: *XhciController, target_slot: u8, target_endpoint: u8) void {
        const db_addr = self.db_regs + (@as(usize, target_slot) * 4);
        writeMmio32(db_addr, @as(u32, target_endpoint));
        // Doorbells are posted MMIO writes.  A readback forces the preceding
        // TRB/context writes to be visible before the controller consumes the
        // ring, which real AMD/ASMedia controllers require.
        _ = readMmio32(db_addr);
    }

    fn advanceEvent(self: *XhciController) void {
        // All 256 slots of the segment carry events: the Event Ring has no
        // Link TRB, so the wrap is at the segment size from the ERST, not one
        // before it.  Wrapping at 255 skipped the event in the last slot and
        // toggled the cycle state a TRB early.
        self.event_dequeue += 1;
        if (self.event_dequeue >= 256) {
            self.event_dequeue = 0;
            self.event_cycle ^= 1;
        }
        const erdp_val = @as(u64, self.event_ring_phys + self.event_dequeue * @sizeOf(XhciTrb)) | (1 << 3);
        writeMmio64(self.rt_regs + 0x38, erdp_val);
    }

    pub fn sendCommandRaw(self: *XhciController, param: u64, status: u32, ctrl: u32, out_slot_id: ?*u8) bool {
        const idx = self.cmd_enqueue;
        self.cmd_ring[idx] = XhciTrb{
            .parameter = param,
            .status = status,
            .control = ctrl,
        };

        self.cmd_enqueue += 1;
        if (self.cmd_enqueue == 255) {
            self.cmd_ring[255].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, self.cmd_cycle);
            self.cmd_enqueue = 0;
            self.cmd_cycle ^= 1;
        }

        self.ringDoorbell(0, 0);

        const start_tick = timer.ticks;
        var loop_spins: usize = 0;
        while ((timer.ticks > 0 and timer.ticks - start_tick < 50) or (timer.ticks == 0 and loop_spins < 2_000_000)) : (loop_spins += 1) {
            const ev_trb = &self.event_ring[self.event_dequeue];
            const ev_ctrl = readTrbControl(ev_trb);
            const ev_cycle: u1 = @intCast(ev_ctrl & 1);

            if (ev_cycle == self.event_cycle) {
                const event = snapshotTrb(ev_trb);
                const ev_type = (event.control >> 10) & 0x3F;
                const comp_code = (event.status >> 24) & 0xFF;
                const slot_id: u8 = @intCast((event.control >> 24) & 0xFF);

                self.advanceEvent();

                if (ev_type == TRB_TYPE_COMMAND_COMPLETION) {
                    if (out_slot_id) |s| {
                        s.* = slot_id;
                    }
                    if (comp_code != 1) {
                        serial.serialWrite("[XHCI] Command completed with code: ");
                        serial.serialWriteDec(comp_code);
                        serial.serialWrite("\n");
                    }
                    return comp_code == 1; // 1 = Success
                }
                if (ev_type == TRB_TYPE_TRANSFER_EVENT) {
                    self.queuePendingEvent(event);
                }
            }
            asm volatile ("pause" ::: .{ .memory = true });
        }

        serial.serialWrite("[XHCI] Command timed out after 500ms\n");
        return false;
    }

    pub fn sendCommand(self: *XhciController, param: u64, status: u32, trb_type: u32) bool {
        const ctrl = (trb_type << 10) | @as(u32, self.cmd_cycle);
        return self.sendCommandRaw(param, status, ctrl, null);
    }

    pub fn enableSlot(self: *XhciController) ?u8 {
        var slot_id: u8 = 0;
        const ctrl = (TRB_TYPE_ENABLE_SLOT << 10) | @as(u32, self.cmd_cycle);
        if (!self.sendCommandRaw(0, 0, ctrl, &slot_id)) {
            return null;
        }
        if (slot_id == 0 or slot_id > self.max_slots) return null;
        if (slot_id > self.slots.len or slot_id >= self.dcbaa.len) {
            serial.serialWrite("[XHCI] Refusing out-of-range slot ID ");
            serial.serialWriteDec(slot_id);
            serial.serialWrite("\n");
            return null;
        }
        return slot_id;
    }

    pub fn disableSlot(self: *XhciController, slot_id: u8) void {
        _ = self.releaseSlot(slot_id);
    }

    pub fn releaseSlot(self: *XhciController, slot_id: u8) bool {
        const ctrl = (TRB_TYPE_DISABLE_SLOT << 10) | (@as(u32, slot_id) << 24) | @as(u32, self.cmd_cycle);
        if (!self.sendCommandRaw(0, 0, ctrl, null)) return false;

        // Earlier transfer events may have been queued while waiting for
        // Disable Slot. They must never reach the next owner of this slot ID.
        const pending = self.pending_event_count;
        for (0..pending) |_| {
            const event = self.popPendingEvent() orelse break;
            const event_type = (event.control >> 10) & 0x3F;
            if (event_type != TRB_TYPE_TRANSFER_EVENT or event.control >> 24 != slot_id)
                self.queuePendingEvent(event);
        }

        self.dcbaa[slot_id] = 0;
        self.diag_logged[slot_id] = 0;
        for (&self.slots) |*slot| {
            if (!slot.active or slot.slot_id != slot_id) continue;
            dma.freePage(slot.input_ctx_phys);
            dma.freePage(slot.dev_ctx_phys);
            dma.freePage(slot.bulk_buf_phys);
            slot.* = .{};
            break;
        }
        return true;
    }

    pub fn allocSlot(self: *XhciController, slot_id: u8, port_idx: u8, speed_code: u8) ?usize {
        var s_idx: usize = 0;
        while (s_idx < self.slots.len) : (s_idx += 1) {
            if (!self.slots[s_idx].active) {
                var slot = &self.slots[s_idx];
                const page1 = dma.allocPage() orelse return null;
                const page2 = dma.allocPage() orelse {
                    dma.freePage(page1);
                    return null;
                };
                const page3 = dma.allocPage() orelse {
                    dma.freePage(page2);
                    dma.freePage(page1);
                    return null;
                };

                const p1_bytes: [*]u8 = @ptrFromInt(page1);
                const p2_bytes: [*]u8 = @ptrFromInt(page2);
                const p3_bytes: [*]u8 = @ptrFromInt(page3);
                @memset(p1_bytes[0..dma.PAGE_SIZE], 0);
                @memset(p2_bytes[0..dma.PAGE_SIZE], 0);
                @memset(p3_bytes[0..dma.PAGE_SIZE], 0);

                slot.active = true;
                slot.slot_id = slot_id;
                slot.port_idx = port_idx;
                slot.speed_code = speed_code;
                slot.input_ctx_phys = page1;
                slot.dev_ctx_phys = page2;
                slot.bulk_buf_phys = page3;
                slot.bulk_buf = @ptrCast(@alignCast(p3_bytes));

                slot.ep0_ring_phys = page1 + 2176;
                slot.ep0_ring = @ptrCast(@alignCast(p1_bytes + 2176));
                slot.ep0_ring[15] = XhciTrb{
                    .parameter = @as(u64, slot.ep0_ring_phys),
                    .status = 0,
                    .control = (TRB_TYPE_LINK << 10) | (1 << 1),
                };
                slot.ep0_enqueue = 0;
                slot.ep0_cycle = 1;

                slot.intr_ring_phys = page1 + 2432;
                slot.intr_ring = @ptrCast(@alignCast(p1_bytes + 2432));
                slot.intr_ring[15] = XhciTrb{
                    .parameter = @as(u64, slot.intr_ring_phys),
                    .status = 0,
                    .control = (TRB_TYPE_LINK << 10) | (1 << 1),
                };
                slot.intr_enqueue = 0;
                slot.intr_cycle = 1;
                slot.intr_dci = 0;

                slot.ctrl_buf_phys = page1 + 2688;
                slot.ctrl_buf = @ptrCast(@alignCast(p1_bytes + 2688));

                slot.intr2_ring_phys = page1 + 3200;
                slot.intr2_ring = @ptrCast(@alignCast(p1_bytes + 3200));
                slot.intr2_ring[15] = XhciTrb{
                    .parameter = @as(u64, slot.intr2_ring_phys),
                    .status = 0,
                    .control = (TRB_TYPE_LINK << 10) | (1 << 1),
                };
                slot.intr2_enqueue = 0;
                slot.intr2_cycle = 1;
                slot.intr2_dci = 0;

                slot.bulk_in_ring_phys = page1 + 3456;
                slot.bulk_in_ring = @ptrCast(@alignCast(p1_bytes + 3456));
                slot.bulk_in_ring[15] = XhciTrb{
                    .parameter = @as(u64, slot.bulk_in_ring_phys),
                    .status = 0,
                    .control = (TRB_TYPE_LINK << 10) | (1 << 1),
                };
                slot.bulk_in_enqueue = 0;
                slot.bulk_in_cycle = 1;
                slot.bulk_in_dci = 0;

                slot.bulk_out_ring_phys = page1 + 3712;
                slot.bulk_out_ring = @ptrCast(@alignCast(p1_bytes + 3712));
                slot.bulk_out_ring[15] = XhciTrb{
                    .parameter = @as(u64, slot.bulk_out_ring_phys),
                    .status = 0,
                    .control = (TRB_TYPE_LINK << 10) | (1 << 1),
                };
                slot.bulk_out_enqueue = 0;
                slot.bulk_out_cycle = 1;
                slot.bulk_out_dci = 0;

                return s_idx;
            }
        }
        return null;
    }

    pub fn addressDevice(self: *XhciController, slot_idx: usize, port_idx: u8, speed_code: u8, max_packet0: ?u8) bool {
        return self.addressDeviceWithRoute(
            slot_idx,
            port_idx,
            speed_code,
            @as(u8, port_idx + 1),
            0,
            0,
            0,
            false,
            false,
            max_packet0,
        );
    }

    pub fn addressDeviceWithRoute(
        self: *XhciController,
        slot_idx: usize,
        port_idx: u8,
        speed_code: u8,
        root_port: u8,
        route_string: u32,
        parent_slot_id: u8,
        parent_port: u8,
        parent_is_hs_hub: bool,
        parent_multi_tt: bool,
        max_packet0: ?u8,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        const slot = &self.slots[slot_idx];
        slot.port_idx = port_idx;
        slot.root_port = root_port;
        slot.route_string = route_string & 0xFFFFF;
        slot.parent_slot_id = parent_slot_id;
        slot.parent_port = parent_port;
        const ctx_size: usize = if (self.csz_64) 64 else 32;

        self.setInputContextFlags(slot, (1 << 0) | (1 << 1)); // A0 + A1

        const slot_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        // The speed goes into the slot context in the port status register's
        // own encoding: Linux's xhci.h defines the slot context's speed as
        // "values defined by PORTSC Device Speed field" (1 = full speed,
        // 2 = low speed, 3 = high speed, ...), so no conversion is involved.
        var slot_info = (@as(u32, speed_code) << 20) |
            (slot.route_string & 0xFFFFF) | (1 << 27);
        if (parent_is_hs_hub and parent_multi_tt) slot_info |= 1 << 25; // DEV_MTT
        slot_ctx[0] = slot_info;
        slot_ctx[1] = @as(u32, slot.root_port & 0xFF) << 16;
        slot_ctx[2] = if (parent_is_hs_hub and (speed_code == 1 or speed_code == 2))
            (@as(u32, parent_slot_id) | (@as(u32, parent_port & 0xFF) << 8))
        else
            0;
        slot_ctx[3] = 0;

        const ep0_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + 2 * ctx_size));
        const max_p0: u32 = if (max_packet0) |mp| @as(u32, mp) else switch (speed_code) {
            4, 5 => 512,
            3 => 64,
            1 => 64,
            2 => 8,
            else => 8,
        };
        ep0_ctx[0] = 0;
        // EP0 is a control endpoint (type 4); CErr is three errors.
        ep0_ctx[1] = (4 << 3) | (3 << 1) | (max_p0 << 16);
        ep0_ctx[2] = @as(u32, @intCast(slot.ep0_ring_phys & 0xFFFFFFFF)) | 1;
        ep0_ctx[3] = @as(u32, @intCast(slot.ep0_ring_phys >> 32));
        ep0_ctx[4] = 8;

        self.dcbaa[slot.slot_id] = @as(u64, slot.dev_ctx_phys);

        const cmd_ctrl = (TRB_TYPE_ADDRESS_DEVICE << 10) | (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        return self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
    }

    /// Mark a slot as a hub, the way Linux's `xhci_update_hub_device()`
    /// (`drivers/usb/host/xhci.c`) does after the hub descriptor is read.
    ///
    /// This has to be a **Configure Endpoint** command (Evaluate Context
    /// before xHCI 1.0): Evaluate Context cannot make the controller treat
    /// the slot as a hub, so the Address Device command for a device plugged
    /// into one of its ports is rejected with a Parameter Error.  QEMU keeps
    /// the context as it is told and never checks, which is why the emulator
    /// always enumerated hub children and real hardware did not.
    ///
    /// The slot context also carries the hub's TT think time - Linux's
    /// xhci_update_hub_device() puts it there from the hub descriptor's
    /// wHubCharacteristics - and the TT think time is what the controller
    /// uses to schedule the split transactions for the full- and low-speed
    /// devices below the hub.
    pub fn markHub(
        self: *XhciController,
        slot_idx: usize,
        max_ports: u8,
        multi_tt: bool,
        tt_think_time: u8,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        const slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        self.copySlotContextToInput(slot);
        self.setInputContextFlags(slot, 1 << 0); // A0: the slot context only
        const slot_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        slot_ctx[0] |= 1 << 26; // Hub
        if (multi_tt) {
            slot_ctx[0] |= 1 << 25; // DEV_MTT
        } else {
            slot_ctx[0] &= ~(@as(u32, 1) << 25);
        }
        slot_ctx[1] = (slot_ctx[1] & 0x00FFFFFF) | (@as(u32, max_ports) << 24);
        // TT think time: only a high-speed hub has one (xHCI 1.0, 6.2.2.1);
        // the encoding is the hub descriptor's own (0 = 8 FS bit times).
        const ttt: u32 = if (slot.speed_code == 3)
            (@as(u32, tt_think_time & 0x3) << 16)
        else
            0;
        slot_ctx[2] = (slot_ctx[2] & ~(@as(u32, 0x3) << 16)) | ttt;
        // Linux zeroes the device state too: the input context carries no
        // address, that field is the output context's.
        slot_ctx[3] = 0;

        // Linux draws the line at 0.95, not 1.0: the early 0.96 controllers
        // (the NEC uPD720200, for one) already implement Configure Endpoint,
        // and only 0.95 needs Evaluate Context.  See the `hci_version > 0x95`
        // test in xhci_update_hub_device().
        const cmd_type: u32 = if (self.hci_version > 0x0095)
            TRB_TYPE_CONFIG_ENDPOINT
        else
            TRB_TYPE_EVAL_CONTEXT;
        const cmd_ctrl = (cmd_type << 10) |
            (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        return self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
    }

    pub fn assignedAddress(self: *XhciController, slot_idx: usize) ?u8 {
        if (slot_idx >= self.slots.len) return null;
        const slot = &self.slots[slot_idx];
        if (!slot.active or slot.dev_ctx_phys == 0) return null;
        // An Output Device Context starts directly with the Slot Context;
        // unlike an Input Device Context it has no Output Control Context.
        const output_slot = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys));
        const address: u8 = @intCast(output_slot[3] & 0xFF);
        return if (address == 0) null else address;
    }

    pub fn logEndpointContext(self: *XhciController, slot_idx: usize, dci: u8) void {
        if (slot_idx >= self.slots.len) return;
        const slot = &self.slots[slot_idx];
        if (!slot.active or slot.dev_ctx_phys == 0) return;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const output_slot = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys));
        // Output Device Context has no leading Output Control Context, so
        // DCI N is at context offset N (the Input Context needs the extra
        // control/slot offset instead).
        const output_ep = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys + @as(usize, dci) * ctx_size));
        const ep_state = output_ep[0] & 0x7;
        const ep_interval = (output_ep[0] >> 16) & 0xFF;
        const ep_type = (output_ep[1] >> 3) & 0x7;
        const max_packet = (output_ep[1] >> 16) & 0xFFFF;
        const deq = @as(u64, output_ep[2]) | (@as(u64, output_ep[3]) << 32);
        const entries = (output_slot[0] >> 27) & 0x1F;

        serial.serialWrite("[XHCI] Output EP slot=");
        serial.serialWriteDec(slot.slot_id);
        serial.serialWrite(" dci=");
        serial.serialWriteDec(dci);
        serial.serialWrite(" state=");
        serial.serialWriteDec(ep_state);
        serial.serialWrite(" type=");
        serial.serialWriteDec(ep_type);
        serial.serialWrite(" mps=");
        serial.serialWriteDec(max_packet);
        serial.serialWrite(" interval=");
        serial.serialWriteDec(ep_interval);
        serial.serialWrite(" entries=");
        serial.serialWriteDec(entries);
        serial.serialWrite(" deq=0x");
        serial.serialWriteHex(deq);
        serial.serialWrite("\n");
    }

    /// Read the output context's dequeue pointer for one endpoint, the same
    /// value `logEndpointContext` prints.
    fn outputEpDeq(self: *const XhciController, slot: *const XhciSlot, dci: u8) u64 {
        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const output_ep = @as([*]const u32, @ptrFromInt(slot.dev_ctx_phys + @as(usize, dci) * ctx_size));
        return @as(u64, output_ep[2]) | (@as(u64, output_ep[3]) << 32);
    }

    pub fn updateEp0MaxPacket(self: *XhciController, slot_idx: usize, max_packet: u8) bool {
        if (slot_idx >= self.slots.len or max_packet == 0) return false;
        const slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const mps: u32 = @min(@max(max_packet, 8), 512);
        const output_ep0 = @as([*]u32, @ptrFromInt(slot.dev_ctx_phys + ctx_size));
        const current_mps = (output_ep0[1] >> 16) & 0xFFFF;
        if (current_mps == mps) return true;

        // Evaluate only EP0 (A1).  Reuse the xHC-owned output contexts so
        // the current slot state, address, and EP0 dequeue pointer survive
        // the context update.
        self.copySlotContextToInput(slot);
        self.copyEndpointContextToInput(slot, 1);
        self.setInputContextFlags(slot, 1 << 1);
        const ep0_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + 2 * ctx_size));
        ep0_ctx[0] &= ~@as(u32, 0x7);
        ep0_ctx[1] = (ep0_ctx[1] & ~@as(u32, 0xFFFF0000)) | (mps << 16);

        const cmd_ctrl = (TRB_TYPE_EVAL_CONTEXT << 10) |
            (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        return self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
    }

    pub fn controlTransfer(
        self: *XhciController,
        slot_idx: usize,
        max_p0: u16,
        setup: *const UsbSetupPacket,
        data_out: ?[]const u8,
        data_in: ?[]u8,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        const slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        // EP0's Max Packet Size decides how the controller splits a control
        // data stage into packets, and `addressDeviceWithRoute()` can only
        // guess it from the speed (full speed -> 64).  That guess is wrong
        // for the many cheap devices whose bMaxPacketSize0 is 8 or 16: the
        // controller then waits for a single 64 byte packet, the device
        // answers with an 8 byte one, the controller retires the transfer as
        // a Short Packet after the first chunk and the rest of the
        // descriptor is never requested.  `enumerateDevice()` reads the real
        // value from the first eight descriptor bytes and passes it to every
        // transfer, so programme EP0 with it before the data stage runs.
        // `updateEp0MaxPacket()` compares against the xHC's own context and
        // does nothing when the value already matches.
        if (slot.speed_code == 1 and max_p0 != 0) {
            const mps: u8 = @intCast(@min(max_p0, 64));
            _ = self.updateEp0MaxPacket(slot_idx, mps);
        }

        const requested_len: usize = @intCast(setup.wLength);
        const supplied_len: usize = if (data_in) |d| d.len else if (data_out) |d| d.len else 0;
        if (requested_len > 0 and supplied_len == 0) return false;
        const data_len = @min(@min(requested_len, slot.ctrl_buf.len), supplied_len);
        var wire_setup = setup.*;
        wire_setup.wLength = @intCast(data_len);
        @memset(slot.ctrl_buf[0..], 0);

        const is_in = (wire_setup.bmRequestType & 0x80) != 0;
        const trt: u32 = if (data_len == 0) 0 else if (is_in) 3 else 2;
        const setup_param: u64 = @as(u64, wire_setup.bmRequestType) |
            (@as(u64, wire_setup.bRequest) << 8) |
            (@as(u64, wire_setup.wValue) << 16) |
            (@as(u64, wire_setup.wIndex) << 32) |
            (@as(u64, wire_setup.wLength) << 48);

        const setup_idx = slot.ep0_enqueue;
        slot.ep0_ring[setup_idx] = XhciTrb{
            .parameter = setup_param,
            .status = self.encodeTrbLength(8),
            .control = (TRB_TYPE_SETUP_STAGE << 10) | (1 << 6) | (trt << 16) | @as(u32, slot.ep0_cycle),
        };
        slot.ep0_enqueue += 1;
        if (slot.ep0_enqueue == 15) {
            slot.ep0_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, slot.ep0_cycle);
            slot.ep0_enqueue = 0;
            slot.ep0_cycle ^= 1;
        }

        if (data_len > 0) {
            if (!is_in and data_out != null) {
                @memcpy(slot.ctrl_buf[0..data_len], data_out.?[0..data_len]);
            }

            const data_idx = slot.ep0_enqueue;
            slot.ep0_ring[data_idx] = XhciTrb{
                .parameter = @as(u64, slot.ctrl_buf_phys),
                .status = self.encodeTrbLength(@as(u32, data_len)),
                .control = (TRB_TYPE_DATA_STAGE << 10) | (if (is_in) @as(u32, 1 << 16) else 0) | @as(u32, slot.ep0_cycle),
            };
            slot.ep0_enqueue += 1;
            if (slot.ep0_enqueue == 15) {
                slot.ep0_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, slot.ep0_cycle);
                slot.ep0_enqueue = 0;
                slot.ep0_cycle ^= 1;
            }
        }

        const status_dir: u32 = if (data_len == 0 or !is_in) 1 else 0;
        const status_idx = slot.ep0_enqueue;
        slot.ep0_ring[status_idx] = XhciTrb{
            .parameter = 0,
            .status = 0,
            .control = (TRB_TYPE_STATUS_STAGE << 10) | (status_dir << 16) | (1 << 5) | @as(u32, slot.ep0_cycle),
        };
        slot.ep0_enqueue += 1;
        if (slot.ep0_enqueue == 15) {
            slot.ep0_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, slot.ep0_cycle);
            slot.ep0_enqueue = 0;
            slot.ep0_cycle ^= 1;
        }

        self.ringDoorbell(slot.slot_id, 1);

        const start_tick = timer.ticks;
        var loop_spins: usize = 0;
        var pending_event = self.takePendingTransfer(slot.slot_id, 1);
        while ((timer.ticks > 0 and timer.ticks - start_tick < 50) or (timer.ticks == 0 and loop_spins < 2_000_000)) : (loop_spins += 1) {
            var event: XhciTrb = undefined;
            if (pending_event) |queued_event| {
                event = queued_event;
                pending_event = null;
            } else {
                const ev_trb = &self.event_ring[self.event_dequeue];
                const ev_ctrl = readTrbControl(ev_trb);
                const ev_cycle: u1 = @intCast(ev_ctrl & 1);
                if (ev_cycle != self.event_cycle) {
                    asm volatile ("pause" ::: .{ .memory = true });
                    continue;
                }

                event = snapshotTrb(ev_trb);
                const ev_type = (event.control >> 10) & 0x3F;
                const ev_slot: u8 = @intCast((event.control >> 24) & 0xFF);
                const ev_dci: u8 = @intCast((event.control >> 16) & 0x1F);
                self.advanceEvent();
                if (ev_type != TRB_TYPE_TRANSFER_EVENT or ev_slot != slot.slot_id or ev_dci != 1) {
                    if (ev_type == TRB_TYPE_TRANSFER_EVENT) self.queuePendingEvent(event);
                    asm volatile ("pause" ::: .{ .memory = true });
                    continue;
                }
            }

            const comp_code = (event.status >> 24) & 0xFF;
            if (comp_code == 1 or comp_code == 13) {
                if (is_in and data_in != null) {
                    const copy_len = @min(data_len, data_in.?.len);
                    @memcpy(data_in.?[0..copy_len], slot.ctrl_buf[0..copy_len]);
                }
                return true;
            }
            serial.serialWrite("[XHCI] Transfer failed with completion code: ");
            serial.serialWriteDec(comp_code);
            serial.serialWrite("\n");
            return false;
        }
        serial.serialWrite("[XHCI] Control transfer timed out after 500ms\n");
        return false;
    }

    pub fn configureInterruptEndpoint(
        self: *XhciController,
        slot_idx: usize,
        ep_num: u8,
        max_packet: u16,
        interval: u8,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        var slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const dci: u8 = ep_num * 2 + 1;

        const use_second = (slot.intr_dci != 0 and slot.intr_dci != dci);
        const ring_phys = if (use_second) slot.intr2_ring_phys else slot.intr_ring_phys;

        const add_mask: u32 = (1 << 0) | (@as(u32, 1) << @as(u5, @intCast(dci)));
        self.copySlotContextToInput(slot);
        self.copyEndpointContextToInput(slot, dci);
        self.setInputContextFlags(slot, add_mask);

        const slot_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        const curr_entries = (slot_ctx[0] >> 27) & 0x1F;
        const max_entries = @max(curr_entries, dci);
        slot_ctx[0] = (slot_ctx[0] & ~@as(u32, 0x1F << 27)) | (@as(u32, max_entries) << 27);

        const ep_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + (@as(usize, dci) + 1) * ctx_size));

        // The Interval field is an exponent, and the two encodings are not
        // the same.  A high-speed interrupt endpoint's bInterval is already
        // 2^(bInterval-1) microframes, so the exponent is bInterval - 1
        // (Linux: xhci_parse_exponent_interval in xhci-mem.c).  A full- and
        // low-speed bInterval is a number of *milliseconds* (frames), which
        // becomes log2(bInterval * 8) microframes, clamped to 3..10 (Linux:
        // xhci_parse_frame_interval).  Adding three for both - which is what
        // this used to do - turns a full-speed keyboard's bInterval=10 into
        // 2^(4+3) * 125us = 16 ms instead of 2^6 * 125us = 8 ms, and a
        // low-speed device's bInterval is clamped differently again.  A key
        // that is pressed and released between two polls is reported as
        // never having been down, so the keyboard looks dead while it
        // enumerates perfectly.  QEMU's usb-kbd delivers the pending report
        // on the next IN token whatever the interval says, which is why the
        // emulator never showed this.
        const interval_val: u32 = if (slot.speed_code >= 3)
            @min(if (interval > 0) @as(u32, interval) - 1 else 0, 15)
        else blk: {
            const uframes: u32 = @as(u32, interval) * 8;
            var exp: u32 = 0;
            while (exp < 10 and (@as(u32, 1) << @as(u5, @intCast(exp + 1))) <= uframes) : (exp += 1) {}
            break :blk @min(@max(exp, 3), 10);
        };

        const max_p: u32 = @min(@max(max_packet, 8), 64);
        // Endpoint Context dword 0: Endpoint State (2:0, output only),
        // Mult (9:8), Max Primary Streams (14:10), LSA (15), Interval
        // (23:16), Max ESIT Payload Hi (31:24, only with LEC).  Linux's
        // xhci.h spells the interval out as
        // `EP_INTERVAL(p) (((p) & 0xff) << 16)`, and `xhci_endpoint_init()`
        // writes it with a zero Mult and Max Burst Size.
        ep_ctx[0] = interval_val << 16;
        // Interrupt IN is endpoint type 7 in the xHCI context encoding.
        ep_ctx[1] = (7 << 3) | (3 << 1) | (max_p << 16);
        ep_ctx[2] = @as(u32, @intCast(ring_phys & 0xFFFFFFFF)) | 1;
        ep_ctx[3] = @as(u32, @intCast(ring_phys >> 32));
        // Dword 4: Low 16 bits = Average TRB Length, High 16 bits = Max ESIT Payload (mandatory on bare-metal xHCI!)
        ep_ctx[4] = (max_p << 16) | max_p;

        const cmd_ctrl = (TRB_TYPE_CONFIG_ENDPOINT << 10) | (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        const ok = self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
        if (ok) {
            // Configure Endpoint programs the hardware dequeue pointer back
            // to TRB 0 with DCS=1.  Reset the matching software ring state or
            // a recovery will enqueue at a stale index/cycle forever.
            if (use_second) {
                slot.intr2_dci = dci;
                slot.intr2_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1);
                slot.intr2_enqueue = 0;
                slot.intr2_cycle = 1;
            } else {
                slot.intr_dci = dci;
                slot.intr_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1);
                slot.intr_enqueue = 0;
                slot.intr_cycle = 1;
            }
        }
        if (!ok) {
            serial.serialWrite("[XHCI] Configure Endpoint failed for DCI=");
            serial.serialWriteDec(dci);
            serial.serialWrite("\n");
        }
        return ok;
    }

    pub fn configureBulkEndpoint(
        self: *XhciController,
        slot_idx: usize,
        ep_num: u8,
        is_in: bool,
        max_packet: u16,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        var slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const dci: u8 = ep_num * 2 + @as(u8, if (is_in) 1 else 0);
        const ring_phys = if (is_in) slot.bulk_in_ring_phys else slot.bulk_out_ring_phys;
        if (ring_phys == 0) return false;

        const add_mask: u32 = 1 | (@as(u32, 1) << @as(u5, @intCast(dci)));
        self.copySlotContextToInput(slot);
        self.copyEndpointContextToInput(slot, dci);
        self.setInputContextFlags(slot, add_mask);

        const slot_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        const entries = @max((slot_ctx[0] >> 27) & 0x1F, dci);
        slot_ctx[0] = (slot_ctx[0] & ~@as(u32, 0x1F << 27)) | (entries << 27);

        const ep_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + (@as(usize, dci) + 1) * ctx_size));
        const max_p: u32 = @min(@max(max_packet, 8), 1024);
        const endpoint_type: u32 = if (is_in) 6 else 2; // bulk IN / bulk OUT
        ep_ctx[0] = 0;
        ep_ctx[1] = (endpoint_type << 3) | (3 << 1) | (max_p << 16);
        ep_ctx[2] = @as(u32, @intCast(ring_phys & 0xFFFFFFFF)) | 1;
        ep_ctx[3] = @as(u32, @intCast(ring_phys >> 32));
        ep_ctx[4] = max_p;

        const cmd_ctrl = (TRB_TYPE_CONFIG_ENDPOINT << 10) |
            (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        const ok = self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
        if (!ok) {
            if (is_in) {
                slot.bulk_in_dci = 0;
                slot.bulk_in_max_packet = 0;
            } else {
                slot.bulk_out_dci = 0;
                slot.bulk_out_max_packet = 0;
            }
            serial.serialWrite("[XHCI] Configure bulk endpoint failed for DCI=");
            serial.serialWriteDec(dci);
            serial.serialWrite("\n");
            return false;
        }

        if (is_in) {
            slot.bulk_in_dci = dci;
            slot.bulk_in_max_packet = @intCast(max_p);
            slot.bulk_in_enqueue = 0;
            slot.bulk_in_cycle = 1;
        } else {
            slot.bulk_out_dci = dci;
            slot.bulk_out_max_packet = @intCast(max_p);
            slot.bulk_out_enqueue = 0;
            slot.bulk_out_cycle = 1;
        }
        return true;
    }

    pub fn configureBulkEndpoints(
        self: *XhciController,
        slot_idx: usize,
        ep_in_num: u8,
        max_in_packet: u16,
        ep_out_num: u8,
        max_out_packet: u16,
    ) bool {
        if (slot_idx >= self.slots.len) return false;
        var slot = &self.slots[slot_idx];
        if (!slot.active) return false;

        const ctx_size: usize = if (self.csz_64) 64 else 32;
        const dci_in: u8 = ep_in_num * 2 + 1;
        const dci_out: u8 = ep_out_num * 2;
        const add_mask: u32 = 1 | (@as(u32, 1) << @as(u5, @intCast(dci_in))) |
            (@as(u32, 1) << @as(u5, @intCast(dci_out)));
        self.copySlotContextToInput(slot);
        self.copyEndpointContextToInput(slot, dci_in);
        self.copyEndpointContextToInput(slot, dci_out);
        self.setInputContextFlags(slot, add_mask);

        const slot_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + ctx_size));
        const current_entries = (slot_ctx[0] >> 27) & 0x1F;
        const entries = @max(current_entries, @as(u32, @max(dci_in, dci_out)));
        slot_ctx[0] = (slot_ctx[0] & ~@as(u32, 0x1F << 27)) | (entries << 27);

        const ep_in_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + (@as(usize, dci_in) + 1) * ctx_size));
        const ep_out_ctx = @as([*]u32, @ptrFromInt(slot.input_ctx_phys + (@as(usize, dci_out) + 1) * ctx_size));
        const max_in: u32 = @min(@max(max_in_packet, 8), 1024);
        const max_out: u32 = @min(@max(max_out_packet, 8), 1024);
        ep_in_ctx[0] = 0;
        ep_in_ctx[1] = (6 << 3) | (3 << 1) | (max_in << 16);
        ep_in_ctx[2] = @as(u32, @intCast(slot.bulk_in_ring_phys & 0xFFFFFFFF)) | 1;
        ep_in_ctx[3] = @as(u32, @intCast(slot.bulk_in_ring_phys >> 32));
        ep_in_ctx[4] = max_in;
        ep_out_ctx[0] = 0;
        ep_out_ctx[1] = (2 << 3) | (3 << 1) | (max_out << 16);
        ep_out_ctx[2] = @as(u32, @intCast(slot.bulk_out_ring_phys & 0xFFFFFFFF)) | 1;
        ep_out_ctx[3] = @as(u32, @intCast(slot.bulk_out_ring_phys >> 32));
        ep_out_ctx[4] = max_out;

        const cmd_ctrl = (TRB_TYPE_CONFIG_ENDPOINT << 10) |
            (@as(u32, slot.slot_id) << 24) | @as(u32, self.cmd_cycle);
        const ok = self.sendCommandRaw(@as(u64, slot.input_ctx_phys), 0, cmd_ctrl, null);
        if (!ok) {
            // Do not expose an endpoint to bulkTransfer until the xHC has
            // accepted its context.
            slot.bulk_in_dci = 0;
            slot.bulk_out_dci = 0;
            slot.bulk_in_max_packet = 0;
            slot.bulk_out_max_packet = 0;
            serial.serialWrite("[XHCI] Configure bulk endpoints failed\n");
            return false;
        }

        slot.bulk_in_dci = dci_in;
        slot.bulk_out_dci = dci_out;
        slot.bulk_in_max_packet = @intCast(max_in);
        slot.bulk_out_max_packet = @intCast(max_out);
        slot.bulk_in_enqueue = 0;
        slot.bulk_out_enqueue = 0;
        slot.bulk_in_cycle = 1;
        slot.bulk_out_cycle = 1;
        return true;
    }

    pub fn resetEndpoint(self: *XhciController, slot_idx: usize, dci: u8) bool {
        // DCI is 6 bits (bits 23:16 of a Transfer Event). The old limit of 31
        // silently masked the two limits against each other.
        if (slot_idx >= self.slots.len or dci == 0 or dci > 63) return false;
        const slot = &self.slots[slot_idx];
        if (!slot.active) return false;
        const cmd_ctrl = (TRB_TYPE_RESET_ENDPOINT << 10) |
            (@as(u32, slot.slot_id) << 24) | (@as(u32, dci) << 16) | @as(u32, self.cmd_cycle);
        return self.sendCommandRaw(0, 0, cmd_ctrl, null);
    }

    pub fn recoverInterruptEndpoint(
        self: *XhciController,
        slot_idx: usize,
        ep_num: u8,
        max_packet: u16,
        interval: u8,
    ) bool {
        const dci: u8 = ep_num * 2 + 1;
        if (!self.resetEndpoint(slot_idx, dci)) return false;
        return self.configureInterruptEndpoint(slot_idx, ep_num, max_packet, interval);
    }

    pub fn recoverBulkEndpoint(
        self: *XhciController,
        slot_idx: usize,
        ep_num: u8,
        is_in: bool,
        max_packet: u16,
    ) bool {
        const dci: u8 = ep_num * 2 + @as(u8, if (is_in) 1 else 0);
        if (!self.resetEndpoint(slot_idx, dci)) return false;
        return self.configureBulkEndpoint(slot_idx, ep_num, is_in, max_packet);
    }

    /// Submit one or more synchronous bulk transfers on a configured endpoint.
    /// The event ring is polled here because storage and Wi-Fi need a bounded
    /// request/response operation; interrupt HID transfers remain asynchronous.
    pub fn bulkTransfer(
        self: *XhciController,
        slot_idx: usize,
        ep_num: u8,
        is_in: bool,
        data: []u8,
    ) ?usize {
        if (slot_idx >= self.slots.len or data.len == 0) return if (data.len == 0) 0 else null;
        var slot = &self.slots[slot_idx];
        if (!slot.active) return null;

        const dci: u8 = ep_num * 2 + @as(u8, if (is_in) 1 else 0);
        if ((is_in and slot.bulk_in_dci != dci) or (!is_in and slot.bulk_out_dci != dci)) return null;

        var transferred: usize = 0;
        while (transferred < data.len) {
            const chunk = @min(data.len - transferred, 4096);
            const ring = if (is_in) slot.bulk_in_ring else slot.bulk_out_ring;
            var enqueue = if (is_in) slot.bulk_in_enqueue else slot.bulk_out_enqueue;
            var cycle = if (is_in) slot.bulk_in_cycle else slot.bulk_out_cycle;
            if (enqueue >= 15) {
                enqueue = 0;
                cycle ^= 1;
            }

            @memset(slot.bulk_buf[0..chunk], 0);
            if (!is_in) {
                @memcpy(slot.bulk_buf[0..chunk], data[transferred .. transferred + chunk]);
            }
            ring[enqueue] = XhciTrb{
                .parameter = @as(u64, slot.bulk_buf_phys),
                .status = self.encodeTrbLength(@as(u32, @intCast(chunk))),
                .control = (TRB_TYPE_NORMAL << 10) | (1 << 5) | @as(u32, cycle),
            };
            enqueue += 1;
            if (enqueue == 15) {
                ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, cycle);
                enqueue = 0;
                cycle ^= 1;
            }
            if (is_in) {
                slot.bulk_in_enqueue = enqueue;
                slot.bulk_in_cycle = cycle;
            } else {
                slot.bulk_out_enqueue = enqueue;
                slot.bulk_out_cycle = cycle;
            }
            self.ringDoorbell(slot.slot_id, dci);

            const start_tick = timer.ticks;
            var spins: usize = 0;
            var completed = false;
            var pending_event = self.takePendingTransfer(slot.slot_id, dci);
            while ((timer.ticks > 0 and timer.ticks -% start_tick < 50) or
                (timer.ticks == 0 and spins < 2_000_000)) : (spins += 1)
            {
                var event: XhciTrb = undefined;
                if (pending_event) |queued_event| {
                    event = queued_event;
                    pending_event = null;
                } else {
                    const ev = &self.event_ring[self.event_dequeue];
                    const ev_control = readTrbControl(ev);
                    const ev_cycle: u1 = @intCast(ev_control & 1);
                    if (ev_cycle != self.event_cycle) {
                        asm volatile ("pause" ::: .{ .memory = true });
                        continue;
                    }

                    event = snapshotTrb(ev);
                    const ev_type = (event.control >> 10) & 0x3F;
                    const ev_slot: u8 = @intCast((event.control >> 24) & 0xFF);
                    const ev_dci: u8 = @intCast((event.control >> 16) & 0x1F);
                    self.advanceEvent();
                    if (ev_type != TRB_TYPE_TRANSFER_EVENT or ev_slot != slot.slot_id or ev_dci != dci) {
                        if (ev_type == TRB_TYPE_TRANSFER_EVENT) self.queuePendingEvent(event);
                        asm volatile ("pause" ::: .{ .memory = true });
                        continue;
                    }
                }

                const ev_status = event.status;
                const completion = (ev_status >> 24) & 0xFF;
                if (completion == 1 or completion == 13) {
                    const residual: usize = @intCast(ev_status & 0xFFFFFF);
                    const actual = chunk - @min(residual, chunk);
                    if (is_in and actual > 0) {
                        @memcpy(data[transferred .. transferred + actual], slot.bulk_buf[0..actual]);
                    }
                    transferred += actual;
                    completed = true;
                    if (actual < chunk) return transferred;
                    break;
                }
                const recovery_mp: u16 = if (is_in) slot.bulk_in_max_packet else slot.bulk_out_max_packet;
                if (!self.recoverBulkEndpoint(slot_idx, ep_num, is_in, recovery_mp)) {
                    serial.serialWrite("[XHCI] bulk endpoint recovery failed\n");
                }
                return null;
            }
            if (!completed) {
                serial.serialWrite("[XHCI] bulk transfer timeout dci=");
                serial.serialWriteDec(dci);
                serial.serialWrite(" slot=");
                serial.serialWriteDec(slot.slot_id);
                serial.serialWrite("\n");
                return null;
            }
        }
        return transferred;
    }

    pub fn queueInterruptTransfer(
        self: *XhciController,
        slot_idx: usize,
        dci_arg: u8,
        report_buf_phys: usize,
        max_len: u16,
    ) void {
        if (slot_idx >= self.slots.len) return;
        var slot = &self.slots[slot_idx];
        if (!slot.active) return;

        const dci: u8 = if (dci_arg != 0) dci_arg else slot.intr_dci;
        if (dci == 0) return;

        if (dci == slot.intr2_dci and slot.intr2_dci != 0) {
            const idx = slot.intr2_enqueue;
            slot.intr2_ring[idx] = XhciTrb{
                .parameter = @as(u64, report_buf_phys),
                .status = self.encodeTrbLength(@as(u32, max_len)),
                .control = (TRB_TYPE_NORMAL << 10) | (1 << 5) | @as(u32, slot.intr2_cycle),
            };
            slot.intr2_enqueue += 1;
            if (slot.intr2_enqueue == 15) {
                slot.intr2_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, slot.intr2_cycle);
                slot.intr2_enqueue = 0;
                slot.intr2_cycle ^= 1;
            }
            self.ringDoorbell(slot.slot_id, dci);
        } else {
            const idx = slot.intr_enqueue;
            slot.intr_ring[idx] = XhciTrb{
                .parameter = @as(u64, report_buf_phys),
                .status = self.encodeTrbLength(@as(u32, max_len)),
                .control = (TRB_TYPE_NORMAL << 10) | (1 << 5) | @as(u32, slot.intr_cycle),
            };
            slot.intr_enqueue += 1;
            if (slot.intr_enqueue == 15) {
                slot.intr_ring[15].control = (TRB_TYPE_LINK << 10) | (1 << 1) | @as(u32, slot.intr_cycle);
                slot.intr_enqueue = 0;
                slot.intr_cycle ^= 1;
            }
            self.ringDoorbell(slot.slot_id, dci);
        }
    }

    pub fn getPortSpeedCode(self: *XhciController, port_idx: u8) u8 {
        if (port_idx >= self.num_ports or port_idx >= 32) return 1;
        const portsc_addr = self.op_regs + 0x400 + (@as(usize, port_idx) * 0x10);
        const status = readMmio32(portsc_addr);
        return @intCast((status >> 10) & 0x0F);
    }

    /// Log what the controller and the event ring look like right now.
    ///
    /// Called on power-of-two poll counts only: a few dozen lines over a long
    /// uptime, enough to see whether polling is alive and whether the
    /// controller has halted, without drowning the serial log.
    fn diagLogState(self: *XhciController) void {
        const usbsts = readMmio32(self.op_regs + 0x04);
        const iman = readMmio32(self.rt_regs + 0x20);
        serial.serialWrite("[XHCI] poll ctrl=");
        serial.serialWriteDec(self.id);
        serial.serialWrite(" n=");
        serial.serialWriteDec(self.diag_polls);
        serial.serialWrite(" events=");
        serial.serialWriteDec(self.diag_transfer_events);
        serial.serialWrite(" usbsts=0x");
        serial.serialWriteHex(usbsts);
        serial.serialWrite(" iman=0x");
        serial.serialWriteHex(iman);
        serial.serialWrite(" deq=");
        serial.serialWriteDec(self.event_dequeue);
        serial.serialWrite(" cycle=");
        serial.serialWriteDec(self.event_cycle);
        serial.serialWrite("\n");
        if ((usbsts & 1) != 0) {
            serial.serialWrite("[XHCI] controller is HALTED (USBSTS.HCH)\n");
        }
        var s_idx: usize = 0;
        while (s_idx < self.slots.len) : (s_idx += 1) {
            const slot = &self.slots[s_idx];
            if (!slot.active) continue;
            // One line per endpoint, and only when the dequeue moved (or
            // the endpoint was not logged yet): on the power-of-two polls
            // below this used to re-print the same lines, so the log filled
            // with text that never changed.
            inline for (0..2) |k| {
                const dci: u8 = if (k == 0) slot.intr_dci else slot.intr2_dci;
                if (dci != 0 and dci < slot.diag_last_deq.len) {
                    const deq = self.outputEpDeq(slot, dci);
                    if (slot.diag_last_deq[dci] != deq) {
                        slot.diag_last_deq[dci] = deq;
                        self.logEndpointContext(s_idx, dci);
                    }
                }
            }
        }
    }

    pub fn pollEvents(self: *XhciController, on_transfer: *const fn (slot_id: u8, dci: u8, rem_bytes: u32, comp_code: u32) void) void {
        self.diag_polls +%= 1;
        if ((self.diag_polls & (self.diag_polls -% 1)) == 0) self.diagLogState();

        // Transfer events may have been deferred by a synchronous command,
        // control, or bulk transfer.  Dispatch those before reading the
        // hardware event ring so HID reports are not stranded in the queue.
        while (self.popPendingEvent()) |event| {
            const event_type = (event.control >> 10) & 0x3F;
            if (event_type == TRB_TYPE_TRANSFER_EVENT) {
                const event_slot: u8 = @intCast((event.control >> 24) & 0xFF);
                const event_dci: u8 = @intCast((event.control >> 16) & 0x1F);
                const event_status = event.status;
                on_transfer(event_slot, event_dci, event_status & 0xFFFFFF, (event_status >> 24) & 0xFF);
            }
        }

        while (true) {
            const ev_trb = &self.event_ring[self.event_dequeue];
            const ev_ctrl = readTrbControl(ev_trb);
            const ev_cycle: u1 = @intCast(ev_ctrl & 1);
            if (ev_cycle != self.event_cycle) break;

            const event = snapshotTrb(ev_trb);
            const ev_type = (event.control >> 10) & 0x3F;
            const ev_slot: u8 = @intCast((event.control >> 24) & 0xFF);
            const comp_code: u32 = (event.status >> 24) & 0xFF;
            const rem_bytes: u32 = event.status & 0xFFFFFF;
            const dci: u8 = @intCast((event.control >> 16) & 0x1F);

            self.advanceEvent();

            if (ev_type == TRB_TYPE_TRANSFER_EVENT) {
                self.diag_transfer_events +%= 1;
                // One line per (slot, endpoint) ever.  A missing line for a
                // configured interrupt endpoint means the hardware never
                // completed the transfer - not that the HID decoder is wrong.
                if (ev_slot < self.diag_logged.len and dci < 64) {
                    const bit = @as(u64, 1) << @as(u6, @intCast(dci));
                    if ((self.diag_logged[ev_slot] & bit) == 0) {
                        self.diag_logged[ev_slot] |= bit;
                        serial.serialWrite("[XHCI] transfer event slot=");
                        serial.serialWriteDec(ev_slot);
                        serial.serialWrite(" dci=");
                        serial.serialWriteDec(dci);
                        serial.serialWrite(" code=");
                        serial.serialWriteDec(comp_code);
                        serial.serialWrite(" residual=");
                        serial.serialWriteDec(rem_bytes);
                        serial.serialWrite("\n");
                    }
                }
                on_transfer(ev_slot, dci, rem_bytes, comp_code);
            } else if (ev_type == TRB_TYPE_PORT_STATUS_CHANGE) {
                if (!self.diag_port_change_logged) {
                    serial.serialWrite("[XHCI] port status change event port=");
                    serial.serialWriteDec((event.parameter >> 24) & 0xFF);
                    serial.serialWrite("\n");
                    self.diag_port_change_logged = true;
                }
            }
        }
    }
};
