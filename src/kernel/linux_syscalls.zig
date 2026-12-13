//! Linux x86-64 syscall ABI.
//!
//! Entered from `syscall_entry_64` (see arch/isr.S) for tasks whose personality
//! is `.linux`. Call numbers follow the Linux x86-64 table so unmodified static
//! binaries (musl, Zig's freestanding-linux output) run as-is.
//!
//! Argument registers: rdi, rsi, rdx, r10, r8, r9. Return value in rax, errors
//! as negative errno. Note r10 (not rcx) is the 4th argument: `syscall`
//! clobbers rcx with the return address.

const std = @import("std");
const root = @import("root");
const vga = root.vga;
const serial = @import("../system/serial.zig");
const isr = @import("../arch/isr.zig");
const msr = @import("../arch/msr.zig");
const scheduler = @import("scheduler.zig");
const task = @import("task.zig");
const signals = @import("signals.zig");
const pipes = @import("pipe.zig");
const fdtable = @import("fdtable.zig");
const pmm = @import("pmm.zig");
const vmm = @import("vmm.zig");
const vfs = @import("../fs/vfs.zig");
const timer = @import("../drivers/timer.zig");
const uaccess = @import("uaccess.zig");

// Linux x86-64 call numbers (arch/x86/entry/syscalls/syscall_64.tbl)
const SYS_read: u64 = 0;
const SYS_write: u64 = 1;
const SYS_open: u64 = 2;
const SYS_close: u64 = 3;
const SYS_stat: u64 = 4;
const SYS_fstat: u64 = 5;
const SYS_lstat: u64 = 6;
const SYS_poll: u64 = 7;
const SYS_lseek: u64 = 8;
const SYS_mmap: u64 = 9;
const SYS_mprotect: u64 = 10;
const SYS_munmap: u64 = 11;
const SYS_brk: u64 = 12;
const SYS_kill: u64 = 62;
const SYS_rt_sigreturn: u64 = 15;
const SYS_rt_sigaction: u64 = 13;
const SYS_rt_sigprocmask: u64 = 14;
const SYS_ioctl: u64 = 16;
const SYS_writev: u64 = 20;
const SYS_access: u64 = 21;
const SYS_pipe: u64 = 22;
const SYS_select: u64 = 23;
const SYS_dup: u64 = 32;
const SYS_dup2: u64 = 33;
const SYS_nanosleep: u64 = 35;
const SYS_getpid: u64 = 39;
const SYS_socket: u64 = 41;
const SYS_connect: u64 = 42;
const SYS_sendto: u64 = 44;
const SYS_recvfrom: u64 = 45;
const SYS_clone: u64 = 56;
const SYS_fork: u64 = 57;
const SYS_vfork: u64 = 58;
const SYS_wait4: u64 = 61;
const SYS_execve: u64 = 59;
const SYS_exit: u64 = 60;
const SYS_uname: u64 = 63;
const SYS_fcntl: u64 = 72;
const SYS_getdents: u64 = 78;
const SYS_getcwd: u64 = 79;
const SYS_chdir: u64 = 80;
const SYS_readlink: u64 = 89;
const SYS_gettimeofday: u64 = 96;
const SYS_sysinfo: u64 = 99;
const SYS_getuid: u64 = 102;
const SYS_getgid: u64 = 104;
const SYS_geteuid: u64 = 107;
const SYS_getegid: u64 = 108;
const SYS_setpgid: u64 = 109;
const SYS_getppid: u64 = 110;
const SYS_getpgrp: u64 = 111;
const SYS_getpgid: u64 = 121;
const SYS_sigaltstack: u64 = 131;
const SYS_arch_prctl: u64 = 158;
const SYS_gettid: u64 = 186;
const SYS_futex: u64 = 202;
const SYS_getdents64: u64 = 217;
const SYS_set_tid_address: u64 = 218;
const SYS_clock_gettime: u64 = 228;
const SYS_exit_group: u64 = 231;
const SYS_openat: u64 = 257;
const SYS_newfstatat: u64 = 262;
const SYS_faccessat: u64 = 269;
const SYS_pselect6: u64 = 270;
const SYS_ppoll: u64 = 271;
const SYS_set_robust_list: u64 = 273;
const SYS_dup3: u64 = 292;
const SYS_pipe2: u64 = 293;
const SYS_prlimit64: u64 = 302;
const SYS_getrandom: u64 = 318;
const SYS_rseq: u64 = 334;
const SYS_faccessat2: u64 = 439;

// Native Zirconium syscall numbers for backwards compatibility
const SYS_native_socket: u64 = 70;
const SYS_native_connect: u64 = 71;
const SYS_native_send: u64 = 72;
const SYS_native_recv: u64 = 73;

// errno values we return
const ENOENT: isize = -2;
const EBADF: isize = -9;
const ENOMEM: isize = -12;
const EFAULT: isize = -14;
const EINVAL: isize = -22;
const ENOSYS: isize = -38;
const ENOTTY: isize = -25;
const ERANGE: isize = -34;

const AT_FDCWD: i64 = -100;

const ARCH_SET_FS: u64 = 0x1002;
const ARCH_GET_FS: u64 = 0x1003;

