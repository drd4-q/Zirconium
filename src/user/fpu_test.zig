//! Shared ring-3 regression probe. Nothing can spill an XMM register between
//! loading the patterns, entering the kernel, and comparing the two snapshots.
const std = @import("std");

pub fn run(comptime task_id: u8, write: *const fn (u64, []const u8) void) void {
    const label = std.fmt.comptimePrint(" task {d}", .{task_id});
    inline for ([_]bool{ false, true }) |spin| {
        const test_name = if (spin) " preemption" else " int80";
        const fail = "[FPU] FAIL" ++ label ++ test_name;
        write(3, switch (check(task_id, spin)) {
            1 => "[FPU] OK" ++ label ++ test_name ++ "\n",
            2 => fail ++ " (x87 control/status)\n",
            3 => fail ++ " (x87 tags)\n",
            4 => fail ++ " (MXCSR)\n",
            5 => fail ++ " (x87 data)\n",
            else => fail ++ " (XMM data)\n",
        });
    }
}

fn check(comptime task_id: u8, comptime spin: bool) u64 {
    const pattern = comptime blk: {
        var bytes: [256]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = @as(u8, @truncate(i)) ^ (task_id * 37);
        break :blk bytes;
    };
    const load = comptime blk: {
        var instructions: []const u8 = "";
        for (0..16) |i| {
            instructions = instructions ++ std.fmt.comptimePrint("movdqu {d}(%[pattern]), %%xmm{d}\n", .{ i * 16, i });
        }
        break :blk instructions;
    };
    const controls = [2]u32{
        if (task_id == 2) 0x3f80 else 0x5f80, // MXCSR: different rounding modes
        if (task_id == 2) 0x077f else 0x0b7f, // x87 control word
    };
    const kernel_mxcsr: u32 = 0x1f80;
    const message = "[FPU] int80 console probe\n";
    var before: [512]u8 align(16) = undefined;
    var after: [512]u8 align(16) = undefined;

    return asm volatile (load ++
            "fninit\n" ++ (if (task_id == 2) "fld1\n" else "fldpi\n") ++
            \\ldmxcsr (%[controls])
            \\fldcw 4(%[controls])
            \\fxsave64 (%%r8)
            \\
        ++ (if (spin)
            \\movl %[iterations], %%ecx
            \\1: pause
            \\decl %%ecx
            \\jnz 1b
            \\
        else
            \\movl $1, %%eax
            \\movl $1, %%edi
            \\movq %[message], %%rsi
            \\movq %[length], %%rdx
            \\int $0x80
            \\
        ) ++
            \\fxsave64 (%%r9)
            \\fninit
            \\ldmxcsr (%[default])
            \\movl $2, %%eax
            \\movl (%%r8), %%edx
            \\cmpl %%edx, (%%r9)
            \\jne 2f
            \\movl $3, %%eax
            \\movb 4(%%r8), %%dl
            \\cmpb %%dl, 4(%%r9)
            \\jne 2f
            \\movl $4, %%eax
            \\movl 24(%%r8), %%edx
            \\cmpl %%edx, 24(%%r9)
            \\jne 2f
            \\movl $5, %%eax
            \\movq 32(%%r8), %%rdx
            \\cmpq %%rdx, 32(%%r9)
            \\jne 2f
            \\movw 40(%%r8), %%dx
            \\cmpw %%dx, 40(%%r9)
            \\jne 2f
            \\leaq 160(%%r8), %%rsi
            \\leaq 160(%%r9), %%rdi
            \\movl $32, %%ecx
            \\repe cmpsq
            \\movl $6, %%eax
            \\jne 2f
            \\movl $1, %%eax
            \\2:
        : [passed] "={rax}" (-> u64),
        : [pattern] "r" (&pattern),
          [controls] "r" (&controls),
          [default] "r" (&kernel_mxcsr),
          [before] "{r8}" (&before),
          [after] "{r9}" (&after),
          [message] "r" (message.ptr),
          [length] "i" (message.len),
          [iterations] "i" (@as(u32, if (task_id == 2) 10_000_000 else 16_000_000)),
        : .{
          .rcx = true,
          .rdx = true,
          .rsi = true,
          .rdi = true,
          .memory = true,
          .cc = true,
          .xmm0 = true,
          .xmm1 = true,
          .xmm2 = true,
          .xmm3 = true,
          .xmm4 = true,
          .xmm5 = true,
          .xmm6 = true,
          .xmm7 = true,
          .xmm8 = true,
          .xmm9 = true,
          .xmm10 = true,
          .xmm11 = true,
          .xmm12 = true,
          .xmm13 = true,
          .xmm14 = true,
          .xmm15 = true,
        });
}
