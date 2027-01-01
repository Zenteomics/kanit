//! Linux system calls used by the engine: files, identity, clocks, randomness.
//!
//! kanit targets Linux only, so these wrappers call `std.os.linux` directly and
//! translate the errno values the engine distinguishes into Zig errors.
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const Error = error{
    FileNotFound,
    PathAlreadyExists,
    AccessDenied,
    Busy,
    NotDir,
    IsDir,
    NoSpace,
    Interrupted,
    WouldBlock,
    NoChild,
    NoProcess,
    InvalidArgument,
    PathTooLong,
    TooManyOpenFiles,
    Unexpected,
};

pub threadlocal var last_errno: linux.E = .SUCCESS;

pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last_errno = e;
    return switch (e) {
        .NOENT, .LOOP => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        .BUSY, .NOTEMPTY => error.Busy,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOSPC, .DQUOT => error.NoSpace,
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        .CHILD => error.NoChild,
        .SRCH => error.NoProcess,
        .INVAL => error.InvalidArgument,
        .NAMETOOLONG => error.PathTooLong,
        .MFILE, .NFILE => error.TooManyOpenFiles,
        else => error.Unexpected,
    };
}

const Failed = struct { err: anyerror, len: usize, path: [linux.PATH_MAX]u8 };

threadlocal var last_failed: Failed = .{ .err = error.Unexpected, .len = 0, .path = undefined };

fn failedAt(path: []const u8, err: anytype) @TypeOf(err) {
    last_failed.err = err;
    last_failed.len = @min(path.len, last_failed.path.len);
    @memcpy(last_failed.path[0..last_failed.len], path[0..last_failed.len]);
    return err;
}

pub fn failedPath(err: anyerror) ?[]const u8 {
    if (last_failed.len == 0 or last_failed.err != err) return null;
    return last_failed.path[0..last_failed.len];
}

pub fn errnoName() []const u8 {
    return @tagName(last_errno);
}

pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.PathAlreadyExists => "it already exists",
        error.AccessDenied => "permission denied, or a read-only file system",
        error.Busy => "busy, or a directory that is not empty",
        error.NotDir => "a part of the path is not a directory",
        error.IsDir => "it is a directory",
        error.NoSpace => "no space left on the device",
        error.PathTooLong => "the path, or a name in it, is longer than the file system takes",
        error.TooManyOpenFiles => "too many open files",
        error.FileTooBig => "the file is too large",
        error.ChangedWhileCopied => "it changed while it was copied",
        error.WriteFailed => "its output cannot be written",
        error.OutOfMemory => "out of memory",
        error.NestedDirectorySymlink => "it holds a symlink to a directory; declare that directory on its own",
        else => @errorName(err),
    };
}

pub fn z(gpa: Allocator, path: []const u8) ![:0]u8 {
    return gpa.dupeZ(u8, path);
}

pub const Fd = i32;

pub fn openRead(gpa: Allocator, path: []const u8) !Fd {
    const p = try z(gpa, path);
    defer gpa.free(p);
    return @intCast(check(linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) catch |err| return failedAt(path, err));
}

pub fn openFifo(gpa: Allocator, path: []const u8) !Fd {
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = try check(linux.mknodat(linux.AT.FDCWD, p, linux.S.IFIFO | 0o600, 0));
    return @intCast(try check(linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0)));
}

pub const WriteMode = enum { truncate, append, exclusive };

pub fn openWrite(gpa: Allocator, path: []const u8, mode: WriteMode) !Fd {
    const p = try z(gpa, path);
    defer gpa.free(p);
    var flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true };
    switch (mode) {
        .truncate => flags.TRUNC = true,
        .append => flags.APPEND = true,
        .exclusive => flags.EXCL = true,
    }
    return @intCast(check(linux.openat(linux.AT.FDCWD, p, flags, 0o644)) catch |err| return failedAt(path, err));
}

pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}

pub fn writeAll(fd: Fd, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = check(linux.write(fd, bytes[done..].ptr, bytes.len - done)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        done += n;
    }
}

