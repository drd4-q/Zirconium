//! VirtIO GPU scanout and optional VirGL acceleration over modern PCI.
const std = @import("std");
const root = @import("root");
const pci = @import("../pci.zig");
const tsc = @import("../../arch/tsc.zig");

const queue_size = 16;
const resource_id = 1;
const format_b8g8r8x8_unorm = 2;
const status_ack = 1;
const status_driver = 2;
const status_driver_ok = 4;
const status_features_ok = 8;
const fence_flag = 1;
const virgl_feature = 1;
const render_context_id = 1;
pub const vendor_id = 0x1AF4;
pub const device_id = 0x1050;

const ControlType = enum(u32) {
    get_display_info = 0x0100,
    resource_create_2d = 0x0101,
    set_scanout = 0x0103,
    resource_flush = 0x0104,
    transfer_to_host_2d = 0x0105,
    resource_attach_backing = 0x0106,
    context_create = 0x0200,
    context_destroy = 0x0201,
    context_attach_resource = 0x0202,
    transfer_from_host_3d = 0x0206,
    submit_3d = 0x0207,
    ok_no_data = 0x1100,
    ok_display_info = 0x1101,
    _,
};

const Common = extern struct {
    device_feature_select: u32,
    device_feature: u32,
    driver_feature_select: u32,
    driver_feature: u32,
    msix_config: u16,
    num_queues: u16,
    device_status: u8,
    config_generation: u8,
    queue_select: u16,
    queue_size: u16,
    queue_msix_vector: u16,
    queue_enable: u16,
    queue_notify_off: u16,
    queue_desc_low: u32,
    queue_desc_high: u32,
    queue_driver_low: u32,
    queue_driver_high: u32,
    queue_device_low: u32,
    queue_device_high: u32,
};

const Region = struct { address: u64, length: u32 };
const Capabilities = struct {
    common: Region,
    notify: Region,
    notify_multiplier: u32,
};

const Descriptor = extern struct { address: u64, len: u32, flags: u16, next: u16 };
const Available = extern struct { flags: u16, index: u16, ring: [queue_size]u16 };
const UsedElement = extern struct { id: u32, len: u32 };
const Used = extern struct { flags: u16, index: u16, ring: [queue_size]UsedElement };

pub const Rect = extern struct { x: u32 = 0, y: u32 = 0, width: u32, height: u32 };
const Header = extern struct {
    kind: ControlType,
    flags: u32 = 0,
    fence_id: u64 = 0,
    context_id: u32 = 0,
    padding: u32 = 0,
};
const Display = extern struct { rect: Rect, enabled: u32, flags: u32 };
const DisplayInfo = extern struct { header: Header, displays: [16]Display };
const ResourceCreate = extern struct { header: Header, id: u32, format: u32, width: u32, height: u32 };
const AttachBacking = extern struct {
    header: Header,
    id: u32,
    count: u32,
    address: u64,
    length: u32,
    padding: u32 = 0,
};
const SetScanout = extern struct { header: Header, rect: Rect, scanout: u32, id: u32 };
const Transfer = extern struct { header: Header, rect: Rect, offset: u64, id: u32, padding: u32 = 0 };
const Flush = extern struct { header: Header, rect: Rect, id: u32, padding: u32 = 0 };
const ContextCreate = extern struct {
    header: Header,
    name_length: u32,
    context_init: u32 = 0,
    name: [64]u8,
};
const ContextResource = extern struct { header: Header, id: u32, padding: u32 = 0 };
const TransferFromHost = extern struct {
    header: Header,
    box: extern struct { x: u32 = 0, y: u32 = 0, z: u32 = 0, width: u32 = 1, height: u32 = 1, depth: u32 = 1 },
    offset: u64 = 0,
    id: u32,
    level: u32 = 0,
    stride: u32,
    layer_stride: u32 = 0,
};

