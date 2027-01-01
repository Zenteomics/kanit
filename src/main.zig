//! Command-line entry point.
const std = @import("std");
const linux = std.os.linux;
const kanit = @import("kanit");
const sys = kanit.sys;
const workflow = kanit.workflow;
const graph = kanit.graph;
const run = kanit.run;
const plan = kanit.plan;
const take = kanit.take;
const state = kanit.state;
const monitor = kanit.monitor;
const report = kanit.report;
const cli = kanit.cli;

fn cmdHelp(c: Ctx, args: []const []const u8) !Exit {
    const s: kanit.log.Style = .{ .color = sys.colorOn(1, c.env) };
    var buf: [8192]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    if (args.len == 0) {
        try cli.writeOverview(&w.interface, s);
    } else {
        const cmd = cli.command(args[0]) orelse return (cli.Parser{ .a = c.a, .err = c.err, .name = args[0] }).unknownCommand();
        try cli.writeCommandHelp(&w.interface, cmd, s);
    }
    try w.interface.flush();
    return .ok;
}

// --- Errors ---

const Exit = cli.Exit;

fn fail(comptime fmt: []const u8, args: anytype) Exit {
    std.debug.print("kanit: " ++ fmt ++ "\n", args);
    return .usage;
}

fn failed(comptime fmt: []const u8, args: anytype) Exit {
    std.debug.print("kanit: " ++ fmt ++ "\n", args);
    return .failed;
}

fn stateFailed(c: Ctx, err: anyerror, root: []const u8) !Exit {
    const why = (try state.loadErrorText(c.a, err, try kanit.records.recordsDir(c.a, root))) orelse return err;
    return failed("{s}", .{why});
}

fn unreadable(err: anyerror, ids: *const state.Identities) !Exit {
    if (err == error.Unreadable) return fail("{s}", .{ids.problem});
    return err;
}

const Ctx = struct {
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const [:0]const u8,
    err: *std.Io.Writer,

    fn parser(c: Ctx) cli.Parser {
        return .{ .a = c.a, .err = c.err, .name = c.argv[1] };
    }
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) {
        var buf: [8192]u8 = undefined;
        var w = std.Io.File.stderr().writerStreaming(init.io, &buf);
        try cli.writeOverview(&w.interface, .{});
        try w.interface.flush();
        return @intFromEnum(Exit.usage);
    }
    const gpa = if (@import("builtin").mode == .Debug) init.gpa else std.heap.smp_allocator;
    var err_buf: [4096]u8 = undefined;
    var err_w = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const ctx: Ctx = .{ .gpa = gpa, .a = a, .io = init.io, .env = init.environ_map, .argv = args, .err = &err_w.interface };
    const cmd = args[1];
    const rest = args[2..];
    const eq = std.mem.eql;
    if (!eq(u8, cmd, "run") and !eq(u8, cmd, "clean") and !std.mem.startsWith(u8, cmd, "__")) kanit.process.defaultAction(.PIPE);
    if (cli.command(cmd) != null) for (rest) |arg| {
        if (eq(u8, arg, "--help") or eq(u8, arg, "-h")) return @intFromEnum(try cmdHelp(ctx, &.{cmd}));
    };
    const code = dispatch(ctx, cmd, rest) catch |err| switch (err) {
        error.NoSpace, error.AccessDenied, error.TooManyOpenFiles, error.PathTooLong, error.WriteFailed, error.OutOfMemory => stopped(cmd, err),
        else => return err,
    };
    return @intFromEnum(code);
}

fn stopped(cmd: []const u8, err: anyerror) Exit {
    const next: []const u8 = if (err == error.NoSpace and std.mem.eql(u8, cmd, "run")) "; free some space, and run again" else "";
    if (sys.failedPath(err)) |path| return failed("{s} stopped: {s}: {s}{s}", .{ cmd, path, sys.errorText(err), next });
    return failed("{s} stopped: {s}{s}", .{ cmd, sys.errorText(err), next });
}

fn dispatch(ctx: Ctx, cmd: []const u8, rest: []const [:0]const u8) !Exit {
    const Name = enum {
        version,
        @"--version",
        help,
        @"--help",
        @"-h",
        validate,
        graph,
        plan,
        @"dry-run",
        explain,
        verify,
        run,
        watch,
        status,
        wait,
        report,
        clean,
        logs,
        init,
        schema,
        prepare,
        control,
        completion,
        __rules,
        __hold,
        __netns,
        __guard,
    };
    return switch (std.meta.stringToEnum(Name, cmd) orelse return ctx.parser().unknownCommand()) {
        .version, .@"--version" => cmdVersion(ctx, rest),
        .help, .@"--help", .@"-h" => cmdHelp(ctx, rest),
        .validate => cmdValidate(ctx, rest),
        .graph => cmdGraph(ctx, rest),
        .plan, .@"dry-run" => cmdPlan(ctx, rest),
        .explain => cmdExplain(ctx, rest),
        .verify => cmdVerify(ctx, rest),
        .run => cmdRun(ctx, rest),
        .watch => cmdWatch(ctx, rest, false),
        .status => cmdWatch(ctx, rest, true),
        .wait => cmdWait(ctx, rest),
        .report => cmdReport(ctx, rest),
        .clean => cmdClean(ctx, rest),
        .logs => cmdLogs(ctx, rest),
        .init => cmdInit(ctx, rest),
        .schema => cmdSchema(ctx, rest),
        .prepare => cmdPrepare(ctx, rest),
        .control => cmdControl(ctx, rest),
        .completion => cmdCompletion(ctx, rest),
        .__rules => cmdRules(ctx, rest),
        .__hold => hold(ctx.a, rest),
        .__netns => netns(rest),
        .__guard => guard(ctx.a),
    };
}

fn cmdVersion(ctx: Ctx, rest: []const [:0]const u8) !Exit {
    if (rest.len > 0) return fail("version takes no arguments; run kanit version", .{});
    try out(ctx.io, "kanit {s}\n", .{kanit.version});
    return .ok;
}

