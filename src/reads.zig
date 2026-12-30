//! `kanit run --check-reads`: the files a rule reads under the working
//! directory without declaring them. An inotify watch on every directory
//! outside the records reports each file closed without being written, and a
//! directory made during the run is watched from then on. A check run starts
//! one rule at a time, so every read belongs to the rule running, and so does
//! every file made meanwhile: a command may read back what it wrote. A file is
//! declared when it is, or lies under, one of the rule's inputs, outputs, log,
//! benchmark, diagnostics, workdir or attempt directory.
const std = @import("std");
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const mask = linux.IN.CLOSE_NOWRITE | linux.IN.CREATE | linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;

pub const Watch = struct {
    fd: sys.Fd,
    dirs: std.AutoHashMapUnmanaged(i32, [:0]const u8) = .empty,
    made: std.StringHashMapUnmanaged(void) = .empty,
    unwatched: u32 = 0,
    overflowed: bool = false,

    pub fn init(gpa: Allocator, root: []const u8) !Watch {
        const fd: sys.Fd = @intCast(try sys.check(linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK)));
        var self: Watch = .{ .fd = fd };
        errdefer self.deinit(gpa);
        try self.addTree(gpa, root);
        return self;
    }

    pub fn deinit(self: *Watch, gpa: Allocator) void {
        var it = self.dirs.valueIterator();
        while (it.next()) |d| gpa.free(d.*);
        self.dirs.deinit(gpa);
        self.forgetMade(gpa);
        self.made.deinit(gpa);
        sys.close(self.fd);
    }

    pub fn forgetMade(self: *Watch, gpa: Allocator) void {
        var it = self.made.keyIterator();
        while (it.next()) |p| gpa.free(p.*);
        self.made.clearRetainingCapacity();
    }

    fn addTree(self: *Watch, gpa: Allocator, dir: []const u8) !void {
        try self.add(gpa, dir);
        const p = try sys.z(gpa, dir);
        defer gpa.free(p);
        const dfd: sys.Fd = @intCast(sys.check(linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0)) catch return);
        const entries = entries: {
            defer sys.close(dfd);
            break :entries try sys.listEntries(gpa, dfd);
        };
        defer sys.freeEntries(gpa, entries);
        for (entries) |e| {
            if (records(e.name)) continue;
            const child = try std.fs.path.join(gpa, &.{ dir, e.name });
            defer gpa.free(child);
            const is_dir = e.kind == 4 or (e.kind == 0 and ((try sys.lstat(gpa, child)) orelse continue).isDir());
            if (is_dir) try self.addTree(gpa, child);
        }
    }

    fn add(self: *Watch, gpa: Allocator, dir: []const u8) !void {
        const p = try gpa.dupeZ(u8, dir);
        const wd = sys.check(linux.inotify_add_watch(self.fd, p, mask)) catch {
            gpa.free(p);
            self.unwatched += 1;
            return;
        };
        const gop = self.dirs.getOrPut(gpa, @intCast(wd)) catch |err| {
            gpa.free(p);
            return err;
        };
        if (gop.found_existing) gpa.free(gop.value_ptr.*);
        gop.value_ptr.* = p;
    }

    pub fn drain(self: *Watch, gpa: Allocator, scratch: Allocator, read: *std.ArrayList([]const u8)) !void {
        var buf: [16384]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const n = sys.check(linux.read(self.fd, &buf, buf.len)) catch return;
            if (n == 0) return;
            var off: usize = 0;
            while (off + @sizeOf(linux.inotify_event) <= n) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                off += @sizeOf(linux.inotify_event) + ev.len;
                if (ev.mask & linux.IN.Q_OVERFLOW != 0) self.overflowed = true;
                const dir = self.dirs.get(ev.wd) orelse continue;
                const name = std.mem.sliceTo(buf[off - ev.len .. off], 0);
                if (name.len == 0) continue;
                const path = try std.fs.path.join(scratch, &.{ dir, name });
                if (ev.mask & linux.IN.ISDIR != 0) {
                    if (ev.mask & linux.IN.CREATE != 0 and !records(name)) try self.addTree(gpa, path);
                    continue;
                }
                if (ev.mask & linux.IN.CREATE != 0) {
                    const gop = try self.made.getOrPut(gpa, path);
                    if (!gop.found_existing) gop.key_ptr.* = gpa.dupe(u8, path) catch |err| {
                        self.made.removeByPtr(gop.key_ptr);
                        return err;
                    };
                }
                if (ev.mask & linux.IN.CLOSE_NOWRITE != 0 and !self.made.contains(path)) try read.append(scratch, path);
            }
        }
    }
};

fn records(name: []const u8) bool {
    return std.mem.eql(u8, name, ".kanit") or std.mem.eql(u8, name, ".workz");
}

pub fn declared(r: *const workflow.Rule, path: []const u8, attempt_dir: []const u8) bool {
    for (r.input_abs) |p| if (within(path, p)) return true;
    for (r.output_abs) |p| if (within(path, p)) return true;
    for (r.diagnostics_abs) |p| if (within(path, p)) return true;
    if (r.log_abs) |p| if (within(path, p)) return true;
    if (r.benchmark_abs) |p| if (within(path, p)) return true;
    if (r.workdir_abs) |p| if (within(path, p)) return true;
    return within(path, attempt_dir);
}

pub fn within(path: []const u8, base: []const u8) bool {
    if (std.mem.eql(u8, path, base)) return true;
    return base.len > 0 and std.mem.startsWith(u8, path, base) and path.len > base.len and (path[base.len] == '/' or base[base.len - 1] == '/');
}
