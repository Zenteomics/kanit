//! `report`: what a launch's attempts used and what limited the run, as text, TSV
//! and JSON, from the figures of `model.zig`, which the HTML page reads too.
//!
//! `--methods` describes instead what produced the results in a working directory,
//! across the launches that made them: workflow files, engines, tools with their
//! versions and images, and each step's request and command.
const std = @import("std");
const model = @import("model.zig");
const units = @import("units.zig");
const naming = @import("names.zig");
const Allocator = std.mem.Allocator;
const Attempt = model.Attempt;
const sys = @import("sys.zig");
const records = @import("records.zig");
const state = @import("state.zig");
const fields = @import("fields.zig");
const logging = @import("log.zig");
const toml = @import("toml");
const Value = std.json.Value;
const eql = std.mem.eql;
const get = fields.get;

// --- One row per attempt ---

const Row = struct {
    rule: []const u8,
    attempt: i64,
    status: []const u8,
    wall_s: f64,
    cpu_s: f64,
    cpu_efficiency: f64,
    threads: f64,
    memory_mib: f64,
    peak_mib: ?f64,
    max_rss_mib: f64,
    peak_per_request: ?f64,
    oom_kills: f64,
    limit_events: f64,
    waited_s: f64,
    wait_reason: ?[]const u8,
    cpu_stall: ?f64,
    memory_stall: ?f64,
    io_stall: ?f64,
    idle: bool,
    reason: ?[]const u8,
    step: []const u8,
    sample: ?[]const u8,
    category: ?[]const u8,
    tool: ?[]const u8,
    started_ns: i128,
    directory: []const u8,

    fn of(r: Attempt) Row {
        return .{
            .rule = r.rule,
            .attempt = r.attempt,
            .status = r.status,
            .wall_s = r.wall_s,
            .cpu_s = r.cpu_s,
            .cpu_efficiency = r.cpuEfficiency(),
            .threads = r.threads,
            .memory_mib = r.request_mib,
            .peak_mib = r.peak_mib,
            .max_rss_mib = r.rss_mib,
            .peak_per_request = if (r.peak_mib) |p| if (r.request_mib > 0) p / r.request_mib else null else null,
            .oom_kills = r.oom_kill,
            .limit_events = r.limit_events,
            .waited_s = r.waited_s,
            .wait_reason = if (r.wait_reason.len > 0) r.wait_reason else null,
            .cpu_stall = r.cpu_stall,
            .memory_stall = r.memory_stall,
            .io_stall = r.io_stall,
            .idle = r.idle(),
            .reason = if (r.reason.len > 0) r.reason else null,
            .step = r.step,
            .sample = r.sample,
            .category = r.category,
            .tool = r.tool,
            .started_ns = r.started_ns,
            .directory = r.dir,
        };
    }
};

fn opt(w: *std.Io.Writer, v: anytype, comptime fmt: []const u8) !void {
    if (v) |x| try w.print(fmt, .{x}) else try w.writeAll(if (comptime std.mem.eql(u8, fmt, "{s}")) "-" else "NA");
}

pub fn writeTsv(w: *std.Io.Writer, rows: []const Attempt) !void {
    try w.writeAll(
        "rule\tattempt\tstatus\twall_s\tcpu_s\tcpu_efficiency\tthreads\tmemory_mib\tpeak_mib\tmax_rss_mib\tpeak_per_request\toom_kills\tlimit_events\twaited_s\twait_reason\tcpu_stall\tmemory_stall\tio_stall\tidle\treason\tstep\tsample\tcategory\ttool\n",
    );
    for (rows) |a| {
        const r = Row.of(a);
        try w.print("{s}\t{d}\t{s}\t{d:.3}\t{d:.3}\t{d:.4}\t{d:.0}\t{d:.0}\t", .{
            r.rule,
            r.attempt,
            r.status,
            r.wall_s,
            r.cpu_s,
            r.cpu_efficiency,
            r.threads,
            r.memory_mib,
        });
        try opt(w, r.peak_mib, "{d:.1}");
        try w.print("\t{d:.1}\t", .{r.max_rss_mib});
        try opt(w, r.peak_per_request, "{d:.4}");
        try w.print("\t{d:.0}\t{d:.0}\t{d:.3}\t", .{ r.oom_kills, r.limit_events, r.waited_s });
        try opt(w, r.wait_reason, "{s}");
        try w.writeAll("\t");
        try opt(w, r.cpu_stall, "{d:.3}");
        try w.writeAll("\t");
        try opt(w, r.memory_stall, "{d:.3}");
        try w.writeAll("\t");
        try opt(w, r.io_stall, "{d:.3}");
        try w.print("\t{}\t", .{r.idle});
        try opt(w, r.reason, "{s}");
        try w.print("\t{s}\t", .{r.step});
        try opt(w, r.sample, "{s}");
        try w.writeAll("\t");
        try opt(w, r.category, "{s}");
        try w.writeAll("\t");
        try opt(w, r.tool, "{s}");
        try w.writeAll("\n");
    }
}

pub fn writeJson(a: Allocator, w: *std.Io.Writer, rows: []const Attempt) !void {
    const out = try a.alloc(Row, rows.len);
    for (out, rows) |*o, r| o.* = Row.of(r);
    try w.print("{f}\n", .{std.json.fmt(out, .{ .whitespace = .indent_2 })});
}

// --- Request suggestions ---

pub const SuggestionFormat = enum { tsv, json, table };

