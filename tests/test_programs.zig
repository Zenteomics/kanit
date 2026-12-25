//! What a change of PATH means for a rule: which differences of the text count,
//! for which rules, and how they are told.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const programs = kanit.programs;
const state = kanit.state;
const plan = kanit.plan;
const sys = kanit.sys;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const Allocator = std.mem.Allocator;

const rules = helpers.head ++
    "[[rules]]\nname = \"sorts\"\noutput = [\"s.txt\"]\nshell = \"LC_ALL=C 'sort' /opt/cut a.join > s.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"copies\"\noutput = [\"c.txt\"]\nshell = \"cp ./in c.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"boxed\"\ncontainer = \"img\"\noutput = [\"b.txt\"]\nshell = \"sort in > b.txt\"\nmemory = \"1M\"\n";

const Bench = struct {
    s: Scratch,
    arena: std.heap.ArenaAllocator,
    wf: workflow.Workflow,
    g: kanit.graph.Graph,

    fn init(self: *Bench) !void {
        self.* = .{ .s = try .init(), .arena = .init(testing.allocator), .wf = undefined, .g = undefined };
        for ([_][]const u8{ "x", "y", "venv" }) |d| _ = try self.s.dir(d);
        for ([_][]const u8{ "x/sort", "x/cut", "x/join", "y/cp", "y/only" }) |p| try self.program(p);
        _ = try self.s.file("venv/sort", "not executable");
        try self.s.link("link", "x");
        var problem: workflow.Problem = .{};
        self.wf = try helpers.loadText(&self.s, rules, &problem);
        self.g = try kanit.graph.build(testing.allocator, &self.wf, &problem);
        for ([_][]const u8{ "s.txt", "c.txt", "b.txt" }) |f| _ = try self.s.file(f, f);
    }

    fn deinit(self: *Bench) void {
        self.g.deinit();
        self.wf.deinit();
        self.arena.deinit();
        self.s.deinit();
    }

    fn program(self: *Bench, name: []const u8) !void {
        const path = try self.s.file(name, "#!/bin/sh\n");
        const fd = try sys.openRead(testing.allocator, path);
        defer sys.close(fd);
        _ = try sys.check(std.os.linux.fchmod(fd, 0o755));
    }

    fn text(self: *Bench, path: []const u8, rest: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const root = try std.mem.replaceOwned(u8, a, path, "@", self.s.path);
        return std.fmt.allocPrint(a, "PATH={s}\n{s}", .{ root, rest });
    }

    fn decide(self: *Bench, was: []const u8, now: []const u8, note: bool) ![]const u8 {
        const a = self.arena.allocator();
        var st = try state.load(testing.allocator, self.s.path);
        defer st.deinit();
        _ = try helpers.record(a, &self.wf, &self.g, &st, was);
        var ids = state.Identities.init(testing.allocator);
        defer ids.deinit();
        var environ = std.process.Environ.Map.init(testing.allocator);
        defer environ.deinit();
        var ctx = try plan.Context.init(testing.allocator, a, &self.wf, &self.g, &st, &ids, now, &environ);
        ctx.extras = try kanit.container.ruleExtras(a, &self.wf, &helpers.no_images);
        const ds = try ctx.decideAll(&.{ true, true, true });
        var w: std.Io.Writer.Allocating = .init(a);
        if (note) {
            if (try ctx.env.unnamed(&st, self.wf.rules, &.{ !ds[0].run, !ds[1].run, !ds[2].run })) |u| try plan.writePrograms(&w.writer, u);
        } else for (ds, 0..) |d, i| try w.writer.print("{s}{s}", .{ if (i > 0) " | " else "", if (d.run) d.reason else "-" });
        return std.mem.replaceOwned(u8, a, w.written(), self.s.path, "@");
    }

    fn expect(self: *Bench, was: []const u8, now: []const u8, want: []const u8) !void {
        try testing.expectEqualStrings(want, try self.decide(try self.text(was, "LANG unset\n"), try self.text(now, "LANG unset\n"), false));
    }
};

test "[unit] - [programs]: repeated entries, missing folders and links to the same folder change nothing" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("@/x:@/y", "@/x:@/x:@/none:@/y:@/x", "- | - | -");
    try b.expect("@/link:@/y", "@/x/:@/y/.", "- | - | -");
    try b.expect("@/x:@/y", "@/y:@/x", "- | - | -");
    try b.expect("@/x:@/y", "@/venv:@/x:@/y", "- | - | -");
}

test "[unit] - [programs]: a program that moved, is gone or is new counts for the host rules that name it" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("@/x:@/y", "@/y", "PATH no longer finds sort | - | -");
    try b.expect("@/x", "@/x:@/y", "- | PATH now finds cp | -");
    _ = try b.s.dir("z");
    try b.program("z/sort");
    try b.program("z/cut");
    try b.program("z/join");
    try b.expect("@/x:@/y", "@/z:@/x:@/y", "PATH finds another sort | - | -");
    try b.expect("@/y:@/x:@/z", "@/z:@/y", "PATH finds another sort | - | -");
}

