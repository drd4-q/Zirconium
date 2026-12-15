const std = @import("std");
const root = @import("root");
const config = @import("config");
const vga = root.vga;
const kb = @import("drivers/keyboard.zig");
const mouse = @import("drivers/mouse.zig");
const net = @import("net/mod.zig");
const vga_fb = @import("system/framebuffer.zig");

// Optional subsystems are wrapped in a comptime-selected struct: when the
// feature is off the branch that holds the @import is never analysed, so the
// module is not linked into the kernel at all.  The `gui` feature covers the
// window manager and the dillo browser, which is most of the framebuffer
// code.
const gui = if (config.features.gui) struct {
    const mod = @import("system/gui.zig");
    pub fn run() void {
        mod.run();
    }
} else struct {
    pub fn run() void {}
};

const kvm_prog = if (config.features.kvm) struct {
    const mod = @import("programs/kvm.zig");
    pub fn run(args: []const u8) void {
        mod.run(args);
    }
} else struct {
    pub fn run(args: []const u8) void {
        _ = args;
        vga.write("kvm: not built into this kernel\n");
    }
};

const dillo = if (config.features.gui) struct {
    const mod = @import("programs/dillo.zig");
    pub fn run(args: []const u8) void {
        mod.run(args);
    }
} else struct {
    pub fn run(args: []const u8) void {
        _ = args;
    }
};

const info = @import("programs/info.zig");
const fastfetch = @import("programs/fastfetch.zig");
const calc = @import("programs/calc.zig");
const color = @import("programs/color.zig");
const clock_mod = @import("programs/clock.zig");
const ping_mod = @import("programs/ping.zig");
const web = @import("programs/web.zig");
const netinfo = @import("programs/netinfo.zig");
const sysinfo = @import("programs/sysinfo.zig");
const mem_mod = @import("programs/mem.zig");
const fib = @import("programs/fib.zig");
const matrix = @import("programs/matrix.zig");
const lua_prog = if (config.features.lua) struct {
    const mod = @import("programs/lua.zig");
    pub fn run() void {
        mod.run();
    }
} else struct {
    pub fn run() void {}
};
const arp_cache = @import("net/arp_cache.zig");
const dhcp_mod = @import("net/dhcp.zig");
const dns_mod = @import("net/dns.zig");
const files = @import("programs/files.zig");
const screen_prog = @import("programs/screen.zig");
const console_prog = @import("programs/console.zig");
const nano_prog = @import("programs/nano.zig");
const vfs = @import("fs/vfs.zig");
const smp = @import("arch/smp.zig");
const acpi = @import("arch/acpi.zig");
const usb_prog = @import("programs/usb.zig");
const bt_prog = @import("programs/bt.zig");
const drm_prog = @import("programs/drm.zig");
const pci_prog = @import("programs/pci.zig");
const usb_drv = @import("drivers/usb.zig");
const klog = @import("system/kernel_log.zig");

const HISTORY_SIZE: usize = 16;
const CMD_MAX: usize = 128;
var history: [HISTORY_SIZE][CMD_MAX]u8 = undefined;
var history_len: [HISTORY_SIZE]usize = undefined;
var history_count: usize = 0;
var history_pos: i32 = -1;

const installed = @import("system/installed.zig");
const env = @import("system/env.zig");
const fat16 = @import("fs/fat16.zig");
const fat32 = @import("fs/fat32.zig");
const timer = @import("drivers/timer.zig");

/// A shell command: name plus a uniform handler that receives everything
/// typed after the name. This table is the single source of truth for both
/// dispatch and tab completion.
const CmdEntry = struct {
    name: []const u8,
    run: *const fn (args: []const u8) void,
    /// The feature this command needs.  A command whose feature is off is
    /// hidden from the help text and from tab completion, and says so if it
    /// is typed anyway.
    feature: ?config.Feature = null,
};

/// Is a command available in this build?
///
/// A command whose feature is switched off is not offered for tab completion
/// and is not listed in the help text; typing it anyway reaches the handler,
/// which says the feature is not built in.
fn commandEnabled(entry: CmdEntry) bool {
    const feature = entry.feature orelse return true;
    return config.featureEnabled(feature);
}

const command_table = [_]CmdEntry{
    .{ .name = "help", .run = printHelp },
    .{ .name = "info", .run = runInfo },
    .{ .name = "fastfetch", .run = fastfetch.run },
    .{ .name = "sysinfo", .run = runSysinfo },
    .{ .name = "mem", .run = runMem },
    .{ .name = "ps", .run = showPs },
    .{ .name = "clear", .run = cmdClear },
    .{ .name = "halt", .run = cmdHalt },
    .{ .name = "poweroff", .run = cmdPoweroff },
    .{ .name = "reboot", .run = cmdReboot },
    .{ .name = "calc", .run = runCalc },
    .{ .name = "color", .run = runColor },
    .{ .name = "clock", .run = runClock },
    .{ .name = "fib", .run = runFib },
    .{ .name = "matrix", .run = cmdMatrix },
    .{ .name = "lua", .run = cmdLua, .feature = .lua },
    .{ .name = "user", .run = cmdUser },
    .{ .name = "exec", .run = cmdExec },
    .{ .name = "save", .run = cmdSave },
    .{ .name = "ping", .run = ping_mod.run, .feature = .network },
    .{ .name = "net", .run = runNet, .feature = .network },
    .{ .name = "get", .run = web.run, .feature = .network },
    .{ .name = "dillo", .run = cmdDillo, .feature = .gui },
    .{ .name = "echo", .run = cmdEcho },
    .{ .name = "set", .run = cmdSet },
    .{ .name = "unset", .run = cmdUnset },
    .{ .name = "env", .run = cmdEnv },
    .{ .name = "mouse", .run = showMouse },
    .{ .name = "screen", .run = screen_prog.run },
    .{ .name = "console", .run = console_prog.run },
    .{ .name = "resolution", .run = cmdResolution },
    .{ .name = "zparted", .run = cmdZParted, .feature = .gui },
    .{ .name = "gui", .run = cmdGui, .feature = .gui },
    .{ .name = "dhcp", .run = runDhcp, .feature = .network },
    .{ .name = "arpcache", .run = runArpcache, .feature = .network },
    .{ .name = "nslookup", .run = cmdNslookup, .feature = .network },
    .{ .name = "smp", .run = showSmp, .feature = .smp },
    .{ .name = "usb", .run = runUsb, .feature = .usb },
    .{ .name = "bt", .run = bt_prog.run, .feature = .usb },
    .{ .name = "drm", .run = drm_prog.run },
    .{ .name = "pci", .run = pci_prog.run },
    .{ .name = "klog", .run = runKlog },
    .{ .name = "acpi", .run = showAcpi },
    .{ .name = "ls", .run = files.cmdLs },
    .{ .name = "cat", .run = files.cmdCat },
    .{ .name = "touch", .run = files.cmdTouch },
    .{ .name = "mkdir", .run = files.cmdMkdir },
    .{ .name = "rm", .run = files.cmdRm },
    .{ .name = "write", .run = files.cmdWrite },
    .{ .name = "append", .run = files.cmdAppend },
    .{ .name = "cd", .run = files.cmdCd },
    .{ .name = "cp", .run = files.cmdCopy },
    .{ .name = "hexdump", .run = files.cmdHexdump },
    .{ .name = "mkfs", .run = runMkfs },
    .{ .name = "mkgpt", .run = runMkgpt },
    .{ .name = "settings", .run = installed.command, .feature = .fat32 },
    .{ .name = "update", .run = runUpdate, .feature = .fat32 },
    .{ .name = "install", .run = runInstall, .feature = .fat32 },
    .{ .name = "lsblk", .run = runLsblk },
    .{ .name = "df", .run = runDf },
    .{ .name = "uptime", .run = runUptime },
    .{ .name = "mount", .run = runMount },
    .{ .name = "nano", .run = cmdNano },
    .{ .name = "vm", .run = kvm_prog.run, .feature = .kvm },
};

