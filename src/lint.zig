//! What `validate` notes beyond what makes a workflow invalid: declarations
//! nothing uses, labels that leave a rule out of the per-sample views, commands
//! that read variables kanit does not set or name files their rules do not
//! declare, and, with `--inputs`, inputs that exist nowhere and that no rule
//! writes.
//!
//! A declared path is also noted where a command holds it bare although the
//! shell would split it or act on it. The scan follows quotes and `$( )`, and
//! passes over comments and here-documents.
const std = @import("std");
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const units = @import("units.zig");
const graph = @import("graph.zig");
const commands = @import("commands.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub fn notes(a: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, mask: []const bool) !void {
    for (wf.shared) |s| {
        var used = false;
        for (wf.rules, 0..) |r, i| if (mask[i]) for (r.shared) |n| {
            used = used or eql(u8, n, s.name);
        };
        if (!used) try w.print("note: shared input {s} is used by no selected rule\n", .{s.name});
    }
    for (wf.groups) |g| {
        var used = false;
        for (wf.rules, 0..) |r, i| if (mask[i]) for (r.groups) |gu| {
            used = used or eql(u8, gu.name, g.name);
        };
        if (!used) try w.print("note: resource group {s} is used by no selected rule\n", .{g.name});
    }
    var with: std.StringArrayHashMapUnmanaged(struct { some: usize = 0, missing: ?[]const u8 = null }) = .empty;
    for (wf.rules, 0..) |r, i| {
        if (!mask[i]) continue;
        const gop = try with.getOrPut(a, r.labels.step);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (r.labels.sample) |_| gop.value_ptr.some += 1 else if (gop.value_ptr.missing == null) {
            gop.value_ptr.missing = r.name;
        }
    }
    for (with.keys(), with.values()) |step, v| if (v.some > 0) if (v.missing) |name|
        try w.print("note: rule {s} has no sample, though other rules of step {s} do; it is left out of the per-sample views\n", .{ name, step });
    try earlierNames(a, w, wf, mask);
}

const steps_max = 10;

const Group = struct {
    rules: usize = 0,
    rule: []const u8 = "",
    path: []const u8 = "",
    writer: []const u8 = "",
    paths: std.StringHashMapUnmanaged(void) = .empty,
};

const Groups = struct {
    a: Allocator,
    map: std.StringArrayHashMapUnmanaged(Group) = .empty,
    last: ?usize = null,

    fn add(self: *Groups, wf: *const workflow.Workflow, i: usize, path: []const u8, writer: ?usize) !void {
        const gop = try self.map.getOrPut(self.a, wf.rules[i].labels.step);
        if (!gop.found_existing)
            gop.value_ptr.* = .{
                .rule = wf.rules[i].name,
                .path = workflow.keyPath(wf.root, path),
                .writer = if (writer) |p| wf.rules[p].name else "",
            };
        if (self.last != i) gop.value_ptr.rules += 1;
        self.last = i;
        try gop.value_ptr.paths.put(self.a, path, {});
    }
};

pub fn undeclared(gpa: Allocator, a: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, g: *const graph.Graph, mask: []const bool) !void {
    var files: Groups = .{ .a = a };
    var outputs: Groups = .{ .a = a };
    for (wf.rules, 0..) |_, i| if (mask[i]) for (try commands.undeclared(gpa, a, wf, g, i)) |p| {
        if (p.producer) |q| {
            if (!try commands.ordered(a, g, q, i)) try outputs.add(wf, i, p.path, q);
        } else try files.add(wf, i, p.path, null);
    };
    for (files.map.keys(), files.map.values(), 0..) |step, v, k| {
        if (k == steps_max) {
            try w.print(
                "note: {d} more {s} undeclared paths too; kanit explain RULE lists them\n",
                .{ files.map.count() - k, units.plural(files.map.count() - k, "step names", "steps name") },
            );
            break;
        }
        try opening(w, step, v);
        if (v.paths.count() == 1)
            try w.print(
                " {s}, which {s} not declare, so a change there reruns nothing; add it to input\n",
                .{ v.path, units.plural(v.rules, "it does", "they do") },
            )
        else
            try w.print(
                " {d} paths {s} not declare, such as {s}, so a change there reruns nothing; add them to input (kanit explain {s} lists them)\n",
                .{ v.paths.count(), units.plural(v.rules, "it does", "they do"), v.path, v.rule },
            );
    }
    for (outputs.map.keys(), outputs.map.values(), 0..) |step, v, k| {
        if (k == steps_max)
            return w.print("note: {d} more {s} undeclared outputs of other rules too\n", .{
                outputs.map.count() - k,
                units.plural(outputs.map.count() - k, "step names", "steps name"),
            });
        try opening(w, step, v);
        try w.print(
            " {s}, which rule {s} writes, without declaring it, so {s} can start before {s} ends; add it to input\n",
            .{ v.path, v.writer, v.rule, v.writer },
        );
    }
}

