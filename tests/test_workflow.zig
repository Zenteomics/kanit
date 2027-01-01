//! Unit tests of the workflow format: values, keys, labels, validation, the notes
//! of validate, and the graph.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const state = kanit.state;
const sys = kanit.sys;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const loadText = helpers.loadText;
const expectInvalid = helpers.expectInvalid;
const head = helpers.head;
const lint = kanit.lint;

test "[unit] - [workflow]: memory requests use K, M, G and T suffixes and default to MiB" {
    try testing.expectEqual(@as(?u64, 64), workflow.parseMemoryMib("64M"));
    try testing.expectEqual(@as(?u64, 64), workflow.parseMemoryMib("64"));
    try testing.expectEqual(@as(?u64, 2048), workflow.parseMemoryMib("2G"));
    try testing.expectEqual(@as(?u64, 2048), workflow.parseMemoryMib("2g"));
    try testing.expectEqual(@as(?u64, 1024 * 1024), workflow.parseMemoryMib("1T"));
    try testing.expectEqual(@as(?u64, 2), workflow.parseMemoryMib("2048K"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("512K"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("0"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib(""));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("lots"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("99999999999999999999G"));
}

test "[edge] - [workflow]: sizes stop where their bytes would pass a signed 64-bit count" {
    try testing.expectEqual(@as(?u64, 1025 << 20), workflow.parseMemoryMib("1025T"));
    try testing.expectEqual(@as(?u64, 8796093022207), workflow.parseMemoryMib("8796093022207M"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("8796093022208M"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("18446744073709551615M"));
}

test "[unit] - [workflow]: durations accept bare seconds and unit sequences" {
    try testing.expectEqual(@as(?u64, 90), workflow.parseDuration("90"));
    try testing.expectEqual(@as(?u64, 90), workflow.parseDuration("90s"));
    try testing.expectEqual(@as(?u64, 5400), workflow.parseDuration("1h30m"));
    try testing.expectEqual(@as(?u64, 86400), workflow.parseDuration("1d"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("0"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("1x"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("h"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("10m5"));
}

test "[unit] - [workflow]: the closest key hint uses edit distance" {
    const keys = [_][]const u8{ "input", "output", "shell", "memory" };
    try testing.expectEqualStrings("output", workflow.closest(&keys, "outptu").?);
    try testing.expectEqualStrings("shell", workflow.closest(&keys, "shel").?);
    try testing.expectEqual(@as(?[]const u8, null), workflow.closest(&keys, "container"));
    try testing.expectEqual(@as(usize, 3), workflow.editDistance("kitten", "sitting"));
    try testing.expectEqual(@as(usize, 0), workflow.editDistance("", ""));
}

test "[edge] - [paths]: within accepts only a path at or below the root" {
    try testing.expect(workflow.within("/w", "/w"));
    try testing.expect(workflow.within("/w", "/w/a/b"));
    try testing.expect(!workflow.within("/w", "/work/a"));
    try testing.expect(!workflow.within("/w/a", "/w"));
}

test "[unit] - [workflow]: format 1 accepts every rule field and every table" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        \\[defaults]
        \\threads = 2
        \\memory = "1G"
        \\
        \\[resource_groups.disk]
        \\max = 2
        \\
        \\[shared.ref]
        \\path = "ref"
        \\
        \\[[rules]]
        \\name = "a.b-c_1"
        \\input = ["in.txt", "/abs/in.txt"]
        \\output = ["out/a.txt"]
        \\shell = "true"
        \\priority = -5
        \\log = "logs/a.log"
        \\benchmark = "bench/a.json"
        \\diagnostics = ["out/a/Log.out"]
        \\version = "tool --version"
        \\retries = 2
        \\retry_on = ["memory", "timeout"]
        \\timeout = "1h30m"
        \\cutoff = true
        \\[rules.resources]
        \\threads = 4
        \\memory = "512M"
        \\memory_max = "2G"
        \\disk = "20G"
        \\groups = { disk = 1 }
        \\shared = ["ref"]
        \\
        \\[[rules]]
        \\name = "defaults"
        \\output = ["d.txt"]
        \\shell = "true"
        \\
    , &problem);
    defer wf.deinit();
    const r = wf.rules[0];
    try testing.expectEqual(@as(u32, 4), r.threads);
    try testing.expectEqual(@as(u64, 512), r.memory_mib);
    try testing.expectEqual(@as(?u64, 2048), r.memory_max_mib);
    try testing.expectEqual(@as(u64, 20 * 1024), r.disk_mib);
    try testing.expectEqual(@as(u64, 0), wf.rules[1].disk_mib);
    try testing.expectEqual(@as(?u64, null), wf.rules[1].memory_max_mib);
    try testing.expectEqual(@as(i64, -5), r.priority);
    try testing.expectEqual(@as(?u32, 2), r.retries);
    try testing.expect(r.retry_on.?.contains(.memory) and r.retry_on.?.contains(.timeout) and !r.retry_on.?.contains(.exit));
    try testing.expectEqual(@as(?kanit.workflow.RetryOn, null), wf.rules[1].retry_on);
    try testing.expectEqual(@as(?u64, 5400), r.timeout_s);
    try testing.expect(r.cutoff);
    try testing.expect(!wf.rules[1].cutoff);
    try testing.expectEqualStrings("disk", r.groups[0].name);
    try testing.expectEqualStrings("ref", r.shared[0]);
    try testing.expectEqualStrings("/abs/in.txt", r.input_abs[1]);
    try testing.expect(std.mem.endsWith(u8, r.output_abs[0], "/out/a.txt"));
    try testing.expectEqualStrings("out/a/Log.out", r.diagnostics[0]);
    try testing.expectEqualStrings("tool --version", r.version.?);
    try testing.expect(wf.rules[1].version == null);
    try testing.expect(std.mem.endsWith(u8, r.diagnostics_abs[0], "/out/a/Log.out"));
    try testing.expectEqual(@as(u32, 2), wf.rules[1].threads);
    try testing.expectEqual(@as(u64, 1024), wf.rules[1].memory_mib);
}

test "[failure] - [workflow]: a wrong key in one rule does not hide a wrong path in another" {
    var s = try Scratch.init();
    defer s.deinit();
    const msg = try problemsIn(&s, head ++ "[[rules]]\nname = \"a\"\noutput = [\"a.txt\"]\nshel = \"true\"\nshell = \"true\"\nmemory = \"1M\"\n" ++
        rule1("g", "input = [\"data/*.txt\"]\noutput = [\"g.txt\"]\n"));
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "unknown key 'shel' in a rule; did you mean 'shell'?") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule g: input 'data/*.txt' must be an explicit local path") != null);

    const bad_group = try problemsIn(&s, head ++ "[resource_groups.io]\nmax = 0\n" ++ rule1("a", "output = [\"a.txt\"]\ngroups = { io = 1 }\n"));
    defer testing.allocator.free(bad_group);
    try testing.expect(std.mem.indexOf(u8, bad_group, "undeclared") == null);
}

test "[failure] - [workflow]: an output, log or benchmark written as a directory is refused" {
    for ([_][2][]const u8{ .{ "output = [\"out/\"]", "out/" }, .{ "output = [\"out/.\"]", "out/." }, .{ "output = [\"o\"]\nlog = \"logs/\"", "logs/" }, .{ "output = [\"o\"]\nbenchmark = \"b/\"", "b/" } }) |c| {
        var buf: [512]u8 = undefined;
        var want: [128]u8 = undefined;
        try expectInvalid(
            try std.fmt.bufPrint(&buf, head ++ "[[rules]]\nname = \"r\"\n{s}\nshell = \"true\"\nmemory = \"1M\"\n", .{c[0]}),
            try std.fmt.bufPrint(&want, "rule r: '{s}' names a directory; list each file the rule writes in it", .{c[1]}),
        );
    }
}

test "[failure] - [workflow]: an input symlink to an output is refused before the output exists, also through a second symlink" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.link("direct", "out/p.txt");
    try s.link("second", "direct");
    try s.link("folder", "out");
    try s.link("loop", "loop");
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    const rule = "output = [\"{s}.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n";
    const text = head ++ "[[rules]]\nname = \"p\"\noutput = [\"out/p.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"a\"\ninput = [\"direct\"]\n" ++ std.fmt.comptimePrint(rule, .{"a"}) ++
        "[[rules]]\nname = \"b\"\ninput = [\"second\"]\n" ++ std.fmt.comptimePrint(rule, .{"b"}) ++
        "[[rules]]\nname = \"c\"\ninput = [\"folder/p.txt\"]\n" ++ std.fmt.comptimePrint(rule, .{"c"}) ++
        "[[rules]]\nname = \"d\"\ninput = [\"loop\"]\n" ++ std.fmt.comptimePrint(rule, .{"d"});

    try testing.expectError(error.Invalid, loadText(&s, text, &problem));

    try testing.expectEqual(@as(usize, 3), problem.count);
    for ([_][]const u8{ "rule a: declare the producer path instead of the symlink 'direct'", "rule b: declare the producer path instead of the symlink 'second'", "rule c: declare the producer path instead of the symlink 'folder/p.txt'" }) |want|
        try testing.expect(std.mem.indexOf(u8, problem.message, want) != null);
}

test "[unit] - [workflow]: a shared input can be a rule's output, or a folder that rules write into, and its users run after them" {
    const users = "[[rules]]\nname = \"use\"\noutput = [\"u.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"ix\"]\n" ++
        "[[rules]]\nname = \"other\"\noutput = [\"index.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n";
    for ([_][]const u8{
        "[shared.ix]\npath = \"idx/genome.bin\"\n\n[[rules]]\nname = \"index\"\noutput = [\"idx/genome.bin\"]\nshell = \"true\"\nmemory = \"1M\"\n",
        "[shared.ix]\npath = \"idx\"\n\n[[rules]]\nname = \"index\"\noutput = [\"idx/a.bin\", \"idx/b.bin\"]\nshell = \"true\"\nmemory = \"1M\"\n",
    }) |text| {
        var s = try Scratch.init();
        defer s.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var problem: workflow.Problem = .{};
        var wf = try loadText(&s, try std.mem.concat(arena.allocator(), u8, &.{ head, text, users }), &problem);
        defer wf.deinit();
        var g = try kanit.graph.build(testing.allocator, &wf, &problem);
        defer g.deinit();

        try testing.expect(wf.writesShared(0, 0));
        try testing.expect(!wf.writesShared(1, 0));
        try testing.expect(!wf.writesShared(2, 0));
        try testing.expectEqualSlices(usize, &.{0}, g.parents[1]);
        try testing.expectEqual(@as(usize, 0), g.parents[2].len);
    }
}

test "[unit] - [workflow]: a shared input's path is an input of the rules that use it" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        \\[shared.index]
        \\path = "ref/index"
        \\
        \\[shared.genome]
        \\path = "ref/star"
        \\container = "img"
        \\command = "true"
        \\memory = "1G"
        \\
        \\[[rules]]
        \\name = "uses"
        \\input = ["reads.fq"]
        \\output = ["a.bam"]
        \\shell = "true"
        \\memory = "1M"
        \\[rules.resources]
        \\shared = ["index"]
        \\
        \\[[rules]]
        \\name = "lists"
        \\input = ["./ref/index", "reads.fq"]
        \\output = ["b.bam"]
        \\shell = "true"
        \\memory = "1M"
        \\[rules.resources]
        \\shared = ["index"]
        \\
        \\[[rules]]
        \\name = "joins"
        \\output = ["c.bam"]
        \\container = "img"
        \\shell = "true"
        \\memory = "1M"
        \\[rules.resources]
        \\shared = ["genome"]
        \\
    , &problem);
    defer wf.deinit();
    const r = wf.rules[0];
    try testing.expectEqual(@as(usize, 2), r.input.len);
    try testing.expectEqualStrings("ref/index", r.input[1]);
    try testing.expect(std.mem.endsWith(u8, r.input_abs[1], "/ref/index"));
    try testing.expectEqual(@as(usize, 2), wf.rules[1].input.len);
    try testing.expectEqual(@as(usize, 1), wf.rules[2].input.len);
    try testing.expectEqualStrings("ref/star", wf.rules[2].input[0]);
}

test "[failure] - [workflow]: format 1 rejects unknown keys, bad values and unsafe paths" {
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nimage = \"img\"\n", "unknown key 'image'");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemroy = \"1M\"\n", "did you mean 'memory'?");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\n", "must declare memory");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nmemory = \"1M\"\n", "needs a shell command");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = []\nshell = \"true\"\nmemory = \"1M\"\n", "must declare output");
    try expectInvalid(head ++ "[[rules]]\nname = \"-x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "invalid rule name");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nretries = -1\n", "retries must be from 0 to 4294967295");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nretry_on = [\"disk\"]\n", "retry_on takes memory, timeout, signal, exit and output, not 'disk'");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nretry_on = [\"exit\", \"exit\"]\n", "lists 'exit' twice in retry_on");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1G\"\nmemory_max = \"512M\"\n", "memory_max 512M is below its memory 1G");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1G\"\nmemory_max = \"lots\"\n", "invalid memory_max 'lots'");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1G\"\ndisk = \"plenty\"\n", "invalid disk 'plenty'");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\ntimeout = \"soon\"\n", "invalid timeout");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\ncutoff = \"yes\"\n", "cutoff must be true or false");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\ninput = [\"*.bam\"]\n", "explicit local path");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"/tmp/x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "relative path inside the working directory");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\".kanit/x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "engine record directory");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\".workz/x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "engine record directory");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\ndiagnostics = [\"/var/log/x\"]\n", "diagnostics '/var/log/x' must be a relative path");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nversion = \" \"\n", "version must be a command");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\ngroups = { disk = 1 }\n", "undeclared resource group");
    try expectInvalid(head ++ "[resource_groups.disk]\nmax = 1\nwait = \"queue\"\n[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "unknown key 'wait' in a resource group");
    try expectInvalid(head ++ "[shared.ref]\npath = \"r\"\n[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"rfe\"]\n", "did you mean 'ref'?");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n[[rules]]\nname = \"x\"\noutput = [\"y\"]\nshell = \"true\"\nmemory = \"1M\"\n", "duplicate rule name");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\ninput = [\"x\"]\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "cannot overwrite its own input");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nlog = \"x\"\nshell = \"true\"\nmemory = \"1M\"\n", "overlaps a declared output");
    try expectInvalid("[workflow]\nname = \"t\"\nformat_version = 7\n[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "format_version 7 is not supported");
    try expectInvalid("[workflow\nname = 1\n", "line 1");
}

