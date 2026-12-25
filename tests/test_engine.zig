//! Unit tests of the engine's parts: containers and services, cgroup
//! pressure, and removing launch records.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const sys = kanit.sys;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const loadText = helpers.loadText;
const head = helpers.head;

test "[unit] - [pressure]: totals are read from their some and full lines" {
    const text = "some avg10=0.00 avg60=0.10 avg300=0.00 total=1234\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=56\n";
    try testing.expectEqual(@as(?u64, 1234), kanit.cgroup.pressureTotal(text, "some"));
    try testing.expectEqual(@as(?u64, 56), kanit.cgroup.pressureTotal(text, "full"));
    try testing.expectEqual(@as(?u64, null), kanit.cgroup.pressureTotal("garbage\n", "some"));
}

test "[unit] - [container]: mounts list each directory once with the access it needs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rule: workflow.Rule = undefined;
    rule.workdir_abs = null;
    rule.input_abs = &.{ "/w/in.txt", "/data/ref/genome.fa", "/data/ref/sub/index", "/data/reads/r1.fq" };
    rule.output_abs = &.{ "/w/out/a.txt", "/w/out/b.txt", "/w/top.txt" };
    const ms = try kanit.container.mounts(a, "/w", &rule, &.{"/data/ref"}, null);
    try testing.expectEqual(@as(usize, 4), ms.len);
    try testing.expectEqualStrings("/data/reads", ms[0].dir);
    try testing.expect(!ms[0].write);
    try testing.expectEqualStrings("/data/ref", ms[1].dir);
    try testing.expect(!ms[1].write);
    try testing.expectEqualStrings("/w", ms[2].dir);
    try testing.expect(ms[2].write);
    try testing.expectEqualStrings("/w/.kanit", ms[3].dir);
    try testing.expect(!ms[3].write);
    const scratch = "/w/.kanit/launches/L/attempts/r/001/scratch";
    const with_scratch = try kanit.container.mounts(a, "/w", &rule, &.{"/data/ref"}, scratch);
    try testing.expectEqual(@as(usize, 5), with_scratch.len);
    try testing.expectEqualStrings(scratch, with_scratch[4].dir);
    try testing.expect(with_scratch[4].write);

    rule.output_abs = &.{ "/w/out/a.txt", "/w/out/sub/b.txt" };
    const nested = try kanit.container.mounts(a, "/w", &rule, &.{}, null);
    try testing.expectEqualStrings("/w", nested[2].dir);
    try testing.expect(!nested[2].write);
    try testing.expectEqualStrings("/w/out", nested[3].dir);
    try testing.expect(nested[3].write);
    try testing.expectEqual(@as(usize, 4), nested.len);
}

test "[unit] - [graph]: a directory input depends on the rules whose log, benchmark or working files lie in it" {
    for ([_][]const u8{ "log = \"in/a.log\"\n", "benchmark = \"in/a.json\"\n", "workdir = \"in/w\"\n", "workdir = \"in\"\n" }) |writes| {
        var s = try Scratch.init();
        defer s.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var problem: workflow.Problem = .{};
        var wf = try loadText(&s, try std.mem.concat(a, u8, &.{
            head,                                                                                           "[[rules]]\nname = \"read\"\ninput = [\"in\"]\noutput = [\"r.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n",
            "[[rules]]\nname = \"write\"\noutput = [\"w.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n",       writes,
            "[[rules]]\nname = \"other\"\noutput = [\"inner/o.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n",
        }), &problem);
        defer wf.deinit();
        var g = try kanit.graph.build(testing.allocator, &wf, &problem);
        defer g.deinit();

        try testing.expectEqualSlices(usize, &.{1}, g.parents[0]);
        try testing.expect(g.produces(wf.rules[0].input_abs[0]));

        const v = try kanit.views.build(a, &wf, &g, &.{ true, true, true }, .{ .layer = .files });
        var out: std.Io.Writer.Allocating = .init(a);
        try kanit.views.writeDot(a, &out.writer, "t", v);
        try testing.expect(std.mem.indexOf(u8, out.written(), "/.") == null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "\"rule:write\" -> \"file:in") != null);
    }
}

