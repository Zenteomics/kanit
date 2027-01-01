//! The rule graph: its edges, order and selection, and the views `kanit graph`
//! draws of it. A rule depends on the rules that produce its inputs. A directory
//! input depends on every rule that writes inside it, be it an output, a log, a
//! benchmark or its working files.
//!
//! The rules layer shows which rules feed which; the files layer puts the files
//! between them; the resources layer adds shared inputs, each held once, and the
//! resource groups. A view can collapse the samples of a step, focus on a rule,
//! follow one path between two rules, or show who writes and uses a shared input.
const std = @import("std");
const workflow = @import("workflow.zig");
const Allocator = std.mem.Allocator;
const units = @import("units.zig");
const eql = std.mem.eql;

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    parents: []const []const usize,
    children: []const []const usize,
    order: []const usize,
    producer: std.StringHashMapUnmanaged(usize),
    outputs: []const Output,

    pub fn produces(self: *const Graph, path: []const u8) bool {
        if (self.producer.contains(path)) return true;
        return below(self.outputs, path).len > 0;
    }

    pub fn deinit(self: *Graph) void {
        self.arena.deinit();
    }
};

pub fn build(gpa: Allocator, wf: *const workflow.Workflow, cycle_message: *workflow.Problem) !Graph {
    var g: Graph = undefined;
    g.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer g.arena.deinit();
    const a = g.arena.allocator();
    const n = wf.rules.len;

    g.producer = .empty;
    for (wf.rules, 0..) |r, i| for (r.output_abs) |o| try g.producer.put(a, o, i);
    var outs: std.ArrayList(Output) = .empty;
    for (wf.rules, 0..) |r, i| {
        for (r.output_abs) |o| try outs.append(a, .{ .path = o, .rule = i });
        for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |o| try outs.append(a, .{ .path = o, .rule = i });
        if (r.workdir_abs) |d| try outs.append(a, .{ .path = try std.mem.concat(a, u8, &.{ d, any_file }), .rule = i });
    }
    std.mem.sort(Output, outs.items, {}, Output.lessThan);
    g.outputs = outs.items;

    const parents = try a.alloc([]const usize, n);
    var child_lists = try a.alloc(std.ArrayList(usize), n);
    for (child_lists) |*c| c.* = .empty;
    for (wf.rules, 0..) |r, i| {
        var ps: std.ArrayList(usize) = .empty;
        for (r.input_abs) |in| {
            if (g.producer.get(in)) |pi| {
                if (std.mem.indexOfScalar(usize, ps.items, pi) == null) try ps.append(a, pi);
            }
            for (below(g.outputs, in)) |o| {
                if (o.rule == i) continue;
                if (std.mem.indexOfScalar(usize, ps.items, o.rule) == null) try ps.append(a, o.rule);
            }
        }
        std.mem.sortUnstable(usize, ps.items, {}, std.sort.asc(usize));
        parents[i] = ps.items;
        for (ps.items) |pi| try child_lists[pi].append(a, i);
    }
    const children = try a.alloc([]const usize, n);
    for (child_lists, 0..) |c, i| children[i] = c.items;
    g.parents = parents;
    g.children = children;

    const pending = try a.alloc(usize, n);
    for (parents, 0..) |ps, i| pending[i] = ps.len;
    var ready: std.PriorityQueue(usize, void, lessIndex) = .empty;
    defer ready.deinit(gpa);
    for (pending, 0..) |c, i| if (c == 0) try ready.push(gpa, i);
    var order: std.ArrayList(usize) = .empty;
    while (ready.pop()) |i| {
        try order.append(a, i);
        for (children[i]) |c| {
            pending[c] -= 1;
            if (pending[c] == 0) try ready.push(gpa, c);
        }
    }
    if (order.items.len != n) {
        const cycle = try findCycle(a, parents, pending);
        var text: std.Io.Writer.Allocating = .init(a);
        for (cycle) |i| try text.writer.print("{s} -> ", .{wf.rules[i].name});
        try text.writer.writeAll(wf.rules[cycle[0]].name);
        cycle_message.current_line = wf.rules[cycle[0]].line;
        _ = cycle_message.set(gpa, "the rule graph has a cycle: {s} (each rule writes an input of the next)", .{text.written()}) catch {};
        cycle_message.current_line = 0;
        return error.Cycle;
    }
    g.order = order.items;
    try checkSharedWriters(gpa, wf, &g, cycle_message);
    return g;
}