test "[unit] - [graph]: the order puts producers first and detects cycles" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[[rules]]\nname = \"c\"\ninput = [\"b\"]\noutput = [\"c\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"a\"\noutput = [\"a\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"b\"\ninput = [\"a\", \"a\"]\noutput = [\"b\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    try testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, g.order);
    try testing.expectEqualSlices(usize, &.{1}, g.parents[2]);
    var unknown: ?[]const u8 = null;
    const mask = try kanit.graph.select(testing.allocator, &wf, &g, &.{"b"}, &unknown);
    defer testing.allocator.free(mask);
    try testing.expectEqualSlices(bool, &.{ false, true, true }, mask);
    try testing.expectError(error.UnknownTarget, kanit.graph.select(testing.allocator, &wf, &g, &.{"zz"}, &unknown));

    var s2 = try Scratch.init();
    defer s2.deinit();
    var wf2 = try loadText(&s2, head ++
        "[[rules]]\nname = \"p\"\ninput = [\"q\"]\noutput = [\"p\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"q\"\ninput = [\"p\"]\noutput = [\"q\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf2.deinit();
    try testing.expectError(error.Cycle, kanit.graph.build(testing.allocator, &wf2, &problem));
    testing.allocator.free(problem.message);
}

test "[failure] - [graph]: a cycle error names the rules on the cycle in order" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try helpers.loadTextLines(&s, head ++
        "[[rules]]\nname = \"after\"\ninput = [\"y\"]\noutput = [\"after\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"x\"\ninput = [\"z\"]\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"y\"\ninput = [\"x\"]\noutput = [\"y\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"z\"\ninput = [\"y\"]\noutput = [\"z\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    try testing.expectError(error.Cycle, kanit.graph.build(testing.allocator, &wf, &problem));
    defer testing.allocator.free(problem.message);
    try testing.expect(std.mem.indexOf(u8, problem.message, "x -> y -> z -> x") != null or
        std.mem.indexOf(u8, problem.message, "y -> z -> x -> y") != null or
        std.mem.indexOf(u8, problem.message, "z -> x -> y -> z") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "after") == null);
    try testing.expect(problem.line > 0);
}

test "[unit] - [workflow]: undeclared labels are derived from the rule name and image" {
    const derive = kanit.workflow.deriveLabels;
    const nf = derive("pool_01_baseline__STAR_ALIGN", null);
    try testing.expectEqualStrings("STAR_ALIGN", nf.step);
    try testing.expectEqualStrings("pool_01_baseline", nf.sample.?);
    const one = derive("classify_03JW", null);
    try testing.expectEqualStrings("classify", one.step);
    try testing.expect(one.sample == null);
    try testing.expectEqualStrings("merge", derive("merge", null).step);
    try testing.expectEqualStrings("_x", derive("_x", null).step);
    try testing.expectEqualStrings("star", derive("align_s1", "quay.io/biocontainers/star:2.7.11b--h5ca1c30_8").tool.?);
    try testing.expectEqualStrings("multiqc", derive("report", "multiqc@sha256:0123").tool.?);
    try testing.expect(derive("report", null).tool == null);
    try testing.expect(derive("report", null).category == null);
}

test "[unit] - [workflow]: declared labels replace the derived ones and are not part of the rule key" {
    var s = try Scratch.init();
    defer s.deinit();
    const rule = "[[rules]]\nname = \"s1__align\"\noutput = [\"a.txt\"]\nshell = \"touch a.txt\"\nmemory = \"64M\"\n";
    var problem: workflow.Problem = .{};
    var plain = try loadText(&s, head ++ rule, &problem);
    defer plain.deinit();
    var labelled = try loadText(&s, head ++ rule ++ "step = \"STAR_ALIGN\"\ncategory = \"alignment\"\ntool = \"STAR 2.7.11b\"\n", &problem);
    defer labelled.deinit();
    const l = labelled.rules[0].labels;
    try testing.expectEqualStrings("STAR_ALIGN", l.step);
    try testing.expectEqualStrings("alignment", l.category.?);
    try testing.expectEqualStrings("STAR 2.7.11b", l.tool.?);
    try testing.expectEqualStrings("s1", l.sample.?);
    try testing.expect(l.declared.step and l.declared.category and l.declared.tool and !l.declared.sample);
    try testing.expectEqualStrings("align", plain.rules[0].labels.step);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ids = state.Identities.init(testing.allocator);
    defer ids.deinit();
    var missing: ?[]const u8 = null;
    const ka = (try state.computeKey(arena.allocator(), &ids, &plain.rules[0], plain.root, "/bin", &.{}, &.{}, "engine 1", null, "", &missing)).?;
    const kb = (try state.computeKey(arena.allocator(), &ids, &labelled.rules[0], labelled.root, "/bin", &.{}, &.{}, "engine 1", null, "", &missing)).?;
    try testing.expectEqualStrings(ka.key, kb.key);
}