comptime {
    if (@sizeOf(Common) != 56 or @offsetOf(Common, "queue_desc_low") != 32 or
        @sizeOf(Header) != 24 or @sizeOf(DisplayInfo) != 408 or
        @sizeOf(AttachBacking) != 48 or @sizeOf(Transfer) != 56 or
        @sizeOf(ContextCreate) != 96 or @sizeOf(TransferFromHost) != 72)
        @compileError("invalid VirtIO GPU wire layout");
}

pub const Scanout = struct { address: usize, width: u32, height: u32, id: u32 };

var descriptors: [queue_size]Descriptor align(16) = undefined;
var available: Available align(2) = undefined;
var used: Used align(4) = undefined;
var request: [@sizeOf(ContextCreate)]u8 align(8) = undefined;
var response: DisplayInfo = undefined;
var common: *volatile Common = undefined;
var notify: *volatile u16 = undefined;
var next_index: u16 = 0;
var fence_id: u64 = 0;
var scanout: ?Scanout = null;
var queue_failed = false;
var virgl_negotiated = false;
var virgl_ready = false;
pub var accelerated_clears: u64 = 0;

pub fn supports(dev: *const pci.PciDevice) bool {
    return dev.vendor_id == vendor_id and dev.device_id == device_id;
}

fn readConfig(dev: *const pci.PciDevice, reg: u8) u32 {
    return pci.readConfig(dev.bus, dev.dev, dev.func, reg);
}

fn writeCommand(dev: *const pci.PciDevice, value: u16) void {
    // The upper half of this dword is PCI status (write-one-to-clear).
    pci.writeConfig(dev.bus, dev.dev, dev.func, 4, value);
}

fn discover(dev: *const pci.PciDevice) ?Capabilities {
    if (readConfig(dev, 4) & (1 << 20) == 0) return null;
    const command: u16 = @truncate(readConfig(dev, 4));
    writeCommand(dev, command & ~@as(u16, 6));
    defer writeCommand(dev, command);

    var common_region: ?Region = null;
    var notify_region: ?Region = null;
    var notify_multiplier: u32 = 0;
    var offset: u8 = @truncate(readConfig(dev, 0x34));
    // The list lives in conventional PCI config space. Bound the walk if a
    // device links a capability back to an earlier entry.
    for (0..48) |_| {
        if (offset < 0x40 or offset > 0xfc or offset & 3 != 0) break;
        const header = readConfig(dev, offset);
        const next: u8 = @truncate(header >> 8);
        const length: u8 = @truncate(header >> 16);
        const kind: u8 = @truncate(header >> 24);
        if (header & 0xff == 0x09 and (kind == 1 or kind == 2) and
            length >= 16 and @as(u16, offset) + length <= 256)
        {
            const bar: u8 = @truncate(readConfig(dev, offset + 4));
            const region_offset = readConfig(dev, offset + 8);
            const region_length = readConfig(dev, offset + 12);
            if (dev.barAddressRaw(bar)) |base| {
                const bar_size = pci.getBarSize(dev.bus, dev.dev, dev.func, bar);
                if (region_length != 0 and @as(u64, region_offset) + region_length <= bar_size and
                    base < (1 << 47) and base + region_offset + region_length <= (1 << 47))
                {
                    const region: Region = .{ .address = base + region_offset, .length = region_length };
                    if (kind == 1 and region_length >= @sizeOf(Common) and region.address & 3 == 0) {
                        common_region = region;
                    } else if (kind == 2 and length >= 20 and region_length >= 2) {
                        notify_region = region;
                        notify_multiplier = readConfig(dev, offset + 16);
                    }
                }
            }
        }
        offset = next;
    }
    return .{
        .common = common_region orelse return null,
        .notify = notify_region orelse return null,
        .notify_multiplier = notify_multiplier,
    };
}

fn reset() bool {
    common.device_status = 0;
    const start = tsc.read();
    const budget = @max(tsc.frequency, 2_000_000_000) / 10;
    while (common.device_status != 0) {
        if (tsc.read() -% start >= budget) return false;
        asm volatile ("pause");
    }
    return true;
}