pub fn writeSuggestions(w: *std.Io.Writer, l: *const model.Launch, format: SuggestionFormat) !void {
    const Suggestion = struct {
        step: []const u8,
        runs: usize,
        threads: f64,
        threads_used: f64,
        suggest_threads: f64,
        memory_mib: f64,
        used_mib: f64,
        used_basis: []const u8,
        peak_mib: f64,
        suggest_mib: f64,
        note: []const u8,
        at_thread_limit: bool,
    };
    var guessed: std.ArrayList(bool) = .empty;
    defer guessed.deinit(l.gpa);
    var list: std.ArrayList(Suggestion) = .empty;
    defer list.deinit(l.gpa);
    for (l.steps) |s| {
        if (s.sizing.note == .none) continue;
        try guessed.append(l.gpa, s.sizing.guessed);
        try list.append(l.gpa, .{
            .step = s.name,
            .runs = s.runs,
            .threads = s.threads,
            .threads_used = s.cores,
            .suggest_threads = s.sizing.threads,
            .memory_mib = s.request_mib,
            .used_mib = s.used_mib,
            .used_basis = if (s.used_is_peak) "cgroup" else if (s.used_bound) "engine_bound" else "process",
            .peak_mib = s.peak_mib,
            .suggest_mib = s.sizing.memory_mib,
            .note = @tagName(s.sizing.note),
            .at_thread_limit = s.sizing.at_thread_limit,
        });
    }
    if (format == .json) return w.print("{f}\n", .{std.json.fmt(list.items, .{})});
    if (format == .table) {
        var sw: usize = "STEP".len;
        for (list.items) |s| widen(&sw, s.step);
        try w.print("  {f}  RUNS  THREADS  SUGGEST     MEMORY       USED    SUGGEST  NOTE\n", .{units.field("STEP", sw)});
        for (list.items, guessed.items) |s, guess| {
            try w.print("  {f} {d:>5} {d:>8.0} {d:>8.0} ", .{ units.field(s.step, sw), s.runs, s.threads, s.suggest_threads });
            try units.right(w, 10, units.size, .{s.memory_mib});
            try w.writeAll(" ");
            try usedCell(w, s.used_mib, std.mem.eql(u8, s.used_basis, "engine_bound"));
            try w.writeAll(" ");
            try units.right(w, 10, units.size, .{s.suggest_mib});
            try w.print("  {s}", .{s.note});
            if (guess) try w.writeAll("; the memory is a guess, half again the request it exceeded");
            if (s.at_thread_limit) try w.writeAll("; kept its threads busy, may use more");
            if (s.runs < 3) try w.print("; from {d} {s}", .{ s.runs, units.plural(s.runs, "run", "runs") });
            try w.writeAll("\n");
        }
        for (list.items) |s| if (std.mem.eql(u8, s.used_basis, "engine_bound")) {
            try w.writeAll(bound_note);
            break;
        };
        return;
    }
    try w.writeAll(
        "step\truns\tthreads\tthreads_used\tsuggest_threads\tmemory_mib\tused_mib\tused_basis\tpeak_mib\tsuggest_mib\tnote\tat_thread_limit\n",
    );
    for (list.items) |s|
        try w.print("{s}\t{d}\t{d:.0}\t{d:.2}\t{d:.0}\t{d:.0}\t{d:.0}\t{s}\t{d:.0}\t{d:.0}\t{s}\t{}\n", .{
            s.step,
            s.runs,
            s.threads,
            s.threads_used,
            s.suggest_threads,
            s.memory_mib,
            s.used_mib,
            s.used_basis,
            s.peak_mib,
            s.suggest_mib,
            s.note,
            s.at_thread_limit,
        });
}

// --- Comparing two launches ---

fn change(w: *std.Io.Writer, was: f64, now: f64, decimals: u8, floor: f64) !void {
    const scale = std.math.pow(f64, 10, @floatFromInt(decimals));
    const x = @round(was * scale) / scale;
    const y = @round(now * scale) / scale;
    if (x <= 0 or y <= 0 or x < floor or y < floor) return w.writeAll("       -");
    const pct = (y - x) / x * 100;
    try w.print(" {d:>6.0}%", .{if (@abs(pct) < 0.5) 0 else pct});
}

fn spread(s: model.Step) ?f64 {
    const xs = s.walls.items;
    if (xs.len < 3 or s.median_s <= 0) return null;
    return (xs[xs.len - 1] - xs[0]) / 2 / s.median_s;
}

fn reserved(rows: []const Attempt) f64 {
    var total: f64 = 0;
    for (rows) |r| total += r.wall_s * r.threads;
    return total;
}

fn budget(w: *std.Io.Writer, l: *const model.Launch) !void {
    try w.print("{d:.0} {s}, ", .{ l.max_threads, units.plural(l.max_threads, "thread", "threads") });
    try units.size(w, l.max_memory_mib);
    try w.print(", {d:.0} {s}", .{ l.max_jobs, units.plural(l.max_jobs, "job", "jobs") });
}

pub fn writeCompare(
    gpa: Allocator,
    a: Allocator,
    w: *std.Io.Writer,
    was_dir: []const u8,
    now_dir: []const u8,
    unread: ?*std.ArrayList([]const u8),
) !void {
    var was = try model.load(gpa, a, was_dir);
    defer was.deinit();
    var now = try model.load(gpa, a, now_dir);
    defer now.deinit();
    if (unread) |u| for ([_]*const model.Launch{ &was, &now }) |l| try u.appendSlice(a, l.unreadable.items);
    try w.print("baseline {s}\nlaunch   {s}\n", .{ was_dir, now_dir });
    try w.writeAll("budget   ");
    try budget(w, &was);
    try w.writeAll(" against ");
    try budget(w, &now);
    try w.writeAll("\n");
    const budgets_differ = was.max_threads != now.max_threads or was.max_memory_mib != now.max_memory_mib or was.max_jobs != now.max_jobs;
    if (budgets_differ) try w.writeAll("note: the budgets differ, so the elapsed time compares the budgets as well as the work\n");
    if (was.workflow_sha256.len > 0 and now.workflow_sha256.len > 0 and !std.mem.eql(u8, was.workflow_sha256, now.workflow_sha256))
        try w.writeAll("note: the workflow file differs\n");
    if (was.engine_id.len > 0 and now.engine_id.len > 0 and !std.mem.eql(u8, was.engine_id, now.engine_id))
        try w.print("note: the engine differs: {s} against {s}\n", .{ was.engine_id, now.engine_id });
    try w.writeAll("\n                            BASELINE     LAUNCH   CHANGE\n");
    try w.print("  elapsed s               {d:>10.1} {d:>10.1}", .{ was.elapsed_s, now.elapsed_s });
    try change(w, was.elapsed_s, now.elapsed_s, 1, 0.1);
    if (budgets_differ) try w.writeAll("  budgets differ");
    try w.print(
        "\n  attempts                {d:>10} {d:>10}\n  thread-seconds reserved {d:>10.0} {d:>10.0}",
        .{ was.rows.len, now.rows.len, reserved(was.rows), reserved(now.rows) },
    );
    try change(w, reserved(was.rows), reserved(now.rows), 0, 1);
    try w.writeAll("\n\nper step (latest run of every rule)\n");
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (was.steps) |s| try names.put(a, s.name, {});
    for (now.steps) |s| try names.put(a, s.name, {});
    var sw: usize = "STEP".len;
    for (names.keys()) |name| widen(&sw, name);
    try w.splatByteAll(' ', sw + 10);
    try w.writeAll("WALL S, MEDIAN            PEAK MiB, LARGEST           CPU S, TOTAL\n");
    try w.print("  {f}  RUNS  BASELINE  LAUNCH CHANGE  BASELINE  LAUNCH CHANGE  BASELINE  LAUNCH CHANGE\n", .{units.field("STEP", sw)});
    for (names.keys()) |name| {
        const x = for (was.steps) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else model.Step{ .name = name };
        const y = for (now.steps) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else model.Step{ .name = name };
        try w.print("  {f}  {d:>4}", .{ units.field(name, sw), y.runs });
        if (x.runs == 0 or y.runs == 0) {
            const ran = if (x.runs == 0) y else x;
            if (x.runs == 0) {
                try w.print(
                    "  {s:>8} {d:>7.2}      -  {s:>8} {d:>7.0}      -  {s:>8} {d:>7.1}      -",
                    .{ "-", ran.median_s, "-", ran.peak_mib, "-", ran.cpu_s },
                );
            } else try w.print(
                "  {d:>8.2} {s:>7}      -  {d:>8.0} {s:>7}      -  {d:>8.1} {s:>7}      -",
                .{ ran.median_s, "-", ran.peak_mib, "-", ran.cpu_s, "-" },
            );
            try w.print("  no completed run in the {s}\n", .{if (x.runs == 0) "baseline" else "launch"});
            continue;
        }
        const outside = x.mostlyIdle() or y.mostlyIdle();
        try w.print("  {d:>8.2} {d:>7.2}", .{ x.median_s, y.median_s });
        try change(w, x.median_s, y.median_s, 2, 0.1);
        try w.print("  {d:>8.0} {d:>7.0}", .{ x.peak_mib, y.peak_mib });
        if (outside) try w.writeAll("       -") else try change(w, x.peak_mib, y.peak_mib, 0, 8);
        try w.print("  {d:>8.1} {d:>7.1}", .{ x.cpu_s, y.cpu_s });
        if (outside) try w.writeAll("       -") else try change(w, x.cpu_s, y.cpu_s, 1, 0.1);
        if (outside) try w.print("  idle in the {s}", .{if (x.mostlyIdle()) "baseline" else "launch"});
        const noise = @max(spread(x) orelse 0, spread(y) orelse 0);
        if (noise > 0 and x.median_s >= 0.1 and @abs(y.median_s / x.median_s - 1) < noise) try w.writeAll("  wall time within its runs' spread");
        if (x.threads != y.threads) try w.print("  threads {d} against {d}", .{ x.threads, y.threads });
        if (y.reused == y.runs)
            try w.writeAll("  reused in the launch")
        else if (y.reused > 0) try w.print("  {d} reused in the launch", .{y.reused});
        try w.writeAll("\n");
    }
}