var cmd_buf: [CMD_MAX]u8 = undefined;

pub fn run() void {
    root.serial.serialWrite("[SHELL] run: enter\n");
    kb.init();
    root.serial.serialWrite("[SHELL] run: keyboard ready\n");
    if (config.features.fat32) installed.start(readLineEnhanced) catch |err| {
        root.serial.serialWrite("[SYSTEM] Settings unavailable: ");
        root.serial.serialWrite(@errorName(err));
        root.serial.serialWrite("\n");
    };
    if (config.boot_gui and config.features.gui) {
        root.serial.serialWrite("[GUI] Starting at boot\n");
        gui.run();
    }

    // Storage, USB, partitions, filesystems, and the logger are initialized
    // once by the kernel boot path before the shell is entered. The tick
    // (scheduler_ready) is enabled in main.zig before runAll(), so a task is
    // already preemptible by the time it gets here.

    vga.clear();
    printBanner();

    // The shell is the first thing an operator sees.  Report what the console
    // is actually drawing into, and whether the banner reached the LFB: a
    // working probe with zero flushes is a screen that stays black.
    {
        const fb = @import("system/framebuffer.zig");
        const gfx = @import("system/gfx/mod.zig");
        root.serial.serialWrite("[SHELL] console: fb_active=");
        root.serial.serialWrite(if (gfx.isFbActive()) "yes" else "no");
        root.serial.serialWrite(" verified=");
        root.serial.serialWrite(if (fb.verified) "yes" else "no");
        root.serial.serialWrite(" grid=");
        root.serial.serialWriteDec(vga.getCols());
        root.serial.serialWrite("x");
        root.serial.serialWriteDec(vga.getRows());
        root.serial.serialWrite(" flushes=");
        root.serial.serialWriteDec(fb.flush_count);
        root.serial.serialWrite(" bytes=");
        root.serial.serialWriteDec(fb.flushed_bytes);
        root.serial.serialWrite(" serial_mirror=");
        root.serial.serialWrite(if (gfx.serialConsole()) "on" else "off");
        root.serial.serialWrite("\n");
    }

    vga.setColor(.light_gray, .black);
    vga.write("  IRQ-based: keyboard (IRQ1), timer 100Hz (IRQ0/APIC)\n");
    if (net.hasNic()) {
        const nic_name = switch (net.active_nic) {
            .e1000 => "e1000",
            .rtl8169 => "RTL8168/8169",
            .usb_wifi => "USB Wi-Fi",
            .none => "none",
        };
        vga.write("  Network: ");
        vga.write(nic_name);
        vga.write(", IP: ");
        net.printIp(net.our_ip);
        vga.write(", GW: ");
        net.printIp(net.gateway_ip);
        vga.write("\n");
    } else {
        vga.write("  Network: none\n");
    }
    vga.setColor(.white, .black);

    vga.write("\n");

    if (config.features.fat32) {
        if (installed.autostart()) |line| execute(line);
    }
    while (true) {
        vga.setColor(.light_green, .black);
        // The prompt names the focused machine: this console supervises the
        // machines, and "which one am I talking to" is the first question.
        if (config.features.kvm and @import("vm/mod.zig").machineCount() > 0) {
            vga.write("zvm");
            vga.write("@");
            const focused = @import("vm/mod.zig").getMachine(@import("vm/mod.zig").focused());
            if (focused) |m| {
                vga.write(m.nameSlice());
            }
            vga.write("> ");
        } else {
            vga.write("zvm> ");
        }
        vga.setColor(.white, .black);
        // Mirror the prompt over serial: it is the handshake marker for
        // headless automation driving the console through QEMU stdio.
        root.serial.serialWrite("\n[SERIAL] zirc> ");

        const len = readLineEnhanced(&cmd_buf, CMD_MAX);
        if (len == 0) continue;

        historyPush(cmd_buf[0..len]);
        execute(cmd_buf[0..len]);
    }
}

/// The supervisor's banner.
///
/// This console belongs to the hypervisor, not to a guest: it is where the
/// machines are supervised, not where programs are run.  The machines the
/// ZVM brought up are listed underneath, because they are the point.
fn printBanner() void {
    vga.setColor(.light_cyan, .black);
    vga.write("  ____                _                   \n");
    vga.write(" |  _ \\  ___  ___ ___| |_ _  _ _ __ ___  \n");
    vga.write(" | | | |/ _ \\/ __/ _ \\  _| || | '_ ` _ \\ \n");
    vga.write(" | |_| |  __/ (_|  __/ | | || | | | | | |\n");
    vga.write(" |____/ \\___|\\___\\___|\\__|\\_,_|_| |_| |_|\n");
    vga.setColor(.white, .black);
    vga.write("\n  ZVM ");
    vga.write(config.kernel_version);
    vga.write(" - virtual machine monitor\n");
    vga.write("  Type 'help' for commands, 'vm' for the machines.\n\n");

    // The machines that came up.
    if (config.features.kvm) {
        const vm = @import("vm/mod.zig");
        if (vm.machineCount() > 0) {
            vga.setColor(.light_gray, .black);
            vga.write("  Machines:\n");
            var i: usize = 0;
            while (i < vm.machineCount()) : (i += 1) {
                const m = vm.getMachine(i) orelse continue;
                vga.write("    [");
                vga.writeDec(i);
                vga.write("] ");
                vga.write(m.nameSlice());
                vga.write("  ");
                if (m.guest_loaded) {
                    vga.setColor(.light_green, .black);
                    vga.write("guest loaded");
                } else {
                    vga.setColor(.light_red, .black);
                    vga.write("no guest");
                }
                vga.setColor(.light_gray, .black);
                vga.write("\n");
            }
            vga.write("\n");
        }
    }
}

const Stage = struct {
    command: []const u8 = "",
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    append: bool = false,
};

fn nextOperator(line: []const u8) usize {
    var quote: u8 = 0;
    for (line, 0..) |ch, i| {
        if (quote != 0) {
            if (ch == quote) quote = 0;
        } else switch (ch) {
            '"', 39 => quote = ch,
            '|', '<', '>' => return i,
            else => {},
        }
    }
    return line.len;
}

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and (value[0] == '"' or value[0] == 39) and value[value.len - 1] == value[0])
        return value[1 .. value.len - 1];
    return value;
}

fn parseStages(line: []const u8, stages: []Stage) !usize {
    var rest = line;
    var count: usize = 0;
    while (true) {
        if (count == stages.len) return error.TooManyStages;
        const stage = &stages[count];
        count += 1;
        const end = nextOperator(rest);
        stage.command = std.mem.trim(u8, rest[0..end], " \t");
        if (stage.command.len == 0) return error.MissingCommand;
        rest = rest[end..];
        while (rest.len != 0 and rest[0] != '|') {
            const input = rest[0] == '<';
            const append = std.mem.startsWith(u8, rest, ">>");
            rest = rest[if (append) @as(usize, 2) else 1..];
            const stop = nextOperator(rest);
            const path = unquote(std.mem.trim(u8, rest[0..stop], " \t"));
            if (path.len == 0) return error.MissingPath;
            if (input) {
                if (stage.input != null or count > 1) return error.ConflictingInput;
                stage.input = path;
            } else {
                if (stage.output != null) return error.ConflictingOutput;
                stage.output = path;
                stage.append = append;
            }
            rest = rest[stop..];
        }
        if (rest.len == 0) return count;
        if (stage.output != null) return error.ConflictingOutput;
        rest = rest[1..];
    }
}

