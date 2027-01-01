//! Launch and attempt records under `<workdir>/.kanit/`. The first `run` or
//! `clean` of a working directory whose records an earlier kanit kept in
//! `.workz/` moves them here and leaves `.workz` as a link (`migrate`).
//!
//! Layout:
//!   .kanit/lock                      held with flock for the whole run
//!   .kanit/state.json                resume state (state.zig)
//!   .kanit/state.log                 each completed rule, until state.json is rewritten
//!   .kanit/journal                   dispatch and done markers between state saves
//!   .kanit/latest                    link to the newest launch
//!   .kanit/launches/<id>/workflow    snapshot of the workflow file
//!   .kanit/launches/<id>/launch.json options, engine identity, shared sizes
//!   .kanit/launches/<id>/events.jsonl typed events, append-only
//!   .kanit/launches/<id>/summary.json final counts and status
//!   .kanit/launches/<id>/report.html  the launch's page (html.zig), redrawn while it runs
//!   .kanit/launches/<id>/versions.json the output of each tool's version command,
//!       with versions/ holding each one's whole output
//!   .kanit/launches/<id>/control      commands for the running launch
//!   .kanit/launches/<id>/shared/      service scripts, logs and stop pipes
//!   .kanit/launches/<id>/attempts/<rule>/<NNN>/ command.sh, request.json,
//!       stdout.log, stderr.log, record.json (written last), previous/,
//!       failed/ (what a failed attempt left at its outputs), diagnostics/
//!       (the tails a failed attempt kept), scratch/ ($KANIT_SCRATCH)
//!   .kanit/launches/<id>/taken/<their id>/ results this launch took from
//!       another run folder (take.zig): the launch.json, versions.json and
//!       workflow of the launch that made them, and its attempts/
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

pub const event_version = 1;
pub const record_version = 1;
pub const taken_dir = "taken";

pub fn recordsDir(a: Allocator, root: []const u8) ![]const u8 {
    const current = try std.fs.path.join(a, &.{ root, ".kanit" });
    if (sys.exists(a, current)) return current;
    const earlier = try std.fs.path.join(a, &.{ root, ".workz" });
    if (sys.exists(a, earlier)) return earlier;
    return current;
}

pub fn earlierDir(gpa: Allocator, a: Allocator, root: []const u8) !?[]const u8 {
    const earlier = try std.fs.path.join(a, &.{ root, ".workz" });
    const st = (try sys.lstat(gpa, earlier)) orelse return null;
    if (!st.isDir()) return null;
    if (sys.exists(gpa, try std.fs.path.join(a, &.{ root, ".kanit" }))) return error.TwoRecordDirs;
    return earlier;
}

pub fn migrate(gpa: Allocator, a: Allocator, root: []const u8) !void {
    const earlier = (try earlierDir(gpa, a, root)) orelse return;
    const current = try std.fs.path.join(a, &.{ root, ".kanit" });
    const fd = try lock(gpa, earlier);
    defer sys.close(fd);
    try sys.rename(gpa, earlier, current);
    try sys.symlink(gpa, ".kanit", earlier);
}

pub fn makeRecordsDir(gpa: Allocator, records: []const u8) !void {
    try sys.mkdirAll(gpa, records);
    const p = try sys.z(gpa, records);
    defer gpa.free(p);
    _ = try sys.check(linux.fchmodat(linux.AT.FDCWD, p, 0o700));
}

pub fn diagnosticPaths(a: Allocator, dir: []const u8, written: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, written.len);
    for (written, out) |w, *o| o.* = try std.fs.path.join(a, &.{ dir, "diagnostics", w });
    return out;
}

pub fn keptDiagnostics(gpa: Allocator, a: Allocator, dir: []const u8) ![]const []const u8 {
    const path = try std.fs.path.join(a, &.{ dir, "record.json" });
    const bytes = sys.readFile(gpa, path) catch |err| return if (err == error.OutOfMemory) err else &.{};
    defer gpa.free(bytes);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) err else &.{};
    if (v != .object) return &.{};
    const list = v.object.get("diagnostics") orelse return &.{};
    if (list != .array) return &.{};
    var written: std.ArrayList([]const u8) = .empty;
    for (list.array.items) |item| if (item == .string) try written.append(a, item.string);
    return diagnosticPaths(a, dir, written.items);
}

