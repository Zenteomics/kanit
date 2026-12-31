//! Paths that a rule's command names and the rule does not declare. A change
//! to such a file reruns nothing, so kanit says so instead of deciding by it:
//! a word of a command is only a guess at what the command reads.
//!
//! A word counts when it has a slash or a dot, holds nothing the shell
//! expands, and names something that exists. What the rule declares is left
//! out, and so are files the command redirects into, files beside its outputs,
//! where commands leave files of their own, folders that hold something
//! declared, and system folders. A
//! folder is compared by the entries directly in it, since a whole tree that
//! nobody declared could take minutes to walk, and it is listed once for all
//! the rules that name it.
const std = @import("std");
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const state = @import("state.zig");
const tracker = @import("tracker.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

pub const Path = struct { path: []const u8, exists: bool, producer: ?usize = null };

pub const Seen = struct { path: []const u8, id: []const u8 };

const system = [_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/dev", "/proc", "/sys", "/run", "/tmp", "/var/tmp", "/nix/store", "/snap" };

pub fn find(gpa: Allocator, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize) ![]const Path {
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

// --- Since the recorded attempt ---

pub const Compared = struct { path: []const u8, changed: bool };

pub fn sinceRun(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8, finished: []const u8) ![]const Compared {
    const gpa = folders.gpa;
    const found = try find(gpa, a, wf, g, i);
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

pub fn touched(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8, finished: []const u8) !bool {
    for (try sinceRun(folders, a, wf, g, i, attempt, finished)) |p| if (p.changed) return true;
    return false;
}

pub const Was = struct { path: []const u8, was: ?[]const u8 };

pub fn recorded(gpa: Allocator, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize, attempt: []const u8) ![]const Was {
    const found = try find(gpa, a, wf, g, i);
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

pub fn see(folders: *Folders, a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, i: usize) ![]const Seen {
    var out: std.ArrayList(Seen) = .empty;
    for (try find(folders.gpa, a, wf, g, i)) |p| {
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

// --- Identity ---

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

// --- What is left out ---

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