// Output-only builtins run synchronously on the shell stack. The stream task
// feeds their snapshot to a potentially blocking pipe after capture ends.
var builtin_bytes: [65536]u8 = undefined;
var builtin_len: usize = 0;
var builtin_overflow = false;

fn captureBuiltin(bytes: []const u8) void {
    if (bytes.len > builtin_bytes.len - builtin_len) {
        builtin_overflow = true;
        return;
    }
    @memcpy(builtin_bytes[builtin_len..][0..bytes.len], bytes);
    builtin_len += bytes.len;
}

fn spawnStage(stage: *Stage, first: bool) !u32 {
    const sched = root.scheduler;
    const line = if (std.mem.startsWith(u8, stage.command, "exec ")) std.mem.trimStart(u8, stage.command[5..], " ") else stage.command;
    const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
    const name = line[0..end];
    const args = std.mem.trimStart(u8, line[end..], " ");
    var snapshot = false;
    if (eql(name, "cat")) {
        if (args.len > 0) {
            if (stage.input != null or !first) return error.ConflictingInput;
            stage.input = unquote(args);
        }
    } else {
        for ([_][]const u8{ "echo", "ls", "ps", "mem", "help", "env", "info", "uptime", "sysinfo", "calc", "fib", "hexdump", "lsblk" }) |builtin| {
            if (!eql(name, builtin)) continue;
            if (!first or stage.input != null) return error.UnusedInput;
            builtin_len = 0;
            builtin_overflow = false;
            vga.gfx_mod.capture = captureBuiltin;
            defer vga.gfx_mod.capture = null;
            for (command_table) |entry| {
                if (!eql(entry.name, name) or !commandEnabled(entry)) continue;
                entry.run(if (eql(name, "echo")) unquote(args) else args);
                snapshot = true;
                break;
            }
            if (builtin_overflow) return error.BuiltinOutputTooLarge;
            break;
        }
        if (!snapshot) {
            const path = resolveExecutablePath(name) orelse return error.CommandNotFound;
            return sched.spawnProgram(path, line);
        }
    }
    const id = try sched.spawnProgramImage(&@import("stream_bin").data, "stream");
    sched.tasks[id].personality = .native;
    if (snapshot) sched.tasks[id].fds[0] = .{ .snapshot = builtin_bytes[0..builtin_len] };
    return id;
}

fn runPipeline(line: []const u8) !void {
    const sched = root.scheduler;
    var stages: [8]Stage = @splat(.{});
    const count = try parseStages(line, &stages);
    var ids: [8]u32 = undefined;
    var created: usize = 0;
    errdefer for (ids[0..created]) |id| {
        const t = &sched.tasks[id];
        @import("kernel/fdtable.zig").closeAll(t);
        if (t.address_space) |space| space.destroy();
        t.address_space = null;
        t.state = .finished;
    };
    for (stages[0..count], 0..) |*stage, i| {
        const id = try spawnStage(stage, i == 0);
        ids[i] = id;
        created += 1;
        const t = &sched.tasks[id];
        if (vga.gfx_mod.terminal) |terminal| t.console_tty = terminal.id;
        if (i > 0) {
            const pipe = @import("kernel/pipe.zig").create(false) orelse return error.NoPipes;
            sched.tasks[ids[i - 1]].fds[1] = .{ .pipe = .{ .stream = pipe, .writer = true } };
            t.fds[0] = .{ .pipe = .{ .stream = pipe, .writer = false } };
        }
        if (stage.input) |path| {
            // Don't publish a file descriptor until open succeeds. The
            // error path closes every descriptor in this partially built task.
            const handle = vfs.open(path, .{ .read = true }) orelse return error.OpenInput;
            t.fds[0] = .{ .file = handle };
        }
        if (stage.output) |path| {
            const handle = vfs.open(path, .{ .read = false, .write = true, .create = true, .truncate = !stage.append, .append = stage.append }) orelse return error.OpenOutput;
            t.fds[1] = .{ .file = handle };
        }
    }
    // runTask returns when the last runnable or parked stage has exited.
    sched.runTask(ids[0]);
}

pub fn execute(cmd: []const u8) void {
    if (cmd.len == 0) return;

    // $KEY references are expanded once for the whole line, so both builtin
    // arguments and foreign program paths/args see environment values.
    const line = std.mem.trim(u8, expandVars(cmd), " \t");
    if (line.len == 0) return;

    if (nextOperator(line) < line.len) {
        runPipeline(line) catch |err| {
            vga.write("Pipeline failed: ");
            vga.write(@errorName(err));
            vga.putChar('\n');
        };
        return;
    }

    var cmd_end: usize = line.len;
    var args_start: usize = line.len;
    for (line, 0..) |ch, i| {
        if (ch == ' ') {
            cmd_end = i;
            args_start = i + 1;
            break;
        }
    }

    const name = line[0..cmd_end];
    const cmd_name = for ([_][2][]const u8{
        .{ "cls", "clear" },   .{ "wget", "get" },  .{ "video", "screen" },
        .{ "cpuinfo", "smp" }, .{ "lsusb", "usb" }, .{ "kvm", "vm" },
    }) |alias| {
        if (eql(name, alias[0])) break alias[1];
    } else name;
    const args = if (args_start < line.len) line[args_start..] else "";

    for (command_table) |entry| {
        if (eql(entry.name, cmd_name)) {
            if (!commandEnabled(entry)) {
                vga.write("Command disabled in kernel configuration.\n");
                return;
            }
            const terminal = vga.gfx_mod.terminal;
            defer vga.gfx_mod.terminal = terminal;
            if (terminal != null and (eql(cmd_name, "gui") or eql(cmd_name, "zparted"))) {
                vga.write("GUI is already open.\n");
                return;
            }
            if (eql(cmd_name, "matrix") or eql(cmd_name, "nano") or eql(cmd_name, "clock") or eql(cmd_name, "lua"))
                vga.gfx_mod.terminal = null;
            entry.run(args);
            return;
        }
    }

    // Not a builtin: try to execute it as a program from the filesystem.
    // The whole line is passed as the arg string so its first token stays
    // argv[0] for the spawned program.
    if (execFromPath(cmd_name, line)) return;

    vga.setColor(.light_red, .black);
    vga.write("  Unknown command: '");
    vga.write(cmd_name);
    vga.write("'\n");
    vga.setColor(.white, .black);
    vga.write("  Type 'help' for available commands.\n");
}

// Adapters for zero-argument program entry points.
fn runInfo(_: []const u8) void {
    info.run();
}
fn runSysinfo(_: []const u8) void {
    sysinfo.run();
}
fn runMem(_: []const u8) void {
    mem_mod.run();
}
fn runCalc(_: []const u8) void {
    calc.run();
}
fn runColor(_: []const u8) void {
    color.run();
}
fn runClock(_: []const u8) void {
    clock_mod.run();
}
fn runFib(_: []const u8) void {
    fib.run();
}
fn runNet(_: []const u8) void {
    netinfo.run();
}
fn runDhcp(_: []const u8) void {
    dhcp_mod.run();
}
fn runArpcache(_: []const u8) void {
    arp_cache.printCache();
}
fn runKlog(args: []const u8) void {
    if (eql(args, "flush")) {
        klog.flush();
        vga.write("  Kernel log flushed\n");
        return;
    }
    if (eql(args, "clear")) {
        if (klog.clear()) {
            vga.write("  Kernel log cleared\n");
        } else {
            vga.write("  Kernel log is not enabled\n");
        }
        return;
    }
    if (eql(args, "dump")) {
        if (klog.dump(4096) == 0) vga.write("  Kernel log is empty or unavailable\n");
        return;
    }

    vga.write("  Kernel log: ");
    vga.write(if (klog.isEnabled()) "enabled" else "disabled");
    vga.write("\n    File: ");
    vga.write(klog.path());
    vga.write("\n    Buffered: ");
    vga.writeDec(klog.bufferedBytes());
    vga.write(" bytes, dropped: ");
    vga.writeDec(klog.droppedBytes());
    vga.write(", write errors: ");
    vga.writeDec(klog.writeErrors());
    vga.write("\n");
}

