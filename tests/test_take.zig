//! Results taken from another run folder: which rules are taken and why the
//! others are not, which undeclared files go along, and how a file is copied.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const graph = kanit.graph;
const state = kanit.state;
const sys = kanit.sys;
const plan = kanit.plan;
const take = kanit.take;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const env = "PATH=/bin\nLANG unset\n";
const other_env = "PATH=/bin\nLANG=C\n";
const finished = "2026-01-01T00:00:10.000Z";

const flow = helpers.head ++
    "[[rules]]\nname = \"align\"\ninput = [\"sheet.csv\"]\noutput = [\"bam/a.bam\"]\nshell = \"align sheet.csv > bam/a.bam\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"call\"\ninput = [\"bam/a.bam\"]\noutput = [\"calls/a.vcf\"]\nshell = \"bash call.sh bam/a.bam > calls/a.vcf\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"stats\"\ninput = [\"bam\"]\noutput = [\"stats.txt\"]\nshell = \"du bam > stats.txt\"\nmemory = \"1M\"\n";

const Pair = struct {
    s: Scratch,
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    there: []const u8 = "",
    here: []const u8 = "",
    name: []const u8 = "",

    fn init(self: *Pair, here: []const u8) !void {
        self.* = .{ .s = try .init(), .arena = .init(testing.allocator), .environ = .init(testing.allocator) };
        self.there = try self.s.dir("there");
        if (std.fs.path.dirname(here)) |above| _ = try self.s.dir(above);
        self.here = try self.s.dir(here);
        self.name = here;
        for ([_][]const u8{ "there", here }) |d| for ([_][]const u8{ "bam", "calls" }) |sub| {
            _ = try self.s.dir(try std.fs.path.join(self.arena.allocator(), &.{ d, sub }));
        };
        for ([_][]const u8{ "sheet.csv", "call.sh", "wf.toml" }) |f| for ([_][]const u8{ "there", here }) |d| {
            try self.write(d, f, if (eql(u8, f, "wf.toml")) flow else f);
        };
        for ([_][]const u8{ "bam/a.bam", "calls/a.vcf", "stats.txt" }) |f| try self.write("there", f, f);
        _ = try self.s.dir("there/.kanit");
        try self.recordAs(env);
    }

    fn deinit(self: *Pair) void {
        self.environ.deinit();
        self.arena.deinit();
        self.s.deinit();
    }

    fn write(self: *Pair, folder: []const u8, name: []const u8, bytes: []const u8) !void {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.s.path, folder, name });
        if (sys.exists(testing.allocator, path)) return sys.writeFile(testing.allocator, path, bytes);
        _ = try self.s.file(try std.fs.path.join(self.arena.allocator(), &.{ folder, name }), bytes);
    }

    fn recordAs(self: *Pair, text: []const u8) !void {
        const a = self.arena.allocator();
        var w = try self.load(self.there);
        defer w.deinit();
        const rec = try std.fs.path.join(a, &.{ self.there, ".kanit" });
        var st = try state.load(testing.allocator, rec);
        defer st.deinit();
        _ = try helpers.record(a, &w.wf, &w.g, &st, text);
        for (st.data.rules.map.keys(), st.data.rules.map.values()) |name, *e| {
            e.attempt = try std.fmt.allocPrint(a, "{s}/launches/L1/attempts/{s}/001", .{ rec, name });
            e.finished = finished;
            e.wall_s = 5;
        }
        try st.save(testing.allocator);
        const saved = try std.fs.path.join(a, &.{ "there/.kanit", "state.json" });
        for (self.s.files.items) |f| if (std.mem.endsWith(u8, f, saved)) return;
        try self.s.files.append(testing.allocator, try std.fs.path.join(testing.allocator, &.{ self.s.path, saved }));
    }

    const Loaded = struct {
        wf: workflow.Workflow,
        g: graph.Graph,

        fn deinit(self: *Loaded) void {
            self.g.deinit();
            self.wf.deinit();
        }
    };

    fn load(self: *Pair, root: []const u8) !Loaded {
        var problem: workflow.Problem = .{};
        var wf = try workflow.load(testing.allocator, try std.fs.path.join(self.arena.allocator(), &.{ root, "wf.toml" }), root, &problem);
        errdefer wf.deinit();
        return .{ .wf = wf, .g = try graph.build(testing.allocator, &wf, &problem) };
    }

    fn decide(self: *Pair, rerun: []const []const u8, files: bool) ![]const u8 {
        const a = self.arena.allocator();
        var l = try self.load(self.here);
        defer l.deinit();
        var st = try state.load(testing.allocator, try std.fs.path.join(a, &.{ self.here, ".kanit" }));
        defer st.deinit();
        var ids = state.Identities.initFor(testing.allocator, &st);
        defer ids.deinit();
        var ctx = try plan.Context.init(testing.allocator, a, &l.wf, &l.g, &st, &ids, env, &self.environ);
        ctx.rerun_rules = rerun;
        ctx.extras = try kanit.container.ruleExtras(a, &l.wf, &helpers.no_images);
        const mask: []const bool = &.{ true, true, true };
        const ds = try ctx.decideAll(mask);
        var why: []const u8 = "";
        const src = take.Source.open(testing.allocator, a, self.there, &l.wf, l.wf.path, false, &why) catch |err| return if (err == error.Refused) why else err;
        defer src.deinit();
        var choice = try take.choose(&ctx, src, mask, ds, files);
        take.merge(&choice, mask, ds);
        var w: std.Io.Writer.Allocating = .init(a);
        if (files) {
            std.mem.sort([]const u8, choice.files.keys(), {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            for (choice.files.keys()) |p| try w.writer.print("{s}\n", .{p});
        } else try plan.printRules(&w.writer, &ctx, ds, mask);
        return w.written();
    }

    fn both(self: *Pair, text: []const u8) !void {
        for ([_][]const u8{ "there", self.name }) |d| try self.write(d, "wf.toml", text);
        try self.recordAs(env);
    }

    fn carry(self: *Pair, before: ?*const fn (*Pair) anyerror!void) ![]const u8 {
        const a = self.arena.allocator();
        var l = try self.load(self.here);
        defer l.deinit();
        const rec = try std.fs.path.join(a, &.{ self.here, ".kanit" });
        var st = try state.load(testing.allocator, rec);
        defer st.deinit();
        var ids = state.Identities.initFor(testing.allocator, &st);
        defer ids.deinit();
        var ctx = try plan.Context.init(testing.allocator, a, &l.wf, &l.g, &st, &ids, env, &self.environ);
        ctx.extras = try kanit.container.ruleExtras(a, &l.wf, &helpers.no_images);
        const mask: []const bool = &.{ true, true, true };
        const ds = try ctx.decideAll(mask);
        var why: []const u8 = "";
        const src = try take.Source.open(testing.allocator, a, self.there, &l.wf, l.wf.path, false, &why);
        defer src.deinit();
        var choice = try take.choose(&ctx, src, mask, ds, true);
        if (before) |f| try f(self);
        const t = take.carry(&ctx, src, &choice, try std.fs.path.join(a, &.{ rec, "launches/L2" }), 0, &why) catch |err| return if (err == error.Refused) why else err;
        ctx.rebuild = .empty;
        var w: std.Io.Writer.Allocating = .init(a);
        try w.writer.print("{d} taken, {d} files, {d} undeclared\n", .{ t.rules, t.files, t.undeclared });
        try plan.printRules(&w.writer, &ctx, try ctx.decideAll(mask), mask);
        return w.written();
    }

    fn made(self: *Pair, dirs: []const []const u8, files: []const []const u8) !void {
        for ([_][]const []const u8{ dirs, files }, [_]*std.ArrayList([]u8){ &self.s.dirs, &self.s.files }) |list, kept| for (list) |name| {
            const path = try std.fs.path.join(testing.allocator, &.{ self.here, name });
            try kept.append(testing.allocator, path);
            try testing.expect(sys.exists(testing.allocator, path));
        };
    }

    fn expect(self: *Pair, rerun: []const []const u8, align_row: []const u8, call: []const u8, stats: []const u8) !void {
        const text = try self.decide(rerun, false);
        var lines = std.mem.splitScalar(u8, text, '\n');
        _ = lines.next();
        for ([_][]const u8{ align_row, call, stats }, [_][]const u8{ "align  ", "call   ", "stats  " }) |want, name| {
            const line = lines.next() orelse return error.TestUnexpectedResult;
            try testing.expectStringStartsWith(line, name);
            const row = line[name.len..];
            const gap = std.mem.indexOfScalar(u8, row, ' ') orelse row.len;
            try testing.expectEqualStrings(want, try std.fmt.allocPrint(self.arena.allocator(), "{s}: {s}", .{ row[0..gap], std.mem.trim(u8, row[gap..], " ") }));
        }
    }
};

const taken = "take: unchanged";

test "[unit] - [take]: a new folder with the same workflow and inputs takes every result" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.expect(&.{}, taken, taken, taken);
    try testing.expectEqualStrings("bam/a.bam\ncalls/a.vcf\nstats.txt\n", try p.decide(&.{}, true));
}

