//! Commands that look at a launch from outside its engine: `watch`, `status`,
//! `wait` and `logs`. They read its tracker, its attempt files and the cgroup
//! counters of running rules, and write nothing.
//!
//! `wait` follows the lock of the working directory. An engine takes it before its
//! launch has a folder and keeps it until its last record is written, so a launch
//! that is starting is waited for, and the next can start when the wait is over.
//! Without a name the first launch seen running counts, even if another follows at
//! once; one without a summary that gives way to a newer one had died before.
//!
//! `logs` prints the newest attempt in the newest launch that ran the rule, else
//! the one `state.json` names, and without a rule the failed attempts of a launch.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const records = @import("records.zig");
const cgroup = @import("cgroup.zig");
const tui = @import("tui.zig");
const model = @import("model.zig");
const units = @import("units.zig");
const fields = @import("fields.zig");
const tracker = @import("tracker.zig");
const summary = @import("summary.zig");
const logging = @import("log.zig");
const Allocator = std.mem.Allocator;
const Tracker = tracker.Tracker;
const Status = tracker.Status;
const str = fields.str;
const int = fields.int;
const get = fields.get;
const float = fields.float;
const state = @import("state.zig");

fn seconds(ns: i128) f64 {
    return @as(f64, @floatFromInt(@max(ns, 0))) / 1e9;
}

pub fn findLaunch(gpa: Allocator, a: Allocator, root: []const u8, launch: ?[]const u8) !?[]const u8 {
    const rec = try records.recordsDir(a, root);
    if (launch) |id| {
        const dir = try std.fs.path.join(a, &.{ rec, "launches", id });
        if (sys.exists(gpa, dir)) return dir;
        std.debug.print("kanit: no launch {s} recorded in {s}\n", .{ id, rec });
        return null;
    }
    return (try records.latestLaunch(gpa, a, rec)) orelse {
        std.debug.print("kanit: no launch recorded in {s}; kanit run starts one\n", .{rec});
        return null;
    };
}