fn runUsb(args: []const u8) void {
    if (eql(args, "debug on")) {
        usb_drv.setHidDebug(true);
        vga.write("  USB HID debug: ON (raw reports and decoded keys on serial)\n");
        root.serial.serialWrite("[USB-HID] debug=ON\n");
        return;
    } else if (eql(args, "debug off")) {
        usb_drv.setHidDebug(false);
        vga.write("  USB HID debug: OFF\n");
        root.serial.serialWrite("[USB-HID] debug=OFF\n");
        return;
    }

    // Dispatch helper matching eql(cmd_name, "usb") and eql(cmd_name, "lsusb")
    if (eql(args, "wifi")) {
        usb_prog.runWifi();
    } else if (eql(args, "storage") or eql(args, "disk")) {
        usb_prog.runStorage();
    } else if (eql(args, "serial")) {
        usb_prog.runSerial();
    } else if (eql(args, "hidpp") or eql(args, "2.4ghz")) {
        usb_prog.runHidpp();
    } else {
        usb_prog.run();
    }
}
fn runMount(args: []const u8) void {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    const kind = words.next() orelse return vfs.printMounts();
    const usage = "Usage: mount ext4 <device>  (read-only at /mnt/ext4)\n";
    const name = words.next() orelse return vga.write(usage);
    if (!std.mem.eql(u8, kind, "ext4") or words.next() != null) return vga.write(usage);
    const dev = @import("fs/blockdev.zig").findByName(name) orelse return vga.write("mount: device not found\n");
    const bytes = @import("fs/ext4.zig").mount(dev) catch |err| {
        vga.write("mount: ");
        vga.write(@errorName(err));
        return vga.write("\n");
    };
    vga.write("ext4 read-only at /mnt/ext4, bytes=");
    vga.writeDec(bytes);
    vga.write("\n");
}

fn runLsblk(_: []const u8) void {
    const blockdev = @import("fs/blockdev.zig");
    const partition = @import("fs/partition.zig");
    vga.write("NAME  TYPE/PARENT  SIZE (bytes)  MOUNTED  ACCESS\n");
    for (blockdev.devices[0..blockdev.device_count]) |dev| {
        vga.write(blockdev.name(dev));
        if (partition.getPartitionFromDev(dev)) |part| {
            vga.write("  part/");
            vga.write(blockdev.name(part.parent_dev));
        } else {
            vga.write("  disk");
        }
        vga.write("  ");
        vga.writeDec(blockdev.totalSectors(dev) *| dev.sector_size);
        vga.write(if (dev.retained) "  yes" else "  no");
        vga.write(if (dev.read_only) "  ro\n" else "  rw\n");
    }
}

fn runMkfs(args: []const u8) void {
    const blockdev = @import("fs/blockdev.zig");
    var words = std.mem.tokenizeAny(u8, args, " \t");
    const usage = "Usage: mkfs <device> [fat16|fat32] (see lsblk)\n";
    const name = words.next() orelse return vga.write(usage);
    const kind = words.next() orelse "fat16";
    const use_fat32 = std.ascii.eqlIgnoreCase(kind, "fat32");
    if ((!use_fat32 and !std.ascii.eqlIgnoreCase(kind, "fat16")) or words.next() != null)
        return vga.write(usage);
    if (use_fat32 and !config.features.fat32) return vga.write("mkfs: FAT32 support is disabled\n");
    const label = if (use_fat32) "FAT32" else "FAT16";
    const dev = blockdev.findByName(name) orelse {
        vga.write("mkfs: device not found\n");
        return;
    };
    (if (config.features.fat32 and use_fat32) fat32.checkFormat(dev) else fat16.checkFormat(dev)) catch |err| return printMkfsError(err, label);
    const registration = dev.registration;
    const sectors = blockdev.totalSectors(dev);
    vga.write("Format ");
    vga.write(name);
    vga.write(" as ");
    vga.write(label);
    vga.write(" (");
    vga.writeDec(sectors * dev.sector_size);
    vga.write(" bytes). Existing data will be lost. Type yes: ");
    if (!confirmDiskWrite()) {
        vga.write("mkfs: cancelled\n");
        return;
    }
    // Deferred polling can remove a USB drive and reuse its slot and name.
    const confirmed = blockdev.findByName(name) orelse return vga.write("mkfs: device changed\n");
    if (confirmed.registration != registration or blockdev.totalSectors(confirmed) != sectors)
        return vga.write("mkfs: device changed\n");
    (if (config.features.fat32 and use_fat32) fat32.format(confirmed) else fat16.format(confirmed)) catch |err| return printMkfsError(err, label);
    vga.write("mkfs: ");
    vga.write(label);
    vga.write(" format complete\n");
}

fn runUpdate(args: []const u8) void {
    if (config.features.fat32) @import("programs/update.zig").run(args, confirmDiskWrite);
}

var serial_line = false;
fn runInstall(args: []const u8) void {
    const in_gui = vga.gfx_mod.terminal != null;
    if (config.features.fat32 and config.features.gui and std.mem.trim(u8, args, " \t").len == 0 and
        (in_gui or !serial_line) and vga_fb.active and vga_fb.fb_width >= 600 and vga_fb.fb_height >= 460)
    {
        gui.mod.openInstaller(in_gui);
        if (!in_gui) {
            vga.clear();
            printBanner();
        }
        return;
    }
    if (config.features.fat32) @import("programs/install.zig").run(args, confirmDiskWrite);
}

fn runMkgpt(args: []const u8) void {
    const blockdev = @import("fs/blockdev.zig");
    const partition = @import("fs/partition.zig");
    const name = std.mem.trim(u8, args, " \t");
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null)
        return vga.write("Usage: mkgpt <disk> (see lsblk)\n");

    const dev = blockdev.findByName(name) orelse return vga.write("mkgpt: disk not found\n");
    partition.checkWriteEspGpt(dev) catch |err| return printMkgptError(err);
    const registration = dev.registration;
    const sectors = blockdev.totalSectors(dev);

    vga.write("Replace partition table on ");
    vga.write(name);
    vga.write(" (");
    vga.writeDec(sectors *| dev.sector_size);
    vga.write(" bytes) with one EFI System Partition. Existing partitions will be lost. Type yes: ");
    if (!confirmDiskWrite()) return vga.write("mkgpt: cancelled\n");

    const confirmed = blockdev.findByName(name) orelse return vga.write("mkgpt: disk changed\n");
    if (confirmed.registration != registration or blockdev.totalSectors(confirmed) != sectors)
        return vga.write("mkgpt: disk changed\n");
    const esp = partition.writeEspGpt(confirmed) catch |err| return printMkgptError(err);
    vga.write("mkgpt: EFI System Partition ready: ");
    vga.write(blockdev.name(&esp.block_dev));
    vga.write("\n");
}

fn printMkgptError(err: anyerror) void {
    vga.write(switch (err) {
        error.NotDisk => "mkgpt: select a whole disk\n",
        error.Mounted => "mkgpt: mounted filesystem overlaps the target\n",
        error.ReadOnly => "mkgpt: disk is read-only\n",
        error.UnsupportedGeometry => "mkgpt: unsupported disk geometry\n",
        error.NoPartitionSlot => "mkgpt: no free device slot for the ESP\n",
        error.WriteFailed => "mkgpt: write failed or timed out\n",
        error.FlushFailed => "mkgpt: cache flush failed or timed out\n",
        error.RescanFailed => "mkgpt: GPT written but partition rescan failed\n",
        else => unreachable,
    });
}

