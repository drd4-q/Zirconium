const std = @import("std");
const root = @import("root");
const vga = root.vga;
const serial = @import("../system/serial.zig");

// File types
pub const FileType = enum(u8) {
    unknown = 0,
    file = 1,
    directory = 2,
    symlink = 3,
};

// Open flags
pub const OpenFlags = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false,
    truncate: bool = false,
    append: bool = false,
    directory: bool = false,
};

// Directory entry
pub const MAX_NAME_BYTES = 255;

pub const DirEntry = struct {
    name: [MAX_NAME_BYTES]u8,
    name_len: usize,
    file_type: FileType,
    size: u64,
};

// Stat info
pub const StatInfo = struct {
    file_type: FileType,
    size: u64,
    inode: usize,
};

// FileSystem operations (interface)
pub const FileSystem = struct {
    name: [16]u8,
    mount_point: [64]u8,
    mount_point_len: usize,
    keep_prefix: bool = false,
    @"opaque": ?*anyopaque,

    // Function pointers
    openFn: *const fn (self: *FileSystem, path: []const u8, flags: OpenFlags) ?*FileHandle,
    closeFn: *const fn (self: *FileSystem, handle: *FileHandle) void,
    readFn: *const fn (self: *FileSystem, handle: *FileHandle, buf: []u8) usize,
    writeFn: *const fn (self: *FileSystem, handle: *FileHandle, buf: []const u8) usize,
    readdirFn: *const fn (self: *FileSystem, path: []const u8, entries: []DirEntry) usize,
    mkdirFn: *const fn (self: *FileSystem, path: []const u8) bool,
    unlinkFn: *const fn (self: *FileSystem, path: []const u8) bool,
    statFn: *const fn (self: *FileSystem, path: []const u8) ?StatInfo,
    truncateFn: *const fn (self: *FileSystem, handle: *FileHandle, size: u64) bool,
    seekFn: *const fn (self: *FileSystem, handle: *FileHandle, offset: u64) bool,
};

// File handle
pub const FileHandle = struct {
    fs: *FileSystem,
    inode: usize,
    offset: u64,
    flags: OpenFlags,
    data: ?*anyopaque,
};

// Maximum mounted filesystems
const MAX_MOUNTS: usize = 8;
const MAX_OPEN_FILES: usize = 32;

var mounts: [MAX_MOUNTS]FileSystem = undefined;
var mount_count: usize = 0;
var open_files: [MAX_OPEN_FILES]FileHandle = undefined;
var underlying_handles: [MAX_OPEN_FILES]?*FileHandle = @splat(null);
var file_used: [MAX_OPEN_FILES]bool = @splat(false);

pub fn isStaticHandle(handle: *const FileHandle) bool {
    const addr = @intFromPtr(handle);
    const start = @intFromPtr(&open_files[0]);
    const end = @intFromPtr(&open_files[MAX_OPEN_FILES - 1]) + @sizeOf(FileHandle);
    return addr >= start and addr < end;
}

// Current working directory
var cwd: [256]u8 = undefined;
var cwd_len: usize = 1;

pub fn init() void {
    mount_count = 0;
    cwd[0] = '/';
    cwd_len = 1;
    for (&file_used) |*u| u.* = false;
    for (&underlying_handles) |*h| h.* = null;
    serial.serialWrite("[VFS] Initialized\n");
}