pub fn unquoted(a: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, mask: []const bool) !void {
    var found: Groups = .{ .a = a };
    for (wf.rules, 0..) |r, i| {
        if (!mask[i]) continue;
        for ([_][]const []const u8{ r.input, r.output }, [_][]const []const u8{ r.input_abs, r.output_abs }) |written, absolute|
            for (written, absolute) |p, whole| try lookFor(a, &found, wf, i, p, whole);
        for ([_]?[]const u8{ r.log, r.benchmark }, [_]?[]const u8{ r.log_abs, r.benchmark_abs }) |written, absolute|
            if (written) |p| try lookFor(a, &found, wf, i, p, absolute.?);
    }
    for (found.map.keys(), found.map.values(), 0..) |step, v, k| {
        if (k == steps_max)
            return w.print("note: {d} more {s} paths without quotes too\n", .{
                found.map.count() - k,
                units.plural(found.map.count() - k, "step names", "steps name"),
            });
        try opening(w, step, v);
        if (v.paths.count() == 1)
            try w.print(" {s} without quotes, and the shell does not read that as one word; quote it, in a template with {{name:q}}\n", .{v.path})
        else
            try w.print(
                " {d} paths without quotes, such as {s}, and the shell does not read that as one word; quote them, in a template with {{name:q}}\n",
                .{ v.paths.count(), v.path },
            );
    }
}

fn lookFor(a: Allocator, found: *Groups, wf: *const workflow.Workflow, i: usize, written: []const u8, absolute: []const u8) !void {
    if (!needsQuotes(written) and !needsQuotes(absolute)) return;
    for ([_][]const u8{ written, absolute }) |p| if (needsQuotes(p) and try isBare(a, wf.rules[i].shell, p)) return found.add(wf, i, absolute, null);
}

fn opening(w: *std.Io.Writer, step: []const u8, v: Group) !void {
    if (v.rules == 1)
        try w.print("note: the command of rule {s} names", .{v.rule})
    else
        try w.print("note: the commands of {d} rules of step {s} name", .{ v.rules, step });
}

const earlier_prefix = "WORKZ_";
const set_names = [_][]const u8{ "RULE", "ATTEMPT_DIR", "THREADS", "MEMORY_MIB", "SHARED", "SERVICE_STOP" };

pub fn earlierNames(a: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, mask: []const bool) !void {
    const serves = try a.alloc(bool, wf.shared.len);
    @memset(serves, false);
    for (wf.rules, 0..) |r, i| if (mask[i]) for (r.shared_index) |hi| {
        serves[hi] = true;
    };
    var readers: [set_names.len]Readers = @splat(.{});
    for (wf.rules, 0..) |r, i| if (mask[i]) try noteReads(a, &readers, "rule", r.name, r.shell);
    for (wf.shared, serves) |s, used| if (used) if (s.command) |c| try noteReads(a, &readers, "shared service", s.name, c);
    for (set_names, readers) |name, r| {
        const by = r.first orelse continue;
        try w.print("note: {s} ", .{by});
        if (r.more > 0) try w.print("and {d} more read", .{r.more}) else try w.writeAll("reads");
        try w.print(
            " {s}{s}, which kanit does not set; prepare the workflow again, or write KANIT_{s} in it and in its template\n",
            .{ earlier_prefix, name, name },
        );
    }
}

const Readers = struct { first: ?[]const u8 = null, more: usize = 0 };

