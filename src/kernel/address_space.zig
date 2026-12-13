const std = @import("std");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");
const serial = @import("../system/serial.zig");
const panic = @import("../system/panic.zig");

extern const __kernel_start: u8;
extern const __kernel_end: u8;

pub const USER_BASE: u64 = 0x3000000; // User code starts at 48MB (after kernel)
pub const USER_STACK_TOP: u64 = 0x80000000; // 2GB - user stack top
pub const USER_STACK_SIZE = @import("task.zig").USER_STACK_SIZE;

// Software PTE bits. PROT_NONE leaves retain ownership without ring-3 access.
pub const shared: u64 = 1 << 10;
pub const inaccessible: u64 = 1 << 11;
const owned = vmm.PAGE_USER | inaccessible;

pub fn imageFits(start: u64, size: u64) bool {
    const limit = @import("task.zig").MMAP_BASE;
    if (start < 4096 or start >= limit or size > limit - start) return false;
    return start + size <= @intFromPtr(&__kernel_start) or start >= @intFromPtr(&__kernel_end);
}

pub const AddressSpace = struct {
    pml4_phys: u64,

    pub fn create() ?AddressSpace {
        // exec may run under the old user CR3. Always start from the boot map.
        const kernel = @import("scheduler.zig").kernel_cr3;
        const pml4_page = copyTable(if (kernel == 0) vmm.getCurrentCr3() else kernel, 4) orelse return null;

        serial.serialWrite("[ADDRSPACE] Created address space, PML4=0x");
        serial.serialWriteHex(pml4_page);
        serial.serialWrite("\n");

        const addr_space = AddressSpace{ .pml4_phys = pml4_page };
        const kernel_start = @intFromPtr(&__kernel_start);
        const kernel_end = @intFromPtr(&__kernel_end);

        serial.serialWrite("[ADDRSPACE] kernel_start = 0x");
        serial.serialWriteHex(kernel_start);
        serial.serialWrite(", kernel_end = 0x");
        serial.serialWriteHex(kernel_end);
        serial.serialWrite("\n");

        return addr_space;
    }

    pub fn destroy(self: AddressSpace) void {
        freeTable(self.pml4_phys, 4);
    }

    pub fn cloneUserSpace(parent: AddressSpace) ?AddressSpace {
        // The parent ELF may shadow physical frames allocated during the copy.
        const active = vmm.getCurrentCr3();
        vmm.loadCr3(@import("scheduler.zig").kernel_cr3);
        defer vmm.loadCr3(active);
        return .{ .pml4_phys = copyTable(parent.pml4_phys, 4) orelse return null };
    }

    // Private lower-half tables let the ELF, mmap and stack mappings split
    // identity pages independently. Only user 4 KiB leaves own data frames.
    fn copyTable(source: u64, level: u8) ?u64 {
        const phys = pmm.allocPage() orelse return null;
        const src: *const [512]u64 = @ptrFromInt(source);
        const dst: *[512]u64 = @ptrFromInt(phys);
        @memset(dst, 0);
        for (src, 0..) |entry, i| {
            if (level == 4 and i >= 256 or entry & vmm.PAGE_PRESENT == 0 or
                (level > 1 and entry & vmm.PAGE_SIZE != 0) or
                (level == 1 and entry & owned == 0))
            {
                dst[i] = entry;
                continue;
            }
            const old = entry & vmm.PAGE_ADDR_MASK;
            if (level == 1 and entry & shared != 0) {
                pmm.incRef(old);
                dst[i] = entry;
                continue;
            }
            const page = (if (level == 1) pmm.allocPage() else copyTable(old, level - 1)) orelse {
                freeTable(phys, level);
                return null;
            };
            if (level == 1) {
                const data: *[4096]u8 = @ptrFromInt(page);
                const original: *const [4096]u8 = @ptrFromInt(old);
                @memcpy(data, original);
            }
            dst[i] = page | (entry & ~vmm.PAGE_ADDR_MASK);
        }
        return phys;
    }

    fn freeTable(phys: u64, level: u8) void {
        const entries: *const [512]u64 = @ptrFromInt(phys);
        for (entries[0..if (level == 4) @as(usize, 256) else 512]) |entry| {
            if (entry & vmm.PAGE_PRESENT == 0) continue;
            const page = entry & vmm.PAGE_ADDR_MASK;
            if (level == 1) {
                if (entry & owned != 0) pmm.freePage(page);
            } else if (entry & vmm.PAGE_SIZE == 0) {
                freeTable(page, level - 1);
            }
        }
        pmm.freePage(phys);
    }

    pub fn switchTo(self: AddressSpace) void {
        asm volatile ("movq %[cr3], %%cr3"
            :
            : [cr3] "r" (self.pml4_phys),
            : .{ .memory = true });
    }

    /// Physical address backing `vaddr` in this address space, or null when the
    /// page is not mapped. Only walks 4KB leaves — huge pages are reported as
    /// unmapped on purpose, since callers use this to decide whether they may
    /// write into a page they own.
    pub fn translate(self: AddressSpace, vaddr: u64) ?u64 {
        return (self.userLeaf(vaddr) orelse return null) & vmm.PAGE_ADDR_MASK;
    }

    pub fn userLeaf(self: AddressSpace, vaddr: u64) ?u64 {
        return (self.leafPtr(vaddr) orelse return null).*;
    }

    fn leafPtr(self: AddressSpace, vaddr: u64) ?*u64 {
        const pml4: [*]const u64 = @ptrFromInt(self.pml4_phys);
        const pml4_e = pml4[@intCast((vaddr >> 39) & 0x1FF)];
        if (pml4_e & vmm.PAGE_PRESENT == 0) return null;

        const pdpt: [*]const u64 = @ptrFromInt(pml4_e & vmm.PAGE_ADDR_MASK);
        const pdpt_e = pdpt[@intCast((vaddr >> 30) & 0x1FF)];
        if (pdpt_e & vmm.PAGE_PRESENT == 0) return null;
        if (pdpt_e & vmm.PAGE_SIZE != 0) return null;

        const pd: [*]const u64 = @ptrFromInt(pdpt_e & vmm.PAGE_ADDR_MASK);
        const pd_e = pd[@intCast((vaddr >> 21) & 0x1FF)];
        if (pd_e & vmm.PAGE_PRESENT == 0) return null;
        if (pd_e & vmm.PAGE_SIZE != 0) return null;

        const pt: [*]u64 = @ptrFromInt(pd_e & vmm.PAGE_ADDR_MASK);
        const slot = &pt[(vaddr >> 12) & 511];
        if (slot.* & vmm.PAGE_PRESENT == 0 or slot.* & owned == 0) return null;
        return slot;
    }

    pub fn change(self: AddressSpace, start: u64, len: u64, flags: ?u64) bool {
        const active = vmm.getCurrentCr3();
        vmm.loadCr3(@import("scheduler.zig").kernel_cr3);
        defer vmm.loadCr3(active);
        // Preflight the entire range so a hole cannot cause a partial mprotect.
        if (flags != null) {
            var a = start;
            while (a < start + len) : (a += 4096) {
                if (self.leafPtr(a) == null) return false;
            }
        }
        var a = start;
        while (a < start + len) : (a += 4096) {
            const slot = self.leafPtr(a) orelse continue;
            if (flags) |f| {
                slot.* = (slot.* & (vmm.PAGE_ADDR_MASK | shared | vmm.PAGE_PRESENT)) | f;
            } else {
                pmm.freePage(slot.* & vmm.PAGE_ADDR_MASK);
                slot.* = 0;
            }
        }
        return true;
    }

    pub fn findGap(self: AddressSpace, start: u64, limit: u64, size: u64) ?u64 {
        const active = vmm.getCurrentCr3();
        vmm.loadCr3(@import("scheduler.zig").kernel_cr3);
        defer vmm.loadCr3(active);
        var base = start;
        var a = start;
        while (a < limit) : (a += 4096) {
            if (self.leafPtr(a) != null) base = a + 4096;
            if (a + 4096 - base >= size) return base;
        }
        return null;
    }

    pub fn futexKey(self: AddressSpace, addr: u64, private: bool) ?u64 {
        const active = vmm.getCurrentCr3();
        vmm.loadCr3(@import("scheduler.zig").kernel_cr3);
        defer vmm.loadCr3(active);
        const entry = self.userLeaf(addr) orelse return null;
        if (entry & vmm.PAGE_USER == 0) return null;
        if (!private and entry & shared != 0) return (entry & vmm.PAGE_ADDR_MASK) | (addr & 4095);
        return (1 << 63) | ((self.pml4_phys >> 12) << 32) | addr;
    }

    /// pipe(2) returns two adjacent 32-bit descriptors, possibly spanning pages.
    pub fn writablePair(self: AddressSpace, address: u64) bool {
        return self.userRange(address, 8, true);
    }

    pub fn userRange(self: AddressSpace, address: u64, len: usize, write: bool) bool {
        if (!@import("uaccess.zig").validRange(address, len)) return false;
        const active = vmm.getCurrentCr3();
        vmm.loadCr3(@import("scheduler.zig").kernel_cr3);
        defer vmm.loadCr3(active);
        var va = address;
        while (va < address + len) : (va = (va & ~@as(u64, 4095)) + 4096) {
            const entry = self.userLeaf(va) orelse return false;
            if (entry & vmm.PAGE_USER == 0) return false;
            if (write and entry & vmm.PAGE_WRITE == 0) return false;
        }
        return true;
    }

    /// Allocate and map `size` bytes of zeroed anonymous user memory at `vaddr`.
    /// Pages already present are left alone (so it is safe to call over a range
    /// that partially overlaps an existing mapping).
    pub fn allocUserRange(self: AddressSpace, vaddr_start: u64, size: u64, flags: u64) bool {
        // In a pipeline later tasks can allocate page tables directly under
        // the virtual ELF window of the current task. Walk the physical map.
        const active = vmm.getCurrentCr3();
        const kernel = @import("scheduler.zig").kernel_cr3;
        const switch_map = kernel != 0 and active != kernel;
        if (switch_map) vmm.loadCr3(kernel);
        defer if (switch_map) vmm.loadCr3(active);
        if (size == 0) return false;
        if (vaddr_start +% size < vaddr_start) return false; // wrap
        const start = vaddr_start & ~@as(u64, 0xFFF);
        const end = (vaddr_start + size + 0xFFF) & ~@as(u64, 0xFFF);
        // One leaf table per 2 MiB split, plus the data frames. The
        // inherited identity map already supplies the upper levels.
        const tables = ((end - 1) >> 21) - (start >> 21) + 1;
        if ((end - start) / 4096 + tables > pmm.free_pages) return false;
        var vaddr = start;
        while (vaddr < end) : (vaddr += 0x1000) {
            if (self.translate(vaddr) != null) continue;
            const phys = pmm.allocPage() orelse {
                // Out of memory part-way through: give back what this call
                // already mapped. The caller (mmapAnon) does not advance
                // mmap_next on failure, so leaving the pages behind would both
                // leak them and map over live mappings on the next attempt.
                var undo = start;
                while (undo < vaddr) : (undo += 0x1000) {
                    const p = self.translate(undo) orelse continue;
                    self.clearUserPageEntry(undo);
                    pmm.freePage(p);
                }
                return false;
            };
            @memset(@as([*]u8, @ptrFromInt(phys))[0..4096], 0);
            self.mapUserPage(vaddr, phys, flags | vmm.PAGE_USER);
        }
        return true;
    }

    /// Drop the leaf mapping for one 4 KiB page without touching the page
    /// tables above it. Used to roll back a partially completed range.
    fn clearUserPageEntry(self: AddressSpace, vaddr: u64) void {
        const pdpt_idx: u16 = @intCast((vaddr >> 30) & 0x1FF);
        const pd_idx: u16 = @intCast((vaddr >> 21) & 0x1FF);
        const pt_idx: u16 = @intCast((vaddr >> 12) & 0x1FF);
        const pml4: [*]u64 = @ptrFromInt(self.pml4_phys);
        const pdpt = lookupTable(pml4, @intCast((vaddr >> 39) & 0x1FF)) orelse return;
        const pd = lookupTable(pdpt, pdpt_idx) orelse return;
        const pd_val = pd[pd_idx];
        if (pd_val & vmm.PAGE_SIZE != 0) return; // large page: not ours to clear
        const pt = lookupTable(pd, pd_idx) orelse return;
        pt[pt_idx] = 0;
        vmm.invalidatePage(vaddr);
    }

    pub fn mapUserPage(self: AddressSpace, vaddr: u64, paddr: u64, flags: u64) void {
        const pml4_idx: u16 = @intCast((vaddr >> 39) & 0x1FF);
        const pdpt_idx: u16 = @intCast((vaddr >> 30) & 0x1FF);
        const pd_idx: u16 = @intCast((vaddr >> 21) & 0x1FF);
        const pt_idx: u16 = @intCast((vaddr >> 12) & 0x1FF);

        const pml4: [*]u64 = @ptrFromInt(self.pml4_phys);
        const pdpt = nextPageTable(pml4, pml4_idx, vmm.PAGE_WRITE | vmm.PAGE_USER, .pd);
        const pd = nextPageTable(pdpt, pdpt_idx, vmm.PAGE_WRITE | vmm.PAGE_USER, .pd);

        if (flags & vmm.PAGE_SIZE != 0) {
            setTableEntry(pd, pd_idx, paddr, flags | vmm.PAGE_PRESENT | vmm.PAGE_USER);
            vmm.invalidatePage(vaddr);
            return;
        }

        const pt = nextPageTable(pd, pd_idx, vmm.PAGE_WRITE | vmm.PAGE_USER, .pt);
        setTableEntry(pt, pt_idx, paddr, flags | vmm.PAGE_PRESENT | vmm.PAGE_USER);
        if (flags & inaccessible != 0) pt[pt_idx] &= ~vmm.PAGE_USER;
        vmm.invalidatePage(vaddr);
    }

    pub fn mapUserRange(self: AddressSpace, vaddr_start: u64, paddr_start: u64, size: u64, flags: u64) void {
        var vaddr = vaddr_start & ~@as(u64, 0xFFF);
        var paddr = paddr_start & ~@as(u64, 0xFFF);
        const end = vaddr_start + size;

        while (vaddr < end) : ({
            vaddr += 0x1000;
            paddr += 0x1000;
        }) {
            self.mapUserPage(vaddr, paddr, flags | vmm.PAGE_USER);
        }
    }

    pub fn mapKernelRange(self: AddressSpace, vaddr_start: u64, paddr_start: u64, size: u64, flags: u64) void {
        var vaddr = vaddr_start & ~@as(u64, 0xFFF);
        var paddr = paddr_start & ~@as(u64, 0xFFF);
        const end = vaddr_start + size;

        while (vaddr < end) : ({
            vaddr += 0x1000;
            paddr += 0x1000;
        }) {
            self.mapUserPage(vaddr, paddr, flags);
        }
    }
};