fn printMkfsError(err: anyerror, label: []const u8) void {
    if (err == error.UnsupportedGeometry) {
        vga.write("mkfs: unsupported ");
        vga.write(label);
        vga.write(" device geometry\n");
        return;
    }
    vga.write(switch (err) {
        error.Mounted => "mkfs: mounted filesystem overlaps the target\n",
        error.ReadOnly => "mkfs: device is read-only\n",
        error.WriteFailed => "mkfs: write failed or timed out\n",
        error.FlushFailed => "mkfs: cache flush failed or timed out\n",
        else => unreachable,
    });
}

fn confirmDiskWrite() bool {
    var input: [3]u8 = undefined;
    var len: usize = 0;
    while (true) {
        root.scheduler.pollDeferred();
        const ch = kb.pollKey() orelse serialPollKey() orelse {
            asm volatile ("hlt");
            continue;
        };
        switch (ch) {
            '\n', '\r', 0x1b => {
                vga.putChar('\n');
                return ch != 0x1b and len == input.len and eql(&input, "yes");
            },
            0x08 => if (len > 0) {
                len -= 1;
                vga.write("\x08 \x08");
            },
            0x20...0x7e => {
                if (len < input.len) input[len] = ch;
                len +|= 1;
                vga.putChar(ch);
            },
            else => {},
        }
    }
}

/// Use the ext4 superblock counters without scanning a multi-TiB volume.
fn runDf(_: []const u8) void {
    if (@import("fs/ext4.zig").usage()) |space_info| {
        vga.write("ext4 ");
        vga.write(space_info.path);
        vga.write("  total MiB: ");
        vga.writeDec(space_info.total >> 20);
        vga.write("  free MiB: ");
        vga.writeDec(space_info.free >> 20);
        vga.write("  free inodes: ");
        vga.writeDec(space_info.free_inodes);
        vga.write("\n");
        if (!fat16.isMounted()) return;
    }
    fat16.printInfo();
}

/// uptime — time since kernel boot from PIT ticks.
fn runUptime(_: []const u8) void {
    const ticks = timer.ticks;
    const total_secs = ticks / 100;
    const days = total_secs / 86400;
    const hours = (total_secs % 86400) / 3600;
    const mins = (total_secs % 3600) / 60;
    const secs = total_secs % 60;

    vga.write("  up ");
    if (days > 0) {
        vga.writeDec(days);
        vga.write(" days, ");
    }
    if (hours < 10) vga.putChar('0');
    vga.writeDec(hours);
    vga.putChar(':');
    if (mins < 10) vga.putChar('0');
    vga.writeDec(mins);
    vga.putChar(':');
    if (secs < 10) vga.putChar('0');
    vga.writeDec(secs);
    vga.write("  (");
    vga.writeDec(ticks);
    vga.write(" ticks)\n");
}

// Programs that take over the screen and return to a fresh banner on exit.
fn cmdLua(_: []const u8) void {
    if (!config.features.lua) {
        vga.write("lua: not built into this kernel\n");
        return;
    }
    lua_prog.run();
    vga.clear();
    printBanner();
}
fn cmdMatrix(_: []const u8) void {
    matrix.run();
    vga.clear();
    printBanner();
}
fn cmdDillo(args: []const u8) void {
    if (!config.features.gui) {
        vga.write("dillo: not built into this kernel\n");
        return;
    }
    dillo.run(args);
    if (vga.gfx_mod.terminal == null) {
        vga.clear();
        printBanner();
    }
}
fn cmdZParted(_: []const u8) void {
    if (config.features.gui) {
        gui.mod.runEditor();
        vga.clear();
        printBanner();
    }
}
fn cmdGui(_: []const u8) void {
    if (!config.features.gui) {
        vga.write("gui: not built into this kernel\n");
        return;
    }
    gui.run();
    vga.clear();
    printBanner();
}
fn cmdNano(args: []const u8) void {
    vga.clear();
    nano_prog.run(args);
    vga.clear();
    printBanner();
}

// System commands.
fn cmdClear(_: []const u8) void {
    vga.clear();
}

/// echo [-n] text... — print text; $KEY references are already expanded by
/// the time arguments reach this handler.
fn cmdEcho(args: []const u8) void {
    var rest = args;
    var newline = true;
    if (rest.len >= 2 and rest[0] == '-' and rest[1] == 'n') {
        newline = false;
        rest = rest[2..];
        while (rest.len > 0 and rest[0] == ' ') : (rest = rest[1..]) {}
    }
    vga.write(rest);
    if (newline) vga.putChar('\n');
}
fn cmdHalt(_: []const u8) void {
    klog.flush();
    vga.setColor(.light_red, .black);
    vga.write("\n  System halted.\n");
    root.serial.serialWrite("\n[BOOT] System halted by user.\n");
    klog.flush();
    while (true) {
        asm volatile ("cli; hlt");
    }
}
fn cmdReboot(_: []const u8) void {
    klog.flush();
    if (config.features.fat32 and installed.active and !fat32.sync()) return installed.report(error.FlushFailed);
    vga.setColor(.yellow, .black);
    vga.write("\n  Rebooting...\n");
    @import("arch/power.zig").reboot();
}

fn cmdPoweroff(_: []const u8) void {
    klog.flush();
    if (config.features.fat32 and installed.active and !fat32.sync()) return installed.report(error.FlushFailed);
    vga.write("Powering off...\n");
    @import("arch/power.zig").poweroff();
    vga.write("Firmware did not power off the machine.\n");
}

/// Spawn the compiled-in ring 3 test ELF and run it to completion.
fn cmdUser(_: []const u8) void {
    const sched = root.scheduler;
    const user_test_bin = @import("user_test_bin");
    vga.write("[SHELL] Spawning user-space ELF task...\n");
    if (sched.spawnProgramImage(&user_test_bin.data, "user_test")) |task_id| {
        sched.runTask(task_id);
    } else |err| {
        vga.write("[SHELL] Error: failed to spawn user task: ");
        vga.write(@errorName(err));
        vga.write("\n");
    }
}

/// Resolve a raw path/name against the VFS search paths and run it.
/// Returns false if it could not be resolved or spawned.
fn execFromPath(raw_path: []const u8, args: []const u8) bool {
    const resolved_path = resolveExecutablePath(raw_path) orelse {
        vga.setColor(.light_red, .black);
        vga.write("[SHELL] Error: file not found: ");
        vga.write(raw_path);
        vga.write("\n");
        vga.setColor(.white, .black);
        root.serial.serialWrite("[SHELL] file not found: ");
        root.serial.serialWrite(raw_path);
        root.serial.serialWrite("\n");
        return false;
    };
    return spawnAndRun(resolved_path, args);
}

/// Print the "Executing ..." banner, spawn a program image and run it to
/// completion. Shared by the exec command and bare-name execution.
fn spawnAndRun(path: []const u8, args: []const u8) bool {
    vga.setColor(.light_cyan, .black);
    vga.write("[SHELL] Executing ");
    vga.write(path);
    vga.write("...\n");
    vga.setColor(.white, .black);

    const sched = root.scheduler;
    const task_id = sched.spawnProgram(path, args) catch |err| {
        vga.setColor(.light_red, .black);
        vga.write("[SHELL] Error: failed to spawn '");
        vga.write(path);
        vga.write("': ");
        vga.write(@errorName(err));
        vga.write("\n");
        vga.setColor(.white, .black);
        root.serial.serialWrite("[SHELL] spawn failed: ");
        root.serial.serialWrite(path);
        root.serial.serialWrite(": ");
        root.serial.serialWrite(@errorName(err));
        root.serial.serialWrite("\n");
        return false;
    };
    if (vga.gfx_mod.terminal) |terminal| sched.tasks[task_id].console_tty = terminal.id;
    sched.runTask(task_id);
    if (vga.gfx_mod.terminal != null) {
        if (sched.exitCodeOf(task_id)) |code| {
            var buffer: [48]u8 = undefined;
            vga.write(std.fmt.bufPrint(&buffer, "\nProcess exited with status {d}\n", .{code}) catch unreachable);
        }
    }
    return true;
}

