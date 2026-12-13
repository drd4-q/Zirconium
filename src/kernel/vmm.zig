const pmm = @import("pmm.zig");
const serial = @import("../system/serial.zig");
const panic = @import("../system/panic.zig");

pub const PAGE_PRESENT: u64 = 1 << 0;
pub const PAGE_WRITE: u64 = 1 << 1;
pub const PAGE_USER: u64 = 1 << 2;
pub const PAGE_SIZE: u64 = 1 << 7;
pub const PAGE_COW: u64 = 1 << 9; // Bit 9: Copy-on-write
pub const PAGE_NX: u64 = 1 << 63;

pub const PAGE_ADDR_MASK: u64 = 0x000FFFFFFFFFF000;

pub fn getCurrentCr3() u64 {
    return asm volatile ("movq %%cr3, %[ret]"
        : [ret] "=r" (-> u64),
    );
}

pub fn loadCr3(cr3: u64) void {
    asm volatile ("movq %[cr3], %%cr3"
        :
        : [cr3] "r" (cr3),
        : .{ .memory = true });
}

pub fn invalidatePage(vaddr: u64) void {
    asm volatile ("invlpg (%[addr])"
        :
        : [addr] "r" (vaddr),
        : .{ .memory = true });
}

fn getTableEntry(table: [*]u64, index: u16) u64 {
    return table[index];
}

fn setTableEntry(table: [*]u64, index: u16, phys_addr: u64, flags: u64) void {
    table[index] = (phys_addr & PAGE_ADDR_MASK) | flags;
}

pub fn handlePageFault(fault_addr: u64, error_code: u64) bool {
    // Check if error code indicates write fault (W bit 1)
    if (error_code & 0x02 == 0) return false;

    const pml4_idx: u16 = @intCast((fault_addr >> 39) & 0x1FF);
    const pdpt_idx: u16 = @intCast((fault_addr >> 30) & 0x1FF);
    const pd_idx: u16 = @intCast((fault_addr >> 21) & 0x1FF);
    const pt_idx: u16 = @intCast((fault_addr >> 12) & 0x1FF);

    const cr3 = getCurrentCr3();
    const kernel = @import("scheduler.zig").kernel_cr3;
    if (kernel != 0) loadCr3(kernel);
    defer loadCr3(cr3);
    const pml4: [*]u64 = @ptrFromInt(cr3);

    const pml4_entry = getTableEntry(pml4, pml4_idx);
    if (pml4_entry & PAGE_PRESENT == 0) return false;
    const pdpt: [*]u64 = @ptrFromInt(pml4_entry & PAGE_ADDR_MASK);

    const pdpt_entry = getTableEntry(pdpt, pdpt_idx);
    if (pdpt_entry & (PAGE_PRESENT | PAGE_SIZE) != PAGE_PRESENT) return false;
    const pd: [*]u64 = @ptrFromInt(pdpt_entry & PAGE_ADDR_MASK);

    const pd_entry = getTableEntry(pd, pd_idx);
    if (pd_entry & (PAGE_PRESENT | PAGE_SIZE) != PAGE_PRESENT) return false;
    const pt: [*]u64 = @ptrFromInt(pd_entry & PAGE_ADDR_MASK);

    const pt_entry = getTableEntry(pt, pt_idx);
    if (pt_entry & PAGE_PRESENT == 0) return false;

    // Check if page is marked COW
    if (pt_entry & PAGE_COW == 0) return false;

    const page_phys = pt_entry & PAGE_ADDR_MASK;
    const ref_cnt = pmm.getRef(page_phys);

    if (ref_cnt > 1) {
        // Allocate a new physical page for writer
        const new_page = pmm.allocPage() orelse return false;
        @memcpy(@as([*]u8, @ptrFromInt(new_page))[0..4096], @as([*]const u8, @ptrFromInt(page_phys))[0..4096]);
        _ = pmm.decRef(page_phys);

        const new_flags = (pt_entry & ~PAGE_ADDR_MASK & ~PAGE_COW) | PAGE_WRITE | PAGE_PRESENT;
        setTableEntry(pt, pt_idx, new_page, new_flags);
    } else {
        // Only one owner left: convert to writable, clear COW
        const new_flags = (pt_entry & ~PAGE_ADDR_MASK & ~PAGE_COW) | PAGE_WRITE | PAGE_PRESENT;
        setTableEntry(pt, pt_idx, page_phys, new_flags);
    }

    invalidatePage(fault_addr);
    serial.serialWrite("[COW] Resolved write fault at 0x");
    serial.serialWriteHex(fault_addr);
    serial.serialWrite("\n");

    return true;
}

fn nextPageTable(table: [*]u64, index: u16, flags: u64) [*]u64 {
    const entry = getTableEntry(table, index);
    if (entry & PAGE_PRESENT != 0) {
        return @ptrFromInt(entry & PAGE_ADDR_MASK);
    }

    const new_page = pmm.allocPage() orelse panic.kernelPanic("VMM: out of memory allocating page table");
    @memset(@as([*]u8, @ptrFromInt(new_page))[0..4096], 0);
    setTableEntry(table, index, new_page, flags | PAGE_PRESENT);
    return @ptrFromInt(new_page);
}

