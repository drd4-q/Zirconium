//! Anonymous byte streams. The BSP scheduler switches only at explicit waits
//! in kernel code, so checking the condition and queuing a waiter are atomic.
const scheduler = @import("scheduler.zig");

pub const nonblock = 0x800;
pub const cloexec = 0x80000;
pub const Endpoint = struct {
    stream: *Pipe,
    writer: bool,

    pub fn flags(self: Endpoint) *bool {
        return if (self.writer) &self.stream.write_nonblock else &self.stream.read_nonblock;
    }

    // fdtable calls this only after the final reference to this end is gone.
    pub fn close(self: Endpoint) void {
        if (self.writer) self.stream.writable = false else self.stream.readable = false;
        scheduler.wakePipe(self.stream);
    }
};

pub const Pipe = struct {
    data: [4096]u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    readable: bool = false,
    writable: bool = false,
    read_nonblock: bool = false,
    write_nonblock: bool = false,

    pub fn read(self: *Pipe, out: []u8) isize {
        if (out.len == 0) return 0;
        while (self.count == 0) {
            if (!self.writable) return 0;
            if (self.read_nonblock) return -11;
            if (scheduler.interrupted()) return -4;
            scheduler.waitPipe(self);
        }
        const n = @min(out.len, self.count);
        const first = @min(n, self.data.len - self.head);
        @memcpy(out[0..first], self.data[self.head..][0..first]);
        @memcpy(out[first..n], self.data[0 .. n - first]);
        self.head = (self.head + n) % self.data.len;
        self.count -= n;
        scheduler.wakePipe(self);
        return @intCast(n);
    }

    pub fn write(self: *Pipe, input: []const u8) isize {
        var done: usize = 0;
        while (done < input.len) {
            if (!self.readable) return if (done == 0) -32 else @intCast(done);
            const space = self.data.len - self.count;
            // Writes up to PIPE_BUF must fit in full before making progress.
            if (space == 0 or (input.len <= self.data.len and space < input.len)) {
                if (self.write_nonblock) return if (done == 0) -11 else @intCast(done);
                if (scheduler.interrupted()) return if (done == 0) -4 else @intCast(done);
                scheduler.waitPipe(self);
                continue;
            }
            const tail = (self.head + self.count) % self.data.len;
            const n = @min(space, input.len - done);
            const first = @min(n, self.data.len - tail);
            @memcpy(self.data[tail..][0..first], input[done..][0..first]);
            @memcpy(self.data[0 .. n - first], input[done + first ..][0 .. n - first]);
            done += n;
            self.count += n;
            scheduler.wakePipe(self);
        }
        return @intCast(done);
    }
};

var streams: [32]Pipe = @splat(.{});

pub fn create(nonblocking: bool) ?*Pipe {
    for (&streams) |*stream| {
        if (stream.readable or stream.writable) continue;
        stream.* = .{ .readable = true, .writable = true, .read_nonblock = nonblocking, .write_nonblock = nonblocking };
        return stream;
    }
    return null;
}