test "[unit] - [graph]: a rule that joins a service depends on the rules writing what the service loads" {
    const svc = "[shared.idx]\npath = \"idx\"\ncontainer = \"img\"\ncommand = \"load idx\"\nmemory = \"1G\"\n\n" ++
        "[[rules]]\nname = \"build\"\noutput = [\"idx/SA\"]\nshell = \"true\"\nmemory = \"1M\"\n";
    const user = "[[rules]]\nname = \"use\"\noutput = [\"u\"]\ncontainer = \"img\"\nshell = \"true\"\n[rules.resources]\nmemory = \"1M\"\nshared = [\"idx\"]\n";
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ svc ++ user, &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    try testing.expectEqualSlices(usize, &.{0}, g.parents[1]);
    try testing.expect(g.produces(wf.rules[1].input_abs[0]));

    var s2 = try Scratch.init();
    defer s2.deinit();
    const writes = "[[rules]]\nname = \"use\"\noutput = [\"idx/extra\"]\ncontainer = \"img\"\nshell = \"true\"\n[rules.resources]\nmemory = \"1M\"\nshared = [\"idx\"]\n";
    var wf2 = try helpers.loadTextLines(&s2, head ++ svc ++ writes, &problem);
    defer wf2.deinit();
    try testing.expectError(error.Invalid, kanit.graph.build(testing.allocator, &wf2, &problem));
    defer testing.allocator.free(problem.message);
    try testing.expect(std.mem.endsWith(u8, problem.message, ": rule use joins service 'idx' and writes idx/extra, which the service loads; the service would start before the file exists"));
}

test "[regression] - [workflow]: a file mounted into a service is an input of every rule that joins it" {
    const text = "[shared.idx]\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"1G\"\nmounts = { \"conf/load.cfg\" = \"/cfg\" }\n\n" ++
        "[[rules]]\nname = \"conf\"\noutput = [\"conf/load.cfg\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"use\"\noutput = [\"u\"]\ncontainer = \"img\"\nshell = \"true\"\n[rules.resources]\nmemory = \"1M\"\nshared = [\"idx\"]\n";
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ text, &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();

    try testing.expectEqual(@as(usize, 1), wf.rules[1].input.len);
    try testing.expectEqualStrings("conf/load.cfg", wf.rules[1].input[0]);
    try testing.expectEqualSlices(usize, &.{0}, g.parents[1]);
}

test "[unit] - [graph]: a directory input depends on every rule writing inside it, and not on a sibling" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[[rules]]\nname = \"w1\"\noutput = [\"d/a.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"w2\"\noutput = [\"d/sub/b.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"sib\"\noutput = [\"d-x/c.txt\", \"d.y\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"read\"\ninput = [\"d\"]\noutput = [\"n.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, g.parents[3]);
    try testing.expect(g.produces(wf.rules[3].input_abs[0]));
}

test "[unit] - [container]: a service runs in a shareable IPC namespace in its own /tmp and waits on its stop FIFO" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try kanit.container.runArgv(a, .{ .podman = "podman", .name = "n", .image_id = "id", .root = "/w", .launch = "l", .cgroup_parent = null, .mounts = &.{}, .env = &.{}, .service = true, .script = "/w/s.sh" });
    var ipc = false;
    for (argv, 0..) |arg, i| {
        ipc = ipc or std.mem.eql(u8, arg, "--ipc=shareable");
        if (std.mem.eql(u8, arg, "--workdir")) try testing.expectEqualStrings("/tmp", argv[i + 1]);
    }
    try testing.expect(ipc);
    const script = try kanit.container.serviceScript(a, "load");
    try testing.expect(std.mem.indexOf(u8, script, "{\nload\n} </dev/null >&2\necho ready\nread -r _ < \"$KANIT_SERVICE_STOP\" || true\n") != null);
}

test "[unit] - [containers]: an image's inspect line gives its ID and the registry digests Podman lists" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pulled = kanit.container.parseInspect(a, "a2fb83af [\"quay.io/biocontainers/arriba@sha256:702a3e8d\",\"localhost/arriba@sha256:702a3e8d\"]\n").?;
    try testing.expectEqualStrings("a2fb83af", pulled.id);
    try testing.expectEqual(@as(usize, 2), pulled.digests.len);
    try testing.expectEqualStrings("quay.io/biocontainers/arriba@sha256:702a3e8d", pulled.digests[0]);
    try testing.expectEqualStrings("localhost/arriba@sha256:702a3e8d", pulled.digests[1]);
    for ([_][]const u8{ "06f472f4 []\n", "06f472f4 null\n", "06f472f4\n", "06f472f4 [unreadable" }) |line| {
        const local = kanit.container.parseInspect(a, line).?;
        try testing.expectEqualStrings("06f472f4", local.id);
        try testing.expectEqual(@as(usize, 0), local.digests.len);
    }
    try testing.expect(kanit.container.parseInspect(a, " \n") == null);
    try testing.expect(kanit.container.parseInspect(a, "") == null);
}

