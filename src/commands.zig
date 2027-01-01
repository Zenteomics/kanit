//! What the commands of rules use: the undeclared paths and the programs they
//! name, and the files a check run sees them read.
//!
//! A word of a command is only a guess at what it reads, so an undeclared path is
//! noted and decides nothing. It counts when it has a slash or a dot, holds
//! nothing the shell expands, and names something that exists. Left out are files
//! the command redirects into, files beside the rule's outputs, folders that hold
//! something declared, and system folders. A folder is compared by the entries
//! directly in it, listed once for all rules.
//!
//! `PATH` counts for the programs it finds, not for its text. While the recorded
//! text means the same for a rule as the present one, its key is computed with the
//! recorded text and stays as it is. A program is the same only in the same
//! folder, since the `python3` of a virtual environment finds other packages than
//! the one it links to. One that moved, is gone or is new counts for the rules
//! whose command names it, or names a script that does; what such a script calls
//! in turn is not followed. Where an entry is relative or a folder cannot be
//! listed, the text counts. Container rules get the `PATH` of their image.
//!
//! A check run starts one rule at a time and watches every folder outside the
//! records with inotify, so each read belongs to the rule running, and so does
//! each file made meanwhile, which the command may read back.
const std = @import("std");
const sys = @import("sys.zig");
const records = @import("records.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const state = @import("state.zig");
const tracker = @import("tracker.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const linux = std.os.linux;

pub const Path = struct { path: []const u8, exists: bool, producer: ?usize = null };

pub const Seen = struct { path: []const u8, id: []const u8 };

const system = [_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/dev", "/proc", "/sys", "/run", "/tmp", "/var/tmp", "/nix/store", "/snap" };

pub fn undeclared(gpa: Allocator, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize) ![]const Path {
    const r = &wf.rules[i];
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const t = scratch.allocator();
    const base = r.workdir_abs orelse wf.root;
    const words = try wordsOf(t, r.shell);
    if (words.len == 0) return &.{};
    var spelled: std.StringHashMapUnmanaged(void) = .empty;
    if (r.workdir_abs == null) for ([_][]const []const u8{ r.input, r.output }) |list| for (list) |p| try spelled.put(t, p, {});
    for (words) |word| {
        if (!word.written and !spelled.contains(word.text)) break;
    } else return &.{};
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const []const u8{ r.input_abs, r.output_abs, r.diagnostics_abs }) |list| for (list) |p| try declared.put(t, p, {});
    for ([_]?[]const u8{ r.log_abs, r.benchmark_abs, r.workdir_abs }) |p| if (p) |x| try declared.put(t, x, {});
    for (r.mounts) |m| try declared.put(t, m.source_abs, {});
    for (r.links) |l| try declared.put(t, l.target_abs, {});
    var own: std.StringHashMapUnmanaged(void) = .empty;
    for (r.output_abs) |o| if (std.fs.path.dirname(o)) |d| if (!eql(u8, d, wf.root)) try own.put(t, d, {});

    var out: std.ArrayList(Path) = .empty;
    var tried: std.StringHashMapUnmanaged(void) = .empty;
    for (words) |word| if (word.written) try own.put(t, try std.fs.path.resolve(t, &.{ base, word.text }), {});
    for (words) |word| {
        if (word.written or spelled.contains(word.text)) continue;
        const path = try std.fs.path.resolve(t, &.{ base, word.text });
        if ((try tried.getOrPut(t, path)).found_existing) continue;
        if (workflow.within(path, wf.root) or outOfReach(wf.root, path) or inside(&declared, path) or inside(&own, path)) continue;
        if (r.container != null and !visible(wf, r, path)) continue;
        const producer = g.producer.get(path);
        const id = sys.stat(gpa, path) catch continue;
        if (id == null and producer == null) continue;
        if (id) |x| if (x.isDir() and holdsDeclared(&declared, path)) continue;
        try out.append(a, .{ .path = try a.dupe(u8, path), .exists = id != null, .producer = producer });
    }
    return out.items;
}

pub fn ordered(a: Allocator, g: *const graph.Graph, before: usize, after: usize) !bool {
    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var open: std.ArrayList(usize) = .empty;
    try open.append(a, after);
    while (open.pop()) |i| {
        if (i == before) return true;
        if ((try seen.getOrPut(a, i)).found_existing) continue;
        try open.appendSlice(a, g.parents[i]);
    }
    return false;
}

// --- Since the rule ran ---

pub const Compared = struct { path: []const u8, changed: bool };

pub fn sinceRun(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8, finished: []const u8) ![]const Compared {
    const gpa = folders.gpa;
    const found = try undeclared(gpa, a, wf, g, i);
    var out: std.ArrayList(Compared) = .empty;
    var record: ?Recorded = null;
    for (found) |p| {
        if (!p.exists) continue;
        if (p.producer) |q| if (try ordered(a, g, q, i)) continue;
        if (record == null) record = try Recorded.load(gpa, a, attempt);
        const was = for (record.?.undeclared) |s| {
            if (eql(u8, s.path, workflow.keyPath(wf.root, p.path))) break s.id;
        } else null;
        const changed = if (was) |id|
            !eql(u8, id, (identity(folders, a, p.path) catch continue) orelse "")
        else
            !folders.standsIn(p.path) and changedAfter(folders, p.path, (tracker.parseTime(finished) orelse continue) + std.time.ns_per_ms) catch continue;
        try out.append(a, .{ .path = p.path, .changed = changed });
    }
    return out.items;
}

pub fn anyChanged(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8, finished: []const u8) !bool {
    for (try sinceRun(folders, a, wf, g, i, attempt, finished)) |p| if (p.changed) return true;
    return false;
}

pub const Was = struct { path: []const u8, was: ?[]const u8 };

pub fn undeclaredThen(gpa: Allocator, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8) ![]const Was {
    const found = try undeclared(gpa, a, wf, g, i);
    if (found.len == 0) return &.{};
    const record = try Recorded.load(gpa, a, attempt);
    var out: std.ArrayList(Was) = .empty;
    for (found) |p| if (p.exists) try out.append(a, .{ .path = p.path, .was = for (record.undeclared) |s| {
        if (eql(u8, s.path, workflow.keyPath(wf.root, p.path))) break s.id;
    } else null });
    return out.items;
}

const Recorded = struct {
    undeclared: []const Seen = &.{},

    fn load(gpa: Allocator, a: Allocator, attempt: []const u8) !Recorded {
        const text = sys.readFile(gpa, try std.fs.path.join(a, &.{ attempt, "record.json" })) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{};
        defer gpa.free(text);
        return std.json.parseFromSliceLeaky(Recorded, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{};
    }
};

pub fn undeclaredNow(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize) ![]const Seen {
    var out: std.ArrayList(Seen) = .empty;
    for (try undeclared(folders.gpa, a, wf, g, i)) |p| {
        if (!p.exists) continue;
        const id = (identity(folders, a, p.path) catch continue) orelse continue;
        try out.append(a, .{ .path = workflow.keyPath(wf.root, p.path), .id = id });
    }
    return out.items;
}

pub fn untouched(folders: *Folders, a: Allocator, root: []const u8, before: []const Seen) ![]const Seen {
    var out: std.ArrayList(Seen) = .empty;
    for (before) |s| {
        const path = if (std.fs.path.isAbsolute(s.path)) s.path else try std.fs.path.join(a, &.{ root, s.path });
        if (eql(u8, s.id, (identity(folders, a, path) catch continue) orelse continue)) try out.append(a, s);
    }
    return out.items;
}

// --- Identity of a path ---

pub const Folders = struct {
    gpa: Allocator,
    ids: ?*const state.Identities = null,
    map: std.StringHashMapUnmanaged(Folder) = .empty,

    const Folder = struct { own: sys.Identity, entries: u128 = 0, count: usize = 0, latest_ns: i128 = 0 };

    pub fn init(gpa: Allocator, ids: ?*const state.Identities) Folders {
        return .{ .gpa = gpa, .ids = ids };
    }

    fn standsIn(self: *Folders, path: []const u8) bool {
        const ids = self.ids orelse return false;
        var buf: [160]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buf);
        return ids.restoredAs(path, (present(self, fixed.allocator(), path) catch return false) orelse return false) != null;
    }

    fn known(self: *const Folders, path: []const u8, text: []const u8) []const u8 {
        return if (self.ids) |ids| ids.recorded(path, text) else text;
    }

    pub fn deinit(self: *Folders) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.map.deinit(self.gpa);
    }

    fn get(self: *Folders, path: []const u8, own: sys.Identity) !Folder {
        if (self.map.get(path)) |f| if (std.meta.eql(f.own, own)) return f;
        const f = try self.list(path, own);
        const gop = try self.map.getOrPut(self.gpa, path);
        if (!gop.found_existing) gop.key_ptr.* = self.gpa.dupe(u8, path) catch |err| {
            self.map.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.value_ptr.* = f;
        return f;
    }

    fn list(self: *Folders, path: []const u8, own: sys.Identity) !Folder {
        var f: Folder = .{ .own = own };
        const fd = try sys.openDir(self.gpa, path);
        defer sys.close(fd);
        var child: std.ArrayList(u8) = .empty;
        defer child.deinit(self.gpa);
        try child.print(self.gpa, "{s}/", .{path});
        const below = child.items.len;
        var entries: sys.DirEntries = .{ .fd = fd };
        while (try entries.next()) |e| {
            if (eql(u8, e.name, ".kanit") or eql(u8, e.name, ".workz")) continue;
            child.shrinkRetainingCapacity(below);
            try child.appendSlice(self.gpa, e.name);
            const id = try sys.stat(self.gpa, child.items);
            var h: [2]std.hash.Wyhash = .{ .init(1), .init(2) };
            for (&h) |*x| {
                x.update(e.name);
                if (id) |found| if (found.isDir()) x.update("/") else {
                    var buf: [160]u8 = undefined;
                    x.update("\t");
                    x.update(self.known(child.items, std.fmt.bufPrint(&buf, "{f}", .{found}) catch unreachable));
                };
            }
            f.entries +%= (@as(u128, h[0].final()) << 64) | h[1].final();
            f.count += 1;
            if (id) |found| if (!found.isDir()) {
                f.latest_ns = @max(f.latest_ns, found.ctime_ns);
            };
        }
        return f;
    }
};

pub fn identity(folders: *Folders, a: Allocator, path: []const u8) !?[]const u8 {
    return folders.known(path, (try present(folders, a, path)) orelse return null);
}

pub fn present(folders: *Folders, a: Allocator, path: []const u8) !?[]const u8 {
    const id = (try sys.stat(folders.gpa, path)) orelse return null;
    if (!id.isDir()) return try std.fmt.allocPrint(a, "{f}", .{id});
    const f = try folders.get(path, id);
    return try std.fmt.allocPrint(a, "entries:{d}:{x}", .{ f.count, f.entries });
}

pub fn changedAfter(folders: *Folders, path: []const u8, when_ns: i128) !bool {
    if (try sys.lstat(folders.gpa, path)) |l| if (l.ctime_ns > when_ns) return true;
    const id = (try sys.stat(folders.gpa, path)) orelse return true;
    if (id.ctime_ns > when_ns) return true;
    return id.isDir() and (try folders.get(path, id)).latest_ns > when_ns;
}

// --- Paths left out ---

fn looksLikePath(p: []const u8) bool {
    if (p.len < 2 or p[0] == '-' or eql(u8, p, "..")) return false;
    if (std.mem.indexOfAny(u8, p, "/.") == null or std.mem.indexOf(u8, p, "://") != null) return false;
    for (p) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn outOfReach(root: []const u8, path: []const u8) bool {
    if (workflow.within(root, path)) return workflow.inRecords(root, path);
    for (system) |s| if (workflow.within(s, path)) return true;
    return false;
}

fn inside(set: *const std.StringHashMapUnmanaged(void), path: []const u8) bool {
    var at: ?[]const u8 = path;
    while (at) |p| : (at = std.fs.path.dirname(p)) if (set.contains(p)) return true;
    return false;
}

fn holdsDeclared(declared: *const std.StringHashMapUnmanaged(void), dir: []const u8) bool {
    var it = declared.keyIterator();
    while (it.next()) |p| if (workflow.within(dir, p.*)) return true;
    return false;
}

fn visible(wf: *const workflow.Workflow, r: *const workflow.Rule, path: []const u8) bool {
    if (workflow.within(wf.root, path)) return true;
    for (r.input_abs) |in| if (workflow.within(std.fs.path.dirname(in) orelse "/", path)) return true;
    return false;
}

// --- Words of a command ---

const Parts = struct {
    word: []const u8,
    at: usize = 0,
    split: bool = false,
    value: bool = false,

    fn next(self: *Parts) ?[]const u8 {
        if (!self.split) {
            self.split = true;
            return self.word;
        }
        if (!self.value) {
            self.value = true;
            if (valueOf(self.word)) |v| {
                self.at = self.word.len - v.len;
                if (std.mem.indexOfScalar(u8, v, ',') == null) {
                    self.at = self.word.len;
                    return v;
                }
            } else if (std.mem.indexOfScalar(u8, self.word, ',') == null) self.at = self.word.len;
        }
        if (self.at >= self.word.len) return null;
        const end = std.mem.indexOfScalarPos(u8, self.word, self.at, ',') orelse self.word.len;
        defer self.at = end + 1;
        return self.word[self.at..end];
    }

    fn valueOf(word: []const u8) ?[]const u8 {
        const k = std.mem.indexOfScalar(u8, word, '=') orelse return null;
        if (k == 0) return null;
        for (word[0..k]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
        return word[k + 1 ..];
    }
};

const separators = " \t\n;&|()<>`";

const separator = table(separators);

const plain = plain: {
    var t = table(separators ++ "#'\"\\$*?[{~");
    for (&t) |*x| x.* = !x.*;
    break :plain t;
};

fn table(comptime chars: []const u8) [256]bool {
    var t: [256]bool = @splat(false);
    for (chars) |c| t[c] = true;
    return t;
}

const Words = struct {
    text: []const u8,
    at: usize = 0,
    in_quotes: bool = false,
    written: bool = false,

    fn next(self: *Words, a: Allocator) !?Word {
        while (self.at < self.text.len) {
            var word: std.ArrayList(u8) = .empty;
            const redirected = self.written;
            const start = self.at;
            while (self.at < self.text.len and plain[self.text[self.at]]) self.at += 1;
            if (self.at > start and (self.at == self.text.len or (separator[self.text[self.at]] and self.text[self.at] != '>'))) {
                self.written = false;
                return .{ .text = self.text[start..self.at], .written = redirected };
            }
            self.at = start;
            const fixed = try self.read(a, &word);
            if (word.items.len == 0 and fixed) continue;
            if (redirected) self.written = false;
            if (fixed) return .{ .text = word.items, .written = redirected };
        }
        return null;
    }

    fn read(self: *Words, a: Allocator, word: *std.ArrayList(u8)) !bool {
        const s = self.text;
        var fixed = true;
        while (self.at < s.len) {
            const c = s[self.at];
            self.at += 1;
            switch (c) {
                ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '`' => return fixed,
                '>' => {
                    self.written = true;
                    return fixed;
                },
                '#' => if (word.items.len == 0 and fixed and !self.in_quotes) {
                    self.at = std.mem.indexOfScalarPos(u8, s, self.at, '\n') orelse s.len;
                } else try word.append(a, c),
                '\'' => if (self.in_quotes) try word.append(a, c) else {
                    const end = std.mem.indexOfScalarPos(u8, s, self.at, '\'') orelse s.len;
                    try word.appendSlice(a, s[self.at..end]);
                    self.at = @min(end + 1, s.len);
                },
                '"' => if (self.in_quotes) {
                    self.in_quotes = false;
                } else {
                    const end = closing(s, self.at);
                    if (std.mem.indexOfAny(u8, s[self.at..end], "$`\\") != null) {
                        self.in_quotes = true;
                        continue;
                    }
                    try word.appendSlice(a, s[self.at..end]);
                    self.at = @min(end + 1, s.len);
                },
                '\\' => if (self.at < s.len) {
                    if (s[self.at] != '\n') try word.append(a, s[self.at]);
                    self.at += 1;
                },
                '$' => {
                    fixed = false;
                    if (self.at < s.len and s[self.at] == '(') return false;
                },
                '*', '?', '[', '{', '~' => {
                    fixed = false;
                    try word.append(a, c);
                },
                else => try word.append(a, c),
            }
        }
        return fixed;
    }

    fn closing(s: []const u8, from: usize) usize {
        var i = from;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\') i += 1 else if (s[i] == '"') return i;
        }
        return s.len;
    }
};

pub const Word = struct { text: []const u8, written: bool };

pub fn wordsOf(a: Allocator, command: []const u8) ![]const Word {
    var out: std.ArrayList(Word) = .empty;
    var words: Words = .{ .text = command };
    while (try words.next(a)) |word| {
        var parts: Parts = .{ .word = word.text };
        while (parts.next()) |p| if (looksLikePath(p)) try out.append(a, .{ .text = p, .written = word.written });
    }
    return out.items;
}

// --- Programs that PATH finds ---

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
        const x = splitPath(was);
        const y = splitPath(self.text);
        c.* = .{ .was = try self.a.dupe(u8, was), .rest = eql(u8, x.rest, y.rest), .handed = !eql(u8, x.path, y.path) and (handsPath(x.rest) or handsPath(y.rest)) };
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
        for (try wordsOf(t, r.shell)) |word| {
            if (word.written) continue;
            if (try self.inScript(c, try std.fs.path.resolve(t, &.{ r.workdir_abs orelse self.root, word.text }))) |m| return m;
        }
        var words = std.mem.tokenizeAny(u8, r.shell, sign_separators);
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

const script_endings = [_][]const u8{ ".sh", ".bash", ".py", ".R", ".r", ".pl", ".awk", ".rb", ".jl", ".lua" };

fn readScript(gpa: Allocator, path: []const u8) !?[]const u8 {
    const id = (try sys.stat(gpa, path)) orelse return null;
    if (!id.isReg()) return null;
    const fd = try sys.openRead(gpa, path);
    defer sys.close(fd);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    const script = for (script_endings) |e| {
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
    var words = std.mem.tokenizeAny(u8, text, sign_separators);
    while (words.next()) |word| if (c.moved.get(word)) |m| return m;
    return null;
}

const sign_separators = " \t\r\n\"'`\\$;&|()<>{}[]=,:!#*?~%^";

fn sameEntries(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!eql(u8, p, q)) return false;
    return true;
}

fn handsPath(rest: []const u8) bool {
    return std.mem.indexOf(u8, rest, "\nPATH") != null;
}

const Variables = struct { path: []const u8, rest: []const u8 };

fn splitPath(text: []const u8) Variables {
    const end = for ([_][]const u8{ "\nLANG=", "\nLANG unset\n" }) |next| {
        if (std.mem.indexOf(u8, text, next)) |k| break k;
    } else return .{ .path = text, .rest = "" };
    const line = text[0..end];
    return .{ .path = if (std.mem.startsWith(u8, line, "PATH=")) line["PATH=".len..] else line, .rest = text[end..] };
}

// --- Files a check run sees read ---

const watch_events = linux.IN.CLOSE_NOWRITE | linux.IN.CREATE | linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW;

pub const ReadWatch = struct {
    fd: sys.Fd,
    dirs: std.AutoHashMapUnmanaged(i32, [:0]const u8) = .empty,
    made: std.StringHashMapUnmanaged(void) = .empty,
    unwatched: u32 = 0,
    overflowed: bool = false,

    pub fn init(gpa: Allocator, root: []const u8) !ReadWatch {
        const fd: sys.Fd = @intCast(try sys.check(linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK)));
        var self: ReadWatch = .{ .fd = fd };
        errdefer self.deinit(gpa);
        try self.addTree(gpa, root);
        return self;
    }

    pub fn deinit(self: *ReadWatch, gpa: Allocator) void {
        var it = self.dirs.valueIterator();
        while (it.next()) |d| gpa.free(d.*);
        self.dirs.deinit(gpa);
        self.forgetMade(gpa);
        self.made.deinit(gpa);
        sys.close(self.fd);
    }

    pub fn forgetMade(self: *ReadWatch, gpa: Allocator) void {
        var it = self.made.keyIterator();
        while (it.next()) |p| gpa.free(p.*);
        self.made.clearRetainingCapacity();
    }

    fn addTree(self: *ReadWatch, gpa: Allocator, dir: []const u8) !void {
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
            if (records.isRecords(e.name)) continue;
            const child = try std.fs.path.join(gpa, &.{ dir, e.name });
            defer gpa.free(child);
            const is_dir = e.kind == 4 or (e.kind == 0 and ((try sys.lstat(gpa, child)) orelse continue).isDir());
            if (is_dir) try self.addTree(gpa, child);
        }
    }

    fn add(self: *ReadWatch, gpa: Allocator, dir: []const u8) !void {
        const p = try gpa.dupeZ(u8, dir);
        const wd = sys.check(linux.inotify_add_watch(self.fd, p, watch_events)) catch {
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

    pub fn drain(self: *ReadWatch, gpa: Allocator, scratch: Allocator, read: *std.ArrayList([]const u8)) !void {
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
                    if (ev.mask & linux.IN.CREATE != 0 and !records.isRecords(name)) try self.addTree(gpa, path);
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

pub fn isDeclared(r: *const workflow.Rule, path: []const u8, attempt_dir: []const u8) bool {
    for (r.input_abs) |p| if (workflow.within(p, path)) return true;
    for (r.output_abs) |p| if (workflow.within(p, path)) return true;
    for (r.diagnostics_abs) |p| if (workflow.within(p, path)) return true;
    if (r.log_abs) |p| if (workflow.within(p, path)) return true;
    if (r.benchmark_abs) |p| if (workflow.within(p, path)) return true;
    if (r.workdir_abs) |p| if (workflow.within(p, path)) return true;
    return workflow.within(attempt_dir, path);
}