pub fn mount(name: []const u8, mount_point: []const u8, fs: *FileSystem) bool {
    if (mount_count >= MAX_MOUNTS or mount_point.len == 0 or mount_point.len > 63) return false;
    if (isMountedAt(mount_point)) return false;

    @memset(&mounts[mount_count].name, 0);
    for (name, 0..) |ch, i| {
        if (i < 15) mounts[mount_count].name[i] = ch;
    }

    @memset(&mounts[mount_count].mount_point, 0);
    for (mount_point, 0..) |ch, i| {
        if (i < 63) mounts[mount_count].mount_point[i] = ch;
    }
    mounts[mount_count].mount_point_len = mount_point.len;
    mounts[mount_count].keep_prefix = false;

    mounts[mount_count].@"opaque" = fs.@"opaque";
    mounts[mount_count].openFn = fs.openFn;
    mounts[mount_count].closeFn = fs.closeFn;
    mounts[mount_count].readFn = fs.readFn;
    mounts[mount_count].writeFn = fs.writeFn;
    mounts[mount_count].readdirFn = fs.readdirFn;
    mounts[mount_count].mkdirFn = fs.mkdirFn;
    mounts[mount_count].unlinkFn = fs.unlinkFn;
    mounts[mount_count].statFn = fs.statFn;
    mounts[mount_count].truncateFn = fs.truncateFn;
    mounts[mount_count].seekFn = fs.seekFn;

    mount_count += 1;

    serial.serialWrite("[VFS] Mounted ");
    serial.serialWrite(name);
    serial.serialWrite(" at ");
    serial.serialWrite(mount_point);
    serial.serialWrite("\n");

    return true;
}

/// Bind same-named subtrees of an existing filesystem at the root.
/// Keep the prefix for operations, so /home/x maps to /home/x on disk.
pub fn bindSubtrees(source: []const u8, paths: []const []const u8) bool {
    const fs = findMount(source) orelse return false;
    if (fs.mount_point_len != source.len or mount_count + paths.len > MAX_MOUNTS) return false;
    for (paths) |path| {
        const st = fs.statFn(fs, path) orelse return false;
        if (st.file_type != .directory or isMountedAt(path)) return false;
    }
    const start = mount_count;
    for (paths) |path| {
        if (!mount(std.mem.sliceTo(&fs.name, 0), path, fs)) {
            mount_count = start;
            return false;
        }
        mounts[mount_count - 1].keep_prefix = true;
    }
    return true;
}

pub fn isMountedAt(mount_point: []const u8) bool {
    var i: usize = 0;
    while (i < mount_count) : (i += 1) {
        if (std.mem.eql(u8, mounts[i].mount_point[0..mounts[i].mount_point_len], mount_point)) {
            return true;
        }
    }
    return false;
}

fn findMount(path: []const u8) ?*FileSystem {
    var best_len: usize = 0;
    var best_idx: usize = 0;
    var i: usize = 0;
    while (i < mount_count) : (i += 1) {
        const mp = mounts[i].mount_point[0..mounts[i].mount_point_len];
        if (path.len >= mp.len) {
            var matches = true;
            for (mp, 0..) |ch, j| {
                if (path[j] != ch) {
                    matches = false;
                    break;
                }
            }
            if (matches and mp.len != 1 and path.len > mp.len and path[mp.len] != '/') matches = false;
            if (matches and mp.len > best_len) {
                best_len = mp.len;
                best_idx = i;
            }
        }
    }
    if (best_len > 0) return &mounts[best_idx];
    return null;
}

var path_resolve_buf: [256]u8 = undefined;

