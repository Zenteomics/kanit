//! Workflow file format 1: parsing with z-toml, strict key checks, the path,
//! alias and resource rules every workflow must satisfy before a run, and the
//! JSON Schema that `kanit schema` prints from the same key lists.
//!
//! The outputs a rule marks `intermediate` may be removed by `clean`; the mark is
//! not part of the rule key.
const std = @import("std");
const toml = @import("toml");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

pub const format_version: i64 = 1;

pub const GroupUse = struct { name: []const u8, count: u32 };

pub const Retry = enum { memory, timeout, signal, exit, output };
pub const RetryOn = std.EnumSet(Retry);

pub const Rule = struct {
    line: u32,
    name: []const u8,
    input: []const []const u8,
    input_abs: []const []const u8,
    output: []const []const u8,
    output_abs: []const []const u8,
    shell: []const u8,
    threads: u32,
    memory_mib: u64,
    memory_text: []const u8,
    memory_max_mib: ?u64 = null,
    disk_mib: u64 = 0,
    priority: i64,
    log: ?[]const u8,
    log_abs: ?[]const u8,
    benchmark: ?[]const u8,
    benchmark_abs: ?[]const u8,
    diagnostics: []const []const u8 = &.{},
    diagnostics_abs: []const []const u8 = &.{},
    intermediate_abs: []const []const u8 = &.{},
    version: ?[]const u8 = null,
    retries: ?u32,
    retry_on: ?RetryOn = null,
    timeout_s: ?u64,
    cutoff: bool,
    container: ?[]const u8,
    mounts: []const ImageMount = &.{},
    workdir: ?[]const u8 = null,
    workdir_abs: ?[]const u8 = null,
    links: []const Link = &.{},
    groups: []const GroupUse,
    shared: []const []const u8,
    shared_index: []const usize = &.{},
    labels: Labels = .{ .step = "" },

    pub fn writesIn(self: *const Rule, path: []const u8) bool {
        for (self.output_abs) |o| if (within(path, o)) return true;
        for ([_]?[]const u8{ self.log_abs, self.benchmark_abs, self.workdir_abs }) |p| if (within(path, p orelse continue)) return true;
        return false;
    }
};

pub const Labels = struct {
    step: []const u8,
    category: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    sample: ?[]const u8 = null,
    declared: Declared = .{},

    pub const Declared = struct { step: bool = false, category: bool = false, tool: bool = false, sample: bool = false };
};

pub const label_keys = [_][]const u8{ "step", "category", "tool", "sample" };

pub fn deriveLabels(name: []const u8, container: ?[]const u8) Labels {
    var l: Labels = .{ .step = name };
    if (std.mem.lastIndexOf(u8, name, "__")) |i| {
        if (i + 2 < name.len) {
            l.step = name[i + 2 ..];
            if (i > 0) l.sample = name[0..i];
        }
    } else if (std.mem.lastIndexOfScalar(u8, name, '_')) |i| {
        if (i > 0) l.step = name[0..i];
    }
    if (container) |image| {
        var repo = image;
        if (std.mem.lastIndexOfScalar(u8, repo, '/')) |i| repo = repo[i + 1 ..];
        if (std.mem.indexOfAny(u8, repo, ":@")) |i| repo = repo[0..i];
        if (repo.len > 0) l.tool = repo;
    }
    return l;
}

pub fn commandTool(command: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, command, " \t\n");
    while (it.next()) |word| {
        if (std.mem.indexOfScalar(u8, word, '=') != null and word[0] != '-') continue;
        if (std.mem.eql(u8, word, "env") or std.mem.eql(u8, word, "exec") or std.mem.eql(u8, word, "command")) continue;
        const base = std.fs.path.basename(word);
        for (base) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '+')) return null;
        return if (base.len > 0) base else null;
    }
    return null;
}

