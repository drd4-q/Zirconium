//! Persistent supervisor settings. Only the ESP selected by the bootloader
//! may supply a startup command. A live ISO never runs one from another disk.
const std = @import("std");
const root = @import("root");
const vga = root.vga;
const serial = root.serial;
const env = @import("env.zig");
const vfs = @import("../fs/vfs.zig");
const fat = @import("../fs/fat32.zig");
const net = @import("../net/mod.zig");
const fb = @import("framebuffer.zig");
const path = "/etc/zirconium.conf";
const eql = std.mem.eql;
const Settings = struct {
    hostname: [64]u8 = @splat(0),
    dhcp: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    command: [128]u8 = @splat(0),

    fn name(self: *const Settings) []const u8 {
        return std.mem.sliceTo(&self.hostname, 0);
    }

    fn line(self: *const Settings) []const u8 {
        return std.mem.sliceTo(&self.command, 0);
    }

    fn set(self: *Settings, key: []const u8, value: []const u8) !void {
        if (eql(u8, key, "hostname")) {
            if (value.len == 0 or value.len >= self.hostname.len or value[0] == '-' or value[value.len - 1] == '-') return error.InvalidHostname;
            for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidHostname;
            self.hostname = @splat(0);
            @memcpy(self.hostname[0..value.len], value);
        } else if (eql(u8, key, "network")) {
            if (!eql(u8, value, "static") and !eql(u8, value, "dhcp")) return error.ExpectedStaticOrDhcp;
            self.dhcp = eql(u8, value, "dhcp");
        } else if (eql(u8, key, "resolution")) {
            const x = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidResolution;
            self.width = try std.fmt.parseInt(u32, value[0..x], 10);
            self.height = try std.fmt.parseInt(u32, value[x + 1 ..], 10);
            if (self.width != 0 or self.height != 0) try checkMode(self.width, self.height);
        } else if (eql(u8, key, "autostart")) {
            if (value.len >= self.command.len) return error.CommandTooLong;
            for (value) |ch| if (!std.ascii.isPrint(ch)) return error.InvalidCommand;
            self.command = @splat(0);
            if (!eql(u8, value, "off")) @memcpy(self.command[0..value.len], value);
        } else return error.UnknownSetting;
    }

    fn render(self: *const Settings, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "hostname={s}\nnetwork={s}\nresolution={d}x{d}\nautostart={s}\n", .{
            self.name(), if (self.dhcp) "dhcp" else "static", self.width, self.height, self.line(),
        });
    }
};

pub var active = false;
var current: Settings = .{};

fn checkMode(w: u32, h: u32) !void {
    if (w < 320 or h < 200 or w > 16384 or h > 16384) return error.InvalidResolution;
}

const ext4 = @import("../fs/ext4.zig");
fn replaceVerified(name: []const u8, bytes: []const u8) !void {
    if (fat.bootRootId() != null) return ext4.replaceVerified(name, bytes);
    return fat.replaceVerified(name, bytes);
}
fn save(next: Settings) !void {
    var buf: [512]u8 = undefined;
    if (!eql(u8, current.name(), next.name())) {
        try replaceVerified("/etc/hostname", try std.fmt.bufPrint(&buf, "{s}\n", .{next.name()}));
    }
    try replaceVerified(path, try next.render(&buf));
    current = next;
    _ = env.set("HOSTNAME", current.name());
}

pub fn saveResolution(w: u32, h: u32) !void {
    try checkMode(w, h);
    var next = current;
    next.width = w;
    next.height = h;
    try save(next);
}

pub fn report(err: anyerror) void {
    vga.write("settings: ");
    vga.write(@errorName(err));
    vga.write("\n");
}

pub fn command(args: []const u8) void {
    if (!active) return vga.write("settings: boot the installed system first\n");
    if (args.len == 0) {
        var buf: [512]u8 = undefined;
        vga.write(current.render(&buf) catch unreachable);
        return;
    }
    const sep = std.mem.indexOfScalar(u8, args, ' ') orelse return vga.write("Usage: settings hostname|network|resolution|autostart <value>\n");
    var next = current;
    next.set(args[0..sep], std.mem.trim(u8, args[sep + 1 ..], " ")) catch |err| return report(err);
    save(next) catch |err| return report(err);
    vga.write("settings: saved. Reboot to apply all changes.\n");
}

pub fn autostart() ?[]const u8 {
    if (!active or current.line().len == 0) return null;
    return current.line();
}

const ReadLine = *const fn ([]u8, usize) usize;

fn wizard(read: ReadLine) !void {
    var next: Settings = .{};
    var buf: [128]u8 = undefined;
    vga.clear();
    vga.write("Zirconium first boot\n");
    inline for (.{ .{ "hostname", "Machine name [zirconium]: ", "zirconium" }, .{ "network", "Network dhcp/static [static]: ", "static" } }) |field| {
        while (true) {
            vga.write(field[1]);
            serial.serialWrite("[SETUP] " ++ field[1]);
            const n = read(&buf, buf.len);
            next.set(field[0], if (n == 0) field[2] else buf[0..n]) catch |err| {
                report(err);
                continue;
            };
            break;
        }
    }
    try save(next);
    serial.serialWrite("[SETUP] Saved\n");
}

pub fn start(read: ReadLine) !void {
    const id = fat.bootSystemId() orelse return;
    if (!fat.isMounted()) return error.SystemDiskMissing;
    const disk = fat.systemId() orelse return error.SystemDiskMissing;
    if (!eql(u8, &id, &disk)) return error.WrongDisk;
    _ = vfs.mkdir("/bin");
    _ = vfs.mkdir("/home");
    const source = if (fat.bootRootId()) |rid| blk: {
        try ext4.mountSystem(rid);
        _ = @import("kernel_log.zig").init(ext4.system_path);
        break :blk ext4.system_path;
    } else fat.mountPoint();
    if (!vfs.bindSubtrees(source, &.{ "/bin", "/home", "/etc" })) return error.BindFailed;
    _ = env.set("HOME", "/home");
    _ = env.set("PATH", "/bin");
    var buf: [512]u8 = undefined;
    const st = vfs.stat(path) orelse return error.MissingSettings;
    if (st.size > buf.len) return error.InvalidSettings;
    const data = blk: {
        const file = vfs.open(path, .{}) orelse return error.OpenFailed;
        defer vfs.close(file);
        const n = vfs.read(file, &buf);
        if (n != st.size) return error.ShortRead;
        break :blk buf[0..n];
    };
    if (eql(u8, data, "first-boot\n")) {
        try wizard(read);
    } else {
        var next: Settings = .{};
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const sep = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidSettings;
            try next.set(line[0..sep], line[sep + 1 ..]);
        }
        if (next.name().len == 0) return error.InvalidSettings;
        current = next;
    }
    active = true;
    _ = env.set("HOSTNAME", current.name());
    if (current.width != 0) vga.setResolution(current.width, current.height);
    serial.serialWrite("[SYSTEM] Host ");
    serial.serialWrite(current.name());
    serial.serialWrite(" viewport ");
    serial.serialWriteDec(fb.fb_width);
    serial.serialWrite("x");
    serial.serialWriteDec(fb.fb_height);
    serial.serialWrite(if (current.dhcp) " network dhcp\n" else " network static\n");
    if (current.dhcp and net.hasNic()) @import("../net/dhcp.zig").run();
}