test "[unit] - [container]: an image mount becomes a read-only bind mount at its target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = [_]workflow.ImageMount{.{ .source = "p/report.py", .source_abs = "/w/p/report.py", .target = "/opt/lib/report.py" }};
    const argv = try kanit.container.runArgv(a, .{ .podman = "podman", .name = "n", .image_id = "id", .root = "/w", .launch = "l", .cgroup_parent = null, .mounts = &.{}, .env = &.{}, .image_mounts = &m, .script = "/w/s.sh" });
    var found = false;
    for (argv) |arg| found = found or std.mem.eql(u8, arg, "type=bind,src=/w/p/report.py,dst=/opt/lib/report.py,ro");
    try testing.expect(found);
}

test "[edge] - [container]: a mount keeps a path with colons, commas and quotes whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = [_]kanit.container.Mount{ .{ .dir = "/w/12:30", .write = true }, .{ .dir = "/w/a,\"b\"", .write = false } };
    const argv = try kanit.container.runArgv(a, .{ .podman = "podman", .name = "n", .image_id = "id", .root = "/w", .launch = "l", .cgroup_parent = null, .mounts = &m, .env = &.{}, .script = "/w/s.sh" });
    var found: usize = 0;
    for (argv) |arg| {
        found += @intFromBool(std.mem.eql(u8, arg, "type=bind,src=/w/12:30,dst=/w/12:30"));
        found += @intFromBool(std.mem.eql(u8, arg, "type=bind,\"src=/w/a,\"\"b\"\"\",\"dst=/w/a,\"\"b\"\"\",ro"));
    }
    try testing.expectEqual(@as(usize, 2), found);
}

test "[unit] - [state]: the files of a shared input are listed whole, whatever their names hold" {
    var s = try Scratch.init();
    defer s.deinit();
    const d = try s.dir("ref");
    _ = try s.file("ref/a\tb.bin", "x" ** 5000);
    _ = try s.file("ref/c.bin", "y");
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| testing.allocator.free(f);
        files.deinit(testing.allocator);
    }
    var failed: ?[]u8 = null;

    try kanit.state.listFiles(testing.allocator, d, &files, &failed);

    try testing.expectEqual(@as(usize, 2), files.items.len);
    for (files.items) |f| try testing.expect((try sys.stat(testing.allocator, f)) != null);
    try testing.expectEqual(@as(u64, 3 * 4096), try kanit.state.pageBytes(testing.allocator, d, &failed));
}

test "[edge] - [clean]: removing a launch directory does not follow symlinks out of it" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try s.dir("keep");
    _ = try s.file("keep/precious", "data");
    const gone = try std.fs.path.join(testing.allocator, &.{ s.path, "gone" });
    defer testing.allocator.free(gone);
    try sys.mkdir(testing.allocator, gone);
    const inner = try std.fs.path.join(testing.allocator, &.{ gone, "sub" });
    defer testing.allocator.free(inner);
    try sys.mkdir(testing.allocator, inner);
    try sys.writeFile(testing.allocator, try std.fs.path.join(a, &.{ inner, "f" }), "12345");
    try s.link("gone/sub/to-keep", "../../keep");
    const fd = try sys.openRead(testing.allocator, s.path);
    defer sys.close(fd);
    const bytes = try kanit.clean.removeAt(testing.allocator, fd, "gone", false);
    try testing.expect(bytes >= 5);
    try testing.expect(!sys.exists(testing.allocator, gone));
    try testing.expect(sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, "keep/precious" })));
}

test "[unit] - [views]: focus expressions name a rule and its depths" {
    const Focus = kanit.views.Focus;
    const up = Focus.parse("+align", null).?;
    try testing.expectEqualStrings("align", up.rule);
    try testing.expectEqual(@as(?u32, Focus.all), up.up);
    try testing.expectEqual(@as(?u32, null), up.down);
    const down = Focus.parse("align+2", null).?;
    try testing.expectEqual(@as(?u32, 2), down.down);
    try testing.expectEqual(@as(?u32, null), down.up);
    const both = Focus.parse("1+align+", null).?;
    try testing.expectEqual(@as(?u32, 1), both.up);
    try testing.expectEqual(@as(?u32, Focus.all), both.down);
    try testing.expect(Focus.parse("align", null) == null);
    try testing.expect(Focus.parse("+", null) == null);
}