/// Returns true when the syscall was handled (including with an error).
pub fn dispatch(frame: *isr.InterruptFrame, t: *task.Task) void {
    const nr = frame.rax;
    const a1 = frame.rdi;
    const a2 = frame.rsi;
    const a3 = frame.rdx;
    const a4 = frame.r10;

    switch (nr) {
        SYS_read => {
            const buf = uaccess.userSlice(a2, a3) orelse return ret(frame, EFAULT);
            ret(frame, fdtable.read(t, @intCast(a1), buf));
        },
        SYS_write => {
            const buf = uaccess.userSliceConst(a2, a3) orelse return ret(frame, EFAULT);
            ret(frame, fdtable.write(t, @intCast(a1), buf));
        },
        SYS_writev => ret(frame, sysWritev(t, a1, a2, a3)),
        SYS_open => ret(frame, sysOpenat(t, AT_FDCWD, a1, a2)),
        SYS_openat => ret(frame, sysOpenat(t, @bitCast(a1), a2, a3)),
        SYS_close => {
            if (fdtable.close(t, @intCast(a1))) ret(frame, 0) else ret(frame, EBADF);
        },
        SYS_lseek => ret(frame, sysLseek(t, a1, a2, a3)),
        SYS_stat, SYS_lstat => ret(frame, sysStat(a1, a2)),
        SYS_newfstatat => ret(frame, sysStat(a2, a3)),
        SYS_fstat => ret(frame, sysFstat(t, a1, a2)),
        SYS_access, SYS_faccessat, SYS_faccessat2 => ret(frame, sysAccess(if (nr == SYS_access) a1 else a2)),
        SYS_brk => ret(frame, sysBrk(t, a1)),
        SYS_mmap => ret(frame, sysMmap(t, a2, a3, a4)),
        SYS_munmap, SYS_mprotect => ret(frame, changePages(t, a1, a2, if (nr == SYS_mprotect) a3 else null)),
        SYS_ioctl => ret(frame, sysIoctl(t, a1, a2, a3)),
        SYS_fcntl => ret(frame, sysFcntl(t, a1, a2, a3)),
        SYS_dup => ret(frame, sysDup(t, a1)),
        SYS_dup2 => ret(frame, fdtable.dup2(t, a1, a2)),
        SYS_dup3 => {
            if (a1 == a2 or (a3 != 0 and a3 != pipes.cloexec)) return ret(frame, EINVAL);
            const result = fdtable.dup2(t, a1, a2);
            if (result >= 0) t.cloexec[a2] = a3 != 0;
            ret(frame, result);
        },
        SYS_pipe, SYS_pipe2 => ret(frame, fdtable.makePipe(t, a1, if (nr == SYS_pipe2) a2 else 0)),
        SYS_poll, SYS_ppoll => ret(frame, sysPoll(t, a1, a2, a3, if (nr == SYS_ppoll) a4 else 0, nr == SYS_ppoll)),
        SYS_select, SYS_pselect6 => ret(frame, sysSelect(t, a1, .{ a2, a3, a4 }, frame.r8, if (nr == SYS_pselect6) frame.r9 else 0, nr == SYS_pselect6)),
        SYS_getcwd => ret(frame, sysGetcwd(a1, a2)),
        SYS_chdir => ret(frame, sysChdir(a1)),
        SYS_gettimeofday => ret(frame, sysGettimeofday(a1, a2)),
        SYS_sysinfo => ret(frame, sysSysinfo(a1)),
        SYS_nanosleep => ret(frame, sysNanosleep(a1)),
        SYS_clock_gettime => ret(frame, sysClockGettime(a2)),
        SYS_arch_prctl => ret(frame, sysArchPrctl(t, a1, a2)),
        SYS_set_tid_address, SYS_set_robust_list, SYS_rseq, SYS_sigaltstack => ret(frame, @intCast(t.id + 1)),
        SYS_rt_sigaction => ret(frame, signals.sigaction(t, a1, a2, a3, a4)),
        SYS_rt_sigprocmask => ret(frame, signals.sigprocmask(t, a1, a2, a3, a4)),
        SYS_kill => ret(frame, signals.kill(@bitCast(@as(u32, @truncate(a1))), a2)),
        SYS_rt_sigreturn => signals.sigreturn(t, frame),
        SYS_prlimit64 => ret(frame, 0),
        SYS_futex => ret(frame, sysFutex(t, a1, a2, a3, a4)),
        SYS_getpid, SYS_gettid, SYS_getpgrp, SYS_getpgid => ret(frame, @intCast(t.id + 1)),
        SYS_setpgid => ret(frame, 0),
        SYS_getuid, SYS_geteuid, SYS_getgid, SYS_getegid => ret(frame, 0),
        SYS_uname => ret(frame, sysUname(a1)),
        SYS_readlink => ret(frame, EINVAL),
        SYS_getrandom => ret(frame, sysGetrandom(a1, a2)),
        SYS_socket => ret(frame, sysSocket(t)),
        SYS_connect => ret(frame, sysConnect(t, a1, a2, a3)),
        SYS_sendto => {
            const buf = uaccess.userSliceConst(a2, a3) orelse return ret(frame, EFAULT);
            ret(frame, fdtable.write(t, @intCast(a1), buf));
        },
        SYS_recvfrom => {
            const buf = uaccess.userSlice(a2, a3) orelse return ret(frame, EFAULT);
            ret(frame, fdtable.read(t, @intCast(a1), buf));
        },
        SYS_getdents64 => ret(frame, sysGetdents64(t, a1, a2, a3)),
        SYS_getppid => ret(frame, @max(t.parent_id + 1, 1)),
        SYS_fork => scheduler.fork(frame, 0, false),
        SYS_vfork => scheduler.fork(frame, 0, true),
        SYS_clone => switch (a1) {
            17 => scheduler.fork(frame, a2, false), // SIGCHLD
            0x4111 => scheduler.fork(frame, a2, true), // VM | VFORK | SIGCHLD
            else => ret(frame, EINVAL),
        },
        SYS_wait4 => wait4(frame, @bitCast(@as(u32, @truncate(a1))), a2, a3, a4),
        SYS_execve => ret(frame, sysExecve(frame, t, a1, a2, a3)),
        SYS_exit, SYS_exit_group => {
            @import("process.zig").exitCurrent(@intCast(a1 & 0xFF));
        },
        else => {
            serial.serialWrite("[LINUX] Unimplemented syscall ");
            serial.serialWriteDec(nr);
            serial.serialWrite(" from RIP 0x");
            serial.serialWriteHex(frame.rip);
            serial.serialWrite("\n");
            ret(frame, ENOSYS);
        },
    }
}