test "[unit] - [take]: a rule whose command, environment or input differs runs, and so do the rules after it" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.write("here", "wf.toml", try std.mem.replaceOwned(u8, p.arena.allocator(), flow, "du bam", "du -b bam"));
    try p.expect(&.{}, taken, taken, "run: command changed");
    try p.write("here", "wf.toml", flow);
    try p.write("here", "sheet.csv", "sheet_csv");
    try p.expect(&.{}, "run: sheet.csv differs here", "run: producer align runs", "run: producer align runs");
    try p.write("here", "sheet.csv", "sheet.csv");
    try p.expect(&.{}, taken, taken, taken);
    try p.recordAs(other_env);
    try p.expect(&.{}, "run: environment changed: LANG", "run: producer align runs", "run: producer align runs");
}

test "[unit] - [take]: a result that was changed or is gone there is not taken" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.write("there", "calls/a.vcf", "edited");
    const a = p.arena.allocator();
    try p.expect(&.{}, taken, try std.fmt.allocPrint(a, "run: changed since it was made: {s}/calls/a.vcf", .{p.there}), taken);
    try sys.unlink(testing.allocator, try std.fs.path.join(a, &.{ p.there, "calls/a.vcf" }));
    try p.expect(&.{}, taken, try std.fmt.allocPrint(a, "run: output missing: {s}/calls/a.vcf", .{p.there}), taken);
}

