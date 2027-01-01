//! Unit tests of what a rule's command uses: the undeclared paths it names and how
//! a change to them is known, and the programs that PATH finds for it.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const commands = kanit.commands;
const sys = kanit.sys;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const loadText = helpers.loadText;
const head = helpers.head;
const state = kanit.state;
const plan = kanit.plan;
const Allocator = std.mem.Allocator;

fn expectWords(command: []const u8, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try commands.wordsOf(arena.allocator(), command);
    errdefer for (got) |g| std.debug.print("  {s}{s}\n", .{ g.text, if (g.written) " (written)" else "" });
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| {
        const written = x[0] == '>';
        try testing.expectEqualStrings(if (written) x[1..] else x, g.text);
        try testing.expectEqual(written, g.written);
    }
}

test "[unit] - [named]: the words of a command that could be paths are read as the shell splits and quotes them" {
    try expectWords("bash lib/do.sh in.txt > out.txt 2>> err.log", &.{ "lib/do.sh", "in.txt", ">out.txt", ">err.log" });
    try expectWords("tool --db=ref/db -w a.bin,b.bin 'my file.txt' \"two words.txt\" esc\\ aped.txt", &.{ "ref/db", "a.bin,b.bin", "a.bin", "b.bin", "my file.txt", "two words.txt", "esc aped.txt" });
    try expectWords("X=conf/x.ini tool; (cat a.txt|sort<b.txt)&&cat `cat list.txt`", &.{ "X=conf/x.ini", "conf/x.ini", "a.txt", "b.txt", "list.txt" });
    try expectWords("n=\"$(wc -l < in/a.txt)\" # see notes.txt\necho done", &.{"in/a.txt"});
}

test "[edge] - [named]: words the shell expands, options, addresses and plain words are not paths" {
    try expectWords("cat $DB/a.txt ${DB}/b.txt \"$DB/c.txt\" data/*.txt file?.txt {a,b}.txt ~/x.txt", &.{});
    try expectWords("samtools index -o./x https://host/a.txt . .. echo", &.{});
    try expectWords("> \"$KANIT_SCRATCH/t\" cat a.txt", &.{"a.txt"});
    try expectWords("cat 'open.txt", &.{"open.txt"});
    try expectWords("cat \"open.txt", &.{"open.txt"});
    try expectWords("cat a.txt\\", &.{"a.txt"});
    try expectWords("", &.{});
}

test "[property] - [named]: any bytes are read to their end, and plain words come out as they are written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x6b616e6974);
    const rand = prng.random();
    const shell = "ab/. \t\n'\"\\$`#=,;&|()<>*?[{~-\x00\x7f\xc3";
    const words = [_][]const u8{ "in/a.txt", "sort", "-n", "b.txt", "--db=ref/x", "./c", ".." };
    var buf: [64]u8 = undefined;
    for (0..4_000) |_| {
        _ = arena.reset(.retain_capacity);
        const text = buf[0..rand.uintLessThan(usize, buf.len)];
        for (text) |*c| c.* = shell[rand.uintLessThan(usize, shell.len)];
        for (try commands.wordsOf(a, text)) |w| {
            try testing.expect(w.text.len > 1 and w.text[0] != '-' and std.mem.indexOfAny(u8, w.text, "/.") != null);
            for (w.text) |c| try testing.expect(c >= 0x20 and c != 0x7f);
        }

        var line: std.ArrayList(u8) = .empty;
        var want: std.ArrayList([]const u8) = .empty;
        for (0..rand.uintLessThan(usize, 6)) |_| {
            const w = words[rand.uintLessThan(usize, words.len)];
            try line.appendSlice(a, w);
            try line.appendSlice(a, if (rand.boolean()) " " else " | ");
            if (std.mem.indexOfScalar(u8, w, '/') != null or std.mem.endsWith(u8, w, ".txt")) try want.append(a, if (w[0] == '-') "ref/x" else w);
        }
        const got = try commands.wordsOf(a, line.items);
        try testing.expectEqual(want.items.len, got.len);
        for (want.items, got) |x, g| try testing.expectEqualStrings(x, g.text);
    }
}

