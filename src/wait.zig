//! `kanit wait`: how a launch ended, once it has.
//!
//! The newest launch counts while the working directory's lock is held. An
//! engine takes the lock before its launch has a folder, and keeps it until
//! its last record is written, so a launch that is starting is waited for,
//! and the next one can start as soon as the wait is over. A launch that is
//! not the newest has ended, with a summary or without. Without a name, the
//! first launch seen running is the one waited for, even if another follows
//! it at once; one without a summary that gives way to a newer one had died
//! before, and the newer one takes its place.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const records = @import("records.zig");
const fields = @import("fields.zig");
const Allocator = std.mem.Allocator;

pub const out_of_time = 124;
const pause_ns = 200 * std.time.ns_per_ms;

pub const Found = union(enum) { ended: []const u8, running: ?[]const u8, none };

pub fn launch(gpa: Allocator, a: Allocator, rec: []const u8, named: ?[]const u8, timeout_s: ?u64) !Found {
    const until: ?i128 = if (timeout_s) |s| sys.monoNs() + @as(i128, s) * std.time.ns_per_s else null;
    var turn = std.heap.ArenaAllocator.init(gpa);
    defer turn.deinit();
    var seen: ?[]const u8 = null;
    while (true) {
        _ = turn.reset(.retain_capacity);
        const newest = try records.latestLaunch(gpa, turn.allocator(), rec);
        const busy = records.running(gpa, rec);
        const open = busy and (named == null or (newest != null and same(newest.?, named.?)));
        if (seen) |dir| if (!same(newest orelse "", dir)) {
            if (try summarized(gpa, dir)) return .{ .ended = dir };
            seen = null;
        };
        if (!open) {
            if (named) |dir| return .{ .ended = dir };
            return if (newest) |dir| .{ .ended = try a.dupe(u8, dir) } else .none;
        }
        if (seen == null) if (newest) |dir| if (!try summarized(gpa, dir)) {
            seen = try a.dupe(u8, dir);
        };
        const left = if (until) |t| t - sys.monoNs() else pause_ns;
        if (left <= 0) return .{ .running = named orelse seen };
        const ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(@min(left, pause_ns)) };
        _ = linux.nanosleep(&ts, null);
    }
}

fn same(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(x), std.fs.path.basename(y));
}

fn summarized(gpa: Allocator, dir: []const u8) !bool {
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
    const status = fields.str(v, "status") orelse return null;
    const counts = fields.get(v, "counts") orelse std.json.Value{ .null = {} };
    if (std.mem.eql(u8, status, "completed")) return 0;
    if (std.mem.eql(u8, status, "interrupted")) return 130;
    if (std.mem.eql(u8, status, "stopped")) for ([_][]const u8{ "failed", "blocked", "not_started" }) |k| {
        if ((fields.int(counts, k) orelse 0) > 0) break;
    } else return 0;
    return 1;
}