// --- What limited a launch ---

pub fn writeBottlenecks(gpa: Allocator, a: Allocator, w: *std.Io.Writer, launch_dir: []const u8, unread: ?*std.ArrayList([]const u8)) !void {
    var l = try model.load(gpa, a, launch_dir);
    defer l.deinit();
    if (unread) |u| try u.appendSlice(a, l.unreadable.items);

    try w.print("launch {s}: ", .{l.id});
    try units.duration(w, l.elapsed_s);
    try w.print(" elapsed; {d} {s} in this launch, {d:.0} thread-seconds reserved\n", .{
        l.rows.len,
        units.plural(l.rows.len, "attempt", "attempts"),
        reserved(l.rows),
    });
    if (l.binding != null) {
        try writeVerdict(w, &l);
        try w.writeAll("\n");
    }
    if (l.rows.len == 0) {
        try w.writeAll(if (l.finished) "no rule started in this launch" else "no attempt of this launch has ended");
        if (l.@"error") |e| try w.print(": {s}", .{e});
        try w.writeAll("\n");
    }
    var idle: usize = 0;
    for (l.rows) |r| idle += @intFromBool(r.idle());
    if (idle > 0)
        try w.print(
            "note: {d} {s} used almost none of {s} requests while running (idle): such an attempt waited, or handed its work to a process outside its cgroup, so its counters size nothing\n",
            .{ idle, units.plural(idle, "attempt", "attempts"), units.plural(idle, "its", "their") },
        );

    try writeLimits(w, &l);
    try writePath(a, w, &l);
    try writeWaits(w, &l);
    try writeSteps(w, &l);
    try writeTime(a, w, &l);
    try writeShared(w, &l);
    try writeUtilization(w, &l);
}

pub fn boundName(w: *std.Io.Writer, b: model.Bound) !void {
    switch (b.kind) {
        .chain => try w.writeAll("critical path"),
        .threads, .memory, .jobs => try w.writeAll(@tagName(b.kind)),
        .cpu => try w.writeAll("CPU time"),
        .engine => try w.writeAll("engine"),
        .group => try w.print("group {s}", .{b.name}),
    }
}

pub fn boundUse(w: *std.Io.Writer, l: *const model.Launch, b: model.Bound) !void {
    const avg = if (l.elapsed_s > 0) b.work / l.elapsed_s else 0;
    switch (b.kind) {
        .chain => {
            try units.count(w, l.path.len, "rule", "rules");
            try w.writeAll(" in a chain of work");
        },
        .threads => try w.print("{d:.1} of {d:.0} threads reserved on average", .{ avg, b.limit }),
        .cpu => try w.print("{d:.1} of {d:.0} cores busy on average", .{ avg, b.limit }),
        .jobs => try w.print("{d:.1} of {d:.0} jobs running on average", .{ avg, b.limit }),
        .group => try w.print("{d:.1} of {d:.0} units held on average", .{ avg, b.limit }),
        .memory => {
            try units.size(w, avg);
            try w.writeAll(" of ");
            try units.size(w, b.limit);
            try w.writeAll(" reserved on average");
        },
        .engine => try w.writeAll("the engine's own CPU time: checks, scheduling and records"),
    }
}

fn idlestStep(l: *const model.Launch) ?struct { step: *const model.Step, unused: f64 } {
    var best: ?*const model.Step = null;
    var most: f64 = 0;
    for (l.steps) |*s| {
        if (s.runs == 0 or s.threads < 2) continue;
        const unused = s.threads * s.wall_s - s.cpu_s;
        if (unused > most) {
            most = unused;
            best = s;
        }
    }
    return .{ .step = best orelse return null, .unused = most };
}

fn notable(s: f64, work: f64) bool {
    return s >= 0.5 and s >= 0.05 * work;
}