test "[unit] - [programs]: a link to the same program in another folder is another program" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.s.dir("env");
    try b.s.link("env/sort", "../x/sort");
    try b.s.link("env/cp", "../y");
    try b.expect("@/x:@/y", "@/env:@/x:@/y", "PATH finds another sort | - | -");
}

test "[unit] - [programs]: where entries are empty or relative or a folder cannot be listed, the text counts once the folders differ" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("@/x::@/y", "@/x::@/y:@/x", "- | - | -");
    try b.expect("@/x:@/y", "@/x:@/y:", "environment changed: PATH | environment changed: PATH | -");
    try b.expect("bin:@/x:@/y", "@/x:@/y", "environment changed: PATH | environment changed: PATH | -");
    const a = b.arena.allocator();
    try testing.expectEqualStrings("environment changed: PATH | environment changed: PATH | -", try b.decide("PATH unset\nLANG unset\n", try b.text("@/x:@/y", "LANG unset\n"), false));
    const closed = try a.dupeZ(u8, try std.fs.path.join(a, &.{ b.s.path, "venv" }));
    const linux = std.os.linux;
    _ = try sys.check(linux.fchmodat(linux.AT.FDCWD, closed, 0o100));
    defer _ = linux.fchmodat(linux.AT.FDCWD, closed, 0o755);
    if (linux.getuid() != 0) try b.expect("@/x:@/y", "@/venv:@/x:@/y", "environment changed: PATH | environment changed: PATH | -");
}

test "[unit] - [programs]: the other variables count as before, for container rules too, and PATH is named beside them only where it counts" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const was = try b.text("@/x:@/y", "LANG unset\n");
    try testing.expectEqualStrings("environment changed: LANG | environment changed: LANG | environment changed: LANG", try b.decide(was, try b.text("@/y:@/x", "LANG=C\n"), false));
    try testing.expectEqualStrings("environment changed: PATH, LANG | environment changed: LANG | environment changed: LANG", try b.decide(was, try b.text("@/y", "LANG=C\n"), false));
    const handed = try b.text("@/x:@/y", try std.fmt.allocPrint(b.arena.allocator(), "LANG unset\nPATH={s}/x:{s}/y\n", .{ b.s.path, b.s.path }));
    const other = try b.text("@/y:@/x", try std.fmt.allocPrint(b.arena.allocator(), "LANG unset\nPATH={s}/y:{s}/x\n", .{ b.s.path, b.s.path }));
    try testing.expectEqualStrings("environment changed: PATH | environment changed: PATH | environment changed: PATH", try b.decide(handed, other, false));
}

test "[unit] - [programs]: a moved program that no reused rule names is noted once, with both places" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const was = try b.text("@/x:@/y", "LANG unset\n");
    _ = try b.s.dir("z");
    try b.program("z/join");
    try testing.expectEqualStrings("note: PATH finds other programs than when the reused rules ran: join is @/z/join, was @/x/join; no command or script of theirs names it, so none runs again\n", try b.decide(was, try b.text("@/z:@/x:@/y", "LANG unset\n"), true));
    try testing.expectEqualStrings("note: PATH finds other programs than when the reused rules ran: cut is gone, was @/x/cut, and 1 more; no command or script of theirs names one, so none runs again\n", try b.decide(was, try b.text("@/y", "LANG unset\n"), true));
    try testing.expectEqualStrings("", try b.decide(was, try b.text("@/y:@/x", "LANG unset\n"), true));
    try testing.expectEqualStrings("", try b.decide(try b.text("@/x", "LANG unset\n"), was, true));
}

test "[unit] - [programs]: a script that the command names, by its path or as a program, counts for the programs it names" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.s.dir("z");
    try b.program("z/cut");
    const moves = .{ "@/x:@/y", "@/z:@/x:@/y" };
    _ = try b.s.file("in", "cut\n");
    try b.expect(moves[0], moves[1], "- | - | -");
    _ = try b.s.file("in", "#!/usr/bin/env cut\n");
    try b.expect(moves[0], moves[1], "- | PATH finds another cut, named in in | -");
    _ = try b.s.file("in", "#!/bin/sh\n/usr/bin/cut a.cut cut.txt\n\x00\ncut\n");
    try b.expect(moves[0], moves[1], "- | - | -");
    _ = try b.s.file("y/cp", "#!/bin/sh\nx=$(cut -f1 \"$1\")\n");
    try b.expect(moves[0], moves[1], "- | PATH finds another cut, named in y/cp | -");
}
