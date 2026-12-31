//! `kanit verify --copied`: takes the files of a run folder that was copied or
//! moved to another file system for the ones its records name.
//!
//! A copy has the size and the modification time of its original, and another
//! inode or change time. Each recorded file that differs in no more than that
//! is entered in the state's `restored`, where its present identity stands for
//! the recorded one, so no key changes. Where a digest is known for a file, as
//! an output or in the input manifest, its bytes decide instead, whichever
//! rule reads it. Equal size and time are no proof of equal bytes, so this
//! happens on request only. A copy that keeps whole seconds only counts
//! with its time cut to them.
//!
//! A folder is recorded as one digest over the identities in it, which a copy
//! cannot repeat. It stands for the recorded one when no file or folder in it
//! has a modification time after the rule that read it ended, since a file
//! that is changed, added or removed leaves such a time. Files come first,
//! because what stands for a file is part of the digest of its folder.
const std = @import("std");
const sys = @import("sys.zig");
const state = @import("state.zig");
const named = @import("named.zig");
const tracker = @import("tracker.zig");
const records = @import("records.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Taken = struct { files: usize = 0, folders: usize = 0, entered: usize = 0, compared: usize = 0, inputs_changed: usize = 0 };

const leeway_ns = std.time.ns_per_ms;

const Kept = struct { size: u64, mtime_ns: i128 };

const Digest = struct { sha256: []const u8, same: ?bool = null };

pub fn take(gpa: Allocator, a: Allocator, st: *state.State, ids: *state.Identities, wf: *const workflow.Workflow, g: *const graph.Graph, mask: []const bool) !Taken {
    var t: Taken = .{};
    var digests: std.StringHashMapUnmanaged(Digest) = .empty;
    for (st.data.manifest.map.keys(), st.data.manifest.map.values()) |p, m| try digests.put(a, p, .{ .sha256 = m.sha256 });
    for (st.data.rules.map.values()) |e| for (e.outputs) |o| if (o.sha256) |d| try digests.put(a, o.path, .{ .sha256 = d });
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.outputs) |o|
        try stand(gpa, a, st, ids, &t, &digests, o.path, o.id);
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.input_ids) |in|
        try stand(gpa, a, st, ids, &t, &digests, in.path, in.id);
    try undeclared(gpa, a, st, ids, &t, &digests, wf, g, mask, .files);
    ids.forgetAll();
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.input_ids) |in| {
        if (!std.mem.startsWith(u8, in.id, "dir:")) continue;
        const now = (ids.get(in.path) catch continue) orelse continue;
        if (eql(u8, now, in.id) or ids.restoredAs(in.path, now) != null or !try untouchedSince(gpa, in.path, endOf(&e) orelse continue)) continue;
        try enter(st, ids, in.path, now, in.id);
        t.folders += 1;
        t.entered += 1;
    };
    try undeclared(gpa, a, st, ids, &t, &digests, wf, g, mask, .folders);
    ids.forgetAll();
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.input_ids) |in| {
        if (std.mem.startsWith(u8, in.id, "sha256:")) continue;
        const now = ids.get(in.path) catch null;
        if (now == null or !eql(u8, now.?, in.id)) try changed.put(a, in.path, {});
    };
    t.inputs_changed = changed.count();
    return t;
}

pub fn count(a: Allocator, st: *const state.State, ids: *state.Identities, wf: *const workflow.Workflow, mask: []const bool) !usize {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| {
        for (e.outputs) |o| if (try isCopy(ids, o.path, o.id)) try seen.put(a, o.path, {});
        for (e.input_ids) |in| if (try isCopy(ids, in.path, in.id)) try seen.put(a, in.path, {});
    };
    return seen.count();
}