pub fn lock(gpa: Allocator, records: []const u8) !sys.Fd {
    const p = try std.fs.path.join(gpa, &.{ records, "lock" });
    defer gpa.free(p);
    const fd = try sys.openWrite(gpa, p, .append);
    errdefer sys.close(fd);
    const LOCK_EX = 2;
    const LOCK_NB = 4;
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        _ = sys.check(linux.flock(fd, LOCK_EX | LOCK_NB)) catch |err| switch (err) {
            error.WouldBlock => {
                if (tries == 20) return error.Busy;
                const ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
                _ = linux.nanosleep(&ts, null);
                continue;
            },
            else => return err,
        };
        return fd;
    }
}

pub fn hold(gpa: Allocator, records: []const u8) !?sys.Fd {
    const p = try std.fs.path.join(gpa, &.{ records, "lock" });
    defer gpa.free(p);
    const fd = sys.openRead(gpa, p) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const LOCK_SH = 1;
    const LOCK_NB = 4;
    const e = linux.errno(linux.flock(fd, LOCK_SH | LOCK_NB));
    if (e == .SUCCESS) return fd;
    sys.close(fd);
    return if (e == .AGAIN) error.Busy else null;
}

pub fn isRecords(name: []const u8) bool {
    return std.mem.eql(u8, name, ".kanit") or std.mem.eql(u8, name, ".workz");
}

pub fn attemptDirs(gpa: Allocator, a: Allocator, launch_dir: []const u8, own: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (own) try out.append(a, try std.fs.path.join(a, &.{ launch_dir, "attempts" }));
    const taken = try std.fs.path.join(a, &.{ launch_dir, taken_dir });
    for ((try sys.dirNames(gpa, a, taken)) orelse &.{}) |launch| try out.append(a, try std.fs.path.join(a, &.{ taken, launch, "attempts" }));
    return out.items;
}

pub fn running(gpa: Allocator, records: []const u8) bool {
    const p = std.fs.path.join(gpa, &.{ records, "lock" }) catch return false;
    defer gpa.free(p);
    const fd = sys.openRead(gpa, p) catch return false;
    defer sys.close(fd);
    const LOCK_SH = 1;
    const LOCK_NB = 4;
    return linux.errno(linux.flock(fd, LOCK_SH | LOCK_NB)) == .AGAIN;
}

pub fn newLaunch(gpa: Allocator, a: Allocator, records: []const u8) !struct { id: []const u8, dir: []const u8 } {
    var tbuf: [32]u8 = undefined;
    var tw = std.Io.Writer.fixed(&tbuf);
    try sys.formatTime(&tw, sys.realNs());
    const t = tw.buffered();
    const compact = try std.fmt.allocPrint(a, "{s}{s}{s}T{s}{s}{s}.{s}", .{ t[0..4], t[5..7], t[8..10], t[11..13], t[14..16], t[17..19], t[20..23] });
    var rnd: [4]u8 = undefined;
    sys.randomBytes(&rnd);
    const id = try std.fmt.allocPrint(a, "{s}-{s}", .{ compact, &std.fmt.bytesToHex(rnd, .lower) });
    const dir = try std.fs.path.join(a, &.{ records, "launches", id });
    try sys.mkdirAll(gpa, dir);
    linkLatest(a, records, id) catch {};
    return .{ .id = id, .dir = dir };
}

pub fn linkLatest(a: Allocator, records: []const u8, id: []const u8) !void {
    const target = try std.fmt.allocPrintSentinel(a, "launches/{s}", .{id}, 0);
    const tmp = try std.fmt.allocPrintSentinel(a, "{s}/latest.{s}", .{ records, id }, 0);
    const final = try std.fmt.allocPrintSentinel(a, "{s}/latest", .{records}, 0);
    _ = try sys.check(linux.symlinkat(target, linux.AT.FDCWD, tmp));
    errdefer _ = linux.unlinkat(linux.AT.FDCWD, tmp, 0);
    _ = try sys.check(linux.renameat(linux.AT.FDCWD, tmp, linux.AT.FDCWD, final));
}

pub fn launchNames(gpa: Allocator, a: Allocator, records: []const u8) ![]const []const u8 {
    return (try sys.dirNames(gpa, a, try std.fs.path.join(a, &.{ records, "launches" }))) orelse &.{};
}

pub fn latestLaunch(gpa: Allocator, a: Allocator, records: []const u8) !?[]const u8 {
    const names = try launchNames(gpa, a, records);
    if (names.len == 0) return null;
    return try std.fs.path.join(a, &.{ records, "launches", names[names.len - 1] });
}

pub fn launchOf(attempt: []const u8) ?[]const u8 {
    var at = attempt;
    for (0..3) |_| at = std.fs.path.dirname(at) orelse return null;
    return at;
}

