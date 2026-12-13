//! Ring-3 copy loop for shell cat and captured builtin output. Running as a
//! task lets either end of a pipeline suspend when its peer needs the CPU.
fn call(number: u64, fd: u64, bytes: []u8) isize {
    return asm volatile ("int $0x80"
        : [result] "={rax}" (-> isize),
        : [nr] "{rax}" (number),
          [fd] "{rdi}" (fd),
          [ptr] "{rsi}" (@intFromPtr(bytes.ptr)),
          [len] "{rdx}" (bytes.len),
        : .{ .memory = true });
}

pub export fn _start() callconv(.c) noreturn {
    var buf: [4096]u8 = undefined;
    const status: u64 = copy: while (true) {
        const n = call(2, 0, &buf);
        if (n <= 0) break :copy @intFromBool(n < 0);
        var pending = buf[0..@as(usize, @intCast(n))];
        while (pending.len != 0) {
            const written = call(1, 1, pending);
            if (written <= 0) break :copy 1;
            pending = pending[@intCast(written)..];
        }
    };
    _ = call(60, status, &buf);
    unreachable;
}