fn noteReads(a: Allocator, readers: *[set_names.len]Readers, what: []const u8, who: []const u8, command: []const u8) !void {
    var found: [set_names.len]bool = @splat(false);
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, command, at, earlier_prefix[0])) |k| {
        at = k + 1;
        if (!std.mem.startsWith(u8, command[k..], earlier_prefix) or (k > 0 and wordChar(command[k - 1]))) continue;
        const rest = command[k + earlier_prefix.len ..];
        for (set_names, &found) |name, *f| {
            if (std.mem.startsWith(u8, rest, name) and (rest.len == name.len or !wordChar(rest[name.len]))) f.* = true;
        }
    }
    for (readers, found) |*r, f| {
        if (!f) continue;
        if (r.first == null) r.first = try std.fmt.allocPrint(a, "{s} {s}", .{ what, who }) else r.more += 1;
    }
}

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn missingInputs(gpa: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, g: *const graph.Graph, mask: []const bool) !usize {
    var n: usize = 0;
    for (wf.rules, 0..) |r, i| {
        if (!mask[i]) continue;
        for (r.input_abs, r.input) |in, written| {
            if (g.produces(in)) continue;
            const found = sys.stat(gpa, in) catch |err| {
                n += 1;
                try w.print("input of rule {s}: {s} cannot be read: {s}\n", .{ r.name, written, sys.errorText(err) });
                continue;
            };
            if (found != null) continue;
            n += 1;
            if (try sys.lstat(gpa, in) != null) {
                const target = sys.readlink(gpa, in) catch "";
                defer if (target.len > 0) gpa.free(target);
                try w.print("missing input of rule {s}: {s} (a symlink to {s}, which does not exist)\n", .{ r.name, written, target });
            } else try w.print("missing input of rule {s}: {s}\n", .{ r.name, written });
        }
    }
    if (n > 0)
        try w.print("{d} missing {s}: create {s}, or fix the {s}\n", .{
            n,
            units.plural(n, "input", "inputs"),
            units.plural(n, "it", "them"),
            units.plural(n, "path", "paths"),
        });
    return n;
}

// --- Quotes ---

const shell_signs = " \t\n&;|<>()$`'\"\\*?[]{}";

pub fn needsQuotes(path: []const u8) bool {
    return path.len > 0 and (path[0] == '~' or path[0] == '#' or std.mem.indexOfAny(u8, path, shell_signs) != null);
}

pub fn isBare(a: Allocator, command: []const u8, path: []const u8) !bool {
    var open: std.ArrayList(u8) = .empty;
    defer open.deinit(a);
    var body_end: ?[]const u8 = null;
    var i: usize = 0;
    while (i < command.len) {
        const quoted = open.items.len > 0 and open.items[open.items.len - 1] == '"';
        if (!quoted and pathAt(command, i, path)) return true;
        const rest = command[i..];
        switch (command[i]) {
            '\\' => i += 1,
            '\'' => if (!quoted) {
                i = std.mem.indexOfScalarPos(u8, command, i + 1, '\'') orelse return false;
            },
            '"' => if (quoted) {
                _ = open.pop();
            } else try open.append(a, '"'),
            '$' => if (std.mem.startsWith(u8, rest, "$(")) {
                try open.append(a, ')');
                i += 1;
            },
            '(' => if (!quoted) try open.append(a, ')'),
            ')' => if (!quoted) {
                _ = open.pop();
            },
            '#' => if (!quoted and (i == 0 or std.mem.indexOfScalar(u8, " \t\n;&|()", command[i - 1]) != null)) {
                i = std.mem.indexOfScalarPos(u8, command, i, '\n') orelse return false;
                continue;
            },
            '<' => if (!quoted and std.mem.startsWith(u8, rest, "<<")) {
                if (!std.mem.startsWith(u8, rest, "<<<")) body_end = bodyEnd(rest[2..]);
                i += std.mem.indexOfNone(u8, rest, "<").? - 1;
            },
            '\n' => if (body_end) |word| {
                body_end = null;
                if (afterBody(command, i + 1, word)) |next| {
                    i = next;
                    continue;
                }
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

fn pathAt(command: []const u8, i: usize, path: []const u8) bool {
    if (!std.mem.startsWith(u8, command[i..], path)) return false;
    const end = i + path.len;
    return (i == 0 or !inPath(command[i - 1])) and (end == command.len or (command[end] != '/' and !inPath(command[end])));
}

fn inPath(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn bodyEnd(after: []const u8) ?[]const u8 {
    const start = std.mem.indexOfNone(u8, after, "- \t'\"\\") orelse return null;
    const end = std.mem.indexOfAnyPos(u8, after, start, " \t\n'\";&|<>()") orelse after.len;
    return if (end > start) after[start..end] else null;
}

fn afterBody(command: []const u8, from: usize, word: []const u8) ?usize {
    var start = from;
    while (start < command.len) {
        const end = std.mem.indexOfScalarPos(u8, command, start, '\n') orelse command.len;
        if (std.mem.eql(u8, std.mem.trimStart(u8, command[start..end], "\t"), word)) return end;
        start = end + 1;
    }
    return null;
}