fn out(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

const Loaded = struct {
    wf: workflow.Workflow,
    g: graph.Graph,
    mask: []bool,

    fn deinit(self: *Loaded) void {
        self.g.deinit();
        self.wf.deinit();
    }
};

fn rootOf(c: Ctx, common: *const cli.Common) !?[]const u8 {
    const here = try sys.cwd(c.a);
    if (common.workflow) |w| {
        const id = (try sys.stat(c.gpa, w)) orelse {
            if (common.workdir == null) {
                std.debug.print("kanit: no workflow file {s}; -d DIR names a working directory\n", .{w});
                return null;
            }
            return try workdirOf(c, here, common.workdir.?);
        };
        if (id.isDir()) {
            std.debug.print("kanit: {s} is a directory; name the workflow file in it, or give -d {s} to work there\n", .{ w, w });
            return null;
        }
    }
    if (common.workdir) |d| return try workdirOf(c, here, d);
    const given = if (common.workflow) |w| std.fs.path.dirname(try sys.absolute(c.a, here, w)) orelse "/" else here;
    return (try sys.realpath(c.a, given)) orelse {
        std.debug.print("kanit: working directory does not exist: {s}\n", .{given});
        return null;
    };
}

fn workdirOf(c: Ctx, here: []const u8, dir: []const u8) !?[]const u8 {
    const given = try sys.absolute(c.a, here, dir);
    const real = (try sys.realpath(c.a, given)) orelse {
        std.debug.print("kanit: working directory does not exist: {s}\n", .{given});
        return null;
    };
    if (!((try sys.stat(c.gpa, real)) orelse return null).isDir()) {
        std.debug.print("kanit: -d names a file, not a directory: {s}\n", .{given});
        return null;
    }
    return real;
}

fn showSnippet(c: Ctx, path: []const u8, problem: workflow.Problem) void {
    if (problem.line == 0) return;
    const source = sys.readFile(c.gpa, path) catch return;
    defer c.gpa.free(source);
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(c.io, &buf);
    workflow.snippet(&w.interface, source, problem.line, problem.col) catch return;
    w.interface.flush() catch {};
}

fn printProblems(c: Ctx, wpath: []const u8, wf_abs: []const u8, problem: workflow.Problem) void {
    if (problem.count <= 1) {
        std.debug.print("kanit: {s}: {s}\n", .{ wpath, problem.message });
    } else {
        std.debug.print("kanit: {s}: {d} problems\n", .{ wpath, problem.count });
        var lines = std.mem.splitScalar(u8, problem.message, '\n');
        while (lines.next()) |line| std.debug.print("  {s}\n", .{line});
        if (problem.count > workflow.Problem.max_listed) std.debug.print("  and {d} more\n", .{problem.count - workflow.Problem.max_listed});
    }
    showSnippet(c, wf_abs, problem);
}

fn load(c: Ctx, common: *const cli.Common) !?Loaded {
    const wpath = common.workflow orelse default: {
        if (sys.exists(c.gpa, default_workflow)) break :default default_workflow;
        std.debug.print("kanit: no workflow file given, and no {s} in this directory\n", .{default_workflow});
        return null;
    };
    const root = (try rootOf(c, common)) orelse return null;
    const wf_abs = try sys.absolute(c.a, try sys.cwd(c.a), wpath);
    var problem: workflow.Problem = .{};
    var wf = workflow.load(c.gpa, wf_abs, root, &problem) catch |err| switch (err) {
        error.Invalid => {
            printProblems(c, wpath, wf_abs, problem);
            c.gpa.free(problem.message);
            return null;
        },
        else => return err,
    };
    errdefer wf.deinit();
    var g = graph.build(c.gpa, &wf, &problem) catch |err| switch (err) {
        error.Cycle, error.Invalid => {
            const lined = try graphProblem(c, wf_abs, root, problem);
            printProblems(c, wpath, wf_abs, lined);
            c.gpa.free(lined.message);
            wf.deinit();
            return null;
        },
        else => return err,
    };
    errdefer g.deinit();
    var unknown: ?[]const u8 = null;
    const mask = graph.select(c.a, &wf, &g, common.targets.items, &unknown) catch |err| switch (err) {
        error.UnknownTarget => {
            var names: std.ArrayList([]const u8) = .empty;
            for (wf.rules) |r| try names.append(c.a, r.name);
            if (workflow.closest(names.items, unknown.?)) |hint| {
                std.debug.print("kanit: unknown target '{s}'; did you mean '{s}'?\n", .{ unknown.?, hint });
            } else std.debug.print("kanit: unknown target '{s}': no rule of {s} has that name\n", .{ unknown.?, wpath });
            g.deinit();
            wf.deinit();
            return null;
        },
        else => return err,
    };
    return .{ .wf = wf, .g = g, .mask = mask };
}

fn cmdValidate(c: Ctx, args: []const [:0]const u8) !Exit {
    var v: cli.Validate = .{};
    if (try v.parse(c.parser(), args)) |e| return e;
    var l = (try load(c, &v.common)) orelse return .usage;
    defer l.deinit();
    var selected: usize = 0;
    for (l.mask) |m| selected += @intFromBool(m);
    var text: std.Io.Writer.Allocating = .init(c.gpa);
    defer text.deinit();
    const w = &text.writer;
    try w.print("valid: {s} (", .{l.wf.name});
    try kanit.units.count(w, l.wf.rules.len, "rule", "rules");
    try w.print(", {d} selected, ", .{selected});
    try kanit.units.count(w, l.wf.groups.len, "group", "groups");
    try w.print(", {d} shared)\n", .{l.wf.shared.len});
    try kanit.lint.notes(c.a, w, &l.wf, l.mask);
    try kanit.lint.undeclared(c.gpa, c.a, w, &l.wf, &l.g, l.mask);
    try kanit.lint.unquoted(c.a, w, &l.wf, l.mask);
    var missing: usize = 0;
    if (v.inputs) missing = try kanit.lint.missingInputs(c.gpa, w, &l.wf, &l.g, l.mask);
    try sys.writeAll(1, text.written());
    return if (missing > 0) .failed else .ok;
}

fn cmdGraph(c: Ctx, args: []const [:0]const u8) !Exit {
    var ga: cli.Graph = .{};
    if (try ga.parse(c.parser(), args)) |e| return e;
    var opts = ga.opts;
    var l = (try load(c, &ga.common)) orelse return .usage;
    defer l.deinit();
    if (ga.focus) |text| opts.focus = kanit.graph.Focus.parse(text, &l.wf);
    const kind = ga.format orelse if (sys.isTerminal(1)) kanit.graph.ViewFormat.text else .dot;
    var text: std.Io.Writer.Allocating = .init(c.gpa);
    defer text.deinit();
    const v = kanit.graph.buildView(c.a, &l.wf, &l.g, l.mask, opts) catch |err| switch (err) {
        error.UnknownRule => return fail("no rule named {s} in {s}", .{
            if (opts.focus) |f| f.rule else if (opts.why) |p| if (l.wf.findRule(p[0]) == null) p[0] else p[1] else "?",
            l.wf.path,
        }),
        error.UnknownShared => return fail("no shared input named {s} in {s}", .{ opts.users.?, l.wf.path }),
        error.NoPath => return failed(
            "{s} does not lead to {s}: no rule between them reads what the one before writes",
            .{ opts.why.?[0], opts.why.?[1] },
        ),
        error.NotSelected => return fail(
            "{s} is not among the rules --target selects",
            .{if (!l.mask[l.wf.findRule(opts.why.?[0]).?]) opts.why.?[0] else opts.why.?[1]},
        ),
        else => return err,
    };
    switch (kind) {
        .dot => try kanit.graph.writeDot(c.a, &text.writer, l.wf.name, v),
        .json => try kanit.graph.writeJson(&text.writer, v),
        .text => if (opts.why) |p|
            try kanit.graph.writeWhy(&text.writer, &l.wf, &l.g, try kanit.graph.whyPath(c.a, &l.wf, &l.g, l.mask, p[0], p[1]))
        else
            try kanit.graph.writeText(c.a, &text.writer, v),
    }
    try sys.writeAll(1, text.written());
    return .ok;
}

fn checkPlanManifest(c: Ctx, st: *state.State, ids: *state.Identities, manifest: ?[]const u8) !?bool {
    const m = manifest orelse return true;
    const check = try run.checkManifest(c.gpa, st, ids, try sys.absolute(c.a, try sys.cwd(c.a), m), false, c.err);
    try c.err.flush();
    return if (check.usable) check.ok else null;
}

fn noteLiveLaunch(c: Ctx, root: []const u8) !void {
    const rec = try kanit.records.recordsDir(c.a, root);
    if (kanit.records.running(c.gpa, rec))
        std.debug.print("kanit: a launch is running in {s}; rules it has not finished show their earlier records\n", .{root});
}

fn planContext(c: Ctx, l: *Loaded, st: *state.State, ids: *state.Identities, pass: []const []const u8) !plan.Context {
    var ctx = try plan.Context.init(c.gpa, c.a, &l.wf, &l.g, st, ids, try state.envText(c.a, c.env, pass), c.env);
    ctx.pass_env = pass;
    return ctx;
}

const Elsewhere = struct { stale: []const plan.Stale, programs: ?kanit.commands.Unnamed };

fn decideFrom(c: Ctx, ctx: *plan.Context, l: *const Loaded, given: []const u8, copied: bool, ds: []plan.Decision) !?Elsewhere {
    const from = (try workdirOf(c, try sys.cwd(c.a), given)) orelse return null;
    var why: []const u8 = "";
    const src = take.Source.open(c.gpa, c.a, from, &l.wf, l.wf.path, false, &why) catch |err| {
        if (err != error.Refused) return err;
        _ = fail("cannot take results with --from: {s}", .{why});
        return null;
    };
    defer src.deinit();
    const lookalikes = try src.copied(c.a, copied, l.mask);
    if (lookalikes > 0) {
        var note: std.Io.Writer.Allocating = .init(c.a);
        try plan.writeCopiesNote(&note.writer, lookalikes, from);
        std.debug.print("kanit: {s}", .{note.written()});
    }
    if (kanit.records.running(c.gpa, try kanit.records.recordsDir(c.a, from)))
        std.debug.print("kanit: a launch is running in {s}; run --from would refuse until it has ended\n", .{from});
    var choice = take.choose(ctx, src, l.mask, ds, false) catch |err| {
        _ = try unreadable(err, if (src.ids.problem.len > 0) &src.ids else ctx.ids);
        return null;
    };
    take.merge(&choice, l.mask, ds);
    ctx.from = from;
    return .{
        .stale = try choice.there.stale(choice.decided, choice.take),
        .programs = try choice.there.env.unnamed(&src.st, src.wf.rules, choice.take),
    };
}

fn cmdPlan(c: Ctx, args: []const [:0]const u8) !Exit {
    var pa: cli.Plan = .{};
    if (try pa.parse(c.parser(), args)) |e| return e;
    var l = (try load(c, &pa.common)) orelse return .usage;
    defer l.deinit();
    if (try c.parser().applyThreads(&l.wf, pa.threads.items)) |e| return e;
    var st = plan.loadState(c.gpa, l.wf.root, c.a) catch |err| return stateFailed(c, err, l.wf.root);
    defer st.deinit();
    var ids = state.Identities.initFor(c.gpa, &st);
    defer ids.deinit();
    var ctx = planContext(c, &l, &st, &ids, pa.pass.items) catch |err| return unreadable(err, &ids);
    try noteLiveLaunch(c, l.wf.root);
    ctx.rerun = pa.rerun;
    ctx.rerun_rules = pa.reruns.items;
    if (try c.parser().knownRules(&l.wf, pa.reruns.items)) |e| return e;
    const manifest_ok = (try checkPlanManifest(c, &st, &ids, pa.manifest)) orelse return .usage;
    var buf: [16384]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    const ds = ctx.decideAll(l.mask) catch |err| return unreadable(err, &ids);
    var changed_since = try ctx.stale(ds, l.mask);
    var elsewhere: ?kanit.commands.Unnamed = null;
    if (pa.from) |given| {
        const there = (try decideFrom(c, &ctx, &l, given, pa.copied, ds)) orelse return .usage;
        changed_since = try std.mem.concat(c.a, plan.Stale, &.{ changed_since, there.stale });
        elsewhere = there.programs;
    }
    const rows = &w.interface;
    try if (pa.json)
        plan.printJson(rows, &ctx, ds, l.mask, changed_since)
    else if (pa.summary)
        plan.printSummary(rows, &ctx, ds, l.mask)
    else if (pa.rules)
        plan.printRules(rows, &ctx, ds, l.mask)
    else
        plan.printPlan(rows, &ctx, ds, l.mask);
    var refused: usize = 0;
    var missing: usize = 0;
    var changed: usize = 0;
    var running = false;
    for (ds, l.mask) |d, m| if (m and d.run) {
        running = true;
        if (std.mem.startsWith(u8, d.reason, "input missing")) missing += 1;
        if (std.mem.startsWith(u8, d.reason, "output changed")) changed += 1;
    };
    if (missing + changed > 0) {
        refused += missing + changed;
        std.debug.print(
            "kanit: run would refuse this launch: {d} {s} with a missing input, {d} with an output changed outside kanit\n",
            .{ missing, kanit.units.plural(missing, "rule", "rules"), changed },
        );
    }
    const copied = if (running) try plan.countCopies(c.a, &st, &ids, &l.wf, l.mask) else 0;
    if (copied > 0) {
        var text: std.Io.Writer.Allocating = .init(c.a);
        try plan.writeCopiesNote(&text.writer, copied, null);
        std.debug.print("kanit: {s}", .{text.written()});
    }
    try noteStale(c, &ctx, changed_since);
    const kept = try c.a.alloc(bool, l.wf.rules.len);
    for (kept, ds, l.mask) |*x, d, m| x.* = m and !d.run and !d.take;
    if (try ctx.env.unnamed(&st, l.wf.rules, kept) orelse elsewhere) |u| {
        var text: std.Io.Writer.Allocating = .init(c.a);
        try plan.writePrograms(&text.writer, u);
        std.debug.print("kanit: {s}", .{text.written()});
    }
    if (!manifest_ok) {
        refused += 1;
        std.debug.print("kanit: run would refuse this launch: inputs do not match the input manifest\n", .{});
    }
    if (pa.budget) {
        const runs = try c.a.alloc(bool, l.wf.rules.len);
        var reused: usize = 0;
        for (runs, ds, l.mask) |*r, d, m| {
            r.* = m and d.run;
            reused += @intFromBool(m and !d.run);
        }
        refused += try plan.printBudget(c.gpa, c.a, &w.interface, &l.wf, runs, reused, .{
            .threads = pa.max_threads orelse run.defaultThreads(kanit.cgroup.callerCeiling(c.gpa)),
            .memory_mib = pa.max_memory orelse run.defaultMemoryMib(c.gpa, kanit.cgroup.callerCeiling(c.gpa)),
            .defaults = pa.max_threads == null and pa.max_memory == null,
        });
    }
    try w.interface.flush();
    return if (refused > 0) .failed else .ok;
}

fn noteStale(c: Ctx, ctx: *const plan.Context, changed: []const plan.Stale) !void {
    var text: std.Io.Writer.Allocating = .init(c.a);
    try plan.writeStale(&text.writer, ctx, changed);
    var lines = std.mem.tokenizeScalar(u8, text.written(), '\n');
    while (lines.next()) |line| std.debug.print("kanit: {s}\n", .{line});
}

fn cmdExplain(c: Ctx, args: []const [:0]const u8) !Exit {
    var pa: cli.Plan = .{ .explain = true };
    if (try pa.parse(c.parser(), args)) |e| return e;
    var l = (try load(c, &pa.common)) orelse return .usage;
    defer l.deinit();
    if (try c.parser().applyThreads(&l.wf, pa.threads.items)) |e| return e;
    var st = plan.loadState(c.gpa, l.wf.root, c.a) catch |err| return stateFailed(c, err, l.wf.root);
    defer st.deinit();
    var ids = state.Identities.initFor(c.gpa, &st);
    defer ids.deinit();
    var ctx = planContext(c, &l, &st, &ids, pa.pass.items) catch |err| return unreadable(err, &ids);
    try noteLiveLaunch(c, l.wf.root);
    ctx.rerun = pa.rerun;
    ctx.rerun_rules = pa.reruns.items;
    if (try c.parser().knownRules(&l.wf, pa.reruns.items)) |e| return e;
    const here = try sys.cwd(c.a);
    const asked = (try kanit.names.findRule(c.a, &l.wf, here, pa.rule)) orelse
        return fail("{s}", .{try kanit.names.unknownRule(c.a, &l.wf, here, pa.rule)});
    if (!((try checkPlanManifest(c, &st, &ids, pa.manifest)) orelse return .usage))
        std.debug.print("kanit: run would refuse this launch: inputs do not match the input manifest\n", .{});
    var buf: [16384]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    plan.explain(&w.interface, &ctx, l.mask, asked) catch |err| return unreadable(err, &ids);
    try w.interface.flush();
    return .ok;
}

fn cmdVerify(c: Ctx, args: []const [:0]const u8) !Exit {
    var va: cli.Verify = .{};
    if (try va.parse(c.parser(), args)) |e| return e;
    var l = (try load(c, &va.common)) orelse return .usage;
    defer l.deinit();
    const rec = try kanit.records.recordsDir(c.a, l.wf.root);
    const lock: ?sys.Fd = if (!sys.exists(c.gpa, rec)) null else kanit.records.lock(c.gpa, rec) catch |err| switch (err) {
        error.Busy => return failed("a launch is running in {s}; verify after it ends", .{l.wf.root}),
        else => return err,
    };
    defer if (lock) |fd| sys.close(fd);
    var st = plan.loadState(c.gpa, l.wf.root, c.a) catch |err| return stateFailed(c, err, l.wf.root);
    defer st.deinit();
    var ids = state.Identities.initFor(c.gpa, &st);
    defer ids.deinit();
    var buf: [16384]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    const ok = try plan.verify(&w.interface, c.gpa, &st, &ids, &l.wf, &l.g, l.mask, .{ .content = va.content, .copied = va.copied, .json = va.json });
    try w.interface.flush();
    return if (ok) .ok else .failed;
}

fn cmdControl(c: Ctx, args: []const [:0]const u8) !Exit {
    var ca: cli.Control = .{};
    if (try ca.parse(c.parser(), args)) |e| return e;
    const root = (try rootOf(c, &ca.common)) orelse return .usage;
    const rec = try kanit.records.recordsDir(c.a, root);
    const dir = (try kanit.records.latestLaunch(c.gpa, c.a, rec)) orelse return failed("no launch recorded in {s}; kanit run starts one", .{rec});
    if (sys.exists(c.gpa, try std.fs.path.join(c.a, &.{ dir, "summary.json" })))
        return failed("the newest launch has ended: {s}; kanit run starts another", .{dir});
    if (!kanit.records.launchActive(c.gpa, dir))
        return failed("the newest launch did not finish, and no engine runs it: {s}; its engine ended without recording its end", .{dir});
    var tr = try kanit.tracker.Tracker.init(c.gpa, dir);
    defer tr.deinit();
    _ = try tr.update();
    if (tr.ending) return failed("the newest launch is ending and applies no more commands: {s}", .{dir});
    const rule: ?[]const u8 = if (ca.rule) |token| kanit.names.resolve(c.gpa, c.a, dir, token) orelse token else null;
    if (rule) |name| if (!tr.index.contains(name)) return failed("rule {s} is not part of the running launch", .{ca.rule.?});
    const line = if (rule) |name| try std.fmt.allocPrint(c.a, "{s} {s}\n", .{ ca.verb, name }) else "cancel\n";
    const fd = try sys.openWrite(c.gpa, try std.fs.path.join(c.a, &.{ dir, "control" }), .append);
    defer sys.close(fd);
    try sys.writeAll(fd, line);
    try out(c.io, "sent: {s}", .{line});
    return .ok;
}

const default_workflow = kanit.names.default_workflow;
const starter_workflow = @embedFile("templates/workflow.toml");
const starter_pipeline = @embedFile("templates/pipeline.toml");

fn cmdInit(c: Ctx, args: []const [:0]const u8) !Exit {
    var ia: cli.Init = .{};
    if (try ia.parse(c.parser(), args)) |e| return e;
    const file = ia.file;
    if (ia.template) {
        const path = file orelse "pipeline.toml";
        const sheet = if (std.fs.path.dirname(path)) |d| try std.fs.path.join(c.a, &.{ d, "samples.tsv" }) else "samples.tsv";
        for ([_][]const u8{ path, sheet }) |p| if (sys.exists(c.gpa, p)) return fail("{s} exists; init does not overwrite", .{p});
        sys.writeFile(c.gpa, path, starter_pipeline) catch |err| return failed("cannot write {s}: {s}", .{ path, sys.errorText(err) });
        sys.writeFile(c.gpa, sheet, "sample\treads\nS1\tdata/S1.txt\nS2\tdata/S2.txt\n") catch |err|
            return failed("cannot write {s}: {s}", .{ sheet, sys.errorText(err) });
        try out(c.io, "wrote {s} and {s}; its steps read data/S1.txt and data/S2.txt, which it does not create. Edit them, then: kanit prepare{s}\n", .{
            path,
            sheet,
            if (std.mem.eql(u8, path, "pipeline.toml")) "" else try std.fmt.allocPrint(c.a, " {s}", .{try kanit.names.quotedPath(c.a, "", path)}),
        });
        return .ok;
    }
    const path = file orelse default_workflow;
    if (sys.exists(c.gpa, path)) return fail("{s} exists; init does not overwrite", .{path});
    sys.writeFile(c.gpa, path, starter_workflow) catch |err| return failed("cannot write {s}: {s}", .{ path, sys.errorText(err) });
    try out(
        c.io,
        "wrote {s}; its example rules read data/S1.txt, which it does not create. Edit it, then: kanit validate {s}\n",
        .{ path, try kanit.names.quotedPath(c.a, "", path) },
    );
    return .ok;
}

fn cmdPrepare(c: Ctx, args: []const [:0]const u8) !Exit {
    var pa: cli.Prepare = .{};
    if (try pa.parse(c.parser(), args)) |e| return e;
    const output = pa.output;
    const run_file = pa.params;
    const check = pa.check;
    const cwd = try sys.cwd(c.a);
    const shown = pa.template orelse "pipeline.toml";
    const path = try sys.absolute(c.a, cwd, shown);
    if (!sys.exists(c.gpa, path)) return fail("no template {s}; a template is a pipeline file with [[steps]] (see kanit help prepare)", .{shown});
    const run_spec: ?kanit.prepare.RunFile = if (run_file) |r| .{ .path = try sys.absolute(c.a, cwd, r), .shown = r } else null;
    if (run_spec) |r| if (!sys.exists(c.gpa, r.path)) return fail("no run file {s}", .{r.shown});
    const beside = if (run_spec) |r| r.path else path;
    const out_path = if (output) |o|
        try sys.absolute(c.a, cwd, o)
    else
        try std.fs.path.join(c.a, &.{ std.fs.path.dirname(beside) orelse ".", default_workflow });
    if (std.mem.eql(u8, out_path, path)) return fail("the template and the workflow it prepares are the same file: give another with -o", .{});
    var problem: kanit.prepare.Problem = .{};
    const text = kanit.prepare.compileWith(c.gpa, c.a, path, shown, run_spec, &problem) catch |err| switch (err) {
        error.Invalid => return fail("{s}", .{problem.message}),
        else => return err,
    };
    for (problem.notes.items) |note| std.debug.print("kanit: note: {s}\n", .{note});
    const tmp = if (check) name: {
        var rnd: [8]u8 = undefined;
        sys.randomBytes(&rnd);
        break :name try std.fmt.allocPrint(
            c.a,
            "{s}/kanit-prepare-{s}.toml",
            .{ c.env.get("TMPDIR") orelse "/tmp", &std.fmt.bytesToHex(rnd, .lower) },
        );
    } else try std.fmt.allocPrint(c.a, "{s}.prepare-tmp", .{out_path});
    if (check) {
        const fd = sys.openWrite(c.gpa, tmp, .exclusive) catch |err| return failed("cannot write {s}: {s}", .{ tmp, sys.errorText(err) });
        defer sys.close(fd);
        sys.writeAll(fd, text) catch |err| return failed("cannot write {s}: {s}", .{ tmp, sys.errorText(err) });
    } else sys.writeFile(c.gpa, tmp, text) catch |err| return failed("cannot write {s}: {s}", .{ tmp, sys.errorText(err) });
    var keep_tmp = false;
    defer if (!keep_tmp) sys.unlink(c.gpa, tmp) catch {};
    const root = std.fs.path.dirname(out_path) orelse ".";
    var wproblem: workflow.Problem = .{};
    var wf = workflow.load(c.gpa, tmp, root, &wproblem) catch |err| switch (err) {
        error.Invalid => {
            notValid(c, shown, tmp, check, &keep_tmp, wproblem);
            return .usage;
        },
        else => return err,
    };
    defer wf.deinit();
    var g = graph.build(c.gpa, &wf, &wproblem) catch |err| switch (err) {
        error.Cycle, error.Invalid => {
            notValid(c, shown, tmp, check, &keep_tmp, try graphProblem(c, tmp, root, wproblem));
            return .usage;
        },
        else => return err,
    };
    defer g.deinit();
    const every = try c.a.alloc(bool, wf.rules.len);
    @memset(every, true);
    var notes: std.Io.Writer.Allocating = .init(c.a);
    try kanit.lint.unquoted(c.a, &notes.writer, &wf, every);
    var note_lines = std.mem.tokenizeScalar(u8, notes.written(), '\n');
    while (note_lines.next()) |line| std.debug.print("kanit: {s}\n", .{line});
    var steps: std.StringHashMapUnmanaged(void) = .empty;
    for (wf.rules) |r| try steps.put(c.a, r.labels.step, {});
    if (check) return comparePrepared(c, out_path, text, wf.rules.len, steps.count());
    try sys.rename(c.gpa, tmp, out_path);
    keep_tmp = true;
    var left_out: std.ArrayList(u8) = .empty;
    for (problem.left_out.items, 0..) |name, k|
        try left_out.print(c.a, "{s}{s}{s}", .{
            if (k == 0) ", leaving out " else ", ",
            if (steps.contains(name)) "another route of " else "",
            name,
        });
    if (left_out.items.len > 0) try left_out.appendSlice(c.a, ", whose enabled is false");
    const file = try kanit.names.fileArgument(c.a, cwd, out_path);
    try out(c.io, "wrote {s}: {d} {s} from {d} {s}{s}. Next: kanit graph{s} --by step, then kanit plan{s}\n", .{
        out_path,
        wf.rules.len,
        kanit.units.plural(wf.rules.len, "rule", "rules"),
        steps.count(),
        kanit.units.plural(steps.count(), "step", "steps"),
        left_out.items,
        file,
        file,
    });
    return .ok;
}

fn comparePrepared(c: Ctx, path: []const u8, text: []const u8, rules: usize, steps: usize) !Exit {
    const old = sys.readFile(c.gpa, path) catch |err| {
        if (err != error.FileNotFound) return err;
        const plural = kanit.units.plural;
        const counts = .{ path, rules, plural(rules, "rule", "rules"), steps, plural(steps, "step", "steps") };
        try out(c.io, "{s} does not exist: prepare would write {d} {s} from {d} {s}\n", counts);
        return .failed;
    };
    defer c.gpa.free(old);
    var diff: std.Io.Writer.Allocating = .init(c.gpa);
    defer diff.deinit();
    const differs = try kanit.prepare.writeDiff(c.a, &diff.writer, old, text);
    try sys.writeAll(1, diff.written());
    return if (differs) .failed else .ok;
}

fn notValid(c: Ctx, shown: []const u8, tmp: []const u8, check: bool, keep_tmp: *bool, problem: workflow.Problem) void {
    if (check) {
        std.debug.print("kanit: the workflow {s} prepares is not valid\n", .{shown});
    } else {
        keep_tmp.* = true;
        std.debug.print("kanit: the workflow {s} prepares is not valid; it is kept as {s} to read\n", .{ shown, tmp });
    }
    printProblems(c, if (check) "the prepared workflow" else tmp, tmp, problem);
    c.gpa.free(problem.message);
}

fn cmdSchema(c: Ctx, args: []const [:0]const u8) !Exit {
    if (try cli.noArguments(c.parser(), args)) |e| return e;
    var text: std.Io.Writer.Allocating = .init(c.gpa);
    defer text.deinit();
    try kanit.workflow.writeSchema(&text.writer);
    try sys.writeAll(1, text.written());
    return .ok;
}

fn cmdCompletion(c: Ctx, args: []const [:0]const u8) !Exit {
    if (cli.completionShell(c.parser(), args)) |e| return e;
    try out(c.io, "{s}", .{cli.bash_completion});
    return .ok;
}

fn cmdRules(c: Ctx, args: []const [:0]const u8) !Exit {
    var ra: cli.Plain = .{};
    if (try ra.parse(c.parser(), args)) |e| return e;
    const common = &ra.common;
    if (common.workflow == null) common.workflow = default_workflow;
    var problem: workflow.Problem = .{};
    const root = (try rootOf(c, common)) orelse return .usage;
    var wf = workflow.load(c.gpa, try sys.absolute(c.a, try sys.cwd(c.a), common.workflow.?), root, &problem) catch return .failed;
    defer wf.deinit();
    var buf: [16384]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    const n = try kanit.names.Names.init(c.a, wf.rules);
    for (wf.rules, n.word) |r, word| {
        try w.interface.print("{s}\n", .{r.name});
        if (!std.mem.eql(u8, word, r.name)) try w.interface.print("{s}\n", .{word});
    }
    try w.interface.flush();
    return .ok;
}

fn cmdLogs(c: Ctx, args: []const [:0]const u8) !Exit {
    var la: cli.Logs = .{};
    if (try la.parse(c.parser(), args)) |e| return e;
    const opts = la.opts;
    const root = (try rootOf(c, &la.common)) orelse return .usage;
    const rec = try kanit.records.recordsDir(c.a, root);
    const last = if (opts.launch == null) try kanit.records.lastThatRan(c.gpa, c.a, rec) else null;
    var named = if (last) |ran| ran.dir else null;
    if (opts.launch) |id| {
        named = try std.fs.path.join(c.a, &.{ rec, "launches", id });
        if (!sys.exists(c.gpa, named.?)) return failed("no launch {s} recorded in {s}", .{ id, rec });
    }
    const heading: kanit.monitor.Heading = .{ .word = la.rule, .color = sys.colorOn(1, c.env) };
    if (la.rule.len == 0) {
        const launch_dir = named orelse return failed("no launch recorded in {s}; kanit run starts one", .{rec});
        var tr = try kanit.tracker.Tracker.init(c.gpa, launch_dir);
        defer tr.deinit();
        _ = try tr.update();
        const shown = kanit.names.ofLaunch(c.gpa, c.a, launch_dir);
        var buf: [65536]u8 = undefined;
        var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
        var any = false;
        for (tr.rules.items) |r| {
            if (r.status != .failed or r.dir.len == 0) continue;
            if (any) try w.interface.writeAll("\n");
            any = true;
            var h = heading;
            h.always = true;
            h.word = if (shown) |n| (if (n.find(r.name)) |k| n.word[k] else r.name) else r.name;
            try kanit.monitor.showAttempt(c.gpa, c.a, &w.interface, r.dir, opts, h);
        }
        try w.interface.flush();
        if (!any) return failed("no rule failed in launch {s}; kanit logs RULE prints any rule's output", .{std.fs.path.basename(launch_dir)});
        return .ok;
    }
    const launch_dir = named orelse return failed("no launch recorded in {s}; kanit run starts one", .{rec});
    var h = heading;
    var rule = la.rule;
    if (kanit.names.workflowOf(c.gpa, c.a, launch_dir)) |read| {
        var wf = read;
        defer wf.deinit();
        const here = try sys.cwd(c.a);
        if (try kanit.names.findRule(c.a, &wf, here, la.rule)) |i| {
            rule = try c.a.dupe(u8, wf.rules[i].name);
            h.word = (try kanit.names.Names.init(c.a, wf.rules)).word[i];
        } else if (std.mem.indexOfScalar(u8, la.rule, '/') != null or try kanit.monitor.findAttempt(c.gpa, c.a, root, la.rule, opts) == null)
            return failed("{s} (in launch {s})", .{ try kanit.names.unknownRule(c.a, &wf, here, la.rule), std.fs.path.basename(launch_dir) });
    } else if (std.mem.indexOfScalar(u8, la.rule, '/') != null)
        return failed(
            "the workflow of launch {s} cannot be read, so {s} names no rule; give the rule's name",
            .{ std.fs.path.basename(launch_dir), la.rule },
        );
    const fresh = if (opts.follow and opts.launch == null and opts.attempt == null) try kanit.monitor.awaitAttempt(c.gpa, c.a, root, rule) else null;
    const dir = fresh orelse (try kanit.monitor.findAttempt(c.gpa, c.a, root, rule, opts)) orelse {
        if (opts.attempt) |n| return failed("no attempt {d} of rule {s} recorded in {s}", .{ n, rule, rec });
        if (opts.launch) |id| return failed("rule {s} did not run in launch {s}", .{ rule, id });
        return failed("no attempt of rule {s} recorded in {s}", .{ rule, rec });
    };
    var buf: [65536]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    try kanit.monitor.showAttempt(c.gpa, c.a, &w.interface, dir, opts, h);
    try w.interface.flush();
    return .ok;
}

fn cmdClean(c: Ctx, args: []const [:0]const u8) !Exit {
    var ca: cli.Clean = .{};
    if (try ca.parse(c.parser(), args)) |e| return e;
    var opts = ca.opts;
    opts.steps = ca.steps.items;
    const with_workflow = opts.intermediates and (ca.common.workflow != null or (ca.common.workdir == null and sys.exists(c.gpa, default_workflow)));
    if (opts.intermediates and !with_workflow and opts.steps.len == 0)
        return fail("clean --intermediates needs the workflow that marks them, or --step STEP", .{});
    var loaded: ?Loaded = if (with_workflow) (try load(c, &ca.common)) orelse return .usage else null;
    defer if (loaded) |*l| l.deinit();
    const root = if (loaded) |*l| l.wf.root else (try rootOf(c, &ca.common)) orelse return .usage;
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
    const r = kanit.clean.run(c.gpa, c.a, root, opts, if (loaded) |*l| &l.wf else null, c.env, &w.interface) catch |err| switch (err) {
        error.Busy => return failed("a launch is running in {s}; clean after it ends", .{root}),
        error.TwoRecordDirs => return failed(
            "{s} holds both .kanit and .workz record directories; keep the one with the launches you want and move the other away",
            .{root},
        ),
        error.PendingRecovery => return failed(
            "a killed launch left attempts in {s} for the next launch to recover; run kanit run first, then clean --intermediates",
            .{root},
        ),
        error.OutOfMemory => return err,
        error.CorruptState, error.UnsupportedState, error.CorruptLog, error.UnsupportedLog => {
            std.debug.print("kanit: clean --keep cannot tell which launches hold recorded results\n", .{});
            return stateFailed(c, err, root);
        },
        else => return failed("cannot clean {s}: {s}", .{ root, sys.errorText(err) }),
    };
    const verb = if (opts.dry_run) "would remove" else "removed";
    const units = kanit.units;
    try w.interface.print("{s} ", .{verb});
    try units.count(&w.interface, r.containers, "container", "containers");
    try w.interface.writeAll(" and ");
    try units.count(&w.interface, r.launches, "launch", "launches");
    try w.interface.writeAll(", ");
    try units.bytes(&w.interface, r.bytes);
    if (r.kept_for_records > 0) {
        try w.interface.writeAll("; kept ");
        try units.count(&w.interface, r.kept_for_records, "older launch that holds", "older launches that hold");
        try w.interface.writeAll(" recorded attempts");
    }
    if (r.kept_for_recovery > 0)
        try w.interface.print("; kept {d} that hold outputs a killed launch moved aside, which the next launch puts back", .{r.kept_for_recovery});
    if (opts.previous) {
        try w.interface.writeAll("; previous/ of ");
        try units.count(&w.interface, r.previous, "attempt", "attempts");
        try w.interface.writeAll(", ");
        try units.bytes(&w.interface, r.previous_bytes);
    }
    if (opts.intermediates) {
        try w.interface.writeAll("; ");
        try units.count(&w.interface, r.intermediates, "intermediate", "intermediates");
        try w.interface.writeAll(", ");
        try units.bytes(&w.interface, r.intermediate_bytes);
        if (r.intermediates_kept > 0) try w.interface.print(", {d} kept", .{r.intermediates_kept});
        if (r.scratch > 0) {
            try w.interface.writeAll("; scratch of ");
            try units.count(&w.interface, r.scratch, "attempt", "attempts");
            try w.interface.writeAll(", ");
            try units.bytes(&w.interface, r.scratch_bytes);
        }
    }
    if (r.failed > 0) try w.interface.print("; {d} could not be removed", .{r.failed});
    try w.interface.writeAll("\n");
    try w.interface.flush();
    return if (r.failed > 0) .failed else .ok;
}

fn cmdWatch(c: Ctx, args: []const [:0]const u8, summary: bool) !Exit {
    var wa: cli.Watch = .{ .summary = summary };
    if (try wa.parse(c.parser(), args)) |e| return e;
    const history = wa.history;
    const json = wa.json;
    const once = wa.once;
    const interval = wa.interval_ms;
    const launch = wa.launch;
    const color = wa.color and sys.colorOn(1, c.env);
    const common = &wa.common;
    if (history != null and common.workdir == null) if (common.workflow) |w| if (!sys.exists(c.gpa, w))
        return fail("--history takes a whole number of launches, and no workflow file {s} exists", .{w});
    const root = (try rootOf(c, common)) orelse return .usage;
    if (history) |n| {
        const rec = try kanit.records.recordsDir(c.a, root);
        if (try kanit.records.latestLaunch(c.gpa, c.a, rec) == null) return failed("no launch recorded in {s}; kanit run starts one", .{rec});
        var buf: [16384]u8 = undefined;
        var w = std.Io.File.stdout().writerStreaming(c.io, &buf);
        try monitor.history(c.gpa, &w.interface, root, n, json);
        try w.interface.flush();
        return .ok;
    }
    const newest = (try monitor.findLaunch(c.gpa, c.a, root, launch)) orelse return .failed;
    const style: kanit.log.Style = .{
        .color = color,
        .marks = kanit.log.marksFor(c.env),
        .cols = if (sys.isTerminal(1)) sys.terminalSize(1).cols else 0,
    };
    var dir = newest;
    const rec = try kanit.records.recordsDir(c.a, root);
    if (launch == null and !json) if (try kanit.records.lastThatRan(c.gpa, c.a, rec)) |ran| if (ran.refused) |refused| {
        dir = ran.dir;
        if (summary) {
            _ = try monitor.status(c.gpa, c.io, refused, true, style);
            try out(c.io, "\n", .{});
        } else std.debug.print(
            "kanit: launch {s} was refused; this is {s}, the last one that ran\n",
            .{ std.fs.path.basename(refused), std.fs.path.basename(dir) },
        );
    };
    const ok = if (summary) try monitor.status(c.gpa, c.io, dir, !json, style) else try monitor.watch(c.gpa, c.io, dir, once, interval, style);
    return if (ok) .ok else .failed;
}

fn cmdWait(c: Ctx, args: []const [:0]const u8) !Exit {
    var wa: cli.Wait = .{};
    if (try wa.parse(c.parser(), args)) |e| return e;
    const root = (try rootOf(c, &wa.common)) orelse return .usage;
    const rec = try kanit.records.recordsDir(c.a, root);
    const named = if (wa.launch == null) null else (try monitor.findLaunch(c.gpa, c.a, root, wa.launch)) orelse return .failed;
    const dir = switch (try kanit.monitor.awaitEnd(c.gpa, c.a, rec, named, wa.timeout_s)) {
        .none => return failed("no launch recorded in {s}; kanit run starts one", .{rec}),
        .running => |dir| {
            const after = if (wa.timeout_s.? == 0) "" else try std.fmt.allocPrint(
                c.a,
                " after {s}{s}",
                .{ wa.timeout, if (std.ascii.isDigit(wa.timeout[wa.timeout.len - 1])) " s" else "" },
            );
            if (dir) |d|
                std.debug.print("kanit: launch {s} is still running{s}\n", .{ std.fs.path.basename(d), after })
            else
                std.debug.print("kanit: a kanit command is still at work in {s}{s}, and its launch has not started\n", .{ root, after });
            return @enumFromInt(kanit.monitor.out_of_time);
        },
        .ended => |dir| dir,
    };
    const style: kanit.log.Style = .{
        .color = wa.color and sys.colorOn(1, c.env),
        .marks = kanit.log.marksFor(c.env),
        .cols = if (sys.isTerminal(1)) sys.terminalSize(1).cols else 0,
    };
    if (!try monitor.status(c.gpa, c.io, dir, !wa.json, style)) return .failed;
    return @enumFromInt((try kanit.monitor.exitStatus(c.gpa, dir)) orelse @intFromEnum(Exit.failed));
}

fn resolveLaunch(c: Ctx, rec: []const u8, name: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') == null) {
        const dir = try std.fs.path.join(c.a, &.{ rec, "launches", name });
        if (sys.exists(c.gpa, try std.fs.path.join(c.a, &.{ dir, "events.jsonl" }))) return dir;
    }
    const path = (try sys.realpath(c.a, name)) orelse return null;
    if (sys.exists(c.gpa, try std.fs.path.join(c.a, &.{ path, "events.jsonl" }))) return path;
    return kanit.records.latestLaunch(c.gpa, c.a, try kanit.records.recordsDir(c.a, path));
}