fn validLabel(value: []const u8) bool {
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return false;
    if ((std.unicode.utf8CountCodepoints(value) catch return false) > 200) return false;
    for (value) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub const Link = struct { name: []const u8, target: []const u8, target_abs: []const u8 };

pub const ImageMount = struct { source: []const u8, source_abs: []const u8, target: []const u8 };

pub const Group = struct { name: []const u8, max: u32 };
pub const Shared = struct {
    name: []const u8,
    path: ?[]const u8,
    path_abs: ?[]const u8,
    container: ?[]const u8 = null,
    command: ?[]const u8 = null,
    memory_mib: ?u64 = null,
    timeout_s: ?u64 = null,
    retries: u32 = 0,
    mounts: []const ImageMount = &.{},

    pub fn isService(self: Shared) bool {
        return self.container != null;
    }
};

pub const Workflow = struct {
    arena: std.heap.ArenaAllocator,
    source: []const u8,
    path: []const u8,
    root: []const u8,
    name: []const u8,
    version: []const u8,
    groups: []const Group,
    shared: []const Shared,
    rules: []const Rule,

    pub fn deinit(self: *Workflow) void {
        self.arena.deinit();
    }

    pub fn overrideThreads(self: *Workflow, step: []const u8, threads: u32) usize {
        var n: usize = 0;
        for (@constCast(self.rules)) |*r| if (std.mem.eql(u8, r.labels.step, step)) {
            r.threads = threads;
            n += 1;
        };
        return n;
    }

    pub fn ruleIndex(self: *const Workflow, name: []const u8) ?usize {
        for (self.rules, 0..) |r, i| if (std.mem.eql(u8, r.name, name)) return i;
        return null;
    }

    pub fn findRule(self: *const Workflow, token: []const u8) ?usize {
        if (self.ruleIndex(token)) |i| return i;
        var found: ?usize = null;
        for (self.rules, 0..) |r, i| {
            const sample = r.labels.sample orelse continue;
            const step = r.labels.step;
            if (token.len != step.len + 1 + sample.len or token[step.len] != '/') continue;
            if (!std.mem.startsWith(u8, token, step) or !std.mem.endsWith(u8, token, sample)) continue;
            if (found != null) return null;
            found = i;
        }
        return found;
    }

    pub fn groupMax(self: *const Workflow, name: []const u8) ?u32 {
        for (self.groups) |g| if (std.mem.eql(u8, g.name, name)) return g.max;
        return null;
    }

    pub fn writesShared(self: *const Workflow, rule: usize, shared: usize) bool {
        const path = self.shared[shared].path_abs orelse return false;
        return self.rules[rule].writesIn(path);
    }

    pub fn sharedIndex(self: *const Workflow, name: []const u8) ?usize {
        for (self.shared, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }
};

pub const Problem = struct {
    message: []u8 = &.{},
    line: u32 = 0,
    col: u32 = 0,
    count: u32 = 0,
    current_line: u32 = 0,

    pub const max_listed = 50;

    pub fn set(self: *Problem, gpa: Allocator, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
        try self.add(gpa, fmt, args);
        return error.Invalid;
    }

    pub fn add(self: *Problem, gpa: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        self.count += 1;
        if (self.count == 1 and self.current_line > 0) {
            self.line = self.current_line;
            self.col = 0;
        }
        if (self.count > max_listed) return;
        const msg = try std.fmt.allocPrint(gpa, fmt, args);
        defer gpa.free(msg);
        for (msg) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
            ch.* = ' ';
        };
        const entry = if (self.current_line > 0) try std.fmt.allocPrint(gpa, "line {d}: {s}", .{ self.current_line, msg }) else try gpa.dupe(u8, msg);
        if (self.message.len == 0) {
            self.message = entry;
            return;
        }
        defer gpa.free(entry);
        const joined = try std.mem.concat(gpa, u8, &.{ self.message, "\n", entry });
        gpa.free(self.message);
        self.message = joined;
    }
};

pub const top_keys = [_][]const u8{ "workflow", "defaults", "rules", "resource_groups", "shared" };
pub const workflow_keys = [_][]const u8{ "name", "version", "description", "author", "format_version" };
pub const default_keys = [_][]const u8{ "threads", "memory" };
pub const group_keys = [_][]const u8{"max"};
pub const shared_keys = [_][]const u8{ "path", "container", "command", "memory", "timeout", "retries", "mounts" };
pub const rule_keys = [_][]const u8{ "name", "input", "output", "shell", "threads", "memory", "memory_max", "disk", "resources", "priority", "log", "benchmark", "retries", "retry_on", "timeout", "cutoff", "container", "mounts", "workdir", "links", "step", "category", "tool", "sample", "diagnostics", "version", "intermediate" };
pub const resource_keys = [_][]const u8{ "threads", "memory", "memory_max", "disk", "groups", "shared" };

const Parser = struct {
    gpa: Allocator,
    arena: Allocator,
    root: []const u8,
    source: []const u8,
    spans: *toml.EntrySpanMap,
    headers: *toml.HeaderSpanMap,
    problem: *Problem,
    cursor_offset: usize = 0,
    cursor_line: u32 = 1,

    fn lineAt(self: *Parser, offset: usize) u32 {
        const end = @min(offset, self.source.len);
        if (end < self.cursor_offset) {
            self.cursor_offset = 0;
            self.cursor_line = 1;
        }
        self.cursor_line += @intCast(std.mem.count(u8, self.source[self.cursor_offset..end], "\n"));
        self.cursor_offset = end;
        return self.cursor_line;
    }

    fn line(self: *Parser, path: []const toml.PathSegment) u32 {
        var n = path.len;
        while (n > 0) : (n -= 1) {
            const hp: toml.HintPath = .{ .segments = path[0..n] };
            if (self.spans.get(hp)) |s| return self.lineAt(s.statement.start);
            if (self.headers.get(hp)) |h| return self.lineAt(h.header.start);
        }
        return 0;
    }

    fn fail(self: *Parser, at: []const toml.PathSegment, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        defer self.gpa.free(msg);
        self.problem.current_line = self.line(at);
        defer self.problem.current_line = 0;
        return self.problem.set(self.gpa, "{s}", .{msg});
    }

    fn keysNoted(self: *Parser, table: *const toml.Table, allowed: []const []const u8, at: []const toml.PathSegment, where: []const u8) !void {
        self.checkKeys(table, allowed, at, where) catch |err| switch (err) {
            error.Invalid => {},
            else => return err,
        };
    }

    fn checkKeys(self: *Parser, table: *const toml.Table, allowed: []const []const u8, at: []const toml.PathSegment, where: []const u8) !void {
        var it = table.iterator();
        var unknown = false;
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (contains(allowed, key)) continue;
            var path: std.ArrayList(toml.PathSegment) = .empty;
            defer path.deinit(self.gpa);
            try path.appendSlice(self.gpa, at);
            try path.append(self.gpa, .{ .key = key });
            try noted(if (closest(allowed, key)) |hint|
                self.fail(path.items, "unknown key '{s}' in {s}; did you mean '{s}'?", .{ key, where, hint })
            else
                self.fail(path.items, "unknown key '{s}' in {s}", .{ key, where }));
            unknown = true;
        }
        if (unknown) return error.Invalid;
    }

    fn str(self: *Parser, table: *const toml.Table, key: []const u8, at: []const toml.PathSegment, where: []const u8) !?[]const u8 {
        const v = table.get(key) orelse return null;
        return switch (v) {
            .string => |s| try self.arena.dupe(u8, s),
            else => self.failKey(at, key, "{s}.{s} must be a string", .{ where, key }),
        };
    }

    fn int(self: *Parser, table: *const toml.Table, key: []const u8, at: []const toml.PathSegment, where: []const u8) !?i64 {
        const v = table.get(key) orelse return null;
        return switch (v) {
            .integer => |i| @intCast(i.value),
            else => self.failKey(at, key, "{s}.{s} must be an integer", .{ where, key }),
        };
    }

    fn boolean(self: *Parser, table: *const toml.Table, key: []const u8, at: []const toml.PathSegment, where: []const u8) !?bool {
        const v = table.get(key) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => self.failKey(at, key, "{s}.{s} must be true or false", .{ where, key }),
        };
    }

    fn intermediate(
        self: *Parser,
        table: *const toml.Table,
        at: []const toml.PathSegment,
        name: []const u8,
        output: []const []const u8,
    ) ![]const []const u8 {
        const v = table.get("intermediate") orelse return &.{};
        const outs = try absAll(self.arena, self.root, output);
        switch (v) {
            .boolean => |b| return if (b) outs else &.{},
            .array => {},
            else => return self.failKey(at, "intermediate", "rule {s}: intermediate must be true, false or a list of its outputs", .{name}),
        }
        const listed = try absAll(self.arena, self.root, try self.strings(table, "intermediate", at, name));
        for (listed) |l| {
            for (outs) |o| {
                if (std.mem.eql(u8, o, l)) break;
            } else return self.failKey(
                at,
                "intermediate",
                "rule {s}: intermediate '{s}' is not one of its outputs",
                .{ name, keyPath(self.root, l) },
            );
        }
        return listed;
    }

    fn strings(self: *Parser, table: *const toml.Table, key: []const u8, at: []const toml.PathSegment, where: []const u8) ![]const []const u8 {
        const v = table.get(key) orelse return &.{};
        const arr = switch (v) {
            .array => |a| a,
            else => return self.failKey(at, key, "{s}.{s} must be an array of strings", .{ where, key }),
        };
        const out = try self.arena.alloc([]const u8, arr.items.len);
        for (arr.items, 0..) |item, i| out[i] = switch (item) {
            .string => |s| try self.arena.dupe(u8, s),
            else => return self.failKey(at, key, "{s}.{s} must be an array of strings", .{ where, key }),
        };
        return out;
    }

    fn retryOn(self: *Parser, table: *const toml.Table, at: []const toml.PathSegment, name: []const u8) !?RetryOn {
        if (table.get("retry_on") == null) return null;
        var set = RetryOn.initEmpty();
        for (try self.strings(table, "retry_on", at, name)) |word| {
            const kind = std.meta.stringToEnum(Retry, word) orelse
                return self.failKey(at, "retry_on", "rule {s}: retry_on takes memory, timeout, signal, exit and output, not '{s}'", .{ name, word });
            if (set.contains(kind)) return self.failKey(at, "retry_on", "rule {s} lists '{s}' twice in retry_on", .{ name, word });
            set.insert(kind);
        }
        return set;
    }

    fn imageMounts(self: *Parser, table: *const toml.Table, at: []const toml.PathSegment, what: []const u8, name: []const u8) ![]const ImageMount {
        const mv = table.get("mounts") orelse return &.{};
        const mt = switch (mv) {
            .table => |tb| tb,
            else => return self.failKey(at, "mounts", "{s} {s}: mounts must be a table of host path = path in the image", .{ what, name }),
        };
        var out: std.ArrayList(ImageMount) = .empty;
        var mit = mt.iterator();
        while (mit.next()) |me| {
            const src = me.key_ptr.*;
            const target = switch (me.value_ptr.*) {
                .string => |s| s,
                else => return self.failKey(at, "mounts", "{s} {s}: the image path for '{s}' must be a string", .{ what, name, src }),
            };
            if (!localPath(src))
                return self.failKey(at, "mounts", "{s} {s}: invalid mount source '{s}'", .{ what, name, src });
            if (!std.fs.path.isAbsolute(target) or std.mem.eql(u8, target, "/") or hasParentComponent(target))
                return self.failKey(
                    at,
                    "mounts",
                    "{s} {s}: mount target '{s}' must be an absolute path in the image other than /",
                    .{ what, name, target },
                );
            try out.append(self.arena, .{
                .source = try self.arena.dupe(u8, src),
                .source_abs = try sys.absolute(self.arena, self.root, src),
                .target = try self.arena.dupe(u8, target),
            });
        }
        return out.items;
    }

    fn topTable(self: *Parser, doc: *const toml.Table, comptime key: []const u8) !?*const toml.Table {
        return switch (doc.get(key) orelse return null) {
            .table => |t| t,
            else => self.problem.set(self.gpa, key ++ " must be a table", .{}),
        };
    }

    fn tables(self: *Parser, comptime T: type, doc: *const toml.Table, comptime key: []const u8, comptime read: anytype) ![]const T {
        const all = (try self.topTable(doc, key)) orelse return &.{};
        var out: std.ArrayList(T) = .empty;
        var it = all.iterator();
        while (it.next()) |e| try out.append(self.arena, read(self, e.key_ptr.*, e.value_ptr.*) catch |err| switch (err) {
            error.Invalid => continue,
            else => return err,
        });
        return out.items;
    }

    fn failKey(self: *Parser, at: []const toml.PathSegment, key: []const u8, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
        var path: std.ArrayList(toml.PathSegment) = .empty;
        defer path.deinit(self.gpa);
        try path.appendSlice(self.gpa, at);
        try path.append(self.gpa, .{ .key = key });
        return self.fail(path.items, fmt, args);
    }
};

fn noted(err: error{ Invalid, OutOfMemory }) error{OutOfMemory}!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
}

fn keep(comptime T: type, x: anyerror!T, default: T) !T {
    return x catch |err| switch (err) {
        error.Invalid => default,
        else => |e| e,
    };
}