fn ret(frame: *isr.InterruptFrame, value: isize) void {
    frame.rax = @bitCast(value);
}

fn sysWritev(t: *task.Task, fd: u64, iov_ptr: u64, iovcnt: u64) isize {
    // struct iovec { void *iov_base; size_t iov_len; }
    if (iovcnt > 1024) return EINVAL;
    var total: isize = 0;
    var i: u64 = 0;
    while (i < iovcnt) : (i += 1) {
        const entry = iov_ptr + i * 16;
        const base = uaccess.readU64(entry) orelse return EFAULT;
        const len = uaccess.readU64(entry + 8) orelse return EFAULT;
        if (len == 0) continue;
        const buf = uaccess.userSliceConst(base, len) orelse return EFAULT;
        const n = fdtable.write(t, @intCast(fd), buf);
        if (n < 0) return if (total > 0) total else n;
        total += n;
        if (n < len) break;
    }
    return total;
}

fn sysOpenat(t: *task.Task, dirfd: i64, path_ptr: u64, flags: u64) isize {
    _ = dirfd; // only AT_FDCWD-relative paths are supported
    var path_buf: [256]u8 = undefined;
    const path = uaccess.readCStr(path_ptr, &path_buf) orelse return EFAULT;
    if (path.len == 0) return ENOENT;

    const O_WRONLY: u64 = 0o1;
    const O_RDWR: u64 = 0o2;
    const O_CREAT: u64 = 0o100;
    const O_TRUNC: u64 = 0o1000;

    const want_write = (flags & O_WRONLY != 0) or (flags & O_RDWR != 0);

    // Directories never go through vfs.open: the VFS enumerates them by path
    // via readdir, so remember the path in a directory descriptor instead.
    if (!want_write) {
        if (vfs.stat(path)) |st| {
            if (st.file_type == .directory) {
                var d = task.DirDesc{};
                // Reject instead of silently truncating: a short stored path
                // makes getdents64 enumerate a *different* directory than the
                // one that was opened.
                if (path.len > d.path_buf.len) return -36; // ENAMETOOLONG
                @memcpy(d.path_buf[0..path.len], path);
                d.path_len = path.len;
                const fd = fdtable.alloc(t, .{ .dir = d }) orelse return -24; // EMFILE
                return @intCast(fd);
            }
        }
    }

    const handle = vfs.open(path, .{
        .read = !want_write or (flags & O_RDWR != 0),
        .write = want_write,
        .create = flags & O_CREAT != 0,
        .truncate = want_write and flags & O_TRUNC != 0,
        .append = flags & 0x400 != 0,
    }) orelse return ENOENT;

    const fd = fdtable.alloc(t, .{ .file = handle }) orelse {
        vfs.close(handle);
        return -24; // EMFILE
    };
    return @intCast(fd);
}

/// struct linux_dirent64 { u64 d_ino; i64 d_off; u16 d_reclen; u8 d_type;
///                          char d_name[]; } entries packed into the buffer.
fn sysGetdents64(t: *task.Task, fd: u64, buf_ptr: u64, buf_len: u64) isize {
    // The read cursor lives in the descriptor itself, so mutate it in place
    // through the fd table slot.
    if (fd >= task.MAX_FDS) return EBADF;
    const slot = &t.fds[@intCast(fd)];
    const desc = &(slot.* orelse return EBADF);
    if (desc.* != .dir) return -20; // ENOTDIR
    const dir = &desc.dir;

    var entries: [8]vfs.DirEntry = undefined;
    const start_cursor = dir.cursor;
    const count = vfs.readdirFrom(dir.path_buf[0..dir.path_len], start_cursor, &entries);
    if (count == 0) {
        dir.cursor = 0; // rewind so reopening-by-seek semantics stay sane
        return 0; // EOF
    }

    const DT_REG: u8 = 8;
    const DT_DIR: u8 = 4;

    var written: usize = 0;
    // readdirFrom already applied start_cursor: entries[0] is the entry at
    // absolute index start_cursor. Starting the loop at dir.cursor skipped the
    // first entries of every continuation call and made d_off jump past the
    // end, so any program reading a directory in more than one chunk saw a
    // corrupt listing (and got EINVAL once cursor >= count).
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const e = &entries[i];
        // 19 fixed bytes + name + NUL, padded to 8.
        const reclen = (@as(usize, 19) + e.name_len + 1 + 7) & ~@as(usize, 7);
        if (written + reclen > buf_len) break;

        // A bad user buffer must be reported, not swallowed: returning a
        // non-zero "written" count for bytes that never landed is worse than
        // an honest EFAULT.
        if (!uaccess.writeU64(buf_ptr + written, start_cursor + i + 1)) return EFAULT; // d_ino
        if (!uaccess.writeU64(buf_ptr + written + 8, start_cursor + i + 1)) return EFAULT; // d_off
        if (!uaccess.writeU16(buf_ptr + written + 16, @intCast(reclen))) return EFAULT;
        if (!uaccess.writeU8(buf_ptr + written + 18, if (e.file_type == .directory) DT_DIR else DT_REG)) return EFAULT;
        var k: usize = 0;
        while (k < e.name_len) : (k += 1) {
            if (!uaccess.writeU8(buf_ptr + written + 19 + k, e.name[k])) return EFAULT;
        }
        var p = 19 + e.name_len;
        while (p < reclen) : (p += 1) {
            if (!uaccess.writeU8(buf_ptr + written + p, 0)) return EFAULT; // NUL + padding
        }
        written += reclen;
    }

    if (written == 0 and count > 0) return EINVAL; // buffer too small
    dir.cursor = start_cursor + i;
    return @intCast(written);
}