fn cmdReport(c: Ctx, args: []const [:0]const u8) !Exit {
    var ra: cli.Report = .{ .stdout_terminal = sys.isTerminal(1) };
    if (try ra.parse(c.parser(), args)) |e| return e;
    const launch = ra.launch;
    const format = ra.format;
    const bottlenecks = ra.bottlenecks;
    const compare = ra.compare;
    const suggest = ra.suggest;
    const methods = ra.methods;
    const output = ra.output;
    const kind = ra.kind();
    const root = (try rootOf(c, &ra.common)) orelse return .usage;
    const rec = try kanit.records.recordsDir(c.a, root);
    if (methods) {
        if (!sys.exists(c.gpa, rec)) return failed("no launch recorded in {s}; kanit run starts one", .{rec});
        const m = kanit.report.collectMethods(c.gpa, c.a, root) catch |err| switch (err) {
            error.CorruptState, error.UnsupportedState, error.CorruptLog, error.UnsupportedLog => return stateFailed(c, err, root),
            else => return err,
        };
        if (m.rules == 0) return failed("no rule has completed in {s}; there are no results to describe", .{root});
        var text: std.Io.Writer.Allocating = .init(c.gpa);
        defer text.deinit();
        if (format != null and format.? == .json)
            try kanit.report.writeMethodsJson(&text.writer, m)
        else
            try kanit.report.writeMethods(&text.writer, m);
        if (output) |path| {
            sys.writeFileReplace(c.gpa, path, text.written()) catch |err| return failed("cannot write {s}: {s}", .{ path, sys.errorText(err) });
        } else try sys.writeAll(1, text.written());
        return .ok;
    }
    const dir = if (launch) |id| try std.fs.path.join(c.a, &.{ rec, "launches", id }) else (try kanit.records.latestLaunch(c.gpa, c.a, rec)) orelse
        return failed("no launch recorded in {s}; kanit run starts one", .{rec});
    if (!sys.exists(c.gpa, dir)) return failed("no launch {s}", .{dir});
    if ((kind != .html or suggest) and kanit.records.launchActive(c.gpa, dir))
        std.debug.print(
            "kanit: launch {s} is still running; its attempts that have not ended have no record yet and are left out\n",
            .{std.fs.path.basename(dir)},
        );
    if (kind == .html) if (output) |path| {
        var unread: std.ArrayList([]const u8) = .empty;
        kanit.html.writeFile(c.gpa, c.a, path, dir, &unread) catch |err| return failed("cannot write {s}: {s}", .{ path, sys.errorText(err) });
        for (unread.items) |p| std.debug.print("kanit: {s} is not valid JSON; the report leaves it out\n", .{p});
        return if (unread.items.len > 0) .failed else .ok;
    };
    var text: std.Io.Writer.Allocating = .init(c.gpa);
    defer text.deinit();
    const w = &text.writer;
    var unread: std.ArrayList([]const u8) = .empty;
    if (suggest) {
        var l = try kanit.model.load(c.gpa, c.a, dir);
        defer l.deinit();
        unread = l.unreadable;
        const table = kind == .tsv and output == null and sys.isTerminal(1);
        try report.writeSuggestions(w, &l, if (kind == .json) .json else if (table) .table else .tsv);
    } else if (compare) |other| {
        const base = (try resolveLaunch(c, rec, other)) orelse return failed("no launch found for {s}", .{other});
        try report.writeCompare(c.gpa, c.a, w, base, dir, &unread);
    } else if (bottlenecks) {
        try report.writeBottlenecks(c.gpa, c.a, w, dir, &unread);
    } else switch (kind) {
        .html => try kanit.html.write(c.gpa, c.a, w, dir, &unread),
        .json, .tsv => {
            const rows = try kanit.model.attempts(c.gpa, c.a, dir, &unread);
            if (kind == .json) try report.writeJson(c.a, w, rows) else try report.writeTsv(w, rows);
            if (rows.len == 0 and unread.items.len == 0) try noAttempts(c, rec, dir, launch == null);
        },
    }
    for (unread.items) |p| std.debug.print("kanit: {s} is not valid JSON; the report leaves it out\n", .{p});
    const done: Exit = if (unread.items.len > 0) .failed else .ok;
    if (output) |path| {
        sys.writeFileReplace(c.gpa, path, text.written()) catch |err| return failed("cannot write {s}: {s}", .{ path, sys.errorText(err) });
        return done;
    }
    try sys.writeAll(1, text.written());
    return done;
}

