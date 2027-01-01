//! How text output names rules, paths and commands, and how a word of the
//! command line names a rule.
//!
//! A rule whose labels carry a sample is shown by its step and sample: as two
//! columns in lines and tables, and as the one word STEP/SAMPLE elsewhere. Every
//! other rule is shown by its name, and so are rules that share a step and
//! sample. Commands accept the same word, a rule's name, and where they ask for
//! it a file the rule writes; a name wins over a path, and the current directory
//! over the working directory.
//!
//! The commands kanit suggests work as typed from where the reader stands. `run`
//! looks in the workflow file's directory unless `-d` names another; `logs`,
//! `watch`, `report` and `clean` look in the current one.
const std = @import("std");
const workflow = @import("workflow.zig");
const sys = @import("sys.zig");
const units = @import("units.zig");
const fields = @import("fields.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Step = struct {
    name: []const u8,
    tool: ?[]const u8 = null,
};

pub const Widths = struct {
    step: usize,
    sample: usize,
    tool: usize = 0,

    pub fn capped(w: Widths) Widths {
        return .{ .step = @min(w.step, step_max), .sample = @min(w.sample, sample_max), .tool = @min(w.tool, tool_max) };
    }
};

pub const step_max = 24;
pub const sample_max = 20;
pub const tool_max = 16;

pub const Names = struct {
    rule: []const []const u8,
    step: []const []const u8,
    sample: []const []const u8,
    word: []const []const u8,
    tool: []const []const u8,
    step_of: []const u32,
    sample_of: []const ?u32,
    steps: []const Step,
    samples: []const []const u8,
    by_word: std.StringHashMapUnmanaged(u32),
    max_request_mib: u64 = 0,

    pub fn init(a: Allocator, rules: anytype) !Names {
        const n = rules.len;
        var count: std.StringHashMapUnmanaged(u32) = .empty;
        const pair = try a.alloc(?[]const u8, n);
        for (rules, pair) |r, *p| {
            p.* = null;
            const sample = r.labels.sample orelse continue;
            p.* = try std.fmt.allocPrint(a, "{s}/{s}", .{ r.labels.step, sample });
            const gop = try count.getOrPut(a, p.*.?);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        const rule = try a.alloc([]const u8, n);
        const step = try a.alloc([]const u8, n);
        const sample = try a.alloc([]const u8, n);
        const word = try a.alloc([]const u8, n);
        const tool = try a.alloc([]const u8, n);
        const step_of = try a.alloc(u32, n);
        const sample_of = try a.alloc(?u32, n);
        var steps: std.ArrayList(Step) = .empty;
        var samples: std.ArrayList([]const u8) = .empty;
        var step_index: std.StringHashMapUnmanaged(u32) = .empty;
        var sample_index: std.StringHashMapUnmanaged(u32) = .empty;
        var by_word: std.StringHashMapUnmanaged(u32) = .empty;
        try by_word.ensureTotalCapacity(a, @intCast(2 * n));
        for (rules, 0..) |r, i| {
            rule[i] = try a.dupe(u8, r.name);
            by_word.putAssumeCapacity(rule[i], @intCast(i));
            step[i] = rule[i];
            sample[i] = "";
            word[i] = rule[i];
            tool[i] = if (r.labels.tool) |t| try a.dupe(u8, t) else "";
            if (pair[i]) |p| if (count.get(p).? == 1) {
                word[i] = p;
                step[i] = p[0..r.labels.step.len];
                sample[i] = p[r.labels.step.len + 1 ..];
                by_word.putAssumeCapacity(p, @intCast(i));
            };
            const sg = try step_index.getOrPut(a, r.labels.step);
            if (!sg.found_existing) {
                sg.key_ptr.* = try a.dupe(u8, r.labels.step);
                sg.value_ptr.* = @intCast(steps.items.len);
                try steps.append(a, .{ .name = sg.key_ptr.* });
            }
            step_of[i] = sg.value_ptr.*;
            const s = &steps.items[sg.value_ptr.*];
            if (s.tool == null) if (r.labels.tool) |t| {
                s.tool = try a.dupe(u8, t);
            };
            sample_of[i] = null;
            if (r.labels.sample) |name| {
                const mg = try sample_index.getOrPut(a, name);
                if (!mg.found_existing) {
                    mg.key_ptr.* = try a.dupe(u8, name);
                    mg.value_ptr.* = @intCast(samples.items.len);
                    try samples.append(a, mg.key_ptr.*);
                }
                sample_of[i] = mg.value_ptr.*;
            }
        }
        var largest: u64 = 0;
        if (comptime @hasField(std.meta.Elem(@TypeOf(rules)), "memory_mib")) for (rules) |r| {
            largest = @max(largest, r.memory_mib);
        };
        return .{
            .max_request_mib = largest,
            .rule = rule,
            .step = step,
            .sample = sample,
            .word = word,
            .tool = tool,
            .step_of = step_of,
            .sample_of = sample_of,
            .steps = steps.items,
            .samples = samples.items,
            .by_word = by_word,
        };
    }

    pub fn find(self: *const Names, token: []const u8) ?usize {
        const i = self.by_word.get(token) orelse return null;
        return i;
    }

    pub fn widths(self: *const Names, mask: ?[]const bool) Widths {
        var w: Widths = .{ .step = 0, .sample = 0 };
        for (self.step, self.sample, self.tool, 0..) |st, sm, tl, i| {
            if (mask) |m| if (!m[i]) continue;
            w.step = @max(w.step, units.columns(st));
            w.sample = @max(w.sample, units.columns(sm));
            w.tool = @max(w.tool, units.columns(tl));
        }
        return w;
    }
};

pub fn ofLaunch(gpa: Allocator, a: Allocator, launch_dir: []const u8) ?Names {
    var wf = workflowOf(gpa, a, launch_dir) orelse return null;
    defer wf.deinit();
    return Names.init(a, wf.rules) catch null;
}

pub fn workflowOf(gpa: Allocator, a: Allocator, launch_dir: []const u8) ?workflow.Workflow {
    const info = sys.readFile(gpa, std.fs.path.join(a, &.{ launch_dir, "launch.json" }) catch return null) catch return null;
    defer gpa.free(info);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, info, .{ .allocate = .alloc_always }) catch return null;
    const workdir = fields.str(v, "workdir") orelse return null;
    var problem: workflow.Problem = .{};
    defer if (problem.message.len > 0) gpa.free(problem.message);
    return workflow.loadRecorded(gpa, std.fs.path.join(a, &.{ launch_dir, "workflow" }) catch return null, workdir, &problem) catch null;
}

