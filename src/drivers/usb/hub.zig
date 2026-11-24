const std = @import("std");
const root = @import("root");
const serial = root.serial;
const types = @import("types.zig");
const device = @import("device.zig");
const timer = @import("../timer.zig");

// USB 2.0 Hub Driver (USB 2.0 Spec Chapter 11)
// Enables power to downstream ports on internal/external USB hubs,
// resets connected peripherals, and triggers downstream enumeration.

pub const HUB_CLASS: u8 = 0x09;

// Hub Class Requests
pub const HUB_REQ_GET_STATUS: u8 = 0x00;
pub const HUB_REQ_CLEAR_FEATURE: u8 = 0x01;
pub const HUB_REQ_SET_FEATURE: u8 = 0x03;
pub const HUB_REQ_GET_DESCRIPTOR: u8 = 0x06;

// Port Feature Selectors
pub const PORT_FEAT_CONNECTION: u16 = 0;
pub const PORT_FEAT_ENABLE: u16 = 1;
pub const PORT_FEAT_SUSPEND: u16 = 2;
pub const PORT_FEAT_OVER_CURRENT: u16 = 3;
pub const PORT_FEAT_RESET: u16 = 4;
pub const PORT_FEAT_POWER: u16 = 8;
pub const PORT_FEAT_LOW_SPEED: u16 = 9;
pub const PORT_FEAT_C_CONNECTION: u16 = 16;
pub const PORT_FEAT_C_ENABLE: u16 = 17;
pub const PORT_FEAT_C_SUSPEND: u16 = 18;
pub const PORT_FEAT_C_OVER_CURRENT: u16 = 19;
pub const PORT_FEAT_C_RESET: u16 = 20;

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

pub fn makeSetPortFeaturePacket(port: u8, feature: u16) types.UsbSetupPacket {
    return types.UsbSetupPacket{
        .bmRequestType = 0x23, // Host-to-Device, Class, Other (Port)
        .bRequest = HUB_REQ_SET_FEATURE,
        .wValue = feature,
        .wIndex = @as(u16, port),
        .wLength = 0,
    };
}

pub fn makeClearPortFeaturePacket(port: u8, feature: u16) types.UsbSetupPacket {
    return types.UsbSetupPacket{
        .bmRequestType = 0x23,
        .bRequest = HUB_REQ_CLEAR_FEATURE,
        .wValue = feature,
        .wIndex = @as(u16, port),
        .wLength = 0,
    };
}

pub fn makeGetPortStatusPacket(port: u8) types.UsbSetupPacket {
    return types.UsbSetupPacket{
        .bmRequestType = 0xA3, // Device-to-Host, Class, Other (Port)
        .bRequest = HUB_REQ_GET_STATUS,
        .wValue = 0,
        .wIndex = @as(u16, port),
        .wLength = 4,
    };
}

pub fn makeGetHubDescriptorPacket(length: u16) types.UsbSetupPacket {
    return types.UsbSetupPacket{
        .bmRequestType = 0xA0, // Device-to-Host, Class, Device
        .bRequest = HUB_REQ_GET_DESCRIPTOR,
        .wValue = 0x2900, // Hub Descriptor (type 0x29)
        .wIndex = 0,
        .wLength = length,
    };
}

pub const HubPortInfo = struct {
    port: u8,
    connected: bool,
    enabled: bool,
    speed: types.UsbSpeed,
};

const ControlTransfer = *const fn (u8, u8, *const types.UsbSetupPacket, ?[]const u8, ?[]u8) bool;

pub fn readPort(addr: u8, maxp0: u8, transfer: ControlTransfer, p: u8) ?struct { status: u16, change: u16 } {
    const request = makeGetPortStatusPacket(p);
    var data: [4]u8 = @splat(0);
    if (!transfer(addr, maxp0, &request, null, &data)) return null;
    return .{
        .status = std.mem.readInt(u16, data[0..2], .little),
        .change = std.mem.readInt(u16, data[2..4], .little),
    };
}