pub fn mapPage(vaddr: u64, paddr: u64, flags: u64) void {
    const pml4_idx: u16 = @intCast((vaddr >> 39) & 0x1FF);
    const pdpt_idx: u16 = @intCast((vaddr >> 30) & 0x1FF);
    const pd_idx: u16 = @intCast((vaddr >> 21) & 0x1FF);
    const pt_idx: u16 = @intCast((vaddr >> 12) & 0x1FF);

    const cr3 = getCurrentCr3();
    const pml4: [*]u64 = @ptrFromInt(cr3);

    const pdpt = nextPageTable(pml4, pml4_idx, flags | PAGE_WRITE);
    const pd = nextPageTable(pdpt, pdpt_idx, flags | PAGE_WRITE);

    if (flags & PAGE_SIZE != 0) {
        setTableEntry(pd, pd_idx, paddr, flags | PAGE_PRESENT);
        invalidatePage(vaddr);
        return;
    }

    const pt = nextPageTable(pd, pd_idx, flags | PAGE_WRITE);
    setTableEntry(pt, pt_idx, paddr, flags | PAGE_PRESENT);
    invalidatePage(vaddr);
}

pub fn unmapPage(vaddr: u64) void {
    const pml4_idx: u16 = @intCast((vaddr >> 39) & 0x1FF);
    const pdpt_idx: u16 = @intCast((vaddr >> 30) & 0x1FF);
    const pd_idx: u16 = @intCast((vaddr >> 21) & 0x1FF);
    const pt_idx: u16 = @intCast((vaddr >> 12) & 0x1FF);

    const cr3 = getCurrentCr3();
    const pml4: [*]u64 = @ptrFromInt(cr3);

    const pml4_entry = getTableEntry(pml4, pml4_idx);
    if (pml4_entry & PAGE_PRESENT == 0) return;
    const pdpt: [*]u64 = @ptrFromInt(pml4_entry & PAGE_ADDR_MASK);

    const pdpt_entry = getTableEntry(pdpt, pdpt_idx);
    if (pdpt_entry & PAGE_PRESENT == 0) return;

    if (pdpt_entry & PAGE_SIZE != 0) {
        setTableEntry(pdpt, pdpt_idx, 0, 0);
        invalidatePage(vaddr);
        return;
    }

    const pd: [*]u64 = @ptrFromInt(pdpt_entry & PAGE_ADDR_MASK);
    const pd_entry = getTableEntry(pd, pd_idx);
    if (pd_entry & PAGE_PRESENT == 0) return;

    if (pd_entry & PAGE_SIZE != 0) {
        setTableEntry(pd, pd_idx, 0, 0);
        invalidatePage(vaddr);
        return;
    }

    const pt: [*]u64 = @ptrFromInt(pd_entry & PAGE_ADDR_MASK);
    setTableEntry(pt, pt_idx, 0, 0);
    invalidatePage(vaddr);
}

pub fn virtToPhys(vaddr: u64) ?u64 {
    const pml4_idx: u16 = @intCast((vaddr >> 39) & 0x1FF);
    const pdpt_idx: u16 = @intCast((vaddr >> 30) & 0x1FF);
    const pd_idx: u16 = @intCast((vaddr >> 21) & 0x1FF);
    const pt_idx: u16 = @intCast((vaddr >> 12) & 0x1FF);
    const offset = vaddr & 0xFFF;

    const cr3 = getCurrentCr3();
    const pml4: [*]u64 = @ptrFromInt(cr3);

    const pml4_entry = getTableEntry(pml4, pml4_idx);
    if (pml4_entry & PAGE_PRESENT == 0) return null;
    const pdpt: [*]u64 = @ptrFromInt(pml4_entry & PAGE_ADDR_MASK);

    const pdpt_entry = getTableEntry(pdpt, pdpt_idx);
    if (pdpt_entry & PAGE_PRESENT == 0) return null;
    if (pdpt_entry & PAGE_SIZE != 0) return (pdpt_entry & 0x000FFFFFC0000000) + (vaddr & 0x3FFFFFFF);

    const pd: [*]u64 = @ptrFromInt(pdpt_entry & PAGE_ADDR_MASK);
    const pd_entry = getTableEntry(pd, pd_idx);
    if (pd_entry & PAGE_PRESENT == 0) return null;
    if (pd_entry & PAGE_SIZE != 0) return (pd_entry & 0x000FFFFFFFE00000) + (vaddr & 0x1FFFFF);

    const pt: [*]u64 = @ptrFromInt(pd_entry & PAGE_ADDR_MASK);
    const pt_entry = getTableEntry(pt, pt_idx);
    if (pt_entry & PAGE_PRESENT == 0) return null;

    return (pt_entry & PAGE_ADDR_MASK) + offset;
}