test "[unit] - [take]: a rule named by --rerun-rule runs, and what it writes is not taken for others" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.expect(&.{"call"}, taken, "run: rerun requested", taken);
    try p.expect(&.{"align"}, "run: rerun requested", "run: producer align runs", "run: producer align runs");
}

test "[unit] - [take]: an undeclared file that a command names must be the same in both folders" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.write("here", "call.sh", "call_sh");
    try p.expect(&.{}, taken, "run: call.sh, which its command names, differs here", taken);
    try sys.unlink(testing.allocator, try std.fs.path.join(p.arena.allocator(), &.{ p.here, "call.sh" }));
    try p.expect(&.{}, taken, "run: call.sh, which its command names, differs here", taken);
}

test "[unit] - [take]: an output that lies here already is left alone, unless it is the copy a killed launch made" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const a = p.arena.allocator();
    try p.write("here", "calls/a.vcf", "calls/a.vcf");
    try p.expect(&.{}, taken, "run: calls/a.vcf exists here", taken);
    const copy = try std.fs.path.join(a, &.{ p.here, "calls/a.vcf" });
    try sys.unlink(testing.allocator, copy);
    _ = try sys.copyFile(testing.allocator, try std.fs.path.join(a, &.{ p.there, "calls/a.vcf" }), copy, .whole);
    try p.expect(&.{}, taken, taken, taken);
}

test "[unit] - [take]: a rule that reads a folder runs when the folder holds another file here" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    try p.write("here", "bam/extra", "x");
    try p.expect(&.{}, taken, taken, "run: bam holds other files here");
}

test "[unit] - [take]: undeclared files go along from the folder of a taken output, and from elsewhere when its attempt wrote them" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const a = p.arena.allocator();
    _ = try p.s.dir("there/calls/work");
    _ = try p.s.dir("there/tmp");
    try p.write("there", "calls/a.vcf.tbi", "index");
    try p.write("there", "calls/work/part", "part");
    try p.write("there", "tmp/left", "left");
    try p.write("there", "run.log", "log");
    try testing.expectEqualStrings("bam/a.bam\ncalls/a.vcf\ncalls/a.vcf.tbi\ncalls/work/part\nstats.txt\n", try p.decide(&.{}, true));
    try testing.expectEqualStrings("bam/a.bam\nstats.txt\n", try p.decide(&.{"call"}, true));

    var st = try state.load(testing.allocator, try std.fs.path.join(a, &.{ p.there, ".kanit" }));
    defer st.deinit();
    for (st.data.rules.map.values()) |*e| e.finished = try kanit.records.timeText(a, sys.realNs() + std.time.ns_per_s);
    try st.save(testing.allocator);
    try p.write("here", "run.log", "its own");
    try testing.expectEqualStrings("bam/a.bam\ncalls/a.vcf\ncalls/a.vcf.tbi\ncalls/work/part\nstats.txt\ntmp/left\n", try p.decide(&.{}, true));
}