pub fn read(fd: Fd, buf: []u8) !usize {
    while (true) {
        return check(linux.read(fd, buf.ptr, buf.len)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
    }
}

fn fsync(fd: Fd) !void {
    _ = try check(linux.fsync(fd));
}

pub fn fdatasync(fd: Fd) !void {
    _ = try check(linux.fdatasync(fd));
}

pub fn truncateFd(fd: Fd, len: u64) !void {
    _ = try check(linux.ftruncate(fd, @intCast(len)));
}

pub fn readFile(gpa: Allocator, path: []const u8) ![]u8 {
    const fd = try openRead(gpa, path);
    defer close(fd);
    const size: usize = if (statFd(fd)) |id| @intCast(id.size) else |_| 0;
    var list: std.ArrayList(u8) = try .initCapacity(gpa, size + 1);
    errdefer list.deinit(gpa);
    while (true) {
        if (list.unusedCapacitySlice().len == 0) try list.ensureUnusedCapacity(gpa, @max(list.items.len, 4096));
        const n = try read(fd, list.unusedCapacitySlice());
        if (n == 0) break;
        list.items.len += n;
    }
    return list.toOwnedSlice(gpa);
}

pub fn readHead(gpa: Allocator, path: []const u8, max: usize) ![]u8 {
    const fd = openRead(gpa, path) catch |err| switch (err) {
        error.FileNotFound => return gpa.alloc(u8, 0),
        else => return err,
    };
    defer close(fd);
    const out = try gpa.alloc(u8, max);
    errdefer gpa.free(out);
    var done: usize = 0;
    while (done < max) {
        const n = try check(linux.pread(fd, out[done..].ptr, max - done, @intCast(done)));
        if (n == 0) break;
        done += n;
    }
    return gpa.realloc(out, done);
}

pub fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

pub fn utf8Text(a: Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (n > 0 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + n])) {
            try out.appendSlice(a, bytes[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

pub fn readTail(gpa: Allocator, path: []const u8, max: usize) ![]u8 {
    const fd = openRead(gpa, path) catch |err| switch (err) {
        error.FileNotFound => return gpa.alloc(u8, 0),
        else => return err,
    };
    defer close(fd);
    const size = (try statFd(fd)).size;
    const start = if (size > max) size - max else 0;
    const len: usize = @intCast(size - start);
    const out = try gpa.alloc(u8, len);
    errdefer gpa.free(out);
    var done: usize = 0;
    while (done < len) {
        const n = try check(linux.pread(fd, out[done..].ptr, len - done, @intCast(start + done)));
        if (n == 0) break;
        done += n;
    }
    return out[0..done];
}

pub fn writeFileAtomic(gpa: Allocator, path: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    {
        const fd = try openWrite(gpa, tmp, .truncate);
        defer close(fd);
        try writeAll(fd, bytes);
        try fsync(fd);
    }
    try rename(gpa, tmp, path);
    try fsyncDir(gpa, std.fs.path.dirname(path) orelse ".");
}

pub fn writeFileReplace(gpa: Allocator, path: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    try writeFile(gpa, tmp, bytes);
    try rename(gpa, tmp, path);
}

pub fn writeFile(gpa: Allocator, path: []const u8, bytes: []const u8) !void {
    const fd = try openWrite(gpa, path, .truncate);
    defer close(fd);
    try writeAll(fd, bytes);
}

pub fn openDir(gpa: Allocator, path: []const u8) !Fd {
    const p = try z(gpa, path);
    defer gpa.free(p);
    return @intCast(try check(linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0)));
}

fn fsyncDir(gpa: Allocator, path: []const u8) !void {
    const fd = try openDir(gpa, path);
    defer close(fd);
    try fsync(fd);
}

pub fn rename(gpa: Allocator, from: []const u8, to: []const u8) !void {
    const a = try z(gpa, from);
    defer gpa.free(a);
    const b = try z(gpa, to);
    defer gpa.free(b);
    _ = check(linux.renameat(linux.AT.FDCWD, a, linux.AT.FDCWD, b)) catch |err| return failedAt(to, err);
}

pub const Space = struct { free_mib: u64, total_mib: u64 };

const StatFs = extern struct {
    type: c_long,
    bsize: c_long,
    blocks: c_ulong,
    bfree: c_ulong,
    bavail: c_ulong,
    files: c_ulong,
    ffree: c_ulong,
    fsid: [2]c_int,
    namelen: c_long,
    frsize: c_long,
    flags: c_long,
    spare: [4]c_long,
};

pub fn space(gpa: Allocator, path: []const u8) !Space {
    const p = try z(gpa, path);
    defer gpa.free(p);
    var st: StatFs = undefined;
    _ = try check(linux.syscall2(.statfs, @intFromPtr(p.ptr), @intFromPtr(&st)));
    const unit: u64 = @intCast(if (st.frsize > 0) st.frsize else st.bsize);
    return .{ .free_mib = st.bavail * unit / (1024 * 1024), .total_mib = st.blocks * unit / (1024 * 1024) };
}

pub fn symlink(gpa: Allocator, target: []const u8, path: []const u8) !void {
    const t = try z(gpa, target);
    defer gpa.free(t);
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = try check(linux.symlinkat(t, linux.AT.FDCWD, p));
}

pub fn unlink(gpa: Allocator, path: []const u8) !void {
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = check(linux.unlinkat(linux.AT.FDCWD, p, 0)) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn mkdir(gpa: Allocator, path: []const u8) !void {
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = check(linux.mkdirat(linux.AT.FDCWD, p, 0o755)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return failedAt(path, err),
    };
}

pub fn mkdirAll(gpa: Allocator, path: []const u8) !void {
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = check(linux.mkdirat(linux.AT.FDCWD, p, 0o755)) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse return err;
            try mkdirAll(gpa, parent);
            return mkdir(gpa, path);
        },
        else => return failedAt(path, err),
    };
}

pub fn rmdir(gpa: Allocator, path: []const u8) !void {
    const p = try z(gpa, path);
    defer gpa.free(p);
    _ = try check(linux.unlinkat(linux.AT.FDCWD, p, linux.AT.REMOVEDIR));
}

pub const Identity = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime_ns: i128,
    ctime_ns: i128,
    mode: u32,

    pub fn isDir(self: Identity) bool {
        return self.mode & 0o170000 == 0o040000;
    }

    pub fn isReg(self: Identity) bool {
        return self.mode & 0o170000 == 0o100000;
    }

    pub fn isLink(self: Identity) bool {
        return self.mode & 0o170000 == 0o120000;
    }

    pub fn format(self: Identity, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}:{d}:{d}", .{ self.ino, self.size, self.mtime_ns, self.ctime_ns });
    }
};

