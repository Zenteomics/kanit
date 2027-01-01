//! The summary of a launch, live or ended: its outcome and counts, a matrix
//! of samples by steps or a list of steps, the rules that failed with their
//! reasons, the rules those failures blocked, the slowest rules, where the
//! records are, and the commands to type next. `kanit run` prints it when a
//! launch ends and keeps it at the end of `launch.log`; `kanit status` prints
//! it for any launch. It reads the launch's records only: the event stream
//! (`tracker.zig`), the workflow snapshot for step and sample names and the
//! graph, and `summary.json` once the launch has ended. Labels sit in the
//! status-word column of the run log, so the summary lines up with it.
const std = @import("std");
const sys = @import("sys.zig");
const records = @import("records.zig");
const fields = @import("fields.zig");
const units = @import("units.zig");
const naming = @import("names.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const tracker = @import("tracker.zig");
const logging = @import("log.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Status = tracker.Status;
const str = fields.str;
const int = fields.int;
const get = fields.get;

const label_column = 10;
const word_width = logging.label_width;
const failures_max = 5;
const blocked_max = 8;
const steps_max = 20;
const matrix_rows_max = 50;

const Cell = enum(u8) { empty, waiting, running, done, reused, not_run, failed };

fn cellOf(s: Status) Cell {
    return switch (s) {
        .pending, .waiting => .waiting,
        .running, .cancelling, .retrying => .running,
        .completed => .done,
        .reused => .reused,
        .failed => .failed,
        .blocked, .cancelled => .not_run,
    };
}

fn worse(x: Cell, y: Cell) Cell {
    const rank = struct {
        fn of(c: Cell) u8 {
            return switch (c) {
                .empty => 0,
                .reused => 1,
                .done => 2,
                .waiting => 3,
                .running => 4,
                .not_run => 5,
                .failed => 6,
            };
        }
    }.of;
    return if (rank(y) > rank(x)) y else x;
}

const ToolVersion = struct { tool: []const u8, command: []const u8, container: ?[]const u8 };

const Snapshot = struct {
    names: naming.Names,
    parents: []const []const usize,
    tools: []const ToolVersion,
};

fn snapshot(gpa: Allocator, a: Allocator, launch_dir: []const u8, need_graph: bool) ?Snapshot {
    const info = sys.readFile(gpa, std.fs.path.join(a, &.{ launch_dir, "launch.json" }) catch return null) catch return null;
    defer gpa.free(info);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, info, .{ .allocate = .alloc_always }) catch return null;
    const workdir = str(v, "workdir") orelse return null;
    var problem: workflow.Problem = .{};
    defer if (problem.message.len > 0) gpa.free(problem.message);
    var wf = workflow.loadRecorded(gpa, std.fs.path.join(a, &.{ launch_dir, "workflow" }) catch return null, workdir, &problem) catch return null;
    defer wf.deinit();
    const n = naming.Names.init(a, wf.rules) catch return null;
    var parents: []const []const usize = &.{};
    if (need_graph) if (graph.build(gpa, &wf, &problem)) |g| {
        var gg = g;
        defer gg.deinit();
        const copy = a.alloc([]const usize, wf.rules.len) catch return null;
        for (copy, gg.parents) |*dst, src| dst.* = a.dupe(usize, src) catch return null;
        parents = copy;
    } else |_| {};
    var tools: std.ArrayList(ToolVersion) = .empty;
    for (wf.rules, n.tool) |r, tool| {
        if (tool.len == 0) continue;
        const command = r.version orelse continue;
        for (tools.items) |t| {
            if (std.mem.eql(u8, t.tool, tool)) break;
        } else tools.append(a, .{ .tool = tool, .command = a.dupe(u8, command) catch return null, .container = if (r.container) |c| a.dupe(u8, c) catch return null else null }) catch return null;
    }
    return .{ .names = n, .parents = parents, .tools = tools.items };
}

const Suggest = struct { dir: []const u8, run: []const u8 };

fn suggest(gpa: Allocator, a: Allocator, here: []const u8, launch_dir: []const u8) !Suggest {
    const rec = std.fs.path.dirname(std.fs.path.dirname(launch_dir) orelse launch_dir) orelse launch_dir;
    const root = std.fs.path.dirname(rec) orelse rec;
    const dir = try naming.dirOption(a, here, root);
    const path = recordedWorkflow(gpa, a, launch_dir, root) orelse return .{ .dir = dir, .run = dir };
    return .{ .dir = dir, .run = try naming.runArguments(a, here, root, path) };
}

fn recordedWorkflow(gpa: Allocator, a: Allocator, launch_dir: []const u8, root: []const u8) ?[]const u8 {
    const text = sys.readFile(gpa, std.fs.path.join(a, &.{ launch_dir, "launch.json" }) catch return null) catch return null;
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch return null;
    const path = str(v, "workflow") orelse return null;
    const inside = naming.shownFrom(str(v, "workdir") orelse root, path);
    return if (std.fs.path.isAbsolute(inside)) path else std.fs.path.join(a, &.{ root, inside }) catch null;
}

fn nameWidth(s: logging.Style, longest: usize, most: usize) usize {
    return if (s.cols > 0) @min(longest, most) else longest;
}

const Row = struct {
    step: []const u8,
    sample: []const u8,
    word: []const u8,
    status: Status,
    reason: []const u8,
    wall_s: f64,
    index: ?usize,
};

pub const Source = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    launch_dir: []const u8,
    tr: tracker.Tracker,
    summary_text: ?[]u8,
    sum: ?std.json.Value,
    snap: ?Snapshot,
    live: bool,
    here: []const u8,

    pub fn load(self: *Source, gpa: Allocator, launch_dir: []const u8) !void {
        self.gpa = gpa;
        self.launch_dir = launch_dir;
        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.tr = try tracker.Tracker.init(gpa, launch_dir);
        errdefer self.tr.deinit();
        _ = try self.tr.update();
        self.live = !self.tr.finished and records.launchActive(gpa, launch_dir);
        self.here = sys.cwd(a) catch "";
        if (!self.tr.finished and !self.live) self.tr.markUnfinished();
        self.summary_text = sys.readFile(gpa, try std.fs.path.join(a, &.{ launch_dir, "summary.json" })) catch null;
        self.sum = if (self.summary_text) |t| std.json.parseFromSliceLeaky(std.json.Value, a, t, .{ .allocate = .alloc_always }) catch null else null;
        var blocked_n: usize = 0;
        for (self.tr.rules.items) |r| blocked_n += @intFromBool(r.status == .blocked);
        self.snap = snapshot(gpa, a, launch_dir, blocked_n > 0);
    }

    pub fn deinit(self: *Source) void {
        if (self.summary_text) |t| self.gpa.free(t);
        self.tr.deinit();
        self.arena.deinit();
    }
};