test "[regression] - [take]: a relative path that leaves the run folder is another file when the folders lie apart" {
    var p: Pair = undefined;
    try p.init("apart/here");
    defer p.deinit();
    const a = p.arena.allocator();
    _ = try p.s.file("ref.txt", "one");
    _ = try p.s.file("apart/ref.txt", "two");
    try p.both(try std.mem.replaceOwned(u8, a, flow, "input = [\"bam\"]", "input = [\"bam\", \"../ref.txt\"]"));
    try p.expect(&.{}, taken, taken, "run: ../ref.txt differs here");
    try sys.writeFile(testing.allocator, try std.fs.path.join(a, &.{ p.s.path, "apart/ref.txt" }), "one");
    try p.expect(&.{}, taken, taken, taken);
}

test "[unit] - [take]: an input folder of the user's is compared file by file, to its last level" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    for ([_][]const u8{ "there/ref", "here/ref", "there/ref/deep", "here/ref/deep" }) |d| _ = try p.s.dir(d);
    for ([_][]const u8{ "there", "here" }) |d| for ([_][]const u8{ "ref/a", "ref/deep/b" }) |f| try p.write(d, f, f);
    try p.both(try std.mem.replaceOwned(u8, p.arena.allocator(), flow, "input = [\"sheet.csv\"]", "input = [\"sheet.csv\", \"ref\"]"));
    try p.expect(&.{}, taken, taken, taken);
    try p.write("here", "ref/deep/b", "ref/deep/B");
    try p.expect(&.{}, "run: ref differs here", "run: producer align runs", "run: producer align runs");
}

test "[unit] - [take]: a rule for a sample the other folder never had is new, not missing an input" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const a = p.arena.allocator();
    try p.write("here", "s9.fq", "reads");
    try p.write("here", "wf.toml", try std.mem.replaceOwned(u8, a, flow, "name = \"stats\"\ninput = [\"bam\"]", "name = \"stats\"\ninput = [\"s9.fq\"]"));
    try p.expect(&.{}, taken, taken, "run: inputs changed");
    try p.write("here", "wf.toml", try std.mem.replaceOwned(u8, a, flow, "name = \"stats\"\ninput = [\"bam\"]", "name = \"stat9\"\ninput = [\"s9.fq\"]"));
    const text = try p.decide(&.{}, false);
    try testing.expect(std.mem.indexOf(u8, text, "stat9  run       no completed record\n") != null);
}

test "[unit] - [take]: what an earlier workflow there declared is not taken for an undeclared file" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    for ([_][]const u8{ "there/.kanit/launches", "there/.kanit/launches/L1" }) |d| _ = try p.s.dir(d);
    try p.write("there", "calls/old.vcf", "old");
    try p.write("there", "calls/a.idx", "index");
    try p.write("there", ".kanit/launches/L1/workflow", flow ++ "[[rules]]\nname = \"old\"\noutput = [\"calls/old.vcf\"]\nshell = \"old\"\nmemory = \"1M\"\n");
    try testing.expectEqualStrings("bam/a.bam\ncalls/a.idx\ncalls/a.vcf\nstats.txt\n", try p.decide(&.{}, true));
}