pub fn contains(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

pub fn snippet(w: *std.Io.Writer, source: []const u8, line: u32, col: u32) !void {
    if (line == 0) return;
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 1;
    while (it.next()) |text| : (n += 1) {
        if (n != line) continue;
        const shown = text[0..@min(text.len, 200)];
        try w.print("  {d} | {s}\n", .{ n, shown });
        if (col > 0 and col <= shown.len + 1) {
            var gutter: [16]u8 = undefined;
            const width = std.fmt.bufPrint(&gutter, "{d}", .{n}) catch return;
            try w.writeAll("  ");
            for (0..width.len) |_| try w.writeAll(" ");
            try w.writeAll(" | ");
            for (shown[0 .. col - 1]) |c| try w.writeAll(if (c == '\t') "\t" else " ");
            try w.writeAll("^\n");
        }
        return;
    }
}

pub fn closest(allowed: []const []const u8, key: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 4;
    for (allowed) |cand| {
        const d = editDistance(cand, key);
        if (d < best_d) {
            best_d = d;
            best = cand;
        }
    }
    return best;
}

pub fn editDistance(a: []const u8, b: []const u8) usize {
    if (a.len > 64 or b.len > 64) return 64;
    var prev: [65]usize = undefined;
    var cur: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const sub = prev[j] + @intFromBool(ca != cb);
            cur[j + 1] = @min(sub, @min(prev[j + 1] + 1, cur[j] + 1));
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

pub const count_max = std.math.maxInt(u32);
pub const max_memory_mib: u64 = std.math.maxInt(i64) >> 20;

pub fn parseMemoryMib(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return null;
    const last = std.ascii.toUpper(t[t.len - 1]);
    const has_unit = std.mem.indexOfScalar(u8, "KMGT", last) != null;
    const digits = if (has_unit) t[0 .. t.len - 1] else t;
    if (!allDigits(digits)) return null;
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const mib = switch (if (has_unit) last else 'M') {
        'K' => if (n < 1024) return null else std.math.divCeil(u64, n, 1024) catch unreachable,
        'M' => n,
        'G' => std.math.mul(u64, n, 1024) catch return null,
        'T' => std.math.mul(u64, n, 1024 * 1024) catch return null,
        else => unreachable,
    };
    if (mib == 0 or mib > max_memory_mib) return null;
    return mib;
}

pub fn parseDuration(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return null;
    if (allDigits(t)) return if (std.fmt.parseInt(u64, t, 10) catch null) |n| (if (n > 0) n else null) else null;
    var total: u64 = 0;
    var i: usize = 0;
    while (i < t.len) {
        const start = i;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i == start or i == t.len) return null;
        const n = std.fmt.parseInt(u64, t[start..i], 10) catch return null;
        const mult: u64 = switch (t[i]) {
            's' => 1,
            'm' => 60,
            'h' => 3600,
            'd' => 86400,
            else => return null,
        };
        total = std.math.add(u64, total, std.math.mul(u64, n, mult) catch return null) catch return null;
        i += 1;
    }
    return if (total > 0) total else null;
}

pub const rule_name_max = 255;
pub const shared_name_max = rule_name_max - "-4294967295.stderr.log".len;

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    return true;
}

fn relativeLocal(p: []const u8) bool {
    return localPath(p) and !std.fs.path.isAbsolute(p) and !hasParentComponent(p);
}

pub fn inRecords(root: []const u8, abs: []const u8) bool {
    const rel = if (std.mem.eql(u8, root, "/")) abs else abs[root.len..];
    for ([_][]const u8{ "/.kanit", "/.workz" }) |d| {
        if (std.mem.eql(u8, rel, d) or (std.mem.startsWith(u8, rel, d) and rel.len > d.len and rel[d.len] == '/')) return true;
    }
    return false;
}

fn localPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (std.mem.indexOf(u8, p, "://") != null or std.mem.startsWith(u8, p, "gh:")) return false;
    for (p) |c| switch (c) {
        0...0x1f, 0x7f, '{', '}', '*', '?', '[', ']' => return false,
        else => {},
    };
    return true;
}

pub fn load(gpa: Allocator, path: []const u8, root: []const u8, problem: *Problem) !Workflow {
    var quick: Problem = .{};
    defer gpa.free(quick.message);
    if (loadChecked(gpa, path, root, &quick, true, false)) |wf| return wf else |err| if (err != error.Invalid) return err;
    return loadWithLines(gpa, path, root, problem);
}

pub fn loadWithLines(gpa: Allocator, path: []const u8, root: []const u8, problem: *Problem) !Workflow {
    return loadChecked(gpa, path, root, problem, true, true);
}

pub fn loadRecorded(gpa: Allocator, path: []const u8, root: []const u8, problem: *Problem) !Workflow {
    var quick: Problem = .{};
    defer gpa.free(quick.message);
    if (loadChecked(gpa, path, root, &quick, false, false)) |wf| return wf else |err| if (err != error.Invalid) return err;
    return loadChecked(gpa, path, root, problem, false, true);
}

fn loadChecked(gpa: Allocator, path: []const u8, root: []const u8, problem: *Problem, files: bool, lines: bool) !Workflow {
    const prior = problem.count;
    problem.current_line = 0;
    var wf: Workflow = undefined;
    wf.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer wf.arena.deinit();
    const arena = wf.arena.allocator();
    wf.source = sys.readFile(arena, path) catch |err| switch (err) {
        error.FileNotFound => return problem.set(gpa, "workflow file not found: {s}", .{path}),
        else => return err,
    };
    wf.path = try arena.dupe(u8, path);
    wf.root = try arena.dupe(u8, root);

    var entries: toml.EntrySpanMap = .empty;
    var headers: toml.HeaderSpanMap = .empty;
    var spans: toml.ParseSpans = .{ .entries = &entries, .headers = &headers };
    defer spans.deinit(gpa);
    var info: toml.ErrorInfo = .{};
    const doc = toml.parseSliceWithSpans(gpa, wf.source, &info, if (lines) &spans else null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            problem.line = @intCast(info.line);
            problem.col = @intCast(info.col);
            return problem.set(gpa, "line {d}, column {d}: {s}", .{ info.line, info.col, info.message() });
        },
    };
    defer toml.deinit(doc, gpa);

    var p: Parser = .{ .gpa = gpa, .arena = arena, .root = wf.root, .source = wf.source, .spans = &entries, .headers = &headers, .problem = problem };
    try p.keysNoted(doc, &top_keys, &.{}, "the workflow document");
    try parseIdentity(&p, doc, &wf);
    const defaults = try parseDefaults(&p, doc);
    wf.groups = try p.tables(Group, doc, "resource_groups", parseGroup);
    wf.shared = try p.tables(Shared, doc, "shared", parseShared);
    const declared = problem.count == prior;
    const rules = try parseRules(&p, doc, &wf, defaults);
    wf.rules = rules;
    if (declared) try checkRules(gpa, &wf, problem, files);
    if (problem.count > prior) return error.Invalid;
    for (rules) |*r| {
        const index = try arena.alloc(usize, r.shared.len);
        for (r.shared, index) |name, *k| k.* = wf.sharedIndex(name).?;
        r.shared_index = index;
    }
    return wf;
}

fn parseIdentity(p: *Parser, doc: *const toml.Table, wf: *Workflow) !void {
    const meta = (try p.topTable(doc, "workflow")) orelse return p.problem.set(p.gpa, "missing [workflow] table", .{});
    const at = [_]toml.PathSegment{.{ .key = "workflow" }};
    try p.keysNoted(meta, &workflow_keys, &at, "[workflow]");
    wf.name = (try keep(?[]const u8, p.str(meta, "name", &at, "workflow"), "")) orelse name: {
        try noted(p.fail(&at, "workflow.name is required", .{}));
        break :name "";
    };
    if (meta.get("name")) |v| if (v == .string and std.mem.trim(u8, v.string, " \t").len == 0)
        try noted(p.failKey(&at, "name", "workflow.name must not be empty", .{}));
    wf.version = (try keep(?[]const u8, p.str(meta, "version", &at, "workflow"), null)) orelse "";
    const format = (try p.int(meta, "format_version", &at, "workflow")) orelse return;
    if (format != format_version)
        return p.failKey(
            &at,
            "format_version",
            "workflow format_version {d} is not supported; this engine reads format {d}",
            .{ format, format_version },
        );
}

const Defaults = struct { threads: ?i64 = null, memory: ?[]const u8 = null };

fn parseDefaults(p: *Parser, doc: *const toml.Table) !Defaults {
    const table = (try p.topTable(doc, "defaults")) orelse return .{};
    const at = [_]toml.PathSegment{.{ .key = "defaults" }};
    try p.keysNoted(table, &default_keys, &at, "[defaults]");
    const defaults: Defaults = .{
        .threads = try keep(?i64, p.int(table, "threads", &at, "defaults"), null),
        .memory = try keep(?[]const u8, p.str(table, "memory", &at, "defaults"), null),
    };
    if (defaults.threads) |t| if (t < 1 or t > count_max)
        try noted(p.failKey(&at, "threads", "defaults: threads must be from 1 to {d}", .{count_max}));
    if (defaults.memory) |m| if (parseMemoryMib(m) == null)
        try noted(p.failKey(&at, "memory", "defaults: invalid memory '{s}' (use a size of at least 1M, such as 512M or 60G)", .{m}));
    return defaults;
}

fn parseRules(p: *Parser, doc: *const toml.Table, wf: *const Workflow, defaults: Defaults) ![]Rule {
    const missing = "the workflow declares no [[rules]]";
    const list = switch (doc.get("rules") orelse return p.problem.set(p.gpa, missing, .{})) {
        .array => |a| a.items,
        else => return p.problem.set(p.gpa, "rules must be an array of tables", .{}),
    };
    if (list.len == 0) return p.problem.set(p.gpa, missing, .{});
    var rules: std.ArrayList(Rule) = .empty;
    for (list, 0..) |v, i| {
        const r = parseRule(p, wf, defaults, i, v) catch |err| switch (err) {
            error.Invalid => continue,
            else => return err,
        };
        try rules.append(p.arena, r);
    }
    return rules.items;
}