fn cmdRun(c: Ctx, args: []const [:0]const u8) !Exit {
    var ra: cli.Run = .{};
    if (try ra.parse(c.parser(), args)) |e| return e;
    var opts = ra.opts;
    if (opts.check_reads) {
        opts.jobs = 1;
        opts.rerun = opts.rerun or opts.rerun_rules.len == 0;
    }
    const limits = if (try insideOwnScope(c)) c.env.get("KANIT_LIMITS") else null;
    opts.ceiling = if (limits) |text| kanit.cgroup.parseCeiling(text) else kanit.cgroup.callerCeiling(c.gpa);
    if (opts.max_threads) |n| if (n > opts.ceiling.threads orelse n) {
        const cap = opts.ceiling.threads.?;
        return fail("--max-threads {d} is more than the {d} {s} the cgroup kanit starts in allows", .{ n, cap, kanit.units.plural(cap, "thread", "threads") });
    };
    if (opts.max_memory_mib) |m| if (m > opts.ceiling.memory_mib orelse m)
        return fail("--max-memory {d}M is more than the {d} MiB the cgroup kanit starts in allows", .{ m, opts.ceiling.memory_mib.? });
    if (opts.input_manifest) |m| opts.input_manifest = try sys.absolute(c.a, try sys.cwd(c.a), m);
    if (opts.from) |given| opts.from = (try workdirOf(c, try sys.cwd(c.a), given)) orelse return .usage;
    if (opts.isolation and !try insideOwnScope(c)) return isolate(c, opts);
    var l = (try load(c, &ra.common)) orelse return .usage;
    defer l.deinit();
    if (try c.parser().applyThreads(&l.wf, ra.threads.items)) |e| return e;
    if (try c.parser().knownRules(&l.wf, ra.reruns.items)) |e| return e;
    const outcome = try run.execute(c.gpa, c.a, &l.wf, &l.g, l.mask, opts, c.env);
    return switch (outcome) {
        .ok => .ok,
        .failed => .failed,
        .invalid => .usage,
        .interrupted => .interrupted,
    };
}

