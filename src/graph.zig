//! The rule graph: a rule depends on the rules that produce its inputs. A
//! directory input depends on every rule that writes inside it, be it an
//! output, a log, a benchmark or its working files.
const std = @import("std");
const workflow = @import("workflow.zig");
const Allocator = std.mem.Allocator;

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