fn parseGroup(p: *Parser, name: []const u8, v: toml.Value) !Group {
    const at = [_]toml.PathSegment{ .{ .key = "resource_groups" }, .{ .key = name } };
    const g = switch (v) {
        .table => |t| t,
        else => return p.fail(&at, "resource_groups.{s} must be a table", .{name}),
    };
    if (!validName(name))
        return p.fail(&at, "invalid resource group name '{s}': use ASCII letters, digits, '_', '.', '-', starting with a letter or digit", .{name});
    try p.keysNoted(g, &group_keys, &at, "a resource group");
    const max = (try p.int(g, "max", &at, "resource group")) orelse return p.fail(&at, "resource_groups.{s}.max is required", .{name});
    if (max < 1 or max > count_max) return p.failKey(&at, "max", "resource_groups.{s}.max must be from 1 to {d}", .{ name, count_max });
    return .{ .name = try p.arena.dupe(u8, name), .max = @intCast(max) };
}

fn parseShared(p: *Parser, name: []const u8, v: toml.Value) !Shared {
    const arena = p.arena;
    const at = [_]toml.PathSegment{ .{ .key = "shared" }, .{ .key = name } };
    const s = switch (v) {
        .table => |t| t,
        else => return p.fail(&at, "shared.{s} must be a table", .{name}),
    };
    if (!validName(name))
        return p.fail(&at, "invalid shared name '{s}': use ASCII letters, digits, '_', '.', '-', starting with a letter or digit", .{name});
    if (name.len > shared_name_max)
        return p.fail(
            &at,
            "shared name '{s}' has {d} characters; its records are files of that name, which can take {d}",
            .{ name, name.len, shared_name_max },
        );
    try p.keysNoted(s, &shared_keys, &at, "a shared input");
    const sp = try p.str(s, "path", &at, "shared");
    if (sp) |shared_path| if (!localPath(shared_path)) return p.failKey(&at, "path", "shared.{s}.path must be an explicit local path", .{name});
    const image = try p.str(s, "container", &at, "shared");
    const command = try p.str(s, "command", &at, "shared");
    const memory = try p.str(s, "memory", &at, "shared");
    if (image == null) {
        if (sp == null) return p.fail(&at, "shared.{s} needs a path, or a container, command and memory for a service", .{name});
        if (command != null or memory != null)
            return p.fail(&at, "shared.{s}: command and memory belong to a service, which needs a container", .{name});
    } else {
        if (command == null) return p.failKey(&at, "container", "shared.{s}: a service needs a command", .{name});
        if (memory == null) return p.failKey(&at, "container", "shared.{s}: a service needs the memory it holds", .{name});
    }
    const mib: ?u64 = if (memory) |m| parseMemoryMib(m) orelse
        return p.failKey(&at, "memory", "shared.{s}: invalid memory '{s}'", .{ name, m }) else null;
    const timeout_s: ?u64 = if (try p.str(s, "timeout", &at, "shared")) |text| blk: {
        if (image == null) return p.failKey(&at, "timeout", "shared.{s}: timeout limits a service's loading, which needs a container", .{name});
        break :blk parseDuration(text) orelse
            return p.failKey(&at, "timeout", "shared.{s}: invalid timeout '{s}' (use for example \"90s\", \"30m\", \"2h\")", .{ name, text });
    } else null;
    const retries: u32 = if (try p.int(s, "retries", &at, "shared")) |n| blk: {
        if (image == null) return p.failKey(&at, "retries", "shared.{s}: retries start a service again, which needs a container", .{name});
        if (n < 0 or n > count_max) return p.failKey(&at, "retries", "shared.{s}: retries must be from 0 to {d}", .{ name, count_max });
        break :blk @intCast(n);
    } else 0;
    const svc_mounts = try p.imageMounts(s, &at, "shared", name);
    if (svc_mounts.len > 0 and image == null)
        return p.failKey(&at, "mounts", "shared.{s}: mounts place host files inside a service's image, which needs a container", .{name});
    return .{
        .name = try arena.dupe(u8, name),
        .path = sp,
        .path_abs = if (sp) |shared_path| try sys.absolute(arena, p.root, shared_path) else null,
        .container = image,
        .command = command,
        .memory_mib = mib,
        .timeout_s = timeout_s,
        .retries = retries,
        .mounts = svc_mounts,
    };
}

const Needs = struct {
    threads: ?i64,
    memory: ?[]const u8,
    memory_max: ?[]const u8,
    memory_max_at: []const toml.PathSegment,
    disk: ?[]const u8,
    disk_at: []const toml.PathSegment,
    groups: []const GroupUse = &.{},
    shared: []const []const u8 = &.{},
};

fn parseNeeds(p: *Parser, r: *const toml.Table, at: []const toml.PathSegment, inner: []const toml.PathSegment, name: []const u8) !Needs {
    var needs: Needs = .{
        .threads = try p.int(r, "threads", at, name),
        .memory = try p.str(r, "memory", at, name),
        .memory_max = try p.str(r, "memory_max", at, name),
        .memory_max_at = at,
        .disk = try p.str(r, "disk", at, name),
        .disk_at = at,
    };
    const res = switch (r.get("resources") orelse return needs) {
        .table => |t| t,
        else => return p.fail(inner, "rule {s}: resources must be a table", .{name}),
    };
    try p.keysNoted(res, &resource_keys, inner, "rule resources");
    if (try p.int(res, "threads", inner, name)) |t| needs.threads = t;
    if (try p.str(res, "memory", inner, name)) |m| needs.memory = m;
    if (try p.str(res, "memory_max", inner, name)) |m| {
        needs.memory_max = m;
        needs.memory_max_at = inner;
    }
    if (try p.str(res, "disk", inner, name)) |d| {
        needs.disk = d;
        needs.disk_at = inner;
    }
    needs.shared = try p.strings(res, "shared", inner, name);
    for (needs.shared, 0..) |s, k| if (contains(needs.shared[0..k], s))
        return p.failKey(inner, "shared", "rule {s} lists shared input '{s}' twice", .{ name, s });
    needs.groups = try parseGroupUses(p, res, inner, name);
    return needs;
}

fn parseGroupUses(p: *Parser, res: *const toml.Table, at: []const toml.PathSegment, name: []const u8) ![]const GroupUse {
    const table = switch (res.get("groups") orelse return &.{}) {
        .table => |t| t,
        else => return p.failKey(at, "groups", "rule {s}: groups must be a table of counts", .{name}),
    };
    var uses: std.ArrayList(GroupUse) = .empty;
    var it = table.iterator();
    while (it.next()) |e| {
        const group = e.key_ptr.*;
        const count = switch (e.value_ptr.*) {
            .integer => |n| n.value,
            else => return p.failKey(at, "groups", "rule {s}: group counts must be integers", .{name}),
        };
        try uses.append(p.arena, .{
            .name = try p.arena.dupe(u8, group),
            .count = std.math.cast(u32, count) orelse
                return p.failKey(at, "groups", "rule {s}: group '{s}' count {d} must be from 1 to the group's max", .{ name, group, count }),
        });
    }
    return uses.items;
}

fn parseLinks(p: *Parser, r: *const toml.Table, at: []const toml.PathSegment, name: []const u8) ![]const Link {
    const table = switch (r.get("links") orelse return &.{}) {
        .table => |t| t,
        else => return p.failKey(at, "links", "rule {s}: links must be a table of name = input path", .{name}),
    };
    if (r.get("workdir") == null)
        return p.failKey(at, "links", "rule {s}: links are made in the rule's workdir, which it does not set", .{name});
    var links: std.ArrayList(Link) = .empty;
    var it = table.iterator();
    while (it.next()) |e| {
        const link = e.key_ptr.*;
        const target = switch (e.value_ptr.*) {
            .string => |s| s,
            else => return p.failKey(at, "links", "rule {s}: the target of link '{s}' must be a string", .{ name, link }),
        };
        if (link.len == 0 or std.mem.indexOfScalar(u8, link, '/') != null or std.mem.eql(u8, link, ".") or std.mem.eql(u8, link, ".."))
            return p.failKey(at, "links", "rule {s}: link name '{s}' must be a plain file name", .{ name, link });
        try links.append(p.arena, .{
            .name = try p.arena.dupe(u8, link),
            .target = try p.arena.dupe(u8, target),
            .target_abs = try sys.absolute(p.arena, p.root, target),
        });
    }
    return links.items;
}

fn parseLabels(
    p: *Parser,
    r: *const toml.Table,
    at: []const toml.PathSegment,
    name: []const u8,
    container: ?[]const u8,
    version: ?[]const u8,
) !Labels {
    var labels = deriveLabels(name, container);
    inline for (label_keys) |key| if (try p.str(r, key, at, name)) |value| {
        if (!validLabel(value))
            return p.failKey(at, key, "rule {s}: {s} must be 1 to 200 characters without control characters", .{ name, key });
        @field(labels, key) = value;
        @field(labels.declared, key) = true;
    };
    if (labels.tool == null) if (version) |v| {
        labels.tool = commandTool(v);
    };
    return labels;
}

fn withShared(p: *Parser, wf: *const Workflow, input: []const []const u8, names: []const []const u8) ![]const []const u8 {
    var all = input;
    for (names) |name| {
        const s = &wf.shared[wf.sharedIndex(name) orelse continue];
        if (s.path) |path| all = try withInput(p.arena, p.root, all, path, s.path_abs.?);
        for (s.mounts) |m| all = try withInput(p.arena, p.root, all, m.source, m.source_abs);
    }
    return all;
}