test "[failure] - [workflow]: a label must be a short string without control characters" {
    const rule = head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n";
    try expectInvalid(rule ++ "step = \"\"\n", "step must be 1 to 200 characters");
    try expectInvalid(rule ++ "tool = \"a\\tb\"\n", "tool must be 1 to 200 characters without control characters");
    try expectInvalid(rule ++ "sample = 3\n", "sample must be a string");
    try expectInvalid(rule ++ "categry = \"qc\"\n", "did you mean 'category'?");
}

test "[edge] - [workflow]: rule line numbers stay right across many rules" {
    const rule = "[[rules]]\nname = \"r\"\noutput = [\"o\"]\nshell = \"true\"\nmemory = \"1M\"\n";
    try expectInvalid(head ++ rule ++ "[[rules]]\nname = \"s\"\noutput = [\"p\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"t\"\noutput = [\"q\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++ rule, "line 20: duplicate rule name 'r'");
}

fn problemsIn(s: *Scratch, text: []const u8) ![]const u8 {
    var problem: workflow.Problem = .{};
    errdefer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, loadText(s, text, &problem));
    return problem.message;
}

inline fn rule1(comptime name: []const u8, comptime fields: []const u8) []const u8 {
    return "[[rules]]\nname = \"" ++ name ++ "\"\n" ++ fields ++ "shell = \"true\"\nmemory = \"1M\"\n";
}

test "[failure] - [workflow]: an input reaching a declared output through a directory alias is refused" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("data");
    try s.link("alias", "data");

    const msg = try problemsIn(&s, head ++ rule1("a", "output = [\"data/x.txt\", \"data/sub/y.txt\"]\n") ++
        rule1("b", "input = [\"alias/x.txt\"]\noutput = [\"b.txt\"]\n") ++
        rule1("c", "input = [\"alias\"]\noutput = [\"c.txt\"]\n"));
    defer testing.allocator.free(msg);

    try testing.expect(std.mem.indexOf(u8, msg, "rule b: declare the producer path instead of the symlink 'alias/x.txt'") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule c: declare the producer path instead of the symlink 'alias'") != null);
}

test "[failure] - [workflow]: a writable path through a symlinked directory is refused" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("real");
    _ = try s.dir(".kanit");
    const outside = try s.dir("outside");
    _ = try s.dir("w");
    try s.link("alias", "real");
    try s.link("rec", ".kanit");
    try s.link("w/out", outside);

    const msg = try problemsIn(&s, head ++ rule1("a", "output = [\"real/o\"]\n") ++
        rule1("b", "output = [\"alias/o\"]\n") ++
        rule1("c", "output = [\"rec/o.txt\"]\nlog = \"rec/state.json\"\n") ++
        rule1("d", "output = [\"d.txt\"]\nbenchmark = \"alias/d.tsv\"\nworkdir = \"w/out/sub\"\n"));
    defer testing.allocator.free(msg);

    try testing.expect(std.mem.indexOf(u8, msg, "rule b: 'alias/o' passes through a symlinked directory; name it by its real path") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule c: 'rec/o.txt' passes through a symlinked directory; name it by its real path") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule c: 'rec/state.json' passes through a symlinked directory; name it by its real path") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule d: 'alias/d.tsv' passes through a symlinked directory; name it by its real path") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule d: workdir 'w/out/sub' passes through a symlinked directory; name it by its real path") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule a") == null);
}

test "[failure] - [workflow]: declarations that cannot all hold are refused" {
    var s = try Scratch.init();
    defer s.deinit();
    const a_log = try s.file("a.log", "");
    const b_log = try std.fs.path.join(testing.allocator, &.{ s.path, "b.log" });
    defer testing.allocator.free(b_log);
    const linux = std.os.linux;
    const az = try testing.allocator.dupeZ(u8, a_log);
    defer testing.allocator.free(az);
    const bz = try testing.allocator.dupeZ(u8, b_log);
    defer testing.allocator.free(bz);
    _ = try sys.check(linux.linkat(linux.AT.FDCWD, az, linux.AT.FDCWD, bz, 0));
    defer _ = linux.unlinkat(linux.AT.FDCWD, bz, 0);

    const empty = try problemsIn(&s, "[workflow]\nname = \" \"\n\n" ++
        "[[rules]]\nname = \"empty\"\noutput = [\"e.txt\"]\nshell = \"  \"\nmemory = \"1M\"\n");
    defer testing.allocator.free(empty);
    const msg = try problemsIn(&s, head ++
        rule1("files", "output = [\"a\", \"a/b\"]\nlog = \"a/c\"\n") ++
        rule1("wd", "output = [\"w.txt\"]\nworkdir = \"w.txt\"\n") ++
        rule1("la", "output = [\"la.txt\"]\nlog = \"a.log\"\n") ++
        rule1("lb", "output = [\"lb.txt\"]\nlog = \"b.log\"\n"));
    defer testing.allocator.free(msg);

    try testing.expect(std.mem.indexOf(u8, empty, "workflow.name must not be empty") != null);
    try testing.expect(std.mem.indexOf(u8, empty, "rule empty: shell is empty") != null);
    for ([_][]const u8{
        "rule files: 'a/b' needs 'a' to be a directory, but rule files writes that path as a file",
        "rule files: 'a/c' needs 'a' to be a directory, but rule files writes that path as a file",
        "rule wd: workdir 'w.txt' is a directory, but rule wd writes that path as a file",
        "a log or benchmark is a hard link to a log or benchmark of rule l",
    }) |want| if (std.mem.indexOf(u8, msg, want) == null) {
        std.debug.print("message: {s}\nexpected to contain: {s}\n", .{ msg, want });
        return error.TestUnexpectedResult;
    };
}

test "[failure] - [workflow]: a rule cannot write inside its own directory input" {
    var s = try Scratch.init();
    defer s.deinit();

    const msg = try problemsIn(&s, head ++ rule1("a", "input = [\"d\"]\noutput = [\"d/result\"]\n") ++
        rule1("b", "input = [\".\"]\noutput = [\"b.txt\"]\nlog = \"logs/b.log\"\n") ++
        rule1("c", "input = [\"e\"]\noutput = [\"c.txt\"]\nworkdir = \"e/tmp\"\n") ++
        rule1("ok", "input = [\"d-other\"]\noutput = [\"d-other.txt\"]\n"));
    defer testing.allocator.free(msg);

    try testing.expect(std.mem.indexOf(u8, msg, "rule a: 'd/result' is inside its directory input 'd'; write it outside that directory") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule b: 'b.txt' is inside its directory input '.'; write it outside that directory") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule b: 'logs/b.log' is inside its directory input '.'; write it outside that directory") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule c: workdir 'e/tmp' is inside its directory input 'e'; write it outside that directory") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "rule ok") == null);
}

test "[failure] - [workflow]: a shared timeout belongs to a service" {
    try expectInvalid(head ++ "[shared.ref]\npath = \"ref\"\ntimeout = \"1m\"\n", "timeout limits a service's loading");
    try expectInvalid(head ++ "[shared.svc]\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"1G\"\ntimeout = \"soon\"\n", "invalid timeout 'soon'");
}

test "[unit] - [workflow]: an error shows its source line, with a caret under a known column" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try workflow.snippet(&out.writer, "a = 1\noutput = [\"a\" \"b\"]\n", 2, 15);
    try testing.expectEqualStrings("  2 | output = [\"a\" \"b\"]\n    |               ^\n", out.written());
    out.clearRetainingCapacity();
    try workflow.snippet(&out.writer, "x\ny\n", 1, 0);
    try testing.expectEqualStrings("  1 | x\n", out.written());
}

test "[failure] - [workflow]: a bad comment after an array element or inline-table entry frees each value once" {
    try expectInvalid(head ++ "a = [\"x\" # c\x01\n]\n", "control character U+0001 not allowed in comment");
    try expectInvalid(head ++ "a = { b = \"x\" # c\x01\n}\n", "control character U+0001 not allowed in comment");
}

test "[edge] - [workflow]: numbers and names go as far as their integers and file names do" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ "[resource_groups.disk]\nmax = 4294967295\n[shared." ++ "s" ** 233 ++ "]\npath = \"ref\"\n[[rules]]\nname = \"" ++ "r" ** 255 ++ "\"\noutput = [\"x\"]\nshell = \"true\"\nretries = 100\npriority = -9000000000\n[rules.resources]\nthreads = 5000\nmemory = \"2000T\"\ngroups = { disk = 2000000 }\n", &problem);
    defer wf.deinit();
    const r = wf.rules[0];
    try testing.expectEqual(@as(?u32, 100), r.retries);
    try testing.expectEqual(@as(u32, 5000), r.threads);
    try testing.expectEqual(@as(u64, 2000 << 20), r.memory_mib);
    try testing.expectEqual(@as(i64, -9000000000), r.priority);
    try testing.expectEqual(@as(u32, 2000000), r.groups[0].count);
    try expectInvalid(head ++ "[[rules]]\nname = \"" ++ "r" ** 256 ++ "\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\n", "has 256 characters; its attempts are kept in a directory of that name, which can take 255");
    try expectInvalid(head ++ "[shared." ++ "s" ** 234 ++ "]\npath = \"ref\"\n", "has 234 characters; its records are files of that name, which can take 233");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x\"]\nshell = \"true\"\nmemory = \"1M\"\nthreads = 4294967296\n", "threads must be from 1 to 4294967295");
}

