//! Which rule a word of the command line means: a rule's name, its
//! STEP/SAMPLE, or a path the rule writes, which is an output, its log, its
//! benchmark or a diagnostic. A name wins over a path. A relative path is
//! tried from the current directory, then from the working directory, as the
//! workflow spells it.
const std = @import("std");
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const naming = @import("names.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub fn rule(a: Allocator, wf: *const workflow.Workflow, here: []const u8, word: []const u8) !?usize {
    if (wf.findRule(word)) |i| return i;
    for (try paths(a, wf.root, here, word)) |p| if (writer(wf, p)) |i| return i;
    return null;
}

pub fn unknown(a: Allocator, wf: *const workflow.Workflow, here: []const u8, word: []const u8) ![]const u8 {
    const n = try naming.Names.init(a, wf.rules);
    const places = try paths(a, wf.root, here, word);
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
    if (try closest(a, wf, word)) |hint| return std.fmt.allocPrint(a, "unknown rule '{s}'; did you mean '{s}'?", .{ word, hint });
    for (places) |p| {
        const folder = std.fs.path.dirname(p) orelse continue;
        if (eql(u8, folder, wf.root)) continue;
        for (wf.rules, 0..) |r, i| for (r.output_abs) |o| if (eql(u8, std.fs.path.dirname(o) orelse continue, folder))
            return std.fmt.allocPrint(a, "no rule declares {s}; {s} writes other files in that folder", .{ word, n.word[i] });
    }
    for (places) |p| if (sys.exists(a, p)) return std.fmt.allocPrint(a, "no rule writes {s}", .{word});
    return std.fmt.allocPrint(a, "unknown rule '{s}'", .{word});
}

pub fn closest(a: Allocator, wf: *const workflow.Workflow, word: []const u8) !?[]const u8 {
    const n = try naming.Names.init(a, wf.rules);
    const hint = workflow.closest(try std.mem.concat(a, []const u8, &.{ n.rule, n.word }), word) orelse return null;
    return if (workflow.editDistance(hint, word) <= @max(2, word.len / 3)) hint else null;
}

fn writer(wf: *const workflow.Workflow, path: []const u8) ?usize {
    for (wf.rules, 0..) |r, i| {
        for ([_][]const []const u8{ r.output_abs, r.diagnostics_abs }) |list| for (list) |p| if (eql(u8, p, path)) return i;
        for ([_]?[]const u8{ r.log_abs, r.benchmark_abs }) |p| if (p) |x| if (eql(u8, x, path)) return i;
    }
    return null;
}

fn paths(a: Allocator, root: []const u8, here: []const u8, word: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (word.len == 0) return &.{};
    for ([_][]const u8{ here, root }) |base| {
        const p = try std.fs.path.resolve(a, &.{ base, word });
        try add(a, &out, p);
        const folder = (sys.realpath(a, std.fs.path.dirname(p) orelse continue) catch continue) orelse continue;
        try add(a, &out, try std.fs.path.join(a, &.{ folder, std.fs.path.basename(p) }));
    }
    return out.items;
}

fn add(a: Allocator, list: *std.ArrayList([]const u8), path: []const u8) !void {
    for (list.items) |p| if (eql(u8, p, path)) return;
    try list.append(a, path);
}