fn resolvePath(path: []const u8) []const u8 {
    // Build full path: absolute or CWD + relative
    var full_len: usize = 0;
    if (path.len > 0 and path[0] == '/') {
        for (path) |ch| {
            if (full_len < 255) { path_resolve_buf[full_len] = ch; full_len += 1; }
        }
    } else {
        const cwd_slice = cwd[0..cwd_len];
        for (cwd_slice) |ch| {
            if (full_len < 255) { path_resolve_buf[full_len] = ch; full_len += 1; }
        }
        if (full_len > 0 and path_resolve_buf[full_len - 1] != '/') {
            if (full_len < 255) { path_resolve_buf[full_len] = '/'; full_len += 1; }
        }
        for (path) |ch| {
            if (full_len < 255) { path_resolve_buf[full_len] = ch; full_len += 1; }
        }
    }

    // Normalize: resolve "." and ".." components
    var out: [256]u8 = undefined;
    var out_pos: usize = 0;
    var i: usize = 0;

    while (i < full_len) {
        // Skip multiple slashes
        if (path_resolve_buf[i] == '/') {
            i += 1;
            continue;
        }

        // Find end of this component
        var end = i;
        while (end < full_len and path_resolve_buf[end] != '/') : (end += 1) {}
        const comp = path_resolve_buf[i..end];

        if (comp.len == 1 and comp[0] == '.') {
            // "." — skip
        } else if (comp.len == 2 and comp[0] == '.' and comp[1] == '.') {
            // ".." — go up one level
            if (out_pos > 0) {
                // Find last '/' and truncate
                var j: i32 = @intCast(out_pos - 1);
                while (j >= 0) : (j -= 1) {
                    if (out[@intCast(j)] == '/') {
                        out_pos = @intCast(j);
                        break;
                    }
                    if (j == 0) {
                        out_pos = 0;
                        break;
                    }
                }
            }
        } else {
            // Normal component — append
            if (out_pos > 0 or (i > 0 and path_resolve_buf[i - 1] == '/')) {
                if (out_pos < 255) { out[out_pos] = '/'; out_pos += 1; }
            }
            for (comp) |ch| {
                if (out_pos < 255) { out[out_pos] = ch; out_pos += 1; }
            }
        }

        i = end;
    }

    // Empty result = root
    if (out_pos == 0) {
        out[0] = '/';
        out_pos = 1;
    }

    // Copy result back to path_resolve_buf
    var k: usize = 0;
    while (k < out_pos) : (k += 1) {
        path_resolve_buf[k] = out[k];
    }

    return path_resolve_buf[0..out_pos];
}

// Build a relative path within a FS that always starts with '/'
var rel_path_buf: [256]u8 = undefined;
fn makeRelPath(resolved: []const u8, fs: *const FileSystem) []const u8 {
    if (fs.keep_prefix) return resolved;
    const suffix = resolved[fs.mount_point_len..];
    if (suffix.len == 0 or suffix[0] == '/') {
        return suffix;
    }
    rel_path_buf[0] = '/';
    var i: usize = 0;
    while (i < suffix.len and i < 254) : (i += 1) {
        rel_path_buf[i + 1] = suffix[i];
    }
    return rel_path_buf[0 .. i + 1];
}

pub fn open(path: []const u8, flags: OpenFlags) ?*FileHandle {
    const resolved = resolvePath(path);
    const fs = findMount(resolved) orelse {
        serial.serialWrite("[VFS] No filesystem for path: ");
        serial.serialWrite(path);
        serial.serialWrite("\n");
        return null;
    };

    // Get relative path within mount (always starts with '/')
    const rel_path = makeRelPath(resolved, fs);

    const handle = fs.openFn(fs, rel_path, flags) orelse return null;

    // Find free file handle slot
    var i: usize = 0;
    while (i < MAX_OPEN_FILES) : (i += 1) {
        if (!file_used[i]) {
            open_files[i] = handle.*;
            underlying_handles[i] = handle;
            file_used[i] = true;
            return &open_files[i];
        }
    }

    // No free slot — close the handle
    fs.closeFn(fs, handle);
    return null;
}

pub fn close(handle: *FileHandle) void {
    // Find slot in open_files
    var i: usize = 0;
    while (i < MAX_OPEN_FILES) : (i += 1) {
        if (&open_files[i] == handle) {
            file_used[i] = false;
            const target = underlying_handles[i] orelse handle;
            underlying_handles[i] = null;
            if (target != handle) {
                target.* = handle.*;
            }
            target.fs.closeFn(target.fs, target);
            return;
        }
    }

    // Direct filesystem handle not managed by open_files
    handle.fs.closeFn(handle.fs, handle);
}

pub fn read(handle: *FileHandle, buf: []u8) usize {
    return handle.fs.readFn(handle.fs, handle, buf);
}

pub fn write(handle: *FileHandle, buf: []const u8) usize {
    return handle.fs.writeFn(handle.fs, handle, buf);
}