fn setupQueue(caps: Capabilities) bool {
    if (!reset()) return false;
    common.device_status = status_ack;
    common.device_status = status_ack | status_driver;
    common.device_feature_select = 1;
    if (common.device_feature & 1 == 0) return false; // VIRTIO_F_VERSION_1
    common.device_feature_select = 0;
    const features = common.device_feature & virgl_feature;
    virgl_negotiated = features != 0;
    common.driver_feature_select = 0;
    common.driver_feature = features;
    common.driver_feature_select = 1;
    common.driver_feature = 1;
    common.device_status = status_ack | status_driver | status_features_ok;
    if (common.device_status & status_features_ok == 0) return false;

    if (common.num_queues < 2) return false;
    common.queue_select = 0; // controlq
    if (common.queue_size < queue_size or common.queue_enable != 0) return false;
    const notify_offset = @as(u64, common.queue_notify_off) * caps.notify_multiplier;
    const notify_address = caps.notify.address + notify_offset;
    if (notify_offset + 2 > caps.notify.length or notify_address & 1 != 0) return false;
    notify = @ptrFromInt(notify_address);

    descriptors = @splat(std.mem.zeroes(Descriptor));
    available = std.mem.zeroes(Available);
    available.flags = 1; // VIRTQ_AVAIL_F_NO_INTERRUPT
    used = std.mem.zeroes(Used);
    next_index = 0;
    queue_failed = false;
    common.queue_size = queue_size;
    const desc_addr: u64 = @intFromPtr(&descriptors);
    const avail_addr: u64 = @intFromPtr(&available);
    const used_addr: u64 = @intFromPtr(&used);
    common.queue_desc_low = @truncate(desc_addr);
    common.queue_desc_high = @truncate(desc_addr >> 32);
    common.queue_driver_low = @truncate(avail_addr);
    common.queue_driver_high = @truncate(avail_addr >> 32);
    common.queue_device_low = @truncate(used_addr);
    common.queue_device_high = @truncate(used_addr >> 32);
    common.queue_enable = 1;
    common.device_status = status_ack | status_driver | status_features_ok | status_driver_ok;
    return true;
}

fn submit(command: anytype, expected_type: ControlType, response_length: u32) bool {
    if (queue_failed) return false;
    var msg = command;
    // Completion of the descriptor then guarantees completion of the GPU
    // operation, including DMA from the backing store.
    fence_id +%= 1;
    const header: *Header = if (@TypeOf(msg) == Header) &msg else &msg.header;
    header.flags = fence_flag;
    header.fence_id = fence_id;
    const bytes = std.mem.asBytes(&msg);
    @memcpy(request[0..bytes.len], bytes);
    @memset(std.mem.asBytes(&response), 0);
    descriptors[0] = .{ .address = @intFromPtr(&request), .len = bytes.len, .flags = 1, .next = 1 };
    descriptors[1] = .{ .address = @intFromPtr(&response), .len = response_length, .flags = 2, .next = 0 };
    const slot = next_index % queue_size;
    available.ring[slot] = 0;
    asm volatile ("sfence" ::: .{ .memory = true });
    next_index +%= 1;
    @as(*volatile u16, &available.index).* = next_index;
    asm volatile ("mfence" ::: .{ .memory = true });
    notify.* = 0;

    const start = tsc.read();
    const budget = @max(tsc.frequency, 2_000_000_000) / 10;
    while (@as(*volatile u16, &used.index).* != next_index) {
        if (tsc.read() -% start >= budget) {
            // The device may still own the chain. Do not reuse it.
            queue_failed = true;
            root.serial.serialWrite("[VIRTIO-GPU] control queue timed out\n");
            return false;
        }
        asm volatile ("pause");
    }
    asm volatile ("lfence" ::: .{ .memory = true });
    if (used.ring[slot].id == 0 and used.ring[slot].len == response_length and
        response.header.kind == expected_type and response.header.flags & fence_flag != 0 and
        response.header.fence_id == fence_id) return true;
    root.serial.serialWrite("[VIRTIO-GPU] unexpected response to ");
    root.serial.serialWrite(@tagName(header.kind));
    root.serial.serialWrite(": 0x");
    root.serial.serialWriteHex(@backingInt(response.header.kind));
    root.serial.serialWrite("\n");
    return false;
}