/// Page-table level of the *children* of the entry being created/split.
const ChildLevel = enum {
    /// Children are PD entries, i.e. splitting a 1GB PDPT huge page into 2MB ones.
    pd,
    /// Children are PT entries, i.e. splitting a 2MB PD huge page into 4KB ones.
    pt,
};

/// Read-only variant of nextPageTable: returns null instead of creating (or
/// splitting) a table. Never allocates, so it is safe on teardown paths.
fn lookupTable(table: [*]u64, index: u16) ?[*]u64 {
    const entry = table[index];
    if (entry & vmm.PAGE_PRESENT == 0) return null;
    if (entry & vmm.PAGE_SIZE != 0) return null; // huge page, not a table
    return @ptrFromInt(entry & vmm.PAGE_ADDR_MASK);
}

fn nextPageTable(table: [*]u64, index: u16, flags: u64, child_level: ChildLevel) [*]u64 {
    const entry = table[index];
    if (entry & vmm.PAGE_PRESENT != 0) {
        // A huge page cannot be used as a page table. Split it into a table
        // that still covers the exact same physical range with the same flags —
        // the caller then overwrites only the entries it actually wants.
        // Installing an empty table instead (what this used to do) punched a
        // hole in the identity map this address space inherited from the
        // kernel, so any kernel access to a physical address inside that
        // 2MB/1GB window faulted while the task was active.
        if (entry & vmm.PAGE_SIZE != 0) {
            const new_page = pmm.allocPage() orelse panic.kernelPanic("ADDRSPACE: OOM splitting huge page");
            const child: [*]u64 = @ptrFromInt(new_page);
            const base_phys = entry & vmm.PAGE_ADDR_MASK;
            const inherited = entry & ~vmm.PAGE_ADDR_MASK & ~vmm.PAGE_SIZE;
            const stride: u64 = switch (child_level) {
                .pd => 0x200000, // 1GB split into 512 × 2MB
                .pt => 0x1000, // 2MB split into 512 × 4KB
            };
            const child_flags = switch (child_level) {
                .pd => inherited | vmm.PAGE_SIZE, // children stay huge (2MB)
                .pt => inherited,
            };
            var i: u16 = 0;
            while (i < 512) : (i += 1) {
                child[i] = ((base_phys + @as(u64, i) * stride) & vmm.PAGE_ADDR_MASK) | child_flags;
            }
            setTableEntry(table, index, new_page, flags | vmm.PAGE_PRESENT);
            return child;
        }
        table[index] |= (flags & (vmm.PAGE_USER | vmm.PAGE_WRITE));
        return @ptrFromInt(entry & vmm.PAGE_ADDR_MASK);
    }

    const new_page = pmm.allocPage() orelse panic.kernelPanic("ADDRSPACE: out of memory allocating page table");
    @memset(@as([*]u8, @ptrFromInt(new_page))[0..4096], 0);
    setTableEntry(table, index, new_page, flags | vmm.PAGE_PRESENT);
    return @ptrFromInt(new_page);
}

fn setTableEntry(table: [*]u64, index: u16, phys_addr: u64, flags: u64) void {
    table[index] = (phys_addr & vmm.PAGE_ADDR_MASK) | flags;
}