// ─── Mapping a physical range ───────────────────────────────────────

/// Page tables for the mappings that are made before the memory manager
/// exists.
///
/// The framebuffer is mapped before the PMM is up - the console draws into
/// it as soon as the IDT is live - and a framebuffer can sit far above the
/// window the boot page tables identity-map.  A pool of static pages in the
/// kernel's own .bss is enough for those: one page directory per gigabyte of
/// the range, plus one page directory pointer table.
const EARLY_TABLE_PAGES: usize = 24;
var early_tables: [EARLY_TABLE_PAGES][512]u64 align(4096) = @splat(@splat(0));
var early_tables_used: usize = 0;

/// One page table for a mapping.  The memory manager is the right source of
/// tables, but it does not exist yet when the framebuffer is mapped (that
/// happens in the boot stage before the memory one), so there is a static
/// pool for that case.
fn allocTable() ?u64 {
    if (pmm.total_pages != 0) {
        const page = pmm.allocPage() orelse return null;
        return @intCast(page);
    }
    if (early_tables_used >= EARLY_TABLE_PAGES) return null;
    const page = @intFromPtr(&early_tables[early_tables_used]);
    early_tables_used += 1;
    return page;
}

/// Map a physical range at the *identity* virtual addresses.
///
/// A device's memory can live far above the memory the kernel identity-maps
/// at boot: a discrete GPU's framebuffer BAR at 8 TB is perfectly normal,
/// and so is a bridge that puts a register file above the 64 GB window.  The
/// range is mapped where it is, so the address the firmware reported can be
/// used as it is - no relocation, no copy.
///
/// The mapping is made in the *current* address space, which at boot is the
/// one the boot page tables built.  A task that runs later does not get it:
/// the framebuffer belongs to the kernel, and nothing in user space may
/// touch the display.
///
/// Returns false when the page tables cannot be built.
pub fn mapRange(paddr: u64, size: u64) bool {
    if (paddr == 0 or size == 0) return false;
    const start = paddr & ~@as(u64, 0x1FFFFF);
    const end = (paddr + size + 0x1FFFFF) & ~@as(u64, 0x1FFFFF);
    if (end <= start) return false;

    const cr3 = getCurrentCr3();
    const pml4: [*]u64 = @ptrFromInt(cr3 & PAGE_ADDR_MASK);

    var cur = start;
    while (cur < end) : (cur += 0x200000) {
        const pml4_idx: usize = @intCast((cur >> 39) & 0x1FF);
        const pdpt_idx: usize = @intCast((cur >> 30) & 0x1FF);
        const pd_idx: usize = @intCast((cur >> 21) & 0x1FF);

        // Page directory pointer table.
        var pdpt: [*]u64 = undefined;
        if (pml4[pml4_idx] & PAGE_PRESENT != 0) {
            // A 512 GB page: the range is mapped already.
            if (pml4[pml4_idx] & PAGE_SIZE != 0) continue;
            pdpt = @ptrFromInt(pml4[pml4_idx] & PAGE_ADDR_MASK);
        } else {
            const page = allocTable() orelse return false;
            @memset(@as([*]u8, @ptrFromInt(page))[0..4096], 0);
            pml4[pml4_idx] = page | PAGE_PRESENT | PAGE_WRITE;
            pdpt = @ptrFromInt(page);
        }

        // Page directory.
        var pd: [*]u64 = undefined;
        if (pdpt[pdpt_idx] & PAGE_PRESENT != 0) {
            // A 1 GB page: the range is mapped already.
            if (pdpt[pdpt_idx] & PAGE_SIZE != 0) continue;
            pd = @ptrFromInt(pdpt[pdpt_idx] & PAGE_ADDR_MASK);
        } else {
            const page = allocTable() orelse return false;
            @memset(@as([*]u8, @ptrFromInt(page))[0..4096], 0);
            pdpt[pdpt_idx] = page | PAGE_PRESENT | PAGE_WRITE;
            pd = @ptrFromInt(page);
        }

        // A 2 MB page: present, writable, large.  NX as well - this is
        // device memory, never code.
        //
        // An entry that is already there is left alone: the boot page tables
        // identity-map the low 64 GB, and rewriting those entries would
        // change the flags of a range the kernel is already using.
        if (pd[pd_idx] & PAGE_PRESENT == 0) {
            pd[pd_idx] = cur | PAGE_PRESENT | PAGE_WRITE | PAGE_SIZE | PAGE_NX;
        }
    }

    // The TLB can hold a "not present" entry for an address that was touched
    // before the mapping existed, and the paging-structure caches can hold
    // the levels that were missing a moment ago.  Reloading CR3 throws both
    // away.
    loadCr3(cr3 & PAGE_ADDR_MASK);
    return true;
}

pub fn init() void {
    serial.serialWrite("[VMM] Virtual memory manager initialized\n");
    serial.serialWrite("[VMM] CR3=0x");
    serial.serialWriteHex(getCurrentCr3());
    serial.serialWrite("\n");
}