fn runCommand(command: anytype) bool {
    return submit(command, .ok_no_data, @sizeOf(Header));
}

pub fn init(dev: *const pci.PciDevice) ?Scanout {
    const caps = discover(dev) orelse return null;
    if (!root.vmm.mapRange(caps.common.address, caps.common.length) or
        !root.vmm.mapRange(caps.notify.address, caps.notify.length)) return null;
    common = @ptrFromInt(caps.common.address);
    const command: u16 = @truncate(readConfig(dev, 4));
    writeCommand(dev, command | 0x406); // Memory, bus mastering, INTx disabled.
    var success = false;
    var backing: usize = 0;
    var pages: usize = 0;
    defer if (!success) {
        if (reset() and backing != 0) root.pmm.freePages(backing, pages);
        writeCommand(dev, command);
    };

    if (!setupQueue(caps)) return null;
    if (!submit(Header{ .kind = .get_display_info }, .ok_display_info, @sizeOf(DisplayInfo))) return null;
    const id: u32 = for (response.displays, 0..) |display, i| {
        if (display.enabled != 0 and display.rect.width >= 320 and display.rect.height >= 240)
            break @intCast(i);
    } else return null;
    const mode = response.displays[id].rect;
    const width: u32 = @min(mode.width, 3840);
    const height: u32 = @min(mode.height, 2160);
    const length = width * height * 4;
    pages = (@as(usize, length) + root.pmm.PAGE_SIZE - 1) / root.pmm.PAGE_SIZE;
    backing = root.pmm.allocPages(pages) orelse return null;
    const pixels: [*]u8 = @ptrFromInt(backing);
    @memset(pixels[0 .. pages * root.pmm.PAGE_SIZE], 0);

    if (!runCommand(ResourceCreate{
        .header = .{ .kind = .resource_create_2d },
        .id = resource_id,
        .format = format_b8g8r8x8_unorm,
        .width = width,
        .height = height,
    })) return null;
    if (!runCommand(AttachBacking{
        .header = .{ .kind = .resource_attach_backing },
        .id = resource_id,
        .count = 1,
        .address = backing,
        .length = length,
    })) return null;
    const rect: Rect = .{ .width = width, .height = height };
    if (!runCommand(SetScanout{
        .header = .{ .kind = .set_scanout },
        .rect = rect,
        .scanout = id,
        .id = resource_id,
    })) return null;

    const result: Scanout = .{ .address = backing, .width = width, .height = height, .id = id };
    if (!update(result, rect)) return null;
    scanout = result;
    if (virgl_negotiated) initVirgl(result);
    if (queue_failed) {
        scanout = null;
        return null;
    }
    success = true;
    return result;
}

fn submitVirgl(words: anytype) bool {
    // VirGL dword streams travel immediately after the VirtIO submit header.
    const count = words.len;
    const Submission = extern struct {
        header: Header,
        size: u32,
        padding: u32 = 0,
        stream: [count]u32,
    };
    return runCommand(Submission{
        .header = .{ .kind = .submit_3d, .context_id = render_context_id },
        .size = count * @sizeOf(u32),
        .stream = words,
    });
}

fn virglCommand(op: u8, object: u8, size: u16) u32 {
    return @as(u32, size) << 16 | @as(u32, object) << 8 | op;
}