fn withMounted(p: *Parser, input: []const []const u8, mounts: []const ImageMount) ![]const []const u8 {
    if (mounts.len == 0) return input;
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(p.arena, input);
    for (mounts) |m| if (!contains(all.items, m.source)) try all.append(p.arena, m.source);
    return all.items;
}

fn parseCommand(p: *Parser, r: *const toml.Table, at: []const toml.PathSegment, name: []const u8) ![]const u8 {
    const shell = (try p.str(r, "shell", at, name)) orelse return p.fail(at, "rule {s} needs a shell command", .{name});
    if (std.mem.trim(u8, shell, " \t\r\n").len == 0)
        return p.failKey(at, "shell", "rule {s}: shell is empty; give the command that writes its outputs", .{name});
    if (std.mem.indexOfScalar(u8, shell, 0) != null)
        return p.failKey(at, "shell", "rule {s}: shell holds a NUL byte", .{name});
    return shell;
}

fn parseRule(p: *Parser, wf: *const Workflow, defaults: Defaults, i: usize, v: toml.Value) !Rule {
    const arena = p.arena;
    const at = [_]toml.PathSegment{ .{ .key = "rules" }, .{ .index = i } };
    const inner = at ++ [_]toml.PathSegment{.{ .key = "resources" }};
    const r = switch (v) {
        .table => |t| t,
        else => return p.fail(&at, "rules[{d}] must be a table", .{i}),
    };
    try p.keysNoted(r, &rule_keys, &at, "a rule");
    const name = (try p.str(r, "name", &at, "rule")) orelse return p.fail(&at, "rule {d} has no name", .{i + 1});
    if (!validName(name))
        return p.failKey(&at, "name", "invalid rule name '{s}': use ASCII letters, digits, '_', '.', '-', starting with a letter or digit", .{name});
    if (name.len > rule_name_max)
        return p.failKey(
            &at,
            "name",
            "rule name '{s}' has {d} characters; its attempts are kept in a directory of that name, which can take {d}",
            .{ name, name.len, rule_name_max },
        );
    const shell = try parseCommand(p, r, &at, name);
    const written_input = try p.strings(r, "input", &at, name);
    const output = try p.strings(r, "output", &at, name);
    const diagnostics = try p.strings(r, "diagnostics", &at, name);
    const version = try p.str(r, "version", &at, name);
    if (version) |command| if (std.mem.trim(u8, command, " \t\n").len == 0)
        return p.failKey(&at, "version", "rule {s}: version must be a command, such as \"STAR --version\"", .{name});
    const mounts = try p.imageMounts(r, &at, "rule", name);
    if (output.len == 0) return p.fail(&at, "rule {s} must declare output files", .{name});

    const needs = try parseNeeds(p, r, &at, &inner, name);
    const input = try withShared(p, wf, try withMounted(p, written_input, mounts), needs.shared);
    const threads = needs.threads orelse defaults.threads orelse 1;
    if (threads < 1 or threads > count_max) return p.fail(&at, "rule {s}: threads must be from 1 to {d}", .{ name, count_max });
    const memory = needs.memory orelse defaults.memory orelse return p.fail(&at, "rule {s} must declare memory", .{name});
    const memory_mib = parseMemoryMib(memory) orelse return p.fail(&at, "rule {s}: invalid memory '{s}'", .{ name, memory });
    var memory_max_mib: ?u64 = null;
    if (needs.memory_max) |text| {
        memory_max_mib = parseMemoryMib(text) orelse
            return p.failKey(needs.memory_max_at, "memory_max", "rule {s}: invalid memory_max '{s}'", .{ name, text });
        if (memory_max_mib.? < memory_mib)
            return p.failKey(needs.memory_max_at, "memory_max", "rule {s}: memory_max {s} is below its memory {s}", .{ name, text, memory });
    }
    const disk_mib = if (needs.disk) |text| parseMemoryMib(text) orelse
        return p.failKey(needs.disk_at, "disk", "rule {s}: invalid disk '{s}'", .{ name, text }) else 0;
    const priority = (try p.int(r, "priority", &at, name)) orelse 0;
    const retries = try p.int(r, "retries", &at, name);
    if (retries) |n| if (n < 0 or n > count_max)
        return p.failKey(&at, "retries", "rule {s}: retries must be from 0 to {d}", .{ name, count_max });
    const retry_on = try p.retryOn(r, &at, name);
    const timeout_s = if (try p.str(r, "timeout", &at, name)) |text| parseDuration(text) orelse
        return p.failKey(&at, "timeout", "rule {s}: invalid timeout '{s}' (use for example \"90s\", \"30m\", \"2h\")", .{ name, text }) else null;
    const log = try p.str(r, "log", &at, name);
    const benchmark = try p.str(r, "benchmark", &at, name);
    const workdir = try p.str(r, "workdir", &at, name);
    const links = try parseLinks(p, r, &at, name);
    const container = try p.str(r, "container", &at, name);
    const labels = try parseLabels(p, r, &at, name, container, version);

    return .{
        .line = p.line(&at),
        .name = name,
        .input = input,
        .input_abs = try absAll(arena, p.root, input),
        .output = output,
        .output_abs = try absAll(arena, p.root, output),
        .shell = shell,
        .threads = @intCast(threads),
        .memory_mib = memory_mib,
        .memory_text = memory,
        .memory_max_mib = memory_max_mib,
        .disk_mib = disk_mib,
        .priority = priority,
        .log = log,
        .log_abs = if (log) |path| try sys.absolute(arena, p.root, path) else null,
        .benchmark = benchmark,
        .benchmark_abs = if (benchmark) |path| try sys.absolute(arena, p.root, path) else null,
        .diagnostics = diagnostics,
        .diagnostics_abs = try absAll(arena, p.root, diagnostics),
        .intermediate_abs = try p.intermediate(r, &at, name, output),
        .version = version,
        .retries = if (retries) |n| @intCast(n) else null,
        .retry_on = retry_on,
        .timeout_s = timeout_s,
        .cutoff = (try p.boolean(r, "cutoff", &at, name)) orelse false,
        .container = container,
        .mounts = mounts,
        .workdir = workdir,
        .workdir_abs = if (workdir) |path| try sys.absolute(arena, p.root, path) else null,
        .links = links,
        .groups = needs.groups,
        .shared = needs.shared,
        .labels = labels,
    };
}

fn withInput(arena: Allocator, root: []const u8, input: []const []const u8, path: []const u8, path_abs: []const u8) ![]const []const u8 {
    for (input) |in| if (std.mem.eql(u8, try sys.absolute(arena, root, in), path_abs)) return input;
    const more = try arena.alloc([]const u8, input.len + 1);
    @memcpy(more[0..input.len], input);
    more[input.len] = path;
    return more;
}

fn absAll(arena: Allocator, root: []const u8, paths: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, paths.len);
    for (paths, 0..) |path, i| out[i] = try sys.absolute(arena, root, path);
    return out;
}

pub fn keyPath(root: []const u8, abs: []const u8) []const u8 {
    if (std.mem.eql(u8, root, "/")) return abs;
    if (std.mem.eql(u8, abs, root)) return ".";
    if (abs.len > root.len and std.mem.startsWith(u8, abs, root) and abs[root.len] == '/') return abs[root.len + 1 ..];
    return abs;
}

pub fn within(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/' or std.mem.eql(u8, root, "/");
}

fn checkWritable(
    gpa: Allocator,
    wf: *const Workflow,
    cache: *PathCache,
    rule: []const u8,
    written: []const u8,
    abs: []const u8,
    problem: *Problem,
) !void {
    if (!relativeLocal(written))
        return problem.set(gpa, "rule {s}: '{s}' must be a relative path inside the working directory", .{ rule, written });
    if (namesDirectory(written))
        return problem.set(gpa, "rule {s}: '{s}' names a directory; list each file the rule writes in it", .{ rule, written });
    if (!within(wf.root, abs)) return problem.set(gpa, "rule {s}: '{s}' leaves the working directory", .{ rule, written });
    if (inRecords(wf.root, abs))
        return problem.set(gpa, "rule {s}: '{s}' is inside the engine record directory", .{ rule, written });
    if (!cache.files) return;
    if (try sys.lstat(gpa, abs)) |id| {
        if (!id.isReg()) return problem.set(gpa, "rule {s}: existing '{s}' must be a regular file", .{ rule, written });
    }
    const parent = std.fs.path.dirname(abs) orelse return;
    const real_root = (try cache.real(wf.root)) orelse return;
    var head = parent;
    while (head.len > wf.root.len and within(wf.root, head)) : (head = std.fs.path.dirname(head) orelse break) {
        if (try cache.real(head) != null) break;
        if (try sys.lstat(gpa, head) != null)
            return problem.set(gpa, "rule {s}: '{s}' passes through a symlinked directory; name it by its real path", .{ rule, written });
    }
    const dest = (try cache.destination(parent)) orelse return;
    defer gpa.free(dest);
    if (!within(real_root, dest)) return problem.set(gpa, "rule {s}: the parent of '{s}' resolves outside the working directory", .{ rule, written });
    if (!sameBelow(wf.root, parent, real_root, dest))
        return problem.set(gpa, "rule {s}: '{s}' passes through a symlinked directory; name it by its real path", .{ rule, written });
}