fn sysChdir(path_ptr: u64) isize {
    var path_buf: [256]u8 = undefined;
    const path = uaccess.readCStr(path_ptr, &path_buf) orelse return EFAULT;
    const info = vfs.stat(path) orelse return ENOENT;
    if (info.file_type != .directory) return -20; // ENOTDIR
    vfs.setCwd(path);
    return 0;
}

fn sysLseek(t: *task.Task, fd: u64, offset: u64, whence: u64) isize {
    const SEEK_SET: u64 = 0;
    const SEEK_CUR: u64 = 1;
    const target = switch (whence) {
        SEEK_SET => offset,
        SEEK_CUR => fdtable.tell(t, @intCast(fd)) + offset,
        else => return EINVAL,
    };
    if (!fdtable.seek(t, @intCast(fd), target)) return EBADF;
    return @intCast(target);
}

/// Minimal `struct stat` fill: musl only needs st_mode and st_size to decide
/// whether a path is a file/dir and how large it is.
fn writeStat(buf_ptr: u64, is_dir: bool, size: u64) isize {
    // Offsets in x86-64 struct stat: st_mode @24 (u32), st_size @48 (i64),
    // st_blksize @56, st_blocks @64.
    var i: usize = 0;
    while (i < 144) : (i += 8) {
        if (!uaccess.writeU64(buf_ptr + i, 0)) return EFAULT;
    }
    const S_IFREG: u32 = 0o100000;
    const S_IFDIR: u32 = 0o040000;
    const mode: u32 = (if (is_dir) S_IFDIR else S_IFREG) | 0o644;
    if (!uaccess.writeU32(buf_ptr + 24, mode)) return EFAULT;
    if (!uaccess.writeU64(buf_ptr + 48, size)) return EFAULT;
    if (!uaccess.writeU64(buf_ptr + 56, 4096)) return EFAULT;
    if (!uaccess.writeU64(buf_ptr + 64, (size + 511) / 512)) return EFAULT;
    return 0;
}

fn sysStat(path_ptr: u64, buf_ptr: u64) isize {
    var path_buf: [256]u8 = undefined;
    const path = uaccess.readCStr(path_ptr, &path_buf) orelse return EFAULT;
    const info = vfs.stat(path) orelse return ENOENT;
    return writeStat(buf_ptr, info.file_type == .directory, info.size);
}

fn sysFstat(t: *task.Task, fd: u64, buf_ptr: u64) isize {
    const desc = fdtable.get(t, @intCast(fd)) orelse return EBADF;
    return switch (desc) {
        .console, .serial => blk: {
            // A character device: st_mode S_IFCHR so libc uses unbuffered I/O.
            var i: usize = 0;
            while (i < 144) : (i += 8) {
                if (!uaccess.writeU64(buf_ptr + i, 0)) break :blk EFAULT;
            }
            const S_IFCHR: u32 = 0o020000;
            if (!uaccess.writeU32(buf_ptr + 24, S_IFCHR | 0o620)) break :blk EFAULT;
            if (!uaccess.writeU64(buf_ptr + 56, 1024)) break :blk EFAULT;
            break :blk 0;
        },
        .pipe => blk: {
            const result = writeStat(buf_ptr, false, 0);
            if (result != 0) break :blk result;
            break :blk if (uaccess.writeU32(buf_ptr + 24, 0o010600)) @as(isize, 0) else EFAULT;
        },
        else => writeStat(buf_ptr, false, 0),
    };
}