pub fn isCopy(ids: *state.Identities, path: []const u8, was: []const u8) !bool {
    const now = (ids.get(path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false) orelse return false;
    return !eql(u8, now, was) and copyOf(now, was);
}

pub fn writeNote(w: *std.Io.Writer, n: usize, other: ?[]const u8) !void {
    try w.print("note: {d} {s}{s}{s} {s}, with the recorded size and modification time; ", .{ n, if (n == 1) "file" else "files", if (other != null) " in " else "", other orelse "", if (n == 1) "looks like a copy of a recorded one" else "look like copies of recorded ones" });
    try w.writeAll(if (other == null) "if this folder was copied, kanit verify --copied lets its results be reused\n" else "if that folder was copied, --copied lets its results be taken\n");
}

fn undeclared(gpa: Allocator, a: Allocator, st: *state.State, ids: *state.Identities, t: *Taken, digests: *std.StringHashMapUnmanaged(Digest), wf: *const workflow.Workflow, g: *const graph.Graph, mask: []const bool, which: enum { files, folders }) !void {
    var folders: named.Folders = .init(gpa, ids);
    defer folders.deinit();
    for (wf.rules, mask, 0..) |r, m, i| if (m) if (st.data.rules.map.get(r.name)) |e| {
        const ended = endOf(&e) orelse continue;
        for (try named.recorded(gpa, a, wf, g, i, e.attempt)) |p| {
            const now = (named.present(&folders, a, p.path) catch continue) orelse continue;
            if ((parse(now) != null) != (which == .files) or ids.restoredAs(p.path, now) != null) continue;
            if (p.was) |was| {
                if (eql(u8, was, now)) continue;
                if (which == .files) {
                    try stand(gpa, a, st, ids, t, digests, p.path, was);
                    continue;
                }
            } else if (!(named.changedAfter(&folders, p.path, ended) catch continue)) continue;
            if (!try untouchedSince(gpa, p.path, ended)) continue;
            try enter(st, ids, p.path, now, p.was orelse now);
            t.entered += 1;
        }
    };
}

fn endOf(e: *const state.Entry) ?i128 {
    return (tracker.parseTime(e.finished) orelse return null) + leeway_ns;
}

fn stand(gpa: Allocator, a: Allocator, st: *state.State, ids: *state.Identities, t: *Taken, digests: *std.StringHashMapUnmanaged(Digest), path: []const u8, was: []const u8) !void {
    const now = (sys.stat(gpa, path) catch return) orelse return;
    const text = try std.fmt.allocPrint(a, "{f}", .{now});
    if (eql(u8, ids.recorded(path, text), was) or ids.restoredAs(path, text) != null or !now.isReg()) return;
    if (digests.getPtr(path)) |d| {
        const kept = parse(was) orelse return;
        if (d.same == null) {
            d.same = kept.size == now.size and eql(u8, d.sha256, &try sys.sha256File(gpa, path));
            t.compared += @intFromBool(d.same.?);
        }
        if (!d.same.?) return;
    } else if (!copyOf(text, was)) return;
    try enter(st, ids, path, text, was);
    t.files += 1;
    t.entered += 1;
}

fn untouchedSince(gpa: Allocator, path: []const u8, ended_ns: i128) !bool {
    const id = (sys.stat(gpa, path) catch return false) orelse return false;
    if (id.mtime_ns > ended_ns) return false;
    if (!id.isDir()) return true;
    const fd = sys.openDir(gpa, path) catch return false;
    const entries = entries: {
        defer sys.close(fd);
        break :entries try sys.listEntries(gpa, fd);
    };
    defer sys.freeEntries(gpa, entries);
    for (entries) |x| {
        if (records.isRecords(x.name)) continue;
        const inside = try std.fs.path.join(gpa, &.{ path, x.name });
        defer gpa.free(inside);
        const link = (sys.lstat(gpa, inside) catch return false) orelse return false;
        if (link.mtime_ns > ended_ns or !(if (link.isLink()) true else try untouchedSince(gpa, inside, ended_ns))) return false;
    }
    return true;
}

fn enter(st: *state.State, ids: *state.Identities, path: []const u8, now: []const u8, was: []const u8) !void {
    const sa = st.allocator();
    if (st.data.restored == null) st.data.restored = .{};
    try st.data.restored.?.map.put(sa, try sa.dupe(u8, path), .{ .id = try sa.dupe(u8, now), .was = try sa.dupe(u8, was) });
    ids.forget(path);
}

fn copyOf(now: []const u8, was: []const u8) bool {
    const copy = parse(now) orelse return false;
    const kept = parse(was) orelse return false;
    if (copy.size != kept.size) return false;
    const second = std.time.ns_per_s;
    return copy.mtime_ns == kept.mtime_ns or (@mod(copy.mtime_ns, second) == 0 and copy.mtime_ns == @divFloor(kept.mtime_ns, second) * second);
}

fn parse(id: []const u8) ?Kept {
    var parts = std.mem.splitScalar(u8, id, ':');
    _ = std.fmt.parseInt(u64, parts.first(), 10) catch return null;
    const size = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    const mtime = std.fmt.parseInt(i128, parts.next() orelse return null, 10) catch return null;
    _ = std.fmt.parseInt(i128, parts.next() orelse return null, 10) catch return null;
    return if (parts.next() == null) .{ .size = size, .mtime_ns = mtime } else null;
}