test "[unit] - [take]: taken results are recorded as if they had run here, with their attempts, digests and removed intermediates" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const a = p.arena.allocator();
    try p.both(try std.mem.replaceOwned(u8, a, flow, "output = [\"bam/a.bam\"]", "output = [\"bam/a.bam\"]\ncutoff = true"));
    for ([_][]const u8{ "launches", "launches/L1", "launches/L1/attempts", "launches/L1/attempts/call", "launches/L1/attempts/call/001" }) |d| _ = try p.s.dir(try std.fs.path.join(a, &.{ "there/.kanit", d }));
    const script = try std.fmt.allocPrint(a, "{f}", .{(try sys.stat(testing.allocator, try std.fs.path.join(a, &.{ p.there, "call.sh" }))).?});
    try p.write("there", ".kanit/launches/L1/launch.json", try std.fmt.allocPrint(a, "{{\"workdir\": \"{s}\"}}", .{p.there}));
    try p.write("there", ".kanit/launches/L1/attempts/call/001/record.json", try std.fmt.allocPrint(a, "{{\"wall_s\": 0.25, \"undeclared\": [{{\"path\": \"call.sh\", \"id\": \"{s}\"}}]}}", .{script}));
    try p.write("there", "calls/a.idx", "index");
    try sys.unlink(testing.allocator, try std.fs.path.join(a, &.{ p.there, "stats.txt" }));
    {
        var st = try state.load(testing.allocator, try std.fs.path.join(a, &.{ p.there, ".kanit" }));
        defer st.deinit();
        const o = st.data.rules.map.get("stats").?.outputs[0];
        try st.data.removed.map.put(st.allocator(), o.path, o.id);
        try st.save(testing.allocator);
    }

    const want = "3 taken, 3 files, 1 undeclared\nRULE   DECISION  WHY\nalign  reuse     unchanged\ncall   reuse     unchanged\nstats  reuse     unchanged\n0 to run, 3 to reuse\n";
    try testing.expectEqualStrings(want, try p.carry(null));
    const attempts = ".kanit/launches/L2/taken/L1/attempts";
    try p.made(&.{ ".kanit", ".kanit/launches", ".kanit/launches/L2", ".kanit/launches/L2/taken", ".kanit/launches/L2/taken/L1", attempts, attempts ++ "/align", attempts ++ "/align/001", attempts ++ "/call", attempts ++ "/call/001", attempts ++ "/stats", attempts ++ "/stats/001" }, &.{ "bam/a.bam", "calls/a.vcf", "calls/a.idx", ".kanit/state.json", ".kanit/launches/L2/taken/L1/launch.json", attempts ++ "/call/001/record.json" });

    var st = try state.load(testing.allocator, try std.fs.path.join(a, &.{ p.here, ".kanit" }));
    defer st.deinit();
    const e = st.data.rules.map.get("align").?;
    const bam = (try sys.stat(testing.allocator, try std.fs.path.join(a, &.{ p.here, "bam/a.bam" }))).?;
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{f}", .{bam}), e.outputs[0].id);
    try testing.expectEqualStrings(&sys.sha256Bytes("bam/a.bam"), e.outputs[0].sha256.?);
    try testing.expectEqualStrings(finished, e.finished);
    try testing.expect(st.data.restored == null and st.data.removed.map.count() == 1);
    try testing.expectEqualStrings(p.there, (try kanit.records.takenFrom(testing.allocator, a, st.data.rules.map.get("call").?.attempt)).?);
    const record = try sys.readFile(testing.allocator, try std.fs.path.join(a, &.{ p.here, attempts, "call/001/record.json" }));
    defer testing.allocator.free(record);
    const here = try std.fmt.allocPrint(a, "{f}", .{(try sys.stat(testing.allocator, try std.fs.path.join(a, &.{ p.here, "call.sh" }))).?});
    try testing.expect(std.mem.indexOf(u8, record, here) != null and std.mem.indexOf(u8, record, script) == null and std.mem.indexOf(u8, record, "0.25") != null);
}

