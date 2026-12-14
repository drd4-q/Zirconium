const root = @import("root");
const port_io = @import("port.zig");
const pic = @import("pic.zig");
const serial = @import("../system/serial.zig");
const vga = @import("../system/vga.zig");

pub const InterruptFrame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    int_num: u64,
    error_code: u64,
    // CPU pushed:
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,

    /// Valid only for a frame on an assembly entry stack in isr.S.
    pub fn fpuState(self: *InterruptFrame) *align(16) FpuState {
        return @ptrFromInt(@intFromPtr(self) - @sizeOf(FpuState));
    }
};

pub const FpuState = [512]u8;

pub const IrqHandler = *const fn (frame: *InterruptFrame) void;

var irq_handlers: [16]?IrqHandler = @splat(null);

/// Vectors delivered by the local APIC instead of the 8259. The LAPIC timer runs
/// on vector 32, which is the PIC's IRQ0 slot - and IRQ0 is masked. Sending a
/// non-specific EOI to the 8259 for it 100 times a second clears the
/// highest-priority in-service bit, which is whatever real PIC IRQ happens to
/// be running (the keyboard, typically) and desynchronises the 8259's priority
/// tracking. Only vectors marked here get a LAPIC EOI and no PIC EOI.
var lapic_owned: [16]bool = @splat(false);

pub fn registerIrq(irq: u8, handler: IrqHandler) void {
    irq_handlers[irq] = handler;
    lapic_owned[irq] = false;
    pic.unmask(irq);
}

/// Mark a vector in the 32..48 range as belonging to a local-APIC source.
/// It only changes the EOI routing; the handler stays whatever was registered
/// for that vector.
pub fn claimLocalIrq(vector: u8) void {
    if (vector < lapic_owned.len) lapic_owned[vector] = true;
}

pub fn unregisterIrq(irq: u8) void {
    irq_handlers[irq] = null;
    pic.mask(irq);
}

const exception_names = [_][]const u8{
    "Division By Zero",
    "Debug",
    "Non Maskable Interrupt",
    "Breakpoint",
    "Overflow",
    "Bound Range Exceeded",
    "Invalid Opcode",
    "Device Not Available",
    "Double Fault",
    "Coprocessor Segment Overrun",
    "Invalid TSS",
    "Segment Not Present",
    "Stack-Segment Fault",
    "General Protection Fault",
    "Page Fault",
    "Reserved",
    "x87 FPU Error",
    "Alignment Check",
    "Machine Check",
    "SIMD Floating-Point Exception",
    "Virtualization Exception",
    "Control Protection Exception",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Hypervisor Injection Exception",
    "VMM Communication Exception",
    "Security Exception",
    "Reserved",
};

/// The frame of the interrupt currently being handled on this CPU.  The
/// scheduler needs it to preempt: it rewrites the saved user registers in
/// place and lets the normal `iretq` at the end of the ISR transfer control to
/// the next task, instead of nesting a second context switch.
pub var current_frame: ?*InterruptFrame = null;