pub fn writeVerdict(w: *std.Io.Writer, l: *const model.Launch) !void {
    const b = l.bounds[l.binding orelse return];
    const over = l.overBound() orelse {
        try w.writeAll(if (l.finished) "too short to say what limited it: it took " else "too early to say what limits it: it has taken ");
        try units.duration(w, l.elapsed_s);
        return w.writeAll(", and starting and recording rules weigh too much in so short a time");
    };
    switch (b.kind) {
        .chain => try w.writeAll("the critical path"),
        .threads => try w.writeAll("the thread budget"),
        .cpu => try w.writeAll("the CPU work"),
        .memory => try w.writeAll("the memory budget"),
        .jobs => try w.writeAll("the jobs limit"),
        .group => try w.print("resource group {s}", .{b.name}),
        .engine => try w.writeAll("the engine's own work"),
    }
    try w.writeAll(if (l.finished) " limited this launch: it took " else " limits this launch so far: it has taken ");
    try units.duration(w, l.elapsed_s);
    try w.print(", {d:.0}% more than ", .{over});
    switch (b.kind) {
        .chain => {
            try w.writeAll("the work on its critical path");
            if (notable(l.path_waited_s, l.path_ran_s)) {
                try w.writeAll("; its rules waited ");
                try units.duration(w, l.path_waited_s);
                try w.writeAll(" once ready, which a higher priority for them would cut");
            }
            if (notable(l.path_held_s, l.path_ran_s)) {
                try w.writeAll("; its rules were held ");
                try units.duration(w, l.path_held_s);
                try w.writeAll(" for producers off the path, which started late for want of resources");
            }
        },
        .threads => {
            try w.writeAll("its rules' thread requests need at that limit");
            const cpu = for (l.bounds) |x| {
                if (x.kind == .cpu) break x.work;
            } else 0;
            if (cpu > 0 and cpu < 0.8 * b.work) {
                try w.print("; they kept {d:.0}% of the threads they reserved busy", .{cpu / b.work * 100});
                if (idlestStep(l)) |x| if (x.unused >= 0.1 * b.work) {
                    try w.print(
                        ", least of all step {s}, which used {d:.1} of its {d:.0} threads at most",
                        .{ x.step.name, x.step.cores, x.step.threads },
                    );
                };
            }
        },
        .engine => try w.writeAll(
            "the engine's own CPU time; its rules are so short that recording and starting them takes about as long as running them",
        ),
        .cpu, .memory, .jobs, .group => try w.writeAll("its work needs at that limit"),
    }
}

fn writeLimits(w: *std.Io.Writer, l: *const model.Launch) !void {
    try w.writeAll("\nwhat limited the launch (the attempts it made could not take less than any of these)\n");
    if (l.bounds.len == 0) return w.writeAll("  nothing: no attempt ran in this launch\n");
    for (l.bounds, 0..) |b, i| {
        var name_buf: [512]u8 = undefined;
        var nw: std.Io.Writer = .fixed(&name_buf);
        boundName(&nw, b) catch {};
        try w.print("  {s} {f} ", .{ if (l.binding == i) ">" else " ", units.field(nw.buffered(), 28) });
        try units.right(w, 9, units.duration, .{b.seconds});
        try w.writeAll("  ");
        try boundUse(w, l, b);
        try w.writeAll("\n");
    }
}

fn writePath(a: Allocator, w: *std.Io.Writer, l: *const model.Launch) !void {
    try w.writeAll("\ncritical path (the longest chain of work in this launch, and when each rule waited once ready)\n");
    if (l.snapshot_problem) |why| return w.print("  none: the workflow snapshot cannot be read: {s}\n", .{why});
    if (l.path.len == 0) return w.writeAll("  none: no attempt ran\n");
    const n = try naming.Names.init(a, l.rules);
    for (l.path) |p| {
        try w.writeAll("  at ");
        try units.right(w, 8, units.duration, .{p.start_s});
        try w.print("  {f} ran ", .{units.field(n.word[p.rule], 40)});
        try units.right(w, 8, units.duration, .{p.ran_s});
        try w.writeAll(", waited ");
        try units.right(w, 8, units.duration, .{p.waited_s});
        if (p.held_s >= 0.05) {
            try w.writeAll(", held ");
            try units.duration(w, p.held_s);
            try w.writeAll(" for producers off the path");
        }
        if (p.earlier > 0) try w.print(", over {d} attempts", .{p.earlier + 1});
        if (p.between_s >= 0.05) {
            try w.writeAll(", ");
            try units.duration(w, p.between_s);
            try w.writeAll(" between them");
        }
        try w.writeAll("\n");
    }
    try w.print("  {d} {s}: ", .{ l.path.len, units.plural(l.path.len, "rule", "rules") });
    try units.duration(w, l.path_ran_s);
    try w.writeAll(" of work, ");
    try units.duration(w, l.path_waited_s);
    try w.writeAll(" waiting once ready, ");
    try units.duration(w, l.path_held_s);
    try w.writeAll(" held for producers off the path");
    if (l.path_checks_s >= 0.05) {
        try w.writeAll(", ");
        try units.duration(w, l.path_checks_s);
        try w.writeAll(" of checks before the first rule");
    }
    if (l.path_between_s >= 0.05) {
        try w.writeAll(", ");
        try units.duration(w, l.path_between_s);
        try w.writeAll(" between attempts");
    }
    if (l.path_after_s >= 0.05) {
        try w.writeAll("; the launch ended ");
        try units.duration(w, l.path_after_s);
        try w.writeAll(" after the path did");
    }
    try w.writeAll("\n");
}

fn writeWaits(w: *std.Io.Writer, l: *const model.Launch) !void {
    try w.writeAll("\nwaiting for resources (ready rules that waited, on average over the launch, and their rule-seconds)\n");
    if (!l.waits_recorded) {
        try w.writeAll(if (l.rows.len == 0) "  none: no attempt ran\n" else "  not recorded: this launch's engine did not record wait reasons\n");
    } else {
        var any = false;
        for (l.waits.keys(), l.waits.values()) |k, s| if (s >= 0.05) {
            any = true;
            const avg = if (l.elapsed_s > 0) s / l.elapsed_s else 0;
            if (avg < 0.05)
                try w.print("  {f}   <0.1 rules  ", .{units.field(k, 32)})
            else
                try w.print("  {f} {d:>6.1} rules  ", .{ units.field(k, 32), avg });
            try units.right(w, 9, units.duration, .{s});
            try w.writeAll("\n");
        };
        if (!any) try w.writeAll("  none\n");
        if (l.waits.get("starting")) |s|
            if (s >= 0.05) try w.writeAll("  starting: the budget had room; the engine was recording ended attempts and starting other rules\n");
    }
    if (l.groups.len == 0) return;
    try w.writeAll("\nresource groups (while their rules waited)\n");
    for (l.groups) |g| {
        try w.print("  {f} ", .{units.field(g.name, 30)});
        try units.right(w, 9, units.duration, .{g.seconds});
        try w.writeAll(" waited; ");
        const fit = g.fit orelse {
            try w.writeAll("no run samples while they waited\n");
            continue;
        };
        if (g.samples < 3) {
            try w.print("{d} run {s} while they waited, too few to judge\n", .{ g.samples, units.plural(g.samples, "sample", "samples") });
        } else if (fit >= 0.25) {
            try w.print(
                "in {d:.0}% of {d} samples a waiting rule fitted the free threads and memory: a higher max would have started it earlier\n",
                .{ fit * 100, g.samples },
            );
        } else try w.print("the budget was full in {d:.0}% of {d} samples: a higher max would not help much\n", .{ (1 - fit) * 100, g.samples });
    }
}