pub fn takenFrom(gpa: Allocator, a: Allocator, attempt: []const u8) !?[]const u8 {
    const launch = launchOf(attempt) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(std.fs.path.dirname(launch) orelse return null), taken_dir)) return null;
    const text = sys.readFile(gpa, try std.fs.path.join(a, &.{ launch, "launch.json" })) catch return null;
    defer gpa.free(text);
    const v = std.json.parseFromSliceLeaky(struct { workdir: []const u8 }, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    return v.workdir;
}

pub fn lastLine(gpa: Allocator, a: Allocator, path: []const u8, max: usize) []const u8 {
    const lines = lastLines(gpa, a, path, 1, max);
    return if (lines.len == 0) "" else lines[0];
}

pub fn lastLines(gpa: Allocator, a: Allocator, path: []const u8, n: usize, max: usize) []const []const u8 {
    const tail = sys.readTail(gpa, path, 4096) catch return &.{};
    defer gpa.free(tail);
    var found: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitBackwardsScalar(u8, tail, '\n');
    while (it.next()) |raw| {
        if (found.items.len == n) break;
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (line.len == 0) continue;
        const out = sys.blankControls(a.dupe(u8, sys.utf8Text(a, sys.utf8Prefix(line, max)) catch break) catch break);
        found.append(a, out) catch break;
    }
    std.mem.reverse([]const u8, found.items);
    return found.items;
}

pub fn lastOutput(gpa: Allocator, a: Allocator, dir: []const u8, max: usize) []const u8 {
    if (dir.len == 0) return "";
    const line = lastLine(gpa, a, std.fs.path.join(a, &.{ dir, "stderr.log" }) catch return "", max);
    if (line.len > 0) return line;
    return lastLine(gpa, a, std.fs.path.join(a, &.{ dir, "stdout.log" }) catch return "", max);
}

pub const Ran = struct { dir: []const u8, refused: ?[]const u8 = null };

pub fn lastThatRan(gpa: Allocator, a: Allocator, records: []const u8) !?Ran {
    const names = try launchNames(gpa, a, records);
    var i = names.len;
    while (i > 0) {
        i -= 1;
        const dir = try std.fs.path.join(a, &.{ records, "launches", names[i] });
        if (try wasRefused(gpa, dir)) continue;
        return .{ .dir = dir, .refused = if (i + 1 < names.len) try std.fs.path.join(a, &.{ records, "launches", names[names.len - 1] }) else null };
    }
    return if (names.len > 0) .{ .dir = try std.fs.path.join(a, &.{ records, "launches", names[names.len - 1] }) } else null;
}

fn wasRefused(gpa: Allocator, dir: []const u8) !bool {
    const Status = struct { status: []const u8 = "" };
    const path = try std.fs.path.join(gpa, &.{ dir, "summary.json" });
    defer gpa.free(path);
    const text = sys.readFile(gpa, path) catch |err| return if (err == error.OutOfMemory) err else false;
    defer gpa.free(text);
    const v = std.json.parseFromSlice(Status, gpa, text, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) err else false;
    defer v.deinit();
    return std.mem.eql(u8, v.value.status, "refused");
}

pub fn attemptNames(gpa: Allocator, a: Allocator, rule_dir: []const u8) !?[]const []const u8 {
    const names = try a.dupe([]const u8, (try sys.dirNames(gpa, a, rule_dir)) orelse return null);
    std.mem.sort([]const u8, names, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            const nx = std.fmt.parseInt(u64, x, 10) catch return std.mem.lessThan(u8, x, y);
            const ny = std.fmt.parseInt(u64, y, 10) catch return std.mem.lessThan(u8, x, y);
            return nx < ny;
        }
    }.less);
    return names;
}

pub const Pending = struct { rule: []const u8, launch: []const u8, dir: []const u8 };

pub fn pendingAttempts(gpa: Allocator, a: Allocator, records: []const u8, current: ?[]const u8) ![]const Pending {
    const open = try Journal.unfinished(gpa, a, records);
    if (open.len == 0) return &.{};
    const launches = try launchNames(gpa, a, records);
    var out: std.ArrayList(Pending) = .empty;
    for (open) |rule| {
        var k = launches.len;
        while (k > 0) {
            k -= 1;
            if (current) |c| if (std.mem.eql(u8, launches[k], c)) continue;
            const rule_dir = try std.fs.path.join(a, &.{ records, "launches", launches[k], "attempts", rule });
            const numbers = (try attemptNames(gpa, a, rule_dir)) orelse continue;
            if (numbers.len == 0) continue;
            try out.append(a, .{ .rule = rule, .launch = launches[k], .dir = try std.fs.path.join(a, &.{ rule_dir, numbers[numbers.len - 1] }) });
            break;
        }
    }
    return out.items;
}