export fn isr_handler(frame: *InterruptFrame) callconv(.c) void {
    current_frame = frame;
    const int_num = frame.int_num;
    if (int_num == 0x82) {
        @import("../kernel/scheduler.zig").switchBlocked(frame);
        return @import("../kernel/signals.zig").finish(frame);
    }

    if (int_num < 32) {
        // The double fault is the last report the machine can make: it means
        // a fault happened and the handler could not run on the stack it was
        // given - a stack overflow, most of the time.  It runs on the
        // interrupt stack table's own stack (see gdt.zig), and it must not
        // return: going back to the state that faulted would fault again,
        // and the third fault resets the machine with nothing written
        // anywhere.
        if (int_num == 8) {
            serial.serialWrite("\n=== DOUBLE FAULT ===\n");
            serial.serialWrite("  A fault happened and the handler could not run.\n");
            serial.serialWrite("  RIP=0x");
            serial.serialWriteHex(frame.rip);
            serial.serialWrite(" RSP=0x");
            serial.serialWriteHex(frame.rsp);
            serial.serialWrite("\n  CS=0x");
            serial.serialWriteHex(frame.cs);
            serial.serialWrite(" error=0x");
            serial.serialWriteHex(frame.error_code);
            serial.serialWrite("\n");
            serial.serialWrite("  The machine is stopped here on purpose.\n");
            vga.setColor(.light_red, .black);
            vga.write("\n=== DOUBLE FAULT ===\n  RIP: ");
            vga.writeHex(frame.rip);
            vga.write("\n");
            while (true) {
                asm volatile ("cli; hlt");
            }
        }

        serial.serialWrite("\n=== EXCEPTION: ");
        if (int_num < exception_names.len) {
            serial.serialWrite(exception_names[int_num]);
        } else {
            serial.serialWrite("Unknown");
        }
        serial.serialWrite(" ===\n");

        serial.serialWrite("  Error code: 0x");
        serial.serialWriteHex(frame.error_code);
        serial.serialWrite("\n");
        serial.serialWrite("  RAX=0x");
        serial.serialWriteHex(frame.rax);
        serial.serialWrite(" RBX=0x");
        serial.serialWriteHex(frame.rbx);
        serial.serialWrite(" RCX=0x");
        serial.serialWriteHex(frame.rcx);
        serial.serialWrite(" RDX=0x");
        serial.serialWriteHex(frame.rdx);
        serial.serialWrite("\n");
        serial.serialWrite("  RSI=0x");
        serial.serialWriteHex(frame.rsi);
        serial.serialWrite(" RDI=0x");
        serial.serialWriteHex(frame.rdi);
        serial.serialWrite(" RBP=0x");
        serial.serialWriteHex(frame.rbp);
        serial.serialWrite(" RSP=0x");
        serial.serialWriteHex(frame.rsp);
        serial.serialWrite("\n");
        serial.serialWrite("  RIP=0x");
        serial.serialWriteHex(frame.rip);
        serial.serialWrite(" CS=0x");
        serial.serialWriteHex(frame.cs);
        serial.serialWrite(" RFLAGS=0x");
        serial.serialWriteHex(frame.rflags);
        serial.serialWrite(" SS=0x");
        serial.serialWriteHex(frame.ss);
        serial.serialWrite("\n");

        if (int_num == 14) {
            var fault_addr: u64 = 0;
            asm volatile ("movq %%cr2, %[addr]"
                : [addr] "=r" (fault_addr),
            );
            if (@import("../kernel/vmm.zig").handlePageFault(fault_addr, frame.error_code)) {
                return;
            }
            serial.serialWrite("  CR2 (fault addr): 0x");
            serial.serialWriteHex(fault_addr);
            serial.serialWrite("\n");
        }

        // If the exception originated in user space (Ring 3), isolate the fault
        // and terminate the user task instead of panicking the kernel.
        if ((frame.cs & 3) == 3) {
            serial.serialWrite("[USER] Ring 3 fault (exception ");
            serial.serialWriteDec(int_num);
            serial.serialWrite("), terminating task\n");
            vga.setColor(.light_red, .black);
            vga.write("\n[USER] Process killed by exception: ");
            if (int_num < exception_names.len) {
                vga.write(exception_names[int_num]);
            } else {
                vga.write("Unknown");
            }
            vga.write("\n");
            vga.setColor(.white, .black);

            const proc = @import("../kernel/process.zig");
            proc.exitCurrent(-11);
            return @import("../kernel/signals.zig").finish(frame);
        }

        vga.setColor(.light_red, .black);
        vga.write("\n=== KERNEL PANIC ===\n");
        vga.write("Exception: ");
        if (int_num < exception_names.len) {
            vga.write(exception_names[int_num]);
        } else {
            vga.write("Unknown");
        }
        vga.putChar('\n');

        vga.write("Error: 0x");
        vga.writeHex(frame.error_code);
        vga.write(" RIP: 0x");
        vga.writeHex(frame.rip);
        vga.write(" CS: 0x");
        vga.writeHex(frame.cs);
        vga.putChar('\n');

        if (int_num == 14) {
            var fault_addr: u64 = 0;
            asm volatile ("movq %%cr2, %[addr]"
                : [addr] "=r" (fault_addr),
            );
            vga.write("CR2 (fault addr): 0x");
            vga.writeHex(fault_addr);
            vga.putChar('\n');
        }

        @import("../system/panic.zig").printBacktrace(frame.rbp);

        while (true) {
            asm volatile ("cli; hlt");
        }
    }

    const driver = @import("../drivers/driver.zig");
    if (int_num >= driver.first_vector and int_num < driver.first_vector + driver.slots) {
        driver.dispatch(int_num);
        @import("../drivers/apic.zig").sendEoi();
    }
    if (int_num >= 32 and int_num < 48) {
        const irq: u8 = @intCast(int_num - 32);
        if (irq_handlers[irq]) |handler| {
            handler(frame);
        }

        if (lapic_owned[irq]) {
            // Local-APIC source: EOI the APIC only. See lapic_owned.
            @import("../drivers/apic.zig").sendEoi();
        } else {
            pic.sendEoi(irq);
        }
    }

    // A ring-3 fault killed the task (see above). If it had a parent, the frame
    // now describes the parent and this ISR's `iretq` resumes it instead of
    // returning into the dead task.
    @import("../kernel/signals.zig").finish(frame);
}
