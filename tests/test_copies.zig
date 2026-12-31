//! Files of a copied run folder: which of them stand for the recorded ones,
//! and that the rules they belong to are then reused under their old keys.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const state = kanit.state;
const plan = kanit.plan;
const sys = kanit.sys;
const helpers = @import("helpers.zig");
const linux = std.os.linux;

const text = helpers.head ++
    "[[rules]]\nname = \"a\"\ninput = [\"in.txt\"]\noutput = [\"a.txt\"]\nshell = \"bash ./do.sh\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"b\"\ninput = [\"a.txt\"]\noutput = [\"b.txt\"]\nshell = \"x\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"c\"\ninput = [\"raw\"]\noutput = [\"c.txt\"]\nshell = \"x\"\nmemory = \"1M\"\n";
const files = [_][]const u8{ "in.txt", "a.txt", "b.txt", "c.txt", "raw/1", "raw/deep/2", "do.sh" };
const env = "PATH=/bin\nLANG unset\n";

const Copy = struct {
    s: helpers.Scratch,
    arena: std.heap.ArenaAllocator,
    wf: workflow.Workflow,
    g: kanit.graph.Graph,
    st: state.State,

    fn init(self: *Copy) !void {
        self.* = .{ .s = try .init(), .arena = .init(testing.allocator), .wf = undefined, .g = undefined, .st = undefined };
        for ([_][]const u8{ "raw", "raw/deep" }) |d| _ = try self.s.dir(d);
        for (files) |f| _ = try self.s.file(f, f);
        try self.s.files.append(testing.allocator, try std.fs.path.join(testing.allocator, &.{ self.s.path, "state.json" }));
        var problem: workflow.Problem = .{};
        self.wf = try helpers.loadText(&self.s, text, &problem);
        self.g = try kanit.graph.build(testing.allocator, &self.wf, &problem);
        self.st = try state.load(testing.allocator, self.s.path);
        _ = try helpers.record(self.arena.allocator(), &self.wf, &self.g, &self.st, env);
        for (self.st.data.rules.map.values()) |*e| e.finished = "2999-01-01T00:00:00.000Z";
    }

    fn deinit(self: *Copy) void {
        self.st.deinit();
        self.g.deinit();
        self.wf.deinit();
        self.arena.deinit();
        self.s.deinit();
    }

    fn at(self: *Copy, name: []const u8) ![:0]const u8 {
        return std.fs.path.joinZ(self.arena.allocator(), &.{ self.s.path, name });
    }

    fn rewrite(self: *Copy, name: []const u8, bytes: []const u8, whole_seconds: bool) !void {
        const path = try self.at(name);
        const was = (try sys.stat(testing.allocator, path)).?;
        try sys.unlink(testing.allocator, path);
        try sys.writeFile(testing.allocator, path, bytes);
        const t: linux.timespec = .{ .sec = @intCast(@divFloor(was.mtime_ns, std.time.ns_per_s)), .nsec = if (whole_seconds) 0 else @intCast(@mod(was.mtime_ns, std.time.ns_per_s)) };
        _ = try sys.check(linux.utimensat(linux.AT.FDCWD, path, &.{ t, t }, 0));
    }

    fn all(self: *Copy, whole_seconds: bool) !void {
        for (files) |f| try self.rewrite(f, f, whole_seconds);
    }

    fn expect(self: *Copy, said: []const u8, reasons: []const u8) !void {
        const a = self.arena.allocator();
        var ids = state.Identities.initFor(testing.allocator, &self.st);
        defer ids.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try plan.verify(&out.writer, testing.allocator, &self.st, &ids, &self.wf, &self.g, &.{ true, true, true }, .{ .copied = true });
        try testing.expectEqualStrings(said, out.written());
        try testing.expectEqualStrings(reasons, try self.decide());
    }

    fn decide(self: *Copy) ![]const u8 {
        const a = self.arena.allocator();
        var ids = state.Identities.init(testing.allocator);
        defer ids.deinit();
        var environ = std.process.Environ.Map.init(testing.allocator);
        defer environ.deinit();
        var ctx = try plan.Context.init(testing.allocator, a, &self.wf, &self.g, &self.st, &ids, env, &environ);
        ctx.extras = try kanit.container.ruleExtras(a, &self.wf, &helpers.no_images);
        var out: std.Io.Writer.Allocating = .init(a);
        for (try ctx.decideAll(&.{ true, true, true }), 0..) |d, i| try out.writer.print("{s}{s}", .{ if (i > 0) " | " else "", if (d.run) d.reason else "-" });
        return std.mem.replaceOwned(u8, a, out.written(), self.s.path, "@");
    }
};

