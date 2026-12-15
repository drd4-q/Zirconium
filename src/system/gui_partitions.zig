//! ZParted. All writes go through the confirmed operation executor.
const std = @import("std");
const ui = @import("gui_widgets.zig");
const Rect = ui.Rect;
const model = @import("../fs/partition_plan.zig");
const block = @import("../fs/blockdev.zig");
const partition = @import("../fs/partition.zig");
const nvme = @import("../drivers/nvme.zig");
const kb = @import("../drivers/keyboard.zig");
const config = @import("config");
const executor = @import("../fs/partition_apply.zig");
var outcome: [128]u8 = undefined;
var snapshot: model.Snapshot = undefined;
var plan: model.Plan = undefined;
var device: usize = 0;
var devices: usize = 0;
var name: [32]u8 = @splat(0);
var loaded = false;
var message: []const u8 = "";
const Row = struct {
    range: model.Range,
    slot: ?usize = null,
    legacy: bool = false,
    fn part(r: Row) ?model.Part {
        return if (r.slot) |i| plan.preview.parts[i] else null;
    }
    fn title(r: Row) []const u8 {
        if (r.legacy) return "MBR";
        const p = r.part() orelse return "Free";
        return switch (p.fs) {
            .unknown => "Unknown",
            .ext4 => "ext4",
            .empty => "Unformatted",
            .fat16 => "FAT16",
            .fat32 => "FAT32",
        };
    }
    fn esp(r: Row) bool {
        const slot = r.slot orelse return false;
        return std.mem.eql(u8, plan.preview.entries[slot][0..16], &partition.esp_type_guid);
    }
    fn color(r: Row) u32 {
        if (r.esp()) return 0xb2a2ff;
        const p = r.part() orelse return if (r.legacy) 0xeac288 else 0x9db1bb;
        return switch (p.fs) {
            .unknown => 0xedbf83,
            .ext4 => 0x73bbed,
            .empty => 0xc4adff,
            .fat16 => 0x89bff3,
            .fat32 => 0x70d9b0,
        };
    }
    fn mounted(r: Row) bool {
        for (snapshot.mounts[0..snapshot.nmounts]) |extent| if (r.range.overlaps(extent)) return true;
        return false;
    }
};
var rows: [257]Row = undefined;
var count: usize = 0;
var selected: usize = 0;
var first: usize = 0;
var pending: usize = 0;
const Focus = enum { disk, table, new, delete, fat16, fat32, label, gpt, primary, backup, undo, clear, apply, queue };
const actions = [_]Focus{ .new, .delete, .fat16, .fat32, .label, .gpt, .primary, .backup, .undo, .clear, .apply };
const captions = [_][]const u8{ "New", "Delete", "FAT16", "FAT32", "Label", "GPT", "Main", "Backup", "Undo", "Clear", "Apply" };
var focus: Focus = .disk;
var modal: ?Focus = null;
var input: ui.Input = .{};
var cancel = false;
var pending_label: ?model.Operation = null;
var prompt: [32]u8 = undefined;
var target: []const u8 = "";
pub fn inDialog() bool {
    return modal != null;
}
fn num(n: usize) i32 {
    return @intCast(n);
}
fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "?";
}
fn append(r: Row) void {
    rows[count] = r;
    count += 1;
}
noinline fn rebuild() void {
    count = 0;
    if (plan.ready) {
        const t = &plan.preview;
        for (&t.parts, 0..) |slot, i| if (slot) |p| {
            append(.{ .range = p.key.range, .slot = i });
        };
        var cursor: u64 = 0;
        while (t.gap(cursor)) |r| {
            append(.{ .range = r });
            cursor = r.last + 1;
        }
    } else if (snapshot.health == .mbr) {
        for (snapshot.legacy) |slot| if (slot) |r| {
            append(.{ .range = r, .legacy = true });
        };
    }
    std.mem.sortUnstable(Row, rows[0..count], {}, struct {
        fn less(_: void, a: Row, b: Row) bool {
            return a.range.first < b.range.first;
        }
    }.less);
    selected = @min(selected, count -| 1);
    pending = plan.len -| 1;
}
pub fn open() void {
    focus = .disk;
    modal = null;
    device = 0;
    reload();
}
fn reload() void {
    loaded = false;
    message = "No disks detected";
    count = 0;
    selected = 0;
    first = 0;
    pending = 0;
    var disks: [block.MAX_DEVICES]*block.BlockDevice = undefined;
    var n: usize = 0;
    for (block.devices[0..block.device_count]) |d| {
        if (partition.getPartitionFromDev(d) != null) continue;
        disks[n] = d;
        n += 1;
    }
    devices = n + if (config.features.nvme) nvme.unsupported_count else 0;
    if (devices == 0) return;
    device = @min(device, devices - 1);
    if (device >= n) {
        name = nvme.unsupported_4k[device - n];
        message = "Unsupported NVMe namespace (4K sectors)";
        return;
    }
    const d = disks[device];
    name = d.name;
    executor.inspect(d, &snapshot) catch |err| {
        message = @errorName(err);
        return;
    };
    var seed: model.Guid = undefined;
    std.mem.writeInt(u64, seed[0..8], @import("../arch/tsc.zig").read(), .little);
    std.mem.writeInt(u64, seed[8..16], d.registration, .little);
    plan.init(&snapshot, seed);
    loaded = true;
    message = "";
    rebuild();
}
fn enabled(a: Focus) bool {
    if (a == .disk or a == .table or a == .queue) return true;
    if (!loaded or snapshot.locked or snapshot.health == .unsupported) return false;
    switch (a) {
        .apply, .undo, .clear => return plan.len != 0,
        .gpt => return plan.len == 0 and snapshot.nmounts == 0,
        .primary, .backup => return plan.len == 0 and snapshot.nmounts == 0 and !plan.ready and snapshot.valid[if (a == .primary) 0 else 1],
        else => {},
    }
    if (!plan.ready or count == 0 or rows[selected].mounted()) return false;
    const r = rows[selected];
    if (a == .new) return r.slot == null and maxMiB(r) > 0;
    const p = r.part() orelse return false;
    return a == .delete or (p.fs != .unknown and p.fs != .ext4 and (a != .label or p.fs != .empty));
}
fn start(r: Row) u64 {
    return (r.range.first + 2047) & ~@as(u64, 2047);
}
fn maxMiB(r: Row) u64 {
    return ((r.range.last + 1) -| start(r)) / 2048;
}
fn diskName() []const u8 {
    return std.mem.sliceTo(&name, 0);
}
fn begin(a: Focus) void {
    if (!enabled(a)) return;
    message = "";
    switch (a) {
        .disk => {
            move(1);
            return;
        },
        .table, .queue => return,
        .undo => {
            plan.undo() catch |e| {
                message = @errorName(e);
                return;
            };
            rebuild();
            return;
        },
        .clear => {
            plan.clear();
            rebuild();
            return;
        },
        else => {},
    }
    pending_label = null;
    modal = a;
    cancel = false;
    input.len = 0;
    target = if (a == .apply or a == .gpt or a == .primary or a == .backup) diskName() else if (rows[selected].slot) |i| fmt(&prompt, "{s}p{d}", .{ diskName(), i + 1 }) else "";
}
noinline fn commit(a: Focus) !void {
    if (a != .new and a != .label and !std.mem.eql(u8, target, input.value())) return error.NameMismatch;
    if (pending_label != null and !std.mem.eql(u8, target, input.value())) return error.NameMismatch;
    if (a == .apply) {
        modal = null;
        focus = .table;
        var result: executor.Report = .{};
        executor.execute(diskName(), &plan, &result) catch |err| {
            if (result.started) reload();
            const state: []const u8 = if (result.started) "Partial write possible" else "No writes";
            message = if (result.slot == 0)
                fmt(&outcome, "{s} / {s}: {s}", .{ state, result.step, @errorName(err) })
            else
                fmt(&outcome, "{s} / {s} p{d}: {s}", .{ state, result.step, result.slot, @errorName(err) });
            @import("root").serial.serialWrite("[ZPARTED] ");
            @import("root").serial.serialWrite(message);
            @import("root").serial.serialWrite("\n");
            return;
        };
        reload();
        if (loaded) message = "Applied and verified";
        @import("root").serial.serialWrite("[ZPARTED] Applied and verified\n");
        return;
    }
    const op: model.Operation = pending_label orelse switch (a) {
        .gpt => .{ .fresh = plan.nextGuid() },
        .primary, .backup => .{ .recover = if (a == .primary) .primary else .backup },
        .new => blk: {
            const r = rows[selected];
            const size = try std.fmt.parseInt(u64, input.value(), 10);
            if (size == 0 or size > maxMiB(r)) return error.InvalidSize;
            const lba = start(r);
            break :blk .{ .create = .{ .guid = plan.nextGuid(), .range = .{ .first = lba, .last = lba + size * 2048 - 1 } } };
        },
        .delete => .{ .delete = rows[selected].part().?.key },
        .fat16, .fat32 => .{ .format = .{ .key = rows[selected].part().?.key, .fs = if (a == .fat16) .fat16 else .fat32 } },
        .label => blk: {
            if (input.len > 11) return error.LabelTooLong;
            var label: [11]u8 = @splat(' ');
            @memcpy(label[0..input.len], input.value());
            break :blk .{ .label = .{ .key = rows[selected].part().?.key, .text = label } };
        },
        else => unreachable,
    };
    if (a == .label and pending_label == null and plan.needsConfirmation(op)) {
        pending_label = op;
        input.len = 0;
        return;
    }
    try plan.push(op);
    rebuild();
    if (a == .new) for (rows[0..count], 0..) |r, i| {
        if (r.range.first == op.create.range.first) selected = i;
    };
    modal = null;
    message = "";
    focus = .table;
}
fn move(delta: i32) void {
    if (loaded) message = "";
    const index: *usize = switch (focus) {
        .disk => &device,
        .queue => &pending,
        else => &selected,
    };
    const len = switch (focus) {
        .disk => devices,
        .queue => if (loaded) plan.len else 0,
        else => count,
    };
    if (len == 0) return;
    if (focus == .disk and loaded and plan.len != 0) {
        message = "Undo or clear pending changes before switching disks";
        return;
    }
    index.* = @intCast(@mod(num(index.*) + delta, num(len)));
    if (focus == .disk) reload();
}
fn confirm() void {
    if (cancel) {
        modal = null;
        message = "";
        return;
    }
    commit(modal.?) catch |e| {
        message = @errorName(e);
    };
}
pub fn key(k: u8) void {
    if (modal != null) {
        switch (k) {
            27 => {
                modal = null;
                message = "";
            },
            '\n', '\r' => confirm(),
            '\t', kb.KEY_TAB, kb.KEY_LEFT, kb.KEY_RIGHT => cancel = !cancel,
            else => {
                input.key(k);
                message = "";
            },
        }
        return;
    }
    switch (k) {
        '\t', kb.KEY_TAB => {
            while (true) {
                focus = @fromBackingInt(@intCast((@as(usize, @backingInt(focus)) + 1) % (@backingInt(Focus.queue) + 1)));
                if (enabled(focus)) break;
            }
        },
        kb.KEY_LEFT, kb.KEY_UP => move(-1),
        kb.KEY_RIGHT, kb.KEY_DOWN => move(1),
        '\n', '\r' => begin(focus),
        'a' => begin(.apply),
        'n' => begin(.new),
        'g' => begin(.gpt),
        'u' => begin(.undo),
        'l' => begin(.label),
        kb.KEY_DELETE => begin(.delete),
        else => {},
    }
}
fn small(b: Rect) bool {
    return b.w < 572 or b.h < 380;
}
fn toolbar(b: Rect, i: usize) Rect {
    const w = @divTrunc(b.w - 20, num(actions.len));
    return b.sub(10 + num(i) * w, 46, w - 3, 28);
}
pub fn mapExtent(bar: Rect, range: model.Range, sectors: u64) Rect {
    const w: u128 = @intCast(bar.w);
    const left: i32 = @intCast(w * range.first / sectors);
    const right: i32 = @intCast(w * (range.last + 1) / sectors);
    return bar.sub(left, 0, right - left, bar.h);
}
fn segment(b: Rect, r: Row) Rect {
    return mapExtent(b.sub(10, 86, b.w - 20, 54), r.range, snapshot.sectors);
}
fn table(b: Rect) ui.List {
    var l: ui.List = .{ .bounds = b.sub(10, 180, b.w - 20, b.h - 320), .height = 24, .first = first };
    l.reveal(selected);
    first = l.first;
    return l;
}
fn queue(b: Rect) ui.List {
    return .{ .bounds = b.sub(10, b.h - 112, b.w - 20, 78), .height = 26, .first = pending -| 2 };
}
pub fn click(b: Rect, x: i32, y: i32) void {
    if (small(b)) return;
    if (modal != null) {
        const d = ui.Dialog.init(b);
        if (d.cancel.hit(x, y)) {
            cancel = true;
            confirm();
        } else if (d.ok.hit(x, y)) {
            cancel = false;
            confirm();
        }
        return;
    }
    if (b.sub(10, 8, b.w - 20, 30).hit(x, y)) {
        focus = .disk;
        move(if (x < b.x + 50) -1 else 1);
        return;
    }
    for (actions, 0..) |a, i| if (toolbar(b, i).hit(x, y) and enabled(a)) {
        focus = a;
        begin(a);
        return;
    };
    for (rows[0..count], 0..) |r, i| if (segment(b, r).hit(x, y)) {
        selected = i;
        focus = .table;
        return;
    };
    if (table(b).at(x, y)) |i| if (i < count) {
        selected = i;
        focus = .table;
    };
    if (queue(b).at(x, y)) |i| if (loaded and i < plan.len) {
        pending = i;
        focus = .queue;
    };
}
pub fn wheel(b: Rect, y: i32, delta: i32) void {
    if (modal != null or small(b)) return;
    focus = if (y >= b.y + b.h - 140) .queue else .table;
    move(delta);
}
fn columns(r: Rect, values: [5][]const u8, bg: u32, fg: u32) void {
    const offsets = [_]i32{ 10, @divTrunc(r.w * 27, 100), @divTrunc(r.w * 45, 100), @divTrunc(r.w * 64, 100), @divTrunc(r.w * 82, 100), r.w };
    for (values, 0..) |v, i| r.sub(offsets[i], 0, offsets[i + 1] - offsets[i] - 4, r.h).text(v, fg, bg);
}
fn sizeText(buf: []u8, r: model.Range) []const u8 {
    const sectors = r.last - r.first + 1;
    if (sectors < 2048) return fmt(buf, "{d} KiB", .{sectors / 2});
    return fmt(buf, "{d} MiB", .{sectors / 2048});
}
fn describe(buf: []u8, op: model.Operation) []const u8 {
    return switch (op) {
        .fresh => "Create empty GPT",
        .system_root => "Create ext4 system partition",
        .install_esp, .free_esp, .dedicated_esp => "Create EFI system partition",
        .recover => |c| fmt(buf, "Recover GPT from {s}", .{@tagName(c)}),
        .create, .delete => |k| fmt(buf, "{s}   LBA {d} - {d}", .{ @tagName(op), k.range.first, k.range.last }),
        .format => |f| fmt(buf, "Format {s}   LBA {d}", .{ @tagName(f.fs), f.key.range.first }),
        .label => |l| fmt(buf, "Label {s}   LBA {d}", .{ l.text, l.key.range.first }),
    };
}
pub fn draw(b: Rect) void {
    b.fill(ui.paper);
    if (small(b)) {
        b.text("F6  Zoom to edit partitions", ui.accent, ui.paper);
        return;
    }
    var buf: [128]u8 = undefined;
    var tmp: [64]u8 = undefined;
    const disk = b.sub(10, 8, b.w - 20, 30);
    disk.fill(ui.panel);
    disk.sub(0, 0, 36, 30).button("<", devices > 1, focus == .disk);
    disk.sub(disk.w - 36, 0, 36, 30).button(">", devices > 1, focus == .disk);
    const info = if (loaded) fmt(&buf, "{s}   {d} MiB   /   {s}   {s}", .{ diskName(), snapshot.sectors / 2048, if (plan.ready) @as([]const u8, "GPT") else @tagName(snapshot.health), if (snapshot.locked) @as([]const u8, "LOCKED") else "" }) else if (devices > 0) fmt(&buf, "{s}   {s}", .{ diskName(), message }) else message;
    disk.sub(48, 0, disk.w - 90, 30).text(info, ui.ink, ui.panel);
    for (actions, 0..) |a, i| toolbar(b, i).button(captions[i], enabled(a), focus == a and enabled(a));
    b.sub(10, 86, b.w - 20, 54).fill(ui.panel);
    if (count == 0) {
        const hint = if (!loaded) message else switch (snapshot.health) {
            .damaged, .divergent => "GPT conflict / CRC error. Choose Main, Backup or new GPT.",
            .unsupported => "Unsupported layout",
            else => "No partitions. Choose GPT to plan a new table.",
        };
        b.sub(22, 86, b.w - 44, 54).text(hint, ui.warning, ui.panel);
    }
    for (rows[0..count], 0..) |r, i| {
        const rect = segment(b, r);
        if (rect.w <= 0) continue;
        const color = r.color();
        rect.sub(0, 0, @max(1, rect.w - 2), 54).fill(color);
        rect.sub(5, 4, rect.w - 10, 22).text(if (r.esp()) "ESP" else r.title(), ui.paper, color);
        rect.sub(5, 26, rect.w - 10, 20).text(sizeText(&buf, r.range), ui.paper, color);
        if (i == selected) rect.sub(0, 55, @max(1, rect.w - 2), 4).fill(ui.accent);
    }
    const head = b.sub(10, 154, b.w - 20, 26);
    head.fill(ui.panel);
    columns(head, .{ "Device", "File system", "Label", "Size", "State" }, ui.panel, ui.muted);
    const list = table(b);
    for (first..@min(count, first + list.capacity())) |i| {
        const r = rows[i];
        const line = list.row(i);
        const bg: u32 = if (i == selected) ui.selected else ui.paper;
        line.fill(bg);
        line.sub(0, 4, 4, 16).fill(if (i == selected and focus == .table) ui.accent else r.color());
        const label: [11]u8 = if (r.part()) |p| p.label else @splat(' ');
        const id = if (r.slot) |slot| fmt(&buf, "{s}p{d}", .{ diskName(), slot + 1 }) else if (r.legacy) "MBR" else "Unallocated";
        const state: []const u8 = if (snapshot.locked) "Locked" else if (r.mounted()) "Mounted" else if (r.legacy) "Read only" else if (r.slot != null and (r.part().?.fs == .unknown or r.part().?.fs == .ext4)) "Delete only" else if (r.slot == null) "Free" else "Ready";
        columns(line, .{ id, r.title(), &label, sizeText(&tmp, r.range), state }, bg, ui.ink);
    }
    const q = queue(b);
    const title = b.sub(10, b.h - 140, b.w - 20, 28);
    title.fill(ui.panel);
    const len = if (loaded) plan.len else 0;
    title.sub(10, 0, title.w - 20, 28).text(fmt(&buf, "Pending operations  ({d})       A  Apply   /   U  Undo", .{len}), if (focus == .queue) ui.accent else ui.muted, ui.panel);
    for (q.first..@min(len, q.first + q.capacity())) |i| {
        const line = q.row(i);
        const bg: u32 = if (i == pending and focus == .queue) ui.selected else ui.paper;
        line.fill(bg);
        line.sub(10, 0, line.w - 16, line.h).text(fmt(&buf, "{d}.  {s}", .{ i + 1, describe(&tmp, plan.queue[i]) }), ui.ink, bg);
    }
    const status = if (modal != null) "Enter queue   Esc cancel" else if (message.len != 0) message else if (count > 0) fmt(&buf, "{d}/{d}   LBA {d} - {d}     Tab focus   Enter select   Esc exit", .{ selected + 1, count, rows[selected].range.first, rows[selected].range.last }) else "Tab focus   Arrows select   Enter confirm   Esc cancel";
    b.sub(10, b.h - 30, b.w - 20, 26).text(status, if (message.len != 0) ui.warning else ui.muted, ui.paper);
    if (modal) |a| {
        const d = ui.Dialog.init(b);
        const title_text = switch (a) {
            .apply => fmt(&buf, "Write {d} operations! Type {s}", .{ plan.len, target }),
            .new => fmt(&buf, "New unformatted   /   MiB (1 - {d})", .{maxMiB(rows[selected])}),
            .label => if (pending_label != null) fmt(&buf, "Change label   /   Type {s} to confirm", .{target}) else "Volume label   /   Up to 11 characters",
            else => fmt(&buf, "{s}   /   Type {s} to confirm", .{ if (a == .gpt) @as([]const u8, "Replace GPT") else @tagName(a), target }),
        };
        const hint = if (std.mem.eql(u8, message, "InvalidSize")) "Choose a size within the free space" else if (std.mem.eql(u8, message, "NameMismatch")) "Enter the exact device name shown above" else message;
        d.draw(title_text, if (a == .apply and hint.len == 0) "Data may be lost. This cannot be undone." else hint, if (a == .apply) "Apply" else "Queue", cancel);
        input.draw(d.field);
    }
}
