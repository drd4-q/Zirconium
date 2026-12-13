fn syscall3(num: u64, arg1: u64, arg2: u64, arg3: u64) u64 {
    return asm volatile ("int $0x80"
        : [ret] "={rax}" (-> u64),
        : [num] "{rax}" (num),
          [arg1] "{rdi}" (arg1),
          [arg2] "{rsi}" (arg2),
          [arg3] "{rdx}" (arg3),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

const heap = @import("heap.zig");

fn write(fd: u64, msg: []const u8) void {
    _ = syscall3(1, fd, @intFromPtr(msg.ptr), msg.len);
}

fn sleep(ms: u64) void {
    _ = syscall3(10, ms, 0, 0);
}

fn exit(code: u64) noreturn {
    _ = syscall3(60, code, 0, 0);
    while (true) {}
}

fn socket() u64 {
    return syscall3(70, 0, 0, 0);
}

fn connect(sockfd: u64, ip: []const u8, port: u64) u64 {
    return syscall3(71, sockfd, @intFromPtr(ip.ptr), port);
}

fn send(sockfd: u64, msg: []const u8) u64 {
    return syscall3(72, sockfd, @intFromPtr(msg.ptr), msg.len);
}

fn recv(sockfd: u64, buf: []u8) u64 {
    return syscall3(73, sockfd, @intFromPtr(buf.ptr), buf.len);
}

fn testPipes() bool {
    var ids: [2]u32 = undefined;
    var byte: u8 = 0;
    for ([_]u64{ 22, 293 }) |nr| {
        if (syscall3(nr, @intFromPtr(&ids), if (nr == 293) 0x800 else 0, 0) != 0) return false;
        if (nr == 293 and syscall3(2, ids[0], @intFromPtr(&byte), 1) != @as(u64, @bitCast(@as(i64, -11)))) return false;
        byte = 42;
        if (syscall3(1, ids[1], @intFromPtr(&byte), 1) != 1) return false;
        if (syscall3(4, ids[1], 0, 0) != 0) return false;
        byte = 0;
        if (syscall3(2, ids[0], @intFromPtr(&byte), 1) != 1 or byte != 42) return false;
        if (syscall3(2, ids[0], @intFromPtr(&byte), 1) != 0) return false;
        if (syscall3(4, ids[0], 0, 0) != 0) return false;
    }
    return true;
}

pub export fn _start() callconv(.c) noreturn {
    write(1, "\n[USER] Hello from Ring 3 (user space)!\n");
    write(3, "[USER] Hello from Ring 3 (user space)!\n");
    write(3, "[USER-SERIAL] Hello from Ring 3!\n");
    @import("fpu_test.zig").run(3, write);

    write(3, if (testPipes()) "[PIPE] OK native pipe/pipe2\n" else "[PIPE] FAIL native pipe/pipe2\n");
    const sock = socket();
    if (sock < 8) {
        write(1, "[USER-NET] Created socket via sys_socket\n");
        write(3, "[USER-NET] Created socket via sys_socket\n");
        const fault: u64 = @bitCast(@as(i64, -14));
        const ok = syscall3(1, 3, 0xa00000, 8) == fault and syscall3(2, 0, @intFromPtr(&_start), 1) == fault and syscall3(59, 0x50000000, 0, 0) == fault and syscall3(72, sock, 0x7fffffff, 2) == fault;
        write(3, if (ok) "[MEM] OK native uaccess\n" else "[MEM] FAIL native uaccess\n");
        const ip = [_]u8{ 10, 0, 2, 2 };
        _ = connect(sock, &ip, 80);
        write(1, "[USER-NET] Connected to 10.0.2.2:80 via sys_connect\n");
        write(3, "[USER-NET] Connected to 10.0.2.2:80 via sys_connect\n");
        _ = send(sock, "GET / HTTP/1.1\r\nHost: 10.0.2.2\r\n\r\n");
        write(1, "[USER-NET] Sent HTTP GET request via sys_send\n");
        write(3, "[USER-NET] Sent HTTP GET request via sys_send\n");
    }

    // Exercise user-space heap allocator (SYS_BRK = 12)
    const p1 = heap.malloc(64);
    const p2 = heap.malloc(128);
    if (p1 != null and p2 != null) {
        const bytes: [*]u8 = @ptrCast(p1.?);
        const msg = "[USER-HEAP] malloc(64)+malloc(128) via SYS_BRK OK\n";
        for (msg, 0..) |ch, i| bytes[i] = ch;
        write(1, bytes[0..msg.len]);
        write(3, bytes[0..msg.len]);

        heap.free(p1.?);
        heap.free(p2.?);

        const p3 = heap.malloc(256);
        if (p3 != null) {
            const reuse: [*]u8 = @ptrCast(p3.?);
            const msg2 = "[USER-HEAP] free + reuse OK\n";
            for (msg2, 0..) |ch, i| reuse[i] = ch;
            write(3, reuse[0..msg2.len]);
            heap.free(p3.?);

            // Double free and a wild pointer must both be refused. Before the
            // header gained a `used` flag, freeing p3 twice made the free list
            // point at itself and the next malloc() scanned it forever - an
            // unkillable ring-3 hang, because the scheduler never preempts.
            heap.free(p3.?);
            heap.free(@ptrFromInt(0xDEAD_BEEF));
            const p4 = heap.malloc(32);
            if (p4 != null) {
                const b4: [*]u8 = @ptrCast(p4.?);
                const msg3 = "[USER-HEAP] double-free rejected\n";
                for (msg3, 0..) |ch, i| b4[i] = ch;
                write(3, b4[0..msg3.len]);
                heap.free(p4.?);
            } else {
                write(3, "[USER-HEAP] FAILED (malloc after double free)\n");
            }
        }
    } else {
        write(3, "[USER-HEAP] FAILED (brk returned nothing)\n");
    }

    sleep(1000);
    write(1, "[USER] Goodbye from user-space!\n\n");
    exit(42);
}
