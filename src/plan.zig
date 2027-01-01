//! The run's reuse decision, without running: `plan`, `explain` and `verify`. A
//! launch decides with the same code before its first rule starts. A removed
//! output that a running rule reads is rebuilt first: its producer runs again
//! before the reader.
//!
//! `verify --copied` takes the files of a copied run folder for the recorded
//! ones. A copy has the size and modification time of its original and another
//! inode; its present identity is entered in the state's `restored`, where it
//! stands for the recorded one, so no key changes. Where a digest is known, the
//! bytes decide instead. Equal size and time are no proof of equal bytes, so
//! this happens on request only.
const std = @import("std");
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const state = @import("state.zig");
const records = @import("records.zig");
const container = @import("container.zig");
const process = @import("process.zig");
const naming = @import("names.zig");
const commands = @import("commands.zig");
const schedule = @import("schedule.zig");
const logging = @import("log.zig");
const units = @import("units.zig");
const Allocator = std.mem.Allocator;
const tracker = @import("tracker.zig");
const eql = std.mem.eql;

pub const Decision = struct {
    run: bool,
    take: bool = false,
    check: bool = false,
    reason: []const u8,
    key: ?state.Key = null,
};

pub const Context = struct {
    gpa: Allocator,
    a: Allocator,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    st: *state.State,
    ids: *state.Identities,
    env_text: []const u8,
    env: commands.Environment,
    engine_id: []const u8,
    rerun: bool = false,
    rerun_rules: []const []const u8 = &.{},
    checks: bool = false,
    held: []const bool = &.{},
    cut: ?state.Cutoff = null,
    environ: *const std.process.Environ.Map,
    pass_env: []const []const u8 = &.{},
    extras: []const []const u8 = &.{},
    names: naming.Names,
    rebuild: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    folders: commands.Folders,
    from: ?[]const u8 = null,
    looked: bool = false,
    latest: ?[]const u8 = null,

    pub fn init(
        gpa: Allocator,
        a: Allocator,
        wf: *const workflow.Workflow,
        g: *const graph.Graph,
        st: *state.State,
        ids: *state.Identities,
        env_text: []const u8,
        environ: *const std.process.Environ.Map,
    ) !Context {
        ids.removed = &st.data.removed;
        ids.restored = &st.data.restored;
        return .{
            .environ = environ,
            .folders = .init(a, ids),
            .gpa = gpa,
            .a = a,
            .wf = wf,
            .g = g,
            .st = st,
            .ids = ids,
            .env_text = env_text,
            .env = .init(gpa, a, wf.root, env_text),
            .engine_id = state.engine_key_text,
            .names = try naming.Names.init(a, wf.rules),
        };
    }

    pub fn decideAll(self: *Context, mask: []const bool) ![]Decision {
        self.cut = try state.Cutoff.init(self.a, self.gpa, self.wf, self.st, self.ids, false);
        if (self.extras.len == 0) self.extras = try self.resolveExtras(mask);
        const out = try self.a.alloc(Decision, self.wf.rules.len);
        while (true) {
            for (out) |*d| d.* = .{ .run = false, .reason = "not selected" };
            for (self.g.order) |i| {
                if (!mask[i]) continue;
                out[i] = try self.decide(i, out);
            }
            if (!try self.needsRebuild(mask, out)) return out;
        }
    }

    pub fn stale(self: *Context, ds: []const Decision, mask: []const bool) ![]const Stale {
        var out: std.ArrayList(Stale) = .empty;
        for (self.g.order) |i| {
            if (!mask[i] or ds[i].run) continue;
            const e = self.st.data.rules.map.get(self.wf.rules[i].name) orelse continue;
            for (try commands.sinceRun(&self.folders, self.a, self.wf, self.g, i, e.attempt, e.finished)) |p|
                if (p.changed) try out.append(self.a, .{ .rule = i, .path = workflow.keyPath(self.wf.root, p.path) });
        }
        return out.items;
    }

    fn lastFailure(self: *Context, rule: []const u8) !?[]const u8 {
        if (!self.looked) {
            self.looked = true;
            const rec = try records.recordsDir(self.a, self.wf.root);
            const launches = records.launchNames(self.gpa, self.a, rec) catch return null;
            var k = launches.len;
            while (k > 0 and self.latest == null) {
                k -= 1;
                const dir = try std.fs.path.join(self.a, &.{ rec, "launches", launches[k] });
                const ran = (sys.dirNames(self.gpa, self.a, try std.fs.path.join(self.a, &.{ dir, "attempts" })) catch continue) orelse continue;
                if (ran.len > 0) self.latest = dir;
            }
        }
        const dir = try std.fs.path.join(self.a, &.{ self.latest orelse return null, "attempts", rule });
        const numbers = (records.attemptNames(self.gpa, self.a, dir) catch return null) orelse return null;
        if (numbers.len == 0) return null;
        const text = sys.readFile(self.gpa, try std.fs.path.join(self.a, &.{ dir, numbers[numbers.len - 1], "record.json" })) catch return null;
        defer self.gpa.free(text);
        const record = std.json.parseFromSliceLeaky(
            struct { status: []const u8, reason: []const u8 },
            self.a,
            text,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch return null;
        if (!std.mem.eql(u8, record.status, "failed")) return null;
        return try std.fmt.allocPrint(self.a, last_failed ++ ": {s}", .{record.reason});
    }

    fn needsRebuild(self: *Context, mask: []const bool, ds: []const Decision) !bool {
        var more = false;
        for (self.wf.rules, 0..) |r, i| {
            if (!mask[i] or !ds[i].run) continue;
            for (r.input_abs) |in| {
                if (!self.st.data.removed.map.contains(in) or sys.exists(self.gpa, in)) continue;
                const p = self.g.producer.get(in) orelse continue;
                if (!mask[p] or ds[p].run or self.rebuild.contains(p)) continue;
                try self.rebuild.put(self.a, p, in);
                more = true;
            }
        }
        return more;
    }

    fn resolveExtras(self: *Context, mask: []const bool) ![]const []const u8 {
        var images: std.StringHashMapUnmanaged([]const u8) = .empty;
        const refs = try container.imageRefs(self.a, self.wf, mask);
        if (refs.len > 0) {
            const podman = (try container.findPodman(self.gpa, self.a, process.searchPath(self.environ))) orelse {
                std.debug.print("kanit: podman is not on PATH; container rules cannot be planned exactly\n", .{});
                return container.ruleExtras(self.a, self.wf, &images);
            };
            const envp = try process.Vec.init(self.a, try state.hostEnv(self.a, self.environ, self.pass_env));
            const devnull = try sys.openRead(self.gpa, "/dev/null");
            defer sys.close(devnull);
            var unresolved: ?container.Unresolved = null;
            images = try container.resolveImages(self.a, podman, refs, &envp, devnull, &unresolved, null);
            if (unresolved) |u| std.debug.print("kanit: a run would refuse: {s}\n", .{try u.text(self.a)});
        }
        return container.ruleExtras(self.a, self.wf, &images);
    }

    pub fn asked(self: *const Context, i: usize) bool {
        if (self.rerun or (self.held.len > 0 and self.held[i])) return true;
        for (self.rerun_rules) |n| if (std.mem.eql(u8, n, self.wf.rules[i].name)) return true;
        return false;
    }

    fn current(self: *Context, i: usize, e: *const state.Entry, k: *const state.Key) !bool {
        if (self.rebuild.contains(i) or try state.reuseCheck(self.gpa, self.ids, e, k) != .reuse) return false;
        return !try commands.anyChanged(&self.folders, self.a, self.wf, self.g, i, e.attempt, e.finished);
    }

    fn decide(self: *Context, i: usize, prior: []const Decision) !Decision {
        const r = &self.wf.rules[i];
        for (r.input_abs, r.input) |in, written| {
            if (self.g.produces(in)) continue;
            const gone = self.st.data.removed.map.contains(in) and !sys.exists(self.gpa, in);
            if (gone or (try self.ids.get(in)) == null)
                return .{ .run = true, .reason = try std.fmt.allocPrint(self.a, "input missing: {s}", .{written}) };
        }
        for (self.g.parents[i]) |p| if (prior[p].run and !prior[p].check) {
            const pr = &self.wf.rules[p];
            const reason = if (pr.cutoff)
                try std.fmt.allocPrint(self.a, "producer {s} runs" ++ if_repeated, .{self.names.word[p]})
            else
                try std.fmt.allocPrint(self.a, "producer {s} runs", .{self.names.word[p]});
            return .{ .run = true, .reason = reason };
        };
        const e = self.st.data.rules.map.get(r.name) orelse
            return .{ .run = true, .reason = (try self.lastFailure(r.name)) orelse "no completed record" };
        var missing: ?[]const u8 = null;
        const k = (try state.ruleKey(
            self.a,
            self.ids,
            self.wf,
            self.g.parents[i],
            i,
            self.st,
            &self.cut.?,
            Prior{ .ds = prior },
            try self.env.of(self.st, r),
            self.engine_id,
            self.extras[i],
            &missing,
        )) orelse
            return .{ .run = true, .reason = try std.fmt.allocPrint(self.a, "input missing: {s}", .{missing.?}) };
        if (self.asked(i)) return .{ .run = true, .check = self.checks and try self.current(i, &e, &k), .reason = "rerun requested", .key = k };
        if (self.rebuild.get(i)) |path|
            return .{ .run = true, .reason = try std.fmt.allocPrint(
                self.a,
                "removed output needed: {s}",
                .{workflow.keyPath(self.wf.root, path)},
            ), .key = k };
        const reason = switch (try state.reuseCheck(self.gpa, self.ids, &e, &k)) {
            .reuse => return .{ .run = false, .reason = "unchanged", .key = k },
            .key => |what| if (std.mem.eql(u8, what, "environment")) env: {
                const was = self.st.data.envs.map.get(e.env) orelse break :env "environment changed";
                var names: std.ArrayList([]const u8) = .empty;
                for (try state.envChanges(self.a, was, self.env_text)) |c| {
                    if (!std.mem.eql(u8, c.name, "PATH") or try self.env.counts(self.st, r)) try names.append(self.a, c.name);
                }
                if (names.items.len == 1) if (try self.env.moved(self.st, r)) |m|
                    break :env try std.fmt.allocPrint(self.a, "PATH {s} {s}{s}{s}", .{
                        if (m.now == null) "no longer finds" else if (m.was == null) "now finds" else "finds another",
                        m.name,
                        if (m.script != null) ", named in " else "",
                        m.script orelse "",
                    });
                break :env try std.fmt.allocPrint(self.a, "environment changed: {s}", .{try std.mem.join(self.a, ", ", names.items)});
            } else try std.fmt.allocPrint(self.a, "{s} changed", .{what}),
            .output_missing => |p| try std.fmt.allocPrint(self.a, "output missing: {s}", .{p}),
            .output_changed => |p| try std.fmt.allocPrint(self.a, "output changed: {s} (run refuses without --rerun-rule or --rerun)", .{p}),
        };
        return .{ .run = true, .reason = reason, .key = k };
    }
};

const stale_max = 10;

pub const Stale = struct { rule: usize, path: []const u8 };

pub fn writeStale(w: *std.Io.Writer, ctx: *const Context, list: []const Stale) !void {
    const Step = struct { rules: usize, paths: usize, first: Stale, last: usize };
    var steps: std.StringArrayHashMapUnmanaged(Step) = .empty;
    for (list) |s| {
        const gop = try steps.getOrPut(ctx.a, ctx.wf.rules[s.rule].labels.step);
        if (!gop.found_existing) gop.value_ptr.* = .{ .rules = 1, .paths = 0, .first = s, .last = s.rule };
        gop.value_ptr.paths += 1;
        gop.value_ptr.rules += @intFromBool(gop.value_ptr.last != s.rule);
        gop.value_ptr.last = s.rule;
    }
    for (steps.keys(), steps.values(), 0..) |step, v, k| {
        if (k == stale_max)
            return w.print(
                "note: {d} more {s} the same; kanit plan --json lists them all\n",
                .{ steps.count() - k, units.plural(steps.count() - k, "step has", "steps have") },
            );
        const word = ctx.names.word[v.first.rule];
        if (v.paths == 1)
            try w.print(
                "note: rule {s} is reused, but {s} changed since it ran, and the rule does not declare it; add it to input, or run again with --rerun-rule {s}\n",
                .{ word, v.first.path, word },
            )
        else if (v.rules == 1)
            try w.print(
                "note: rule {s} is reused, but {d} undeclared paths its command names changed since it ran, such as {s}; add them to input, or run again with --rerun-rule {s}\n",
                .{ word, v.paths, v.first.path, word },
            )
        else
            try w.print(
                "note: {d} rules of step {s} are reused, but undeclared paths their commands name changed since they ran, such as {s}; add them to input, or run each again with --rerun-rule (kanit explain {s} lists them)\n",
                .{ v.rules, step, v.first.path, word },
            );
    }
}

pub fn writePrograms(w: *std.Io.Writer, u: commands.Unnamed) !void {
    try w.writeAll("note: PATH finds other programs than when the reused rules ran: ");
    try commands.writeMoved(w, u.first);
    if (u.count > 1) try w.print(", and {d} more", .{u.count - 1});
    try w.print("; no command or script of theirs names {s}, so none runs again\n", .{if (u.count > 1) "one" else "it"});
}

const Prior = struct {
    ds: []const Decision,
    pub fn get(self: Prior, p: usize) ?[]const u8 {
        return if (self.ds[p].key) |k| k.key else null;
    }
};

const last_failed = "last attempt failed";

pub const if_repeated = "; reused if its outputs repeat";

pub const taken_reasons = [_]struct { end: []const u8, class: []const u8 }{
    .{ .end = " exists here", .class = "an output exists here" },
    .{ .end = " was made here", .class = "a producer was made here" },
    .{ .end = " holds other files here", .class = "a folder it reads holds other files here" },
    .{ .end = ", which its command names, differs here", .class = "a file its command names differs here" },
    .{ .end = " differs here", .class = "an input differs here" },
};

pub const changed_there = "changed since it was made";

pub fn reasonClass(reason: []const u8) []const u8 {
    for (taken_reasons) |r| if (std.mem.endsWith(u8, reason, r.end)) return r.class;
    if (std.mem.startsWith(u8, reason, "producer "))
        return if (std.mem.endsWith(u8, reason, if_repeated)) "a cutoff producer runs" ++ if_repeated else "a producer runs";
    for ([_][]const u8{ last_failed, "input missing", "output missing", "output changed", "removed output needed", changed_there }) |p|
        if (std.mem.startsWith(u8, reason, p)) return p;
    return reason;
}

pub fn printSummary(w: *std.Io.Writer, ctx: *const Context, ds: []const Decision, mask: []const bool) !void {
    var groups: std.StringArrayHashMapUnmanaged(struct { d: Decision, n: usize }) = .empty;
    for (ctx.g.order) |i| {
        if (!mask[i]) continue;
        const key = try std.fmt.allocPrint(ctx.a, "{s}\x00{s}", .{ decided(ds[i]), reasonClass(ds[i].reason) });
        const gop = try groups.getOrPut(ctx.a, key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .d = ds[i], .n = 0 };
        gop.value_ptr.n += 1;
    }
    const Sort = struct {
        vals: []const @TypeOf(groups.values()[0]),
        pub fn lessThan(s: @This(), x: usize, y: usize) bool {
            return s.vals[x].n > s.vals[y].n;
        }
    };
    groups.sort(Sort{ .vals = groups.values() });
    var total: Totals = .{};
    for (groups.keys(), groups.values()) |k, v| {
        const reason = k[std.mem.indexOfScalar(u8, k, 0).? + 1 ..];
        try w.print("{d:>6} {s:<5} {s}\n", .{ v.n, decided(v.d), reason });
        total.add(v.d, v.n);
    }
    try total.write(w, ctx.from);
}

fn decided(d: Decision) []const u8 {
    return if (d.run) "run" else if (d.take) "take" else "reuse";
}

const Totals = struct {
    run: usize = 0,
    take: usize = 0,
    reuse: usize = 0,

    fn add(self: *Totals, d: Decision, n: usize) void {
        (if (d.run) &self.run else if (d.take) &self.take else &self.reuse).* += n;
    }

    fn write(self: Totals, w: *std.Io.Writer, from: ?[]const u8) !void {
        try w.print("{d} to run, ", .{self.run});
        if (from) |dir| try w.print("{d} to take from {s}, ", .{ self.take, dir });
        try w.print("{d} to reuse\n", .{self.reuse});
    }
};

fn grouped(ctx: *const Context, mask: []const bool) bool {
    var steps: usize = 0;
    var selected: usize = 0;
    const seen = ctx.a.alloc(bool, ctx.names.steps.len) catch return true;
    @memset(seen, false);
    for (mask, 0..) |m, i| if (m) {
        selected += 1;
        if (ctx.names.sample_of[i] != null) return true;
        if (!seen[ctx.names.step_of[i]]) steps += 1;
        seen[ctx.names.step_of[i]] = true;
    };
    return steps < selected;
}

pub fn printPlan(w: *std.Io.Writer, ctx: *const Context, ds: []const Decision, mask: []const bool) !void {
    if (!grouped(ctx, mask)) return printRules(w, ctx, ds, mask);
    const n = &ctx.names;
    const Row = struct {
        rules: usize = 0,
        run: usize = 0,
        take: usize = 0,
        first: ?usize = null,
        reasons: std.StringArrayHashMapUnmanaged(usize) = .empty,
    };
    const rows = try ctx.a.alloc(Row, n.steps.len);
    @memset(rows, .{});
    for (ctx.g.order) |i| {
        if (!mask[i]) continue;
        const r = &rows[n.step_of[i]];
        r.rules += 1;
        r.take += @intFromBool(ds[i].take);
        if (!ds[i].run) continue;
        r.run += 1;
        if (r.first == null) r.first = i;
        const gop = try r.reasons.getOrPut(ctx.a, reasonClass(ds[i].reason));
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    var step_w: usize = 4;
    var tool_w: usize = 0;
    for (rows, n.steps) |r, st| if (r.rules > 0) {
        step_w = @max(step_w, units.columns(st.name));
        tool_w = @max(tool_w, units.columns(st.tool orelse ""));
    };
    if (tool_w > 0) tool_w = @max(tool_w, 4);
    try logging.pad(w, "STEP", step_w + 2);
    if (tool_w > 0) try logging.pad(w, "TOOL", tool_w + 2);
    try w.writeAll(if (ctx.from == null) "RULES    RUN  REUSE  WHY\n" else "RULES    RUN   TAKE  REUSE  WHY\n");
    var total: Totals = .{};
    for (rows, n.steps) |r, st| {
        if (r.rules == 0) continue;
        total.run += r.run;
        total.take += r.take;
        total.reuse += r.rules - r.run - r.take;
        try logging.pad(w, st.name, step_w + 2);
        if (tool_w > 0) try logging.pad(w, st.tool orelse "", tool_w + 2);
        try w.print("{d:>5}  {d:>5}  ", .{ r.rules, r.run });
        if (ctx.from != null) try w.print("{d:>5}  ", .{r.take});
        try w.print("{d:>5}  ", .{r.rules - r.run - r.take});
        if (r.run == 0) {
            try w.writeAll("unchanged\n");
            continue;
        }
        if (r.run == 1) {
            const i = r.first.?;
            if (n.sample[i].len > 0)
                try w.print("{s}: ", .{n.sample[i]})
            else if (!std.mem.eql(u8, n.word[i], st.name)) try w.print("{s}: ", .{n.word[i]});
            try w.print("{s}\n", .{ds[i].reason});
            continue;
        }
        if (r.reasons.count() == 1) {
            try w.print("{s}\n", .{r.reasons.keys()[0]});
            continue;
        }
        for (r.reasons.keys(), r.reasons.values(), 0..) |why, count, k| try w.print("{s}{s} ({d})", .{ if (k > 0) ", " else "", why, count });
        try w.writeAll("\n");
    }
    try total.write(w, ctx.from);
}

pub fn printRules(w: *std.Io.Writer, ctx: *const Context, ds: []const Decision, mask: []const bool) !void {
    const n = &ctx.names;
    const widths = n.widths(mask);
    const step_w = @max(widths.step, 4);
    try logging.pad(w, if (widths.sample > 0) "STEP" else "RULE", step_w + 2);
    if (widths.sample > 0) try logging.pad(w, "SAMPLE", @max(widths.sample, 6) + 2);
    try w.writeAll("DECISION  WHY\n");
    var total: Totals = .{};
    for (ctx.g.order) |i| {
        if (!mask[i]) continue;
        const d = ds[i];
        total.add(d, 1);
        try logging.pad(w, n.step[i], step_w + 2);
        if (widths.sample > 0) try logging.pad(w, n.sample[i], @max(widths.sample, 6) + 2);
        try logging.pad(w, decided(d), 10);
        try w.print("{s}\n", .{d.reason});
    }
    try total.write(w, ctx.from);
}

pub fn printJson(w: *std.Io.Writer, ctx: *const Context, ds: []const Decision, mask: []const bool, changed: []const Stale) !void {
    const Changed = struct { rule: []const u8, path: []const u8 };
    const undeclared = try ctx.a.alloc(Changed, changed.len);
    for (changed, undeclared) |s, *u| u.* = .{ .rule = ctx.wf.rules[s.rule].name, .path = s.path };
    const Entry = struct { rule: []const u8, step: []const u8, sample: ?[]const u8, run: bool, take: bool, reason: []const u8 };
    var list: std.ArrayList(Entry) = .empty;
    var total: Totals = .{};
    for (ctx.g.order) |i| {
        if (!mask[i]) continue;
        const r = &ctx.wf.rules[i];
        total.add(ds[i], 1);
        try list.append(ctx.a, .{
            .rule = r.name,
            .step = r.labels.step,
            .sample = r.labels.sample,
            .run = ds[i].run,
            .take = ds[i].take,
            .reason = ds[i].reason,
        });
    }
    try w.print("{f}\n", .{std.json.fmt(.{
        .v = records.record_version,
        .run = total.run,
        .take = total.take,
        .reuse = total.reuse,
        .from = ctx.from,
        .rules = list.items,
        .undeclared_changed = undeclared,
    }, .{})});
}

pub fn explain(w: *std.Io.Writer, ctx: *Context, mask: []const bool, i: usize) !void {
    const ds = try ctx.decideAll(mask);
    const d = ds[i];
    const r = &ctx.wf.rules[i];
    const name = r.name;
    if (std.mem.eql(u8, ctx.names.word[i], name))
        try w.print("rule {s}: {s} ({s})\n", .{ name, if (d.run) "runs" else "is reused", d.reason })
    else
        try w.print("{s} (rule {s}): {s} ({s})\n", .{ ctx.names.word[i], name, if (d.run) "runs" else "is reused", d.reason });
    const e = ctx.st.data.rules.map.get(name) orelse {
        for (try commands.undeclared(ctx.gpa, ctx.a, ctx.wf, ctx.g, i)) |p| if (p.exists) try w.print("  undeclared: {s}\n", .{p.path});
        return;
    };
    const here = sys.cwd(ctx.a) catch "";
    const attempt = if (here.len > 1 and e.attempt.len > here.len + 1 and std.mem.startsWith(u8, e.attempt, here) and e.attempt[here.len] == '/')
        e.attempt[here.len + 1 ..]
    else
        e.attempt;
    try w.print("  recorded: {s}, attempt {s}\n", .{ e.finished, attempt });
    if (try records.takenFrom(ctx.gpa, ctx.a, e.attempt)) |from| try w.print("  taken from: {s}\n", .{from});
    if (d.key) |k| {
        const parts = [_]struct { []const u8, []const u8, []const u8 }{
            .{ "command", e.command, k.command },
            .{ "environment", e.env, k.env },
            .{ "request", e.request, k.request },
            .{ "writes", e.writes, k.writes },
            .{ "inputs", e.inputs, k.inputs },
            .{ "producers", e.parents, k.parents },
            .{ "engine key", e.engine, k.engine },
        };
        for (parts) |p| try w.print("  {s:<10} {s}\n", .{ p[0], if (std.mem.eql(u8, p[1], p[2])) "same" else "changed" });
        if (!std.mem.eql(u8, e.env, k.env)) if (ctx.st.data.envs.map.get(e.env)) |was| {
            for (try state.envChanges(ctx.a, was, ctx.env_text)) |c| {
                const path = std.mem.eql(u8, c.name, "PATH");
                if (path and !try ctx.env.counts(ctx.st, r)) continue;
                try w.print("    {s}: ", .{c.name});
                try state.describeEnvChange(w, c);
                try w.writeAll("\n");
                if (path) if (try ctx.env.moved(ctx.st, r)) |m| {
                    try w.writeAll("    ");
                    try commands.writeMoved(w, m);
                    try w.writeAll("\n");
                };
            }
        };
        if (!std.mem.eql(u8, e.request, k.request)) try w.print("    was: {s}\n    now: {s}\n", .{ e.request, k.request });
        if (!std.mem.eql(u8, e.engine, k.engine)) try w.print("    was: {s}\n    now: {s}\n", .{ e.engine, k.engine });
    }
    var same_files = e.input_ids.len == r.input_abs.len;
    for (r.input_abs, 0..) |in, n| {
        const now = if (d.key) |k| k.input_ids[n].id else (try ctx.ids.get(in)) orelse {
            try w.print("  input missing: {s}\n", .{in});
            continue;
        };
        const was = for (e.input_ids) |x| {
            if (std.mem.eql(u8, x.path, in)) break x.id;
        } else if (e.input_ids.len == 0) ctx.st.data.files.map.get(in) orelse continue else {
            same_files = false;
            try w.print("  input added: {s}\n", .{in});
            continue;
        };
        if (!std.mem.eql(u8, was, now)) try w.print("  input changed: {s}\n    was {s}\n    now {s}\n", .{ in, was, now });
    }
    for (e.input_ids) |x| {
        const still = for (r.input_abs) |in| {
            if (std.mem.eql(u8, in, x.path)) break true;
        } else false;
        if (still) continue;
        same_files = false;
        try w.print("  input removed: {s}\n", .{x.path});
    }
    if (same_files) for (e.input_ids, r.input_abs) |x, in| if (!std.mem.eql(u8, x.path, in)) {
        try w.writeAll("  inputs in another order\n");
        break;
    };
    for (try commands.sinceRun(&ctx.folders, ctx.a, ctx.wf, ctx.g, i, e.attempt, e.finished)) |p|
        try w.print("  undeclared: {s}{s}\n", .{ p.path, if (p.changed) ", changed since it ran" else "" });
    for (ctx.g.parents[i]) |p| if (ds[p].run) try w.print("  producer runs: {s} ({s})\n", .{ ctx.wf.rules[p].name, ds[p].reason });
}

const Finding = struct { rule: usize, kind: []const u8, path: ?[]const u8 = null };

pub const Checks = struct { content: bool = false, copied: bool = false, json: bool = false };

const OutputChecks = struct {
    found: std.ArrayList(Finding) = .empty,
    checked: usize = 0,
    stored: usize = 0,
    unrecorded: usize = 0,
    removed: usize = 0,
    ok: bool = true,

    fn rule(
        c: *OutputChecks,
        gpa: Allocator,
        a: Allocator,
        st: *state.State,
        ids: *state.Identities,
        r: *const workflow.Rule,
        i: usize,
        content: bool,
    ) !void {
        const sa = st.allocator();
        const e = st.data.rules.map.getPtr(r.name) orelse {
            c.unrecorded += 1;
            return c.found.append(a, .{ .rule = i, .kind = "unrecorded" });
        };
        const outputs = try sa.dupe(state.Output, e.outputs);
        for (outputs) |*o| {
            if (st.data.removed.map.contains(o.path) and !sys.exists(gpa, o.path)) {
                c.removed += 1;
                try c.found.append(a, .{ .rule = i, .kind = "removed", .path = o.path });
                continue;
            }
            c.checked += 1;
            const wrong: ?[]const u8 = switch (try state.checkOutput(gpa, ids, o.*)) {
                .intact => null,
                .refreshed => |now| refreshed: {
                    o.id = try sa.dupe(u8, now);
                    break :refreshed null;
                },
                .missing => "missing",
                .changed => "changed",
            };
            if (wrong orelse (if (content) try c.byContent(gpa, sa, o) else null)) |kind| {
                c.ok = false;
                try c.found.append(a, .{ .rule = i, .kind = kind, .path = o.path });
            }
        }
        e.outputs = outputs;
    }

    fn byContent(c: *OutputChecks, gpa: Allocator, sa: Allocator, o: *state.Output) !?[]const u8 {
        const digest = try sys.sha256File(gpa, o.path);
        if (o.sha256) |recorded| return if (std.mem.eql(u8, recorded, &digest)) null else "content";
        o.sha256 = try sa.dupe(u8, &digest);
        c.stored += 1;
        return null;
    }
};

pub fn verify(
    w: *std.Io.Writer,
    gpa: Allocator,
    st: *state.State,
    ids: *state.Identities,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
    checks: Checks,
) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const copied: CopiesTaken = if (checks.copied) try takeCopies(gpa, a, st, ids, wf, g, mask) else .{};
    var c: OutputChecks = .{};
    for (wf.rules, mask, 0..) |*r, selected, i| if (selected) try c.rule(gpa, a, st, ids, r, i, checks.content);
    if (c.stored > 0 or copied.entered > 0) try st.save(gpa);
    const ok = c.ok and c.unrecorded == 0;
    if (checks.json) {
        const Entry = struct { rule: []const u8, step: []const u8, sample: ?[]const u8, finding: []const u8, path: ?[]const u8 };
        const findings = try a.alloc(Entry, c.found.items.len);
        for (c.found.items, findings) |f, *e| {
            const r = &wf.rules[f.rule];
            e.* = .{
                .rule = r.name,
                .step = r.labels.step,
                .sample = r.labels.sample,
                .finding = f.kind,
                .path = if (f.path) |p| workflow.keyPath(wf.root, p) else null,
            };
        }
        try w.print("{f}\n", .{std.json.fmt(.{
            .v = records.record_version,
            .checked = c.checked,
            .by_content = checks.content,
            .digests_stored = c.stored,
            .copies_taken = copied.files,
            .removed = c.removed,
            .unrecorded = c.unrecorded,
            .ok = ok,
            .findings = findings,
        }, .{})});
        return ok;
    }
    try writeFindings(a, w, wf, mask, c.found.items);
    if (checks.copied) try writeCopiesTaken(w, copied);
    try w.print("{d} {s} checked{s}", .{ c.checked, units.plural(c.checked, "output", "outputs"), if (checks.content) " by content" else "" });
    if (c.stored > 0) try w.print(", {d} digests stored", .{c.stored});
    try w.print(": {s}", .{if (c.ok) "all match" else "differences found"});
    if (c.removed > 0)
        try w.print("; {d} {s} by clean --intermediates", .{ c.removed, units.plural(c.removed, "intermediate removed", "intermediates removed") });
    if (c.unrecorded > 0)
        try w.print("; {d} selected {s} no record to check", .{ c.unrecorded, units.plural(c.unrecorded, "rule has", "rules have") });
    try w.writeAll("\n");
    return ok;
}

fn writeFindings(a: Allocator, w: *std.Io.Writer, wf: *const workflow.Workflow, mask: []const bool, found: []const Finding) !void {
    const n = try naming.Names.init(a, wf.rules);
    const widths = n.widths(mask);
    for (found) |f| {
        var row: std.Io.Writer.Allocating = .init(a);
        try logging.pad(&row.writer, f.kind, 12);
        try logging.pad(&row.writer, n.step[f.rule], widths.step + 2);
        if (widths.sample > 0) try logging.pad(&row.writer, n.sample[f.rule], widths.sample + 2);
        if (f.path) |p| try row.writer.writeAll(workflow.keyPath(wf.root, p));
        if (std.mem.eql(u8, f.kind, "content")) try row.writer.writeAll(" differs from its stored digest");
        try w.print("{s}\n", .{std.mem.trimEnd(u8, row.written(), " ")});
    }
}

fn writeCopiesTaken(w: *std.Io.Writer, t: CopiesTaken) !void {
    if (t.files == 0) try w.writeAll("no single file is a copy of a recorded one") else {
        try units.count(w, t.files, "file is", "files are");
        try w.writeAll(" taken for the recorded ones");
        if (t.compared < t.files) try w.writeAll(", by size and modification time");
        if (t.compared > 0) try w.print(", {d} by content", .{t.compared});
    }
    if (t.folders > 0) {
        try w.writeAll("; ");
        try units.count(w, t.folders, "folder", "folders");
        try w.writeAll(" too, with nothing newer in them than the results");
    }
    if (t.inputs_changed > 0) {
        try w.writeAll("; ");
        try units.count(w, t.inputs_changed, "input is", "inputs are");
        try w.writeAll(" not as recorded, and kanit plan says what runs again");
    }
    try w.writeAll("\n");
}

pub fn loadState(gpa: Allocator, root: []const u8, a: Allocator) !state.State {
    return state.loadRecorded(gpa, a, try records.recordsDir(a, root));
}

pub const Budget = struct {
    threads: u32,
    memory_mib: u64,
    defaults: bool,
};

pub fn printBudget(
    gpa: Allocator,
    a: Allocator,
    w: *std.Io.Writer,
    wf: *const workflow.Workflow,
    runs: []const bool,
    reused: usize,
    b: Budget,
) !usize {
    try w.print("\nbudget: {d} {s}, ", .{ b.threads, units.plural(b.threads, "thread", "threads") });
    try units.size(w, @floatFromInt(b.memory_mib));
    try w.writeAll(if (b.defaults) " (the defaults; give --max-threads and --max-memory as for run)\n" else "\n");
    if (reused > 0) {
        try units.count(w, reused, "reused rule needs", "reused rules need");
        try w.writeAll(" no budget\n");
    }

    var failure: []const u8 = "";
    const shared = schedule.sharedSizes(gpa, a, wf, runs, runs, &failure) catch |err| switch (err) {
        error.Unmeasurable => {
            try w.print("cannot measure {s}: run would refuse the launch\n", .{failure});
            return 1;
        },
        else => return err,
    };
    var unwritten: usize = 0;
    for (wf.shared, shared) |s, z| {
        const size = z orelse continue;
        try w.print("shared {s}: ", .{s.name});
        if (size.written_by) |i| {
            try w.print("measured once rule {s} has written it\n", .{wf.rules[i].name});
            unwritten += 1;
            continue;
        }
        try units.size(w, @floatFromInt(size.reserve_mib));
        try w.print(" held once{s}\n", .{if (s.memory_mib != null) ", with its Podman client" else ""});
    }

    var largest: ?usize = null;
    var largest_need: u64 = 0;
    var refused: usize = 0;
    for (wf.rules, 0..) |r, i| {
        if (!runs[i]) continue;
        const need = schedule.neededMib(&r, shared);
        if (need > largest_need) {
            largest_need = need;
            largest = i;
        }
        if (r.threads <= b.threads and need <= b.memory_mib) continue;
        refused += 1;
        if (refused > 10) continue;
        try w.print("does not fit: {s} needs {d} {s} and ", .{ r.name, r.threads, units.plural(r.threads, "thread", "threads") });
        try units.size(w, @floatFromInt(need));
        try w.writeAll("\n");
    }
    if (refused > 10) try w.print("and {d} more {s} not fit\n", .{ refused - 10, if (refused == 11) "rule that does" else "rules that do" });
    if (largest) |i| {
        try w.print("largest: {s} needs {d} {s} and ", .{
            wf.rules[i].name,
            wf.rules[i].threads,
            units.plural(wf.rules[i].threads, "thread", "threads"),
        });
        try units.size(w, @floatFromInt(largest_need));
        try w.writeAll(if (unwritten > 0) " with the shared inputs measured now\n" else " with its shared inputs\n");
    }
    if (refused > 0) {
        try units.count(w, refused, "rule does", "rules do");
        try w.writeAll(" not fit: run would refuse the launch\n");
    } else try w.writeAll(if (unwritten > 0) "every rule fits, not counting what is yet to be written\n" else "every rule fits\n");
    return refused;
}

// --- Copied folders ---

pub const CopiesTaken = struct { files: usize = 0, folders: usize = 0, entered: usize = 0, compared: usize = 0, inputs_changed: usize = 0 };

const leeway_ns = std.time.ns_per_ms;

const SizeAndTime = struct { size: u64, mtime_ns: i128 };

const Digest = struct { sha256: []const u8, same: ?bool = null };

pub fn takeCopies(
    gpa: Allocator,
    a: Allocator,
    st: *state.State,
    ids: *state.Identities,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
) !CopiesTaken {
    var t: CopiesTaken = .{};
    var digests: std.StringHashMapUnmanaged(Digest) = .empty;
    for (st.data.manifest.map.keys(), st.data.manifest.map.values()) |p, m| try digests.put(a, p, .{ .sha256 = m.sha256 });
    for (st.data.rules.map.values()) |e| for (e.outputs) |o| if (o.sha256) |d| try digests.put(a, o.path, .{ .sha256 = d });
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.outputs) |o|
        try stand(gpa, a, st, ids, &t, &digests, o.path, o.id);
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.input_ids) |in|
        try stand(gpa, a, st, ids, &t, &digests, in.path, in.id);
    try standUndeclared(gpa, a, st, ids, &t, &digests, wf, g, mask, .files);
    ids.forgetAll();
    for (wf.rules, mask) |r, m| if (m) if (st.data.rules.map.get(r.name)) |e| for (e.input_ids) |in| {
        if (!std.mem.startsWith(u8, in.id, "dir:")) continue;
        const now = (ids.get(in.path) catch continue) orelse continue;
        if (eql(u8, now, in.id) or ids.restoredAs(in.path, now) != null or !try untouchedSince(gpa, in.path, endOf(&e) orelse continue)) continue;
        try standFor(st, ids, in.path, now, in.id);
        t.folders += 1;
        t.entered += 1;
    };
    try standUndeclared(gpa, a, st, ids, &t, &digests, wf, g, mask, .folders);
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