fn showPs(_: []const u8) void {
    const sched = root.scheduler;
    vga.setColor(.cyan, .black);
    vga.write("\n=== Tasks ===\n\n");
    vga.setColor(.white, .black);
    vga.write("  PID  STATE      ENTRY       TIME_LEFT\n");
    vga.write("  ─────────────────────────────────────\n");

    if (sched.task_count == 0) {
        vga.write("  No tasks registered\n\n");
        return;
    }

    var i: usize = 0;
    while (i < sched.task_count) : (i += 1) {
        const t = &sched.tasks[i];
        vga.write("  ");
        vga.writeDec(t.id);
        pad(4);
        switch (t.state) {
            .ready => vga.write("READY    "),
            .running => vga.write("RUNNING  "),
            .blocked => vga.write("BLOCKED  "),
            .finished => vga.write("FINISHED "),
        }
        vga.writeHexShort(t.entry_point);
        vga.write("   ");
        vga.writeDec(t.time_slice);
        vga.putChar('\n');
    }
    vga.write("\n  Total: ");
    vga.writeDec(sched.task_count);
    vga.write(" tasks, current: ");
    if (sched.current_task >= 0) {
        vga.writeDec(@intCast(sched.current_task));
    } else {
        vga.write("none");
    }
    vga.write("\n\n");
}

fn showSmp(_: []const u8) void {
    vga.setColor(.cyan, .black);
    vga.write("\n=== SMP / CPU ===\n\n");
    vga.setColor(.white, .black);
    vga.write("  CPUs (ACPI):   ");
    vga.writeDec(smp.cpuCount());
    vga.write("\n  BSP LAPIC ID:  ");
    vga.writeDec(smp.getLapicId());
    vga.write("\n  APs online:    ");
    vga.writeDec(smp.cpuOnline());
    vga.write("\n");

    var i: usize = 0;
    while (i < acpi.MAX_CPU) : (i += 1) {
        if (smp.online_flags[i]) {
            vga.write("  CPU #");
            vga.writeDec(i);
            vga.write(": ONLINE, idle ticks = ");
            vga.writeDec(smp.ap_ticks[i]);
            vga.write("\n");
        }
    }
    vga.write("\n");
}

fn pad(n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        vga.putChar(' ');
    }
}

fn showAcpi(_: []const u8) void {
    vga.setColor(.cyan, .black);
    vga.write("\n=== ACPI ===\n\n");
    vga.setColor(.white, .black);
    if (acpi.rsdp_address == 0) {
        vga.write("  RSDP: not found\n");
    } else {
        vga.write("  RSDP: 0x");
        vga.writeHexShort(acpi.rsdp_address);
        vga.write("\n  LAPIC base: 0x");
        vga.writeHexShort(@intCast(acpi.lapic_base));
        vga.write("\n");
    }
    var i: usize = 0;
    while (i < acpi.cpu_count) : (i += 1) {
        vga.write("  CPU ");
        vga.writeDec(i);
        vga.write(" LAPIC ID: ");
        vga.writeDec(acpi.lapic_ids[i]);
        vga.write("\n");
    }
    vga.write("\n");
}

fn showMouse(_: []const u8) void {
    // Drain pending xHCI/UHCI HID completions before reporting state.  The
    // interactive command may be invoked while the keyboard ring is empty,
    // and the mouse path must not depend on a prior keyboard poll.
    mouse.poll();

    vga.setColor(.cyan, .black);
    vga.write("\n  === Mouse Info ===\n\n");
    vga.setColor(.white, .black);

    if (!mouse.ready) {
        vga.write("  Mouse not initialized\n\n");
        return;
    }

    vga.write("  Position: (");
    if (mouse.mx < 0) {
        vga.putChar('-');
        vga.writeDec(@as(u64, @intCast(-mouse.mx)));
    } else {
        vga.writeDec(@as(u64, @intCast(mouse.mx)));
    }
    vga.write(", ");
    if (mouse.my < 0) {
        vga.putChar('-');
        vga.writeDec(@as(u64, @intCast(-mouse.my)));
    } else {
        vga.writeDec(@as(u64, @intCast(mouse.my)));
    }
    vga.write(")\n");

    vga.write("  Buttons: L=");
    vga.write(if (mouse.left_button) "ON" else "off");
    vga.write("  R=");
    vga.write(if (mouse.right_button) "ON" else "off");
    vga.write("  M=");
    vga.write(if (mouse.middle_button) "ON" else "off");
    vga.write("\n");

    vga.write("  Delta: dx=");
    if (mouse.dx < 0) {
        vga.putChar('-');
        vga.writeDec(@as(u64, @intCast(-mouse.dx)));
    } else {
        vga.writeDec(@as(u64, @intCast(mouse.dx)));
    }
    vga.write(" dy=");
    if (mouse.dy < 0) {
        vga.putChar('-');
        vga.writeDec(@as(u64, @intCast(-mouse.dy)));
    } else {
        vga.writeDec(@as(u64, @intCast(mouse.dy)));
    }
    vga.write("\n\n");
}

fn cmdResolution(args: []const u8) void {
    if (!vga.isFbActive()) {
        vga.setColor(.light_red, .black);
        vga.write("  Framebuffer not available. Only VGA text mode.\n");
        vga.setColor(.white, .black);
        return;
    }

    if (args.len == 0) {
        vga.setColor(.cyan, .black);
        vga.write("\n  === Resolution ===\n\n");
        vga.setColor(.white, .black);
        vga.write("  Boot mode: ");
        vga.writeDec(vga_fb.boot_width);
        vga.write("x");
        vga.writeDec(vga_fb.boot_height);
        vga.write("x");
        vga.writeDec(vga_fb.fb_bpp);
        vga.write("   (hardware mode, chosen in the boot menu)\n");
        vga.write("  Viewport:  ");
        vga.writeDec(vga_fb.fb_width);
        vga.write("x");
        vga.writeDec(vga_fb.fb_height);
        vga.write(" (");
        vga.writeDec(vga.getCols());
        vga.write("x");
        vga.writeDec(vga.getRows());
        vga.write(" chars)\n");
        if (vga_fb.viewport_scaled) {
            vga.setColor(.yellow, .black);
            vga.write("  Viewport is scaled inside the boot mode.\n");
            vga.setColor(.white, .black);
        }
        vga.write("\n  The kernel cannot reprogram the video mode at runtime, so\n");
        vga.write("  this only rescales the drawable viewport. Requests larger\n");
        vga.write("  than the boot mode are clamped. For a real mode change pick\n");
        vga.write("  another entry in the boot menu, then `screen info`.\n\n");
        vga.write("  Usage: resolution <width>x<height>\n");
        vga.write("  Examples:\n");
        vga.write("    resolution 640x480\n");
        vga.write("    resolution 800x600\n");
        vga.write("    resolution 1024x768\n\n");
        return;
    }

    const usage = "  Usage: resolution <width>x<height>\n";
    const sep = std.mem.indexOfAny(u8, args, "xX") orelse return vga.write(usage);
    const w = std.fmt.parseInt(u32, args[0..sep], 10) catch return vga.write(usage);
    const h = std.fmt.parseInt(u32, args[sep + 1 ..], 10) catch return vga.write(usage);
    if (w == 0 or h == 0) return vga.write(usage);

    if (config.features.fat32 and installed.active) {
        installed.saveResolution(w, h) catch |err| return installed.report(err);
    }
    vga.setResolution(w, h);
    const exact = vga_fb.fb_width == w and vga_fb.fb_height == h;
    if (exact) {
        vga.setColor(.light_green, .black);
    } else {
        vga.setColor(.yellow, .black);
    }
    vga.write("  Viewport: ");
    vga.writeDec(vga_fb.fb_width);
    vga.write("x");
    vga.writeDec(vga_fb.fb_height);
    vga.write(" (");
    vga.writeDec(vga.getCols());
    vga.write("x");
    vga.writeDec(vga.getRows());
    vga.write(" chars) inside ");
    vga.writeDec(vga_fb.boot_width);
    vga.write("x");
    vga.writeDec(vga_fb.boot_height);
    if (!exact) {
        vga.write("  [clamped to the boot mode]");
    }
    vga.write("\n");
    vga.setColor(.white, .black);
}