const Case = struct {
    s: Scratch,
    wf: workflow.Workflow,
    g: kanit.graph.Graph,
    arena: std.heap.ArenaAllocator,

    fn init(s: Scratch, rules: []const u8) !Case {
        var c: Case = .{ .s = s, .wf = undefined, .g = undefined, .arena = .init(testing.allocator) };
        var problem: workflow.Problem = .{};
        c.wf = try loadText(&c.s, try std.mem.concat(c.arena.allocator(), u8, &.{ head, rules }), &problem);
        c.g = try kanit.graph.build(testing.allocator, &c.wf, &problem);
        return c;
    }

    fn deinit(c: *Case) void {
        c.g.deinit();
        c.wf.deinit();
        c.arena.deinit();
        c.s.deinit();
    }

    fn expect(c: *Case, at: usize, want: []const []const u8) !void {
        const got = try commands.undeclared(testing.allocator, c.arena.allocator(), &c.wf, &c.g, at);
        errdefer for (got) |g| std.debug.print("  {s}\n", .{g.path});
        try testing.expectEqual(want.len, got.len);
        for (want, got) |x, g| try testing.expectEqualStrings(x, workflow.keyPath(c.wf.root, g.path));
    }
};

fn rule(comptime name: []const u8, comptime fields: []const u8, comptime shell: []const u8) []const u8 {
    return "[[rules]]\nname = \"" ++ name ++ "\"\n" ++ fields ++ "shell = '''" ++ shell ++ "'''\nmemory = \"1M\"\n";
}

test "[unit] - [named]: a command names what its rule declares, what lies beside its outputs and what it writes, and none of it counts" {
    var s = try Scratch.init();
    for ([_][]const u8{ "lib", "db", "out", "ref", "ref/deep" }) |d| _ = try s.dir(d);
    for ([_][]const u8{ "in.txt", "lib/do.sh", "db/a", "out/extra.log", "ref/g.fa", "ref/deep/x", "notes.txt", "a.diag" }) |f| _ = try s.file(f, "x");
    var c = try Case.init(s, comptime rule("r", "input = [\"in.txt\", \"ref/deep\"]\noutput = [\"out/r.txt\"]\nlog = \"r.log\"\ndiagnostics = [\"a.diag\"]\n", "bash lib/do.sh in.txt ./in.txt ref/deep/x --db db/a ref out/extra.log a.diag r.log /etc/hostname /dev/null gone.txt >> notes.txt; cat notes.txt > out/r.txt"));
    defer c.deinit();

    try c.expect(0, &.{ "lib/do.sh", "db/a" });
}

test "[unit] - [named]: paths are seen from the rule's workdir, and a container rule only names what its container sees" {
    var s = try Scratch.init();
    for ([_][]const u8{ "w", "w/conf", "ref", "far" }) |d| _ = try s.dir(d);
    for ([_][]const u8{ "w/conf/a.ini", "ref/g.fa", "ref/g.fa.fai", "far/b" }) |f| _ = try s.file(f, "x");
    const root = s.path;
    var buf: [2048]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "[[rules]]\nname = \"moves\"\noutput = [\"m.txt\"]\nworkdir = \"w\"\nshell = \"cat conf/a.ini ../ref/g.fa > ../m.txt\"\nmemory = \"1M\"\n" ++
        "[[rules]]\nname = \"boxed\"\noutput = [\"b.txt\"]\ncontainer = \"img\"\nshell = \"tool {s}/ref/g.fa /var/empty/x > b.txt\"\nmemory = \"1M\"\n", .{root});
    var c = try Case.init(s, text);
    defer c.deinit();

    try c.expect(0, &.{"ref/g.fa"});
    try c.expect(1, &.{"ref/g.fa"});
}

test "[unit] - [lint]: validate notes undeclared paths once per step, and another rule's output only when nothing orders the two" {
    var s = try Scratch.init();
    _ = try s.file("do.sh", "x");
    _ = try s.file("w.bin", "x");
    var c = try Case.init(s, comptime rule("S1__sort", "output = [\"o/1\"]\n", "bash do.sh w.bin > o/1") ++ rule("S2__sort", "output = [\"o/2\"]\n", "bash do.sh > o/2") ++
        rule("late", "input = [\"o/1\"]\noutput = [\"late.txt\"]\n", "cat o/1 o/2 > late.txt") ++ rule("last", "input = [\"late.txt\"]\noutput = [\"last.txt\"]\n", "cat late.txt o/1 > last.txt") ++
        rule("one", "output = [\"one.txt\"]\n", "cp do.sh one.txt"));
    defer c.deinit();
    const a = c.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);

    try kanit.lint.undeclared(testing.allocator, a, &out.writer, &c.wf, &c.g, &.{ true, true, true, true, true });

    try testing.expectEqualStrings("note: the commands of 2 rules of step sort name 2 paths they do not declare, such as do.sh, so a change there reruns nothing; add them to input (kanit explain S1__sort lists them)\n" ++
        "note: the command of rule one names do.sh, which it does not declare, so a change there reruns nothing; add it to input\n" ++
        "note: the command of rule late names o/2, which rule S2__sort writes, without declaring it, so late can start before S2__sort ends; add it to input\n", out.written());
}