test "[unit] - [views]: steps collapse samples, and a shared input shows what loads and joins it" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[shared.genome]\npath = \"ref\"\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"1G\"\n\n" ++
        "[[rules]]\nname = \"index\"\noutput = [\"ref/SA\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"S1__align\"\noutput = [\"S1.bam\"]\ncontainer = \"img\"\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"genome\"]\n" ++
        "[[rules]]\nname = \"S2__align\"\noutput = [\"S2.bam\"]\ncontainer = \"img\"\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"genome\"]\n" ++
        "[[rules]]\nname = \"report\"\ninput = [\"S1.bam\", \"S2.bam\"]\noutput = [\"r.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mask = try a.alloc(bool, wf.rules.len);
    @memset(mask, true);

    const steps = try kanit.views.build(a, &wf, &g, mask, .{ .layer = .resources, .by_step = true });
    var kinds = [_]usize{0} ** 5;
    for (steps.nodes) |n| kinds[@intFromEnum(n.kind)] += 1;
    try testing.expectEqual(@as(usize, 3), kinds[@intFromEnum(kanit.views.NodeKind.step)]);
    try testing.expectEqual(@as(usize, 1), kinds[@intFromEnum(kanit.views.NodeKind.shared)]);
    var loads: usize = 0;
    var joins: usize = 0;
    for (steps.edges) |e| switch (e.kind) {
        .loads => loads += 1,
        .joins => joins += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), loads);
    try testing.expectEqual(@as(usize, 1), joins);

    const users = try kanit.views.build(a, &wf, &g, mask, .{ .users = "genome" });
    try testing.expectEqual(@as(usize, 4), users.nodes.len);

    const path = try kanit.views.whyPath(a, &wf, &g, mask, "index", "report");
    try testing.expectEqual(@as(usize, 3), path.len);
    try testing.expectEqualStrings("report", wf.rules[path[2]].name);
    try testing.expectError(error.NoPath, kanit.views.whyPath(a, &wf, &g, mask, "report", "index"));
    const narrow = try a.dupe(bool, mask);
    narrow[wf.ruleIndex("report").?] = false;
    try testing.expectError(error.NotSelected, kanit.views.whyPath(a, &wf, &g, narrow, "index", "report"));
}

test "[unit] - [run]: a rule's budget need counts its request, its client and each shared input once" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("ref.fa", "x" ** 5000);
    const text = head ++ "[shared.ref]\npath = \"ref.fa\"\n\n[shared.svc]\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"100M\"\n\n[shared.gone]\npath = \"missing-ref\"\n\n" ++
        "[[rules]]\nname = \"host\"\noutput = [\"h\"]\nshell = \"true\"\n[rules.resources]\nmemory = \"10M\"\nshared = [\"ref\"]\n" ++
        "[[rules]]\nname = \"box\"\noutput = [\"b\"]\ncontainer = \"img\"\nshell = \"true\"\n[rules.resources]\nmemory = \"10M\"\nshared = [\"ref\", \"svc\"]\n" ++
        "[[rules]]\nname = \"far\"\noutput = [\"f\"]\nshell = \"true\"\n[rules.resources]\nmemory = \"10M\"\nshared = [\"gone\"]\n";
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = try loadText(&s, text, &problem);
    defer wf.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: []const u8 = "";

    const sizes = try kanit.run.sharedSizes(testing.allocator, a, &wf, &.{ true, true, false }, &.{ true, true, false }, &failure);

    try testing.expectEqual(@as(u64, 1), sizes[0].?.mib);
    try testing.expectEqual(@as(u64, 100 + kanit.run.container_client_mib), sizes[1].?.reserve_mib);
    try testing.expect(sizes[2] == null);
    try testing.expectEqual(@as(u64, 10 + 1), kanit.run.neededMib(&wf.rules[0], sizes));
    try testing.expectEqual(@as(u64, 10 + kanit.run.container_client_mib + 1 + 100 + kanit.run.container_client_mib), kanit.run.neededMib(&wf.rules[1], sizes));
    try testing.expectError(error.Unmeasurable, kanit.run.sharedSizes(testing.allocator, a, &wf, &.{ false, false, true }, &.{ false, false, true }, &failure));
    try testing.expectEqualStrings("shared input gone (missing-ref): no such file or directory", failure);
}

const built_index = head ++ "[shared.ix]\npath = \"idx\"\n\n" ++
    "[[rules]]\nname = \"index\"\noutput = [\"idx/part\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"use\"\noutput = [\"u.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"ix\"]\n";