pub fn write(gpa: Allocator, w: *Writer, launch_dir: []const u8, style: logging.Style) !void {
    var src: Source = undefined;
    try src.load(gpa, launch_dir);
    defer src.deinit();
    try logging.label(w, style, "launch");
    if (workflowName(gpa, src.arena.allocator(), launch_dir)) |name| try w.print("{s}   ", .{name});
    try w.print("{s}\n", .{std.fs.path.basename(launch_dir)});
    try render(&src, w, style);
}

fn workflowName(gpa: Allocator, a: Allocator, launch_dir: []const u8) ?[]const u8 {
    const text = sys.readFile(gpa, std.fs.path.join(a, &.{ launch_dir, "launch.json" }) catch return null) catch return null;
    defer gpa.free(text);
    return str(std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch return null, "workflow_name");
}

pub fn render(src: *Source, w: *Writer, style: logging.Style) !void {
    var arena = std.heap.ArenaAllocator.init(src.gpa);
    defer arena.deinit();
    const s = try Summary.init(src, arena.allocator(), w, style);
    try s.writeOutcome();
    if (src.snap) |sn| try s.writeProgress(sn.names);
    try s.writeFailed();
    try s.writeBlocked();
    if (!src.live) try s.writeSlowest();
    if (src.snap) |sn| if (sn.tools.len > 0) try toolsLine(src.gpa, s.a, w, style, src.launch_dir, sn.tools);
    try s.writeRecords();
    try s.writeNext();
}