fn findCycle(a: Allocator, parents: []const []const usize, pending: []const usize) ![]usize {
    var i = for (pending, 0..) |c, k| {
        if (c > 0) break k;
    } else unreachable;
    const seen_at = try a.alloc(?usize, pending.len);
    @memset(seen_at, null);
    var walk: std.ArrayList(usize) = .empty;
    while (seen_at[i] == null) {
        seen_at[i] = walk.items.len;
        try walk.append(a, i);
        i = for (parents[i]) |p| {
            if (pending[p] > 0) break p;
        } else unreachable;
    }
    const loop = walk.items[seen_at[i].?..];
    std.mem.reverse(usize, loop);
    return loop;
}

const any_file = "/.";

pub const Output = struct {
    path: []const u8,
    rule: usize,

    pub fn shown(self: Output) []const u8 {
        return if (std.mem.endsWith(u8, self.path, any_file)) self.path[0 .. self.path.len - any_file.len] else self.path;
    }

    fn lessThan(_: void, x: Output, y: Output) bool {
        return std.mem.lessThan(u8, x.path, y.path);
    }
};

pub fn below(outputs: []const Output, dir: []const u8) []const Output {
    var lo: usize = 0;
    var hi: usize = outputs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (beforeDirSlash(outputs[mid].path, dir)) lo = mid + 1 else hi = mid;
    }
    var end = lo;
    while (end < outputs.len and isBelow(dir, outputs[end].path)) end += 1;
    return outputs[lo..end];
}

fn beforeDirSlash(path: []const u8, dir: []const u8) bool {
    const n = @min(path.len, dir.len);
    switch (std.mem.order(u8, path[0..n], dir[0..n])) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (path.len <= dir.len) return true;
    return path[dir.len] < '/';
}