test "[unit] - [run]: a shared input is measured now, unless a rule that runs in the launch writes it" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("idx");
    _ = try s.file("idx/part", "x" ** 5000);
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = try loadText(&s, built_index, &problem);
    defer wf.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: []const u8 = "";

    const rebuilt = try kanit.run.sharedSizes(testing.allocator, a, &wf, &.{ true, true }, &.{ true, true }, &failure);
    try testing.expectEqual(@as(?usize, 0), rebuilt[0].?.written_by);
    try testing.expectEqual(@as(u64, 0), rebuilt[0].?.reserve_mib);

    const reused = try kanit.run.sharedSizes(testing.allocator, a, &wf, &.{ true, true }, &.{ false, true }, &failure);
    try testing.expectEqual(@as(?usize, null), reused[0].?.written_by);
    try testing.expectEqual(@as(u64, 8192), reused[0].?.bytes);
    try testing.expectEqual(@as(u64, 1), reused[0].?.reserve_mib);
}

test "[failure] - [graph]: a rule that writes into a shared input it maps is refused" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = try helpers.loadTextLines(&s, head ++ "[shared.ix]\npath = \"idx\"\n\n" ++
        "[[rules]]\nname = \"use\"\noutput = [\"idx/extra\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"ix\"]\n", &problem);
    defer wf.deinit();

    try testing.expectError(error.Invalid, kanit.graph.build(testing.allocator, &wf, &problem));

    try testing.expect(std.mem.endsWith(u8, problem.message, ": rule use uses shared input 'ix' and writes idx/extra in it; the input would be mapped before the file exists"));
}

test "[unit] - [cgroup]: counters are read from the cgroup files, and a missing file reads as unknown" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("memory.peak", "314572800\n");
    _ = try s.file("memory.events", "low 0\nhigh 0\nmax 3\noom 1\noom_kill 1\noom_group_kill 0\n");
    _ = try s.file("cpu.stat", "usage_usec 2500000\nuser_usec 2000000\nsystem_usec 500000\n");
    _ = try s.file("memory.pressure", "some avg10=0.00 avg60=0.00 avg300=0.00 total=77\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=5\n");
    _ = try s.file("memory.stat", "anon 1000\nfile 4096\n");

    const c = kanit.cgroup.read(testing.allocator, s.path);

    try testing.expectEqual(@as(?u64, 314572800), c.memory_peak);
    try testing.expectEqual(@as(?u64, null), c.memory_current);
    try testing.expectEqual(@as(u64, 1), c.oom_kill);
    try testing.expectEqual(@as(u64, 3), c.memory_max_events);
    try testing.expectEqual(@as(?u64, 2500000), c.cpu_usage_usec);
    try testing.expectEqual(@as(?u64, 77), c.memory_some_us);
    try testing.expectEqual(@as(?u64, 5), c.memory_full_us);
    try testing.expectEqual(@as(?u64, null), c.io_some_us);
    try testing.expectEqual(@as(?u64, 4096), c.file);
}

test "[unit] - [views]: a service whose path is one rule's output shows that rule as what it loads" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[shared.idx]\npath = \"idx.bin\"\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"1G\"\n\n" ++
        "[[rules]]\nname = \"make\"\noutput = [\"idx.bin\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"use\"\noutput = [\"u.txt\"]\ncontainer = \"img\"\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"idx\"]\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mask = try a.alloc(bool, wf.rules.len);
    @memset(mask, true);
    const v = try kanit.views.build(a, &wf, &g, mask, .{ .users = "idx" });
    var loads: usize = 0;
    for (v.edges) |e| loads += @intFromBool(e.kind == .loads);
    try testing.expectEqual(@as(usize, 1), loads);
}

test "[unit] - [views]: a focus on a rule named with digits reads as that rule" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[[rules]]\nname = \"12\"\noutput = [\"a.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"b\"\ninput = [\"a.txt\"]\noutput = [\"b.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    const Focus = kanit.views.Focus;
    const down = Focus.parse("12+", &wf).?;
    try testing.expectEqualStrings("12", down.rule);
    try testing.expectEqual(@as(?u32, Focus.all), down.down);
    try testing.expectEqual(@as(?u32, null), down.up);
    const up = Focus.parse("1+b", &wf).?;
    try testing.expectEqualStrings("b", up.rule);
    try testing.expectEqual(@as(?u32, 1), up.up);
}

test "[failure] - [process]: a program on PATH must be executable, and a later one is found" {
    var s = try Scratch.init();
    defer s.deinit();
    const plain = try s.dir("plain");
    const exec = try s.dir("exec");
    _ = try s.file("plain/tool", "#!/bin/sh\n");
    const real = try s.file("exec/tool", "#!/bin/sh\n");
    const z = try testing.allocator.dupeZ(u8, real);
    defer testing.allocator.free(z);
    _ = try sys.check(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, z, 0o755));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const path_env = try std.fmt.allocPrint(arena.allocator(), "{s}:{s}", .{ plain, exec });

    const found = try kanit.process.findProgram(testing.allocator, arena.allocator(), path_env, "tool");

    try testing.expectEqualStrings(real, found.?);
}