pub fn watch(gpa: Allocator, io: std.Io, dir: []const u8, once: bool, interval_ms: u64, style: logging.Style) !bool {
    var tr = try Tracker.init(gpa, dir);
    defer tr.deinit();
    var late: tui.Late = .{};
    defer late.deinit();
    late.read(gpa, &tr, dir);
    if (!once and sys.isTerminal(0) and sys.isTerminal(1)) return tui.run(gpa, &tr, &late, interval_ms, style.color, style.marks);
    const tty = sys.isTerminal(1);
    var obuf: [16384]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &obuf);
    while (true) {
        _ = try tr.update();
        late.read(gpa, &tr, dir);
        var alive = tr.finished or records.launchActive(gpa, dir);
        if (!alive) alive = (try tr.update()) and tr.finished;
        if (tty and !once) try out.interface.writeAll("\x1b[H\x1b[2J");
        if (!alive) tr.markUnfinished();
        try tui.snapshot(gpa, &out.interface, &tr, &late.links, if (style.cols > 0) style.cols else 120, style.color, style.marks, sys.realNs());
        try out.interface.flush();
        if (!alive) {
            std.debug.print("kanit: launch {s} did not finish: its engine ended without recording its end\n", .{std.fs.path.basename(dir)});
            return false;
        }
        if (once or tr.finished) return true;
        const ts: linux.timespec = .{ .sec = @intCast(interval_ms / 1000), .nsec = @intCast((interval_ms % 1000) * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
    }
}

pub fn history(gpa: Allocator, w: *std.Io.Writer, root: []const u8, n: usize, json: bool) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rec = try records.recordsDir(a, root);
    const names = try records.launchNames(gpa, a, rec);
    const Row = struct {
        launch: []const u8,
        status: []const u8,
        elapsed_s: ?f64 = null,
        completed: u64 = 0,
        reused: u64 = 0,
        failed: u64 = 0,
        blocked: u64 = 0,
        cancelled: u64 = 0,
        @"error": ?[]const u8 = null,
    };
    var rows: std.ArrayList(Row) = .empty;
    var i = names.len;
    const live = records.running(gpa, rec);
    while (i > 0 and rows.items.len < n) {
        i -= 1;
        const path = try std.fs.path.join(a, &.{ rec, "launches", names[i], "summary.json" });
        const text = sys.readFile(gpa, path) catch {
            try rows.append(a, .{ .launch = names[i], .status = if (live and i == names.len - 1) "running" else "unfinished" });
            continue;
        };
        defer gpa.free(text);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => std.json.Value{ .null = {} },
        };
        if (v != .object) {
            try rows.append(a, .{ .launch = names[i], .status = "unreadable" });
            continue;
        }
        const counts = if (v.object.get("counts")) |c| c else std.json.Value{ .null = {} };
        const cnt = struct {
            fn of(c: std.json.Value, k: []const u8) u64 {
                return if (c == .object) (if (c.object.get(k)) |x| (if (x == .integer and x.integer > 0) @intCast(x.integer) else 0) else 0) else 0;
            }
        }.of;
        try rows.append(a, .{
            .launch = names[i],
            .status = try a.dupe(u8, str(v, "status") orelse "?"),
            .elapsed_s = float(v, "elapsed_s") orelse 0,
            .completed = cnt(counts, "completed"),
            .reused = cnt(counts, "reused"),
            .failed = cnt(counts, "failed"),
            .blocked = cnt(counts, "blocked"),
            .cancelled = cnt(counts, "cancelled") + cnt(counts, "not_started"),
            .@"error" = if (str(v, "error")) |e| try a.dupe(u8, e) else null,
        });
    }
    if (json) {
        try w.print("{f}\n", .{std.json.fmt(rows.items, .{})});
        return;
    }
    try w.print("{s:<30} {s:<13} {s:>8} {s:>10} {s:>7} {s:>7} {s:>8} {s:>10}\n", .{ "LAUNCH", "STATUS", "ELAPSED", "COMPLETED", "REUSED", "FAILED", "BLOCKED", "CANCELLED" });
    for (rows.items) |r| {
        if (r.elapsed_s == null) {
            try w.print("{s:<30} {s}\n", .{ r.launch, r.status });
            continue;
        }
        try w.print("{s:<30} {s:<13} ", .{ r.launch, r.status });
        try units.right(w, 8, units.duration, .{r.elapsed_s.?});
        try w.print(" {d:>10} {d:>7} {d:>7} {d:>8} {d:>10}", .{ r.completed, r.reused, r.failed, r.blocked, r.cancelled });
        if (r.@"error") |e| try w.print("  {s}", .{sys.utf8Prefix(e, 100)});
        try w.writeAll("\n");
    }
}

pub fn status(gpa: Allocator, io: std.Io, dir: []const u8, human: bool, style: logging.Style) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (human) {
        var buf: [16384]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(io, &buf);
        try summary.write(gpa, &out.interface, dir, style);
        try out.interface.flush();
        return sys.exists(gpa, try std.fs.path.join(a, &.{ dir, "summary.json" })) or records.launchActive(gpa, dir);
    }
    const text = sys.readFile(gpa, try std.fs.path.join(a, &.{ dir, "summary.json" })) catch |err| switch (err) {
        error.FileNotFound => {
            const active = records.launchActive(gpa, dir);
            if (!active) std.debug.print("kanit: launch {s} did not finish: its engine ended without recording its end\n", .{std.fs.path.basename(dir)});
            return try runningJson(gpa, dir, if (active) "running" else "unfinished") and active;
        },
        else => return err,
    };
    defer gpa.free(text);
    _ = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            std.debug.print("kanit: {s}/summary.json is not valid JSON, so the launch's result cannot be shown; its events and attempt records remain\n", .{dir});
            return false;
        },
    };
    try sys.writeAll(1, text);
    return true;
}