test "[unit] - [take]: a result behind a cutoff producer that runs comes along, and holds only for the bytes the producer had" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const a = p.arena.allocator();
    const cutoff = try std.mem.replaceOwned(u8, a, flow, "output = [\"bam/a.bam\"]", "output = [\"bam/a.bam\"]\ncutoff = true");
    try p.both(cutoff);
    try p.write("here", "wf.toml", try std.mem.replaceOwned(u8, a, cutoff, "align sheet.csv", "align -v sheet.csv"));
    try p.expect(&.{}, "run: command changed", "run: producer align runs; reused if its outputs repeat", "run: producer align runs");
    try testing.expectEqualStrings("calls/a.vcf\n", try p.decide(&.{}, true));
    try p.write("here", "call.sh", "call_sh");
    try p.expect(&.{}, "run: command changed", "run: producer align runs", "run: producer align runs");
    try p.write("here", "call.sh", "call.sh");

    const want = "0 taken, 1 files, 0 undeclared\nRULE   DECISION  WHY\nalign  run       no completed record\ncall   run       producer align runs; reused if its outputs repeat\nstats  run       producer align runs; reused if its outputs repeat\n3 to run, 0 to reuse\n";
    try testing.expectEqualStrings(want, try p.carry(null));
    const attempt = ".kanit/launches/L2/taken/L1/attempts/call";
    try p.made(&.{ ".kanit", ".kanit/launches", ".kanit/launches/L2", ".kanit/launches/L2/taken", ".kanit/launches/L2/taken/L1", ".kanit/launches/L2/taken/L1/attempts", attempt, attempt ++ "/001" }, &.{ "calls/a.vcf", ".kanit/state.json" });

    var l = try p.load(p.here);
    defer l.deinit();
    var st = try state.load(testing.allocator, try std.fs.path.join(a, &.{ p.here, ".kanit" }));
    defer st.deinit();
    const e = st.data.rules.map.get("call").?;
    const bam = l.wf.rules[0].output_abs[0];
    for ([_][]const u8{ "bam/a.bam", "bam/A.bam" }, [_]bool{ true, false }) |bytes, holds| {
        try p.write("here", "bam/a.bam", bytes);
        var ids = state.Identities.initFor(testing.allocator, &st);
        defer ids.deinit();
        var cut = try state.Cutoff.init(a, testing.allocator, &l.wf, &st, &ids, false);
        try cut.record(a, 0, &.{.{ .path = bam, .id = "new", .sha256 = try a.dupe(u8, &try sys.sha256File(testing.allocator, bam)) }});
        var missing: ?[]const u8 = null;
        const none = struct {
            pub fn get(_: @This(), _: usize) ?[]const u8 {
                return null;
            }
        }{};
        const k = (try state.ruleKey(a, &ids, &l.wf, l.g.parents[1], 1, &st, &cut, none, env, state.engine_key_text, "", &missing)).?;
        try testing.expectEqual(holds, try state.reuseCheck(testing.allocator, &ids, &e, &k) == .reuse);
    }
}

test "[failure] - [take]: an output that changes after the decision is refused, and no copy of it stays" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const change = struct {
        fn run(q: *Pair) !void {
            try q.write("there", "bam/a.bam", "written meanwhile");
        }
    }.run;
    try testing.expectEqualStrings(try std.fmt.allocPrint(p.arena.allocator(), "{s}/bam/a.bam changed while its results were taken", .{p.there}), try p.carry(change));
    try testing.expect(!sys.exists(testing.allocator, try std.fs.path.join(p.arena.allocator(), &.{ p.here, "bam/a.bam" })));
}

test "[failure] - [take]: a folder without records and the working directory itself are refused" {
    var p: Pair = undefined;
    try p.init("here");
    defer p.deinit();
    const there = p.there;
    p.there = try p.s.dir("empty");
    try testing.expectEqualStrings(try std.fmt.allocPrint(p.arena.allocator(), "{s} holds no kanit records", .{p.there}), try p.decide(&.{}, false));
    p.there = p.here;
    try testing.expectEqualStrings("--from names the working directory itself", try p.decide(&.{}, false));
    p.there = there;
}

test "[unit] - [sys]: a copied file keeps its bytes, mode and modification time, is a file of its own, and never replaces one" {
    var s = try Scratch.init();
    defer s.deinit();
    const gpa = testing.allocator;
    const bytes = try gpa.alloc(u8, (1 << 20) + 17);
    defer gpa.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i *% 31);
    const from = try s.file("from", bytes);
    {
        const fd = try sys.openRead(gpa, from);
        defer sys.close(fd);
        _ = try sys.check(std.os.linux.fchmod(fd, 0o754));
        _ = try sys.check(std.os.linux.futimens(fd, &.{ .{ .sec = 7, .nsec = 0 }, .{ .sec = 1_000_000_000, .nsec = 123 } }));
    }
    const to = try std.fs.path.join(gpa, &.{ s.path, "to" });
    try s.files.append(gpa, to);
    _ = try sys.copyFile(gpa, from, to, .whole);
    const x = (try sys.stat(gpa, from)).?;
    const y = (try sys.stat(gpa, to)).?;
    try testing.expect(x.ino != y.ino);
    try testing.expectEqual(x.mode, y.mode);
    try testing.expectEqual(x.mtime_ns, y.mtime_ns);
    try testing.expect(try sys.sameBytes(gpa, from, to));
    try testing.expectError(error.PathAlreadyExists, sys.copyFile(gpa, from, to, .whole));

    bytes[bytes.len - 1] +%= 1;
    try sys.writeFile(gpa, from, bytes);
    try testing.expect(!try sys.sameBytes(gpa, from, to));
    try sys.writeFile(gpa, from, bytes[0 .. bytes.len - 1]);
    try testing.expect(!try sys.sameBytes(gpa, from, to));
}