const name_max = 30;

fn widen(width: *usize, name: []const u8) void {
    width.* = @max(width.*, @min(units.columns(name), name_max));
}

fn writeSteps(w: *std.Io.Writer, l: *const model.Launch) !void {
    var reused: usize = 0;
    for (l.steps) |s| reused += s.reused;
    try w.writeAll("\nsteps (the latest completed run of every rule");
    if (reused > 0) try w.print("; {d} reused from earlier launches", .{reused});
    try w.writeAll(")\n");
    var sw: usize = "STEP".len;
    for (l.steps) |s| widen(&sw, s.name);
    try w.print("  {f}  RUNS     MEDIAN  CPU USE  THREADS    REQUEST       USED       PEAK    SUGGEST  CHARACTER\n", .{units.field("STEP", sw)});
    for (l.steps) |s| {
        try w.print("  {f} {d:>5} ", .{ units.field(s.name, sw), s.runs });
        if (s.runs == 0) {
            try w.print("{s:>10} {s:>8} {d:>8.0} ", .{ "-", "-", s.threads });
            try units.right(w, 10, units.size, .{s.request_mib});
            try w.print(" {s:>10} {s:>10}", .{ "-", "-" });
        } else {
            try units.right(w, 10, units.duration, .{s.median_s});
            if (s.judged())
                try w.print(" {d:>7.0}% {d:>8.0} ", .{ @min(s.efficiency() * 100, 100), s.threads })
            else
                try w.print(" {s:>8} {d:>8.0} ", .{ "-", s.threads });
            try units.right(w, 10, units.size, .{s.request_mib});
            try w.writeAll(" ");
            if (s.mostlyIdle()) try w.print("{s:>10} {s:>10}", .{ "-", "-" }) else {
                try usedCell(w, s.used_mib, s.used_bound);
                try w.writeAll(" ");
                try units.right(w, 10, units.size, .{s.peak_mib});
            }
        }
        try w.writeAll(" ");
        if (s.sizing.note == .none or s.sizing.note == .idle)
            try w.print("{s:>10}", .{"-"})
        else
            try units.right(w, 10, units.size, .{s.sizing.memory_mib});
        try w.writeAll("  ");
        switch (s.sizing.note) {
            .idle => try w.print("idle: used almost none of its request ({d} of {d} runs); no sizing", .{ s.idle, s.runs }),
            .none => try w.writeAll(if (s.failed_attempts > 0) "no completed run" else "not run"),
            .out_of_memory => try w.print(
                "{d:.0} out-of-memory {s}: the suggestion is at least half again the request it exceeded",
                .{ s.oom_kills, units.plural(s.oom_kills, "kill", "kills") },
            ),
            .measured => {
                try w.writeAll(s.character());
                if (s.request_mib > 2 * s.sizing.memory_mib and s.request_mib - s.sizing.memory_mib >= 256) {
                    try w.writeAll("; requests ");
                    try units.size(w, s.request_mib - s.sizing.memory_mib);
                    try w.writeAll(" more than the suggestion");
                }
                if (s.limit_events > 0 and s.peak_mib >= s.request_mib * 0.99 and s.used_mib < s.request_mib)
                    try w.writeAll("; reached its request through page cache (reclaimed, not killed)");
                if (s.threads > 1 and s.cores < s.threads * 0.5) try w.print("; uses about {d:.1} of {d:.0} threads", .{ s.cores, s.threads });
                if (s.sizing.at_thread_limit) {
                    if (s.threads <= 1)
                        try w.writeAll("; kept its thread busy")
                    else
                        try w.print("; kept all {d:.0} of its threads busy", .{s.threads});
                    try w.writeAll(": it may use more if given them");
                }
            },
        }
        if (s.reused > 0) try w.print("; {d} reused", .{s.reused});
        try w.writeAll("\n");
    }
    try w.writeAll(
        "  USED: the largest resident memory of one process, or the anonymous memory sampled in the cgroup for rules with shared inputs or containers\n",
    );
    try w.writeAll("  PEAK: the memory charged to the rule's cgroup, page cache included; libraries already in memory count in USED only\n");
    for (l.steps) |s| if (s.used_bound) {
        try w.writeAll(bound_note);
        break;
    };
}

const bound_note = "  <=: at most this; a process started from the engine counts the engine's memory, which was larger\n";

fn usedCell(w: *std.Io.Writer, mib: f64, bound: bool) !void {
    if (!bound) return units.right(w, 10, units.size, .{mib});
    var buf: [32]u8 = undefined;
    var cell: std.Io.Writer = .fixed(&buf);
    cell.writeAll("<=") catch {};
    units.size(&cell, mib) catch {};
    try w.print("{s:>10}", .{cell.buffered()});
}

fn writeTime(a: Allocator, w: *std.Io.Writer, l: *const model.Launch) !void {
    const cpu = l.cpu();
    const shares = cpu.all >= 1;
    inline for (.{ .category, .tool }) |by| {
        const list = try l.totals(a, by);
        if (list.len > 0) {
            try w.print("\ntime per {s} (the latest run of every rule)\n", .{@tagName(by)});
            const label = if (by == .category) "CATEGORY" else "TOOL";
            var nw: usize = label.len;
            for (list) |t| widen(&nw, t.name);
            try w.print("  {f}  STEPS  RUNS       WALL        CPU  CPU SHARE\n", .{units.field(label, nw)});
            for (list) |t| {
                try w.print("  {f}  {d:>5} {d:>5} ", .{ units.field(t.name, nw), t.steps, t.runs });
                try units.right(w, 10, units.duration, .{t.wall_s});
                try w.writeAll(" ");
                try units.right(w, 10, units.duration, .{t.cpu_s});
                if (shares) try units.right(w, 11, units.percent, .{ t.cpu_s, cpu.all }) else try w.print("{s:>11}", .{"-"});
                try w.writeAll("\n");
            }
        }
    }
    const samples = try l.sampleRows(a);
    if (samples.len == 0) return;
    try w.writeAll("\nsamples (the latest run of every rule), most CPU time first\n");
    var nw: usize = "SAMPLE".len;
    for (samples) |row| widen(&nw, row.name);
    try w.print("  {f}  STEPS  RUNS       WALL        CPU  SLOWEST STEP\n", .{units.field("SAMPLE", nw)});
    for (samples) |row| {
        try w.print("  {f}  {d:>5} {d:>5} ", .{ units.field(row.name, nw), row.steps, row.runs });
        try units.right(w, 10, units.duration, .{row.wall_s});
        try w.writeAll(" ");
        try units.right(w, 10, units.duration, .{row.cpu_s});
        if (row.slowest) |ri| {
            const r = l.rules[ri];
            try w.print("  {s} ", .{r.labels.step});
            try units.duration(w, r.run.?.wall_s);
            if (l.slow(r)) try w.print("; {d:.1}x the step's median", .{r.run.?.wall_s / l.steps[r.step].median_s});
        }
        try w.writeAll("\n");
    }
}