test "[edge] - [lint]: validate notes undeclared paths for ten steps and counts the rest" {
    var s = try Scratch.init();
    _ = try s.file("do.sh", "x");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (0..12) |i| try text.print(arena.allocator(), "[[rules]]\nname = \"r{d}\"\noutput = [\"o/{d}\"]\nshell = \"bash do.sh > o/{d}\"\nmemory = \"1M\"\n", .{ i, i, i });
    var c = try Case.init(s, text.items);
    defer c.deinit();
    const a = c.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);

    try kanit.lint.undeclared(testing.allocator, a, &out.writer, &c.wf, &c.g, &@as([12]bool, @splat(true)));

    try testing.expectEqual(@as(usize, 11), std.mem.count(u8, out.written(), "\n"));
    try testing.expect(std.mem.endsWith(u8, out.written(), "\nnote: 2 more steps name undeclared paths too; kanit explain RULE lists them\n"));
}

test "[unit] - [named]: a change is known from the identity in the attempt's record, and from the change time where the record has none" {
    var s = try Scratch.init();
    for ([_][]const u8{ "db", "db/deep", "old", "new" }) |d| _ = try s.dir(d);
    for ([_][]const u8{ "do.sh", "db/a", "db/deep/b", "late.sh" }) |f| _ = try s.file(f, "x");
    var c = try Case.init(s, comptime rule("r", "output = [\"o/r\"]\n", "bash do.sh db/ ./late.sh > o/r"));
    defer c.deinit();
    const a = c.arena.allocator();
    const gpa = testing.allocator;
    var folders: commands.Folders = .init(gpa, null);
    defer folders.deinit();
    const seen = try commands.undeclaredNow(&folders, a, &c.wf, &c.g, 0);
    try testing.expectEqual(@as(usize, 3), seen.len);
    const kept = try commands.untouched(&folders, a, c.wf.root, seen[0..2]);
    _ = try c.s.file("new/record.json", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .rule = "r", .undeclared = kept }, .{})}));
    _ = try c.s.file("old/record.json", "{\"rule\":\"r\"}");
    const with = try std.fs.path.join(a, &.{ c.wf.root, "new" });
    const without = try std.fs.path.join(a, &.{ c.wf.root, "old" });
    const before = "2020-01-01T00:00:00.000Z";
    const after = "2999-01-01T00:00:00.000Z";

    try expectChanged(&c, with, after, &.{ false, false, false });
    try expectChanged(&c, with, before, &.{ false, false, true });
    try expectChanged(&c, without, after, &.{ false, false, false });
    try expectChanged(&c, without, before, &.{ true, true, true });

    try sys.writeFile(gpa, try std.fs.path.join(a, &.{ c.wf.root, "db/deep/b" }), "deeper");
    try expectChanged(&c, with, after, &.{ false, false, false });
    try sys.writeFile(gpa, try std.fs.path.join(a, &.{ c.wf.root, "db/a" }), "longer");
    try expectChanged(&c, with, after, &.{ false, true, false });
    try sys.writeFile(gpa, try std.fs.path.join(a, &.{ c.wf.root, "do.sh" }), "longer");
    try expectChanged(&c, with, after, &.{ true, true, false });
    const listed_before = try commands.untouched(&folders, a, c.wf.root, seen[0..2]);
    try testing.expectEqual(@as(usize, 1), listed_before.len);
    try testing.expectEqualStrings("db", listed_before[0].path);
    var fresh: commands.Folders = .init(gpa, null);
    defer fresh.deinit();
    try testing.expectEqual(@as(usize, 0), (try commands.untouched(&fresh, a, c.wf.root, seen[0..2])).len);
}

fn expectChanged(c: *Case, attempt: []const u8, finished: []const u8, want: []const bool) !void {
    var folders: commands.Folders = .init(testing.allocator, null);
    defer folders.deinit();
    const got = try commands.sinceRun(&folders, c.arena.allocator(), &c.wf, &c.g, 0, attempt, finished);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |x, g| try testing.expectEqual(x, g.changed);
}