test "[regression] - [process]: a child tells its guard of itself before its program starts, and the caller takes it back when none starts" {
    const linux = std.os.linux;
    var pipe: [2]i32 = undefined;
    _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
    defer sys.close(pipe[0]);
    const devnull = try sys.openRead(testing.allocator, "/dev/null");
    defer sys.close(devnull);
    const none = [_:null]?[*:0]const u8{"none"};
    const spec: kanit.process.Spec = .{ .path = "/var/tmp/kanit-test-no-such-program", .argv = &none, .envp = &none, .cwd = "/", .stdin = devnull, .stdout = devnull, .stderr = devnull, .guard = pipe[1] };
    try testing.expectError(error.ExecFailed, kanit.process.spawn(&spec));
    sys.close(pipe[1]);

    var buf: [64]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const k = try sys.read(pipe[0], buf[n..]);
        if (k == 0) break;
        n += k;
    }
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    const began = lines.next().?;
    const ended = lines.next().?;
    try testing.expect(began[0] == '+' and ended[0] == '-' and began.len > 1);
    try testing.expectEqualStrings(began[1..], ended[1..]);
    _ = try std.fmt.parseInt(u32, began[1..], 10);
    try testing.expectEqualStrings("", lines.rest());
}

test "[edge] - [files]: a file larger than 64 MiB is read whole" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("large", "first");
    const fd = try sys.openWrite(testing.allocator, path, .append);
    defer sys.close(fd);
    try sys.truncateFd(fd, (64 << 20) + 1);
    try sys.writeAll(fd, "last");
    const bytes = try sys.readFile(testing.allocator, path);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, (64 << 20) + 5), bytes.len);
    try testing.expect(std.mem.startsWith(u8, bytes, "first\x00") and std.mem.endsWith(u8, bytes, "\x00last"));
}

test "[failure] - [cgroup]: a group whose events cannot be read counts as still populated" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("cgroup.events", "populated 0\nfrozen 0\n");
    const empty = try kanit.cgroup.open(testing.allocator, s.path);
    defer sys.close(empty.dir);
    try testing.expect(!empty.populated());
    const unreadable = try kanit.cgroup.open(testing.allocator, try s.dir("unreadable"));
    defer sys.close(unreadable.dir);
    try testing.expect(unreadable.populated());
}

fn cleanScratch(s: *Scratch, a: std.mem.Allocator, opts: kanit.clean.Options, out: *std.Io.Writer) !kanit.clean.Result {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", try s.dir("no-podman"));
    return kanit.clean.run(testing.allocator, a, s.path, opts, null, &env, out);
}

test "[failure] - [clean]: --keep goes on past a launch it cannot remove" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ ".kanit", ".kanit/launches", ".kanit/launches/L1", ".kanit/launches/L2", ".kanit/launches/L3" }) |d| _ = try s.dir(d);
    const locked = try s.dir(".kanit/launches/L1/locked");
    _ = try s.file(".kanit/launches/L2/f", "x");
    _ = try s.file(".kanit/lock", "");
    const z = try a.dupeZ(u8, locked);
    _ = try sys.check(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, z, 0));
    defer _ = std.os.linux.fchmodat(std.os.linux.AT.FDCWD, z, 0o700);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const r = try cleanScratch(&s, a, .{ .keep = 1 }, &out.writer);

    try testing.expectEqual(@as(usize, 1), r.failed);
    try testing.expectEqual(@as(usize, 1), r.launches);
    try testing.expect(!sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".kanit/launches/L2" })));
    try testing.expect(sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".kanit/launches/L3" })));
    try testing.expect(std.mem.indexOf(u8, out.written(), "cannot remove launch L1") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "removed launch L2") != null);
}

test "[failure] - [clean]: --previous does not follow a launch directory that is a symlink" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ ".kanit", ".kanit/launches", "outside", "outside/attempts", "outside/attempts/r", "outside/attempts/r/001", "outside/attempts/r/001/previous" }) |d| _ = try s.dir(d);
    const kept = try s.file("outside/attempts/r/001/previous/0-out.txt", "elsewhere");
    for ([_][]const u8{ ".kanit/launches/L1", ".kanit/launches/L1/attempts", ".kanit/launches/L1/attempts/r", ".kanit/launches/L1/attempts/r/001", ".kanit/launches/L1/attempts/r/001/previous" }) |d| _ = try s.dir(d);
    const own = try s.file(".kanit/launches/L1/attempts/r/001/previous/0-out.txt", "own");
    try s.link(".kanit/launches/L0", "../../outside");
    _ = try s.file(".kanit/lock", "");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const r = try cleanScratch(&s, a, .{ .previous = true }, &out.writer);

    try testing.expect(sys.exists(testing.allocator, kept));
    try testing.expect(!sys.exists(testing.allocator, own));
    try testing.expectEqual(@as(usize, 1), r.previous);
}