fn isBelow(dir: []const u8, path: []const u8) bool {
    return path.len > dir.len + 1 and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

fn checkSharedWriters(gpa: Allocator, wf: *const workflow.Workflow, g: *const Graph, problem: *workflow.Problem) !void {
    for (wf.shared) |s| {
        const sp = s.path_abs orelse continue;
        for (wf.rules, 0..) |r, u| {
            const joins = for (r.shared) |name| {
                if (std.mem.eql(u8, name, s.name)) break true;
            } else false;
            if (!joins) continue;
            for (below(g.outputs, sp)) |o| if (o.rule == u) {
                problem.current_line = r.line;
                defer problem.current_line = 0;
                const out = std.mem.trimStart(u8, o.shown()[wf.root.len..], "/");
                if (s.isService()) return problem.set(gpa, "rule {s} joins service '{s}' and writes {s}, which the service loads; the service would start before the file exists", .{ r.name, s.name, out });
                return problem.set(gpa, "rule {s} uses shared input '{s}' and writes {s} in it; the input would be mapped before the file exists", .{ r.name, s.name, out });
            };
        }
    }
}

fn lessIndex(_: void, x: usize, y: usize) std.math.Order {
    return std.math.order(x, y);
}

pub fn select(gpa: Allocator, wf: *const workflow.Workflow, g: *const Graph, targets: []const []const u8, unknown: *?[]const u8) ![]bool {
    const mask = try gpa.alloc(bool, wf.rules.len);
    if (targets.len == 0) {
        @memset(mask, true);
        return mask;
    }
    @memset(mask, false);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(gpa);
    for (targets) |t| {
        const i = wf.findRule(t) orelse {
            unknown.* = t;
            gpa.free(mask);
            return error.UnknownTarget;
        };
        try stack.append(gpa, i);
    }
    while (stack.pop()) |i| {
        if (mask[i]) continue;
        mask[i] = true;
        try stack.appendSlice(gpa, g.parents[i]);
    }
    return mask;
}

// --- Views ---

pub const Layer = enum { rules, files, resources, all };
pub const ViewFormat = enum { dot, json, text };

pub const Focus = struct {
    rule: []const u8,
    up: ?u32 = null,
    down: ?u32 = null,

    pub const all = std.math.maxInt(u32);

    pub fn parse(text: []const u8, wf: ?*const workflow.Workflow) ?Focus {
        var first: ?Focus = null;
        for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true } }) |use| {
            const f = reading(text, use[0], use[1]) orelse continue;
            if (wf) |w| if (w.findRule(f.rule) != null) return f;
            if (first == null) first = f;
        }
        return first;
    }

    fn reading(text: []const u8, prefix: bool, suffix: bool) ?Focus {
        var f: Focus = .{ .rule = text };
        var rest = text;
        if (prefix) {
            const i = std.mem.indexOfScalar(u8, rest, '+') orelse return null;
            if (!allDigits(rest[0..i])) return null;
            f.up = if (i == 0) all else std.fmt.parseInt(u32, rest[0..i], 10) catch return null;
            rest = rest[i + 1 ..];
        }
        if (suffix) {
            const i = std.mem.lastIndexOfScalar(u8, rest, '+') orelse return null;
            if (!allDigits(rest[i + 1 ..])) return null;
            f.down = if (i + 1 == rest.len) all else std.fmt.parseInt(u32, rest[i + 1 ..], 10) catch return null;
            rest = rest[0..i];
        }
        if (rest.len == 0 or std.mem.indexOfScalar(u8, rest, '+') != null) return null;
        f.rule = rest;
        return f;
    }

    fn allDigits(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
};

pub const ViewOptions = struct {
    layer: Layer = .rules,
    by_step: bool = false,
    focus: ?Focus = null,
    why: ?[2][]const u8 = null,
    users: ?[]const u8 = null,
};

pub const NodeKind = enum { rule, step, file, shared, group };
pub const EdgeKind = enum { input, produces, consumes, within, maps, joins, loads, takes };

pub const Node = struct {
    id: []const u8,
    kind: NodeKind,
    label: []const u8,
    step: ?[]const u8 = null,
    sample: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    rules: ?usize = null,
    threads: ?u32 = null,
    memory_mib: ?u64 = null,
    shared: ?[]const u8 = null,
    path: ?[]const u8 = null,
    max: ?u32 = null,
};

pub const Edge = struct {
    source: []const u8,
    target: []const u8,
    kind: EdgeKind,
    units: ?u32 = null,
    file: ?[]const u8 = null,
};

pub const View = struct {
    nodes: []const Node,
    edges: []const Edge,
};

pub const ViewError = error{ UnknownRule, UnknownShared, NoPath, NotSelected, OutOfMemory };

fn chosen(a: Allocator, wf: *const workflow.Workflow, g: *const Graph, mask: []const bool, opts: ViewOptions) ![]bool {
    const sel = try a.dupe(bool, mask);
    if (opts.focus) |f| {
        const start = wf.findRule(f.rule) orelse return error.UnknownRule;
        const keep = try a.alloc(bool, wf.rules.len);
        @memset(keep, false);
        keep[start] = true;
        if (f.up) |d| try reach(a, g.parents, start, d, keep);
        if (f.down) |d| try reach(a, g.children, start, d, keep);
        for (sel, keep) |*s, k| s.* = s.* and k;
    }
    if (opts.users) |name| {
        const si = wf.sharedIndex(name) orelse return error.UnknownShared;
        for (sel, wf.rules, 0..) |*s, r, i| s.* = s.* and (usesShared(r, name) or wf.writesShared(i, si));
    }
    if (opts.why) |pair| {
        const path = try whyPath(a, wf, g, mask, pair[0], pair[1]);
        @memset(sel, false);
        for (path) |i| sel[i] = true;
    }
    return sel;
}