pub fn resolve(gpa: Allocator, a: Allocator, launch_dir: ?[]const u8, token: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, token, '/') == null) return token;
    const dir = launch_dir orelse return null;
    const n = ofLaunch(gpa, a, dir) orelse return null;
    return n.rule[n.find(token) orelse return null];
}

// --- Rules named on the command line ---

pub fn findRule(a: Allocator, wf: *const workflow.Workflow, here: []const u8, word: []const u8) !?usize {
    if (wf.findRule(word)) |i| return i;
    for (try placesOf(a, wf.root, here, word)) |p| if (writerOf(wf, p)) |i| return i;
    return null;
}

pub fn unknownRule(a: Allocator, wf: *const workflow.Workflow, here: []const u8, word: []const u8) ![]const u8 {
    const n = try Names.init(a, wf.rules);
    const places = try placesOf(a, wf.root, here, word);
    for (places) |p| {
        var first: ?usize = null;
        var more: usize = 0;
        for (wf.rules, 0..) |r, i| for (r.input_abs) |in| if (eql(u8, in, p)) {
            if (first == null) first = i else more += 1;
            break;
        };
        const i = first orelse continue;
        const others = if (more > 0) try std.fmt.allocPrint(a, " and {d} more", .{more}) else "";
        return std.fmt.allocPrint(a, "no rule writes {s}; it is an input of {s}{s}", .{ word, n.word[i], others });
    }
    if (try closestRule(a, wf, word)) |hint| return std.fmt.allocPrint(a, "unknown rule '{s}'; did you mean '{s}'?", .{ word, hint });
    for (places) |p| {
        const folder = std.fs.path.dirname(p) orelse continue;
        if (eql(u8, folder, wf.root)) continue;
        for (wf.rules, 0..) |r, i| for (r.output_abs) |o| if (eql(u8, std.fs.path.dirname(o) orelse continue, folder))
            return std.fmt.allocPrint(a, "no rule declares {s}; {s} writes other files in that folder", .{ word, n.word[i] });
    }
    for (places) |p| if (sys.exists(a, p)) return std.fmt.allocPrint(a, "no rule writes {s}", .{word});
    return std.fmt.allocPrint(a, "unknown rule '{s}'", .{word});
}