test "[unit] - [clean]: a dry run leaves the records of an earlier kanit in .workz and lists what a clean would remove" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ ".workz", ".workz/launches", ".workz/launches/L1", ".workz/launches/L2" }) |d| _ = try s.dir(d);
    _ = try s.file(".workz/lock", "");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const r = try cleanScratch(&s, a, .{ .keep = 1, .dry_run = true }, &out.writer);

    try testing.expectEqual(@as(usize, 1), r.launches);
    try testing.expectEqualStrings("would remove launch L1\n", out.written());
    try testing.expect((try sys.lstat(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".workz" }))).?.isDir());
    try testing.expect(!sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".kanit" })));
    _ = try s.dir(".kanit");
    try testing.expectError(error.TwoRecordDirs, kanit.clean.run(testing.allocator, a, s.path, .{ .dry_run = true }, null, &std.process.Environ.Map.init(testing.allocator), &out.writer));
}

fn launchesFixture(s: *Scratch, a: std.mem.Allocator) !void {
    for ([_][]const u8{ ".kanit", ".kanit/launches", ".kanit/launches/L1", ".kanit/launches/L2", ".kanit/launches/L3", ".kanit/launches/L4" }) |d| _ = try s.dir(d);
    for ([_][]const u8{ "L1", "L2", "L3", "L4" }) |n| _ = try s.file(try std.fmt.allocPrint(a, ".kanit/launches/{s}/f", .{n}), "data");
    _ = try s.file(".kanit/lock", "");
    _ = try s.file(".kanit/state.json", try std.fmt.allocPrint(a, "{{\"format_version\": 4, \"files\": {{}}, \"envs\": {{}}, \"manifest\": {{}}, \"rules\": {{\"a\": {{\"key\": \"k\", \"command\": \"c\", \"env\": \"e\", \"request\": \"r\", \"writes\": \"w\", \"inputs\": \"i\", \"parents\": \"p\", \"engine\": \"g\", \"outputs\": [], \"attempt\": \"{s}/.kanit/launches/L4/attempts/a/001\", \"finished\": \"f\"}}, \"b\": {{\"key\": \"k\", \"command\": \"c\", \"env\": \"e\", \"request\": \"r\", \"writes\": \"w\", \"inputs\": \"i\", \"parents\": \"p\", \"engine\": \"g\", \"outputs\": [], \"attempt\": \"{s}/.kanit/launches/L1/attempts/b/001\", \"finished\": \"f\"}}}}}}", .{ s.path, s.path }));
}

test "[unit] - [clean]: --dry-run lists the launches --keep would remove and removes none" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try launchesFixture(&s, a);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const r = try cleanScratch(&s, a, .{ .keep = 1, .dry_run = true }, &out.writer);

    try testing.expectEqual(@as(usize, 2), r.launches);
    try testing.expectEqual(@as(usize, 1), r.kept_for_records);
    try testing.expectEqualStrings("would remove launch L2\nwould remove launch L3\n", out.written());
    for ([_][]const u8{ "L1", "L2", "L3", "L4" }) |n| try testing.expect(sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".kanit/launches", n })));
}

test "[unit] - [clean]: --keep removes the older launches and keeps one that holds a recorded attempt" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try launchesFixture(&s, a);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const r = try cleanScratch(&s, a, .{ .keep = 1 }, &out.writer);

    try testing.expectEqual(@as(usize, 2), r.launches);
    try testing.expectEqual(@as(usize, 1), r.kept_for_records);
    try testing.expectEqualStrings("removed launch L2\nremoved launch L3\n", out.written());
    for ([_]struct { name: []const u8, kept: bool }{ .{ .name = "L1", .kept = true }, .{ .name = "L2", .kept = false }, .{ .name = "L3", .kept = false }, .{ .name = "L4", .kept = true } }) |c|
        try testing.expectEqual(c.kept, sys.exists(testing.allocator, try std.fs.path.join(a, &.{ s.path, ".kanit/launches", c.name })));
}