fn writeShared(w: *std.Io.Writer, l: *const model.Launch) !void {
    if (l.shared().len == 0) return;
    try w.writeAll("\nshared inputs\n");
    var nw: usize = "NAME".len;
    for (l.shared()) |s| widen(&nw, s.name);
    try w.print("  {f}  TYPE     STARTS  USERS       LOAD       HELD     MEMORY       PEAK    SUGGEST\n", .{units.field("NAME", nw)});
    for (l.shared()) |s| {
        const peak: f64 = if (s.memory_peak) |p| @as(f64, @floatFromInt(p)) / 1048576.0 else 0;
        try w.print("  {f}  {s:<8} {d:>6} {d:>6} ", .{
            units.field(s.name, nw),
            if (s.service) "service" else "mapped",
            s.starts,
            s.users.items.len,
        });
        try units.right(w, 10, units.duration, .{s.load_s});
        try w.writeAll(" ");
        try units.right(w, 10, units.duration, .{s.held_s});
        try w.writeAll(" ");
        try units.right(w, 10, units.size, .{s.declared_mib});
        try w.writeAll(" ");
        if (peak > 0) try units.right(w, 10, units.size, .{peak}) else try w.print("{s:>10}", .{"-"});
        if (s.service and peak > 0) {
            const suggest = @ceil(peak * 1.05 / 64.0) * 64.0;
            try w.writeAll(" ");
            try units.right(w, 10, units.size, .{suggest});
            if (s.declared_mib > suggest * 1.5 and s.declared_mib - suggest >= 256) {
                try w.writeAll("  declares ");
                try units.size(w, s.declared_mib - suggest);
                try w.writeAll(" more than the suggestion");
            }
            if (peak >= s.declared_mib * 0.95) try w.writeAll("  held almost all of its memory");
        } else try w.print(" {s:>10}", .{"-"});
        if (s.starts > 1) try w.print("  loaded {d} times", .{s.starts});
        if (s.failed) try w.writeAll("  failed");
        try w.writeAll("\n");
    }
}

fn writeUtilization(w: *std.Io.Writer, l: *const model.Launch) !void {
    try w.writeAll("\nuse of the budget while rules ran (run samples every 5 s)\n");
    const samples = l.usage();
    if (samples.len == 0) return w.writeAll("  no samples: the run was shorter than one interval, or its engine did not record them\n");
    var threads: f64 = 0;
    var memory: f64 = 0;
    var cores: f64 = 0;
    var cores_n: f64 = 0;
    var in_use: f64 = 0;
    for (samples) |s| {
        threads += s.threads_reserved;
        memory += s.memory_reserved_mib;
        if (s.cpu_cores) |c| {
            cores += c;
            cores_n += 1;
        }
        if (s.memory_current) |m| in_use = @max(in_use, @as(f64, @floatFromInt(m)) / 1048576.0);
    }
    const n: f64 = @floatFromInt(samples.len);
    try w.print("  threads reserved {d:.1} of {d:.0} on average", .{ threads / n, l.max_threads });
    if (cores_n > 0) try w.print("; CPU cores in use {d:.1} on average", .{cores / cores_n});
    try w.writeAll("\n  memory reserved ");
    try units.size(w, memory / n);
    try w.writeAll(" of ");
    try units.size(w, l.max_memory_mib);
    try w.writeAll(" on average");
    if (in_use > 0) {
        try w.writeAll("; the run's memory in use, page cache included, peaked at ");
        try units.size(w, in_use);
    }
    try w.writeAll("\n");
}

// --- Methods ---

pub const Source = struct { name: []const u8, version: []const u8 = "", sha256: []const u8 = "", rules: usize = 0 };

pub const Tally = struct { name: []const u8, rules: usize = 0 };

pub const Tool = struct {
    tool: []const u8,
    version: ?[]const u8,
    version_command: ?[]const u8,
    container: ?[]const u8,
    image: ?[]const u8,
    image_digests: []const []const u8 = &.{},
    steps: []const []const u8,
    rules: usize,

    fn made(t: *const Tool, r: Made) bool {
        return eql(u8, t.tool, r.tool) and sameText(t.image, r.image) and sameText(t.version_command, r.version_command);
    }

    fn add(t: *Tool, a: Allocator, r: Made) !void {
        t.rules += 1;
        if (t.version == null) t.version = r.version;
        if (t.image_digests.len == 0) t.image_digests = r.image_digests;
        for (t.steps) |s| if (eql(u8, s, r.step)) return;
        t.steps = try std.mem.concat(a, []const u8, &.{ t.steps, &.{r.step} });
    }
};

fn sameText(x: ?[]const u8, y: ?[]const u8) bool {
    return eql(u8, x orelse return y == null, y orelse return false);
}

pub const StepUse = struct {
    step: []const u8,
    rules: usize,
    tool: []const u8,
    threads_min: ?f64 = null,
    threads_max: ?f64 = null,
    memory_mib_min: ?f64 = null,
    memory_mib_max: ?f64 = null,
    example: []const u8,
    command: []const u8,

    fn add(s: *StepUse, r: Made) void {
        s.rules += 1;
        if (r.threads) |t| {
            s.threads_min = @min(s.threads_min orelse t, t);
            s.threads_max = @max(s.threads_max orelse t, t);
        }
        if (r.memory_mib) |m| {
            s.memory_mib_min = @min(s.memory_mib_min orelse m, m);
            s.memory_mib_max = @max(s.memory_mib_max orelse m, m);
        }
        if (!std.mem.lessThan(u8, r.name, s.example)) return;
        s.example = r.name;
        s.command = r.shell;
        s.tool = r.tool;
    }
};

pub const Methods = struct {
    workdir: []const u8,
    rules: usize,
    first_finished: []const u8,
    last_finished: []const u8,
    workflows: []const Source,
    engines: []const Tally,
    launches: []const Tally,
    tools: []const Tool,
    steps: []const StepUse,
};