pub fn launchActive(gpa: Allocator, launch_dir: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (sys.exists(gpa, std.fs.path.join(a, &.{ launch_dir, "summary.json" }) catch return false)) return false;
    const rec = std.fs.path.dirname(std.fs.path.dirname(launch_dir) orelse return false) orelse return false;
    if (!running(gpa, rec)) return false;
    const latest = (latestLaunch(gpa, a, rec) catch return false) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(latest), std.fs.path.basename(launch_dir));
}

pub const Events = struct {
    gpa: Allocator,
    fd: sys.Fd,

    pub fn open(gpa: Allocator, launch_dir: []const u8) !Events {
        const p = try std.fs.path.join(gpa, &.{ launch_dir, "events.jsonl" });
        defer gpa.free(p);
        return .{ .gpa = gpa, .fd = try sys.openWrite(gpa, p, .append) };
    }

    pub fn close(self: *Events) void {
        sys.close(self.fd);
    }

    pub fn emit(self: *Events, comptime name: []const u8, fields: anytype) void {
        self.write(name, fields) catch |err| std.debug.print("kanit: cannot write event {s}: {s}\n", .{ name, @errorName(err) });
    }

    fn write(self: *Events, comptime name: []const u8, fields: anytype) !void {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        try w.writer.print("{{\"v\":{d},\"time\":\"", .{event_version});
        try sys.formatTime(&w.writer, sys.realNs());
        try w.writer.writeAll("\",\"event\":\"" ++ name ++ "\"");
        try writeFields(&w.writer, fields);
        try w.writer.writeAll("}\n");
        try sys.writeAll(self.fd, w.written());
    }
};

pub fn writeFields(w: *std.Io.Writer, fields: anytype) !void {
    inline for (@typeInfo(@TypeOf(fields)).@"struct".fields) |f| {
        try w.writeAll(",\"" ++ f.name ++ "\":");
        try w.print("{f}", .{std.json.fmt(@field(fields, f.name), .{})});
    }
}

pub fn writeJson(gpa: Allocator, path: []const u8, value: anytype) !void {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try w.writer.print("{f}\n", .{std.json.fmt(value, .{ .whitespace = .indent_2 })});
    try sys.writeFileReplace(gpa, path, w.written());
}

pub fn writeJsonNew(gpa: Allocator, path: []const u8, value: anytype) !void {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try w.writer.print("{f}\n", .{std.json.fmt(value, .{ .whitespace = .indent_2 })});
    try sys.writeFile(gpa, path, w.written());
}

pub fn timeText(a: Allocator, ns: i128) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try sys.formatTime(&w.writer, ns);
    return w.toOwnedSlice();
}

pub const Journal = struct {
    fd: sys.Fd,

    pub fn open(gpa: Allocator, records: []const u8) !Journal {
        const p = try std.fs.path.join(gpa, &.{ records, "journal" });
        defer gpa.free(p);
        return .{ .fd = try sys.openWrite(gpa, p, .append) };
    }

    pub fn close(self: *Journal) void {
        sys.close(self.fd);
    }

    pub fn mark(self: *Journal, gpa: Allocator, kind: []const u8, rule: []const u8) !void {
        const line = try std.fmt.allocPrint(gpa, "{s}\t{s}\n", .{ kind, rule });
        defer gpa.free(line);
        try sys.writeAll(self.fd, line);
    }

    pub fn unfinished(gpa: Allocator, a: Allocator, records: []const u8) ![]const []const u8 {
        const p = try std.fs.path.join(gpa, &.{ records, "journal" });
        defer gpa.free(p);
        const text = sys.readFile(gpa, p) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer gpa.free(text);
        var open_rules: std.StringArrayHashMapUnmanaged(void) = .empty;
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const rule = line[tab + 1 ..];
            if (std.mem.eql(u8, line[0..tab], "dispatch")) {
                try open_rules.put(a, try a.dupe(u8, rule), {});
            } else _ = open_rules.swapRemove(rule);
        }
        return open_rules.keys();
    }

    pub fn reset(gpa: Allocator, records: []const u8) !void {
        const p = try std.fs.path.join(gpa, &.{ records, "journal" });
        defer gpa.free(p);
        try sys.writeFile(gpa, p, "");
    }
};