var readdir_scratch: [256]DirEntry = undefined;

pub fn readdirFrom(path: []const u8, cursor: usize, entries: []DirEntry) usize {
    if (entries.len == 0) return 0;
    const resolved = resolvePath(path);
    const fs = findMount(resolved) orelse return 0;
    const rel_path = makeRelPath(resolved, fs);
    const count = fs.readdirFn(fs, rel_path, &readdir_scratch);
    if (cursor >= count) return 0;
    const result_count = @min(entries.len, count - cursor);
    @memcpy(entries[0..result_count], readdir_scratch[cursor .. cursor + result_count]);
    return result_count;
}

pub fn readdir(path: []const u8, entries: []DirEntry) usize {
    return readdirFrom(path, 0, entries);
}

pub fn mkdir(path: []const u8) bool {
    const resolved = resolvePath(path);
    const fs = findMount(resolved) orelse return false;
    const rel_path = makeRelPath(resolved, fs);
    return fs.mkdirFn(fs, rel_path);
}

pub fn unlink(path: []const u8) bool {
    const resolved = resolvePath(path);
    const fs = findMount(resolved) orelse return false;
    const rel_path = makeRelPath(resolved, fs);
    return fs.unlinkFn(fs, rel_path);
}

pub fn stat(path: []const u8) ?StatInfo {
    const resolved = resolvePath(path);
    const fs = findMount(resolved) orelse return null;
    const rel_path = makeRelPath(resolved, fs);
    return fs.statFn(fs, rel_path);
}

pub fn truncate(handle: *FileHandle, size: u64) bool {
    return handle.fs.truncateFn(handle.fs, handle, size);
}

pub fn seek(handle: *FileHandle, offset: u64) bool {
    return handle.fs.seekFn(handle.fs, handle, offset);
}

pub fn getCwd() []const u8 {
    return cwd[0..cwd_len];
}

pub fn resolveAbsolute(path: []const u8) []const u8 {
    return resolvePath(path);
}

pub fn setCwd(path: []const u8) void {
    if (path.len < 256) {
        for (path, 0..) |ch, i| {
            cwd[i] = ch;
        }
        cwd_len = path.len;
    }
}

/// Remove the mount registered at `mount_point`. Open handles through it
/// become dangling; callers must ensure nothing is using the filesystem.
pub fn unmount(mount_point: []const u8) bool {
    var i: usize = 0;
    while (i < mount_count) : (i += 1) {
        const m = mounts[i].mount_point[0..mounts[i].mount_point_len];
        if (std.mem.eql(u8, m, mount_point)) {
            // Compaction moves later FileSystem objects too. Never invalidate
            // a live handle's fs pointer, even on an unrelated mount.
            for (file_used, 0..) |used, slot| {
                if (used and @intFromPtr(open_files[slot].fs) >= @intFromPtr(&mounts[i])) return false;
            }
            while (i + 1 < mount_count) : (i += 1) {
                mounts[i] = mounts[i + 1];
            }
            mount_count -= 1;
            return true;
        }
    }
    return false;
}

pub fn printMounts() void {
    vga.setColor(.cyan, .black);
    vga.write("\n=== Mounted Filesystems ===\n\n");
    vga.setColor(.white, .black);

    if (mount_count == 0) {
        vga.setColor(.light_gray, .black);
        vga.write("  No filesystems mounted\n\n");
        vga.setColor(.white, .black);
        return;
    }

    var i: usize = 0;
    while (i < mount_count) : (i += 1) {
        vga.write("  ");
        // Find name length
        var name_len: usize = 0;
        while (name_len < 16 and mounts[i].name[name_len] != 0) : (name_len += 1) {}
        vga.write(mounts[i].name[0..name_len]);
        vga.write(" on ");
        vga.write(mounts[i].mount_point[0..mounts[i].mount_point_len]);
        vga.write("\n");
    }
    vga.write("\n");
}