const Made = struct {
    name: []const u8,
    step: []const u8,
    tool: []const u8,
    threads: ?f64,
    memory_mib: ?f64,
    container: ?[]const u8,
    image: ?[]const u8,
    image_digests: []const []const u8,
    version_command: ?[]const u8,
    version: ?[]const u8,
    shell: []const u8,
    finished: []const u8,
    launch: *const MadeIn,
};

const MadeIn = struct {
    id: []const u8,
    engine: []const u8 = "",
    workflow_name: []const u8 = "",
    workflow_version: []const u8 = "",
    workflow_sha256: []const u8 = "",
    versions: ?Value = null,
};

fn readRecord(gpa: Allocator, a: Allocator, path: []const u8) !?Value {
    const bytes = sys.readFile(gpa, path) catch |err| return if (err == error.OutOfMemory) err else null;
    defer gpa.free(bytes);
    const v = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.debug.print("kanit: {s} is not valid JSON; its fields are left out\n", .{path});
        return null;
    };
    if (fields.newer(v, records.record_version)) {
        std.debug.print("kanit: {s} was written by a newer kanit; its fields are left out\n", .{path});
        return null;
    }
    return v;
}

fn str(v: ?Value, key: []const u8) []const u8 {
    return fields.str(v orelse return "", key) orelse "";
}

fn digestsOf(a: Allocator, record: ?Value) ![]const []const u8 {
    const list = get(record orelse return &.{}, "image_digests") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (list.array.items) |x| if (x == .string) try out.append(a, x.string);
    return out.items;
}

fn toolVersion(l: *const MadeIn, command: []const u8, image: ?[]const u8) ?[]const u8 {
    const top = l.versions orelse return null;
    const list = if (top == .object) (fields.get(top, "commands") orelse return null) else top;
    if (list != .array) return null;
    for (list.array.items) |e| {
        if (!eql(u8, str(e, "command"), command)) continue;
        const img = fields.nonEmpty(e, "image");
        const same = if (img) |x| (image != null and eql(u8, x, image.?)) else image == null;
        if (!same) continue;
        if (fields.int(e, "exit_code") != 0) return null;
        const line = logging.printable(logging.firstLine(str(e, "output")));
        return if (line.len > 0) line else null;
    }
    return null;
}

fn tallySource(a: Allocator, list: *std.ArrayList(Source), s: Source) !void {
    for (list.items) |*x| if (eql(u8, x.name, s.name) and eql(u8, x.version, s.version) and eql(u8, x.sha256, s.sha256)) {
        x.rules += 1;
        return;
    };
    var n = s;
    n.rules = 1;
    try list.append(a, n);
}

fn tally(a: Allocator, list: *std.ArrayList(Tally), name: []const u8) !void {
    for (list.items) |*x| if (eql(u8, x.name, name)) {
        x.rules += 1;
        return;
    };
    try list.append(a, .{ .name = name, .rules = 1 });
}

const WorkflowName = struct { name: []const u8 = "", version: []const u8 = "" };

fn snapshotName(gpa: Allocator, a: Allocator, launch_dir: []const u8) !WorkflowName {
    const bytes = sys.readFile(gpa, try std.fs.path.join(a, &.{ launch_dir, "workflow" })) catch |err|
        return if (err == error.OutOfMemory) err else .{};
    defer gpa.free(bytes);
    const doc = toml.parseSlice(gpa, bytes, null) catch |err| return if (err == error.OutOfMemory) err else .{};
    defer toml.deinit(doc, gpa);
    const meta = switch (doc.get("workflow") orelse return .{}) {
        .table => |t| t,
        else => return .{},
    };
    var out: WorkflowName = .{};
    if (meta.get("name")) |v| if (v == .string) {
        out.name = try a.dupe(u8, v.string);
    };
    if (meta.get("version")) |v| if (v == .string) {
        out.version = try a.dupe(u8, v.string);
    };
    return out;
}

pub fn collectMethods(gpa: Allocator, a: Allocator, root: []const u8) !Methods {
    const rules = try recordedRules(gpa, a, root);
    var workflows: std.ArrayList(Source) = .empty;
    var engines: std.ArrayList(Tally) = .empty;
    var launches: std.ArrayList(Tally) = .empty;
    var tools: std.ArrayList(Tool) = .empty;
    var steps: std.ArrayList(StepUse) = .empty;
    for (rules) |r| {
        try tallySource(a, &workflows, .{ .name = r.launch.workflow_name, .version = r.launch.workflow_version, .sha256 = r.launch.workflow_sha256 });
        try tally(a, &engines, r.launch.engine);
        try tally(a, &launches, r.launch.id);
        const step = for (steps.items) |*s| {
            if (eql(u8, s.step, r.step)) break s;
        } else added: {
            try steps.append(a, .{ .step = r.step, .rules = 0, .tool = r.tool, .example = r.name, .command = r.shell });
            break :added &steps.items[steps.items.len - 1];
        };
        step.add(r);
        const tool = for (tools.items) |*t| {
            if (t.made(r)) break t;
        } else added: {
            try tools.append(a, .{
                .tool = r.tool,
                .version = null,
                .version_command = r.version_command,
                .container = r.container,
                .image = r.image,
                .steps = &.{},
                .rules = 0,
            });
            break :added &tools.items[tools.items.len - 1];
        };
        try tool.add(a, r);
    }
    return .{
        .workdir = root,
        .rules = rules.len,
        .first_finished = for (rules) |r| {
            if (r.finished.len > 0) break r.finished;
        } else "",
        .last_finished = if (rules.len > 0) rules[rules.len - 1].finished else "",
        .workflows = workflows.items,
        .engines = engines.items,
        .launches = launches.items,
        .tools = tools.items,
        .steps = steps.items,
    };
}

fn recordedRules(gpa: Allocator, a: Allocator, root: []const u8) ![]const Made {
    var st = try state.load(gpa, try records.recordsDir(a, root));
    defer st.deinit();
    var launches: std.StringArrayHashMapUnmanaged(*const MadeIn) = .empty;
    var rules: std.ArrayList(Made) = .empty;
    for (st.data.rules.map.keys(), st.data.rules.map.values()) |name, e| {
        const attempts = std.fs.path.dirname(std.fs.path.dirname(e.attempt) orelse continue) orelse continue;
        const launch_dir = std.fs.path.dirname(attempts) orelse continue;
        const gop = try launches.getOrPut(a, launch_dir);
        if (!gop.found_existing) {
            gop.key_ptr.* = try a.dupe(u8, launch_dir);
            gop.value_ptr.* = try readLaunch(gpa, a, launch_dir);
        }
        try rules.append(a, try readMade(gpa, a, name, e, gop.value_ptr.*));
    }
    std.mem.sort(Made, rules.items, {}, struct {
        fn lt(_: void, x: Made, y: Made) bool {
            const o = std.mem.order(u8, x.finished, y.finished);
            return o == .lt or (o == .eq and std.mem.lessThan(u8, x.name, y.name));
        }
    }.lt);
    return rules.items;
}

