//! Desktop front end for the synchronous UEFI installer.
const std = @import("std");
const ui = @import("gui_widgets.zig");
const Rect = ui.Rect;
const mapExtent = @import("gui_partitions.zig").mapExtent;
const kb = @import("../drivers/keyboard.zig");
const fat32 = @import("../fs/fat32.zig");
const block = @import("../fs/blockdev.zig");
const partition = @import("../fs/partition.zig");
const install = @import("../programs/install.zig");
const serial = @import("root").serial;
const fb = @import("framebuffer.zig");
const Page = enum { choose, review, confirm, running, done, failed };
const Disk = struct {
    id: u64,
    raw: [32]u8,
    sectors: u64,
    release_fat: bool,
    blocked: []const u8,
    fn name(d: *const Disk) []const u8 {
        return std.mem.sliceTo(&d.raw, 0);
    }
};
const model = @import("../fs/partition_plan.zig");
const executor = @import("../fs/partition_apply.zig");
const Choice = struct { max_mib: u64 = 0, slot: usize, target: install.Target, blocked: []const u8 };
var choices: [257]Choice = undefined;
var listed_fingerprint: [32]u8 = undefined;
var picking = false;
var sizing = false;
var parent: usize = 0;
var disks: [block.MAX_DEVICES]Disk = undefined;
var count: usize = 0;
var selected: usize = 0;
var session: install.Session = .{};
var page: Page = .choose;
var input: ui.Input = .{};
var secondary = false;
var error_text: []const u8 = "";
var detail: [128]u8 = undefined;
var stage: usize = 0;
var bounds: Rect = undefined;
const stages = [_][]const u8{ "Write and verify GPT", "Format EFI (FAT32) and system (ext4)", "Copy system and boot files", "Verify installed files with SHA-256" };

fn fmt(buf: []u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, format, args) catch "?";
}
pub fn open() void {
    sizing = false;
    picking = false;
    page = .choose;
    secondary = false;
    error_text = "";
    count = 0;
    selected = 0;
    for (block.devices[0..block.device_count]) |d| {
        if (partition.getPartitionFromDev(d) != null) continue;
        disks[count] = .{ .id = d.registration, .raw = d.name, .sectors = block.totalSectors(d), .release_fat = fat32.installerCanUnmount(d), .blocked = if (d.read_only) "Read only" else if (partition.overlapsMount(d)) "Mounted" else "" };
        count += 1;
    }
    if (count == 0) error_text = "No supported disks detected";
    if (!@import("../kernel/multiboot2.zig").uefi) error_text = "Boot the installation ISO in UEFI mode first.";
}
pub fn reviewing() bool {
    return page == .review or (page == .choose and picking);
}
pub fn modal() bool {
    return page == .confirm or sizing;
}
fn pickPartition() void {
    if (picking or count == 0 or !@import("../kernel/multiboot2.zig").uefi) return;
    const disk = &disks[selected];
    const d = block.findByName(disk.name()) orelse return;
    if (d.registration != disk.id) {
        error_text = "Disk changed. Refresh the list.";
        return;
    }
    executor.inspect(d, &session.snapshot) catch |err| {
        error_text = @errorName(err);
        return;
    };
    const snap = &session.snapshot;
    if (snap.locked or snap.health != .healthy) {
        error_text = "Requires an unlocked disk with two valid GPT copies.";
        return;
    }
    const t = &snap.tables[0];
    var n: usize = 0;
    for (&t.parts, 0..) |slot, i| if (slot) |part| {
        const r = part.key.range;
        const entry = &t.entries[i];
        var state: []const u8 = if (std.mem.eql(u8, entry[0..16], &model.esp_type_guid)) "ESP / protected" else if (!std.mem.eql(u8, entry[0..16], &model.basic_data) or !std.mem.allEqual(u8, entry[48..56], 0)) "Protected type" else if (part.fs != .unknown) "Existing filesystem" else if (r.first % 2048 != 0) "Unaligned" else if (r.last - r.first + 1 < 48 * 2048) "Too small" else "";
        for (snap.mounts[0..snap.nmounts]) |m| if (m.overlaps(r)) {
            state = "Mounted";
        };
        choices[n] = .{ .slot = i, .target = .{ .existing = part.key }, .blocked = state };
        n += 1;
    };
    // Show one bounded, aligned target per gap, including on an empty GPT.
    for (t.parts[0..t.count], 0..) |slot, i| {
        if (slot != null) continue;
        var cursor = t.usable.first;
        while (t.gap(cursor)) |gap| {
            cursor = gap.last + 1;
            const start = std.mem.alignForward(u64, gap.first, 2048);
            if (start > gap.last or gap.last - start + 1 < model.free_esp_sectors) continue;
            const r: model.Range = .{ .first = start, .last = start + model.free_esp_sectors - 1 };
            choices[n] = .{ .slot = i, .target = .{ .free = r }, .max_mib = (gap.last - start + 1) / 2048, .blocked = "" };
            n += 1;
        }
        break;
    }
    if (n == 0) {
        error_text = "Create a blank partition in ZParted first.";
        return;
    }
    parent = selected;
    count = n;
    selected = 0;
    listed_fingerprint = snap.fingerprint;
    picking = true;
    secondary = false;
    error_text = "";
}
fn available() bool {
    return count != 0 and (if (picking) choices[selected].blocked.len == 0 else disks[selected].blocked.len == 0 or disks[selected].release_fat) and @import("../kernel/multiboot2.zig").uefi;
}
fn small(b: Rect) bool {
    return b.w < 572 or b.h < 380;
}
fn sizeDialog() void {
    if (page != .choose or !picking or choices[selected].target != .free) return;
    sizing = true;
    secondary = false;
    input.len = 0;
    error_text = "";
}
fn back() void {
    secondary = false;
    input.len = 0;
    error_text = "";
    if (sizing) {
        sizing = false;
        return;
    }
    switch (page) {
        .confirm => page = .review,
        .review => page = .choose,
        else => open(),
    }
}
fn notify(i: usize) void {
    stage = i;
    serial.serialWrite("[INSTALL-GUI] ");
    serial.serialWrite(stages[i]);
    serial.serialWrite("\n");
    draw(bounds);
    fb.flush();
}
fn formatProgress() void {
    notify(1);
}
fn copyProgress() void {
    notify(2);
}
fn verifyProgress() void {
    notify(3);
}