fn runningJson(gpa: Allocator, dir: []const u8, status_text: []const u8) !bool {
    var tr = try Tracker.init(gpa, dir);
    defer tr.deinit();
    _ = try tr.update();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Failure = struct { rule: []const u8, status: []const u8, reason: []const u8, stderr: ?[]const u8, diagnostics: []const []const u8 };
    const ChangedOutput = struct { rule: []const u8, path: []const u8 };
    var failures: std.ArrayList(Failure) = .empty;
    for (tr.rules.items) |r| switch (r.status) {
        .failed, .blocked, .cancelled => try failures.append(a, .{
            .rule = r.name,
            .status = @tagName(r.status),
            .reason = r.reason,
            .stderr = if (r.dir.len > 0) try std.fs.path.join(a, &.{ r.dir, "stderr.log" }) else null,
            .diagnostics = if (r.dir.len > 0) try records.keptDiagnostics(gpa, a, r.dir) else &.{},
        }),
        else => {},
    };
    const waiting = tr.count(.waiting) + tr.count(.retrying);
    const pending = tr.count(.pending);
    const doc = .{
        .v = @as(u32, records.record_version),
        .engine = tr.engine,
        .engine_key = tr.engine_key,
        .launch = std.fs.path.basename(dir),
        .status = status_text,
        .exit_status = @as(?u8, null),
        .counts = .{
            .completed = tr.count(.completed),
            .reused = tr.count(.reused),
            .failed = tr.count(.failed),
            .blocked = tr.count(.blocked),
            .cancelled = tr.count(.cancelled),
            .not_started = waiting + pending,
            .running = tr.count(.running) + tr.count(.cancelling),
            .waiting = waiting,
            .pending = pending,
        },
        .selected = tr.selected,
        .elapsed_s = if (tr.started_ns > 0) seconds((if (std.mem.eql(u8, status_text, "running")) sys.realNs() else tr.last_ns) - tr.started_ns) else 0,
        .finished = @as(?[]const u8, null),
        .@"error" = @as(?[]const u8, null),
        .engine_cost = @as(?u8, null),
        .launch_dir = dir,
        .failures = failures.items,
        .changed_outputs = @as([]const ChangedOutput, &.{}),
        .previous_bytes = tr.previous_bytes,
    };
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try w.writer.print("{f}\n", .{std.json.fmt(doc, .{})});
    try sys.writeAll(1, w.written());
    return true;
}

// --- Waiting ---

pub const out_of_time = 124;
const pause_ns = 200 * std.time.ns_per_ms;

pub const Awaited = union(enum) { ended: []const u8, running: ?[]const u8, none };

pub fn awaitEnd(gpa: Allocator, a: Allocator, rec: []const u8, named: ?[]const u8, timeout_s: ?u64) !Awaited {
    const until: ?i128 = if (timeout_s) |s| sys.monoNs() + @as(i128, s) * std.time.ns_per_s else null;
    var turn = std.heap.ArenaAllocator.init(gpa);
    defer turn.deinit();
    var seen: ?[]const u8 = null;
    while (true) {
        _ = turn.reset(.retain_capacity);
        const newest = try records.latestLaunch(gpa, turn.allocator(), rec);
        const busy = records.running(gpa, rec);
        const open = busy and (named == null or (newest != null and sameLaunch(newest.?, named.?)));
        if (seen) |dir| if (!sameLaunch(newest orelse "", dir)) {
            if (try hasSummary(gpa, dir)) return .{ .ended = dir };
            seen = null;
        };
        if (!open) {
            if (named) |dir| return .{ .ended = dir };
            return if (newest) |dir| .{ .ended = try a.dupe(u8, dir) } else .none;
        }
        if (seen == null) if (newest) |dir| if (!try hasSummary(gpa, dir)) {
            seen = try a.dupe(u8, dir);
        };
        const left = if (until) |t| t - sys.monoNs() else pause_ns;
        if (left <= 0) return .{ .running = named orelse seen };
        const ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(@min(left, pause_ns)) };
        _ = linux.nanosleep(&ts, null);
    }
}

fn sameLaunch(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(x), std.fs.path.basename(y));
}

fn hasSummary(gpa: Allocator, dir: []const u8) !bool {
    const path = try std.fs.path.join(gpa, &.{ dir, "summary.json" });
    defer gpa.free(path);
    return sys.exists(gpa, path);
}

pub fn exitStatus(gpa: Allocator, dir: []const u8) !?u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = sys.readFile(gpa, try std.fs.path.join(a, &.{ dir, "summary.json" })) catch |err| return if (err == error.OutOfMemory) err else null;
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return if (err == error.OutOfMemory) err else null;
    if (fields.int(v, "exit_status")) |code| return switch (code) {
        0, 2, 130 => @intCast(code),
        else => 1,
    };
    const outcome = fields.str(v, "status") orelse return null;
    const counts = fields.get(v, "counts") orelse std.json.Value{ .null = {} };
    if (std.mem.eql(u8, outcome, "completed")) return 0;
    if (std.mem.eql(u8, outcome, "interrupted")) return 130;
    if (std.mem.eql(u8, outcome, "stopped")) for ([_][]const u8{ "failed", "blocked", "not_started" }) |k| {
        if ((fields.int(counts, k) orelse 0) > 0) break;
    } else return 0;
    return 1;
}