test "[failure] - [workflow]: service retries and mounts need a service" {
    try expectInvalid(head ++ "[shared.svc]\ncontainer = \"img\"\ncommand = \"load\"\nmemory = \"1G\"\nretries = -1\n", "retries must be from 0 to 4294967295");
    try expectInvalid(head ++ "[shared.ref]\npath = \"ref\"\nretries = 1\n", "retries start a service again");
    try expectInvalid(head ++ "[shared.ref]\npath = \"ref\"\nmounts = { \"a\" = \"/b\" }\n", "mounts place host files inside a service's image");
}

test "[unit] - [workflow]: a thread override sets every rule of its step and no other" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        \\[[rules]]
        \\name = "align_s1"
        \\output = ["a1"]
        \\shell = "true"
        \\memory = "1M"
        \\[[rules]]
        \\name = "align_s2"
        \\output = ["a2"]
        \\shell = "true"
        \\memory = "1M"
        \\[[rules]]
        \\name = "count"
        \\output = ["c"]
        \\shell = "true"
        \\memory = "1M"
        \\
    , &problem);
    defer wf.deinit();
    try testing.expectEqual(@as(usize, 2), wf.overrideThreads("align", 16));
    try testing.expectEqual(@as(u32, 16), wf.rules[0].threads);
    try testing.expectEqual(@as(u32, 16), wf.rules[1].threads);
    try testing.expectEqual(@as(u32, 1), wf.rules[2].threads);
    try testing.expectEqual(@as(usize, 0), wf.overrideThreads("algn", 2));
}

test "[unit] - [workflow]: validation reports every problem, each with its line" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, loadText(&s, head ++
        \\[resource_groups.disk]
        \\max = 0
        \\
        \\[[rules]]
        \\name = "a"
        \\outputs = ["a"]
        \\output = ["a"]
        \\shell = "true"
        \\memory = "1M"
        \\
        \\[[rules]]
        \\name = "b"
        \\output = ["b"]
        \\shell = "true"
        \\memory = "lots"
        \\
    , &problem));
    try testing.expectEqual(@as(u32, 3), problem.count);
    try testing.expect(std.mem.indexOf(u8, problem.message, "resource_groups.disk.max must be from 1 to 4294967295") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "unknown key 'outputs' in a rule; did you mean 'output'?") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "invalid memory") != null or std.mem.indexOf(u8, problem.message, "'lots'") != null);
    var lines = std.mem.splitScalar(u8, problem.message, '\n');
    while (lines.next()) |line| try testing.expect(std.mem.startsWith(u8, line, "line "));
}

test "[unit] - [workflow]: checks across rules report every rule at fault" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, loadText(&s, head ++
        \\[[rules]]
        \\name = "a"
        \\output = ["x"]
        \\shell = "true"
        \\memory = "1M"
        \\[[rules]]
        \\name = "b"
        \\output = ["x"]
        \\shell = "true"
        \\memory = "1M"
        \\[[rules]]
        \\name = "c"
        \\output = ["c"]
        \\shell = "true"
        \\memory = "1M"
        \\[rules.resources]
        \\groups = { disk = 1 }
        \\
    , &problem));
    try testing.expectEqual(@as(u32, 2), problem.count);
    try testing.expect(std.mem.indexOf(u8, problem.message, "rules a and b both produce 'x'") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "rule c uses undeclared resource group 'disk'") != null);
}

test "[unit] - [workflow]: every unknown key and the problems around them are reported" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, loadText(&s,
        \\[workflow]
        \\version = "1"
        \\
        \\[[rules]]
        \\name = "a"
        \\outptu = ["a"]
        \\shel = "true"
        \\output = ["a"]
        \\shell = "true"
        \\memory = "1M"
        \\
    , &problem));
    try testing.expectEqual(@as(u32, 3), problem.count);
    try testing.expect(std.mem.indexOf(u8, problem.message, "workflow.name is required") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "unknown key 'outptu'") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "unknown key 'shel'") != null);
}

test "[unit] - [workflow]: a bad output does not hide a conflict with the rule's next output" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, loadText(&s, head ++
        \\[[rules]]
        \\name = "a"
        \\output = ["../bad", "shared.txt"]
        \\shell = "true"
        \\memory = "1M"
        \\diagnostics = ["log.txt", "./log.txt"]
        \\[[rules]]
        \\name = "b"
        \\output = ["shared.txt"]
        \\shell = "true"
        \\memory = "1M"
        \\
    , &problem));
    try testing.expectEqual(@as(u32, 3), problem.count);
    try testing.expect(std.mem.indexOf(u8, problem.message, "'../bad' must be a relative path") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "rule a lists diagnostics './log.txt' twice") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message, "rules a and b both produce 'shared.txt'") != null);
}

test "[unit] - [schema]: every key the parser accepts has a type in the schema" {
    for (kanit.workflow.schema_tables) |t| for (t.keys) |name| {
        if (kanit.workflow.keyHelp(t.types, name) == null) {
            std.debug.print("no schema type for key '{s}'\n", .{name});
            return error.TestUnexpectedResult;
        }
    };
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try kanit.workflow.writeSchema(&text.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text.written(), .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("properties").?.object.get("rules") != null);
    try testing.expectEqual(false, parsed.value.object.get("properties").?.object.get("rules").?.object.get("items").?.object.get("additionalProperties").?.bool);
    const meta = parsed.value.object.get("properties").?.object.get("workflow").?.object.get("properties").?.object;
    for ([_][]const u8{ "description", "author" }) |k| try testing.expect(meta.get(k).?.object.get("type") == null);
    try testing.expectEqualStrings("string", meta.get("name").?.object.get("type").?.string);
}