fn reach(a: Allocator, next: []const []const usize, start: usize, depth: u32, keep: []bool) !void {
    var level: std.ArrayList(usize) = .empty;
    try level.append(a, start);
    var d: u32 = 0;
    while (d < depth and level.items.len > 0) : (d += 1) {
        var following: std.ArrayList(usize) = .empty;
        for (level.items) |i| for (next[i]) |j| if (!keep[j]) {
            keep[j] = true;
            try following.append(a, j);
        };
        level = following;
    }
}

fn usesShared(r: workflow.Rule, name: []const u8) bool {
    for (r.shared) |s| if (eql(u8, s, name)) return true;
    return false;
}

pub fn whyPath(a: Allocator, wf: *const workflow.Workflow, g: *const Graph, mask: []const bool, from: []const u8, to: []const u8) ![]const usize {
    const s = wf.findRule(from) orelse return error.UnknownRule;
    const t = wf.findRule(to) orelse return error.UnknownRule;
    if (!mask[s] or !mask[t]) return error.NotSelected;
    const prev = try a.alloc(?usize, wf.rules.len);
    @memset(prev, null);
    var queue: std.ArrayList(usize) = .empty;
    try queue.append(a, s);
    var head: usize = 0;
    var found = s == t;
    while (head < queue.items.len and !found) : (head += 1) {
        const i = queue.items[head];
        for (g.children[i]) |c| if (mask[c] and prev[c] == null and c != s) {
            prev[c] = i;
            if (c == t) {
                found = true;
                break;
            }
            try queue.append(a, c);
        };
    }
    if (!found) return error.NoPath;
    var path: std.ArrayList(usize) = .empty;
    var i = t;
    try path.append(a, i);
    while (i != s) {
        i = prev[i].?;
        try path.append(a, i);
    }
    std.mem.reverse(usize, path.items);
    return path.items;
}

fn linkFile(wf: *const workflow.Workflow, g: *const Graph, p: usize, c: usize) ?[]const u8 {
    const r = wf.rules[c];
    for (r.input_abs, r.input) |in, written| {
        if (g.producer.get(in)) |pi| if (pi == p) return written;
        if (wf.rules[p].writesIn(in)) return written;
    }
    return null;
}

