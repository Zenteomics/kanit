//! What a change of `PATH` means for a rule: the programs it finds, not its
//! text.
//!
//! Each record names the environment its rule ran with. While that one means
//! the same for the rule as the present one, the rule's key is computed with
//! the recorded text, so the key and those of the rules after it stay as they
//! are. A container rule gets the `PATH` of its image, so this one means
//! nothing to it, unless `--pass-env` hands it over.
//!
//! Two texts that name the same folders in the same order find the same
//! programs. Otherwise every program is looked up in both, and one that is
//! found in another folder, is gone or is new counts for the rules whose
//! command names it, or names a script that does, by its path or as a program.
//! What such a script calls in turn is not followed. A program is the same only in the same folder: the
//! `python3` of a virtual environment is a link to the system's, and finds
//! other packages. An entry that is not absolute means another folder for each
//! rule, and a folder that cannot be listed hides what it holds; where the
//! folders differ and one of these is among them, the text counts.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const state = @import("state.zig");
const workflow = @import("workflow.zig");
const files = @import("named.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Moved = struct { name: []const u8, was: ?[]const u8, now: ?[]const u8, script: ?[]const u8 = null };

const Comparison = struct {
    was: []const u8,
    rest: bool,
    handed: bool,
    text: bool = false,
    moved: std.StringArrayHashMapUnmanaged(Moved) = .empty,
    found: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    scripts: std.StringHashMapUnmanaged(?Moved) = .empty,
};

pub const Environment = struct {
    gpa: Allocator,
    a: Allocator,
    root: []const u8,
    text: []const u8,
    known: std.StringHashMapUnmanaged(*Comparison) = .empty,
    folders: std.StringHashMapUnmanaged(?[]const []const u8) = .empty,

    pub fn init(gpa: Allocator, a: Allocator, root: []const u8, text: []const u8) Environment {
        return .{ .gpa = gpa, .a = a, .root = root, .text = text };
    }

    pub fn of(self: *Environment, st: *const state.State, r: *const workflow.Rule) ![]const u8 {
        const c = (try self.recorded(st, r)) orelse return self.text;
        if (!c.rest) return self.text;
        if (r.container != null) return c.was;
        return if (c.text or try self.named(c, r) != null) self.text else c.was;
    }

    pub fn counts(self: *Environment, st: *const state.State, r: *const workflow.Rule) !bool {
        const c = (try self.recorded(st, r)) orelse return false;
        return c.handed or (r.container == null and (c.text or try self.named(c, r) != null));
    }

    pub fn moved(self: *Environment, st: *const state.State, r: *const workflow.Rule) !?Moved {
        const c = (try self.recorded(st, r)) orelse return null;
        return if (r.container != null or c.text) null else try self.named(c, r);
    }

    fn recorded(self: *Environment, st: *const state.State, r: *const workflow.Rule) !?*Comparison {
        const e = st.data.rules.map.get(r.name) orelse return null;
        const was = st.data.envs.map.get(e.env) orelse return null;
        return if (eql(u8, was, self.text)) null else try self.compare(was);
    }

    fn compare(self: *Environment, was: []const u8) !*Comparison {
        if (self.known.get(was)) |c| return c;
        const c = try self.a.create(Comparison);
        const x = split(was);
        const y = split(self.text);
        c.* = .{ .was = try self.a.dupe(u8, was), .rest = eql(u8, x.rest, y.rest), .handed = !eql(u8, x.path, y.path) and (hands(x.rest) or hands(y.rest)) };
        try self.known.put(self.a, c.was, c);
        if (!eql(u8, x.path, y.path)) try self.lookUp(c, x.path, y.path);
        return c;
    }

    fn lookUp(self: *Environment, c: *Comparison, was: []const u8, now: []const u8) !void {
        const before = try self.entries(was);
        const after = try self.entries(now);
        if (sameEntries(before, after)) return;
        const x = try self.find(before);
        const y = try self.find(after);
        if (x == null or y == null) {
            c.text = true;
            return;
        }
        for (x.?.keys(), x.?.values()) |name, folder| {
            const there = y.?.get(name);
            if (there == null or !eql(u8, there.?, folder)) try c.moved.put(self.a, name, .{ .name = name, .was = folder, .now = there });
        }
        for (y.?.keys(), y.?.values()) |name, folder| {
            if (!x.?.contains(name)) try c.moved.put(self.a, name, .{ .name = name, .was = null, .now = folder });
        }
        c.found = y.?;
    }

    fn entries(self: *Environment, path: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, path, ':');
        next: while (it.next()) |entry| {
            const folder = if (std.fs.path.isAbsolute(entry)) (sys.realpath(self.a, entry) catch entry) orelse continue else entry;
            for (out.items) |o| if (eql(u8, o, folder)) continue :next;
            try out.append(self.a, folder);
        }
        return out.items;
    }

    fn find(self: *Environment, folders: []const []const u8) !?std.StringArrayHashMapUnmanaged([]const u8) {
        var found: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for (folders) |folder| {
            const names = (try self.programsIn(folder)) orelse return null;
            for (names) |name| {
                const gop = try found.getOrPut(self.a, name);
                if (!gop.found_existing) gop.value_ptr.* = folder;
            }
        }
        return found;
    }

    fn programsIn(self: *Environment, folder: []const u8) !?[]const []const u8 {
        if (self.folders.get(folder)) |names| return names;
        const names = self.list(folder) catch |err| if (err == error.OutOfMemory) return err else null;
        try self.folders.put(self.a, folder, names);
        return names;
    }

    fn list(self: *Environment, folder: []const u8) !?[]const []const u8 {
        if (!std.fs.path.isAbsolute(folder)) return null;
        const id = (try sys.stat(self.gpa, folder)) orelse return null;
        if (!id.isDir()) return &.{};
        const fd = try sys.openDir(self.gpa, folder);
        defer sys.close(fd);
        var out: std.ArrayList([]const u8) = .empty;
        var it: sys.DirEntries = .{ .fd = fd };
        while (try it.next()) |e| {
            if (e.kind == linux.DT.DIR) continue;
            const name = try self.a.dupeZ(u8, e.name);
            if (linux.errno(linux.faccessat(fd, name, linux.X_OK, 0)) != .SUCCESS) continue;
            if (e.kind != linux.DT.REG) {
                const target = (try sys.stat(self.gpa, try std.fs.path.join(self.a, &.{ folder, name }))) orelse continue;
                if (!target.isReg()) continue;
            }
            try out.append(self.a, name);
        }
        return out.items;
    }

    fn named(self: *Environment, c: *Comparison, r: *const workflow.Rule) !?Moved {
        if (c.moved.count() == 0) return null;
        if (movedIn(c, r.shell)) |m| return m;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const t = scratch.allocator();
        for (try files.wordsOf(t, r.shell)) |word| {
            if (word.written) continue;
            if (try self.inScript(c, try std.fs.path.resolve(t, &.{ r.workdir_abs orelse self.root, word.text }))) |m| return m;
        }
        var words = std.mem.tokenizeAny(u8, r.shell, separators);
        while (words.next()) |word| if (c.found.get(word)) |folder| {
            if (try self.inScript(c, try std.fs.path.join(t, &.{ folder, word }))) |m| return m;
        };
        return null;
    }

    fn inScript(self: *Environment, c: *Comparison, path: []const u8) !?Moved {
        if (c.scripts.get(path)) |m| return m;
        const text = (readScript(self.gpa, path) catch |err| if (err == error.OutOfMemory) return err else return null) orelse return null;
        defer self.gpa.free(text);
        const own = try self.a.dupe(u8, path);
        var m = movedIn(c, text);
        if (m) |*x| x.script = workflow.keyPath(self.root, own);
        try c.scripts.put(self.a, own, m);
        return m;
    }

    pub fn unnamed(self: *Environment, st: *const state.State, rules: []const workflow.Rule, reused: []const bool) !?Unnamed {
        var first: ?Moved = null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var given: std.StringHashMapUnmanaged(void) = .empty;
        var told: std.AutoHashMapUnmanaged(*const Comparison, void) = .empty;
        for (rules, reused) |*r, x| if (!x) if (try self.moved(st, r)) |m| try given.put(self.a, m.name, {});
        for (rules, reused) |*r, x| {
            if (!x or r.container != null) continue;
            const c = (try self.recorded(st, r)) orelse continue;
            if (!c.rest or c.text or (try told.getOrPut(self.a, c)).found_existing) continue;
            for (c.moved.values()) |m| {
                if (m.was == null or given.contains(m.name)) continue;
                if (first == null or std.mem.lessThan(u8, m.name, first.?.name)) first = m;
                try seen.put(self.a, m.name, {});
            }
        }
        return if (first) |m| .{ .first = m, .count = seen.count() } else null;
    }
};