const StepCount = struct {
    rules: u32 = 0,
    done: u32 = 0,
    failed: u32 = 0,
    blocked: u32 = 0,
    stopped: u32 = 0,
    running: u32 = 0,
    ran: u32 = 0,
    slowest: ?Row = null,

    fn add(c: *StepCount, r: Row) void {
        c.rules += 1;
        switch (r.status) {
            .completed, .reused => c.done += 1,
            .failed => c.failed += 1,
            .blocked => c.blocked += 1,
            .cancelled => c.stopped += 1,
            .running, .cancelling, .retrying => c.running += 1,
            .pending, .waiting => {},
        }
        if (r.status != .completed) return;
        c.ran += 1;
        if (c.slowest == null or r.wall_s > c.slowest.?.wall_s) c.slowest = r;
    }
};

const Summary = struct {
    src: *Source,
    a: Allocator,
    w: *Writer,
    style: logging.Style,
    rows: []const Row,
    count: std.EnumArray(Status, usize),
    widths: naming.Widths,
    outcome: []const u8,
    next: Suggest,

    fn init(src: *Source, a: Allocator, w: *Writer, style: logging.Style) !Summary {
        const rows = try a.alloc(Row, src.tr.rules.items.len);
        var count: std.EnumArray(Status, usize) = .initFill(0);
        var widths: naming.Widths = .{ .step = 0, .sample = 0 };
        for (src.tr.rules.items, rows) |r, *row| {
            row.* = rowOf(src.snap, r);
            count.getPtr(r.status).* += 1;
            if (r.status != .failed and r.status != .blocked) continue;
            widths.step = @max(widths.step, units.columns(row.step));
            widths.sample = @max(widths.sample, units.columns(row.sample));
        }
        widths.step = nameWidth(style, widths.step, naming.step_max);
        widths.sample = nameWidth(style, widths.sample, naming.sample_max);
        const ended = if (src.sum) |v| str(v, "status") orelse "?" else src.tr.final_status;
        return .{
            .src = src,
            .a = a,
            .w = w,
            .style = style,
            .rows = rows,
            .count = count,
            .widths = widths,
            .outcome = if (src.live) "running" else ended,
            .next = try suggest(src.gpa, a, src.here, src.launch_dir),
        };
    }

    fn is(s: *const Summary, outcome: []const u8) bool {
        return std.mem.eql(u8, s.outcome, outcome);
    }

    fn elapsed(s: *const Summary) f64 {
        const tr = &s.src.tr;
        if (s.src.sum) |v| return fields.float(v, "elapsed_s") orelse 0;
        if (tr.started_ns == 0) return 0;
        return units.seconds((if (s.src.live) sys.realNs() else tr.last_ns) - tr.started_ns);
    }

    // --- Outcome and counts ---

    fn writeOutcome(s: *const Summary) !void {
        const w = s.w;
        try w.splatByteAll(' ', label_column);
        try w.print("{s}{s}{s}", .{ s.style.on(logging.outcomeTone(s.outcome)), s.outcome, s.style.off() });
        try w.splatByteAll(' ', word_width + 2 -| s.outcome.len);
        const reason = if (s.src.sum) |v| str(v, "error") else null;
        if (s.is("refused")) return w.print("{s}\n", .{reason orelse ""});
        try s.writeCounts();
        if (reason) |text| {
            try logging.label(w, s.style, "error");
            try w.print("{s}{s}{s}\n", .{ s.style.on("\x1b[31m"), text, s.style.off() });
        }
    }

    fn writeCounts(s: *const Summary) !void {
        const w = s.w;
        const c = &s.count;
        try logging.thousands(w, c.get(.completed) + c.get(.reused));
        try w.writeAll(" of ");
        try logging.thousands(w, s.rows.len);
        try w.print(" {s} done {s} ", .{ units.plural(s.rows.len, "rule", "rules"), if (s.src.live) "after" else "in" });
        try units.duration(w, s.elapsed());
        const parts = [_]struct { n: usize, what: []const u8, code: []const u8 = "" }{
            .{ .n = c.get(.reused), .what = "reused" },
            .{ .n = c.get(.running) + c.get(.cancelling) + c.get(.retrying), .what = "running", .code = "\x1b[33m" },
            .{ .n = c.get(.failed), .what = "failed", .code = "\x1b[31;1m" },
            .{ .n = c.get(.blocked), .what = "blocked" },
            .{ .n = c.get(.cancelled), .what = "stopped" },
            .{ .n = c.get(.pending) + c.get(.waiting), .what = if (s.src.live) "waiting" else "not started" },
        };
        var first = true;
        for (parts, 0..) |p, k| {
            if (p.n == 0) continue;
            try w.writeAll(if (first) ": " else ", ");
            first = false;
            try w.writeAll(s.style.on(p.code));
            try logging.thousands(w, p.n);
            try w.print(" {s}{s}", .{ p.what, if (p.code.len > 0) s.style.off() else "" });
            if (k > 0 or s.src.tr.taken == 0) continue;
            try w.writeAll(" (");
            try logging.thousands(w, s.src.tr.taken);
            try w.print(" taken from {s})", .{naming.shownFrom(s.src.here, s.src.tr.taken_from)});
        }
        try w.writeAll("\n");
    }

    // --- Steps and samples ---

    fn writeProgress(s: *const Summary, n: naming.Names) !void {
        const counts = try s.a.alloc(StepCount, n.steps.len);
        @memset(counts, .{});
        const sample_seen = try s.a.alloc(bool, n.samples.len);
        @memset(sample_seen, false);
        var unsampled = false;
        for (s.rows) |r| {
            const k = r.index orelse continue;
            counts[n.step_of[k]].add(r);
            if (n.sample_of[k]) |sample| sample_seen[sample] = true else unsampled = true;
        }
        var steps: std.ArrayList(u32) = .empty;
        for (counts, 0..) |c, k| if (c.rules > 0) try steps.append(s.a, @intCast(k));
        var samples: std.ArrayList(u32) = .empty;
        for (sample_seen, 0..) |seen, k| if (seen) try samples.append(s.a, @intCast(k));
        if (steps.items.len < 2 and samples.items.len < 2) return;
        if (steps.items.len >= s.rows.len and samples.items.len == 0) return;

        var longest: usize = word_width;
        for (samples.items) |k| longest = @max(longest, units.columns(n.samples[k]));
        var total: usize = label_column + 2;
        for (steps.items) |k| total += units.columns(n.steps[k].name) + 2;
        const width = if (s.style.cols > 0) s.style.cols - 1 else 120;
        const name_width = @min(longest, @max(naming.sample_max, width -| total));
        if (samples.items.len >= 2 and samples.items.len <= matrix_rows_max and total + name_width <= width)
            return s.writeMatrix(n, steps.items, samples.items, unsampled, name_width);
        try s.writeSteps(n, steps.items, counts);
    }

    fn writeMatrix(s: *const Summary, n: naming.Names, steps: []const u32, samples: []const u32, unsampled: bool, name_width: usize) !void {
        const w = s.w;
        const cells = try s.matrixCells(n, steps, samples, unsampled);
        try w.splatByteAll(' ', label_column);
        try w.writeAll(s.style.on("\x1b[2m"));
        try logging.pad(w, "samples", name_width + 2);
        for (steps, 1..) |k, col| {
            const name = n.steps[k].name;
            try logging.pad(w, name, if (col < steps.len) units.columns(name) + 2 else 0);
        }
        try w.print("{s}\n", .{s.style.off()});
        for (0..cells.len / steps.len) |row| {
            const line = cells[row * steps.len ..][0..steps.len];
            var last: usize = 0;
            for (line, 1..) |cell, col| {
                if (cell != .empty and cell != .waiting) last = col;
            }
            const name = if (row < samples.len) n.samples[samples[row]] else "all";
            try w.splatByteAll(' ', label_column);
            try logging.fit(w, s.style, name, if (last == 0) @min(units.columns(name), name_width) else name_width);
            if (last > 0) try w.writeAll("  ");
            for (line[0..last], steps[0..last], 1..) |cell, k, col| {
                try mark(w, s.style, cell);
                if (col < last) try w.splatByteAll(' ', units.columns(n.steps[k].name) + 1);
            }
            try w.writeAll("\n");
        }
        try w.splatByteAll(' ', label_column + name_width + 2);
        try s.writeLegend(cells);
    }

    fn matrixCells(s: *const Summary, n: naming.Names, steps: []const u32, samples: []const u32, unsampled: bool) ![]const Cell {
        const sample_row = try s.a.alloc(usize, n.samples.len);
        for (samples, 0..) |k, row| sample_row[k] = row;
        const step_col = try s.a.alloc(usize, n.steps.len);
        for (steps, 0..) |k, col| step_col[k] = col;
        const cells = try s.a.alloc(Cell, (samples.len + @intFromBool(unsampled)) * steps.len);
        @memset(cells, .empty);
        for (s.rows) |r| {
            const k = r.index orelse continue;
            const row = if (n.sample_of[k]) |sample| sample_row[sample] else samples.len;
            const cell = &cells[row * steps.len + step_col[n.step_of[k]]];
            cell.* = worse(cell.*, cellOf(r.status));
        }
        return cells;
    }

    fn writeLegend(s: *const Summary, cells: []const Cell) !void {
        var present: std.EnumSet(Cell) = .initEmpty();
        for (cells) |cell| present.insert(if (cell == .reused) .done else cell);
        const meanings = [_]struct { cell: Cell, text: []const u8 }{
            .{ .cell = .done, .text = "done" },
            .{ .cell = .running, .text = "running" },
            .{ .cell = .failed, .text = "failed" },
            .{ .cell = .not_run, .text = "blocked or stopped" },
        };
        var between: []const u8 = "";
        for (meanings) |m| if (present.contains(m.cell)) {
            try s.w.writeAll(between);
            try mark(s.w, s.style, m.cell);
            try s.w.print(" {s}", .{m.text});
            between = "   ";
        };
        if (present.contains(.waiting)) try s.w.print("{s}blank: not started", .{between});
        try s.w.writeAll("\n");
    }

    fn writeSteps(s: *const Summary, n: naming.Names, steps: []const u32, counts: []const StepCount) !void {
        const w = s.w;
        var all_done = true;
        var rules: usize = 0;
        var step_width: usize = 0;
        var tool_width: usize = 0;
        for (steps) |k| {
            all_done = all_done and counts[k].done == counts[k].rules;
            rules += counts[k].rules;
            step_width = @max(step_width, units.columns(n.steps[k].name));
            tool_width = @max(tool_width, units.columns(n.steps[k].tool orelse ""));
        }
        if (all_done and steps.len > 8) {
            try logging.label(w, s.style, "steps");
            try w.print("{s} all {d} steps done, ", .{ s.style.marks.ok, steps.len });
            try logging.thousands(w, rules);
            return w.writeAll(" rules\n");
        }
        step_width = nameWidth(s.style, step_width, naming.step_max);
        tool_width = nameWidth(s.style, tool_width, naming.tool_max);
        for (steps, 0..) |k, line| {
            if (line == steps_max) {
                try logging.label(w, s.style, "");
                try w.print("and {d} more {s}\n", .{ steps.len - line, units.plural(steps.len - line, "step", "steps") });
                break;
            }
            try logging.label(w, s.style, if (line == 0) "steps" else "");
            if (tool_width > 0) {
                try logging.fit(w, s.style, n.steps[k].tool orelse "", tool_width);
                try w.writeAll("  ");
            }
            try logging.fit(w, s.style, n.steps[k].name, step_width);
            try w.writeAll("  ");
            const used = label_column + word_width + 2 + (if (tool_width > 0) tool_width + 2 else 0) + step_width + 2;
            try s.writeStepCount(counts[k], used);
        }
    }

    fn writeStepCount(s: *const Summary, c: StepCount, used: usize) !void {
        const count_width = 32;
        var count_buf: [128]u8 = undefined;
        var count: Writer = .fixed(&count_buf);
        const sign = if (c.failed > 0) s.style.marks.fail else if (c.done == c.rules) s.style.marks.ok else " ";
        try count.print("{s} {d} of {d} done", .{ sign, c.done, c.rules });
        if (c.running > 0) try count.print(", {d} running", .{c.running});
        if (c.failed > 0) try count.print(", {d} failed", .{c.failed});
        if (c.blocked > 0) try count.print(", {d} blocked", .{c.blocked});
        if (c.stopped > 0) try count.print(", {d} stopped", .{c.stopped});
        var slowest_buf: [256]u8 = undefined;
        var slowest: Writer = .fixed(&slowest_buf);
        if (c.slowest) |r| if (!s.src.live and c.ran > 1) {
            slowest.print("slowest {s} ", .{if (r.sample.len > 0) r.sample else r.word}) catch {};
            units.duration(&slowest, r.wall_s) catch {};
        };
        const text = slowest.buffered();
        const fits = s.style.cols == 0 or used + count_width + units.columns(text) < s.style.cols;
        try logging.pad(s.w, count.buffered(), if (text.len > 0 and fits) count_width else 0);
        try s.w.print("{s}\n", .{if (fits) text else ""});
    }

    // --- Single rules ---

    fn writeName(s: *const Summary, name: []const u8, r: Row) !void {
        try logging.label(s.w, s.style, name);
        try logging.fit(s.w, s.style, r.step, s.widths.step);
        try s.w.writeAll("  ");
        if (s.widths.sample == 0) return;
        try logging.fit(s.w, s.style, r.sample, s.widths.sample);
        try s.w.writeAll("  ");
    }

    fn writeFailed(s: *const Summary) !void {
        const sample_width = if (s.widths.sample > 0) s.widths.sample + 2 else 0;
        const used = label_column + word_width + 2 + s.widths.step + 2 + sample_width;
        var shown: usize = 0;
        for (s.rows) |r| {
            if (r.status != .failed) continue;
            if (shown == failures_max) break;
            try s.writeName(if (shown == 0) "failed" else "", r);
            const reason = if (s.style.cols == 0) r.reason else units.cut(r.reason, s.style.cols -| used -| 4);
            const more = if (reason.len < r.reason.len) "..." else "";
            try s.w.print("{s}{s}{s}{s}\n", .{ s.style.on("\x1b[31m"), reason, more, s.style.off() });
            shown += 1;
        }
        const rest = s.count.get(.failed) - shown;
        if (rest == 0) return;
        try logging.label(s.w, s.style, "");
        try s.w.print("and {d} more; kanit report{s} lists every attempt\n", .{ rest, s.next.dir });
    }

    fn writeBlocked(s: *const Summary) !void {
        var shown: usize = 0;
        for (s.rows) |r| {
            if (r.status != .blocked) continue;
            if (shown == blocked_max) break;
            try s.writeName(if (shown == 0) "blocked" else "", r);
            if (cause(&s.src.tr, s.src.snap, r)) |root|
                try s.w.print("after {s} {s}\n", .{ root.word, root.what })
            else
                try s.w.writeAll("after a rule it needs did not complete\n");
            shown += 1;
        }
        const rest = s.count.get(.blocked) - shown;
        if (rest == 0) return;
        try logging.label(s.w, s.style, "");
        try s.w.print("and {d} more\n", .{rest});
    }

    fn writeSlowest(s: *const Summary) !void {
        if (s.count.get(.completed) < 2) return;
        var flow: Flow = .{ .w = s.w, .style = s.style, .name = "slowest" };
        var top: [3]?Row = @splat(null);
        for (s.rows) |r| {
            if (r.status != .completed or r.wall_s <= 0) continue;
            const place = for (top, 0..) |t, k| {
                if (t == null or r.wall_s > t.?.wall_s) break k;
            } else continue;
            std.mem.copyBackwards(?Row, top[place + 1 ..], top[place .. top.len - 1]);
            top[place] = r;
        }
        for (top) |t| if (t) |r| {
            var buf: [512]u8 = undefined;
            var text: Writer = .fixed(&buf);
            text.print("{s} ", .{r.word}) catch {};
            units.duration(&text, r.wall_s) catch {};
            try flow.item(text.buffered());
        };
        try flow.end();
    }

    // --- Records and next commands ---

    fn writeRecords(s: *const Summary) !void {
        const launch_dir = s.src.launch_dir;
        const folder = std.fs.path.dirname(std.fs.path.dirname(launch_dir) orelse launch_dir) orelse launch_dir;
        const latest = try std.fs.path.join(s.a, &.{ folder, "latest" });
        const is_latest = std.mem.endsWith(u8, sys.readlink(s.a, latest) catch "", std.fs.path.basename(launch_dir));
        try logging.label(s.w, s.style, "records");
        try s.w.print("{s}/", .{naming.shownFrom(s.src.here, if (is_latest) latest else launch_dir)});
        if (try s.keeps("launch.log")) try s.w.writeAll("   log launch.log");
        if (try s.keeps("report.html")) try s.w.writeAll("   page report.html");
        try s.w.writeAll("\n");
        const earlier = if (s.src.sum) |v| fields.whole(u64, v, "previous_bytes") orelse 0 else 0;
        if (earlier == 0 or !try keepsPrevious(s.src.gpa, s.a, launch_dir)) return;
        try logging.label(s.w, s.style, "previous");
        try units.bytes(s.w, earlier);
        try s.w.print(" of earlier outputs; {s}kanit clean --previous{s}{s} removes them\n", .{ s.style.on("\x1b[36m"), s.next.dir, s.style.off() });
    }

    fn keeps(s: *const Summary, name: []const u8) !bool {
        return sys.exists(s.src.gpa, try std.fs.path.join(s.a, &.{ s.src.launch_dir, name }));
    }

    const Command = struct { text: []const u8, purpose: []const u8 };

    fn writeNext(s: *const Summary) !void {
        var commands: std.ArrayList(Command) = .empty;
        if (s.src.live) {
            try commands.append(s.a, .{ .text = try s.command("watch{s}", .{s.next.dir}), .purpose = "follow the launch" });
            if (try s.failedLog()) |c| try commands.append(s.a, c);
        } else if (s.is("completed")) {
            try commands.append(s.a, .{ .text = try s.command("report{s} --bottlenecks", .{s.next.dir}), .purpose = "what limited this launch" });
        } else if (s.is("refused")) {
            try commands.append(s.a, try s.afterRefusal());
        } else {
            if (try s.failedLog()) |c| try commands.append(s.a, c);
            const none_done = s.count.get(.completed) + s.count.get(.reused) == 0;
            const purpose = if (none_done) "run again" else "run again; finished rules are reused";
            try commands.append(s.a, .{ .text = try s.command("run{s}", .{s.next.run}), .purpose = purpose });
        }
        var width: usize = 0;
        for (commands.items) |c| width = @max(width, units.columns(c.text));
        for (commands.items, 0..) |c, k| {
            try logging.label(s.w, s.style, if (k == 0) "next" else "");
            if (c.text.len > 0) {
                try s.w.print("{s}{s}{s}", .{ s.style.on("\x1b[36m"), c.text, s.style.off() });
                try s.w.splatByteAll(' ', width - units.columns(c.text) + 3);
            }
            try s.w.print("{s}\n", .{c.purpose});
        }
    }

    fn command(s: *const Summary, comptime form: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(s.a, "kanit " ++ form, args);
    }

    fn failedLog(s: *const Summary) !?Command {
        for (s.rows) |r| if (r.status == .failed) return .{
            .text = try s.command("logs{s} {s}", .{ s.next.dir, try naming.quoted(s.a, r.word) }),
            .purpose = "the output of the failed attempt",
        };
        return null;
    }

    fn afterRefusal(s: *const Summary) !Command {
        var options: std.ArrayList(u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const changed = if (s.src.sum) |v| get(v, "changed_outputs") else null;
        if (changed) |list| if (list == .array) for (list.array.items) |item| {
            const rule = str(item, "rule") orelse continue;
            if ((try seen.getOrPut(s.a, rule)).found_existing) continue;
            const k = if (s.src.snap) |sn| sn.names.find(rule) else null;
            const word = if (k) |i| s.src.snap.?.names.word[i] else rule;
            try options.print(s.a, " --rerun-rule {s}", .{try naming.quoted(s.a, word)});
        };
        if (seen.count() == 0) return .{ .text = "", .purpose = "fix the cause above and run the same command again" };
        return .{
            .text = try s.command("run{s}{s}", .{ s.next.run, options.items }),
            .purpose = if (seen.count() == 1)
                "run it again; the changed bytes go to previous/"
            else
                "run them again; the changed bytes go to previous/",
        };
    }
};

fn rowOf(snap: ?Snapshot, r: tracker.RuleView) Row {
    const ran = r.started_ns > 0 and r.finished_ns > r.started_ns;
    var row: Row = .{
        .step = r.name,
        .sample = "",
        .word = r.name,
        .status = r.status,
        .reason = r.reason,
        .wall_s = r.wall_s orelse if (ran) units.seconds(r.finished_ns - r.started_ns) else 0,
        .index = null,
    };
    const names = (snap orelse return row).names;
    const k = names.find(r.name) orelse return row;
    row.step = names.step[k];
    row.sample = names.sample[k];
    row.word = names.word[k];
    row.index = k;
    return row;
}

const Root = struct { word: []const u8, what: []const u8 };

fn cause(tr: *const tracker.Tracker, snap: ?Snapshot, r: Row) ?Root {
    const sn = snap orelse return null;
    if (sn.parents.len == 0) return null;
    var at = r.index orelse return null;
    for (0..sn.parents.len) |_| {
        var next: ?usize = null;
        for (sn.parents[at]) |p| {
            const ti = tr.index.get(sn.names.rule[p]) orelse continue;
            switch (tr.rules.items[ti].status) {
                .failed => return .{ .word = sn.names.word[p], .what = "failed" },
                .cancelled => return .{ .word = sn.names.word[p], .what = "was stopped" },
                .pending, .waiting => return .{ .word = sn.names.word[p], .what = "did not start" },
                .blocked => if (next == null) {
                    next = p;
                },
                else => {},
            }
        }
        at = next orelse return null;
    }
    return null;
}

fn toolsLine(gpa: Allocator, a: Allocator, w: *Writer, style: logging.Style, launch_dir: []const u8, tools: []const ToolVersion) !void {
    const text = sys.readFile(gpa, try std.fs.path.join(a, &.{ launch_dir, "versions.json" })) catch return;
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch return;
    const list = get(v, "commands") orelse return;
    if (list != .array) return;
    var flow: Flow = .{ .w = w, .style = style, .name = "tools" };
    for (tools) |t| {
        const version = for (list.array.items) |e| {
            if (!std.mem.eql(u8, str(e, "command") orelse "", t.command)) continue;
            const container = str(e, "container");
            if ((container == null) != (t.container == null)) continue;
            if (container) |cx| if (!std.mem.eql(u8, cx, t.container.?)) continue;
            if (int(e, "exit_code") != 0) break "";
            var it = std.mem.tokenizeAny(u8, str(e, "output") orelse "", "\r\n");
            break logging.versionText(t.tool, std.mem.trim(u8, it.next() orelse "", " \t"));
        } else "";
        if (version.len == 0) continue;
        try flow.item(try std.fmt.allocPrint(a, "{s} {s}", .{ t.tool, version }));
    }
    try flow.end();
}

const Flow = struct {
    w: *Writer,
    style: logging.Style,
    name: []const u8,
    at: usize = 0,

    fn item(f: *Flow, text: []const u8) !void {
        const width = if (f.style.cols > 0) f.style.cols - 1 else 120;
        const start = label_column + word_width + 2;
        const room = width -| start;
        const shown = if (units.columns(text) > room and room > 1) units.cut(text, room - 1) else text;
        const more = shown.len < text.len;
        const n = units.columns(shown) + @intFromBool(more);
        if (f.at == 0) {
            try logging.label(f.w, f.style, f.name);
            f.at = start;
        } else if (f.at + 3 + n > width) {
            try f.w.writeAll("\n");
            try logging.label(f.w, f.style, "");
            f.at = start;
        } else {
            try f.w.writeAll("   ");
            f.at += 3;
        }
        try f.w.print("{s}{s}", .{ shown, if (more) f.style.marks.more else "" });
        f.at += n;
    }

    fn end(f: *Flow) !void {
        if (f.at > 0) try f.w.writeAll("\n");
    }
};

fn mark(w: *Writer, style: logging.Style, cell: Cell) !void {
    const m = style.marks;
    switch (cell) {
        .empty => try w.writeAll(" "),
        .done => try w.print("{s}{s}{s}", .{ style.on("\x1b[32m"), m.ok, style.off() }),
        .reused => try w.print("{s}{s}{s}", .{ style.on("\x1b[2;32m"), m.ok, style.off() }),
        .running => try w.print("{s}~{s}", .{ style.on("\x1b[33m"), style.off() }),
        .waiting => try w.writeAll(" "),
        .not_run => try w.print("{s}{s}{s}", .{ style.on("\x1b[2m"), m.none, style.off() }),
        .failed => try w.print("{s}{s}{s}", .{ style.on("\x1b[31;1m"), m.fail, style.off() }),
    }
}

fn keepsPrevious(gpa: Allocator, a: Allocator, launch_dir: []const u8) !bool {
    const attempts = try std.fs.path.join(a, &.{ launch_dir, "attempts" });
    for ((try sys.dirNames(gpa, a, attempts)) orelse &.{}) |rule| {
        const rule_dir = try std.fs.path.join(a, &.{ attempts, rule });
        for ((try sys.dirNames(gpa, a, rule_dir)) orelse &.{}) |n|
            if (sys.exists(gpa, try std.fs.path.join(a, &.{ rule_dir, n, "previous" }))) return true;
    }
    return false;
}
