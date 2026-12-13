//! BSP signal delivery. Only the common return path edits a live user frame.
const isr = @import("../arch/isr.zig");
const task = @import("task.zig");
const scheduler = @import("scheduler.zig");
const access = @import("uaccess.zig");
const Frame = isr.InterruptFrame;
const KILL = 9;
const CHLD = 17;
const STOP = 19;
const immutable = bit(KILL) | bit(STOP);

fn bit(sig: u64) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

const Action = extern struct {
    handler: u64 = 0,
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

const Saved = struct {
    frame: Frame,
    fpu: isr.FpuState align(16),
    mask: u64,
};

pub const State = struct {
    actions: [64]Action = @splat(.{}),
    blocked: u64 = 0,
    pending: u64 = 0,
    depth: usize = 0,
    saved: [4]Saved = undefined,
    child_pid: u32 = 0,
    child_status: u32 = 0,
    child_killed: bool = false,

    pub fn onExec(self: *State) void {
        for (&self.actions) |*action| {
            if (action.handler != 1) action.* = .{};
        }
        self.depth = 0;
    }

    pub fn ready(self: *const State) bool {
        return self.pending & ~self.blocked != 0;
    }
};

fn checked(t: *task.Task, addr: u64, len: usize, write: bool) bool {
    const space = t.address_space orelse return false;
    return space.userRange(addr, len, write);
}

pub fn sigaction(t: *task.Task, sig: u64, new: u64, old: u64, size: u64) isize {
    if (size != 8 or sig == 0 or sig > 64 or sig == KILL or sig == STOP) return -22;
    const slot = &t.signals.actions[sig - 1];
    var action: Action = undefined;
    if (new != 0) {
        if (!checked(t, new, @sizeOf(Action), false)) return -14;
        action = @as(*align(1) const Action, @ptrFromInt(new)).*;
        action.mask &= ~immutable;
    }
    if (old != 0) {
        if (!checked(t, old, @sizeOf(Action), true)) return -14;
        @as(*align(1) Action, @ptrFromInt(old)).* = slot.*;
    }
    if (new != 0) {
        slot.* = action;
        if (ignored(t, sig)) t.signals.pending &= ~bit(sig);
    }
    return 0;
}

pub fn sigprocmask(t: *task.Task, how: u64, new: u64, old: u64, size: u64) isize {
    if (size != 8) return -22;
    const prev = t.signals.blocked;
    var mask = prev;
    if (new != 0) {
        if (!checked(t, new, 8, false)) return -14;
        const set = access.readU64(new) orelse return -14;
        mask = switch (how) {
            0 => prev | set,
            1 => prev & ~set,
            2 => set,
            else => return -22,
        };
    }
    if (old != 0 and (!checked(t, old, 8, true) or !access.writeU64(old, prev))) return -14;
    t.signals.blocked = mask & ~immutable;
    return 0;
}

fn ignored(t: *task.Task, sig: u64) bool {
    const handler = t.signals.actions[sig - 1].handler;
    return handler == 1 or (handler == 0 and (sig == CHLD or sig == 18 or sig == 23 or sig == 28));
}

fn post(t: *task.Task, sig: u64) void {
    if (sig == 0 or ignored(t, sig)) return;
    t.signals.pending |= bit(sig);
    if (t.signals.ready()) scheduler.interruptWait(t.id);
}

pub fn kill(pid: i32, sig: u64) isize {
    if (sig > 64 or (sig >= STOP and sig <= 22)) return -22;
    var found = false;
    for (scheduler.tasks[0..scheduler.task_count]) |*t| {
        if (t.task_type != .user or t.state == .finished) continue;
        if (pid == -1 and t.id == scheduler.current_task) continue;
        if (pid != 0 and pid != -1 and pid != t.id + 1) continue;
        found = true;
        post(t, sig);
    }
    return if (found) 0 else -3;
}

pub fn childExited(parent: *task.Task, child: *task.Task) void {
    parent.signals.child_pid = child.id + 1;
    parent.signals.child_killed = child.term_signal != 0;
    parent.signals.child_status = if (child.term_signal != 0) child.term_signal else @as(u32, @bitCast(child.exit_code)) & 255;
    post(parent, CHLD);
}

/// The shell runs one foreground job, including every pipeline stage.
pub fn interruptForeground() bool {
    if (scheduler.current_task < 0) return false;
    const t = &scheduler.tasks[@intCast(scheduler.current_task)];
    if (t.task_type != .user or t.state == .finished) return false;
    return kill(0, 2) == 0;
}

pub fn sigreturn(t: *task.Task, frame: *Frame) void {
    const state = &t.signals;
    if (state.depth == 0) {
        frame.rax = @bitCast(@as(i64, -22));
        return;
    }
    state.depth -= 1;
    const saved = &state.saved[state.depth];
    // Never load selectors, RFLAGS or an FXSAVE image from user memory.
    frame.* = saved.frame;
    frame.fpuState().* = saved.fpu;
    state.blocked = saved.mask;
}

fn enter(t: *task.Task, frame: *Frame, sig: u64, action: Action) bool {
    const state = &t.signals;
    if (state.depth == state.saved.len or !checked(t, action.handler, 1, false)) return false;
    // Leave the interrupted function's 128-byte red zone untouched. At
    // handler entry RSP % 16 == 8, as for a normal SysV call.
    const len = 512;
    if (frame.rsp < len + 144) return false;
    const sp = ((frame.rsp - len - 128) & ~@as(u64, 15)) - 8;
    if (!checked(t, sp, len, true)) return false;
    const bytes: *[len]u8 = @ptrFromInt(sp);
    @memset(bytes, 0);
    const restorer = if (action.flags & 0x04000000 != 0) action.restorer else blk: {
        // Freestanding callers may omit SA_RESTORER. Current user stacks
        // permit execution. musl provides its own rt_sigreturn stub.
        const stub = [_]u8{ 0xb8, 15, 0, 0, 0, 0x0f, 0x05, 0x0f, 0x0b };
        @memcpy(bytes[480..][0..stub.len], &stub);
        break :blk sp + 480;
    };
    if (!checked(t, restorer, 1, false)) return false;
    _ = access.writeU64(sp, restorer);
    const context = sp + 8;
    const info = sp + 336;
    _ = access.writeU32(info, @intCast(sig));
    if (sig == CHLD) {
        _ = access.writeU32(info + 8, if (state.child_killed) 2 else 1);
        _ = access.writeU32(info + 16, state.child_pid);
        _ = access.writeU32(info + 24, state.child_status);
    }
    const regs = [_]u64{ frame.r8, frame.r9, frame.r10, frame.r11, frame.r12, frame.r13, frame.r14, frame.r15, frame.rdi, frame.rsi, frame.rbp, frame.rbx, frame.rdx, frame.rax, frame.rcx, frame.rsp, frame.rip, frame.rflags, frame.cs };
    for (regs, 0..) |reg, i| _ = access.writeU64(context + 40 + i * 8, reg);
    _ = access.writeU64(context + 296, state.blocked);
    const saved = &state.saved[state.depth];
    saved.frame = frame.*;
    saved.fpu = frame.fpuState().*;
    saved.mask = state.blocked;
    state.depth += 1;
    state.blocked |= action.mask;
    if (action.flags & 0x40000000 == 0) state.blocked |= bit(sig); // SA_NODEFER
    if (action.flags & 0x80000000 != 0) state.actions[sig - 1] = .{}; // SA_RESETHAND
    frame.rip = action.handler;
    frame.rsp = sp;
    frame.rdi = sig;
    frame.rsi = info;
    frame.rdx = context;
    frame.rax = 0;
    frame.rflags &= ~@as(u64, 0x500); // clear TF and DF for the handler
    return true;
}

/// The IRQ caller has already acknowledged the interrupt. A terminating
/// signal may redirect the same live frame to another pending task.
pub fn finish(frame: *Frame) void {
    _ = scheduler.applyExitRedirect(frame);
    while (frame.cs & 3 == 3 and scheduler.current_task >= 0) {
        const t = &scheduler.tasks[@intCast(scheduler.current_task)];
        const state = &t.signals;
        const pending = state.pending & ~state.blocked;
        if (pending == 0) return;
        const sig: u64 = if (pending & bit(KILL) != 0) KILL else @as(u64, @ctz(pending)) + 1;
        state.pending &= ~bit(sig);
        if (ignored(t, sig)) continue;
        const action = state.actions[sig - 1];
        if (action.handler != 0 and enter(t, frame, sig, action)) return;
        t.term_signal = if (action.handler == 0) @intCast(sig) else 11;
        @import("process.zig").exitCurrent(128 + @as(i32, t.term_signal));
        if (!scheduler.applyExitRedirect(frame)) return;
    }
}
