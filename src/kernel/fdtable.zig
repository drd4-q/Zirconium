//! Per-task file descriptor table shared by the Linux and Win32 personalities.

const std = @import("std");
const task = @import("task.zig");
const vfs = @import("../fs/vfs.zig");
const vga = @import("../system/vga.zig");
const serial = @import("../system/serial.zig");
const kb = @import("../drivers/keyboard.zig");

pub const STDIN: usize = 0;
pub const STDOUT: usize = 1;
pub const STDERR: usize = 2;

/// Serial counterpart of kb.pollKey() for console stdin: CR -> LF, DEL -> BS.
fn serialPollKey() ?u8 {
    const raw = @import("../system/serial.zig").pollRead() orelse return null;
    return switch (raw) {
        '\r' => '\n',
        0x7F => 0x08,
        else => raw,
    };
}

/// Install stdin/stdout/stderr. fd 3 is wired to the serial log, matching the
/// native ABI's convention so existing debug output keeps working.
pub fn initStdio(t: *task.Task) void {
    t.fds[STDIN] = .console;
    t.fds[STDOUT] = .console;
    t.fds[STDERR] = .console;
    if (task.MAX_FDS > 3) t.fds[3] = .serial;
}

pub fn alloc(t: *task.Task, desc: task.FileDesc) ?usize {
    var i: usize = 0;
    while (i < task.MAX_FDS) : (i += 1) {
        if (t.fds[i] == null) {
            t.fds[i] = desc;
            return i;
        }
    }
    return null;
}

pub fn get(t: *task.Task, fd: usize) ?task.FileDesc {
    if (fd >= task.MAX_FDS) return null;
    return t.fds[fd];
}

pub fn close(t: *task.Task, fd: usize) bool {
    const desc = get(t, fd) orelse return false;
    t.fds[fd] = null;
    // Fork shares the underlying open description until its final close.
    const scheduler = @import("scheduler.zig");
    if (desc == .file or desc == .socket) {
        for (scheduler.tasks[0..scheduler.task_count]) |*owner| {
            for (owner.fds) |slot| {
                const other = slot orelse continue;
                if (desc == .file and other == .file and desc.file == other.file) return true;
                if (desc == .socket and other == .socket and desc.socket == other.socket) return true;
            }
        }
    }
    switch (desc) {
        .file => |h| vfs.close(h),
        .socket => |c| @import("../net/tcp.zig").disconnect(c),
        // Directory descriptors own no kernel resources besides the inline
        // path buffer, which dies with the union.
        .dir => {},
        else => {},
    }
    return true;
}

pub fn closeAll(t: *task.Task) void {
    var i: usize = 0;
    while (i < task.MAX_FDS) : (i += 1) {
        _ = close(t, i);
    }
}

fn putConsoleChar(t: *const task.Task, ch: u8) void {
    if (t.console_tty) |id| {
        @import("../system/tty.zig").get(id).putChar(ch);
    } else {
        vga.putChar(ch);
    }
}

/// Returns bytes written, or a negative errno.
pub fn write(t: *task.Task, fd: usize, buf: []const u8) isize {
    const desc = get(t, fd) orelse return -9; // EBADF
    switch (desc) {
        .console => {
            for (buf) |ch| putConsoleChar(t, ch);
            // Mirror program output to the serial log: it is the only way to see
            // it in the headless test harness.
            serial.serialWrite(buf);
            return @intCast(buf.len);
        },
        .serial => {
            serial.serialWrite(buf);
            return @intCast(buf.len);
        },
        .file => |h| {
            const n = vfs.write(h, buf);
            return @intCast(n);
        },
        .socket => |c| {
            const tcp = @import("../net/tcp.zig");
            if (c.state != .established) return -107; // ENOTCONN
            tcp.send(c, buf);
            return @intCast(buf.len);
        },
        // Directories are read via getdents64, not write()/read().
        .dir => return -21, // EISDIR
    }
}

/// Returns bytes read, 0 on EOF, or a negative errno.
pub fn read(t: *task.Task, fd: usize, buf: []u8) isize {
    const desc = get(t, fd) orelse return -9; // EBADF
    switch (desc) {
        .console => return readConsole(t, buf),
        .serial => return 0,
        .file => |h| {
            const scheduler = @import("scheduler.zig");
            scheduler.disk_reader = scheduler.current_task;
            defer scheduler.disk_reader = -1;
            const n = vfs.read(h, buf);
            return @intCast(n);
        },
        .socket => |c| {
            if (buf.len == 0) return 0;
            @import("scheduler.zig").waitSocket(c);
            return @intCast(@import("../net/tcp.zig").receive(c, buf));
        },
        .dir => return -21, // EISDIR
    }
}

pub fn isTty(t: *task.Task, fd: usize) bool {
    const desc = get(t, fd) orelse return false;
    return switch (desc) {
        .console, .serial => true,
        else => false,
    };
}

pub fn seek(t: *task.Task, fd: usize, offset: u64) bool {
    const desc = get(t, fd) orelse return false;
    return switch (desc) {
        .file => |h| vfs.seek(h, offset),
        else => false,
    };
}

pub fn tell(t: *task.Task, fd: usize) u64 {
    const desc = get(t, fd) orelse return 0;
    return switch (desc) {
        .file => |h| h.offset,
        else => 0,
    };
}

pub fn readConsole(t: *task.Task, buf: []u8) isize {
    if (buf.len == 0) return 0;
    // Line-oriented like a tty in canonical mode: programs such as a
    // shell expect read() to return at the newline. Keyboard first,
    // serial console second (headless automation).
    var count: usize = 0;
    while (count < buf.len) {
        const ch = kb.pollKey() orelse serialPollKey() orelse {
            @import("scheduler.zig").waitInput();
            continue;
        };
        if (ch == '\n' or ch == '\r') {
            putConsoleChar(t, '\n');
            buf[count] = '\n';
            count += 1;
            break;
        }
        if (ch == 0x08) {
            if (count > 0) {
                count -= 1;
                putConsoleChar(t, 0x08);
                putConsoleChar(t, ' ');
                putConsoleChar(t, 0x08);
            }
            continue;
        }
        if (ch < 0x20 or ch >= 0x80) continue;
        buf[count] = ch;
        count += 1;
        putConsoleChar(t, ch);
    }
    return @intCast(count);
}