fn sameBelow(root: []const u8, path: []const u8, real_root: []const u8, real: []const u8) bool {
    if (!within(root, path) or !within(real_root, real)) return false;
    return std.mem.eql(u8, std.mem.trimStart(u8, path[root.len..], "/"), std.mem.trimStart(u8, real[real_root.len..], "/"));
}

fn namesDirectory(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "/") or std.mem.eql(u8, path, ".") or std.mem.endsWith(u8, path, "/.");
}

fn hasParentComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return true;
    return false;
}

const Inode = struct { dev: u64, ino: u64 };

const PathCache = struct {
    gpa: Allocator,
    files: bool = true,
    ids: std.StringHashMapUnmanaged(?sys.Identity) = .empty,
    reals: std.StringHashMapUnmanaged(?[]u8) = .empty,
    kept: std.ArrayList([]u8) = .empty,

    fn deinit(self: *PathCache) void {
        var it = self.reals.valueIterator();
        while (it.next()) |v| if (v.*) |s| self.gpa.free(s);
        self.reals.deinit(self.gpa);
        self.ids.deinit(self.gpa);
        for (self.kept.items) |p| self.gpa.free(p);
        self.kept.deinit(self.gpa);
    }

    fn keep(self: *PathCache, path: []u8) ![]const u8 {
        errdefer self.gpa.free(path);
        try self.kept.append(self.gpa, path);
        return path;
    }

    fn stat(self: *PathCache, path: []const u8) !?sys.Identity {
        if (!self.files) return null;
        if (self.ids.get(path)) |v| return v;
        const id = try sys.stat(self.gpa, path);
        try self.ids.put(self.gpa, path, id);
        return id;
    }

    fn real(self: *PathCache, path: []const u8) !?[]const u8 {
        if (!self.files) return null;
        if (self.reals.get(path)) |v| return v;
        const r: ?[]u8 = blk: {
            const dir = std.fs.path.dirname(path) orelse break :blk try sys.realpath(self.gpa, path);
            const id = (try sys.lstat(self.gpa, path)) orelse break :blk null;
            if (id.mode & 0o170000 == 0o120000) break :blk try sys.realpath(self.gpa, path);
            if (!self.ids.contains(path)) try self.ids.put(self.gpa, path, id);
            const real_dir = (try self.real(dir)) orelse break :blk null;
            break :blk try std.fs.path.join(self.gpa, &.{ real_dir, std.fs.path.basename(path) });
        };
        errdefer if (r) |x| self.gpa.free(x);
        try self.reals.put(self.gpa, path, r);
        return r;
    }

    fn destination(self: *PathCache, path: []const u8) !?[]u8 {
        var head = path;
        while (true) {
            if (try self.real(head)) |r| {
                const rest = path[head.len..];
                if (std.mem.eql(u8, r, "/") and rest.len > 0) return try self.gpa.dupe(u8, rest);
                return try std.mem.concat(self.gpa, u8, &.{ r, rest });
            }
            head = std.fs.path.dirname(head) orelse return null;
        }
    }
};

const symlinks_max = 40;

fn destinationOfInput(cache: *PathCache, path: []const u8) !?[]u8 {
    const gpa = cache.gpa;
    var at = path;
    follow: for (0..symlinks_max) |_| {
        var head: []const u8 = at;
        while (try cache.real(head) == null) : (head = std.fs.path.dirname(head) orelse return null) {
            if (!cache.files) continue;
            const id = (try sys.lstat(gpa, head)) orelse continue;
            if (id.mode & 0o170000 != 0o120000) continue;
            const target = try sys.readlink(gpa, head);
            defer gpa.free(target);
            at = try cache.keep(try std.fs.path.resolve(gpa, &.{
                std.fs.path.dirname(head) orelse "/",
                target,
                std.mem.trimStart(u8, at[head.len..], "/"),
            }));
            continue :follow;
        }
        return cache.destination(at);
    }
    return null;
}

fn dotDotDiffers(gpa: Allocator, cache: *PathCache, root: []const u8, written: []const u8, abs: []const u8) !bool {
    if (!cache.files) return false;
    var it = std.mem.splitScalar(u8, written, '/');
    var end: ?usize = null;
    var pos: usize = 0;
    while (it.next()) |part| {
        pos += part.len;
        if (std.mem.eql(u8, part, "..")) end = pos;
        pos += 1;
    }
    const cut = end orelse return false;
    const raw = if (std.fs.path.isAbsolute(written)) written[0..cut] else try std.fs.path.join(gpa, &.{ root, written[0..cut] });
    defer if (!std.fs.path.isAbsolute(written)) gpa.free(raw);
    const kernel = (try sys.realpath(gpa, raw)) orelse return false;
    defer gpa.free(kernel);
    const rest = std.mem.trimStart(u8, written[cut..], "/");
    const target = try std.fs.path.join(gpa, &.{ kernel, rest });
    defer gpa.free(target);
    const lexical = (try cache.destination(abs)) orelse return false;
    defer gpa.free(lexical);
    return !std.mem.eql(u8, std.mem.trimEnd(u8, target, "/"), std.mem.trimEnd(u8, lexical, "/"));
}

const PathOwners = std.StringHashMapUnmanaged([]const u8);