test "[unit] - [prepare]: a template becomes one rule per sample, with labels, gathers and literal braces" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("samples.tsv", "sample\tr1\n# a comment\nS1\treads/a.fq\nS2\treads/b.fq\n");
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[params]
        \\ref = "ref/idx"
        \\[samples]
        \\sheet = "samples.tsv"
        \\[[steps]]
        \\name = "count"
        \\for_each = "sample"
        \\input = ["{r1}", "{ref}"]
        \\output = ["counts/{sample}.txt"]
        \\shell = "awk '{print $1}' {r1} > counts/{sample}.txt -t {threads}"
        \\threads = 2
        \\memory = "1M"
        \\[[steps]]
        \\name = "merge"
        \\input = ["counts/{sample}.txt"]
        \\output = ["all.txt"]
        \\shell = "cat {input} > {output}"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    for ([_][]const u8{
        "name = \"S1__count\"\nstep = \"count\"\nsample = \"S1\"\ninput = [\"reads/a.fq\", \"ref/idx\"]",
        "shell = \"awk '{print $1}' reads/b.fq > counts/S2.txt -t ${KANIT_THREADS}\"",
        "input = [\"counts/S1.txt\", \"counts/S2.txt\"]",
        "shell = \"cat counts/S1.txt counts/S2.txt > all.txt\"",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [prepare]: placeholders in table keys are filled for each sample" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[samples]
        \\names = ["s1", "s2"]
        \\[[steps]]
        \\name = "align"
        \\for_each = "sample"
        \\input = ["{sample}.fastq"]
        \\output = ["w/{sample}/out.txt"]
        \\workdir = "w/{sample}"
        \\links = { "{sample}.fq" = "{sample}.fastq" }
        \\shell = "cat {sample}.fq > out.txt"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    for ([_][]const u8{ "\"s1.fq\" = \"s1.fastq\"", "\"s2.fq\" = \"s2.fastq\"" }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [prepare]: a step's version command quotes placeholders like its shell" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[params]
        \\opt = "a b"
        \\[[steps]]
        \\name = "tool"
        \\output = ["t.txt"]
        \\version = "tool --version {opt:q}"
        \\shell = "tool {opt:q} > t.txt"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    if (std.mem.indexOf(u8, text, "version = \"tool --version 'a b'\"") == null) {
        std.debug.print("in:\n{s}\n", .{text});
        return error.TestUnexpectedResult;
    }
}

test "[unit] - [prepare]: a step whose enabled is false writes no rules, and a shared input only it names is left out" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[params]
        \\aligner_star = true
        \\aligner_starz = "false"
        \\[samples]
        \\names = ["s1", "s2"]
        \\[shared.genome]
        \\path = "genome"
        \\[shared.refz]
        \\path = "{refz_dir}"
        \\[shared.unused]
        \\path = "unused"
        \\[[steps]]
        \\name = "star"
        \\for_each = "sample"
        \\enabled = "{aligner_star}"
        \\output = ["{sample}.bam"]
        \\shell = "star > {output}"
        \\resources = { memory = "1M", shared = ["genome"] }
        \\[[steps]]
        \\name = "starz"
        \\for_each = "sample"
        \\enabled = "{aligner_starz}"
        \\output = ["{sample}.bam"]
        \\shell = "starz {refz_dir} > {output}"
        \\resources = { memory = "1M", shared = ["refz"] }
        \\[[steps]]
        \\name = "extra"
        \\enabled = false
        \\output = ["extra.txt"]
        \\shell = "true"
        \\memory = "1M"
        \\[[steps]]
        \\name = "count"
        \\for_each = "sample"
        \\input = ["{sample}.bam"]
        \\output = ["{sample}.txt"]
        \\shell = "wc -l {input} > {output}"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    try testing.expectEqual(@as(usize, 2), problem.left_out.items.len);
    try testing.expectEqualStrings("starz", problem.left_out.items[0]);
    try testing.expectEqualStrings("extra", problem.left_out.items[1]);
    for ([_][]const u8{ "# Left out, since their enabled is false: starz, extra\n", "[shared.genome]", "[shared.unused]", "name = \"s1__star\"", "name = \"s2__star\"", "name = \"s2__count\"" }) |want|
        if (std.mem.indexOf(u8, text, want) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
            return error.TestUnexpectedResult;
        };
    for ([_][]const u8{ "[shared.refz]", "{refz_dir}", "__starz", "extra.txt", "enabled =" }) |unwanted|
        if (std.mem.indexOf(u8, text, unwanted) != null) {
            std.debug.print("unexpected {s} in:\n{s}\n", .{ unwanted, text });
            return error.TestUnexpectedResult;
        };
}

test "[unit] - [prepare]: two routes of a step share its name, one enabled at a time" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[params]
        \\host = true
        \\container = false
        \\[[steps]]
        \\name = "align"
        \\enabled = "{container}"
        \\container = "aligner:1"
        \\output = ["a.bam"]
        \\shell = "align > {output}"
        \\memory = "1M"
        \\[[steps]]
        \\name = "align"
        \\enabled = "{host}"
        \\output = ["a.bam"]
        \\shell = "alignz > {output}"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    try testing.expect(std.mem.indexOf(u8, text, "# Left out, since their enabled is false: another route of align\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shell = \"alignz > a.bam\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "aligner:1") == null);
}

test "[unit] - [prepare]: mistakes in a template are named" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("dup.tsv", "sample\nS1\nS1\n");
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\noutput = [\"{x}.txt\"]\nshell = \"true\"\n", .want = "output names {x}, which is no sample-sheet column, param or placeholder" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nnames = [\"s1\"]\n[[steps]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"echo {sample}\"\n", .want = "a column of the sample sheet, but the step has no for_each" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"dup.tsv\"\n[[steps]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"true\"\n", .want = "lists sample S1 twice" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\noutputs = [\"a.txt\"]\nshell = \"true\"\n", .want = "unknown key 'outputs'; did you mean 'output'?" },
        .{ .text = "[workflow]\nname = \"p\"\n[[rules]]\nname = \"a\"\n", .want = "write rules as [[steps]]" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\ninput = \"in.txt\"\noutput = [\"a.txt\"]\nshell = \"true\"\n", .want = "step a: input must be a list of paths" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\noutput = [1]\nshell = \"cat {output}\"\n", .want = "step a: output must be a list of paths" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nnames = []\n[[steps]]\nname = \"a\"\nfor_each = \"sample\"\noutput = [\"{sample}.txt\"]\nshell = \"true\"\n", .want = "samples.names lists no sample" },
        .{ .text = "[workflow]\nname = \"p\"\n[params]\non = \"yes\"\n[[steps]]\nname = \"a\"\nenabled = \"{on}\"\noutput = [\"a.txt\"]\nshell = \"true\"\n", .want = "step a: enabled is 'yes'; it takes true or false" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\nenabled = 1\noutput = [\"a.txt\"]\nshell = \"true\"\n", .want = "step a: enabled takes true or false" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nnames = [\"s1\"]\n[[steps]]\nname = \"a\"\nfor_each = \"sample\"\nenabled = \"{sample}\"\noutput = [\"{sample}.txt\"]\nshell = \"true\"\n", .want = "step a: enabled names {sample}, a column of the sample sheet" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\nenable = false\noutput = [\"a.txt\"]\nshell = \"true\"\n", .want = "unknown key 'enable'; did you mean 'enabled'?" },
        .{ .text = "[workflow]\nname = \"p\"\n[[steps]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"true\"\n[[steps]]\nname = \"a\"\nenabled = true\noutput = [\"b.txt\"]\nshell = \"true\"\n", .want = "two enabled steps are named a" },
    }, 0..) |c, k| {
        var name_buf: [16]u8 = undefined;
        const path = try s.file(try std.fmt.bufPrint(&name_buf, "t{d}.toml", .{k}), c.text);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var problem: kanit.prepare.Problem = .{};
        try testing.expectError(error.Invalid, kanit.prepare.compile(testing.allocator, arena.allocator(), path, "t.toml", &problem));
        if (std.mem.indexOf(u8, problem.message, c.want) == null) {
            std.debug.print("message: {s}\nexpected: {s}\n", .{ problem.message, c.want });
            return error.TestUnexpectedResult;
        }
    }
}

test "[regression] - [prepare]: dotted names stay one table, and {threads} follows the rule's threads at run time" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml", "[workflow]\nname = \"p\"\n[defaults]\nthreads = 2\nmemory = \"1M\"\n" ++
        "[resource_groups.\"disk.io\"]\nmax = 1\n[resource_groups.disk-2]\nmax = 1\n[shared.\"ref.index\"]\npath = \"ref\"\n" ++
        "[[steps]]\nname = \"d\"\noutput = [\"d.txt\"]\nshell = \"echo {threads} > d.txt\"\n" ++
        "[[steps]]\nname = \"r\"\noutput = [\"r.txt\"]\nthreads = 1\nresources = { threads = 3 }\nshell = \"echo {threads} > r.txt\"\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};

    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);

    try testing.expect(std.mem.indexOf(u8, text, "[resource_groups.\"disk.io\"]\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[resource_groups.disk-2]\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[shared.\"ref.index\"]\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shell = \"echo ${KANIT_THREADS} > d.txt\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "shell = \"echo ${KANIT_THREADS} > r.txt\"") != null);
    var wproblem: workflow.Problem = .{};
    defer testing.allocator.free(wproblem.message);
    var wf = try loadText(&s, text, &wproblem);
    defer wf.deinit();
    try testing.expectEqualStrings("disk.io", wf.groups[0].name);
    try testing.expectEqualStrings("ref.index", wf.shared[0].name);
}

test "[regression] - [prepare]: a shell variable written ${name} stays as written" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[params]
        \\ref = "idx"
        \\[samples]
        \\names = ["S1"]
        \\[[steps]]
        \\name = "a"
        \\for_each = "sample"
        \\output = ["{sample}.txt"]
        \\shell = "echo ${threads} ${sample} ${ref} $${x} {threads} {ref} > {sample}.txt"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};

    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);

    const want = "shell = \"echo ${threads} ${sample} ${ref} $${x} ${KANIT_THREADS} idx > S1.txt\"";
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    }
}

test "[unit] - [prepare]: {name:q} quotes a value for the shell, path by path for input and output" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("samples.tsv", "sample\tr1\tnote\nS1\tmy reads.fq\tit's\nS2\treads/b.fq\t$(id)\n");
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[samples]
        \\sheet = "samples.tsv"
        \\[[steps]]
        \\name = "a"
        \\for_each = "sample"
        \\input = ["{r1}", "ref.fa"]
        \\output = ["{sample}.txt"]
        \\shell = "tool {input:q} --note {note:q} -t {threads:q} > {output:q}"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};

    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);

    for ([_][]const u8{
        "shell = \"tool 'my reads.fq' ref.fa --note 'it'\\\\''s' -t ${KANIT_THREADS} > S1.txt\"",
        "shell = \"tool reads/b.fq ref.fa --note '$(id)' -t ${KANIT_THREADS} > S2.txt\"",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };

    const outside = try s.file("outside.toml", "[workflow]\nname = \"p\"\n[samples]\nnames = [\"S1\"]\n[[steps]]\nname = \"a\"\nfor_each = \"sample\"\noutput = [\"{sample:q}.txt\"]\nshell = \"true\"\n");
    try testing.expectError(error.Invalid, kanit.prepare.compile(testing.allocator, arena.allocator(), outside, "outside.toml", &problem));
    try testing.expect(std.mem.indexOf(u8, problem.message, "output names {sample:q}; :q quotes a value for the shell, in shell, version and a service's command only") != null);
}

test "[unit] - [prepare]: a shell placeholder one typo away from a known name is noted once" {
    var s = try Scratch.init();
    defer s.deinit();
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[samples]
        \\names = ["S1", "S2"]
        \\[[steps]]
        \\name = "a"
        \\for_each = "sample"
        \\output = ["{sample}.txt"]
        \\shell = "awk '{print}' in.txt | tool --name {sampel} > {output}"
        \\memory = "1M"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};

    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);

    try testing.expect(std.mem.indexOf(u8, text, "awk '{print}' in.txt | tool --name {sampel} > S1.txt") != null);
    try testing.expectEqual(@as(usize, 1), problem.notes.items.len);
    try testing.expectEqualStrings("step a: shell keeps {sampel} as written; did you mean {sample}?", problem.notes.items[0]);
}

test "[failure] - [prepare]: a placeholder that has no value where it stands is refused, not left empty or as written" {
    for ([_][2][]const u8{
        .{ "shell = \"sort {input} > {output}\"", "step a: shell names {input}, but the step has no input" },
        .{ "input = []\nshell = \"sort {input:q} > {output}\"", "step a: shell names {input:q}, but the step has no input" },
        .{ "shell = \"true\"\nversion = \"tool -t {threads:q} --version\"", "step a: version names {threads:q}, which only shell can use" },
        .{ "shell = \"true\"\n[shared.svc]\ncontainer = \"img\"\nmemory = \"1M\"\ncommand = \"load {threads}\"", "shared.svc: command names {threads}, which only shell can use" },
    }) |c| {
        var s = try Scratch.init();
        defer s.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const path = try s.file("pipeline.toml", try std.mem.concat(arena.allocator(), u8, &.{ "[workflow]\nname = \"t\"\n[samples]\nnames = [\"S1\"]\n[[steps]]\nname = \"a\"\noutput = [\"a.txt\"]\nmemory = \"1M\"\n", c[0], "\n" }));
        var problem: kanit.prepare.Problem = .{};
        try testing.expectError(error.Invalid, kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem));
        try testing.expectEqualStrings(c[1], problem.message);
    }
}