fn toNs(t: linux.statx_timestamp) i128 {
    return @as(i128, t.sec) * std.time.ns_per_s + t.nsec;
}

const statx_mask: linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true, .CTIME = true, .NLINK = true };

fn fromStatx(s: linux.Statx) Identity {
    return .{
        .dev = (@as(u64, s.dev_major) << 32) | s.dev_minor,
        .ino = s.ino,
        .size = s.size,
        .mtime_ns = toNs(s.mtime),
        .ctime_ns = toNs(s.ctime),
        .mode = s.mode,
    };
}

pub fn stat(gpa: Allocator, path: []const u8) !?Identity {
    const p = try z(gpa, path);
    defer gpa.free(p);
    var s: linux.Statx = undefined;
    _ = check(linux.statx(linux.AT.FDCWD, p, 0, statx_mask, &s)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return fromStatx(s);
}

pub fn lstat(gpa: Allocator, path: []const u8) !?Identity {
    const p = try z(gpa, path);
    defer gpa.free(p);
    var s: linux.Statx = undefined;
    _ = check(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, statx_mask, &s)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return fromStatx(s);
}

pub fn statFd(fd: Fd) !Identity {
    var s: linux.Statx = undefined;
    _ = try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, statx_mask, &s));
    return fromStatx(s);
}

pub fn exists(gpa: Allocator, path: []const u8) bool {
    return (lstat(gpa, path) catch null) != null;
}

pub fn realNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn monoNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn formatTime(w: *std.Io.Writer, ns: i128) !void {
    const secs: u64 = @intCast(@divFloor(ns, std.time.ns_per_s));
    const ms: u64 = @intCast(@divFloor(@mod(ns, std.time.ns_per_s), std.time.ns_per_ms));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), ms,
    });
}

pub fn randomBytes(buf: []u8) void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = check(linux.getrandom(buf[done..].ptr, buf.len - done, 0)) catch continue;
        done += n;
    }
}

pub const Digest = [64]u8;

const copy_block = 1 << 20;

pub fn sameBytes(gpa: Allocator, x: []const u8, y: []const u8) !bool {
    const p = try openRead(gpa, x);
    defer close(p);
    const q = try openRead(gpa, y);
    defer close(q);
    const buf = try gpa.alloc(u8, 2 * copy_block);
    defer gpa.free(buf);
    while (true) {
        const n = try readFull(p, buf[0..copy_block]);
        const m = try readFull(q, buf[copy_block..]);
        if (n != m or !std.mem.eql(u8, buf[0..n], buf[copy_block..][0..m])) return false;
        if (n < copy_block) return true;
    }
}

fn readFull(fd: Fd, buf: []u8) !usize {
    var n: usize = 0;
    while (n < buf.len) {
        const k = try read(fd, buf[n..]);
        if (k == 0) break;
        n += k;
    }
    return n;
}

pub const Copied = struct { shared: bool, id: Identity };