fn insideOwnScope(c: Ctx) !bool {
    const stage = c.env.get("KANIT_STAGE") orelse return false;
    if (!std.mem.startsWith(u8, stage, "inner:")) return false;
    const unit = stage["inner:".len..];
    const text = sys.readFile(c.gpa, "/proc/self/cgroup") catch return false;
    defer c.gpa.free(text);
    const line = std.mem.trimEnd(u8, text, "\n");
    const scope = try std.fmt.allocPrint(c.a, "/{s}.scope", .{unit});
    return std.mem.startsWith(u8, line, "0::") and std.mem.endsWith(u8, line, scope);
}

fn isolate(c: Ctx, opts: run.Options) !Exit {
    const systemd_run = (try kanit.process.findProgram(c.gpa, c.a, kanit.process.searchPath(c.env), "systemd-run")) orelse
        return fail("systemd-run not found; isolation needs a systemd user manager (or use --no-isolation)", .{});
    const threads = opts.max_threads orelse run.defaultThreads(opts.ceiling);
    var memory = opts.max_memory_mib orelse run.defaultMemoryMib(c.gpa, opts.ceiling);
    memory += 256;
    const exe = try sys.selfExe(c.a);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ systemd_run, "--user", "--scope", "--quiet" });
    const dollar = std.mem.indexOfScalar(u8, exe, '$') != null or for (c.argv[1..]) |arg| {
        if (std.mem.indexOfScalar(u8, arg, '$') != null) break true;
    } else false;
    if (dollar) try argv.append(c.a, "--expand-environment=no");
    const unit = try std.fmt.allocPrint(c.a, "kanit-{d}-{x}", .{ linux.getpid(), sys.realNs() });
    try argv.append(c.a, try std.fmt.allocPrint(c.a, "--unit={s}", .{unit}));
    if (opts.slice) |slice| try argv.append(c.a, try std.fmt.allocPrint(c.a, "--slice={s}", .{slice}));
    try argv.appendSlice(c.a, &.{
        "-p", "Delegate=yes",
        "-p", try std.fmt.allocPrint(c.a, "MemoryMax={d}M", .{memory}),
        "-p", "MemorySwapMax=0",
        "-p", try std.fmt.allocPrint(c.a, "CPUQuota={d}%", .{@as(u64, threads) * 100}),
        "--", exe,
    });
    for (c.argv[1..]) |arg| try argv.append(c.a, arg);
    var env: std.ArrayList([]const u8) = .empty;
    var it = c.env.iterator();
    while (it.next()) |e|
        if (!std.mem.eql(u8, e.key_ptr.*, "KANIT_STAGE") and !std.mem.eql(u8, e.key_ptr.*, "KANIT_LIMITS"))
            try env.append(c.a, try std.fmt.allocPrint(c.a, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }));
    try env.append(c.a, try std.fmt.allocPrint(c.a, "KANIT_STAGE=inner:{s}", .{unit}));
    try env.append(c.a, try std.fmt.allocPrint(c.a, "KANIT_LIMITS={s}", .{try kanit.cgroup.ceilingText(c.a, opts.ceiling)}));
    const argv_z = try kanit.process.Vec.init(c.a, argv.items);
    const env_z = try kanit.process.Vec.init(c.a, env.items);
    const rc = linux.execve(try c.a.dupeZ(u8, systemd_run), argv_z.items.ptr, env_z.items.ptr);
    return fail("cannot start systemd-run: {s}", .{@tagName(linux.errno(rc))});
}