fn sysBrk(t: *task.Task, new_brk: u64) isize {
    const as = t.address_space orelse return ENOMEM;

    if (t.heap_brk == 0) {
        t.heap_brk = task.USER_HEAP_BASE;
        t.heap_mapped = task.USER_HEAP_BASE;
    }

    // Linux brk() returns the *current* break on failure or query, never an
    // errno — libc detects failure by comparing against what it asked for.
    if (new_brk == 0) return @bitCast(t.heap_brk);
    if (new_brk < task.USER_HEAP_BASE or new_brk >= task.USER_HEAP_LIMIT) {
        return @bitCast(t.heap_brk);
    }

    if (new_brk <= t.heap_brk) {
        t.heap_brk = new_brk;
        return @bitCast(new_brk);
    }

    const aligned_end = (new_brk + 0xFFF) & ~@as(u64, 0xFFF);
    if (aligned_end > t.heap_mapped) {
        if (!as.allocUserRange(t.heap_mapped, aligned_end - t.heap_mapped, vmm.PAGE_WRITE | vmm.PAGE_NX)) {
            return @bitCast(t.heap_brk);
        }
        t.heap_mapped = aligned_end;
    }
    t.heap_brk = new_brk;
    return @bitCast(new_brk);
}

const space_mod = @import("address_space.zig");

fn protection(prot: u64) u64 {
    if (prot == 0) return space_mod.inaccessible | vmm.PAGE_NX;
    var flags = vmm.PAGE_USER;
    if (prot & 2 != 0) flags |= vmm.PAGE_WRITE;
    if (prot & 4 == 0) flags |= vmm.PAGE_NX;
    return flags;
}

fn sysMmap(t: *task.Task, length: u64, prot: u64, flags: u64) isize {
    if (length == 0 or prot > 7 or (flags & 3 != 1 and flags & 3 != 2)) return EINVAL;
    if (prot & 6 == 6) return -13;
    if (flags & 0x20 == 0 or flags & 0x100010 != 0) return ENOSYS;
    if (length > task.MMAP_LIMIT - task.MMAP_BASE) return ENOMEM;
    const size = (length + 4095) & ~@as(u64, 4095);
    const space = t.address_space orelse return ENOMEM;
    const base = space.findGap(task.MMAP_BASE, task.MMAP_LIMIT, size) orelse return ENOMEM;
    var bits = protection(prot);
    if (flags & 1 != 0) bits |= space_mod.shared;
    if (!space.allocUserRange(base, size, bits)) return ENOMEM;
    t.mmap_next = @max(t.mmap_next, base + size);
    return @intCast(base);
}

fn changePages(t: *task.Task, addr: u64, len: u64, prot: ?u64) isize {
    if (addr & 4095 != 0 or len == 0 or !uaccess.validRange(addr, len)) return EINVAL;
    if (prot) |p| {
        if (p > 7) return EINVAL;
        if (p & 6 == 6) return -13;
    }
    const space = t.address_space orelse return ENOMEM;
    return if (space.change(addr, len, if (prot) |p| protection(p) else null)) 0 else ENOMEM;
}

const hz: u64 = @import("config").timer_hz;
fn ticksFor(sec: u64, frac: u64, scale: u64) u64 {
    return @min((sec *| hz) +| ((frac *| hz +| (scale - 1)) / scale), 0x7fff_ffff_ffff_ffff);
}

fn sysFutex(t: *task.Task, addr: u64, op: u64, val: u64, timeout: u64) isize {
    if (addr & 3 != 0) return EINVAL;
    if (!uaccess.validRange(addr, 4)) return EFAULT;
    const key = t.address_space.?.futexKey(addr, op & 128 != 0) orelse return EFAULT;
    const word: u32 = @truncate(val);
    switch (op & ~@as(u64, 128)) {
        0 => {
            var duration: ?u64 = null;
            if (timeout != 0) {
                const sec = uaccess.readU64(timeout) orelse return EFAULT;
                const ns = uaccess.readU64(timeout + 8) orelse return EFAULT;
                if (sec >> 63 != 0 or ns >= 1_000_000_000) return EINVAL;
                duration = ticksFor(sec, ns, 1_000_000_000);
            }
            if (@atomicLoad(u32, @as(*const u32, @ptrFromInt(addr)), .seq_cst) != word) return -11;
            if (duration == 0) return -110;
            return scheduler.futexWait(key, duration);
        },
        1 => return if (word > 0x7fffffff) EINVAL else scheduler.futexWake(key, word),
        else => return ENOSYS,
    }
}

const PollFd = extern struct { fd: i32, events: u16, revents: u16 };
const readable = 1;
const writable = 4;
const hangup = 16;
const invalid = 32;

fn readiness(t: *task.Task, fd: usize, requested: u16) u16 {
    const desc = fdtable.get(t, fd) orelse return invalid;
    var mask: u16 = 0;
    switch (desc) {
        .pipe => |end| {
            const stream = end.stream;
            if (end.writer) {
                if (!stream.readable) mask |= 8;
                if (stream.count < stream.data.len) mask |= writable;
            } else {
                if (stream.count != 0) mask |= readable;
                if (!stream.writable) mask |= hangup;
            }
        },
        .socket => |c| {
            @import("../net/mod.zig").poll();
            if (c.rx_ready) mask |= readable;
            if (c.state == .established) mask |= writable else mask |= hangup;
        },
        .console, .serial => {
            mask = writable;
            if (@import("../drivers/keyboard.zig").hasKey()) mask |= readable;
        },
        .file => mask = readable | writable,
        .dir, .snapshot => mask = readable,
    }
    return mask & (requested | hangup | 8);
}

fn durationAt(ptr: u64, scale: u64) error{ Fault, Invalid }!?u64 {
    if (ptr == 0) return null;
    const s = uaccess.readU64(ptr) orelse return error.Fault;
    const frac = uaccess.readU64(ptr + 8) orelse return error.Fault;
    if (s >> 63 != 0 or frac >= scale) return error.Invalid;
    return ticksFor(s, frac, scale);
}