test "[unit] - [prepare]: --check reads rule names that a comment follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const old = "[workflow]\nname = \"p\"\n\n[[rules]]\nname = \"S1__count\"   # SAMPLE__STEP\nshell = \"true\"\n";
    const new = "[workflow]\nname = \"p\"\n\n[[rules]]\nname = \"S1__count\"\nshell = \"true\"\n";
    try testing.expect(try kanit.prepare.writeDiff(arena.allocator(), &text.writer, old, new));
    try testing.expectEqualStrings("change 1: S1__count\n", text.written());
}

test "[edge] - [prepare]: --check names a change of rule order alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const old = "[workflow]\nname = \"p\"\n\n[[rules]]\nname = \"a\"\nshell = \"true\"\n\n[[rules]]\nname = \"b\"\nshell = \"true\"\n";
    const new = "[workflow]\nname = \"p\"\n\n[[rules]]\nname = \"b\"\nshell = \"true\"\n\n[[rules]]\nname = \"a\"\nshell = \"true\"\n";
    try testing.expect(try kanit.prepare.writeDiff(arena.allocator(), &text.writer, old, new));
    try testing.expectEqualStrings("change: the order of the rules\n", text.written());
}

test "[failure] - [workflow]: an input whose '..' follows a symlink is refused, and plain '..' is not" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("far");
    _ = try s.dir("far/deep");
    _ = try s.dir("sub");
    _ = try s.file("far/y.txt", "stale");
    try s.link("lnk", "far/deep");

    const msg = try problemsIn(&s, head ++ rule1("produce", "output = [\"far/y.txt\"]\n") ++
        rule1("consume", "input = [\"lnk/../y.txt\"]\noutput = [\"c.txt\"]\n"));
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.indexOf(u8, msg, "rule consume: input 'lnk/../y.txt' names another file than it spells") != null);

    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = try loadText(&s, head ++ rule1("produce", "output = [\"far/y.txt\"]\n") ++
        rule1("consume", "input = [\"sub/../far/y.txt\"]\noutput = [\"c.txt\"]\n"), &problem);
    wf.deinit();
}

test "[failure] - [workflow]: values that cannot mean what they say are refused" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.link("gone", "/nonexistent-workz-dir");
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = head ++ rule1("a", "output = [\"gone/q.txt\"]\n"), .want = "rule a: 'gone/q.txt' passes through a symlinked directory" },
        .{ .text = head ++ "[[rules]]\nname = \"a\"\noutput = [\"a\"]\nshell = \"echo ok > a\\u0000; echo BAD > bad\"\nmemory = \"1M\"\n", .want = "rule a: shell holds a NUL byte" },
        .{ .text = head ++ "rules = []\n", .want = "the workflow declares no [[rules]]" },
        .{ .text = head ++ "[defaults]\nmemory = \"bogus\"\nthreads = 0\n\n" ++ rule1("a", "output = [\"a\"]\n"), .want = "defaults: invalid memory 'bogus'" },
        .{ .text = head ++ "[defaults]\nthreads = 0\n\n" ++ rule1("a", "output = [\"a\"]\n"), .want = "defaults: threads must be from 1 to 4294967295" },
        .{ .text = head ++ rule1("a", "output = [\"a\"]\nstep = \"" ++ "é" ** 201 ++ "\"\n"), .want = "step must be 1 to 200 characters" },
    }) |c| {
        const msg = try problemsIn(&s, c.text);
        defer testing.allocator.free(msg);
        if (std.mem.indexOf(u8, msg, c.want) == null) {
            std.debug.print("message: {s}\nexpected to contain: {s}\n", .{ msg, c.want });
            return error.TestUnexpectedResult;
        }
    }
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    var wf = try loadText(&s, head ++ rule1("a", "output = [\"a\"]\nstep = \"" ++ "é" ** 200 ++ "\"\n"), &problem);
    wf.deinit();
}

test "[edge] - [workflow]: sizes and durations are digits and a unit, and K rounds up" {
    try testing.expectEqual(@as(?u64, 2), workflow.parseMemoryMib("1536K"));
    try testing.expectEqual(@as(?u64, 1), workflow.parseMemoryMib("1024K"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("1023K"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("+512M"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("1_024"));
    try testing.expectEqual(@as(?u64, null), workflow.parseMemoryMib("-1G"));
    try testing.expectEqual(@as(?u64, 90), workflow.parseDuration("90"));
    try testing.expectEqual(@as(?u64, 5400), workflow.parseDuration("1h30m"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("+30"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("1_0"));
    try testing.expectEqual(@as(?u64, null), workflow.parseDuration("+30m"));
}

test "[unit] - [prepare]: workflow and defaults name params, a sheet may start with a byte order mark, and CSV fields may be quoted" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("samples.csv", "\xef\xbb\xbfsample,label\nS1,\"a, b \"\"c\"\"\"\nS2, plain \n");
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p-{tag}"
        \\[defaults]
        \\memory = "{mem}"
        \\[params]
        \\tag = "v2"
        \\mem = "2G"
        \\[samples]
        \\sheet = "samples.csv"
        \\[[steps]]
        \\name = "say"
        \\for_each = "sample"
        \\output = ["{sample}.txt"]
        \\shell = "echo {label} > {sample}.txt"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    for ([_][]const u8{
        "[workflow]\nname = \"p-v2\"\n",
        "[defaults]\nmemory = \"2G\"\n",
        "shell = \"echo a, b \\\"c\\\" > S1.txt\"",
        "shell = \"echo plain > S2.txt\"",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [prepare]: a sheet column's default fills its empty cells, and a column the sheet lacks" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("samples.tsv", "sample\tadapter\nS1\tAGATC\nS2\t\n");
    const path = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "p"
        \\[samples]
        \\sheet = "samples.tsv"
        \\defaults = { adapter = "CTGTC", umi = "", strand = "none" }
        \\[[steps]]
        \\name = "trim"
        \\for_each = "sample"
        \\output = ["{sample}.txt"]
        \\shell = "trim -a {adapter} {umi}--strand {strand} > {sample}.txt"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compile(testing.allocator, arena.allocator(), path, "pipeline.toml", &problem);
    for ([_][]const u8{
        "shell = \"trim -a AGATC --strand none > S1.txt\"",
        "shell = \"trim -a CTGTC --strand none > S2.txt\"",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [prepare]: a run file names the run, overrides params and brings its own sheet" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("samples.tsv", "sample\nT1\n");
    const template = try s.file("pipeline.toml",
        \\[workflow]
        \\name = "pipeline"
        \\version = "3"
        \\[samples]
        \\sheet = "samples.tsv"
        \\[params]
        \\genome = "default.fa"
        \\mem = "2G"
        \\[[steps]]
        \\name = "align"
        \\for_each = "sample"
        \\output = ["{sample}.bam"]
        \\shell = "align {genome} {strand} > {sample}.bam"
        \\memory = "{mem}"
        \\
    );
    _ = try s.dir("run");
    _ = try s.file("run/sheet.csv", "sample,strand\nS1,reverse\nS2,\n");
    const run = try s.file("run/run.toml",
        \\[workflow]
        \\name = "run-7"
        \\[samples]
        \\sheet = "sheet.csv"
        \\defaults = { strand = "unstranded" }
        \\[params]
        \\genome = "/refs/whole.fa"
        \\
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: kanit.prepare.Problem = .{};
    const text = try kanit.prepare.compileWith(testing.allocator, arena.allocator(), template, "pipeline.toml", .{ .path = run, .shown = "run.toml" }, &problem);
    for ([_][]const u8{
        "from pipeline.toml with run.toml",
        "name = \"run-7\"",
        "version = \"3\"",
        "shell = \"align /refs/whole.fa reverse > S1.bam\"",
        "shell = \"align /refs/whole.fa unstranded > S2.bam\"",
        "memory = \"2G\"",
    }) |want| if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ want, text });
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, text, "T1") == null);
    const odd = try s.file("run/odd.toml", "[steps]\nname = \"x\"\n");
    try testing.expectError(error.Invalid, kanit.prepare.compileWith(testing.allocator, arena.allocator(), template, "pipeline.toml", .{ .path = odd, .shown = "odd.toml" }, &problem));
    try testing.expect(std.mem.indexOf(u8, problem.message, "odd.toml: unknown table 'steps'; a run file holds workflow, samples and params") != null);
}

test "[failure] - [prepare]: sheet defaults name columns with string values, never sample" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("empty.tsv", "sample\tlabel\nS1\t\n");
    const step = "[[steps]]\nname = \"a\"\nfor_each = \"sample\"\noutput = [\"{sample}.txt\"]\nshell = \"true\"\n";
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"empty.tsv\"\n" ++ step, .want = "empty.tsv line 2: column label is empty" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"empty.tsv\"\ndefaults = { sample = \"S9\" }\n" ++ step, .want = "samples.defaults cannot name sample" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"empty.tsv\"\ndefaults = { label = 3 }\n" ++ step, .want = "samples.defaults.label must be a string" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"empty.tsv\"\ndefaults = { input = \"x\" }\n" ++ step, .want = "samples.defaults.input has the name of a placeholder" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"empty.tsv\"\ndefaults = \"x\"\n" ++ step, .want = "samples.defaults must be a table" },
    }, 0..) |c, k| {
        var name_buf: [16]u8 = undefined;
        const path = try s.file(try std.fmt.bufPrint(&name_buf, "d{d}.toml", .{k}), c.text);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var problem: kanit.prepare.Problem = .{};
        try testing.expectError(error.Invalid, kanit.prepare.compile(testing.allocator, arena.allocator(), path, "d.toml", &problem));
        if (std.mem.indexOf(u8, problem.message, c.want) == null) {
            std.debug.print("case {d}: want '{s}' in '{s}'\n", .{ k, c.want, problem.message });
            return error.TestUnexpectedResult;
        }
    }
}

test "[failure] - [prepare]: a template refuses what would be read two ways or not at all" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.file("threads.tsv", "sample\tthreads\nS1\t4\n");
    _ = try s.file("open.csv", "sample,label\nS1,\"never closed\n");
    _ = try s.file("names.tsv", "sample\nS1\n");
    const step = "[[steps]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"true\"\n";
    const Case = struct { text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = "[workflow]\nname = \"p\"\ndescription = \"{nope}\"\n" ++ step, .want = "workflow: description names {nope}, which is no sample-sheet column, param or placeholder" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"threads.tsv\"\n" ++ step, .want = "threads.tsv: column threads has the name of a placeholder kanit prepare fills" },
        .{ .text = "[workflow]\nname = \"p\"\n[params]\ninput = \"x\"\n" ++ step, .want = "param input has the name of a placeholder kanit prepare fills" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"open.csv\"\n" ++ step, .want = "open.csv line 2: a quoted field must close its quote" },
        .{ .text = "[workflow]\nname = \"p\"\n[samples]\nsheet = \"names.tsv\"\nnames = [\"S2\"]\n" ++ step, .want = "[samples] takes sheet or names, not both" },
    }, 0..) |c, k| {
        var name_buf: [16]u8 = undefined;
        const path = try s.file(try std.fmt.bufPrint(&name_buf, "f{d}.toml", .{k}), c.text);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var problem: kanit.prepare.Problem = .{};
        try testing.expectError(error.Invalid, kanit.prepare.compile(testing.allocator, arena.allocator(), path, "f.toml", &problem));
        if (std.mem.indexOf(u8, problem.message, c.want) == null) {
            std.debug.print("message: {s}\nexpected: {s}\n", .{ problem.message, c.want });
            return error.TestUnexpectedResult;
        }
    }
}