pub fn buildView(a: Allocator, wf: *const workflow.Workflow, g: *const Graph, mask: []const bool, opts: ViewOptions) !View {
    const sel = try chosen(a, wf, g, mask, opts);
    var nodes: std.ArrayList(Node) = .empty;
    var edges: std.ArrayList(Edge) = .empty;
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    var edge_ids: std.StringHashMapUnmanaged(void) = .empty;
    const layer = if (opts.users != null and opts.layer == .rules) Layer.resources else opts.layer;
    const files = layer == .files or layer == .all;
    const resources = layer == .resources or layer == .all;

    const unit = try a.alloc([]const u8, wf.rules.len);
    for (g.order) |i| {
        if (!sel[i]) continue;
        const r = wf.rules[i];
        if (opts.by_step) {
            unit[i] = try std.fmt.allocPrint(a, "step:{s}", .{r.labels.step});
            if (ids.get(unit[i])) |k| {
                const n = &nodes.items[k];
                n.rules.? += 1;
                n.threads = @max(n.threads.?, r.threads);
                n.memory_mib = @max(n.memory_mib.?, r.memory_mib);
                continue;
            }
            try ids.put(a, unit[i], nodes.items.len);
            try nodes.append(a, .{ .id = unit[i], .kind = .step, .label = r.labels.step, .step = r.labels.step, .tool = r.labels.tool, .rules = 1, .threads = r.threads, .memory_mib = r.memory_mib });
        } else {
            unit[i] = try std.fmt.allocPrint(a, "rule:{s}", .{r.name});
            try ids.put(a, unit[i], nodes.items.len);
            try nodes.append(a, .{
                .id = unit[i],
                .kind = .rule,
                .label = r.name,
                .step = r.labels.step,
                .sample = r.labels.sample,
                .tool = r.labels.tool,
                .threads = r.threads,
                .memory_mib = r.memory_mib,
            });
        }
    }

    const Add = struct {
        fn edge(al: Allocator, list: *std.ArrayList(Edge), seen: *std.StringHashMapUnmanaged(void), e: Edge) !void {
            const key = try std.fmt.allocPrint(al, "{s}\x00{s}\x00{s}", .{ e.source, e.target, @tagName(e.kind) });
            if (seen.contains(key)) return;
            try seen.put(al, key, {});
            try list.append(al, e);
        }
        fn file(al: Allocator, list: *std.ArrayList(Node), index: *std.StringHashMapUnmanaged(usize), path: []const u8) ![]const u8 {
            const id = try std.fmt.allocPrint(al, "file:{s}", .{path});
            if (index.contains(id)) return id;
            try index.put(al, id, list.items.len);
            try list.append(al, .{ .id = id, .kind = .file, .label = path, .path = path });
            return id;
        }
    };

    for (g.order) |i| {
        if (!sel[i]) continue;
        const r = wf.rules[i];
        if (files) {
            for (r.output_abs) |o| {
                const f = try Add.file(a, &nodes, &ids, workflow.keyPath(wf.root, o));
                try Add.edge(a, &edges, &edge_ids, .{ .source = unit[i], .target = f, .kind = .produces });
            }
            for (r.input_abs) |in| {
                const f = try Add.file(a, &nodes, &ids, workflow.keyPath(wf.root, in));
                try Add.edge(a, &edges, &edge_ids, .{ .source = f, .target = unit[i], .kind = .consumes });
                for (below(g.outputs, in)) |o| if (sel[o.rule]) {
                    const inner = try Add.file(a, &nodes, &ids, workflow.keyPath(wf.root, o.shown()));
                    try Add.edge(a, &edges, &edge_ids, .{ .source = unit[o.rule], .target = inner, .kind = .produces });
                    if (!eql(u8, inner, f)) try Add.edge(a, &edges, &edge_ids, .{ .source = inner, .target = f, .kind = .within });
                };
            }
        } else for (g.parents[i]) |p| {
            if (!sel[p] or eql(u8, unit[p], unit[i])) continue;
            try Add.edge(a, &edges, &edge_ids, .{ .source = unit[p], .target = unit[i], .kind = .input, .file = if (opts.by_step) null else linkFile(wf, g, p, i) });
        }
        if (!resources) continue;
        for (r.shared) |name| {
            const si = wf.sharedIndex(name) orelse continue;
            const s = wf.shared[si];
            const id = try std.fmt.allocPrint(a, "shared:{s}", .{name});
            if (!ids.contains(id)) {
                try ids.put(a, id, nodes.items.len);
                try nodes.append(a, .{
                    .id = id,
                    .kind = .shared,
                    .label = name,
                    .shared = if (s.isService()) "service" else "mapped",
                    .path = if (s.path_abs) |p| workflow.keyPath(wf.root, p) else null,
                    .memory_mib = s.memory_mib,
                });
                for (g.order) |p| if (sel[p] and wf.writesShared(p, si))
                    try Add.edge(a, &edges, &edge_ids, .{ .source = unit[p], .target = id, .kind = .loads });
            }
            try Add.edge(a, &edges, &edge_ids, .{ .source = id, .target = unit[i], .kind = if (s.isService()) .joins else .maps });
        }
        for (r.groups) |gu| {
            const id = try std.fmt.allocPrint(a, "group:{s}", .{gu.name});
            if (!ids.contains(id)) {
                try ids.put(a, id, nodes.items.len);
                try nodes.append(a, .{ .id = id, .kind = .group, .label = gu.name, .max = wf.groupMax(gu.name) });
            }
            try Add.edge(a, &edges, &edge_ids, .{ .source = id, .target = unit[i], .kind = .takes, .units = gu.count });
        }
    }
    return .{ .nodes = nodes.items, .edges = edges.items };
}

