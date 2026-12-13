//! Per-task file descriptor table shared by the Linux and Win32 personalities.

const std = @import("std");
const task = @import("task.zig");
const vfs = @import("../fs/vfs.zig");
const vga = @import("../system/vga.zig");
const serial = @import("../system/serial.zig");
const pipes = @import("pipe.zig");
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
    t.cloexec[fd] = false;
    // Fork shares the underlying open description until its final close.
    const scheduler = @import("scheduler.zig");
    if (desc == .file or desc == .socket or desc == .pipe) {
        for (scheduler.tasks[0..scheduler.task_count]) |*owner| {
            for (owner.fds) |slot| {
                const other = slot orelse continue;
                if (desc == .file and other == .file and desc.file == other.file) return true;
                if (desc == .pipe and other == .pipe and desc.pipe.stream == other.pipe.stream and desc.pipe.writer == other.pipe.writer) return true;
                if (desc == .socket and other == .socket and desc.socket == other.socket) return true;
            }
        }
    }
    switch (desc) {
        .pipe => |end| end.close(),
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
        .snapshot => return -9,
        .pipe => |end| return if (end.writer) end.stream.write(buf) else -9,
        .console => {
            for (buf) |ch| putConsoleChar(t, ch);
            // Mirror program output to the serial log: it is the only way to see
            // it in the headless test harness.
            if (t.personality != .native) serial.serialWrite(buf);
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
        .snapshot => |bytes| {
            const n = @min(bytes.len, buf.len);
            @memcpy(buf[0..n], bytes[0..n]);
            t.fds[fd] = .{ .snapshot = bytes[n..] };
            return @intCast(n);
        },
        .pipe => |end| return if (!end.writer) end.stream.read(buf) else -9,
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
            if (!c.rx_ready and @import("scheduler.zig").interrupted()) return -4;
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
        if (t.signals.ready()) return if (count == 0) -4 else @intCast(count);
        const ch = kb.pollKey() orelse serialPollKey() orelse {
            @import("scheduler.zig").waitInput();
            continue;
        };
        if (ch == 3 and @import("signals.zig").interruptForeground()) continue;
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

pub fn makePipe(t: *task.Task, address: u64, flags: u64) isize {
    const access = @import("uaccess.zig");
    if (flags & ~@as(u64, pipes.cloexec | pipes.nonblock) != 0) return -22;
    const as = t.address_space orelse return -14;
    if (!access.validRange(address, 8) or !as.writablePair(address)) return -14;
    var ids: [2]usize = undefined;
    var found: usize = 0;
    for (t.fds, 0..) |slot, i| {
        if (slot != null) continue;
        ids[found] = i;
        found += 1;
        if (found == 2) break;
    }
    if (found != 2) return -24;
    const stream = pipes.create(flags & pipes.nonblock != 0) orelse return -23;
    for (ids, 0..) |fd, i| {
        t.fds[fd] = .{ .pipe = .{ .stream = stream, .writer = i == 1 } };
        t.cloexec[fd] = flags & pipes.cloexec != 0;
        _ = access.writeU32(address + i * 4, @intCast(fd));
    }
    return 0;
}

pub fn dup2(t: *task.Task, oldfd: usize, newfd: usize) isize {
    if (newfd >= task.MAX_FDS) return -9;
    const desc = get(t, oldfd) orelse return -9;
    if (oldfd == newfd) return @intCast(newfd);
    _ = close(t, newfd);
    t.fds[newfd] = desc;
    t.cloexec[newfd] = false;
    return @intCast(newfd);
}