fn netns(args: []const [:0]const u8) Exit {
    const uid = linux.getuid();
    const gid = linux.getgid();
    var kill_fd: i32 = -1;
    if (args.len == 1) {
        const rc = linux.openat(linux.AT.FDCWD, args[0], .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return fail("cannot open {s}", .{args[0]});
        kill_fd = @intCast(rc);
    }
    var ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |sig| _ = linux.sigaction(sig, &ignore, null);
    if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNET)) != .SUCCESS)
        return fail("cannot create the run's network namespace", .{});
    var buf: [64]u8 = undefined;
    writeProc("/proc/self/setgroups", "deny") catch return fail("cannot deny setgroups", .{});
    writeProc("/proc/self/uid_map", std.fmt.bufPrint(&buf, "{d} {d} 1", .{ uid, uid }) catch unreachable) catch
        return fail("cannot map the user id", .{});
    writeProc("/proc/self/gid_map", std.fmt.bufPrint(&buf, "{d} {d} 1", .{ gid, gid }) catch unreachable) catch
        return fail("cannot map the group id", .{});
    const IfReq = extern struct { name: [16]u8, flags: i16, pad: [22]u8 };
    const sock = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock) == .SUCCESS) {
        var req: IfReq = std.mem.zeroes(IfReq);
        @memcpy(req.name[0..2], "lo");
        const fd: i32 = @intCast(sock);
        if (linux.errno(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req))) == .SUCCESS) {
            const iff_up: i16 = 1;
            req.flags |= iff_up;
            _ = linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&req));
        }
        _ = linux.close(fd);
    }
    _ = linux.write(1, "ready\n", 6);
    var byte: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(0, &byte, 1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) == .SUCCESS and rc > 0) continue;
        break;
    }
    if (kill_fd >= 0) _ = linux.write(kill_fd, "1", 1);
    return .ok;
}