test "[regression] - [named]: a file that was put back after a failed rerun does not count as changed" {
    var s = try Scratch.init();
    for ([_][]const u8{ "old", "new" }) |d| _ = try s.dir(d);
    _ = try s.file("do.sh", "x");
    var c = try Case.init(s, comptime rule("r", "output = [\"o/r\"]\n", "bash ./do.sh > o/r"));
    defer c.deinit();
    const a = c.arena.allocator();
    const gpa = testing.allocator;
    const script = try std.fs.path.join(a, &.{ c.wf.root, "do.sh" });
    var plain: commands.Folders = .init(gpa, null);
    defer plain.deinit();
    const seen = try commands.undeclaredNow(&plain, a, &c.wf, &c.g, 0);
    _ = try c.s.file("new/record.json", try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .rule = "r", .undeclared = seen }, .{})}));
    _ = try c.s.file("old/record.json", "{\"rule\":\"r\"}");
    try sys.unlink(gpa, script);
    try sys.writeFile(gpa, script, "x");

    var data: kanit.state.Data = .{ .restored = .{} };
    var ids = kanit.state.Identities.init(gpa);
    defer ids.deinit();
    ids.restored = &data.restored;
    var folders: commands.Folders = .init(gpa, &ids);
    defer folders.deinit();
    for ([_]bool{ true, false }) |changed| {
        for ([_][]const u8{ "new", "old" }) |attempt| {
            const got = try commands.sinceRun(&folders, a, &c.wf, &c.g, 0, try std.fs.path.join(a, &.{ c.wf.root, attempt }), "2020-01-01T00:00:00.000Z");
            try testing.expectEqual(changed, got[0].changed);
        }
        try data.restored.?.map.put(a, script, .{ .id = (try commands.identity(&plain, a, script)).?, .was = seen[0].id });
    }
}

// --- Programs that PATH finds ---

const path_rules = helpers.head ++
    "[[rules]]\nname = \"sorts\"\noutput = [\"s.txt\"]\nshell = \"LC_ALL=C 'sort' /opt/cut a.join > s.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"copies\"\noutput = [\"c.txt\"]\nshell = \"cp ./in c.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"boxed\"\ncontainer = \"img\"\noutput = [\"b.txt\"]\nshell = \"sort in > b.txt\"\nmemory = \"1M\"\n";

const PathBench = struct {
    s: Scratch,
    arena: std.heap.ArenaAllocator,
    wf: workflow.Workflow,
    g: kanit.graph.Graph,

    fn init(self: *PathBench) !void {
        self.* = .{ .s = try .init(), .arena = .init(testing.allocator), .wf = undefined, .g = undefined };
        for ([_][]const u8{ "x", "y", "venv" }) |d| _ = try self.s.dir(d);
        for ([_][]const u8{ "x/sort", "x/cut", "x/join", "y/cp", "y/only" }) |p| try self.program(p);
        _ = try self.s.file("venv/sort", "not executable");
        try self.s.link("link", "x");
        var problem: workflow.Problem = .{};
        self.wf = try helpers.loadText(&self.s, path_rules, &problem);
        self.g = try kanit.graph.build(testing.allocator, &self.wf, &problem);
        for ([_][]const u8{ "s.txt", "c.txt", "b.txt" }) |f| _ = try self.s.file(f, f);
    }

    fn deinit(self: *PathBench) void {
        self.g.deinit();
        self.wf.deinit();
        self.arena.deinit();
        self.s.deinit();
    }

    fn program(self: *PathBench, name: []const u8) !void {
        const path = try self.s.file(name, "#!/bin/sh\n");
        const fd = try sys.openRead(testing.allocator, path);
        defer sys.close(fd);
        _ = try sys.check(std.os.linux.fchmod(fd, 0o755));
    }

    fn text(self: *PathBench, path: []const u8, rest: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        const root = try std.mem.replaceOwned(u8, a, path, "@", self.s.path);
        return std.fmt.allocPrint(a, "PATH={s}\n{s}", .{ root, rest });
    }

    fn decide(self: *PathBench, was: []const u8, now: []const u8, note: bool) ![]const u8 {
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

    fn expect(self: *PathBench, was: []const u8, now: []const u8, want: []const u8) !void {
        try testing.expectEqualStrings(want, try self.decide(try self.text(was, "LANG unset\n"), try self.text(now, "LANG unset\n"), false));
    }
};

test "[unit] - [programs]: repeated entries, missing folders and links to the same folder change nothing" {
    var b: PathBench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("@/x:@/y", "@/x:@/x:@/none:@/y:@/x", "- | - | -");
    try b.expect("@/link:@/y", "@/x/:@/y/.", "- | - | -");
    try b.expect("@/x:@/y", "@/y:@/x", "- | - | -");
    try b.expect("@/x:@/y", "@/venv:@/x:@/y", "- | - | -");
}

test "[unit] - [programs]: a program that moved, is gone or is new counts for the host rules that name it" {
    var b: PathBench = undefined;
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
    var b: PathBench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.s.dir("env");
    try b.s.link("env/sort", "../x/sort");
    try b.s.link("env/cp", "../y");
    try b.expect("@/x:@/y", "@/env:@/x:@/y", "PATH finds another sort | - | -");
}

test "[unit] - [programs]: where entries are empty or relative or a folder cannot be listed, the text counts once the folders differ" {
    var b: PathBench = undefined;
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
    var b: PathBench = undefined;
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
    var b: PathBench = undefined;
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
    var b: PathBench = undefined;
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