fn cmdNslookup(args: []const u8) void {
    if (args.len == 0) {
        vga.setColor(.light_red, .black);
        vga.write("  Usage: nslookup <hostname>\n");
        vga.setColor(.white, .black);
        return;
    }

    if (dns_mod.resolve(args)) |ip| {
        vga.setColor(.light_green, .black);
        vga.write("  ");
        vga.write(args);
        vga.write(" -> ");
        net.printIp(ip);
        vga.write("\n");
        vga.setColor(.white, .black);
    } else {
        vga.setColor(.light_red, .black);
        vga.write("  Failed to resolve ");
        vga.write(args);
        vga.write("\n");
        vga.setColor(.white, .black);
    }
}

var resolved_path_buf: [256]u8 = undefined;

fn resolveExecutablePath(raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len >= 200) return null;

    // 1. Direct path as provided
    if (vfs.stat(raw)) |st| {
        if (st.file_type != .directory) return raw;
    }

    // 2. Absolute paths skip the search-path prefixes below, but still get
    //    the ".exe" fallback in step 5 (e.g. /mnt/disk/jq -> jq.exe).

    // 3. Try /bin/<raw>
    const bin_prefix = "/bin/";
    @memcpy(resolved_path_buf[0..bin_prefix.len], bin_prefix);
    @memcpy(resolved_path_buf[bin_prefix.len..][0..raw.len], raw);
    const bin_len = bin_prefix.len + raw.len;
    const bin_cand = resolved_path_buf[0..bin_len];
    if (vfs.stat(bin_cand)) |st| {
        if (st.file_type != .directory) return bin_cand;
    }

    // 4. Try /mnt/disk/<raw>
    const disk_prefix = "/mnt/disk/";
    @memcpy(resolved_path_buf[0..disk_prefix.len], disk_prefix);
    @memcpy(resolved_path_buf[disk_prefix.len..][0..raw.len], raw);
    const disk_len = disk_prefix.len + raw.len;
    const disk_cand = resolved_path_buf[0..disk_len];
    if (vfs.stat(disk_cand)) |st| {
        if (st.file_type != .directory) return disk_cand;
    }

    // 5. If no extension, try with .exe
    var has_ext = false;
    for (raw) |ch| {
        if (ch == '.') has_ext = true;
    }
    if (!has_ext and raw.len + 4 < 200) {
        // Try <raw>.exe
        @memcpy(resolved_path_buf[0..raw.len], raw);
        @memcpy(resolved_path_buf[raw.len..][0..4], ".exe");
        const exe_cand = resolved_path_buf[0 .. raw.len + 4];
        if (vfs.stat(exe_cand)) |st| {
            if (st.file_type != .directory) return exe_cand;
        }

        // Try /bin/<raw>.exe
        @memcpy(resolved_path_buf[0..bin_prefix.len], bin_prefix);
        @memcpy(resolved_path_buf[bin_prefix.len..][0..raw.len], raw);
        @memcpy(resolved_path_buf[bin_prefix.len + raw.len ..][0..4], ".exe");
        const bin_exe_cand = resolved_path_buf[0 .. bin_prefix.len + raw.len + 4];
        if (vfs.stat(bin_exe_cand)) |st| {
            if (st.file_type != .directory) return bin_exe_cand;
        }

        // Try /mnt/disk/<raw>.exe
        @memcpy(resolved_path_buf[0..disk_prefix.len], disk_prefix);
        @memcpy(resolved_path_buf[disk_prefix.len..][0..raw.len], raw);
        @memcpy(resolved_path_buf[disk_prefix.len + raw.len ..][0..4], ".exe");
        const disk_exe_cand = resolved_path_buf[0 .. disk_prefix.len + raw.len + 4];
        if (vfs.stat(disk_exe_cand)) |st| {
            if (st.file_type != .directory) return disk_exe_cand;
        }
    }

    return null;
}

fn cmdExec(args: []const u8) void {
    if (args.len == 0) {
        vga.setColor(.light_red, .black);
        vga.write("  Usage: exec <path> [args...]\n");
        vga.setColor(.white, .black);
        return;
    }

    var path_end: usize = args.len;
    for (args, 0..) |ch, i| {
        if (ch == ' ') {
            path_end = i;
            break;
        }
    }
    _ = execFromPath(args[0..path_end], args);
}

fn cmdSave(args: []const u8) void {
    const path = if (args.len == 0) "/bin/user_test" else args;

    const user_test_bin = @import("user_test_bin");

    vga.setColor(.light_cyan, .black);
    vga.write("[SHELL] Saving user binary to ");
    vga.write(path);
    vga.write("...\n");
    vga.setColor(.white, .black);

    // Ensure parent directory exists
    var dir_end: usize = path.len;
    var i: usize = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/') {
            dir_end = i - 1;
            break;
        }
    }
    if (dir_end > 0) {
        _ = vfs.mkdir(path[0..dir_end]);
    }

    const handle = vfs.open(path, .{ .create = true, .truncate = true, .write = true }) orelse {
        vga.write("[SHELL] Error: failed to create file\n");
        return;
    };
    defer vfs.close(handle);

    const written = vfs.write(handle, &user_test_bin.data);
    vga.setColor(.green, .black);
    vga.write("[SHELL] Saved ");
    vga.writeDec(written);
    vga.write(" bytes\n");
    vga.setColor(.white, .black);
}

fn printHelp(_: []const u8) void {
    vga.write("Commands (Tab completes names)\n");
    const width = 12;
    const columns = @max(1, vga.getCols() / width);
    var column: usize = 0;
    for (command_table) |entry| {
        if (!commandEnabled(entry)) continue;
        vga.write(entry.name);
        if (column + 1 == columns) {
            vga.putChar('\n');
            column = 0;
        } else {
            for (entry.name.len..width) |_| vga.putChar(' ');
            column += 1;
        }
    }
    if (column != 0) vga.putChar('\n');
}

fn cmdSet(args: []const u8) void {
    if (args.len == 0) {
        cmdEnv("");
        return;
    }
    var eq_pos: ?usize = null;
    for (args, 0..) |ch, i| {
        if (ch == '=') {
            eq_pos = i;
            break;
        }
    }
    if (eq_pos == null) {
        vga.setColor(.light_red, .black);
        vga.write("  Usage: set KEY=VALUE\n");
        vga.setColor(.white, .black);
        return;
    }
    const ep = eq_pos.?;
    const key = args[0..ep];
    const val = args[ep + 1 ..];
    if (!env.set(key, val)) {
        vga.setColor(.light_red, .black);
        vga.write("  Environment full\n");
        vga.setColor(.white, .black);
    }
}

fn cmdUnset(args: []const u8) void {
    if (args.len == 0) {
        vga.setColor(.light_red, .black);
        vga.write("  Usage: unset KEY\n");
        vga.setColor(.white, .black);
        return;
    }
    env.unset(args);
}