const RuleChecks = struct {
    gpa: Allocator,
    wf: *const Workflow,
    problem: *Problem,
    cache: PathCache,
    names: std.StringHashMapUnmanaged(void) = .empty,
    outputs: PathOwners = .empty,
    side_files: PathOwners = .empty,
    output_inodes: std.AutoHashMapUnmanaged(Inode, void) = .empty,
    side_inodes: std.AutoHashMapUnmanaged(Inode, []const u8) = .empty,

    fn deinit(c: *RuleChecks) void {
        c.names.deinit(c.gpa);
        c.outputs.deinit(c.gpa);
        c.side_files.deinit(c.gpa);
        c.output_inodes.deinit(c.gpa);
        c.side_inodes.deinit(c.gpa);
        c.cache.deinit();
    }

    fn add(c: *RuleChecks, comptime fmt: []const u8, args: anytype) !void {
        try c.problem.add(c.gpa, fmt, args);
    }

    fn rule(c: *RuleChecks, r: *const Rule) !void {
        if ((try c.names.fetchPut(c.gpa, r.name, {})) != null)
            return c.add("duplicate rule name '{s}'", .{r.name});
        for (r.input) |in| if (!localPath(in))
            try c.add("rule {s}: input '{s}' must be an explicit local path", .{ r.name, in });
        for (r.output, r.output_abs) |written, abs| try c.output(r, written, abs);
        if (r.log) |written| try c.sideFile(r, written, r.log_abs.?);
        if (r.benchmark) |written| try c.sideFile(r, written, r.benchmark_abs.?);
        try c.diagnostics(r);
        try c.groups(r);
        try c.services(r);
        if (r.workdir) |written| try c.workdir(r, written, r.workdir_abs.?);
        try c.insideInputs(r);
        try c.linkTargets(r);
        try c.containerKeys(r);
        try c.sharedNames(r);
    }

    fn writable(c: *RuleChecks, r: *const Rule, written: []const u8, abs: []const u8) !bool {
        checkWritable(c.gpa, c.wf, &c.cache, r.name, written, abs, c.problem) catch |err| switch (err) {
            error.Invalid => return false,
            else => return err,
        };
        return true;
    }

    fn output(c: *RuleChecks, r: *const Rule, written: []const u8, abs: []const u8) !void {
        if (!try c.writable(r, written, abs)) return;
        if (c.outputs.get(abs)) |other| {
            if (std.mem.eql(u8, other, r.name))
                return c.add("rule {s} lists output '{s}' twice", .{ r.name, written });
            return c.add("rules {s} and {s} both produce '{s}'", .{ other, r.name, written });
        }
        try c.outputs.put(c.gpa, abs, r.name);
        const out_id = try c.cache.stat(abs);
        if (out_id) |id| if ((try c.output_inodes.fetchPut(c.gpa, .{ .dev = id.dev, .ino = id.ino }, {})) != null)
            return c.add("rule {s}: output '{s}' is a hard link to another declared output", .{ r.name, written });
        for (r.input_abs) |in| {
            if (std.mem.eql(u8, in, abs))
                return c.add("rule {s} cannot overwrite its own input '{s}'", .{ r.name, written });
            const b = out_id orelse continue;
            const a = (try c.cache.stat(in)) orelse continue;
            if (a.dev == b.dev and a.ino == b.ino)
                return c.add("rule {s}: input and output '{s}' are the same file", .{ r.name, written });
        }
    }

    fn sideFile(c: *RuleChecks, r: *const Rule, written: []const u8, abs: []const u8) !void {
        if (!try c.writable(r, written, abs)) return;
        if (c.side_files.get(abs)) |other|
            return c.add("rules {s} and {s} write the same log or benchmark '{s}'", .{ other, r.name, written });
        try c.side_files.put(c.gpa, abs, r.name);
    }

    fn diagnostics(c: *RuleChecks, r: *const Rule) !void {
        for (r.diagnostics, r.diagnostics_abs, 0..) |written, abs, k| {
            if (!relativeLocal(written))
                try c.add("rule {s}: diagnostics '{s}' must be a relative path inside the working directory", .{ r.name, written })
            else if (inRecords(c.wf.root, abs))
                try c.add("rule {s}: diagnostics '{s}' is inside the engine record directory", .{ r.name, written })
            else if (contains(r.diagnostics_abs[0..k], abs))
                try c.add("rule {s} lists diagnostics '{s}' twice", .{ r.name, written });
        }
    }

    fn groups(c: *RuleChecks, r: *const Rule) !void {
        for (r.groups) |g| {
            const max = c.wf.groupMax(g.name) orelse {
                try c.add("rule {s} uses undeclared resource group '{s}'", .{ r.name, g.name });
                continue;
            };
            if (g.count < 1 or g.count > max)
                try c.add("rule {s}: group '{s}' count {d} must be from 1 to the group's max of {d}", .{ r.name, g.name, g.count, max });
        }
    }

    fn services(c: *RuleChecks, r: *const Rule) !void {
        var count: usize = 0;
        for (r.shared) |name| {
            const k = c.wf.sharedIndex(name) orelse continue;
            if (!c.wf.shared[k].isService()) continue;
            count += 1;
            if (r.container == null)
                try c.add("rule {s} uses the shared service '{s}'; only container rules can join a service", .{ r.name, name });
        }
        if (count > 1) try c.add("rule {s} uses {d} shared services; a rule can join one", .{ r.name, count });
    }

    fn workdir(c: *RuleChecks, r: *const Rule, written: []const u8, abs: []const u8) !void {
        const root = c.wf.root;
        if (!relativeLocal(written) or !within(root, abs) or std.mem.eql(u8, abs, root))
            return c.add("rule {s}: workdir '{s}' must be a directory below the working directory", .{ r.name, written });
        if (inRecords(root, abs))
            return c.add("rule {s}: workdir '{s}' is inside the engine record directory", .{ r.name, written });
        const dest = (try c.cache.destination(abs)) orelse return;
        defer c.gpa.free(dest);
        if (!sameBelow(root, abs, (try c.cache.real(root)) orelse root, dest))
            try c.add("rule {s}: workdir '{s}' passes through a symlinked directory; name it by its real path", .{ r.name, written });
    }

    fn insideInputs(c: *RuleChecks, r: *const Rule) !void {
        inputs: for (r.input_abs, r.input) |in, in_written| {
            for (r.shared) |name| {
                const k = c.wf.sharedIndex(name) orelse continue;
                if (c.wf.shared[k].path_abs) |p| if (std.mem.eql(u8, p, in)) continue :inputs;
            }
            var it: WrittenPaths = .{ .rule = r };
            while (it.next()) |p| if (p.abs.len > in.len and within(in, p.abs))
                try c.add(
                    "rule {s}: {s}'{s}' is inside its directory input '{s}'; write it outside that directory",
                    .{ r.name, p.what(), p.written, in_written },
                );
        }
    }

    fn linkTargets(c: *RuleChecks, r: *const Rule) !void {
        for (r.links) |l| if (!contains(r.input_abs, l.target_abs))
            try c.add("rule {s}: link '{s}' points at '{s}', which is not an input of the rule", .{ r.name, l.name, l.target });
    }

    fn containerKeys(c: *RuleChecks, r: *const Rule) !void {
        const image = r.container orelse {
            if (r.mounts.len > 0)
                try c.add("rule {s} has mounts but no container; mounts place host files inside an image", .{r.name});
            return;
        };
        if (image.len == 0 or std.mem.indexOfAny(u8, image, " \t\n") != null)
            try c.add("rule {s}: invalid container image '{s}'", .{ r.name, image });
    }

    fn sharedNames(c: *RuleChecks, r: *const Rule) !void {
        for (r.shared) |name| {
            if (c.wf.sharedIndex(name) != null) continue;
            var declared: std.ArrayList([]const u8) = .empty;
            defer declared.deinit(c.gpa);
            for (c.wf.shared) |s| try declared.append(c.gpa, s.name);
            if (closest(declared.items, name)) |hint|
                try c.add("rule {s} uses undeclared shared input '{s}'; did you mean '{s}'?", .{ r.name, name, hint })
            else
                try c.add("rule {s} uses undeclared shared input '{s}'", .{ r.name, name });
        }
    }

    // --- Paths of different rules ---

    fn sideFileOverlap(c: *RuleChecks, abs: []const u8, owner: []const u8) !void {
        if (c.outputs.contains(abs))
            return c.add("rule {s}: a log or benchmark overlaps a declared output", .{owner});
        const id = (try c.cache.stat(abs)) orelse return;
        const inode: Inode = .{ .dev = id.dev, .ino = id.ino };
        if (c.output_inodes.contains(inode))
            return c.add("rule {s}: a log or benchmark is a hard link to a declared output", .{owner});
        if (try c.side_inodes.fetchPut(c.gpa, inode, owner)) |other|
            try c.add("rule {s}: a log or benchmark is a hard link to a log or benchmark of rule {s}", .{ owner, other.value });
    }

    fn fileAncestors(c: *RuleChecks, r: *const Rule) !void {
        var it: WrittenPaths = .{ .rule = r };
        while (it.next()) |p| {
            if (p.directory) if (c.writer(p.abs)) |owner|
                try c.add("rule {s}: workdir '{s}' is a directory, but rule {s} writes that path as a file", .{ r.name, p.written, owner });
            var dir = std.fs.path.dirname(p.abs) orelse continue;
            while (dir.len > c.wf.root.len and within(c.wf.root, dir)) : (dir = std.fs.path.dirname(dir) orelse break) {
                const owner = c.writer(dir) orelse continue;
                try c.add(
                    "rule {s}: {s}'{s}' needs '{s}' to be a directory, but rule {s} writes that path as a file",
                    .{ r.name, p.what(), p.written, keyPath(c.wf.root, dir), owner },
                );
                break;
            }
        }
    }

    fn writer(c: *const RuleChecks, abs: []const u8) ?[]const u8 {
        return c.outputs.get(abs) orelse c.side_files.get(abs);
    }

    fn input(c: *RuleChecks, r: *const Rule, written: []const u8, abs: []const u8) !void {
        if (c.side_files.get(abs)) |owner|
            return c.add("rule {s}: input '{s}' is the log or benchmark of rule {s}", .{ r.name, written, owner });
        if (c.side_inodes.count() > 0) if (try c.cache.stat(abs)) |id| if (c.side_inodes.get(.{ .dev = id.dev, .ino = id.ino })) |owner|
            return c.add("rule {s}: input '{s}' is the same file as the log or benchmark of rule {s}", .{ r.name, written, owner });
        if (try dotDotDiffers(c.gpa, &c.cache, c.wf.root, written, abs))
            return c.add(
                "rule {s}: input '{s}' names another file than it spells: a '..' follows a symlink; write the path without '..'",
                .{ r.name, written },
            );
        if (!c.outputs.contains(abs) and try c.reachesOutput(abs))
            try c.add("rule {s}: declare the producer path instead of the symlink '{s}'", .{ r.name, written });
    }

    fn reachesOutput(c: *RuleChecks, abs: []const u8) !bool {
        const root = c.wf.root;
        const dest = (try destinationOfInput(&c.cache, abs)) orelse return false;
        defer c.gpa.free(dest);
        const real_root = (try c.cache.real(root)) orelse root;
        if (!within(real_root, dest) or sameBelow(root, abs, real_root, dest)) return false;
        const named = try std.fs.path.join(c.gpa, &.{ root, dest[real_root.len..] });
        defer c.gpa.free(named);
        if (c.outputs.contains(named)) return true;
        var paths = c.outputs.keyIterator();
        while (paths.next()) |p| if (within(named, p.*)) return true;
        return false;
    }

    fn linkPlaces(c: *RuleChecks, r: *const Rule) !void {
        for (r.links) |l| {
            const at = try std.fs.path.join(c.gpa, &.{ r.workdir_abs orelse return, l.name });
            defer c.gpa.free(at);
            const owner = c.writer(at) orelse continue;
            try c.add(
                "rule {s}: link '{s}' in workdir '{s}' stands where rule {s} writes, so writing there would change '{s}'",
                .{ r.name, l.name, r.workdir.?, owner, l.target },
            );
        }
    }
};

const WrittenPaths = struct {
    rule: *const Rule,
    at: usize = 0,

    const Path = struct {
        written: []const u8,
        abs: []const u8,
        directory: bool = false,

        fn what(p: Path) []const u8 {
            return if (p.directory) "workdir " else "";
        }
    };

    fn next(it: *WrittenPaths) ?Path {
        const r = it.rule;
        while (true) {
            const k = it.at;
            it.at += 1;
            if (k < r.output.len) return .{ .written = r.output[k], .abs = r.output_abs[k] };
            switch (k - r.output.len) {
                0 => if (r.log) |p| return .{ .written = p, .abs = r.log_abs.? },
                1 => if (r.benchmark) |p| return .{ .written = p, .abs = r.benchmark_abs.? },
                2 => if (r.workdir) |p| return .{ .written = p, .abs = r.workdir_abs.?, .directory = true },
                else => return null,
            }
        }
    }
};