test "[unit] - [workflow]: a launch's copy of its workflow loads whatever has become of its files" {
    var s = try Scratch.init();
    defer s.deinit();
    _ = try s.dir("out");
    _ = try s.dir("out/x.txt");
    const path = try s.file("copy.toml", head ++ "[[rules]]\nname = \"a\"\noutput = [\"out/x.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n");
    var problem: workflow.Problem = .{};
    defer testing.allocator.free(problem.message);
    try testing.expectError(error.Invalid, workflow.load(testing.allocator, path, s.path, &problem));

    var recorded: workflow.Problem = .{};
    var wf = try workflow.loadRecorded(testing.allocator, path, s.path, &recorded);
    defer wf.deinit();

    try testing.expectEqual(@as(usize, 1), wf.rules.len);
    try testing.expectEqualStrings("a", wf.rules[0].name);
}

test "[failure] - [workflow]: a resource group is named as rules and shared inputs are" {
    try expectInvalid(head ++ "[resource_groups.\"disk <io>\"]\nmax = 1\n\n[[rules]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", "invalid resource group name 'disk <io>'");
}

test "[unit] - [graph]: a target selects its dependency closure and no unrelated rule" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ "[[rules]]\nname = \"root\"\noutput = [\"root.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"child\"\ninput = [\"root.txt\"]\noutput = [\"child.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"other\"\noutput = [\"other.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    var unknown: ?[]const u8 = null;

    const mask = try kanit.graph.select(testing.allocator, &wf, &g, &.{"child"}, &unknown);
    defer testing.allocator.free(mask);

    try testing.expectEqualSlices(bool, &.{ true, true, false }, mask);
}

test "[failure] - [workflow]: links need a workdir and an input target, and mounts need a container with an absolute target" {
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nlinks = { \"i\" = \"data/in.txt\" }\n", "does not set");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"work/x/x.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nworkdir = \"work/x\"\nlinks = { \"i\" = \"data/in.txt\" }\n", "not an input of the rule");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\noutput = [\"x.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nworkdir = \"../elsewhere\"\n", "must be a directory below the working directory");
    try expectInvalid(head ++ "[[rules]]\nname = \"h\"\noutput = [\"h.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nmounts = { \"os-release\" = \"/etc/os-release\" }\n", "has mounts but no container");
    try expectInvalid(head ++ "[[rules]]\nname = \"m\"\noutput = [\"m.txt\"]\ncontainer = \"img\"\nshell = \"true\"\nmemory = \"1M\"\nmounts = { \"os-release\" = \"etc/os-release\" }\n", "must be an absolute path in the image");
}

test "[failure] - [workflow]: memory_max and disk errors in resources name their line, or their rule's" {
    const Case = struct { text: []const u8, line: u32 };
    for ([_]Case{
        .{ .text = head ++ "[[rules]]\nname = \"r\"\noutput = [\"o\"]\nshell = \"true\"\nresources = { memory = \"1M\", disk = \"lots\" }\n", .line = 9 },
        .{ .text = head ++ "[[rules]]\nname = \"r\"\noutput = [\"o\"]\nshell = \"true\"\nresources = { memory = \"2M\", memory_max = \"1M\" }\n", .line = 9 },
        .{ .text = head ++ "[[rules]]\nname = \"r\"\noutput = [\"o\"]\nshell = \"true\"\n[rules.resources]\nmemory = \"1M\"\ndisk = \"lots\"\n", .line = 5 },
    }) |c| {
        var s = try Scratch.init();
        defer s.deinit();
        var problem: workflow.Problem = .{};
        defer testing.allocator.free(problem.message);
        try testing.expectError(error.Invalid, helpers.loadTextLines(&s, c.text, &problem));
        try testing.expectEqual(c.line, problem.line);
    }
}

test "[failure] - [workflow]: a workdir link where a rule writes is refused" {
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\ninput = [\"in.bam\"]\noutput = [\"w/out.bam\"]\nshell = \"true\"\nmemory = \"1M\"\nworkdir = \"w\"\nlinks = { \"out.bam\" = \"in.bam\" }\n", "link 'out.bam' in workdir 'w' stands where rule x writes, so writing there would change 'in.bam'");
    try expectInvalid(head ++ "[[rules]]\nname = \"x\"\ninput = [\"in.bam\"]\noutput = [\"x.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nworkdir = \"w\"\nlinks = { \"x.log\" = \"in.bam\" }\nlog = \"w/x.log\"\n", "stands where rule x writes");
}

test "[failure] - [workflow]: a rule that lists a shared input twice is refused" {
    try expectInvalid(head ++ "[shared.ref]\npath = \"ref\"\n[[rules]]\nname = \"r\"\noutput = [\"r.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n[rules.resources]\nshared = [\"ref\", \"ref\"]\n", "rule r lists shared input 'ref' twice");
}

fn hardLink(s: *Scratch, from: []const u8, to: []const u8) !void {
    const linux = std.os.linux;
    const src = try std.fs.path.join(testing.allocator, &.{ s.path, from });
    defer testing.allocator.free(src);
    const dst = try std.fs.path.join(testing.allocator, &.{ s.path, to });
    try s.files.append(testing.allocator, dst);
    const sz = try testing.allocator.dupeZ(u8, src);
    defer testing.allocator.free(sz);
    const dz = try testing.allocator.dupeZ(u8, dst);
    defer testing.allocator.free(dz);
    _ = try sys.check(linux.linkat(linux.AT.FDCWD, sz, linux.AT.FDCWD, dz, 0));
}

test "[failure] - [workflow]: an input, log or benchmark that aliases another file of the rule is refused, and a second name for an input is accepted" {
    const Case = struct {
        name: []const u8,
        inputs: []const u8 = "[\"input\"]",
        log: []const u8 = "task.log",
        benchmark: []const u8 = "metrics.json",
        pre: []const []const u8 = &.{},
        hard: []const [2][]const u8 = &.{},
        soft: []const [2][]const u8 = &.{},
        ok: bool = false,
    };
    const cases = [_]Case{
        .{ .name = "ordinary", .ok = true },
        .{ .name = "shared_inputs", .inputs = "[\"input\", \"second\"]", .hard = &.{.{ "input", "second" }}, .ok = true },
        .{ .name = "log_is_input", .log = "input" },
        .{ .name = "relative_alias", .inputs = "[\"sub/../input\"]", .log = "input" },
        .{ .name = "log_hardlink", .hard = &.{.{ "input", "task.log" }} },
        .{ .name = "log_output_hardlink", .pre = &.{"out"}, .hard = &.{.{ "out", "task.log" }} },
        .{ .name = "input_output_hardlink", .hard = &.{.{ "input", "out" }} },
        .{ .name = "log_symlink", .soft = &.{.{ "task.log", "input" }} },
        .{ .name = "duplicate_side_write", .benchmark = "task.log" },
    };
    for (cases) |c| {
        var s = try Scratch.init();
        defer s.deinit();
        _ = try s.file("input", "source");
        _ = try s.dir("sub");
        for (c.pre) |name| _ = try s.file(name, "prior");
        for (c.hard) |pair| try hardLink(&s, pair[0], pair[1]);
        for (c.soft) |pair| try s.link(pair[0], pair[1]);
        const text = try std.fmt.allocPrint(testing.allocator, head ++ "[[rules]]\nname = \"copy\"\ninput = {s}\noutput = [\"out\"]\nshell = \"cat input > out\"\nlog = \"{s}\"\nbenchmark = \"{s}\"\n[rules.resources]\nthreads = 1\nmemory = \"64M\"\n", .{ c.inputs, c.log, c.benchmark });
        defer testing.allocator.free(text);
        var problem: workflow.Problem = .{};
        const accepted = blk: {
            var wf = loadText(&s, text, &problem) catch |err| {
                try testing.expectEqual(error.Invalid, err);
                testing.allocator.free(problem.message);
                break :blk false;
            };
            wf.deinit();
            break :blk true;
        };
        if (accepted != c.ok) {
            std.debug.print("alias case {s} was {s}\n", .{ c.name, if (accepted) "accepted" else "refused" });
            return error.TestUnexpectedResult;
        }
    }
}