// --- Output of an attempt ---

pub const Stream = enum { both, stdout, stderr };

pub const LogOptions = struct {
    launch: ?[]const u8 = null,
    attempt: ?u32 = null,
    stream: Stream = .both,
    follow: bool = false,
    lines: ?usize = null,
};

pub const Heading = struct {
    word: []const u8,
    color: bool = false,
    always: bool = false,
};

pub fn findAttempt(gpa: Allocator, a: Allocator, root: []const u8, rule: []const u8, opts: LogOptions) !?[]const u8 {
    const rec = try records.recordsDir(a, root);
    const launches = if (opts.launch) |id| try a.dupe([]const u8, &.{id}) else try records.launchNames(gpa, a, rec);
    var i = launches.len;
    while (i > 0) {
        i -= 1;
        for (try records.attemptDirs(gpa, a, try std.fs.path.join(a, &.{ rec, "launches", launches[i] }), true)) |dirs| {
            const rule_dir = try std.fs.path.join(a, &.{ dirs, rule });
            if (!sys.exists(gpa, rule_dir)) continue;
            if (opts.attempt) |n| {
                const dir = try std.fmt.allocPrint(a, "{s}/{d:0>3}", .{ rule_dir, n });
                return if (sys.exists(gpa, dir)) dir else null;
            }
            const numbers = (try records.attemptNames(gpa, a, rule_dir)) orelse continue;
            if (numbers.len > 0) return try std.fs.path.join(a, &.{ rule_dir, numbers[numbers.len - 1] });
        }
    }
    if (opts.launch != null) return null;
    var st = try state.load(gpa, rec);
    defer st.deinit();
    const e = st.data.rules.map.get(rule) orelse return null;
    return if (sys.exists(gpa, e.attempt)) try a.dupe(u8, e.attempt) else null;
}

pub fn awaitAttempt(gpa: Allocator, a: Allocator, root: []const u8, rule: []const u8) !?[]const u8 {
    const rec = try records.recordsDir(a, root);
    const launch = (try records.latestLaunch(gpa, a, rec)) orelse return null;
    var tr = try Tracker.init(gpa, launch);
    defer tr.deinit();
    while (records.launchActive(gpa, launch)) {
        _ = try tr.update();
        if (tr.started_ns != 0) {
            const i = tr.index.get(rule) orelse return null;
            const r = tr.rules.items[i];
            if (r.dir.len > 0) return try a.dupe(u8, r.dir);
            if (r.status != .pending and r.status != .waiting) return null;
        }
        const ts: linux.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
    return null;
}

fn endOf(gpa: Allocator, a: Allocator, dir: []const u8) []const u8 {
    const text = sys.readFile(gpa, std.fs.path.join(a, &.{ dir, "record.json" }) catch return "running") catch return "running";
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .allocate = .alloc_always }) catch return "unreadable record";
    const ended = a.dupe(u8, fields.str(v, "status") orelse "?") catch return "?";
    const reason = fields.str(v, "reason") orelse "";
    for ([_][]const u8{ "timed out", "out of memory" }) |kind| if (std.mem.startsWith(u8, reason, kind))
        return std.fmt.allocPrint(a, "{s}, {s}", .{ ended, kind }) catch ended;
    if (fields.int(v, "exit_code")) |c| if (c != 0) return std.fmt.allocPrint(a, "{s}, exit {d}", .{ ended, c }) catch ended;
    if (fields.int(v, "signal")) |n| return std.fmt.allocPrint(a, "{s}, signal {d}", .{ ended, n }) catch ended;
    return ended;
}