pub fn countCopies(a: Allocator, st: *const state.State, ids: *state.Identities, wf: *const workflow.Workflow, mask: []const bool) !usize {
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

pub fn writeCopiesNote(w: *std.Io.Writer, n: usize, other: ?[]const u8) !void {
    try w.print("note: {d} {s}{s}{s} {s}, with the recorded size and modification time; ", .{
        n,
        units.plural(n, "file", "files"),
        if (other != null) " in " else "",
        other orelse "",
        units.plural(n, "looks like a copy of a recorded one", "look like copies of recorded ones"),
    });
    try w.writeAll(
        if (other == null)
            "if this folder was copied, kanit verify --copied lets its results be reused\n"
        else
            "if that folder was copied, --copied lets its results be taken\n",
    );
}

fn standUndeclared(
    gpa: Allocator,
    a: Allocator,
    st: *state.State,
    ids: *state.Identities,
    t: *CopiesTaken,
    digests: *std.StringHashMapUnmanaged(Digest),
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
    which: enum { files, folders },
) !void {
    var folders: commands.Folders = .init(gpa, ids);
    defer folders.deinit();
    for (wf.rules, mask, 0..) |r, m, i| if (m) if (st.data.rules.map.get(r.name)) |e| {
        const ended = endOf(&e) orelse continue;
        for (try commands.undeclaredThen(gpa, a, wf, g, i, e.attempt)) |p| {
            const now = (commands.present(&folders, a, p.path) catch continue) orelse continue;
            if ((sizeAndTime(now) != null) != (which == .files) or ids.restoredAs(p.path, now) != null) continue;
            if (p.was) |was| {
                if (eql(u8, was, now)) continue;
                if (which == .files) {
                    try stand(gpa, a, st, ids, t, digests, p.path, was);
                    continue;
                }
            } else if (!(commands.changedAfter(&folders, p.path, ended) catch continue)) continue;
            if (!try untouchedSince(gpa, p.path, ended)) continue;
            try standFor(st, ids, p.path, now, p.was orelse now);
            t.entered += 1;
        }
    };
}

fn endOf(e: *const state.Entry) ?i128 {
    return (tracker.parseTime(e.finished) orelse return null) + leeway_ns;
}

fn stand(
    gpa: Allocator,
    a: Allocator,
    st: *state.State,
    ids: *state.Identities,
    t: *CopiesTaken,
    digests: *std.StringHashMapUnmanaged(Digest),
    path: []const u8,
    was: []const u8,
) !void {
    const now = (sys.stat(gpa, path) catch return) orelse return;
    const text = try std.fmt.allocPrint(a, "{f}", .{now});
    if (eql(u8, ids.recorded(path, text), was) or ids.restoredAs(path, text) != null or !now.isReg()) return;
    if (digests.getPtr(path)) |d| {
        const kept = sizeAndTime(was) orelse return;
        if (d.same == null) {
            d.same = kept.size == now.size and eql(u8, d.sha256, &try sys.sha256File(gpa, path));
            t.compared += @intFromBool(d.same.?);
        }
        if (!d.same.?) return;
    } else if (!copyOf(text, was)) return;
    try standFor(st, ids, path, text, was);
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

fn standFor(st: *state.State, ids: *state.Identities, path: []const u8, now: []const u8, was: []const u8) !void {
    const sa = st.allocator();
    if (st.data.restored == null) st.data.restored = .{};
    try st.data.restored.?.map.put(sa, try sa.dupe(u8, path), .{ .id = try sa.dupe(u8, now), .was = try sa.dupe(u8, was) });
    ids.forget(path);
}

fn copyOf(now: []const u8, was: []const u8) bool {
    const copy = sizeAndTime(now) orelse return false;
    const kept = sizeAndTime(was) orelse return false;
    if (copy.size != kept.size) return false;
    const second = std.time.ns_per_s;
    return copy.mtime_ns == kept.mtime_ns or (@mod(copy.mtime_ns, second) == 0 and copy.mtime_ns == @divFloor(kept.mtime_ns, second) * second);
}

fn sizeAndTime(id: []const u8) ?SizeAndTime {
    var parts = std.mem.splitScalar(u8, id, ':');
    _ = std.fmt.parseInt(u64, parts.first(), 10) catch return null;
    const size = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    const mtime = std.fmt.parseInt(i128, parts.next() orelse return null, 10) catch return null;
    _ = std.fmt.parseInt(i128, parts.next() orelse return null, 10) catch return null;
    return if (parts.next() == null) .{ .size = size, .mtime_ns = mtime } else null;
}