test "[unit] - [copies]: files of the recorded size and time stand for the recorded ones, and a folder with nothing newer in it too" {
    for ([_]bool{ false, true }) |whole_seconds| {
        var c: Copy = undefined;
        try c.init();
        defer c.deinit();
        try testing.expectEqualStrings("- | - | -", try c.decide());
        try c.all(whole_seconds);
        try testing.expectEqualStrings("inputs changed | producer a runs | inputs changed", try c.decide());
        const key = c.st.data.rules.map.get("b").?.key;
        try c.expect("4 files are taken for the recorded ones, by size and modification time; 1 folder too, with nothing newer in them than the results\n3 outputs checked: all match\n", "- | - | -");
        try testing.expectEqualStrings(key, c.st.data.rules.map.get("b").?.key);
        try c.expect("no single file is a copy of a recorded one\n3 outputs checked: all match\n", "- | - | -");
        var st = try state.load(testing.allocator, c.s.path);
        defer st.deinit();
        try testing.expectEqual(@as(usize, 5), st.data.restored.?.map.count());
    }
}

test "[unit] - [copies]: a file of another size or time is left, and a file added to a folder after the results keeps the folder out" {
    var c: Copy = undefined;
    try c.init();
    defer c.deinit();
    for (c.st.data.rules.map.values()) |*e| e.finished = try kanit.records.timeText(c.arena.allocator(), sys.realNs());
    const ts: linux.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    _ = linux.nanosleep(&ts, null);
    try c.all(false);
    try c.rewrite("a.txt", "a longer text", false);
    _ = try c.s.file("raw/deep/3", "new");
    try c.expect("changed     a  a.txt\n3 files are taken for the recorded ones, by size and modification time; 2 inputs are not as recorded, and kanit plan says what runs again\n3 outputs checked: differences found\n", "output changed: @/a.txt (run refuses without --rerun-rule or --rerun) | producer a runs | inputs changed");
    try testing.expect(c.st.data.restored.?.map.contains(try c.at("do.sh")));
    try testing.expect(!c.st.data.restored.?.map.contains(try c.at("raw")));
}

test "[regression] - [copies]: a known digest decides for a file wherever it is read, whatever its time" {
    var c: Copy = undefined;
    try c.init();
    defer c.deinit();
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ "a.txt", "b.txt" }) |rule, file| {
        const outs = try c.arena.allocator().dupe(state.Output, c.st.data.rules.map.get(rule).?.outputs);
        outs[0].sha256 = try c.arena.allocator().dupe(u8, &sys.sha256Bytes(file));
        c.st.data.rules.map.getPtr(rule).?.outputs = outs;
    }
    try c.all(false);
    try c.rewrite("a.txt", "A.TXT", false);
    try sys.writeFile(testing.allocator, try c.at("b.txt"), "b.txt");
    try c.expect("changed     a  a.txt\n3 files are taken for the recorded ones, by size and modification time, 1 by content; 1 folder too, with nothing newer in them than the results; 1 input is not as recorded, and kanit plan says what runs again\n3 outputs checked: differences found\n", "output changed: @/a.txt (run refuses without --rerun-rule or --rerun) | producer a runs | -");
}