fn readLaunch(gpa: Allocator, a: Allocator, launch_dir: []const u8) !*const MadeIn {
    const info = try readRecord(gpa, a, try std.fs.path.join(a, &.{ launch_dir, "launch.json" }));
    const named = info != null and get(info.?, "workflow_name") != null;
    const names: WorkflowName = if (named)
        .{ .name = str(info, "workflow_name"), .version = str(info, "workflow_version") }
    else
        try snapshotName(gpa, a, launch_dir);
    const l = try a.create(MadeIn);
    l.* = .{
        .id = try a.dupe(u8, std.fs.path.basename(launch_dir)),
        .engine = str(info, "engine"),
        .workflow_name = names.name,
        .workflow_version = names.version,
        .workflow_sha256 = str(info, "workflow_sha256"),
        .versions = try readRecord(gpa, a, try std.fs.path.join(a, &.{ launch_dir, "versions.json" })),
    };
    return l;
}

fn readMade(gpa: Allocator, a: Allocator, name: []const u8, e: state.Entry, l: *const MadeIn) !Made {
    const record = try readRecord(gpa, a, try std.fs.path.join(a, &.{ e.attempt, "record.json" }));
    const request = try readRecord(gpa, a, try std.fs.path.join(a, &.{ e.attempt, "request.json" }));
    const labels = if (record) |r| get(r, "labels") else null;
    const asked = if (record) |r| get(r, "request") else null;
    const needs = asked orelse request;
    const image = fields.nonEmpty(record, "image");
    const command = fields.nonEmpty(record, "version");
    return .{
        .name = try a.dupe(u8, name),
        .step = if (str(labels, "step").len > 0) str(labels, "step") else try a.dupe(u8, name),
        .tool = str(labels, "tool"),
        .threads = if (needs) |n| fields.float(n, "threads") else null,
        .memory_mib = if (needs) |n| fields.float(n, "memory_mib") else null,
        .container = fields.nonEmpty(asked, "container"),
        .image = image,
        .image_digests = try digestsOf(a, record),
        .version_command = command,
        .version = if (command) |c| toolVersion(l, c, image) else null,
        .shell = str(request, "shell"),
        .finished = try a.dupe(u8, e.finished),
        .launch = l,
    };
}

pub fn writeMethodsJson(w: *std.Io.Writer, m: Methods) !void {
    try w.print("{f}\n", .{std.json.fmt(m, .{ .whitespace = .indent_2 })});
}

pub fn writeMethods(w: *std.Io.Writer, m: Methods) !void {
    try w.print("Results in {s}: ", .{m.workdir});
    try units.count(w, m.rules, "rule", "rules");
    try w.print(", finished from {s} to {s}\n", .{ m.first_finished, m.last_finished });

    try w.writeAll("\nworkflow\n");
    for (m.workflows) |s| {
        try w.print("  {s}", .{if (s.name.len > 0) s.name else "(unnamed)"});
        if (s.version.len > 0) try w.print(" {s}", .{s.version});
        if (s.sha256.len > 0) try w.print(", file sha256:{s}", .{s.sha256});
        try writeRules(w, s.rules, m.workflows.len);
    }
    try w.writeAll("engine\n");
    for (m.engines) |s| {
        try w.print("  {s}", .{if (s.name.len > 0) s.name else "(not recorded)"});
        try writeRules(w, s.rules, m.engines.len);
    }
    try w.writeAll("launches\n");
    for (m.launches) |s| {
        try w.print("  {s}", .{s.name});
        try writeRules(w, s.rules, m.launches.len);
    }

    try w.writeAll("\ntools\n");
    var unversioned: usize = 0;
    for (m.tools) |t| {
        try w.print("  {s}", .{if (t.tool.len > 0) t.tool else "(no tool label)"});
        if (t.version) |v| try w.print(": {s}", .{v});
        try w.writeAll("\n");
        if (t.container) |c| {
            try w.print("    image    {s}\n", .{c});
            for (t.image_digests) |d| try w.print("    digest   {s}\n", .{d});
            if (t.image) |id| try w.print("             sha256:{s}\n", .{id});
        } else try w.writeAll("    host\n");
        if (t.version_command) |c| {
            try w.print("    version  {s}", .{c});
            if (t.version == null) try w.writeAll(" (no version recorded)");
            try w.writeAll("\n");
        } else if (t.tool.len > 0) unversioned += 1;
        try w.writeAll("    steps    ");
        for (t.steps, 0..) |s, k| try w.print("{s}{s}", .{ if (k == 0) "" else ", ", s });
        try w.print(" (", .{});
        try units.count(w, t.rules, "rule", "rules");
        try w.writeAll(")\n");
    }

    try w.writeAll("\nsteps\n");
    for (m.steps) |s| {
        try w.print("  {s}: ", .{s.step});
        try units.count(w, s.rules, "rule", "rules");
        if (s.threads_min) |t_lo| {
            try w.writeAll(", ");
            try writeRange(w, t_lo, s.threads_max.?, false);
            try w.writeAll(if (s.threads_max.? == 1) " thread" else " threads");
            if (s.memory_mib_min) |m_lo| {
                try w.writeAll(" and ");
                try writeRange(w, m_lo, s.memory_mib_max.?, true);
            }
            try w.writeAll(if (s.rules == 1) "\n" else " each\n");
        } else try w.writeAll(", request not recorded\n");
        try w.print("    {s}: ", .{s.example});
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, s.command, " \n"), '\n');
        var k: usize = 0;
        while (lines.next()) |line| : (k += 1) try w.print("{s}{s}\n", .{ if (k == 0) "" else "      ", line });
    }
    if (unversioned > 0) {
        try w.writeAll("\n");
        try units.count(w, unversioned, "tool has", "tools have");
        try w.print(
            " no version command: give {s} rules `version`, such as \"STAR --version\", and the next launch that runs them records it.\n",
            .{units.plural(unversioned, "its", "their")},
        );
    }
}

fn writeRules(w: *std.Io.Writer, rules: usize, of: usize) !void {
    if (of > 1) {
        try w.writeAll(" (");
        try units.count(w, rules, "rule", "rules");
        try w.writeAll(")");
    }
    try w.writeAll("\n");
}

fn writeRange(w: *std.Io.Writer, lo: f64, hi: f64, mib: bool) !void {
    if (mib) try units.size(w, lo) else try w.print("{d}", .{lo});
    if (hi == lo) return;
    try w.writeAll(" to ");
    if (mib) try units.size(w, hi) else try w.print("{d}", .{hi});
}