pub fn writeJson(w: *std.Io.Writer, v: View) !void {
    const NodeData = struct { data: Node };
    const EdgeData = struct { data: struct { id: []const u8, source: []const u8, target: []const u8, kind: EdgeKind, units: ?u32, file: ?[]const u8 } };
    var buf: [256]u8 = undefined;
    try w.writeAll("{\"elements\":{\"nodes\":[");
    for (v.nodes, 0..) |n, k| {
        if (k > 0) try w.writeAll(",");
        try w.print("{f}", .{std.json.fmt(NodeData{ .data = n }, .{ .emit_null_optional_fields = false })});
    }
    try w.writeAll("],\"edges\":[");
    for (v.edges, 0..) |e, k| {
        if (k > 0) try w.writeAll(",");
        const id = std.fmt.bufPrint(&buf, "e{d}", .{k}) catch unreachable;
        try w.print("{f}", .{std.json.fmt(EdgeData{ .data = .{ .id = id, .source = e.source, .target = e.target, .kind = e.kind, .units = e.units, .file = e.file } }, .{ .emit_null_optional_fields = false })});
    }
    try w.writeAll("]}}\n");
}

fn writeQuoted(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        if (c == '\n') {
            try w.writeAll("\\n");
            continue;
        }
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

pub fn writeDot(a: Allocator, w: *std.Io.Writer, name: []const u8, v: View) !void {
    try w.writeAll("digraph ");
    try writeQuoted(w, name);
    try w.writeAll(" {\n  rankdir=LR;\n  node [shape=box];\n");
    for (v.nodes) |n| {
        try w.writeAll("  ");
        try writeQuoted(w, n.id);
        var text: std.Io.Writer.Allocating = .init(a);
        try text.writer.writeAll(n.label);
        const shape: []const u8 = switch (n.kind) {
            .rule => "box",
            .step => blk: {
                try text.writer.print("\n", .{});
                try units.count(&text.writer, n.rules.?, "rule", "rules");
                break :blk "box3d";
            },
            .file => "note",
            .shared => blk: {
                try text.writer.print("\n{s}", .{n.shared.?});
                if (n.memory_mib) |m| {
                    try text.writer.writeAll(", ");
                    try units.size(&text.writer, @floatFromInt(m));
                }
                break :blk "cylinder";
            },
            .group => blk: {
                if (n.max) |m| try text.writer.print("\nmax {d}", .{m});
                break :blk "hexagon";
            },
        };
        try w.print(" [shape={s}, label=", .{shape});
        try writeQuoted(w, text.written());
        try w.writeAll("];\n");
    }
    for (v.edges) |e| {
        try w.writeAll("  ");
        try writeQuoted(w, e.source);
        try w.writeAll(" -> ");
        try writeQuoted(w, e.target);
        const style: []const u8 = switch (e.kind) {
            .input, .produces, .consumes => "",
            .within => " [style=dotted, arrowhead=none]",
            .maps => " [style=dashed, label=\"maps\"]",
            .joins => " [style=\"dashed,bold\", label=\"joins\"]",
            .loads => " [style=dotted, label=\"loads\"]",
            .takes => "",
        };
        if (e.kind == .takes) {
            try w.print(" [style=dotted, color=gray40, label=\"{d}\"]", .{e.units orelse 1});
        } else try w.writeAll(style);
        try w.writeAll(";\n");
    }
    try w.writeAll("}\n");
}

pub fn writeText(a: Allocator, w: *std.Io.Writer, v: View) !void {
    const Lists = struct {
        fn of(al: Allocator, edges: []const Edge, id: []const u8, kind: ?EdgeKind, incoming: bool) ![]const Edge {
            var out: std.ArrayList(Edge) = .empty;
            for (edges) |e| {
                if (kind) |k| if (e.kind != k) continue;
                if (eql(u8, if (incoming) e.target else e.source, id)) try out.append(al, e);
            }
            return out.items;
        }
    };
    for (v.nodes) |n| {
        if (n.kind != .rule and n.kind != .step) continue;
        try w.print("{s}", .{n.label});
        if (n.kind == .step) {
            try w.writeAll(" (");
            try units.count(w, n.rules.?, "rule", "rules");
            try w.writeAll(")");
        }
        try w.print("  {d} {s}, ", .{ n.threads.?, if (n.threads.? == 1) "thread" else "threads" });
        try units.size(w, @floatFromInt(n.memory_mib.?));
        try w.writeAll("\n");
        try writeNames(w, "after", v, try Lists.of(a, v.edges, n.id, .input, true), true);
        try writeNames(w, "before", v, try Lists.of(a, v.edges, n.id, .input, false), false);
        try writeNames(w, "reads", v, try Lists.of(a, v.edges, n.id, .consumes, true), true);
        try writeNames(w, "writes", v, try Lists.of(a, v.edges, n.id, .produces, false), false);
        for (try Lists.of(a, v.edges, n.id, null, true)) |e| switch (e.kind) {
            .maps, .joins => try w.print("  {s} shared {s}\n", .{ @tagName(e.kind), labelOf(v, e.source) }),
            .takes => try w.print("  takes {d} of group {s}\n", .{ e.units orelse 1, labelOf(v, e.source) }),
            else => {},
        };
    }
    for (v.nodes) |n| {
        if (n.kind != .shared) continue;
        try w.print("shared {s}  {s}", .{ n.label, n.shared.? });
        if (n.memory_mib) |m| {
            try w.writeAll(", ");
            try units.size(w, @floatFromInt(m));
            try w.writeAll(" held once");
        }
        if (n.path) |p| try w.print(", {s}", .{p});
        try w.writeAll("\n");
        try writeNames(w, "loaded from", v, try Lists.of(a, v.edges, n.id, .loads, true), true);
        var users: std.ArrayList(Edge) = .empty;
        for (v.edges) |e| if ((e.kind == .maps or e.kind == .joins) and eql(u8, e.source, n.id)) try users.append(a, e);
        try writeNames(w, "used by", v, users.items, false);
    }
    for (v.nodes) |n| {
        if (n.kind != .group) continue;
        try w.print("group {s}  max {d}\n", .{ n.label, n.max orelse 0 });
        var takers: std.ArrayList(Edge) = .empty;
        for (v.edges) |e| if (e.kind == .takes and eql(u8, e.source, n.id)) try takers.append(a, e);
        try writeNames(w, "taken by", v, takers.items, false);
    }
}

fn labelOf(v: View, id: []const u8) []const u8 {
    for (v.nodes) |n| if (eql(u8, n.id, id)) return n.label;
    return id;
}

fn writeNames(w: *std.Io.Writer, title: []const u8, v: View, edges: []const Edge, incoming: bool) !void {
    if (edges.len == 0) return;
    try w.print("  {s} ", .{title});
    for (edges, 0..) |e, k| {
        if (k > 0) try w.writeAll(", ");
        try w.writeAll(labelOf(v, if (incoming) e.source else e.target));
        if (e.file) |f| try w.print(" ({s})", .{f});
    }
    if (edges.len > 3) try w.print("  ({d})", .{edges.len});
    try w.writeAll("\n");
}

pub fn writeWhy(w: *std.Io.Writer, wf: *const workflow.Workflow, g: *const Graph, path: []const usize) !void {
    for (path, 0..) |i, k| {
        if (k == 0) {
            try w.print("{s}\n", .{wf.rules[i].name});
            continue;
        }
        try w.print("  -> {s}", .{wf.rules[i].name});
        if (linkFile(wf, g, path[k - 1], i)) |f| try w.print("  (reads {s})", .{f});
        try w.writeAll("\n");
    }
}