fn sysPoll(t: *task.Task, ptr: u64, n: u64, timeout: u64, mask: u64, ppoll: bool) isize {
    if (mask != 0) return ENOSYS;
    if (n > task.MAX_FDS) return EINVAL;
    const bytes = uaccess.userSlice(ptr, n * 8) orelse return EFAULT;
    const fds: [*]align(1) PollFd = @ptrCast(bytes.ptr);
    const duration: ?u64 = if (ppoll) durationAt(timeout, 1_000_000_000) catch |e| return if (e == error.Fault) EFAULT else EINVAL else if (timeout & 0x80000000 != 0) null else ticksFor(0, timeout & 0xffffffff, 1000);
    const start = timer.tickCount();
    while (true) {
        var count: isize = 0;
        for (fds[0..n]) |*item| {
            item.revents = if (item.fd < 0) 0 else readiness(t, @intCast(item.fd), item.events);
            if (item.revents != 0) count += 1;
        }
        if (count != 0 or (duration != null and timer.tickCount() -% start >= duration.?)) return count;
        if (scheduler.interrupted()) return -4;
        scheduler.sleepMs(1);
    }
}

fn sysSelect(t: *task.Task, n: u64, sets: [3]u64, timeout: u64, mask: u64, pselect: bool) isize {
    if (n > task.MAX_FDS) return EINVAL;
    if (mask != 0 and (uaccess.readU64(mask) orelse return EFAULT) != 0) return ENOSYS;
    const duration = durationAt(timeout, if (pselect) 1_000_000_000 else 1_000_000) catch |e| return if (e == error.Fault) EFAULT else EINVAL;
    var requested: [3]u64 = @splat(0);
    for (sets, 0..) |ptr, i| {
        if (ptr == 0 or n == 0) continue;
        if (uaccess.userSlice(ptr, 8) == null) return EFAULT;
        requested[i] = uaccess.readU64(ptr) orelse return EFAULT;
    }
    const start = timer.tickCount();
    while (true) {
        var result: [3]u64 = @splat(0);
        for (0..n) |fd| {
            const bit = @as(u64, 1) << @intCast(fd);
            if ((requested[0] | requested[1] | requested[2]) & bit == 0) continue;
            const ready = readiness(t, fd, readable | writable);
            if (ready & invalid != 0) return EBADF;
            if (ready & (readable | hangup | 8) != 0) result[0] |= requested[0] & bit;
            if (ready & (writable | 8) != 0) result[1] |= requested[1] & bit;
        }
        const count = @as(isize, @popCount(result[0])) + @popCount(result[1]);
        if (count != 0 or (duration != null and timer.tickCount() -% start >= duration.?)) {
            for (sets, 0..) |ptr, i| {
                if (ptr != 0 and n != 0 and !uaccess.writeU64(ptr, result[i])) return EFAULT;
            }
            return count;
        }
        if (scheduler.interrupted()) return -4;
        scheduler.sleepMs(1);
    }
}

fn sysAccess(path_ptr: u64) isize {
    var path_buf: [256]u8 = undefined;
    const path = uaccess.readCStr(path_ptr, &path_buf) orelse return EFAULT;
    if (vfs.stat(path) != null) return 0;
    return ENOENT;
}

fn sysFcntl(t: *task.Task, fd: u64, cmd: u64, arg: u64) isize {
    const desc = fdtable.get(t, fd) orelse return EBADF;
    return switch (cmd) {
        0, 1030 => blk: { // F_DUPFD, F_DUPFD_CLOEXEC
            if (arg >= task.MAX_FDS) return EINVAL;
            for (arg..task.MAX_FDS) |i| {
                if (t.fds[i] != null) continue;
                t.fds[i] = desc;
                t.cloexec[i] = cmd == 1030;
                break :blk @intCast(i);
            }
            break :blk -24;
        },
        1 => @intFromBool(t.cloexec[fd]),
        2 => blk: {
            t.cloexec[fd] = arg & 1 != 0;
            break :blk 0;
        },
        3 => switch (desc) {
            .pipe => |end| @as(isize, @intFromBool(end.writer)) | (if (end.flags().*) @as(isize, pipes.nonblock) else 0),
            .file => |h| (if (h.flags.write) (if (h.flags.read) @as(isize, 2) else 1) else 0) | (if (h.flags.append) @as(isize, 0x400) else 0),
            else => 2,
        },
        4 => blk: {
            if (desc == .pipe) desc.pipe.flags().* = arg & pipes.nonblock != 0;
            if (desc == .file) desc.file.flags.append = arg & 0x400 != 0;
            break :blk 0;
        },
        else => EINVAL,
    };
}

fn sysDup(t: *task.Task, oldfd: u64) isize {
    const desc = fdtable.get(t, @intCast(oldfd)) orelse return EBADF;
    const newfd = fdtable.alloc(t, desc) orelse return -24; // EMFILE
    return @intCast(newfd);
}

fn sysGetcwd(buf_ptr: u64, size: u64) isize {
    const cwd = vfs.getCwd();
    if (size < cwd.len + 1) return ERANGE;
    for (cwd, 0..) |ch, i| {
        if (!uaccess.writeU8(buf_ptr + i, ch)) return EFAULT;
    }
    if (!uaccess.writeU8(buf_ptr + cwd.len, 0)) return EFAULT;
    return @intCast(cwd.len + 1);
}