pub fn copyFile(gpa: Allocator, from: []const u8, to: []const u8, how: enum { whole, plain }) !Copied {
    const in = try openRead(gpa, from);
    defer close(in);
    const was = try statFd(in);
    const final = try z(gpa, to);
    defer gpa.free(final);
    const dir = try z(gpa, std.fs.path.dirname(to) orelse ".");
    defer gpa.free(dir);
    const rc = if (how == .whole)
        linux.openat(linux.AT.FDCWD, dir, .{ .ACCMODE = .RDWR, .DIRECTORY = true, .TMPFILE = true, .CLOEXEC = true }, 0o600)
    else
        0;
    const unnamed = how == .whole and linux.errno(rc) == .SUCCESS;
    const named = if (how == .whole) try std.fmt.allocPrint(gpa, "{s}.tmp", .{to}) else try gpa.dupe(u8, to);
    defer gpa.free(named);
    if (!unnamed and how == .whole and exists(gpa, to)) return failedAt(to, error.PathAlreadyExists);
    const out: Fd = if (unnamed) @intCast(rc) else try openWrite(gpa, named, if (how == .whole) .truncate else .exclusive);
    defer close(out);
    errdefer if (!unnamed) unlink(gpa, named) catch {};
    const FICLONE = 0x40049409;
    const shared = linux.errno(linux.ioctl(out, FICLONE, @intCast(in))) == .SUCCESS;
    if (!shared) {
        const buf = try gpa.alloc(u8, copy_block);
        defer gpa.free(buf);
        while (true) {
            const n = try read(in, buf);
            if (n == 0) break;
            writeAll(out, buf[0..n]) catch |err| return failedAt(to, err);
        }
    }
    if (!std.meta.eql(was, try statFd(in))) return failedAt(from, error.ChangedWhileCopied);
    _ = try check(linux.fchmod(out, was.mode & 0o777));
    const mtime: linux.timespec = .{
        .sec = @intCast(@divFloor(was.mtime_ns, std.time.ns_per_s)),
        .nsec = @intCast(@mod(was.mtime_ns, std.time.ns_per_s)),
    };
    _ = try check(linux.futimens(out, &.{ mtime, mtime }));
    if (unnamed) {
        var name: [32]u8 = undefined;
        const open = std.fmt.bufPrintZ(&name, "/proc/self/fd/{d}", .{out}) catch unreachable;
        _ = check(linux.linkat(linux.AT.FDCWD, open, linux.AT.FDCWD, final, linux.AT.SYMLINK_FOLLOW)) catch |err| return failedAt(to, err);
    } else if (how == .whole) try rename(gpa, named, to);
    return .{ .shared = shared, .id = was };
}