fn guard(a: std.mem.Allocator) Exit {
    var ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |sig| _ = linux.sigaction(sig, &ignore, null);
    var live: std.AutoArrayHashMapUnmanaged(i32, void) = .empty;
    var buf: [4096]u8 = undefined;
    var line: [32]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const rc = linux.read(0, &buf, buf.len);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        for (buf[0..rc]) |c| {
            if (c != '\n') {
                if (len < line.len) line[len] = c;
                len += 1;
                continue;
            }
            defer len = 0;
            if (len < 2 or len > line.len) continue;
            const pgid = std.fmt.parseInt(i32, line[1..len], 10) catch continue;
            if (line[0] == '+') live.put(a, pgid, {}) catch {} else _ = live.swapRemove(pgid);
        }
    }
    for (live.keys()) |pgid| _ = linux.kill(-pgid, .KILL);
    return .ok;
}

fn writeProc(path: [*:0]const u8, text: []const u8) !void {
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    _ = try sys.check(rc);
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    _ = try sys.check(linux.write(fd, text.ptr, text.len));
}

fn hold(a: std.mem.Allocator, paths: []const [:0]const u8) Exit {
    var files: std.ArrayList([]u8) = .empty;
    var entry: ?[]u8 = null;
    for (paths) |p| kanit.state.listFiles(a, p, &files, &entry) catch return fail("cannot list shared input {s}", .{entry orelse p});
    var total: u64 = 0;
    for (files.items) |file| {
        const p = a.dupeZ(u8, file) catch return fail("out of memory listing shared input {s}", .{file});
        const fd_rc = linux.openat(linux.AT.FDCWD, p, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return fail("cannot open shared input {s}", .{p});
        const fd: i32 = @intCast(fd_rc);
        defer _ = linux.close(fd);
        var s: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &s)) != .SUCCESS)
            return fail("cannot read shared input {s}", .{p});
        if (s.mode & linux.S.IFMT != linux.S.IFREG) return fail("shared input {s} is not a regular file", .{p});
        if (s.size == 0) continue;
        const len: usize = @intCast(s.size);
        const m = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(m) != .SUCCESS) return fail("cannot map shared input {s}", .{p});
        const bytes: [*]const volatile u8 = @ptrFromInt(m);
        var sum: u8 = 0;
        var off: usize = 0;
        while (off < len) : (off += 4096) sum +%= bytes[off];
        std.mem.doNotOptimizeAway(sum);
        total += s.size;
    }
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "ready {d}\n", .{total}) catch unreachable;
    _ = linux.write(1, line.ptr, line.len);
    while (true) _ = linux.pause();
}