pub fn resetDownstreamPort(addr: u8, maxp0: u8, transfer: ControlTransfer, p: u8) ?HubPortInfo {
    const reset = makeSetPortFeaturePacket(p, PORT_FEAT_RESET);
    if (!transfer(addr, maxp0, &reset, null, null)) return null;
    spinDelayMs(50);
    const clear = makeClearPortFeaturePacket(p, PORT_FEAT_C_RESET);
    if (!transfer(addr, maxp0, &clear, null, null)) return null;
    spinDelayMs(20);
    const status = readPort(addr, maxp0, transfer, p) orelse return null;
    return .{
        .port = p,
        .connected = (status.status & 1) != 0,
        .enabled = (status.status & 2) != 0,
        .speed = if ((status.status & (1 << 9)) != 0) .low else if ((status.status & (1 << 10)) != 0) .high else .full,
    };
}

/// Initialize a USB Hub: read hub descriptor, apply port power to all downstream ports,
/// and wait for power stabilization.
pub fn configureHubPorts(
    addr: u8,
    maxp0: u8,
    ctrl_transfer_fn: ControlTransfer,
    out_ports: []HubPortInfo,
    out_num_ports: ?*u8,
    out_think_time: ?*u8,
) usize {
    serial.serialWrite("[HUB] Querying Hub Descriptor for addr=");
    serial.serialWriteDec(addr);
    serial.serialWrite("...\n");

    var hub_desc: [16]u8 = @splat(0);
    const get_desc_pkt = makeGetHubDescriptorPacket(8);
    if (!ctrl_transfer_fn(addr, maxp0, &get_desc_pkt, null, hub_desc[0..8])) {
        serial.serialWrite("[HUB] Failed to read Hub Descriptor\n");
        return 0;
    }

    const num_ports = hub_desc[2];
    if (out_num_ports) |out| out.* = num_ports;
    // wHubCharacteristics bits 6:5 are the TT think time: 0 = 8 full-speed
    // bit times, 1 = 16, 2 = 24, 3 = 32.  The xHCI wants the same three-bit
    // value in the hub's slot context and uses it to space the split
    // transactions for the devices below the hub (Linux's
    // xhci_update_hub_device() reads it the same way).
    const hub_chars: u16 = @as(u16, hub_desc[3]) | (@as(u16, hub_desc[4]) << 8);
    const think_time: u8 = @intCast((hub_chars >> 5) & 0x3);
    if (out_think_time) |out| out.* = think_time;
    const pwr_good_time: u32 = @as(u32, hub_desc[5]) * 2; // bPwrOn2PwrGood is in 2ms units

    serial.serialWrite("[HUB] Found ");
    serial.serialWriteDec(num_ports);
    serial.serialWrite(" downstream ports, power-on delay: ");
    serial.serialWriteDec(pwr_good_time);
    serial.serialWrite(" ms\n");

    // Power on all downstream ports
    var p: u8 = 1;
    while (p <= num_ports and p <= out_ports.len) : (p += 1) {
        const pwr_pkt = makeSetPortFeaturePacket(p, PORT_FEAT_POWER);
        if (!ctrl_transfer_fn(addr, maxp0, &pwr_pkt, null, null)) {
            serial.serialWrite("[HUB] Port ");
            serial.serialWriteDec(p);
            serial.serialWrite(": SET POWER failed\n");
        }
    }

    // Power stabilization delay (mandatory on real hardware: VBUS ramp + device pullup)
    const delay = @max(pwr_good_time, 100);
    spinDelayMs(delay);
    // Some external hubs report bPwrOn2PwrGood conservatively and need a
    // little extra time before their downstream pull-ups become visible.
    if (delay < 250) spinDelayMs(250 - delay);

    var connected_count: usize = 0;
    p = 1;
    while (p <= num_ports and p <= out_ports.len) : (p += 1) {
        const status = readPort(addr, maxp0, ctrl_transfer_fn, p) orelse continue;
        if ((status.change & 1) != 0) {
            const clear = makeClearPortFeaturePacket(p, PORT_FEAT_C_CONNECTION);
            if (!ctrl_transfer_fn(addr, maxp0, &clear, null, null)) continue;
        }
        if ((status.status & 1) == 0) continue;
        serial.serialWrite("[HUB] Port ");
        serial.serialWriteDec(p);
        serial.serialWrite(": device connected, issuing reset...\n");
        const info = resetDownstreamPort(addr, maxp0, ctrl_transfer_fn, p) orelse continue;
        out_ports[connected_count] = info;
        connected_count += 1;
    }

    return connected_count;
}