pub fn sha256File(gpa: Allocator, path: []const u8) !Digest {
    const fd = try openRead(gpa, path);
    defer close(fd);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    while (true) {
        const n = try read(fd, buf);
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

pub fn sha256Bytes(bytes: []const u8) Digest {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}

pub const self_exe: [:0]const u8 = "/proc/self/exe";

pub fn childExe(a: Allocator) ![:0]const u8 {
    const path = try selfExe(a);
    if (std.mem.endsWith(u8, path, " (deleted)")) return self_exe;
    return a.dupeZ(u8, path);
}

pub fn selfExe(gpa: Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = try check(linux.readlinkat(linux.AT.FDCWD, "/proc/self/exe", &buf, buf.len));
    return gpa.dupe(u8, buf[0..n]);
}

pub fn cwd(gpa: Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = try check(linux.getcwd(&buf, buf.len));
    return gpa.dupe(u8, buf[0 .. n - 1]);
}

pub fn absolute(gpa: Allocator, base: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(gpa, &.{path});
    return std.fs.path.resolve(gpa, &.{ base, path });
}

pub fn readlink(gpa: Allocator, path: []const u8) ![]u8 {
    const p = try z(gpa, path);
    defer gpa.free(p);
    var buf: [4096]u8 = undefined;
    const n = try check(linux.readlinkat(linux.AT.FDCWD, p, &buf, buf.len));
    return gpa.dupe(u8, buf[0..n]);
}

pub fn realpath(gpa: Allocator, path: []const u8) !?[]u8 {
    const p = try z(gpa, path);
    defer gpa.free(p);
    const fd = check(linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDONLY, .PATH = true, .CLOEXEC = true }, 0)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer close(@intCast(fd));
    var link: [64]u8 = undefined;
    const proc = try std.fmt.bufPrintZ(&link, "/proc/self/fd/{d}", .{fd});
    var buf: [4096]u8 = undefined;
    const n = try check(linux.readlinkat(linux.AT.FDCWD, proc, &buf, buf.len));
    return try gpa.dupe(u8, buf[0..n]);
}

pub fn byText(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn dirNames(gpa: Allocator, a: Allocator, path: []const u8) !?[]const []const u8 {
    const p = try z(gpa, path);
    defer gpa.free(p);
    const fd: Fd = @intCast(check(linux.openat(
        linux.AT.FDCWD,
        p,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
        0,
    )) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    });
    defer close(fd);
    var names: std.ArrayList([]const u8) = .empty;
    var entries: DirEntries = .{ .fd = fd };
    while (try entries.next()) |e| {
        if (e.name[0] == '.') continue;
        try names.append(a, try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, byText);
    return names.items;
}

pub const Listed = struct { name: [:0]u8, kind: u8 };

pub fn listEntries(gpa: Allocator, fd: Fd) ![]Listed {
    var list: std.ArrayList(Listed) = .empty;
    errdefer {
        for (list.items) |e| gpa.free(e.name);
        list.deinit(gpa);
    }
    var entries: DirEntries = .{ .fd = fd };
    while (try entries.next()) |e| {
        const name = try gpa.dupeZ(u8, e.name);
        list.append(gpa, .{ .name = name, .kind = e.kind }) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return list.toOwnedSlice(gpa);
}

pub fn freeEntries(gpa: Allocator, list: []Listed) void {
    for (list) |e| gpa.free(e.name);
    gpa.free(list);
}

pub const DirEntries = struct {
    fd: Fd,
    buf: [16384]u8 align(8) = undefined,
    n: usize = 0,
    off: usize = 0,

    pub const Entry = struct { name: []const u8, kind: u8 };

    pub fn next(self: *DirEntries) Error!?Entry {
        while (true) {
            if (self.off >= self.n) {
                self.n = try check(linux.getdents64(self.fd, &self.buf, self.buf.len));
                self.off = 0;
                if (self.n == 0) return null;
            }
            const reclen = std.mem.readInt(u16, self.buf[self.off + 16 ..][0..2], .little);
            const kind = self.buf[self.off + 18];
            const name = std.mem.sliceTo(self.buf[self.off + 19 .. self.off + reclen], 0);
            self.off += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .kind = kind };
        }
    }
};

// --- Terminals ---

pub fn isTerminal(fd: Fd) bool {
    var t: linux.termios = undefined;
    return linux.errno(linux.tcgetattr(fd, &t)) == .SUCCESS;
}

pub fn colorOn(fd: Fd, env: *const std.process.Environ.Map) bool {
    if (!isTerminal(fd)) return false;
    if (env.get("NO_COLOR")) |v| if (v.len > 0) return false;
    if (env.get("TERM")) |t| if (std.mem.eql(u8, t, "dumb")) return false;
    return true;
}

pub const TerminalSize = struct { cols: usize, rows: usize };

pub fn terminalSize(fd: Fd) TerminalSize {
    var ws: std.posix.winsize = undefined;
    if (linux.errno(
        linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws)),
    ) != .SUCCESS or ws.col == 0 or ws.row == 0) return .{ .cols = 80, .rows = 24 };
    return .{ .cols = ws.col, .rows = ws.row };
}

pub fn blankControls(s: []u8) []u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var c = s[i];
        if (c == 0x1b) {
            i = escapeEnd(s, i) - 1;
            continue;
        }
        if (c == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) {
            c = ' ';
            i += 1;
        } else if (c < 0x20 or c == 0x7f) c = ' ';
        s[w] = c;
        w += 1;
    }
    return s[0..w];
}

fn escapeEnd(s: []const u8, start: usize) usize {
    var i = start + 1;
    if (i == s.len) return i;
    if (s[i] == ']') {
        const bell = std.mem.indexOfScalarPos(u8, s, i, 0x07) orelse s.len;
        const end = std.mem.indexOfPos(u8, s, i, "\x1b\\") orelse s.len;
        if (bell == s.len and end == s.len) return i + 1;
        return if (bell < end) bell + 1 else end + 2;
    }
    const control = s[i] == '[';
    if (control) i += 1;
    while (i < s.len and s[i] >= 0x20 and s[i] < @as(u8, if (control) 0x40 else 0x30)) i += 1;
    return if (i < s.len and s[i] >= 0x30 and s[i] < 0x7f) i + 1 else i;
}

pub fn lineShown(raw: []const u8) []const u8 {
    const line = std.mem.trimEnd(u8, raw, " \r");
    return if (std.mem.lastIndexOfScalar(u8, line, '\r')) |i| line[i + 1 ..] else line;
}