fn cmdEnv(_: []const u8) void {
    var found = false;
    var i: usize = 0;
    while (i < env.maxEntries()) : (i += 1) {
        if (env.getAt(i)) |entry| {
            vga.setColor(.light_cyan, .black);
            vga.write("  ");
            vga.write(entry.key);
            vga.setColor(.white, .black);
            vga.write("=");
            vga.setColor(.yellow, .black);
            vga.write(entry.value);
            vga.setColor(.white, .black);
            vga.putChar('\n');
            found = true;
        }
    }
    if (!found) {
        vga.write("  No environment variables set\n");
    }
}

var expand_buf: [256]u8 = undefined;

/// Expand $KEY references using the environment table. `$` followed by a
/// non-name character is literal; unset names expand to nothing (sh rules).
/// The result lives in a static buffer and is valid until the next call.
fn expandVars(input: []const u8) []const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < input.len and out < expand_buf.len) {
        if (input[i] == '$' and i + 1 < input.len and isNameChar(input[i + 1])) {
            var j = i + 1;
            while (j < input.len and isNameChar(input[j])) : (j += 1) {}
            if (env.get(input[i + 1 .. j])) |value| {
                for (value) |ch| {
                    if (out >= expand_buf.len) break;
                    expand_buf[out] = ch;
                    out += 1;
                }
            }
            i = j;
        } else {
            expand_buf[out] = input[i];
            out += 1;
            i += 1;
        }
    }
    return expand_buf[0..out];
}

fn isNameChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or ch == '_';
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca != cb) return false;
    }
    return true;
}

fn historyPush(cmd: []const u8) void {
    if (cmd.len == 0) return;
    const idx = history_count % HISTORY_SIZE;
    const copy_len = @min(cmd.len, CMD_MAX - 1);
    @memcpy(history[idx][0..copy_len], cmd[0..copy_len]);
    history_len[idx] = copy_len;
    history_count += 1;
    history_pos = -1;
}

fn historyGet(idx: i32) ?[]const u8 {
    if (history_count == 0) return null;
    const total: i32 = @intCast(history_count);
    const max: i32 = @intCast(@min(history_count, HISTORY_SIZE));
    if (idx < 0 or idx >= max) return null;
    const raw = total - 1 - idx;
    const real: usize = @intCast(@as(u64, @intCast(raw)) % HISTORY_SIZE);
    return history[real][0..history_len[real]];
}

fn clearLine(len: usize) void {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        vga.putChar(0x08);
        vga.putChar(' ');
        vga.putChar(0x08);
    }
}

fn printStr(s: []const u8) void {
    for (s) |ch| {
        vga.putChar(ch);
    }
}

pub fn tabComplete(buf: []u8, len: usize) usize {
    if (len == 0) return len;
    const prefix = buf[0..len];

    var match_count: usize = 0;
    var last_match: []const u8 = "";
    for (command_table) |entry| {
        if (!commandEnabled(entry)) continue;
        const cmd = entry.name;
        if (cmd.len >= prefix.len and eql(cmd[0..prefix.len], prefix)) {
            match_count += 1;
            last_match = cmd;
        }
    }

    if (match_count == 0) return len;

    if (match_count == 1) {
        clearLine(len);
        const copy_len = @min(last_match.len, buf.len);
        @memcpy(buf[0..copy_len], last_match[0..copy_len]);
        printStr(last_match);
        return copy_len;
    }

    var common_len: usize = last_match.len;
    for (command_table) |entry| {
        if (!commandEnabled(entry)) continue;
        const cmd = entry.name;
        if (cmd.len >= prefix.len and eql(cmd[0..prefix.len], prefix)) {
            var k: usize = prefix.len;
            while (k < common_len and k < cmd.len) : (k += 1) {
                if (cmd[k] != last_match[k]) {
                    common_len = k;
                    break;
                }
            }
            if (cmd.len < common_len) common_len = cmd.len;
        }
    }

    if (common_len > prefix.len) {
        clearLine(len);
        const copy_len = @min(common_len, buf.len);
        @memcpy(buf[0..copy_len], last_match[0..copy_len]);
        printStr(buf[0..copy_len]);
        return copy_len;
    }

    vga.putChar('\n');
    for (command_table) |entry| {
        if (!commandEnabled(entry)) continue;
        const cmd = entry.name;
        if (cmd.len >= prefix.len and eql(cmd[0..prefix.len], prefix)) {
            vga.setColor(.light_cyan, .black);
            vga.write("  ");
            vga.write(cmd);
            vga.setColor(.white, .black);
            vga.write("  ");
        }
    }
    vga.putChar('\n');
    vga.setColor(.light_green, .black);
    vga.write("zig> ");
    vga.setColor(.white, .black);
    printStr(buf[0..len]);
    return len;
}

fn readLineEnhanced(buf: []u8, max_len: usize) usize {
    var pos: usize = 0;
    history_pos = -1;
    while (pos < max_len) {
        klog.service();
        // USB/HID/net polling used to run from the timer tick. It cannot: a
        // poll that spins on a hardware bit inside an ISR deadlocks the box,
        // because the tick that would release it needs interrupts on. The
        // shell loop is the right place - it is a normal, blocking context.
        root.scheduler.pollDeferred();
        // Keyboard first, serial console second: the latter lets tests and
        // remote users drive the shell through QEMU -serial stdio.
        const keyboard_char = kb.pollKey();
        const ch = keyboard_char orelse serialPollKey() orelse {
            asm volatile ("hlt");
            continue;
        };
        if (ch == '\n' or ch == '\r') {
            serial_line = keyboard_char == null;
            vga.putChar('\n');
            return pos;
        } else if (ch == 0x08) {
            if (pos > 0) {
                pos -= 1;
                vga.putChar(0x08);
                vga.putChar(' ');
                vga.putChar(0x08);
            }
        } else if (ch == kb.KEY_UP) {
            const max_hist: i32 = @intCast(@min(history_count, HISTORY_SIZE));
            if (history_pos < max_hist - 1) {
                history_pos += 1;
                const maybe_cmd = historyGet(history_pos);
                if (maybe_cmd) |cmd| {
                    clearLine(pos);
                    const copy_len = @min(cmd.len, max_len - 1);
                    @memcpy(buf[0..copy_len], cmd[0..copy_len]);
                    printStr(buf[0..copy_len]);
                    pos = copy_len;
                }
            }
        } else if (ch == kb.KEY_DOWN) {
            if (history_pos > 0) {
                history_pos -= 1;
                const maybe_cmd = historyGet(history_pos);
                if (maybe_cmd) |cmd| {
                    clearLine(pos);
                    const copy_len = @min(cmd.len, max_len - 1);
                    @memcpy(buf[0..copy_len], cmd[0..copy_len]);
                    printStr(buf[0..copy_len]);
                    pos = copy_len;
                }
            } else if (history_pos == 0) {
                history_pos = -1;
                clearLine(pos);
                pos = 0;
            }
        } else if (ch == kb.KEY_PAGE_UP) {
            // One console, one scrollback: the framebuffer and the VGA
            // text buffer used to keep separate histories, so this had to
            // branch on which one was live.
            vga.scrollBackText(vga.getRows() - 1);
        } else if (ch == kb.KEY_PAGE_DOWN) {
            vga.scrollForwardText(vga.getRows() - 1);
        } else if (ch == kb.KEY_TAB) {
            pos = tabComplete(buf, pos);
        } else if (ch >= 0x20 and ch < 0x7F) {
            buf[pos] = ch;
            pos += 1;
            vga.putChar(ch);
        }
    }
    return pos;
}

/// Serial counterpart of kb.pollKey(): translates CR to LF and DEL to
/// backspace so terminal clients behave like the PS/2 keyboard.
fn serialPollKey() ?u8 {
    const raw = @import("system/serial.zig").pollRead() orelse return null;
    return switch (raw) {
        '\r' => '\n',
        0x7F => 0x08,
        else => raw,
    };
}