/// struct sysinfo: fill in the fields libc actually reads (memory totals,
/// process count) and zero the rest.
fn sysSysinfo(info_ptr: u64) isize {
    if (info_ptr == 0) return EFAULT;
    var off: u64 = 0;
    while (off < 112) : (off += 8) {
        _ = uaccess.writeU64(info_ptr + off, 0);
    }
    const ticks = timer.ticks;
    _ = uaccess.writeU64(info_ptr + 0, ticks / 100); // uptime
    _ = uaccess.writeU64(info_ptr + 32, pmm.total_pages * 4096); // totalram
    _ = uaccess.writeU64(info_ptr + 40, pmm.free_pages * 4096); // freeram
    const sched = @import("scheduler.zig");
    _ = uaccess.writeU16(info_ptr + 80, @intCast(sched.task_count + 1)); // procs
    _ = uaccess.writeU32(info_ptr + 104, 1); // mem_unit
    return 0;
}

fn sysGettimeofday(tv_ptr: u64, tz_ptr: u64) isize {
    _ = tz_ptr;
    if (tv_ptr == 0) return 0;
    const ticks = timer.ticks;
    const secs = ticks / 100;
    const usecs = (ticks % 100) * 10_000;
    if (!uaccess.writeU64(tv_ptr, secs)) return EFAULT;
    if (!uaccess.writeU64(tv_ptr + 8, usecs)) return EFAULT;
    return 0;
}

fn sysIoctl(t: *task.Task, fd: u64, request: u64, arg_ptr: u64) isize {
    const TCGETS: u64 = 0x5401;
    const TIOCGWINSZ: u64 = 0x5413;
    if (!fdtable.isTty(t, @intCast(fd))) return ENOTTY;
    switch (request) {
        TIOCGWINSZ => {
            // struct winsize { u16 ws_row, ws_col, ws_xpixel, ws_ypixel }
            if (arg_ptr != 0) {
                if (!uaccess.writeU16(arg_ptr, 25)) return EFAULT;
                if (!uaccess.writeU16(arg_ptr + 2, 80)) return EFAULT;
                if (!uaccess.writeU16(arg_ptr + 4, 0)) return EFAULT;
                if (!uaccess.writeU16(arg_ptr + 6, 0)) return EFAULT;
                return 0;
            }
            return EINVAL;
        },
        TCGETS => {
            // struct termios: 60 bytes
            if (arg_ptr != 0) {
                var k: u64 = 0;
                while (k < 60) : (k += 1) {
                    _ = uaccess.writeU8(arg_ptr + k, 0);
                }
                _ = uaccess.writeU32(arg_ptr + 12, 0o0000010); // c_lflag = ECHO/ICANON
                return 0;
            }
            return EINVAL;
        },
        else => return ENOTTY,
    }
}

fn sysNanosleep(req_ptr: u64) isize {
    const secs = uaccess.readU64(req_ptr) orelse return EFAULT;
    const nsecs = uaccess.readU64(req_ptr + 8) orelse return EFAULT;
    if (nsecs >= 1_000_000_000 or secs > 0x7fff_ffff) return EINVAL;
    scheduler.sleepMs(secs * 1000 + (nsecs + 999_999) / 1_000_000);
    if (scheduler.interrupted()) return -4;
    return 0;
}

fn sysClockGettime(ts_ptr: u64) isize {
    // The PIT tick is our only clock; expose it as a monotonic time base.
    const ticks = timer.ticks;
    const secs = ticks / 100;
    const nsecs = (ticks % 100) * 10_000_000;
    if (!uaccess.writeU64(ts_ptr, secs)) return EFAULT;
    if (!uaccess.writeU64(ts_ptr + 8, nsecs)) return EFAULT;
    return 0;
}

fn sysArchPrctl(t: *task.Task, code: u64, addr: u64) isize {
    switch (code) {
        ARCH_SET_FS => {
            t.fs_base = addr;
            msr.setFsBase(addr);
            return 0;
        },
        ARCH_GET_FS => {
            if (!uaccess.writeU64(addr, t.fs_base)) return EFAULT;
            return 0;
        },
        else => return EINVAL,
    }
}

fn sysUname(buf_ptr: u64) isize {
    // struct utsname: 6 fields of 65 bytes each. We brand ourselves honestly:
    // programs see Zirconium, not a fake Linux version.
    const fields = [_][]const u8{
        "Zirconium",
        @import("../system/env.zig").get("HOSTNAME") orelse "zirconium",
        "1.0.0-zirconium",
        "#1 Zirconium Kernel SMP",
        "x86_64",
        "(none)",
    };
    var off: u64 = 0;
    for (fields) |f| {
        var i: usize = 0;
        while (i < 65) : (i += 1) {
            const ch: u8 = if (i < f.len) f[i] else 0;
            if (!uaccess.writeU8(buf_ptr + off + i, ch)) return EFAULT;
        }
        off += 65;
    }
    return 0;
}

fn sysGetrandom(buf_ptr: u64, len: u64) isize {
    // Deterministic PRNG: no entropy source exists on this platform. Good
    // enough for libc's stack-guard/hashtable seeding, not for cryptography.
    var state: u64 = timer.ticks *% 6364136223846793005 +% 1442695040888963407;
    var i: u64 = 0;
    while (i < len) : (i += 1) {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        if (!uaccess.writeU8(buf_ptr + i, @intCast((state >> 33) & 0xFF))) return EFAULT;
    }
    return @intCast(len);
}