fn noAttempts(c: Ctx, rec: []const u8, dir: []const u8, newest: bool) !void {
    const id = std.fs.path.basename(dir);
    var why: []const u8 = if (kanit.records.launchActive(c.gpa, dir)) "none has ended yet" else "it ran no rule";
    if (sys.readFile(c.gpa, try std.fs.path.join(c.a, &.{ dir, "summary.json" }))) |text| {
        defer c.gpa.free(text);
        if (std.json.parseFromSliceLeaky(std.json.Value, c.a, text, .{ .allocate = .alloc_always })) |v| {
            if (kanit.fields.str(v, "error")) |e|
                why = try std.fmt.allocPrint(c.a, "it was {s}: {s}", .{ kanit.fields.str(v, "status") orelse "stopped", e });
        } else |_| {}
    } else |_| {}
    std.debug.print("kanit: launch {s} has no attempts; {s}\n", .{ id, why });
    if (!newest) return;
    const names = try kanit.records.launchNames(c.gpa, c.a, rec);
    var k = names.len;
    while (k > 0) {
        k -= 1;
        const attempts = try std.fs.path.join(c.a, &.{ rec, "launches", names[k], "attempts" });
        const inside = (try sys.dirNames(c.gpa, c.a, attempts)) orelse continue;
        if (inside.len == 0) continue;
        std.debug.print("kanit: the newest launch that ran attempts is {s}: kanit report{s} --launch {s}\n", .{
            names[k],
            try kanit.names.dirOption(c.a, sys.cwd(c.a) catch "", std.fs.path.dirname(rec) orelse rec),
            names[k],
        });
        return;
    }
}

fn graphProblem(c: Ctx, path: []const u8, root: []const u8, first: workflow.Problem) !workflow.Problem {
    var problem: workflow.Problem = .{};
    var wf = workflow.loadWithLines(c.gpa, path, root, &problem) catch |err| switch (err) {
        error.Invalid => {
            c.gpa.free(first.message);
            return problem;
        },
        else => return err,
    };
    defer wf.deinit();
    var g = graph.build(c.gpa, &wf, &problem) catch |err| switch (err) {
        error.Cycle, error.Invalid => {
            c.gpa.free(first.message);
            return problem;
        },
        else => return err,
    };
    g.deinit();
    c.gpa.free(problem.message);
    return first;
}
