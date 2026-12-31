//! Results from another run folder: `plan --from DIR` and `run --from DIR`.
//!
//! A result is taken when it would be reused if this workflow ran in DIR. So
//! the workflow is read once more with DIR as its root and decided by the same
//! code, on the records and files there. A relative path that names another
//! file here, such as the sample sheet of each folder, counts as the same one
//! when the bytes are equal.
//!
//! Files are copied by reflink where the file system has it, and as plain
//! copies elsewhere, never as links: a tool that writes in place would change
//! both folders. DIR is only read. A taken result is recorded with the
//! identities its files have here, as if it had run here, and its attempt lies
//! in `taken/` of the launch that took it.
//!
//! Behind a `cutoff` producer that has to run, a result may still hold: it
//! comes along too, recorded with the outputs its producer had there, and the
//! launch reuses it if the producer writes the same bytes again.
//!
//! Commands write more than their rules declare, and later rules may use it,
//! such as an index beside an alignment. So the undeclared files go along: the
//! ones in or below the folder of a taken output that changed since its rule
//! began, unless a rule that is not taken writes in a folder nearer to them.
//! Files that lie in no rule's folder, and those at the top of the run folder,
//! go along when they changed while the attempt of a taken rule ran.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const state = @import("state.zig");
const records = @import("records.zig");
const named = @import("named.zig");
const copies = @import("copies.zig");
const plan = @import("plan.zig");
const tracker = @import("tracker.zig");
const units = @import("units.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const within = workflow.within;
const keyPath = workflow.keyPath;
const join = std.fs.path.join;

// --- The other folder ---

pub const Source = struct {
    gpa: Allocator,
    root: []const u8,
    st: state.State,
    ids: state.Identities,
    wf: workflow.Workflow,
    g: graph.Graph,
    lock: ?sys.Fd,

    pub fn open(gpa: Allocator, a: Allocator, root: []const u8, here: *const workflow.Workflow, file: []const u8, hold: bool, why: *[]const u8) !*Source {
        if (eql(u8, root, here.root)) return refused(a, why, "--from names the working directory itself", .{});
        const rec = try records.recordsDir(a, root);
        if (!sys.exists(gpa, rec)) return refused(a, why, "{s} holds no kanit records", .{root});
        const lock = if (hold) records.hold(gpa, rec) catch |err| switch (err) {
            error.Busy => return refused(a, why, "a launch is running in {s}; take its results once it has ended", .{root}),
            else => return err,
        } else null;
        errdefer if (lock) |fd| sys.close(fd);
        var st = state.loadRecorded(gpa, a, rec) catch |err| {
            why.* = (try state.loadErrorText(a, err, rec)) orelse return err;
            return error.Refused;
        };
        errdefer st.deinit();
        var problem: workflow.Problem = .{};
        defer gpa.free(problem.message);
        var wf = workflow.loadRecorded(gpa, file, root, &problem) catch |err| return if (err == error.Invalid) refused(a, why, "{s}: {s}", .{ root, problem.message }) else err;
        errdefer wf.deinit();
        for (@constCast(wf.rules), here.rules) |*there, r| there.threads = r.threads;
        var g = graph.build(gpa, &wf, &problem) catch |err| return if (err == error.Cycle or err == error.Invalid) refused(a, why, "{s}: {s}", .{ root, problem.message }) else err;
        errdefer g.deinit();
        const s = try a.create(Source);
        s.* = .{ .gpa = gpa, .root = root, .st = st, .ids = undefined, .wf = wf, .g = g, .lock = lock };
        s.ids = .initFor(gpa, &s.st);
        s.ids.removed = &s.st.data.removed;
        return s;
    }

    pub fn copied(self: *Source, a: Allocator, accept: bool, mask: []const bool) !usize {
        if (!accept) return copies.count(a, &self.st, &self.ids, &self.wf, mask);
        _ = try copies.take(self.gpa, a, &self.st, &self.ids, &self.wf, &self.g, mask);
        return 0;
    }

    pub fn deinit(self: *Source) void {
        self.ids.deinit();
        self.g.deinit();
        self.wf.deinit();
        self.st.deinit();
        if (self.lock) |fd| sys.close(fd);
    }
};

fn refused(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) error{ Refused, OutOfMemory } {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.Refused;
}

// --- What is taken ---

pub const reasons = [_]struct { end: []const u8, class: []const u8 }{
    .{ .end = " exists here", .class = "an output exists here" },
    .{ .end = " was made here", .class = "a producer was made here" },
    .{ .end = " holds other files here", .class = "a folder it reads holds other files here" },
    .{ .end = ", which its command names, differs here", .class = "a file its command names differs here" },
    .{ .end = " differs here", .class = "an input differs here" },
};

pub const changed_there = "changed since it was made";

pub const File = struct { path: []const u8, kind: enum { output, side, undeclared }, size: u64, link: bool };

pub const Choice = struct {
    take: []bool,
    also: []bool,
    why: []?[]const u8,
    there: plan.Context,
    decided: []plan.Decision,
    files: std.StringArrayHashMapUnmanaged(File) = .empty,
    dirs: std.StringArrayHashMapUnmanaged(void) = .empty,
    unreadable: usize = 0,

    pub fn comes(self: *const Choice, i: usize) bool {
        return self.take[i] or self.also[i];
    }
};

pub fn choose(ctx: *plan.Context, src: *Source, mask: []const bool, here: []const plan.Decision, list_files: bool) !Choice {
    const a = ctx.a;
    const n = ctx.wf.rules.len;
    var self: Chooser = .{
        .gpa = ctx.gpa,
        .a = a,
        .ctx = ctx,
        .src = src,
        .same = .{ .gpa = ctx.gpa, .a = a, .here = ctx.wf.root, .there = src.root },
        .held = try a.alloc(bool, n),
        .why = try a.alloc(?[]const u8, n),
        .reads = try a.alloc(?Chooser.Reads, n),
    };
    @memset(self.held, false);
    @memset(self.why, null);
    @memset(self.reads, null);
    try self.assumeMissing(mask);
    for (0..n) |i| if (mask[i]) try self.holdHere(i, here[i]);

    var there: plan.Context = try .init(ctx.gpa, a, &src.wf, &src.g, &src.st, &src.ids, ctx.env_text, ctx.environ);
    there.extras = ctx.extras;
    there.held = self.held;
    var out: Choice = .{ .take = try a.alloc(bool, n), .also = try a.alloc(bool, n), .why = self.why, .there = there, .decided = undefined };
    @memset(out.also, false);
    while (true) {
        out.there.rebuild = .empty;
        out.decided = try out.there.decideAll(mask);
        for (out.take, mask, here, out.decided) |*t, m, h, d| t.* = m and h.run and !d.run;
        self.start(&out);
        if (!try self.holdReaders(&out)) break;
    }
    try self.findAlso(&out, mask, here);
    if (list_files and !self.gathered) try self.gather(&out);
    for (out.why, 0..) |*w, i| {
        if (!mask[i] or !here[i].run or out.take[i]) continue;
        if (ctx.st.data.rules.map.contains(ctx.wf.rules[i].name)) {
            w.* = if (self.producerTaken(&out, i, here)) "a producing rule changed" else null;
        } else if (w.* == null) w.* = try self.reasonOf(&out, i, here);
    }
    return out;
}

const Chooser = struct {
    gpa: Allocator,
    a: Allocator,
    ctx: *plan.Context,
    src: *Source,
    same: Same,
    held: []bool,
    why: []?[]const u8,
    reads: []?Reads,
    gathered: bool = false,
    agreed: std.StringHashMapUnmanaged(bool) = .empty,
    inputs: std.StringHashMapUnmanaged(bool) = .empty,

    const Reads = struct { inside: []const []const u8, apart: ?[]const u8 };

    fn hold(self: *Chooser, i: usize, comptime fmt: []const u8, args: anytype) !void {
        self.held[i] = true;
        self.why[i] = try std.fmt.allocPrint(self.a, fmt, args);
    }

    fn assumeMissing(self: *Chooser, mask: []const bool) !void {
        for (self.src.wf.rules, self.ctx.wf.rules, mask) |r, mine, m| if (m and r.input_abs.len == mine.input_abs.len) for (r.input_abs, mine.input_abs) |there, here| {
            if (eql(u8, there, here) or self.src.g.produces(there)) continue;
            const known = self.src.ids.get(there) catch |err| if (err == error.Unreadable) null else return err;
            if (known == null) try self.src.ids.assume(there, "not there");
        };
    }

    fn holdHere(self: *Chooser, i: usize, here: plan.Decision) !void {
        const r = &self.ctx.wf.rules[i];
        const recorded = self.ctx.st.data.rules.map.get(r.name);
        if (self.ctx.asked(i)) return self.hold(i, "rerun requested", .{});
        if (!here.run) {
            const there = self.src.st.data.rules.map.get(r.name);
            if (there == null or !eql(u8, attemptOf(recorded.?.attempt), attemptOf(there.?.attempt))) try self.hold(i, "already made here", .{});
            return;
        }
        for (r.output_abs) |o| {
            const path = keyPath(self.ctx.wf.root, o);
            if (!sys.exists(self.gpa, o) or (recorded == null and try self.same.copied(path))) continue;
            return self.hold(i, "{s}" ++ reasons[0].end, .{path});
        }
    }

    fn start(self: *Chooser, out: *Choice) void {
        out.files = .empty;
        out.dirs = .empty;
        out.unreadable = 0;
        self.gathered = false;
        self.agreed = .empty;
    }

    fn holdReaders(self: *Chooser, out: *Choice) !bool {
        var more = false;
        for (out.take, 0..) |t, i| if (t) {
            self.why[i] = (try self.obstacle(out, i)) orelse continue;
            self.held[i] = true;
            more = true;
        };
        return more;
    }

    fn findAlso(self: *Chooser, out: *Choice, mask: []const bool, here: []const plan.Decision) !void {
        const barred = try self.a.alloc(bool, mask.len);
        @memset(barred, false);
        var again = false;
        while (true) : (again = true) {
            var any = false;
            @memset(out.also, false);
            for (self.src.g.order) |i| {
                if (!mask[i] or !here[i].run or out.take[i] or self.held[i] or barred[i]) continue;
                out.also[i] = try self.mayHold(out, i);
                any = any or out.also[i];
            }
            if (any or again) self.start(out);
            var more = false;
            for (out.also, 0..) |x, i| if (x and try self.obstacle(out, i) != null) {
                barred[i] = true;
                more = true;
            };
            if (!more) return;
        }
    }

    fn mayHold(self: *Chooser, out: *Choice, i: usize) !bool {
        const there = &out.there;
        const cut = &there.cut.?;
        const e = there.st.data.rules.map.get(there.wf.rules[i].name) orelse return false;
        var waits = false;
        for (there.g.parents[i]) |p| {
            if (!out.decided[p].run) continue;
            waits = true;
            if (!out.also[p] and (!there.wf.rules[p].cutoff or cut.outputs[p] == null)) return false;
        }
        if (!waits) return false;
        var missing: ?[]const u8 = null;
        const k = (try state.ruleKey(self.a, there.ids, there.wf, there.g.parents[i], i, there.st, cut, Recorded{}, try out.there.env.of(there.st, &there.wf.rules[i]), there.engine_id, there.extras[i], &missing)) orelse return false;
        return try state.reuseCheck(self.gpa, there.ids, &e, &k) == .reuse;
    }

    fn obstacle(self: *Chooser, out: *Choice, i: usize) !?[]const u8 {
        const r = &self.src.wf.rules[i];
        const mine = &self.ctx.wf.rules[i];
        if (r.input_abs.len != mine.input_abs.len) return "its inputs are spelled differently from here";
        for (r.input, r.input_abs, mine.input_abs) |written, there, here| {
            if (eql(u8, there, here) or self.src.g.producer.contains(there)) continue;
            if (self.src.g.produces(there)) {
                if (!try self.agreesWith(out, written, there, here, true)) return try std.fmt.allocPrint(self.a, "{s}" ++ reasons[2].end, .{written});
                continue;
            }
            const seen = try self.inputs.getOrPut(self.a, there);
            if (!seen.found_existing) seen.value_ptr.* = try self.agrees(null, there, here, true);
            if (!seen.value_ptr.*) return try std.fmt.allocPrint(self.a, "{s}" ++ reasons[4].end, .{written});
        }
        if (self.reads[i] == null) self.reads[i] = try self.undeclared(i);
        const reads = self.reads[i].?;
        if (reads.apart) |path| return try std.fmt.allocPrint(self.a, "{s}" ++ reasons[3].end, .{path});
        for (reads.inside) |path| {
            if (!try self.agreesWith(out, path, try join(self.a, &.{ self.src.root, path }), try join(self.a, &.{ self.ctx.wf.root, path }), false)) return try std.fmt.allocPrint(self.a, "{s}" ++ reasons[3].end, .{path});
        }
        return null;
    }

    fn agreesWith(self: *Chooser, out: *Choice, path: []const u8, there: []const u8, here: []const u8, deep: bool) !bool {
        if (!self.gathered) try self.gather(out);
        const seen = try self.agreed.getOrPut(self.a, try std.mem.concat(self.a, u8, &.{ path, if (deep) "/" else "" }));
        if (!seen.found_existing) seen.value_ptr.* = try self.agrees(out, there, here, deep);
        return seen.value_ptr.*;
    }

    fn undeclared(self: *Chooser, i: usize) !Reads {
        var inside: std.ArrayList([]const u8) = .empty;
        const there = try named.find(self.gpa, self.a, &self.src.wf, &self.src.g, i);
        const here = try named.find(self.gpa, self.a, self.ctx.wf, self.ctx.g, i);
        for ([_][]const named.Path{ there, here }, [_][]const named.Path{ here, there }, [_][]const u8{ self.src.root, self.ctx.wf.root }) |list, other, root| for (list) |p| {
            if (!p.exists) continue;
            if (within(root, p.path)) {
                const path = keyPath(root, p.path);
                for (inside.items) |q| {
                    if (eql(u8, q, path)) break;
                } else try inside.append(self.a, path);
            } else for (other) |q| {
                if (q.exists and eql(u8, q.path, p.path)) break;
            } else return .{ .inside = &.{}, .apart = p.path };
        };
        return .{ .inside = inside.items, .apart = null };
    }

    fn comes(self: *const Chooser, out: ?*const Choice, there: []const u8) bool {
        const o = out orelse return false;
        return within(self.src.root, there) and o.files.contains(keyPath(self.src.root, there));
    }

    fn agrees(self: *Chooser, out: ?*const Choice, there: []const u8, here: []const u8, deep: bool) !bool {
        const id = (sys.stat(self.gpa, there) catch return false) orelse return false;
        if (!id.isDir()) return self.comes(out, there) or try self.same.bytes(there, here);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (sys.exists(self.gpa, here)) {
            const fd = sys.openDir(self.gpa, here) catch return false;
            defer sys.close(fd);
            var entries: sys.DirEntries = .{ .fd = fd };
            while (try entries.next()) |e| {
                if (!records.isRecords(e.name) and !sys.exists(self.gpa, try join(a, &.{ there, e.name }))) return false;
            }
        } else if (out == null or !out.?.dirs.contains(keyPath(self.src.root, there))) return false;
        const fd = sys.openDir(self.gpa, there) catch return false;
        const entries = entries: {
            defer sys.close(fd);
            break :entries try sys.listEntries(self.gpa, fd);
        };
        defer sys.freeEntries(self.gpa, entries);
        for (entries) |e| {
            if (records.isRecords(e.name)) continue;
            const x = try join(a, &.{ there, e.name });
            const y = try join(a, &.{ here, e.name });
            const l = (try sys.lstat(self.gpa, x)) orelse return false;
            if (l.isDir()) {
                if (deep and !try self.agrees(out, x, y, true)) return false;
            } else if (!self.comes(out, x) and !try self.same.bytes(x, y)) return false;
        }
        return true;
    }

    fn producerTaken(self: *const Chooser, out: *const Choice, i: usize, here: []const plan.Decision) bool {
        var taken = false;
        for (self.ctx.g.parents[i]) |p| {
            if (here[p].run and !out.take[p]) return false;
            taken = taken or out.take[p];
        }
        return taken and std.mem.startsWith(u8, here[i].reason, "producer ");
    }

    fn reasonOf(self: *Chooser, out: *const Choice, i: usize, here: []const plan.Decision) ![]const u8 {
        const why = out.decided[i].reason;
        if (out.also[i]) return why;
        for (self.ctx.g.parents[i]) |p| if (self.held[p]) {
            const word = self.ctx.names.word[p];
            return if (here[p].run) std.fmt.allocPrint(self.a, "producer {s} runs", .{word}) else std.fmt.allocPrint(self.a, "producer {s}" ++ reasons[1].end, .{word});
        };
        if (std.mem.endsWith(u8, why, plan.if_repeated)) return why[0 .. why.len - plan.if_repeated.len];
        const changed = "output changed: ";
        if (!std.mem.startsWith(u8, why, changed)) return why;
        const path = why[changed.len .. std.mem.indexOf(u8, why, " (run refuses") orelse why.len];
        return std.fmt.allocPrint(self.a, changed_there ++ ": {s}", .{path});
    }

    // --- Undeclared files ---

    const Owner = union(enum) { nobody, other, taken: i128 };

    const Walk = struct {
        owners: std.StringHashMapUnmanaged(Owner) = .empty,
        known: std.StringHashMapUnmanaged(void) = .empty,
        spans: []const Span = &.{},
    };

    const Span = struct {
        from: i128,
        to: i128,

        fn before(_: void, x: Span, y: Span) bool {
            return x.from < y.from;
        }
    };

    const clock_step_ns = 10 * std.time.ns_per_ms;

    fn spanOf(self: *Chooser, e: state.Entry) !?Span {
        const wall: i128 = @trunc(e.wall_s * std.time.ns_per_s);
        const text = sys.readFile(self.gpa, try join(self.a, &.{ e.attempt, "record.json" })) catch |err| if (err == error.OutOfMemory) return err else "";
        defer self.gpa.free(text);
        const started: ?i128 = if (std.json.parseFromSliceLeaky(struct { started: []const u8 }, self.a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |v| tracker.parseTime(v.started) else |_| null;
        const from = started orelse (tracker.parseTime(e.finished) orelse return null) - wall;
        return .{ .from = from - clock_step_ns, .to = from + wall + std.time.ns_per_ms };
    }

    fn gather(self: *Chooser, out: *Choice) !void {
        self.gathered = true;
        const src = self.src;
        const a = self.a;
        var w: Walk = .{};
        var spans: std.ArrayList(Span) = .empty;
        var launches: std.StringHashMapUnmanaged(void) = .empty;
        for (src.wf.rules) |*r| try self.writes(&w, r);
        for (src.st.data.rules.map.values()) |e| for (e.outputs) |o| try w.known.put(a, o.path, {});
        for (src.wf.rules) |r| for (r.input, r.input_abs) |written, in| {
            if (!std.fs.path.isAbsolute(written) and !src.g.produces(in)) try w.known.put(a, in, {});
        };
        for (src.wf.rules, 0..) |*r, i| {
            if (!out.comes(i)) continue;
            const e = src.st.data.rules.map.get(r.name).?;
            for (r.output_abs) |o| try self.add(out, o, .output);
            for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |x| try self.add(out, x, .side);
            const span = (try self.spanOf(e)) orelse continue;
            try spans.append(a, span);
            for (r.output_abs) |o| try self.claim(&w, std.fs.path.dirname(o).?, span.from);
            if (r.workdir_abs) |d| try self.claim(&w, d, span.from);
            const launch = launchOf(e.attempt) orelse continue;
            if (!(try launches.getOrPut(a, launch)).found_existing) try self.earlierWrites(&w, launch);
        }
        std.mem.sort(Span, spans.items, {}, Span.before);
        w.spans = try merged(a, spans.items);
        if (spans.items.len > 0) try self.walk(out, &w, "", .nobody, true);
        for (out.files.keys()) |path| {
            var at = std.fs.path.dirname(path);
            while (at) |d| : (at = std.fs.path.dirname(d)) if ((try out.dirs.getOrPut(a, d)).found_existing) break;
        }
    }

    fn add(self: *Chooser, out: *Choice, abs: []const u8, kind: @FieldType(File, "kind")) !void {
        const l = (try sys.lstat(self.gpa, abs)) orelse return;
        const path = keyPath(self.src.root, abs);
        try out.files.put(self.a, path, .{ .path = path, .kind = kind, .size = l.size, .link = l.isLink() });
    }

    fn writes(self: *Chooser, w: *Walk, r: *const workflow.Rule) !void {
        for (r.output_abs) |o| {
            try w.known.put(self.a, o, {});
            try w.owners.put(self.a, std.fs.path.dirname(o).?, .other);
        }
        if (r.workdir_abs) |d| try w.owners.put(self.a, d, .other);
        for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |x| try w.known.put(self.a, x, {});
    }

    fn earlierWrites(self: *Chooser, w: *Walk, launch: []const u8) !void {
        var problem: workflow.Problem = .{};
        defer self.gpa.free(problem.message);
        var wf = workflow.loadRecorded(self.gpa, try join(self.a, &.{ launch, "workflow" }), self.src.root, &problem) catch |err| return if (err == error.OutOfMemory) err else {};
        defer wf.deinit();
        for (wf.rules) |*r| {
            for (r.output_abs) |o| {
                try w.known.put(self.a, try self.a.dupe(u8, o), {});
                const d = std.fs.path.dirname(o).?;
                if (!w.owners.contains(d)) try w.owners.put(self.a, try self.a.dupe(u8, d), .other);
            }
            for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |x| try w.known.put(self.a, try self.a.dupe(u8, x), {});
        }
    }

    fn claim(self: *Chooser, w: *Walk, dir: []const u8, began: i128) !void {
        const o = (try w.owners.getOrPut(self.a, dir)).value_ptr;
        o.* = .{ .taken = if (o.* == .taken) @min(o.taken, began) else began };
    }

    fn walk(self: *Chooser, out: *Choice, w: *const Walk, path: []const u8, owner: Owner, here: bool) !void {
        const dir = if (path.len == 0) self.src.root else try join(self.a, &.{ self.src.root, path });
        const fd = sys.openDir(self.gpa, dir) catch |err| {
            if (err == error.OutOfMemory) return err;
            out.unreadable += @intFromBool(owner == .taken);
            return;
        };
        const entries = entries: {
            defer sys.close(fd);
            break :entries try sys.listEntries(self.gpa, fd);
        };
        defer sys.freeEntries(self.gpa, entries);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (entries) |e| {
            if (records.isRecords(e.name)) continue;
            _ = scratch.reset(.retain_capacity);
            const abs = try join(scratch.allocator(), &.{ dir, e.name });
            if (w.known.contains(abs) or eql(u8, abs, self.ctx.wf.root)) continue;
            const l = (sys.lstat(self.gpa, abs) catch continue) orelse continue;
            const child = keyPath(self.src.root, abs);
            if (l.isDir()) {
                const below = w.owners.get(abs) orelse owner;
                const kept = try self.a.dupe(u8, child);
                if (below == .taken) try out.dirs.put(self.a, kept, {});
                try self.walk(out, w, kept, below, here and sys.exists(self.gpa, try join(scratch.allocator(), &.{ self.ctx.wf.root, child })));
                continue;
            }
            if (!l.isReg() and !l.isLink()) continue;
            const goes = switch (owner) {
                .taken => |began| l.ctime_ns >= began,
                .other => false,
                .nobody => covered(w.spans, l.ctime_ns),
            };
            if (!goes or (here and sys.exists(self.gpa, try join(scratch.allocator(), &.{ self.ctx.wf.root, child })))) continue;
            const kept = try self.a.dupe(u8, child);
            try out.files.put(self.a, kept, .{ .path = kept, .kind = .undeclared, .size = l.size, .link = l.isLink() });
        }
    }

    fn merged(a: Allocator, spans: []const Span) ![]const Span {
        var out: std.ArrayList(Span) = .empty;
        for (spans) |s| {
            const last = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
            if (last != null and s.from <= last.?.to) last.?.to = @max(last.?.to, s.to) else try out.append(a, s);
        }
        return out.items;
    }

    fn covered(spans: []const Span, when: i128) bool {
        var lo: usize = 0;
        var hi = spans.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (spans[mid].to < when) lo = mid + 1 else hi = mid;
        }
        return lo < spans.len and spans[lo].from <= when;
    }
};

const Same = struct {
    gpa: Allocator,
    a: Allocator,
    here: []const u8,
    there: []const u8,
    known: std.StringHashMapUnmanaged(bool) = .empty,

    fn bytes(self: *Same, there: []const u8, here: []const u8) !bool {
        if (self.known.get(there)) |v| return v;
        const v = self.read(there, here) catch |err| if (err == error.OutOfMemory) return err else false;
        try self.known.put(self.a, try self.a.dupe(u8, there), v);
        return v;
    }

    fn read(self: *Same, there: []const u8, here: []const u8) !bool {
        const p = (try sys.stat(self.gpa, there)) orelse return false;
        const q = (try sys.stat(self.gpa, here)) orelse return false;
        if (p.dev == q.dev and p.ino == q.ino) return true;
        if (!p.isReg() or !q.isReg() or p.size != q.size) return false;
        return sys.sameBytes(self.gpa, there, here);
    }

    fn copied(self: *Same, path: []const u8) !bool {
        const there = try join(self.a, &.{ self.there, path });
        const here = try join(self.a, &.{ self.here, path });
        const p = (try sys.lstat(self.gpa, there)) orelse return false;
        const q = (try sys.lstat(self.gpa, here)) orelse return false;
        return p.isReg() == q.isReg() and (p.isLink() or p.mtime_ns == q.mtime_ns) and try self.bytes(there, here);
    }
};

fn launchOf(attempt: []const u8) ?[]const u8 {
    var at = attempt;
    for (0..3) |_| at = std.fs.path.dirname(at) orelse return null;
    return at;
}

fn plainName(name: []const u8) bool {
    return name.len > 0 and name[0] != '.';
}

fn attemptOf(attempt: []const u8) []const u8 {
    const launch = launchOf(attempt) orelse return attempt;
    return attempt[launch.len - std.fs.path.basename(launch).len ..];
}

pub fn origin(gpa: Allocator, a: Allocator, attempt: []const u8) !?[]const u8 {
    const launch = launchOf(attempt) orelse return null;
    if (!eql(u8, std.fs.path.basename(std.fs.path.dirname(launch) orelse return null), records.taken_dir)) return null;
    const text = sys.readFile(gpa, try join(a, &.{ launch, "launch.json" })) catch return null;
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(struct { workdir: []const u8 }, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    return v.workdir;
}

// --- Decisions for plan ---

pub fn merge(choice: *const Choice, mask: []const bool, here: []plan.Decision) void {
    for (here, 0..) |*d, i| {
        if (!mask[i] or !d.run) continue;
        if (choice.take[i]) {
            d.* = .{ .run = false, .take = true, .reason = "unchanged" };
            continue;
        }
        if (choice.why[i]) |w| d.reason = w;
    }
}

// --- Taking ---

pub const Taken = struct { rules: usize = 0, waiting: usize = 0, files: usize = 0, undeclared: usize = 0, unreadable: usize = 0, bytes: u64 = 0, copied_bytes: u64 = 0 };

pub fn carry(ctx: *plan.Context, src: *Source, choice: *Choice, launch_dir: []const u8, floor_mib: u64, why: *[]const u8) !Taken {
    const a = ctx.a;
    const gpa = ctx.gpa;
    const root = ctx.wf.root;
    var t: Taken = .{ .unreadable = choice.unreadable };
    if (choice.files.count() == 0 and std.mem.indexOfScalar(bool, choice.take, true) == null) return t;
    for (choice.dirs.keys()) |d| try sys.mkdirAll(gpa, try join(a, &.{ root, d }));
    var left: u64 = 0;
    for (choice.files.values()) |f| left += f.size;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (choice.files.values()) |f| {
        _ = scratch.reset(.retain_capacity);
        const from = try join(scratch.allocator(), &.{ src.root, f.path });
        const to = try join(scratch.allocator(), &.{ root, f.path });
        left -|= f.size;
        if (f.kind == .output and sys.exists(gpa, to)) continue;
        if (f.kind == .side) try sys.unlink(gpa, to);
        if (f.link) {
            const target = try sys.readlink(scratch.allocator(), from);
            try sys.symlink(gpa, if (std.fs.path.isAbsolute(target) and within(src.root, target)) try join(scratch.allocator(), &.{ root, keyPath(src.root, target) }) else target, to);
        } else {
            const c = sys.copyFile(gpa, from, to, .whole) catch |err| {
                if (err != error.AccessDenied or f.kind != .undeclared) return err;
                t.unreadable += 1;
                continue;
            };
            if (f.kind == .output and !try src.ids.stillIs(try join(scratch.allocator(), &.{ src.root, f.path }), c.id)) {
                try sys.unlink(gpa, to);
                return refused(a, why, "{s} changed while its results were taken", .{from});
            }
            if (!c.shared and f.size > 0) {
                if (t.copied_bytes == 0) {
                    const free = (try sys.space(gpa, root)).free_mib;
                    if (left / (1 << 20) + floor_mib > free) return refused(a, why, "the files left to copy need {s}, and of the {s} free in {s} --min-free-disk keeps {s}", .{ try sizeText(a, left), try sizeText(a, free << 20), root, try sizeText(a, floor_mib << 20) });
                }
                t.copied_bytes += f.size;
            }
            t.bytes += f.size;
        }
        t.files += 1;
        t.undeclared += @intFromBool(f.kind == .undeclared);
    }
    try record(ctx, src, choice, launch_dir, &t);
    return t;
}

fn sizeText(a: Allocator, n: u64) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try units.bytes(&w.writer, n);
    return w.written();
}

const Recorded = struct {
    pub fn get(_: Recorded, _: usize) ?[]const u8 {
        return null;
    }
};

fn record(ctx: *plan.Context, src: *Source, choice: *Choice, launch_dir: []const u8, t: *Taken) !void {
    const a = ctx.a;
    const gpa = ctx.gpa;
    const st = ctx.st;
    const sa = st.allocator();
    var cut = try state.Cutoff.init(a, gpa, ctx.wf, st, ctx.ids, false);
    ctx.ids.forgetAll();
    var launches: std.StringHashMapUnmanaged(void) = .empty;
    for (ctx.g.order) |i| {
        if (!choice.comes(i)) continue;
        for (ctx.g.parents[i]) |p| if (choice.decided[p].run and !choice.also[p]) try cut.record(a, p, try outputsThere(ctx, src, choice, p));
        const r = &ctx.wf.rules[i];
        const was = src.st.data.rules.map.get(r.name).?;
        const known = choice.there.cut.?.outputs[i] orelse was.outputs;
        for (r.output_abs, src.wf.rules[i].output_abs) |o, from| {
            if (st.data.restored) |*m| _ = m.map.swapRemove(o);
            _ = st.data.removed.map.swapRemove(o);
            if (sys.exists(gpa, o)) continue;
            if (src.st.data.removed.map.get(from)) |id| try st.data.removed.map.put(sa, try sa.dupe(u8, o), try sa.dupe(u8, id));
        }
        var missing: ?[]const u8 = null;
        const env_text = src.st.data.envs.map.get(was.env) orelse ctx.env_text;
        const k = (try state.ruleKey(sa, ctx.ids, ctx.wf, ctx.g.parents[i], i, st, &cut, Recorded{}, env_text, ctx.engine_id, ctx.extras[i], &missing)) orelse continue;
        const outputs = try sa.alloc(state.Output, r.output_abs.len);
        const whole = for (r.output_abs, src.wf.rules[i].output_abs, outputs) |o, from, *x| {
            const digest = for (known) |y| {
                if (eql(u8, y.path, from)) break y.sha256;
            } else null;
            x.* = .{ .path = try sa.dupe(u8, o), .id = try sa.dupe(u8, (try ctx.ids.get(o)) orelse break false), .sha256 = if (digest) |d| try sa.dupe(u8, d) else null };
        } else true;
        if (!whole) continue;
        try st.data.rules.map.put(sa, try sa.dupe(u8, r.name), .{
            .key = k.key,
            .command = k.command,
            .env = k.env,
            .request = k.request,
            .writes = k.writes,
            .inputs = k.inputs,
            .parents = k.parents,
            .engine = k.engine,
            .outputs = outputs,
            .attempt = try copyAttempt(ctx, src, choice, i, launch_dir, &launches),
            .finished = try sa.dupe(u8, was.finished),
            .wall_s = was.wall_s,
            .input_ids = try ownedIds(sa, k.input_ids),
        });
        (if (choice.take[i]) &t.rules else &t.waiting).* += 1;
        if (!st.data.envs.map.contains(k.env)) try st.data.envs.map.put(sa, k.env, try sa.dupe(u8, env_text));
        for ([_][]const []const u8{ r.input_abs, r.output_abs }) |paths| for (paths) |p| {
            try st.data.files.map.put(sa, try sa.dupe(u8, p), try sa.dupe(u8, (try ctx.ids.get(p)) orelse continue));
        };
        if (r.cutoff and choice.there.cut.?.outputs[i] != null) try cut.record(a, i, outputs);
    }
    const rec = try records.recordsDir(a, ctx.wf.root);
    try st.save(gpa);
    const open = try records.Journal.unfinished(gpa, a, rec);
    if (open.len == 0) return;
    var journal = try records.Journal.open(gpa, rec);
    defer journal.close();
    for (open) |name| if (ctx.wf.ruleIndex(name)) |i| if (choice.comes(i)) try journal.mark(gpa, "done", name);
}

fn outputsThere(ctx: *const plan.Context, src: *const Source, choice: *const Choice, p: usize) ![]const state.Output {
    const known = choice.there.cut.?.outputs[p].?;
    const out = try ctx.a.alloc(state.Output, known.len);
    for (known, out) |x, *y| y.* = .{ .path = try join(ctx.a, &.{ ctx.wf.root, keyPath(src.root, x.path) }), .id = x.id, .sha256 = x.sha256 };
    return out;
}

fn ownedIds(a: Allocator, ids: []const state.InputId) ![]const state.InputId {
    const out = try a.alloc(state.InputId, ids.len);
    for (ids, out) |x, *y| y.* = .{ .path = try a.dupe(u8, x.path), .id = try a.dupe(u8, x.id) };
    return out;
}

fn copyAttempt(ctx: *plan.Context, src: *Source, choice: *Choice, i: usize, launch_dir: []const u8, launches: *std.StringHashMapUnmanaged(void)) ![]const u8 {
    const a = ctx.a;
    const gpa = ctx.gpa;
    const e = src.st.data.rules.map.get(ctx.wf.rules[i].name).?;
    const launch = std.fs.path.basename(launchOf(e.attempt) orelse "");
    const number = std.fs.path.basename(e.attempt);
    const to = try join(ctx.st.allocator(), &.{ launch_dir, records.taken_dir, if (plainName(launch)) launch else "unknown", "attempts", ctx.wf.rules[i].name, if (plainName(number)) number else "001" });
    try sys.mkdirAll(gpa, to);
    const from = launchOf(e.attempt) orelse return to;
    if (!(try launches.getOrPut(a, from)).found_existing) for ([_][]const u8{ "launch.json", "versions.json", "workflow" }) |name| {
        copyRecord(gpa, try join(a, &.{ from, name }), try join(a, &.{ launchOf(to).?, name })) catch |err| if (err != error.FileNotFound and err != error.PathAlreadyExists) return err;
    };
    const fd = sys.openDir(gpa, e.attempt) catch |err| return if (err == error.FileNotFound) to else err;
    const entries = entries: {
        defer sys.close(fd);
        break :entries try sys.listEntries(gpa, fd);
    };
    defer sys.freeEntries(gpa, entries);
    for (entries) |x| {
        const file = try join(a, &.{ e.attempt, x.name });
        if (x.kind != regular and (x.kind != 0 or !((try sys.lstat(gpa, file)) orelse continue).isReg())) continue;
        const copy = try join(a, &.{ to, x.name });
        if (eql(u8, x.name, "record.json")) try copyRecorded(ctx, choice, i, file, copy, e) else try copyRecord(gpa, file, copy);
    }
    return to;
}

const regular = 8;

fn copyRecord(gpa: Allocator, from: []const u8, to: []const u8) !void {
    _ = try sys.copyFile(gpa, from, to, .plain);
}

fn copyRecorded(ctx: *plan.Context, choice: *Choice, i: usize, from: []const u8, to: []const u8, e: state.Entry) !void {
    const a = ctx.a;
    const there = &choice.there;
    const compared = try named.sinceRun(&there.folders, a, there.wf, there.g, i, e.attempt, e.finished);
    if (compared.len == 0) return copyRecord(ctx.gpa, from, to);
    const text = try sys.readFile(ctx.gpa, from);
    defer ctx.gpa.free(text);
    var v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else copyRecord(ctx.gpa, from, to);
    if (v != .object) return copyRecord(ctx.gpa, from, to);
    var seen: std.json.Array = .init(a);
    if (v.object.get("undeclared")) |old| if (old == .array) for (old.array.items) |x| {
        const path = if (x == .object) if (x.object.get("path")) |p| if (p == .string) p.string else continue else continue else continue;
        const settled = for (compared) |c| {
            if (!c.changed and eql(u8, keyPath(there.wf.root, c.path), path)) break true;
        } else false;
        if (!settled) try seen.append(x);
    };
    for (compared) |c| {
        if (c.changed) continue;
        const path = keyPath(there.wf.root, c.path);
        const here = if (std.fs.path.isAbsolute(path)) path else try join(a, &.{ ctx.wf.root, path });
        const id = (named.identity(&ctx.folders, a, here) catch continue) orelse continue;
        var x: std.json.ObjectMap = .empty;
        try x.put(a, "path", .{ .string = path });
        try x.put(a, "id", .{ .string = id });
        try seen.append(.{ .object = x });
    }
    try v.object.put(a, "undeclared", .{ .array = seen });
    try records.writeJson(ctx.gpa, to, v);
}