pub const Unnamed = struct { first: Moved, count: usize };

pub fn writeMoved(w: *std.Io.Writer, m: Moved) !void {
    if (m.now) |now| try w.print("{s} is {s}/{s}", .{ m.name, now, m.name }) else try w.print("{s} is gone", .{m.name});
    if (m.was) |was| try w.print(", was {s}/{s}", .{ was, m.name }) else try w.writeAll(", was not found");
    if (m.script) |script| try w.print(", named in {s}", .{script});
}

// --- Scripts ---

const endings = [_][]const u8{ ".sh", ".bash", ".py", ".R", ".r", ".pl", ".awk", ".rb", ".jl", ".lua" };

fn readScript(gpa: Allocator, path: []const u8) !?[]const u8 {
    const id = (try sys.stat(gpa, path)) orelse return null;
    if (!id.isReg()) return null;
    const fd = try sys.openRead(gpa, path);
    defer sys.close(fd);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    const script = for (endings) |e| {
        if (std.mem.endsWith(u8, path, e)) break true;
    } else false;
    while (true) {
        try text.ensureUnusedCapacity(gpa, 4096);
        const before = text.items.len;
        const n = try sys.read(fd, text.unusedCapacitySlice());
        text.items.len += n;
        const end = std.mem.indexOfScalarPos(u8, text.items, before, 0);
        if (end) |k| text.items.len = k;
        if (before == 0 and !script and !std.mem.startsWith(u8, text.items, "#!")) text.items.len = 0;
        if (n == 0 or end != null or text.items.len == 0) return try text.toOwnedSlice(gpa);
    }
}

// --- Words and folders ---

fn movedIn(c: *const Comparison, text: []const u8) ?Moved {
    var words = std.mem.tokenizeAny(u8, text, separators);
    while (words.next()) |word| if (c.moved.get(word)) |m| return m;
    return null;
}

const separators = " \t\r\n\"'`\\$;&|()<>{}[]=,:!#*?~%^";

fn sameEntries(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!eql(u8, p, q)) return false;
    return true;
}

fn hands(rest: []const u8) bool {
    return std.mem.indexOf(u8, rest, "\nPATH") != null;
}

const Parts = struct { path: []const u8, rest: []const u8 };

fn split(text: []const u8) Parts {
    const end = for ([_][]const u8{ "\nLANG=", "\nLANG unset\n" }) |next| {
        if (std.mem.indexOf(u8, text, next)) |k| break k;
    } else return .{ .path = text, .rest = "" };
    const line = text[0..end];
    return .{ .path = if (std.mem.startsWith(u8, line, "PATH=")) line["PATH=".len..] else line, .rest = text[end..] };
}