fn advance(b: Rect) void {
    if (secondary) return back();
    if (sizing) {
        const c = &choices[selected];
        const size = std.fmt.parseInt(u64, input.value(), 10) catch 0;
        if (size < 64 or size > c.max_mib) {
            error_text = fmt(&detail, "Enter 64 to {d} MiB", .{c.max_mib});
            return;
        }
        c.target.free.last = c.target.free.first + size * 2048 - 1;
        error_text = "";
        sizing = false;
        return;
    }
    error_text = "";
    switch (page) {
        .choose => {
            if (!available()) {
                error_text = "Choose an available target.";
                return;
            }
            const disk = &disks[if (picking) parent else selected];
            const d = block.findByName(disk.name()) orelse {
                error_text = "Disk removed. Refresh the list.";
                return;
            };
            if (d.registration != disk.id or block.totalSectors(d) != disk.sectors) {
                error_text = "Disk changed. Refresh the list.";
                return;
            }
            if (!picking and disk.release_fat) {
                fat32.installerUnmount(d) catch |err| {
                    error_text = fmt(&detail, "Cannot unmount FAT32: {s}", .{@errorName(err)});
                    return;
                };
                disk.release_fat = false;
                disk.blocked = "";
                serial.serialWrite("[INSTALL-GUI] Unmounted idle FAT32 for review.\n");
            }
            session.prepareTarget(d, if (picking) choices[selected].target else null) catch |err| {
                error_text = switch (err) {
                    error.UnsupportedGeometry, error.NoSpace => "Need space for FAT32 EFI and ext4 (48 MiB minimum).",
                    error.ProtectedDisk, error.Mounted => "System or mounted disk. Choose another device.",
                    else => fmt(&detail, "{s}: {s}", .{ session.step, @errorName(err) }),
                };
                return;
            };
            if (picking and (session.slot != choices[selected].slot or !std.mem.eql(u8, &listed_fingerprint, &session.snapshot.fingerprint))) {
                error_text = "Partition changed. Refresh the list.";
                return;
            }
            page = .review;
        },
        .review => {
            page = .confirm;
            input.len = 0;
        },
        .confirm => {
            if (!std.mem.eql(u8, input.value(), session.targetName())) {
                error_text = "Enter the exact target name to continue.";
                return;
            }
            page = .running;
            bounds = b;
            notify(0);
            session.execute(.{ .formatting = formatProgress, .copying = copyProgress, .verifying = verifyProgress }) catch |err| {
                page = .failed;
                const step = if (std.mem.eql(u8, session.step, "GPT")) session.report.step else session.step;
                error_text = if (err == error.PartitionNotEmpty) "PartitionNotEmpty - choose Unallocated to keep data." else fmt(&detail, "{s}: {s}", .{ step, @errorName(err) });
                serial.serialWrite("[INSTALL-GUI] Failed: ");
                serial.serialWrite(error_text);
                serial.serialWrite("\n");
                return;
            };
            page = .done;
            serial.serialWrite("[INSTALL-GUI] SHA-256 verified. Installation complete.\n");
        },
        .running => {},
        .done, .failed => open(),
    }
}
pub fn key(b: Rect, k: u8) void {
    if (small(b)) return;
    if (sizing) {
        switch (k) {
            27 => back(),
            '\r', '\n' => advance(b),
            kb.KEY_TAB, '\t', kb.KEY_LEFT, kb.KEY_RIGHT => secondary = !secondary,
            8, '0'...'9' => {
                input.key(k);
                error_text = "";
            },
            else => {},
        }
        return;
    }
    if (k == 's' and page == .choose) return sizeDialog();
    switch (k) {
        27 => back(),
        'p' => if (page == .choose) pickPartition() else if (page == .confirm) {
            input.key(k);
            error_text = "";
        },
        '\r', '\n' => advance(b),
        kb.KEY_TAB, '\t', kb.KEY_LEFT, kb.KEY_RIGHT => if (page == .confirm or page == .review or page == .choose) {
            secondary = !secondary;
        },
        kb.KEY_UP, kb.KEY_DOWN => if (page == .choose and count > 0) {
            selected = (selected + if (k == kb.KEY_DOWN) @as(usize, 1) else count - 1) % count;
            if (@import("../kernel/multiboot2.zig").uefi) error_text = "";
        },
        else => if (page == .confirm) {
            input.key(k);
            error_text = "";
        },
    }
}
fn list(b: Rect) ui.List {
    var l: ui.List = .{ .bounds = b.sub(22, 126, b.w - 44, b.h - 230), .height = 34 };
    l.reveal(selected);
    return l;
}
fn nextButton(b: Rect) Rect {
    return b.sub(b.w - 188, b.h - 56, 166, 34);
}
fn backButton(b: Rect) Rect {
    return b.sub(b.w - 312, b.h - 56, 112, 34);
}
pub fn click(b: Rect, x: i32, y: i32) void {
    if (small(b)) return;
    if (modal()) {
        const d = ui.Dialog.init(b);
        if (d.cancel.hit(x, y)) return back();
        if (d.ok.hit(x, y)) {
            secondary = false;
            advance(b);
        }
        return;
    }
    if (page == .choose and b.sub(22, b.h - 56, 180, 34).hit(x, y)) return if (picking) sizeDialog() else pickPartition();
    if (page == .choose) if (list(b).at(x, y)) |i| if (i < count) {
        selected = i;
        if (@import("../kernel/multiboot2.zig").uefi) error_text = "";
        return;
    };
    if (backButton(b).hit(x, y) and (page == .choose or page == .review)) return back();
    if (nextButton(b).hit(x, y)) {
        secondary = false;
        advance(b);
    }
}
fn currentLayout(bar: Rect) void {
    const s = &session.snapshot;
    bar.fill(ui.panel);
    if (s.health == .healthy) {
        const t = &s.tables[0];
        for (&t.parts, 0..) |slot, i| if (slot) |part| {
            const r = mapExtent(bar, part.key.range, s.sectors);
            if (r.w == 0) continue;
            var buf: [48]u8 = undefined;
            const esp = std.mem.eql(u8, t.entries[i][0..16], &partition.esp_type_guid);
            const label = if (esp) "ESP" else @tagName(part.fs);
            const bg: u32 = if (esp) 0xb2a2ff else ui.warning;
            r.sub(0, 0, @max(1, r.w - 2), r.h).fill(bg);
            r.sub(6, 0, r.w - 12, r.h).text(fmt(&buf, "p{d}  {s}", .{ i + 1, label }), ui.paper, bg);
        };
    } else if (s.health == .mbr) {
        for (s.legacy) |slot| if (slot) |range| {
            const r = mapExtent(bar, range, s.sectors);
            r.sub(0, 0, r.w - 1, r.h).fill(ui.warning);
            r.sub(6, 0, r.w - 12, r.h).text("MBR", ui.paper, ui.warning);
        };
    } else {
        bar.sub(10, 0, bar.w - 16, bar.h).text(if (s.health == .blank) "No partition table detected" else "Damaged or conflicting GPT", ui.muted, ui.panel);
    }
}