fn initVirgl(output: Scanout) void {
    const label = "Zirconium";
    var name: [64]u8 = @splat(0);
    @memcpy(name[0..label.len], label);
    if (!runCommand(ContextCreate{
        .header = .{ .kind = .context_create, .context_id = render_context_id },
        .name_length = label.len,
        .name = name,
    })) return;
    defer if (!virgl_ready) {
        _ = runCommand(Header{ .kind = .context_destroy, .context_id = render_context_id });
        root.serial.serialWrite("[VIRTIO-GPU] VirGL clear verification failed; using texture uploads\n");
    };

    if (!runCommand(ContextResource{
        .header = .{ .kind = .context_attach_resource, .context_id = render_context_id },
        .id = resource_id,
    })) return;

    const surface_handle = 1;
    if (!submitVirgl([_]u32{
        virglCommand(1, 8, 5), // CREATE_OBJECT, SURFACE
        surface_handle,
        resource_id,
        format_b8g8r8x8_unorm,
        0,
        0,
        virglCommand(5, 0, 3), // SET_FRAMEBUFFER_STATE
        1,
        0,
        surface_handle,
    })) return;

    // A fence alone does not prove that the host renderer executed the
    // stream. Read back a nonzero pixel from the texture before enabling it.
    const probe_color = 0x003366bb;
    if (!submitClear(probe_color)) return;
    const read = runCommand(TransferFromHost{
        .header = .{ .kind = .transfer_from_host_3d, .context_id = render_context_id },
        .box = .{},
        .id = resource_id,
        .stride = output.width * 4,
    });
    const first_pixel: *volatile u32 = @ptrFromInt(output.address);
    const verified = read and first_pixel.* & 0x00ffffff == probe_color;
    first_pixel.* = 0;
    // Restore the black scanout whether the probe passed or failed.
    if (!update(output, .{ .width = output.width, .height = output.height }) or !verified) return;
    virgl_ready = true;
    root.serial.serialWrite("[VIRTIO-GPU] VirGL clear verified by texture readback\n");
}

fn normalized(channel: u8) u32 {
    const fraction = @as(f32, @floatFromInt(channel)) / 255.0;
    return @bitCast(fraction);
}

fn submitClear(color: u32) bool {
    return submitVirgl([_]u32{
        virglCommand(7, 0, 8), // CLEAR
        1 << 2, // first colour attachment
        normalized(@truncate(color >> 16)),
        normalized(@truncate(color >> 8)),
        normalized(@truncate(color)),
        0x3f800000, // alpha = 1.0f
        0, 0, 0, // depth and stencil (unused)
        0, // NOP keeps the request size a multiple of eight bytes.
    });
}

pub fn accelerationActive() bool {
    return scanout != null and virgl_ready and !queue_failed;
}

pub fn clear(color: u32) bool {
    const output = scanout orelse return false;
    if (!accelerationActive()) return false;
    const rect: Rect = .{ .width = output.width, .height = output.height };
    if (!submitClear(color) or !flushResource(rect)) {
        virgl_ready = false;
        root.serial.serialWrite("[VIRTIO-GPU] VirGL clear failed; using texture uploads\n");
        return false;
    }
    accelerated_clears +%= 1;
    return true;
}

fn flushResource(rect: Rect) bool {
    return runCommand(Flush{ .header = .{ .kind = .resource_flush }, .rect = rect, .id = resource_id });
}

fn update(output: Scanout, rect: Rect) bool {
    return runCommand(Transfer{
        .header = .{ .kind = .transfer_to_host_2d },
        .rect = rect,
        .offset = (@as(u64, rect.y) * output.width + rect.x) * 4,
        .id = resource_id,
    }) and flushResource(rect);
}

pub fn present(x: u32, y: u32, width: u32, height: u32) void {
    const output = scanout orelse return;
    if (!update(output, .{ .x = x, .y = y, .width = width, .height = height })) {
        scanout = null;
        root.vga.gfx_mod.setSerialConsole(true);
        root.serial.serialWrite("[VIRTIO-GPU] scanout failed; console mirrored to serial\n");
    }
}