fn checkRules(gpa: Allocator, wf: *const Workflow, problem: *Problem, files: bool) !void {
    const prior = problem.count;
    defer problem.current_line = 0;
    var checks: RuleChecks = .{ .gpa = gpa, .wf = wf, .problem = problem, .cache = .{ .gpa = gpa, .files = files } };
    defer checks.deinit();
    for (wf.rules) |*r| {
        problem.current_line = r.line;
        try checks.rule(r);
    }
    var side_files = checks.side_files.iterator();
    while (side_files.next()) |e| {
        problem.current_line = if (wf.ruleIndex(e.value_ptr.*)) |k| wf.rules[k].line else 0;
        try checks.sideFileOverlap(e.key_ptr.*, e.value_ptr.*);
    }
    for (wf.rules) |*r| {
        problem.current_line = r.line;
        try checks.fileAncestors(r);
    }
    for (wf.rules) |*r| {
        problem.current_line = r.line;
        for (r.input, r.input_abs) |written, abs| try checks.input(r, written, abs);
    }
    for (wf.rules) |*r| {
        problem.current_line = r.line;
        try checks.linkPlaces(r);
    }
    if (problem.count > prior) return error.Invalid;
}

pub fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// --- JSON Schema ---

const SchemaType = enum { any, string, integer, boolean, strings, string_table, integer_table, resources };

const SchemaKey = struct { name: []const u8, type: SchemaType, help: []const u8 };

const workflow_types = [_]SchemaKey{
    .{ .name = "name", .type = .string, .help = "name of the workflow, required" },
    .{ .name = "version", .type = .string, .help = "your version label" },
    .{ .name = "description", .type = .any, .help = "what the workflow does; any value, not read" },
    .{ .name = "author", .type = .any, .help = "who wrote it; any value, not read" },
    .{ .name = "format_version", .type = .integer, .help = "workflow format, 1" },
};
const default_types = [_]SchemaKey{
    .{ .name = "threads", .type = .integer, .help = "threads of rules that set none" },
    .{ .name = "memory", .type = .string, .help = "memory of rules that set none, such as \"4G\"" },
};
const group_types = [_]SchemaKey{
    .{ .name = "max", .type = .integer, .help = "units taken at once, from 1" },
};
const shared_types = [_]SchemaKey{
    .{ .name = "path", .type = .string, .help = "file or directory held once; a service's read-only index" },
    .{ .name = "container", .type = .string, .help = "image of a service" },
    .{ .name = "command", .type = .string, .help = "command that loads a service" },
    .{ .name = "memory", .type = .string, .help = "memory a service holds, such as \"30G\"" },
    .{ .name = "timeout", .type = .string, .help = "limit on a service's loading, such as \"30m\"" },
    .{ .name = "retries", .type = .integer, .help = "starts of a service again" },
    .{ .name = "mounts", .type = .string_table, .help = "host path = path in the image" },
};
const rule_types = [_]SchemaKey{
    .{ .name = "name", .type = .string, .help = "unique rule name, required" },
    .{ .name = "input", .type = .strings, .help = "files and directories it reads" },
    .{ .name = "output", .type = .strings, .help = "files it writes, at least one" },
    .{ .name = "shell", .type = .string, .help = "the command, required" },
    .{ .name = "threads", .type = .integer, .help = "threads, from 1" },
    .{ .name = "memory", .type = .string, .help = "memory, such as \"8G\"" },
    .{ .name = "memory_max", .type = .string, .help = "most memory a retry after an out-of-memory kill gets" },
    .{ .name = "disk", .type = .string, .help = "space it expects to write, such as \"50G\"" },
    .{ .name = "resources", .type = .resources, .help = "threads, memory, groups and shared inputs" },
    .{ .name = "priority", .type = .integer, .help = "higher starts first" },
    .{ .name = "log", .type = .string, .help = "copy of stdout and stderr" },
    .{ .name = "benchmark", .type = .string, .help = "JSON summary of a completed attempt" },
    .{ .name = "retries", .type = .integer, .help = "extra attempts" },
    .{ .name = "retry_on", .type = .strings, .help = "failures its retries cover: memory, timeout, signal, exit, output" },
    .{ .name = "timeout", .type = .string, .help = "limit per attempt, such as \"2h\"" },
    .{ .name = "cutoff", .type = .boolean, .help = "key consumers on output bytes" },
    .{ .name = "container", .type = .string, .help = "run in this local image" },
    .{ .name = "mounts", .type = .string_table, .help = "host path = path in the image" },
    .{ .name = "workdir", .type = .string, .help = "directory the command starts in" },
    .{ .name = "links", .type = .string_table, .help = "link name = input, in workdir" },
    .{ .name = "step", .type = .string, .help = "pipeline step it is an instance of" },
    .{ .name = "category", .type = .string, .help = "group of steps it belongs to" },
    .{ .name = "tool", .type = .string, .help = "program it runs" },
    .{ .name = "sample", .type = .string, .help = "data it works on" },
    .{ .name = "diagnostics", .type = .strings, .help = "files kept when an attempt fails" },
    .{ .name = "intermediate", .type = .any, .help = "true, or the outputs clean may remove" },
    .{ .name = "version", .type = .string, .help = "command that prints the tool version" },
};
const resource_types = [_]SchemaKey{
    .{ .name = "threads", .type = .integer, .help = "threads, from 1" },
    .{ .name = "memory", .type = .string, .help = "memory, such as \"8G\"" },
    .{ .name = "memory_max", .type = .string, .help = "most memory a retry after an out-of-memory kill gets" },
    .{ .name = "disk", .type = .string, .help = "space it expects to write, such as \"50G\"" },
    .{ .name = "groups", .type = .integer_table, .help = "resource group = units" },
    .{ .name = "shared", .type = .strings, .help = "shared inputs it uses" },
};

pub fn keyHelp(types: []const SchemaKey, name: []const u8) ?SchemaKey {
    for (types) |k| if (std.mem.eql(u8, k.name, name)) return k;
    return null;
}

pub const schema_tables = [_]struct { keys: []const []const u8, types: []const SchemaKey }{
    .{ .keys = &workflow_keys, .types = &workflow_types },
    .{ .keys = &default_keys, .types = &default_types },
    .{ .keys = &group_keys, .types = &group_types },
    .{ .keys = &shared_keys, .types = &shared_types },
    .{ .keys = &rule_keys, .types = &rule_types },
    .{ .keys = &resource_keys, .types = &resource_types },
};

fn writeKeyType(w: *std.Io.Writer, k: SchemaKey) std.Io.Writer.Error!void {
    switch (k.type) {
        .any => return w.print("{{\"description\":{f}}}", .{std.json.fmt(k.help, .{})}),
        .string => try w.writeAll("{\"type\":\"string\""),
        .integer => try w.writeAll("{\"type\":\"integer\""),
        .boolean => try w.writeAll("{\"type\":\"boolean\""),
        .strings => try w.writeAll("{\"type\":\"array\",\"items\":{\"type\":\"string\"}"),
        .string_table => try w.writeAll("{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}"),
        .integer_table => try w.writeAll("{\"type\":\"object\",\"additionalProperties\":{\"type\":\"integer\"}"),
        .resources => {
            try w.writeAll("{");
            try writeTable(w, &resource_keys, &resource_types);
        },
    }
    try w.print(",\"description\":{f}}}", .{std.json.fmt(k.help, .{})});
}

fn writeTable(w: *std.Io.Writer, keys: []const []const u8, types: []const SchemaKey) std.Io.Writer.Error!void {
    try w.writeAll("\"type\":\"object\",\"additionalProperties\":false,\"properties\":{");
    for (keys, 0..) |name, n| {
        if (n > 0) try w.writeAll(",");
        try w.print("{f}:", .{std.json.fmt(name, .{})});
        try writeKeyType(w, keyHelp(types, name) orelse .{ .name = name, .type = .string, .help = "" });
    }
    try w.writeAll("}");
}

pub fn writeSchema(w: *std.Io.Writer) !void {
    try w.writeAll("{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\",\"title\":\"kanit workflow, format 1\",");
    try w.writeAll("\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"workflow\",\"rules\"],\"properties\":{");
    try w.writeAll("\"workflow\":{");
    try writeTable(w, &workflow_keys, &workflow_types);
    try w.writeAll(",\"required\":[\"name\"]},\"defaults\":{");
    try writeTable(w, &default_keys, &default_types);
    try w.writeAll("},\"resource_groups\":{\"type\":\"object\",\"additionalProperties\":{");
    try writeTable(w, &group_keys, &group_types);
    try w.writeAll(",\"required\":[\"max\"]}},\"shared\":{\"type\":\"object\",\"additionalProperties\":{");
    try writeTable(w, &shared_keys, &shared_types);
    try w.writeAll("}},\"rules\":{\"type\":\"array\",\"items\":{");
    try writeTable(w, &rule_keys, &rule_types);
    try w.writeAll(",\"required\":[\"name\",\"output\",\"shell\"]}}}}\n");
}
