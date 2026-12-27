//! Helpers shared by the unit test suites: a scratch directory, workflow
//! loading, and a state that records every rule as completed.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const sys = kanit.sys;
const state = kanit.state;
const graph = kanit.graph;
const container = kanit.container;
const Allocator = std.mem.Allocator;

pub const Scratch = struct {
    path: []u8,
    files: std.ArrayList([]u8) = .empty,
    dirs: std.ArrayList([]u8) = .empty,

    pub fn init() !Scratch {
        var rnd: [6]u8 = undefined;
        sys.randomBytes(&rnd);
        const path = try std.fmt.allocPrint(testing.allocator, "/var/tmp/kanit-test-{s}", .{&std.fmt.bytesToHex(rnd, .lower)});
        try sys.mkdir(testing.allocator, path);
        return .{ .path = path };
    }

    pub fn file(self: *Scratch, name: []const u8, bytes: []const u8) ![]const u8 {
        const p = try std.fs.path.join(testing.allocator, &.{ self.path, name });
        try sys.writeFile(testing.allocator, p, bytes);
        try self.files.append(testing.allocator, p);
        return p;
    }

    pub fn dir(self: *Scratch, name: []const u8) ![]const u8 {
        const p = try std.fs.path.join(testing.allocator, &.{ self.path, name });
        try sys.mkdir(testing.allocator, p);
        try self.dirs.append(testing.allocator, p);
        return p;
    }

    pub fn link(self: *Scratch, name: []const u8, target: []const u8) !void {
        const linux = std.os.linux;
        const p = try std.fs.path.join(testing.allocator, &.{ self.path, name });
        try self.files.append(testing.allocator, p);
        const pz = try testing.allocator.dupeZ(u8, p);
        defer testing.allocator.free(pz);
        const tz = try testing.allocator.dupeZ(u8, target);
        defer testing.allocator.free(tz);
        _ = try sys.check(linux.symlinkat(tz, linux.AT.FDCWD, pz));
    }

    pub fn deinit(self: *Scratch) void {
        const linux = std.os.linux;
        for (self.files.items) |f| {
            const z = testing.allocator.dupeZ(u8, f) catch unreachable;
            _ = linux.unlinkat(linux.AT.FDCWD, z, 0);
            testing.allocator.free(z);
            testing.allocator.free(f);
        }
        self.files.deinit(testing.allocator);
        var i = self.dirs.items.len;
        while (i > 0) {
            i -= 1;
            sys.rmdir(testing.allocator, self.dirs.items[i]) catch {};
            testing.allocator.free(self.dirs.items[i]);
        }
        self.dirs.deinit(testing.allocator);
        sys.rmdir(testing.allocator, self.path) catch |err| std.log.err("scratch {s} is left behind: {s}", .{ self.path, @errorName(err) });
        testing.allocator.free(self.path);
    }
};

pub fn loadText(s: *Scratch, text: []const u8, problem: *workflow.Problem) !workflow.Workflow {
    const p = try s.file("wf.toml", text);
    return workflow.load(testing.allocator, p, s.path, problem);
}

pub fn loadTextLines(s: *Scratch, text: []const u8, problem: *workflow.Problem) !workflow.Workflow {
    const p = try s.file("wf.toml", text);
    return workflow.loadWithLines(testing.allocator, p, s.path, problem);
}

pub fn expectInvalid(text: []const u8, needle: []const u8) !void {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = loadText(&s, text, &problem) catch |err| {
        try testing.expectEqual(error.Invalid, err);
        if (std.mem.indexOf(u8, problem.message, needle) == null) {
            std.debug.print("message: {s}\nexpected to contain: {s}\n", .{ problem.message, needle });
            return error.TestUnexpectedResult;
        }
        return;
    };
    wf.deinit();
    return error.TestExpectedInvalid;
}

pub const head = "[workflow]\nname = \"t\"\nversion = \"1\"\n\n";

pub const refused = "{\"status\":\"refused\",\"counts\":{\"not_started\":2}}";

pub fn launches(s: *Scratch, summaries: []const ?[]const u8) ![]const u8 {
    const rec = try s.dir(".kanit");
    _ = try s.dir(".kanit/launches");
    for (summaries, 1..) |summary, n| {
        var buf: [64]u8 = undefined;
        _ = try s.dir(try std.fmt.bufPrint(&buf, ".kanit/launches/L{d}", .{n}));
        if (summary) |t| _ = try s.file(try std.fmt.bufPrint(&buf, ".kanit/launches/L{d}/summary.json", .{n}), t);
    }
    return rec;
}

// --- Recorded results ---

const Keys = struct {
    keys: []const ?state.Key,

    pub fn get(self: Keys, p: usize) ?[]const u8 {
        return if (self.keys[p]) |k| k.key else null;
    }
};

pub const no_images: std.StringHashMapUnmanaged([]const u8) = .empty;

pub fn record(a: Allocator, wf: *const workflow.Workflow, g: *const graph.Graph, st: *state.State, env_text: []const u8) ![]const ?state.Key {
    var ids = state.Identities.init(testing.allocator);
    defer ids.deinit();
    var cut = try state.Cutoff.init(a, testing.allocator, wf, st, &ids, false);
    const extras = try container.ruleExtras(a, wf, &no_images);
    const keys = try a.alloc(?state.Key, wf.rules.len);
    @memset(keys, null);
    for (g.order) |i| {
        const r = &wf.rules[i];
        var missing: ?[]const u8 = null;
        const k = (try state.ruleKey(a, &ids, wf, g.parents[i], i, st, &cut, Keys{ .keys = keys }, env_text, state.engine_key_text, extras[i], &missing)) orelse return error.InputMissing;
        keys[i] = k;
        const outs = try a.alloc(state.Output, r.output_abs.len);
        for (r.output_abs, outs) |p, *o| o.* = .{
            .path = p,
            .id = (try ids.get(p)) orelse return error.OutputMissing,
            .sha256 = if (r.cutoff) try a.dupe(u8, &(try sys.sha256File(testing.allocator, p))) else null,
        };
        try st.data.rules.map.put(st.allocator(), try a.dupe(u8, r.name), .{
            .key = k.key,
            .command = k.command,
            .env = k.env,
            .request = k.request,
            .writes = k.writes,
            .inputs = k.inputs,
            .parents = k.parents,
            .engine = k.engine,
            .outputs = outs,
            .attempt = "attempts",
            .finished = "2026-01-01T00:00:00.000Z",
            .input_ids = k.input_ids,
        });
        try st.data.envs.map.put(st.allocator(), k.env, env_text);
        if (r.cutoff) try cut.record(a, i, outs);
    }
    return keys;
}