fn writeHeading(gpa: Allocator, a: Allocator, w: *std.Io.Writer, h: Heading, what: []const u8, dir: []const u8, path: []const u8) !void {
    const size: ?u64 = if (sys.stat(gpa, path) catch null) |id| id.size else null;
    const number = std.fs.path.basename(dir);
    const attempt = std.fmt.parseInt(u32, number, 10) catch 0;
    try w.print("{s}{s}  {s}  attempt {d}  {s}  ", .{ if (h.color) "\x1b[1m" else "", what, h.word, attempt, endOf(gpa, a, dir) });
    if (size) |n| {
        if (n == 0) try w.writeAll("(empty)") else try units.bytes(w, n);
    } else try w.writeAll("(none)");
    try w.print("{s}\n", .{if (h.color) "\x1b[0m" else ""});
}

pub fn showAttempt(gpa: Allocator, a: Allocator, w: *std.Io.Writer, dir: []const u8, opts: LogOptions, h: Heading) !void {
    const names: []const []const u8 = switch (opts.stream) {
        .both => &.{ "stdout.log", "stderr.log" },
        .stdout => &.{"stdout.log"},
        .stderr => &.{"stderr.log"},
    };
    if (!opts.follow) {
        for (names) |n| {
            const path = try std.fs.path.join(a, &.{ dir, n });
            if (opts.stream == .both or h.always) try writeHeading(gpa, a, w, h, n[0..6], dir, path);
            _ = try copyFrom(gpa, w, path, try startOffset(gpa, path, opts.lines));
        }
        if (opts.stream == .both) try writeDiagnostics(gpa, a, w, dir, h);
        return;
    }
    var offsets = [_]u64{ 0, 0 };
    const record = try std.fs.path.join(a, &.{ dir, "record.json" });
    var paths: [2][]const u8 = undefined;
    for (names, 0..) |n, k| {
        paths[k] = try std.fs.path.join(a, &.{ dir, n });
        offsets[k] = try startOffset(gpa, paths[k], opts.lines);
    }
    const launch_dir = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(dir) orelse dir) orelse dir) orelse dir;
    while (true) {
        const done = sys.exists(gpa, record) or !records.launchActive(gpa, launch_dir);
        for (names, 0..) |_, k| offsets[k] = try copyFrom(gpa, w, paths[k], offsets[k]);
        try w.flush();
        if (done) {
            if (opts.stream == .both) try writeDiagnostics(gpa, a, w, dir, h);
            return;
        }
        const ts: linux.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
}

fn writeDiagnostics(gpa: Allocator, a: Allocator, w: *std.Io.Writer, dir: []const u8, h: Heading) !void {
    const base = try std.fs.path.join(a, &.{ dir, "diagnostics" });
    for (try records.keptDiagnostics(gpa, a, dir)) |p| {
        const name = if (std.mem.startsWith(u8, p, base) and p.len > base.len + 1) p[base.len + 1 ..] else p;
        try writeHeading(gpa, a, w, h, try std.fmt.allocPrint(a, "diagnostics {s}", .{name}), dir, p);
        _ = try copyFrom(gpa, w, p, 0);
    }
}

fn startOffset(gpa: Allocator, path: []const u8, lines: ?usize) !u64 {
    const n = lines orelse return 0;
    const fd = sys.openRead(gpa, path) catch return 0;
    defer sys.close(fd);
    const size = (try sys.statFd(fd)).size;
    if (n == 0) return size;
    var end = size;
    var seen: usize = 0;
    var buf: [65536]u8 = undefined;
    if (end > 0) {
        var last: [1]u8 = undefined;
        if ((try sys.check(linux.pread(fd, &last, 1, @intCast(end - 1)))) == 1 and last[0] == '\n') end -= 1;
    }
    var at = end;
    while (at > 0) {
        const len: usize = @intCast(@min(at, buf.len));
        at -= len;
        const got = try sys.check(linux.pread(fd, &buf, len, @intCast(at)));
        var k = got;
        while (k > 0) {
            k -= 1;
            if (buf[k] != '\n') continue;
            seen += 1;
            if (seen == n) return at + k + 1;
        }
    }
    return 0;
}

fn copyFrom(gpa: Allocator, w: *std.Io.Writer, path: []const u8, offset: u64) !u64 {
    const fd = sys.openRead(gpa, path) catch |err| switch (err) {
        error.FileNotFound => return offset,
        else => return err,
    };
    defer sys.close(fd);
    var at = offset;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try sys.check(linux.pread(fd, &buf, buf.len, @intCast(at)));
        if (n == 0) return at;
        try w.writeAll(buf[0..n]);
        at += n;
    }
}