test "[unit] - [lint]: validate notes a resource group that no selected rule uses, and a rule left out of the sample views" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ "[resource_groups.disk]\nmax = 1\n\n[[rules]]\nname = \"align_s1\"\ninput = [\"reads/s1.fq\"]\noutput = [\"a1\"]\nshell = \"true\"\nmemory = \"1M\"\nsample = \"s1\"\n\n" ++
        "[[rules]]\nname = \"align_all\"\noutput = [\"a2\"]\nshell = \"true\"\nmemory = \"1M\"\nstep = \"align\"\n", &problem);
    defer wf.deinit();
    const mask = try a.alloc(bool, wf.rules.len);
    @memset(mask, true);
    var out: std.Io.Writer.Allocating = .init(a);

    try kanit.lint.notes(a, &out.writer, &wf, mask);

    try testing.expectEqualStrings("note: resource group disk is used by no selected rule\nnote: rule align_all has no sample, though other rules of step align do; it is left out of the per-sample views\n", out.written());
}

test "[unit] - [lint]: a command that reads a variable under its earlier name is noted once per variable, with the name to read" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[shared.svc]\ncontainer = \"img\"\ncommand = \"load $WORKZ_SHARED\"\nmemory = \"64M\"\n\n" ++
        "[[rules]]\nname = \"a\"\noutput = [\"a.txt\"]\nshell = \"sort --parallel=${WORKZ_THREADS} in > a.txt\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"b\"\noutput = [\"b.txt\"]\nshell = \"sort --parallel=$WORKZ_THREADS in > b.txt\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"c\"\noutput = [\"c.txt\"]\ncontainer = \"img\"\nshell = \"echo $MY_WORKZ_RULE $WORKZ_RULES $WORKZ_OTHER $KANIT_RULE > c.txt\"\n[rules.resources]\nmemory = \"1M\"\nshared = [\"svc\"]\n", &problem);
    defer wf.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);

    try kanit.lint.earlierNames(a, &out.writer, &wf, &.{ true, true, true });

    try testing.expectEqualStrings("note: rule a and 1 more read WORKZ_THREADS, which kanit does not set; prepare the workflow again, or write KANIT_THREADS in it and in its template\n" ++
        "note: shared service svc reads WORKZ_SHARED, which kanit does not set; prepare the workflow again, or write KANIT_SHARED in it and in its template\n", out.written());

    out.clearRetainingCapacity();
    try kanit.lint.earlierNames(a, &out.writer, &wf, &.{ false, true, false });
    try testing.expectEqualStrings("note: rule b reads WORKZ_THREADS, which kanit does not set; prepare the workflow again, or write KANIT_THREADS in it and in its template\n", out.written());
}

test "[failure] - [lint]: --inputs names each input that is missing and each dangling symlink" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try s.link("dangling", "gone");
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++ "[[rules]]\nname = \"align_s1\"\ninput = [\"reads/s1.fq\"]\noutput = [\"a1\"]\nshell = \"true\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"d\"\ninput = [\"dangling\"]\noutput = [\"d.txt\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    var g = try kanit.graph.build(testing.allocator, &wf, &problem);
    defer g.deinit();
    const mask = try a.alloc(bool, wf.rules.len);
    @memset(mask, true);
    var out: std.Io.Writer.Allocating = .init(a);

    const missing = try kanit.lint.missingInputs(testing.allocator, &out.writer, &wf, &g, mask);

    try testing.expectEqual(@as(usize, 2), missing);
    try testing.expectEqualStrings("missing input of rule align_s1: reads/s1.fq\nmissing input of rule d: dangling (a symlink to gone, which does not exist)\n2 missing inputs: create them, or fix the paths\n", out.written());
}

test "[unit] - [workflow]: intermediate marks every output, the listed ones, or none, and names only the rule's own outputs" {
    var s = try Scratch.init();
    defer s.deinit();
    var problem: workflow.Problem = .{};
    var wf = try loadText(&s, head ++
        "[[rules]]\nname = \"a\"\noutput = [\"x.bam\", \"x.bai\"]\nshell = \"true\"\nmemory = \"1M\"\nintermediate = true\n" ++
        "[[rules]]\nname = \"b\"\noutput = [\"y.bam\", \"y.txt\"]\nshell = \"true\"\nmemory = \"1M\"\nintermediate = [\"y.bam\"]\n" ++
        "[[rules]]\nname = \"c\"\noutput = [\"z\"]\nshell = \"true\"\nmemory = \"1M\"\n", &problem);
    defer wf.deinit();
    try testing.expectEqual(@as(usize, 2), wf.rules[0].intermediate_abs.len);
    try testing.expectEqual(@as(usize, 1), wf.rules[1].intermediate_abs.len);
    try testing.expect(std.mem.endsWith(u8, wf.rules[1].intermediate_abs[0], "/y.bam"));
    try testing.expectEqual(@as(usize, 0), wf.rules[2].intermediate_abs.len);
    try expectInvalid(head ++ "[[rules]]\nname = \"a\"\noutput = [\"x.bam\"]\nshell = \"true\"\nmemory = \"1M\"\nintermediate = [\"w.bam\"]\n", "rule a: intermediate 'w.bam' is not one of its outputs");
    try expectInvalid(head ++ "[[rules]]\nname = \"a\"\noutput = [\"x.bam\"]\nshell = \"true\"\nmemory = \"1M\"\nintermediate = 3\n", "rule a: intermediate must be true, false or a list of its outputs");
}

// --- Paths without quotes ---

fn expectBare(want: bool, path: []const u8, commands: []const []const u8) !void {
    for (commands) |c| if (try lint.isBare(testing.allocator, c, path) != want) {
        std.debug.print("{s} in: {s}\n", .{ path, c });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [quotes]: a path needs quotes for a space or a sign of the shell, and for ~ or # at its start" {
    for ([_][]const u8{ "my reads/a.fq", "a&b", "a;b", "it's", "a(1).txt", "a$b", "a\\b", "a\tb", "~x", "#x" }) |p| try testing.expect(lint.needsQuotes(p));
    for ([_][]const u8{ "", "reads/a-1_2.fq.gz", "a#b", "a~", "a=b,c+d@e:f%g", "é.txt" }) |p| try testing.expect(!lint.needsQuotes(p));
}

test "[unit] - [quotes]: a path is bare outside quotes, in a substitution inside quotes, and after an option's equals sign" {
    try expectBare(true, "my a", &.{ "cat my a > b", "my a", "tool --in=my a", "echo \"$(cat my a)\"", "(cat my a)", "echo 'x' \"y\" my a", "x=$(cat \"b\" my a)", "echo \"a\\\"b\" my a", "cat $PWD/my a", "cat <<E\nbody\nE\ncat my a", "a <<< 'x' my a", "echo $((1<<2)) \n my a", "cat my a;" });
    try expectBare(false, "my a", &.{ "cat 'my a' > b", "cat \"my a\"", "cat my\\ a", "echo \"$(cat 'my a')\"", "echo \"($x) my a\"", "true # my a", "cat <<'E'\nmy a\nE\n", "cat <<-E\n\tmy a\n\tE\n", "cat my ab", "cat xmy a", "cat my a/b", "cat 'my a", "" });
    try expectBare(true, "b&c.fq", &.{"cat b&c.fq"});
    try expectBare(false, "b&c.fq", &.{ "cat 'b&c.fq'", "cat b && c.fq" });
    try expectBare(true, "it's", &.{"cat it's"});
}

const unquoted_rules = helpers.head ++
    "[[rules]]\nname = \"S1__trim\"\ninput = [\"my reads/1.fq\"]\noutput = [\"1.txt\"]\nshell = \"cat my reads/1.fq > 1.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"S2__trim\"\ninput = [\"my reads/2.fq\", \"b&c\"]\noutput = [\"2.txt\"]\nshell = \"cat my reads/2.fq b&c > 2.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"fine\"\ninput = [\"my reads/1.fq\"]\noutput = [\"o p.txt\"]\nshell = \"cat 'my reads/1.fq' > 'o p.txt'\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"logs\"\noutput = [\"l.txt\"]\nlog = \"my log\"\nshell = \"touch l.txt 2> my log\"\nmemory = \"1M\"\n";

test "[unit] - [quotes]: the rules of a step are noted together, only selected ones, and a quoted path is left alone" {
    var s = try helpers.Scratch.init();
    defer s.deinit();
    var problem: kanit.workflow.Problem = .{};
    var wf = try helpers.loadText(&s, unquoted_rules, &problem);
    defer wf.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try kanit.lint.unquoted(arena.allocator(), &out.writer, &wf, &.{ true, true, true, true });
    try testing.expectEqualStrings(
        \\note: the commands of 2 rules of step trim name 3 paths without quotes, such as my reads/1.fq, and the shell does not read that as one word; quote them, in a template with {name:q}
        \\note: the command of rule logs names my log without quotes, and the shell does not read that as one word; quote it, in a template with {name:q}
        \\
    , out.written());
    out.clearRetainingCapacity();
    try kanit.lint.unquoted(arena.allocator(), &out.writer, &wf, &.{ false, false, true, false });
    try testing.expectEqualStrings("", out.written());
}