test "[unit] - [cgroup]: a caller's ceiling reads memory.max and cpu.max, and travels as text" {
    try testing.expectEqual(@as(?u64, 512), kanit.cgroup.memoryCeiling("536870912\n"));
    try testing.expectEqual(@as(?u64, null), kanit.cgroup.memoryCeiling("max\n"));
    try testing.expectEqual(@as(?u64, null), kanit.cgroup.memoryCeiling("lots\n"));
    try testing.expectEqual(@as(?u32, 8), kanit.cgroup.cpuCeiling("800000 100000\n"));
    try testing.expectEqual(@as(?u32, 1), kanit.cgroup.cpuCeiling("50000 100000\n"));
    try testing.expectEqual(@as(?u32, null), kanit.cgroup.cpuCeiling("max 100000\n"));
    try testing.expectEqual(@as(?u32, null), kanit.cgroup.cpuCeiling("100000 0\n"));
    const text = try kanit.cgroup.ceilingText(testing.allocator, .{ .threads = 4, .memory_mib = 2048 });
    defer testing.allocator.free(text);
    const back = kanit.cgroup.parseCeiling(text);
    try testing.expectEqual(@as(?u32, 4), back.threads);
    try testing.expectEqual(@as(?u64, 2048), back.memory_mib);
    const none = kanit.cgroup.parseCeiling("0,0");
    try testing.expectEqual(@as(?u32, null), none.threads);
    try testing.expectEqual(@as(?u64, null), none.memory_mib);
}

test "[unit] - [cgroup]: the ceiling is the tightest limit along the caller's cgroup path" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("a");
    _ = try s.dir("a/b");
    _ = try s.file("memory.max", "max\n");
    _ = try s.file("a/memory.max", "1073741824\n");
    _ = try s.file("a/cpu.max", "400000 100000\n");
    _ = try s.file("a/b/memory.max", "2147483648\n");
    _ = try s.file("a/b/cpu.max", "200000 100000\n");
    const c = kanit.cgroup.ceilingOf(testing.allocator, s.path, "1:name=systemd:/x\n0::/a/b\n");
    try testing.expectEqual(@as(?u64, 1024), c.memory_mib);
    try testing.expectEqual(@as(?u32, 2), c.threads);
    const top = kanit.cgroup.ceilingOf(testing.allocator, s.path, "0::/\n");
    try testing.expectEqual(@as(?u64, null), top.memory_mib);
    try testing.expectEqual(@as(?u32, null), top.threads);
    const none = kanit.cgroup.ceilingOf(testing.allocator, s.path, "1:name=systemd:/a\n");
    try testing.expectEqual(@as(?u64, null), none.memory_mib);
}

test "[unit] - [run]: the default budget stays inside the caller's ceiling" {
    try testing.expectEqual(@as(u32, 1), kanit.run.defaultThreads(.{ .threads = 1 }));
    try testing.expectEqual(@as(u64, 768), kanit.run.defaultMemoryMib(testing.allocator, .{ .memory_mib = 1024 }));
    try testing.expect(kanit.run.defaultThreads(.{}) >= 1);
}

test "[unit] - [reads]: a read is declared when it is, or lies under, a path the rule declares" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: kanit.workflow.Problem = .{};
    var wf = try helpers.loadText(&s, helpers.head ++
        \\[[rules]]
        \\name = "r"
        \\input = ["data.txt", "refs"]
        \\output = ["out/r.txt"]
        \\log = "logs/r.log"
        \\workdir = "work/r"
        \\shell = "true"
        \\memory = "1M"
        \\
    , &problem);
    defer wf.deinit();
    const r = &wf.rules[0];
    const a = testing.allocator;
    const attempt = try std.fs.path.join(a, &.{ s.path, ".kanit/launches/L/attempts/r/001" });
    defer a.free(attempt);
    for ([_][]const u8{ "data.txt", "refs/genome.fa", "out/r.txt", "logs/r.log", "work/r/tmp.bin", ".kanit/launches/L/attempts/r/001/command.sh" }) |rel| {
        const p = try std.fs.path.join(a, &.{ s.path, rel });
        defer a.free(p);
        try testing.expect(kanit.reads.declared(r, p, attempt));
    }
    for ([_][]const u8{ "qc/stats.txt", "data.txt.bak", "refsx/genome.fa", "work/rx/tmp.bin" }) |rel| {
        const p = try std.fs.path.join(a, &.{ s.path, rel });
        defer a.free(p);
        try testing.expect(!kanit.reads.declared(r, p, "/nowhere"));
    }
    try testing.expect(kanit.reads.within("/a/b", "/a"));
    try testing.expect(!kanit.reads.within("/ab", "/a"));
    try testing.expect(kanit.reads.within("/a", "/a"));
}