fn sysSocket(t: *task.Task) isize {
    const tcp = @import("../net/tcp.zig");
    const conn = tcp.allocConnection() orelse return ENOMEM;
    const fd = fdtable.alloc(t, .{ .socket = conn }) orelse {
        tcp.disconnect(conn);
        return -24; // EMFILE
    };
    return @intCast(fd);
}

fn sysConnect(t: *task.Task, fd: u64, addr_ptr: u64, addr_len: u64) isize {
    if (addr_len < 8) return EINVAL;
    const desc = fdtable.get(t, @intCast(fd)) orelse return EBADF;
    const conn = switch (desc) {
        .socket => |c| c,
        else => return -88, // ENOTSOCK
    };

    // struct sockaddr_in { u16 family; u16 port_be; u32 addr_be; ... }
    const port_be = uaccess.readU16(addr_ptr + 2) orelse return EFAULT;
    const port: u16 = (port_be >> 8) | (port_be << 8);
    var ip: [4]u8 = undefined;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        ip[i] = uaccess.readU8(addr_ptr + 4 + i) orelse return EFAULT;
    }

    const tcp = @import("../net/tcp.zig");
    tcp.openConn(conn, ip, port);
    if (!tcp.waitEstablished(conn, 500)) return -111; // ECONNREFUSED
    return 0;
}

fn sysNativeConnect(t: *task.Task, fd: u64, ip_ptr: u64, port: u64) isize {
    const desc = fdtable.get(t, @intCast(fd)) orelse return EBADF;
    const conn = switch (desc) {
        .socket => |c| c,
        else => return -88, // ENOTSOCK
    };
    var ip: [4]u8 = undefined;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        ip[i] = uaccess.readU8(ip_ptr + i) orelse return EFAULT;
    }
    const tcp = @import("../net/tcp.zig");
    tcp.openConn(conn, ip, @intCast(port));
    if (!tcp.waitEstablished(conn, 500)) return -111; // ECONNREFUSED
    return 0;
}

fn sysExecve(frame: *isr.InterruptFrame, t: *task.Task, path_ptr: u64, argv_ptr: u64, envp_ptr: u64) isize {
    _ = envp_ptr;
    var path_buf: [256]u8 = undefined;
    const path = uaccess.readCStr(path_ptr, &path_buf) orelse return EFAULT;
    if (path.len == 0) return ENOENT;

    var argline_buf: [512]u8 = undefined;
    var argline_len: usize = 0;

    var argv: [16][]const u8 = undefined;
    var argc: usize = 0;
    if (argv_ptr != 0) {
        while (true) : (argc += 1) {
            const ptr = uaccess.readU64(argv_ptr +% (argc * 8)) orelse return EFAULT;
            if (ptr == 0) break;
            if (argc == argv.len or argline_len >= argline_buf.len) return -7; // E2BIG
            if (argc != 0) {
                argline_buf[argline_len] = ' ';
                argline_len += 1;
            }
            const str = uaccess.readCStr(ptr, argline_buf[argline_len..]) orelse return -7;
            argv[argc] = str;
            argline_len += str.len;
        }
    }

    const argline = if (argline_len > 0) argline_buf[0..argline_len] else path;

    const binfmt = @import("binfmt.zig");
    const process = @import("process.zig");

    // User ELF mappings can shadow the physical loader buffers.
    vmm.loadCr3(scheduler.kernel_cr3);
    defer t.address_space.?.switchTo();
    const file = binfmt.readFile(path) catch return ENOENT;
    defer binfmt.freeFile(file);

    process.setupWithArgs(t, file, argline, if (argc == 0) null else argv[0..argc]) catch |err| {
        return switch (err) {
            error.OutOfMemory => ENOMEM,
            error.UnknownFormat, error.UnsupportedMachine, error.UnsupportedElfType, error.InvalidElfHeader => -8, // ENOEXEC
            else => -8,
        };
    };

    frame.rip = t.saved_state.rip;
    frame.rsp = t.saved_state.rsp;
    frame.rflags = t.saved_state.rflags;
    frame.cs = t.saved_state.cs;
    frame.ss = t.saved_state.ss;
    frame.rax = 0;
    t.fpu_state = task.initial_fpu_state;
    frame.fpuState().* = t.fpu_state;

    if (t.personality == .windows) msr.setGsBase(t.gs_base);

    return 0;
}

fn wait4(frame: *isr.InterruptFrame, pid: i32, status: u64, options: u64, usage: u64) void {
    if (pid != -1 and pid <= 0) return ret(frame, -10);
    const result = scheduler.waitChild(if (pid == -1) -1 else pid - 1, options & 1 != 0) catch |err| return ret(frame, if (err == error.Interrupted) -4 else -10);
    const child = result orelse return ret(frame, 0);
    const id: i32 = @intCast(child.id + 1);
    if (usage != 0) @memset(uaccess.userSlice(usage, 144) orelse return ret(frame, EFAULT), 0);
    const code: u32 = @bitCast(child.exit_code);
    const result_status: u32 = if (child.term_signal != 0) child.term_signal else (code & 255) << 8;
    if (status != 0 and !uaccess.writeU32(status, result_status)) return ret(frame, EFAULT);
    child.parent_id = -1;
    return ret(frame, id);
}