pub fn closestRule(a: Allocator, wf: *const workflow.Workflow, word: []const u8) !?[]const u8 {
    const n = try Names.init(a, wf.rules);
    const hint = workflow.closest(try std.mem.concat(a, []const u8, &.{ n.rule, n.word }), word) orelse return null;
    return if (workflow.editDistance(hint, word) <= @max(2, word.len / 3)) hint else null;
}

fn writerOf(wf: *const workflow.Workflow, path: []const u8) ?usize {
    for (wf.rules, 0..) |r, i| {
        for ([_][]const []const u8{ r.output_abs, r.diagnostics_abs }) |list| for (list) |p| if (eql(u8, p, path)) return i;
        for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |x| if (eql(u8, x, path)) return i;
    }
    return null;
}

fn placesOf(a: Allocator, root: []const u8, here: []const u8, word: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (word.len == 0) return &.{};
    for ([_][]const u8{ here, root }) |base| {
        const p = try std.fs.path.resolve(a, &.{ base, word });
        try addPlace(a, &out, p);
        const folder = (sys.realpath(a, std.fs.path.dirname(p) orelse continue) catch continue) orelse continue;
        try addPlace(a, &out, try std.fs.path.join(a, &.{ folder, std.fs.path.basename(p) }));
    }
    return out.items;
}

fn addPlace(a: Allocator, list: *std.ArrayList([]const u8), path: []const u8) !void {
    for (list.items) |p| if (eql(u8, p, path)) return;
    try list.append(a, path);
}

pub const default_workflow = "workflow.toml";

// --- Suggested commands ---

pub fn shownPath(a: Allocator, path: []const u8) []const u8 {
    return shownFrom(sys.cwd(a) catch return path, path);
}

pub fn shownFrom(here: []const u8, path: []const u8) []const u8 {
    const below = here.len > 1 and path.len > here.len + 1 and std.mem.startsWith(u8, path, here) and path[here.len] == '/';
    return if (below) path[here.len + 1 ..] else path;
}

pub fn shellWord(a: Allocator, out: *std.ArrayList(u8), v: []const u8) Allocator.Error!void {
    const plain = v.len > 0 and for (v) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-./:=@%+,", c) != null)) break false;
    } else true;
    if (plain) return out.appendSlice(a, v);
    try out.append(a, '\'');
    for (v) |c| if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    try out.append(a, '\'');
}

pub fn quoted(a: Allocator, v: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try shellWord(a, &out, v);
    return out.items;
}

pub fn quotedPath(a: Allocator, here: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, here, path)) return ".";
    const shown = shownFrom(here, path);
    return quoted(a, if (std.mem.startsWith(u8, shown, "-")) try std.fmt.allocPrint(a, "./{s}", .{shown}) else shown);
}

pub fn dirOption(a: Allocator, here: []const u8, root: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, here, root)) return "";
    return std.fmt.allocPrint(a, " -d {s}", .{try quotedPath(a, here, root)});
}

pub fn fileArgument(a: Allocator, here: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, shownFrom(here, path), default_workflow)) return "";
    return std.fmt.allocPrint(a, " {s}", .{try quotedPath(a, here, path)});
}

pub fn runArguments(a: Allocator, here: []const u8, root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const file = try fileArgument(a, here, path);
    const beside = std.fs.path.dirname(path) orelse "/";
    const real = (sys.realpath(a, beside) catch null) orelse beside;
    if (std.mem.eql(u8, real, root)) return file;
    return std.fmt.allocPrint(a, "{s} -d {s}", .{ file, try quotedPath(a, here, root) });
}