fn newLayout(bar: Rect, esp: model.Range, system: model.Range) void {
    const left = mapExtent(bar, esp, session.snapshot.sectors);
    const right = mapExtent(bar, system, session.snapshot.sectors);
    right.fill(ui.accent);
    right.sub(8, 0, right.w - 12, right.h).text("ext4 system", ui.paper, ui.accent);
    left.sub(0, 0, @max(1, left.w), left.h).fill(0xb2a2ff);
    left.sub(8, 0, left.w - 12, left.h).text("EFI FAT32", ui.paper, 0xb2a2ff);
}
pub fn draw(b: Rect) void {
    b.fill(ui.paper);
    if (small(b)) {
        b.text("F6  Zoom to install", ui.accent, ui.paper);
        return;
    }
    const creating = picking and choices[selected].target == .free;
    var buf: [128]u8 = undefined;
    const w = b.w - 44;
    const title: []const u8 = switch (page) {
        .choose => if (picking) "01    Choose a partition or unallocated space" else "01    Select a disk, then choose partition or erase disk",
        .review, .confirm => "02    Review the new layout",
        .running => "03    Installing Zirconium",
        .done => "Installation complete",
        .failed => "Installation stopped",
    };
    b.sub(22, 14, w, 24).text("ZIRCONIUM    /    UEFI SETUP", ui.accent, ui.paper);
    b.sub(22, 45, w, 28).text(title, ui.ink, ui.paper);
    b.sub(22, 79, w, 2).fill(ui.selected);
    switch (page) {
        .choose => {
            b.sub(22, 89, w, 28).text("Device                    Capacity         Status", ui.muted, ui.paper);
            const l = list(b);
            for (l.first..@min(count, l.first + l.capacity())) |i| {
                const row = l.row(i);
                const disk = &disks[if (picking) parent else i];
                const bg: u32 = if (i == selected) ui.selected else ui.panel;
                row.sub(0, 0, w, 32).fill(bg);
                if (i == selected) row.sub(0, 0, 4, 32).fill(ui.accent);
                if (picking) {
                    const c = choices[i];
                    if (c.target == .free) {
                        row.sub(10, 0, 196, 32).text("Unallocated", ui.ink, bg);
                        row.sub(208, 0, 132, 32).text(fmt(&buf, "{d} MiB", .{(c.target.free.last - c.target.free.first + 1) / 2048}), ui.ink, bg);
                        row.sub(344, 0, w - 350, 32).text(fmt(&buf, "New p{d} @ {d} MiB", .{ c.slot + 1, c.target.free.first / 2048 }), ui.accent, bg);
                        continue;
                    }
                    row.sub(10, 0, 196, 32).text(fmt(&buf, "{s}p{d}", .{ disk.name(), c.slot + 1 }), ui.ink, bg);
                    row.sub(208, 0, 132, 32).text(fmt(&buf, "{d} MiB", .{(c.target.existing.range.last - c.target.existing.range.first + 1) / 2048}), ui.ink, bg);
                    row.sub(344, 0, w - 350, 32).text(if (c.blocked.len != 0) c.blocked else "Must be zero-filled", if (c.blocked.len != 0) ui.muted else ui.accent, bg);
                    continue;
                }
                row.sub(10, 0, 196, 32).text(disk.name(), ui.ink, bg);
                row.sub(208, 0, 132, 32).text(fmt(&buf, "{d} MiB", .{disk.sectors / 2048}), ui.ink, bg);
                row.sub(344, 0, w - 350, 32).text(if (disk.release_fat) "FAT32 mounted" else if (disk.blocked.len == 0) "Whole disk" else disk.blocked, ui.muted, bg);
            }
        },
        .review, .confirm => {
            const range = session.plan.preview.parts[session.slot orelse 0].?.key.range;
            const root_range = session.plan.preview.parts[session.root_slot].?.key.range;
            const root_mib = (root_range.last - root_range.first + 1) / 2048;
            const esp_mib = (range.last - range.first + 1) / 2048;
            if (picking) {
                b.sub(22, 94, w, 26).text(fmt(&buf, "{s}  /  EFI {d} MiB + ext4 p{d} {d} MiB", .{ session.targetName(), esp_mib, session.root_slot + 1, root_mib }), ui.accent, ui.paper);
                const bar = b.sub(22, 130, w, 42);
                currentLayout(bar);
                newLayout(bar, range, root_range);
                b.sub(22, 184, w, 26).text(fmt(&buf, "{s} LBA {d} - {d}", .{ if (creating) @as([]const u8, "Use free space") else "Split selected partition", range.first, root_range.last }), ui.ink, ui.paper);
                b.sub(22, 214, w, 26).text("Other partitions and UEFI boot order stay unchanged.", ui.ink, ui.paper);
                b.sub(22, 244, w, 26).text("Boot from file: /EFI/ZIRCONIUM/BOOTX64.EFI", ui.muted, ui.paper);
            } else {
                b.sub(22, 94, w, 26).text(fmt(&buf, "Erase entire disk   /   {s}   /   {d} MiB", .{ session.name(), session.snapshot.sectors / 2048 }), ui.warning, ui.paper);
                const extra: i32 = if (b.h >= 510) 100 else 0;
                if (extra > 0) {
                    b.sub(22, 130, w, 24).text("Current layout    /    Partitions to remove", ui.muted, ui.paper);
                    currentLayout(b.sub(22, 160, w, 34));
                    b.sub(22, 202, w, 24).text("New layout", ui.muted, ui.paper);
                }
                const bar = b.sub(22, 130 + extra, w, 52);
                bar.fill(ui.panel);
                newLayout(bar, range, root_range);
                b.sub(22, 194 + extra, w, 26).text(fmt(&buf, "p1  FAT32 EFI  {d} MiB    /    p2  ext4 system  {d} MiB", .{ esp_mib, root_mib }), ui.ink, ui.paper);
                b.sub(22, 230 + extra, w, 26).text("All partitions and files on this disk will be lost.", ui.warning, ui.paper);
                b.sub(22, 258 + extra, w, 26).text("For dual boot go back and select Partition.", ui.muted, ui.paper);
            }
        },
        else => {
            b.sub(22, 90, w, 26).text(session.targetName(), ui.ink, ui.paper);
            const done = if (page == .done) stages.len else stage;
            b.sub(22, 122, w, 10).progress(@intCast(done), stages.len);
            for (stages, 0..) |text, i| {
                const r = b.sub(22, 148 + @as(i32, @intCast(i)) * 28, w, 26);
                r.sub(0, 0, 40, 26).text(if (i < done) "OK" else if (i == stage and page == .failed) "!" else if (i == stage) ">" else "-", ui.accent, ui.paper);
                r.sub(40, 0, w - 40, 26).text(if (picking and !creating and i == 0) "Check empty partition, write and verify GPT" else text, if (i <= done) ui.ink else ui.muted, ui.paper);
            }
            if (page == .done) b.sub(22, 265, w, 26).text(if (picking) "UEFI: Boot from file  /EFI/ZIRCONIUM/BOOTX64.EFI" else "Remove the installation media and reboot.", ui.accent, ui.paper);
            if (page == .failed) b.sub(22, 265, w, 26).text(if (session.report.started) "Partial writes possible. Check the disk before retrying." else if (std.mem.eql(u8, session.report.step, "Check empty partition")) "Cannot confirm an empty partition. No writes made." else "Stopped before writing to disk.", ui.warning, ui.paper);
        },
    }
    if (!modal()) b.sub(22, b.h - 86, w, 24).text(error_text, ui.warning, ui.paper);
    if (page == .running) return;
    if (page == .choose and creating) b.sub(22, b.h - 56, 180, 34).button("S  Size (MiB)", true, false);
    if (page == .choose and !picking) b.sub(22, b.h - 56, 180, 34).button("P  Partition", count > 0, false);
    if (page == .choose or page == .review) backButton(b).button(if (page == .choose and !picking) "Refresh" else "Back", true, secondary);
    const enabled = page != .choose or available();
    nextButton(b).button(switch (page) {
        .choose => if (picking) "Review" else if (count > 0 and disks[selected].release_fat) "Unmount & review" else "Erase & install",
        .review, .confirm => if (picking) "Confirm target" else "Confirm erase",
        else => "Disk list",
    }, enabled, !secondary and enabled);
    if (modal()) {
        const d = ui.Dialog.init(b);
        if (sizing) {
            d.draw(fmt(&buf, "EFI + ext4 size (64 to {d} MiB)", .{choices[selected].max_mib}), if (error_text.len > 0) error_text else "Includes 40 or 64 MiB for the EFI partition.", "Set size", secondary);
            input.draw(d.field);
            return;
        }
        d.draw(if (creating) fmt(&buf, "Create EFI + ext4? Type {s}", .{session.targetName()}) else if (picking) fmt(&buf, "Split for EFI + ext4? Type {s}", .{session.targetName()}) else fmt(&buf, "Erase & install? Type {s}", .{session.name()}), if (error_text.len != 0) error_text else if (creating) "Old data in these free sectors will be lost." else "This cannot be undone.", "Install", secondary);
        input.draw(d.field);
    }
}
