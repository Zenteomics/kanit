//! `kanit report --format html`, and the page a running launch keeps up to
//! date: one self-contained page drawn like an engineering sheet. A title
//! block gives the launch at a glance; numbered figures show the pipeline
//! as a schematic of its steps with the state of every rule, where the CPU
//! time went, each sample's run of each step, the steps with their
//! requests, the timeline, the use of the budget and what limited the
//! launch; tables list the failures and every attempt. While the launch
//! runs the page asks the browser to reload it every 15 s. Colors follow the
//! reader's light or dark setting, and the page prints. No scripts and no
//! remote assets.
const std = @import("std");
const sys = @import("sys.zig");
const model = @import("model.zig");
const workflow = @import("workflow.zig");
const report = @import("report.zig");
const units = @import("units.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const duration = units.duration;
const size = units.size;

pub const refresh_seconds: u32 = 15;

fn boundName(w: *std.Io.Writer, b: model.Bound) !void {
    var buf: [256]u8 = undefined;
    var name: std.Io.Writer = .fixed(&buf);
    report.boundName(&name, b) catch {};
    try escape(w, name.buffered());
}

pub fn escape(w: *std.Io.Writer, s: []const u8) !void {
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try w.writeAll(s[start..i]);
        try w.writeAll(rep);
        start = i + 1;
    }
    try w.writeAll(s[start..]);
}

fn tickStep(span: f64, most: f64) f64 {
    const steps = [_]f64{ 0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800, 86400 };
    for (steps) |s| if (span / s <= most) return s;
    return 86400 * @ceil(span / 86400 / most);
}

fn tickLabel(buf: []u8, s: f64, step: f64) []const u8 {
    if (step >= 1 or s == 0) return units.tick(buf, std.math.lossyCast(u64, @round(s)));
    return std.fmt.bufPrint(buf, "{d:.1}s", .{s}) catch "";
}

const light_theme =
    \\color-scheme:light;--paper:#f5f2ea;--sheet:#fcfbf9;--ink:#151515;--ink2:#4a453e;--muted:#5a554c;--hair:#ddd9d6;--pend:#9c8876;
    \\--rule:#151515;--tab:#151515;--tab-ink:#fcfbf9;--g1:rgba(21,21,21,.04);--g2:rgba(21,21,21,.08);--wash:rgba(21,21,21,.05);
    \\--c1:#b66c11;--c2:#67635b;--c3:#005486;--c4:#9770a5;--c5:#7f3c34;--c6:#4a8b62;--c7:#a45b79;--c8:#788347;--c0:#bdb1a7;
    \\--q1:#e8e2d9;--q2:#dac6ae;--q3:#d1aa7d;--q4:#bf6d04;--q5:#9b5b23;--q6:#764a2c;--q7:#332a27;--t4:#151515;--t5:#fff;
    \\--done:#151515;--run:#925300;--fail:#740058;--fail-ink:#fff;--cancel:#8a8372
;

const dark_theme =
    \\color-scheme:dark;--paper:#151515;--sheet:#1c1b19;--ink:#f4eed7;--ink2:#b8b09b;--muted:#a39b88;--hair:#363432;--pend:#8a8372;
    \\--rule:#8a8372;--tab:#60584e;--tab-ink:#f4eed7;--g1:rgba(244,238,215,.03);--g2:rgba(244,238,215,.06);--wash:rgba(244,238,215,.045);
    \\--c1:#f7a41d;--c2:#aeaba2;--c3:#738ac5;--c4:#73cbfa;--c5:#aeca8d;--c6:#c3776d;--c7:#199b97;--c8:#db9bc9;--c0:#938470;
    \\--q1:#372f2a;--q2:#544235;--q3:#74553c;--q4:#b5803b;--q5:#d49733;--q6:#f2b121;--q7:#ffefd1;--t4:#151515;--t5:#151515;
    \\--done:#f4eed7;--run:#f7a41d;--fail:#ee3e76;--fail-ink:#151515;--cancel:#60584e
;

const icon_uri = "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 160 160'><rect x='3' y='3' width='154' height='154' rx='27' fill='%23151515' stroke='%23f7a41d' stroke-width='3'/><path d='M40 50H80M40 90H80M40 50L80 90M80 50H100L120 70M80 90H100L120 70' fill='none' stroke='%238a8372' stroke-width='3' stroke-linejoin='round'/><g fill='%23f4eed7'><circle cx='40' cy='50' r='9'/><circle cx='40' cy='90' r='9'/><path d='M46.75 127.3H74.65L66.7 136.8H46.75A4.75 4.75 0 0 1 46.75 127.3Z'/><path d='M93.6 127.3H113.25A4.75 4.75 0 0 1 113.25 136.8H85.65Z'/></g><g fill='%23f7a41d'><circle cx='80' cy='50' r='9'/><circle cx='80' cy='90' r='9'/></g><circle cx='120' cy='70' r='8' fill='%23151515' stroke='%23f4eed7' stroke-width='3'/><g fill='%23f7a41d' transform='translate(72.5 125.1) scale(0.1)'><polygon points='56,22 62,36 37,44'/><polygon points='56,22 111,22 111,44 37,44 56,32'/><polygon points='116,95 97,117 90,104'/><polygon points='116,95 100,104 97,117 42,117 42,95'/><polygon points='150,0 52,117 3,140 101,22'/></g></svg>";

const repo_url = "https://github.com/zenteomics/kanit";
const links = [_][2][]const u8{
    .{ repo_url, "kanit on GitHub" },
    .{ repo_url ++ "/wiki/Home", "User guide" },
    .{ repo_url ++ "/wiki/Reports#the-html-report", "About this page" },
    .{ "https://zenteomics.com", "Zenteomics" },
};

const themes = [_][]const u8{ "auto", "light", "dark" };

const style = ".page{" ++ light_theme ++ "}\n" ++
    "@media (prefers-color-scheme:dark){#theme-auto:checked~.page{" ++ dark_theme ++ "}}\n" ++
    "#theme-dark:checked~.page{" ++ dark_theme ++ "}\n" ++
    "@media print{.page,#theme-auto:checked~.page,#theme-dark:checked~.page{" ++ light_theme ++ "}}\n" ++
    @embedFile("templates/report.css");

const Points = struct {
    const Point = struct { x: f64, y: f64 };
    w: *std.Io.Writer,
    first: ?Point = null,
    last: ?Point = null,

    fn add(self: *Points, x: f64, y: f64) !void {
        const p: Point = .{ .x = x, .y = y };
        if (self.first) |a| {
            if (self.last) |b| {
                const horizontal = a.y == b.y and b.y == p.y and b.x >= @min(a.x, p.x) and b.x <= @max(a.x, p.x);
                const vertical = a.x == b.x and b.x == p.x and b.y >= @min(a.y, p.y) and b.y <= @max(a.y, p.y);
                if (!horizontal and !vertical) {
                    try self.w.print("{d:.1},{d:.1} ", .{ a.x, a.y });
                    self.first = b;
                }
            }
            self.last = p;
        } else self.first = p;
    }

    fn finish(self: *Points) !void {
        if (self.first) |p| try self.w.print("{d:.1},{d:.1}", .{ p.x, p.y });
        if (self.last) |p| try self.w.print(" {d:.1},{d:.1}", .{ p.x, p.y });
    }
};

pub fn write(gpa: Allocator, a: Allocator, w: *std.Io.Writer, launch_dir: []const u8, unread: ?*std.ArrayList([]const u8)) !void {
    return writeWith(gpa, a, w, launch_dir, unread, null);
}

fn writeWith(gpa: Allocator, a: Allocator, w: *std.Io.Writer, launch_dir: []const u8, unread: ?*std.ArrayList([]const u8), given: ?model.Snapshot) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var l = try model.loadWith(gpa, scratch.allocator(), launch_dir, given);
    defer l.deinit();
    if (unread) |u| for (l.unreadable.items) |path| {
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        try u.append(a, owned);
    };
    try writeLaunch(gpa, w, &l);
}

pub fn writeFile(gpa: Allocator, a: Allocator, path: []const u8, launch_dir: []const u8, unread: ?*std.ArrayList([]const u8)) !void {
    return writeFileWith(gpa, a, path, launch_dir, unread, null);
}

pub fn writeFileWith(gpa: Allocator, a: Allocator, path: []const u8, launch_dir: []const u8, unread: ?*std.ArrayList([]const u8), given: ?model.Snapshot) !void {
    const tmp = try std.fmt.allocPrint(gpa, "{s}.tmp", .{path});
    defer gpa.free(tmp);
    const fd = try sys.openWrite(gpa, tmp, .truncate);
    defer sys.close(fd);
    errdefer sys.unlink(gpa, tmp) catch {};
    var io: std.Io.Threaded = .init_single_threaded;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    var buffer: [16 * 1024]u8 = undefined;
    var out = file.writerStreaming(io.io(), &buffer);
    writeWith(gpa, a, &out.interface, launch_dir, unread, given) catch |err| return writeError(out.err, err);
    out.interface.flush() catch |err| return writeError(out.err, err);
    try sys.rename(gpa, tmp, path);
}

fn writeError(cause: ?std.Io.File.Writer.Error, err: anyerror) anyerror {
    return if (cause) |e| switch (e) {
        error.NoSpaceLeft => error.NoSpace,
        else => e,
    } else err;
}

pub fn writeLaunch(a: Allocator, w: *std.Io.Writer, l: *const model.Launch) !void {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const p: Page = .{ .a = temp, .w = w, .l = l, .groups = try groups(temp, l) };

    try w.writeAll("<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n");
    if (!l.finished) try w.print("<meta http-equiv=\"refresh\" content=\"{d}\">\n", .{refresh_seconds});
    try w.writeAll("<title>");
    try escape(w, l.name);
    try w.writeAll(" - kanit launch ");
    try escape(w, l.id);
    try w.print("</title>\n<link rel=\"icon\" href=\"{s}\">\n<style>\n{s}</style></head><body>\n", .{ icon_uri, style });
    for (themes) |t| try w.print("<input class=\"pick\" type=\"radio\" name=\"theme\" id=\"theme-{s}\" aria-label=\"{s} theme\"{s}>", .{ t, t, if (std.mem.eql(u8, t, "auto")) " checked" else "" });
    try w.writeAll("\n<div class=\"page\"><main>\n");

    try p.corner();
    try p.titleBlock();
    try p.nav();
    try p.pipeline();
    try p.time();
    try p.matrix();
    try p.stepsTable();
    try p.timeline();
    try p.budget();
    try p.limits();
    try p.failures();
    try p.attemptsTable();

    try w.writeAll("<footer>Drawn by ");
    try escape(w, if (l.engine.len > 0) l.engine else "kanit");
    try w.writeAll(" from <span class=\"mono\">");
    try escape(w, std.fs.path.basename(std.fs.path.dirname(std.fs.path.dirname(l.dir) orelse "") orelse ".kanit"));
    try w.writeAll("/launches/");
    try escape(w, l.id);
    try w.writeAll("</span>");
    if (!l.finished) try w.print(" &middot; this page reloads every {d} s while the launch runs", .{refresh_seconds});
    try w.writeAll(" &middot; no scripts, nothing loaded from elsewhere<br>");
    for (links, 0..) |k, i| try w.print("{s}<a href=\"{s}\">{s}</a>", .{ if (i == 0) "" else " &middot; ", k[0], k[1] });
    try w.writeAll("</footer>\n</main></div></body></html>\n");
}

const Groups = struct {
    names: []const []const u8,
    of_step: []const usize,

    fn slot(self: Groups, i: usize) usize {
        if (self.names.len <= 8) return i + 1;
        return if (i < 7) i + 1 else 0;
    }
};

fn groupName(l: *const model.Launch, step: usize) []const u8 {
    const s = l.steps[step];
    return if (l.by_category) s.category orelse "uncategorized" else s.name;
}

fn groups(a: Allocator, l: *const model.Launch) !Groups {
    var names: std.ArrayList([]const u8) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    const of_step = try a.alloc(usize, l.steps.len);
    for (of_step, 0..) |*o, i| {
        const gop = try index.getOrPut(a, groupName(l, i));
        if (!gop.found_existing) {
            gop.value_ptr.* = names.items.len;
            try names.append(a, gop.key_ptr.*);
        }
        o.* = gop.value_ptr.*;
    }
    return .{ .names = names.items, .of_step = of_step };
}

const Page = struct {
    a: Allocator,
    w: *std.Io.Writer,
    l: *const model.Launch,
    groups: Groups,

    fn slotOfStep(self: Page, step: usize) usize {
        return self.groups.slot(self.groups.of_step[step]);
    }

    fn slotOfRule(self: Page, name: []const u8) usize {
        return self.slotOfStep(self.stepOfRule(name) orelse return 0);
    }

    fn stepOfRule(self: Page, name: []const u8) ?usize {
        return if (self.l.ruleOf(name)) |r| r.step else null;
    }

    fn short(self: Page, text: []const u8, max: usize) []const u8 {
        const buf = self.a.alloc(u8, text.len + 3) catch return text;
        return units.middle(buf, text, max);
    }

    fn groupLabel(self: Page) []const u8 {
        return if (self.l.by_category) "category" else "step";
    }

    fn figure(self: Page, id: []const u8, no: []const u8, title: []const u8, note: []const u8) !void {
        try self.w.print("<section class=\"fig\" id=\"{s}\"><div class=\"fig-h\"><span class=\"no\">{s}</span><h2>{s}</h2>", .{ id, no, title });
        if (note.len > 0) try self.w.print("<span class=\"note\">{s}</span>", .{note});
        try self.w.writeAll("</div><div class=\"fig-b\">\n");
    }

    fn endFigure(self: Page) !void {
        try self.w.writeAll("</div></section>\n");
    }

    // --- Title block ---

    fn whyNotCompleted(self: Page) !void {
        const w = self.w;
        const l = self.l;
        if (!l.finished or eql(u8, l.status, "completed")) return;
        if (l.@"error") |e| {
            try w.writeAll("<div class=\"sub why\">");
            try escape(w, e);
            return w.writeAll("</div>");
        }
        var first: ?model.Attempt = null;
        var more: usize = 0;
        for (l.rows) |r| {
            if (r.completed() or eql(u8, r.status, "cancelled")) continue;
            if (first == null) first = r else more += 1;
        }
        const f = first orelse return;
        try w.writeAll("<div class=\"sub why\"><span class=\"mono\">");
        try escape(w, f.rule);
        try w.writeAll("</span>: ");
        try escape(w, if (f.reason.len > 0) f.reason else f.status);
        if (more > 0) try w.print("; {d} more {s}", .{ more, if (more == 1) "failure" else "failures" });
        try w.writeAll("</div>");
    }

    fn titleBlock(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try w.writeAll("<header class=\"title\"><div class=\"row r1\"><div class=\"cell\"><span class=\"k\">launch report</span><h1>");
        try escape(w, l.name);
        try w.writeAll("</h1></div>\n<div class=\"cell\"><span class=\"k\">status</span>");
        const tone: []const u8 = if (!l.finished) "s-run live" else if (eql(u8, l.status, "completed")) "s-ok" else if (eql(u8, l.status, "interrupted") or eql(u8, l.status, "stopped")) "s-cancel" else "s-fail";
        try w.print("<span class=\"stamp {s}\">", .{tone});
        try escape(w, if (l.finished) l.status else "running");
        try w.writeAll("</span>");
        try self.whyNotCompleted();
        try w.writeAll("</div>\n<div class=\"cell\"><span class=\"k\">launch</span><span class=\"mono\">");
        try escape(w, l.id);
        try w.writeAll("</span></div>\n<div class=\"cell\"><span class=\"k\">started</span>");
        if (l.started_text.len >= 19) {
            try escape(w, l.started_text[0..10]);
            try w.writeAll(" ");
            try escape(w, l.started_text[11..19]);
            try w.writeAll(" UTC");
        } else try w.writeAll("-");
        try w.writeAll("</div>\n<div class=\"cell\"><span class=\"k\">engine</span>");
        try escape(w, if (l.engine.len > 0) l.engine else "kanit");
        try w.writeAll("</div></div>\n<div class=\"row r2\">");

        try w.writeAll("<div class=\"cell\"><span class=\"k\">elapsed</span><div class=\"big\">");
        try duration(w, l.elapsed_s);
        try w.writeAll("</div><div class=\"sub\">");
        if (l.binding) |bi| {
            if (l.overBound()) |over| {
                try w.writeAll("limited by ");
                try boundName(w, l.bounds[bi]);
                try w.print(", {d:.0}% over that bound", .{over});
            } else try w.writeAll("too short to say what limited it");
        } else try w.writeAll(if (l.finished) "nothing ran in this launch" else "starting");
        try w.writeAll("</div></div>\n");

        const c = l.counts;
        try w.print("<div class=\"cell\"><span class=\"k\">rules done</span><div class=\"big\">{d} of {d}</div><div class=\"sub\">", .{ c.completed + c.reused, l.selected });
        try w.print("{d} ran, {d} reused", .{ c.completed, c.reused });
        if (c.running > 0) try w.print("; {d} running", .{c.running});
        if (c.waiting + c.pending > 0) try w.print("; {d} to go", .{c.waiting + c.pending});
        if (c.failed > 0) try w.print("; {d} failed", .{c.failed});
        if (c.blocked > 0) try w.print("; {d} blocked", .{c.blocked});
        if (c.cancelled + c.not_run > 0) try w.print("; {d} not run", .{c.cancelled + c.not_run});
        if (eql(u8, l.status, "refused")) try w.writeAll("; the launch was refused, so none ran");
        try w.writeAll("</div></div>\n");

        try w.writeAll("<div class=\"cell\"><span class=\"k\">pipeline</span><div class=\"big\">");
        if (l.samples.len > 0) {
            try w.print("{d} &times; {d}</div><div class=\"sub\">samples by steps", .{ l.samples.len, l.steps.len });
        } else {
            try units.count(w, l.steps.len, "step", "steps");
            try w.writeAll("</div><div class=\"sub\">no samples declared");
        }
        if (l.by_category) try w.print(", {d} {s}", .{ self.groups.names.len, if (self.groups.names.len == 1) "category" else "categories" });
        try w.writeAll("</div></div>\n");

        var cores: f64 = 0;
        var cores_n: f64 = 0;
        var mem: f64 = 0;
        for (l.usage()) |s| {
            if (s.cpu_cores) |x| {
                cores += x;
                cores_n += 1;
            }
            if (s.memory_current) |m| mem = @max(mem, @as(f64, @floatFromInt(m)) / 1048576.0);
        }
        try w.writeAll("<div class=\"cell\"><span class=\"k\">CPU</span><div class=\"big\">");
        if (cores_n > 0) {
            try w.print("{d:.1}</div><div class=\"sub\">cores in use on average while rules ran, of {d:.0} threads", .{ cores / cores_n, l.max_threads });
        } else try w.print("{d:.0}</div><div class=\"sub\">threads in the budget; no run samples", .{l.max_threads});
        try w.writeAll("</div></div>\n<div class=\"cell\"><span class=\"k\">memory</span><div class=\"big\">");
        if (mem > 0) {
            try size(w, mem);
            try w.writeAll("</div><div class=\"sub\">peak in use; budget ");
        } else try w.writeAll("-</div><div class=\"sub\">no run samples; budget ");
        try size(w, l.max_memory_mib);
        try w.writeAll("</div></div>\n<div class=\"cell\"><span class=\"k\">kanit itself</span><div class=\"big\">");
        if (l.engine_cpu_s) |cpu| {
            try w.print("{d:.2} s</div><div class=\"sub\">CPU time of the engine", .{cpu});
            if (l.engine_rss_mib) |rss| {
                try w.writeAll(", ");
                try size(w, rss);
                try w.writeAll(" peak");
            }
        } else try w.writeAll("-</div><div class=\"sub\">measured when the launch ends");
        try w.writeAll("</div></div></div></header>\n");
        if (l.@"error") |e| {
            try w.writeAll("<div class=\"error\">");
            try escape(w, e);
            try w.writeAll("</div>\n");
        }
    }

    fn nav(self: Page) !void {
        const w = self.w;
        try w.writeAll("<nav><a href=\"#pipeline\"><b>1</b>Pipeline</a><a href=\"#time\"><b>2</b>CPU time</a>");
        if (self.l.samples.len > 0) try w.writeAll("<a href=\"#samples\"><b>3</b>Samples by step</a>");
        try w.writeAll("<a href=\"#steps\"><b>T1</b>Steps</a><a href=\"#timeline\"><b>4</b>Timeline</a><a href=\"#budget\"><b>5</b>Budget</a><a href=\"#limits\"><b>6</b>What limited it</a>");
        try w.print("<a href=\"#failures\"><b>T2</b>Failures ({d})</a><a href=\"#attempts\"><b>T3</b>Attempts ({d})</a></nav>\n", .{ failedCount(self.l), self.l.rows.len });
    }

    fn corner(self: Page) !void {
        const w = self.w;
        const engine = if (self.l.engine.len > 0) self.l.engine else "kanit";
        const cut = std.mem.indexOfScalar(u8, engine, ' ') orelse engine.len;
        try w.print("<div class=\"corner\"><a class=\"brand\" href=\"{s}\" title=\"kanit on GitHub\"><img src=\"{s}\" alt=\"\" width=\"26\" height=\"26\"><b>", .{ repo_url, icon_uri });
        try escape(w, engine[0..cut]);
        try w.writeAll("</b><span class=\"mono\">");
        try escape(w, std.mem.trim(u8, engine[cut..], " "));
        try w.writeAll("</span></a><span class=\"theme\"><span class=\"k\">theme</span>");
        for (themes) |t| try w.print("<label for=\"theme-{s}\">{s}</label>", .{ t, t });
        try w.writeAll("</span></div>\n");
    }

    // --- FIG. 1: the pipeline ---

    const column_gap: f64 = 40;
    const row_gap: f64 = 18;
    const step_height: f64 = 66;
    const shared_height: f64 = 44;
    const margin: f64 = 6;

    const StepLayout = struct {
        x: []f64,
        y: []f64,
        column: []usize,
        step_width: f64,
        shared_width: f64,
        shared_top: f64,
        bottom: f64,
        width: f64,
        height: f64,
    };

    fn pipeline(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try self.figure("pipeline", "FIG. 1", "Pipeline", "each box a step, in graph order; each cell a rule");
        if (l.steps.len == 0) {
            if (l.snapshot_problem) |why| {
                try w.writeAll("<p class=\"muted\">The workflow snapshot cannot be read: ");
                try escape(w, why);
                try w.writeAll("</p>");
            } else try w.writeAll("<p class=\"muted\">No rule was selected.</p>");
            return self.endFigure();
        }
        const boxes = try self.sharedBoxes();
        const at = try self.layOutSteps(boxes);
        if (boxes.len > 0) try w.writeAll("<p class=\"layers\"><input type=\"checkbox\" id=\"layer-shared\" checked><label for=\"layer-shared\">shared inputs: each held once, the steps using it, the step writing it</label></p>\n");
        try w.writeAll("<div class=\"wide\">");
        try w.print("<div class=\"drawing\" style=\"aspect-ratio:{d:.0}/{d:.0};min-width:{d:.0}px\">", .{ at.width, at.height, @min(at.width, 900) });
        try w.print("<svg viewBox=\"0 0 {d:.0} {d:.0}\" style=\"min-width:{d:.0}px\" role=\"img\" aria-label=\"The pipeline: {d} {s}\">\n", .{ at.width, at.height, @min(at.width, 900), l.steps.len, units.plural(l.steps.len, "step", "steps") });
        try w.writeAll("<defs><pattern id=\"hatch\" width=\"4\" height=\"4\" patternUnits=\"userSpaceOnUse\" patternTransform=\"rotate(45)\"><line class=\"hatch\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"4\"/></pattern>");
        try w.writeAll("<marker id=\"arrow\" viewBox=\"0 0 6 6\" refX=\"6\" refY=\"3\" markerWidth=\"6\" markerHeight=\"6\" orient=\"auto\"><path class=\"arrow\" d=\"M0,0 L6,3 L0,6 z\"/></marker></defs>\n");
        try self.stepWires(at);
        for (l.steps, at.x, at.y, 0..) |s, x, y, i| try self.stepBox(s, i, x, y, at.step_width, step_height);
        if (boxes.len > 0) try self.sharedLayer(boxes, at);
        try w.writeAll("</svg></div></div>\n");
        try w.writeAll("<ul class=\"legend\"><li><i class=\"st-completed\"></i>done in this launch</li><li><i class=\"st-reused\"></i>reused from an earlier launch</li>");
        try w.writeAll("<li><i class=\"st-running\"></i>running</li><li><i class=\"st-waiting\"></i>ready, waiting for resources</li><li><i class=\"st-pending\"></i>not ready, or not run</li>");
        try w.writeAll("<li><i class=\"st-failed\"></i>failed</li><li><i class=\"st-blocked\"></i>blocked by a failure</li><li><i class=\"st-cancelled\"></i>cancelled</li>");
        if (boxes.len > 0) try w.writeAll("<li class=\"res\"><i class=\"key-shared\"></i>uses a shared input</li><li class=\"res\"><i class=\"key-loads\"></i>writes a shared input</li>");
        try w.print("<li>left edge: the {s}, as in every figure</li></ul>\n", .{self.groupLabel()});
        const lost = l.reused_unrecorded;
        if (lost > 0) try w.print("<p class=\"lead\" style=\"margin-top:10px\">{d} reused {s} no run left in the records: the launch that made {s} outputs was cleaned up.</p>\n", .{ lost, units.plural(lost, "rule has", "rules have"), units.plural(lost, "its", "their") });
        try self.endFigure();
    }

    fn stepColumns(self: Page) ![]const std.ArrayList(usize) {
        const steps = self.l.steps;
        var columns: std.ArrayList(std.ArrayList(usize)) = .empty;
        for (steps, 0..) |s, i| {
            while (columns.items.len <= s.depth) try columns.append(self.a, .empty);
            try columns.items[s.depth].append(self.a, i);
        }
        const row = try self.a.alloc(f64, steps.len);
        for (columns.items) |*column| {
            for (column.items) |i| {
                const parents = steps[i].parents.items;
                var sum: f64 = 0;
                for (parents) |p| sum += row[p];
                row[i] = if (parents.len > 0) sum / @as(f64, @floatFromInt(parents.len)) else @as(f64, @floatFromInt(i)) * 1e-3;
            }
            std.mem.sort(usize, column.items, row, struct {
                fn lt(r: []f64, x: usize, y: usize) bool {
                    if (r[x] != r[y]) return r[x] < r[y];
                    return x < y;
                }
            }.lt);
            for (column.items, 0..) |i, k| row[i] = @floatFromInt(k);
        }
        return columns.items;
    }

    fn layOutSteps(self: Page, boxes: []SharedBox) !StepLayout {
        const steps = self.l.steps;
        const columns = try self.stepColumns();
        var most_rows: usize = 1;
        for (columns) |column| most_rows = @max(most_rows, column.items.len);
        var widest: f64 = 0;
        for (steps) |s| {
            const count_chars: f64 = @floatFromInt(std.fmt.count("{d}/{d}", .{ s.selected(), s.selected() }));
            widest = @max(widest, 12 + @as(f64, @floatFromInt(s.name.len)) * 7.2 + 10 + count_chars * 6.8 + 8 + 4);
        }
        const n: f64 = @floatFromInt(columns.len);
        const room = (1170 - column_gap * (n - 1)) / n;
        const step_width: f64 = @min(@max(@max(160, @min(230, room)), widest), 280);
        const left: f64 = margin + @as(f64, if (boxes.len > 0) 22 else 0);
        const bottom = margin + @as(f64, @floatFromInt(most_rows)) * (step_height + row_gap) - row_gap;
        var at: StepLayout = .{
            .x = try self.a.alloc(f64, steps.len),
            .y = try self.a.alloc(f64, steps.len),
            .column = try self.a.alloc(usize, steps.len),
            .step_width = step_width,
            .shared_width = @min(step_width, 220),
            .shared_top = bottom + 46 + @as(f64, @floatFromInt(boxes.len)) * 5,
            .bottom = bottom,
            .width = left + n * step_width + (n - 1) * column_gap + margin,
            .height = bottom + margin,
        };
        for (columns, 0..) |column, c| for (column.items, 0..) |i, k| {
            at.x[i] = left + @as(f64, @floatFromInt(c)) * (step_width + column_gap);
            at.y[i] = margin + @as(f64, @floatFromInt(k)) * (step_height + row_gap);
            at.column[i] = c;
        };
        if (boxes.len == 0) return at;
        var next_x: f64 = margin;
        for (boxes) |*b| {
            var x = at.x[b.users[0]];
            for (b.users) |i| x = @min(x, at.x[i]);
            b.x = @max(x, next_x);
            next_x = b.x + at.shared_width + 16;
            at.width = @max(at.width, b.x + at.shared_width + margin);
        }
        at.height = at.shared_top + shared_height + margin;
        return at;
    }

    fn stepWires(self: Page, at: StepLayout) !void {
        const w = self.w;
        for (self.l.steps, 0..) |s, i| for (s.parents.items) |p| {
            const x1 = at.x[p] + at.step_width;
            const y1 = at.y[p] + step_height / 2;
            const x2 = at.x[i];
            const y2 = at.y[i] + step_height / 2;
            if (at.column[i] == at.column[p] + 1) {
                try w.print("<path class=\"wire\" marker-end=\"url(#arrow)\" d=\"M{d:.1},{d:.1} H{d:.1} V{d:.1} H{d:.1}\"/>", .{ x1, y1, x2 - column_gap / 2, y2, x2 - 1 });
            } else if (at.column[i] > at.column[p]) {
                const channel = if (at.y[i] > margin + 1) at.y[i] - row_gap / 2 else at.y[i] + step_height + row_gap / 2;
                try w.print("<path class=\"wire\" marker-end=\"url(#arrow)\" d=\"M{d:.1},{d:.1} H{d:.1} V{d:.1} H{d:.1} V{d:.1} H{d:.1}\"/>", .{ x1, y1, x1 + column_gap / 2, channel, x2 - column_gap / 2, y2, x2 - 1 });
            } else try w.print("<path class=\"wire\" marker-end=\"url(#arrow)\" d=\"M{d:.1},{d:.1} L{d:.1},{d:.1}\"/>", .{ x1, y1, x2 - 1, y2 });
        };
        try w.writeAll("\n");
    }

    const SharedBox = struct {
        name: []const u8,
        service: bool,
        mib: ?u64,
        users: []const usize,
        loaders: []const usize,
        x: f64 = 0,
    };

    fn sharedBoxes(self: Page) ![]SharedBox {
        const l = self.l;
        const wf = l.wf orelse return &.{};
        var out: std.ArrayList(SharedBox) = .empty;
        for (wf.shared, 0..) |s, shi| {
            var users: std.ArrayList(usize) = .empty;
            var loaders: std.ArrayList(usize) = .empty;
            for (wf.rules, 0..) |r, i| {
                if (i >= l.rules.len or !l.rules[i].selected) continue;
                const si = l.rules[i].step;
                for (r.shared) |n| if (eql(u8, n, s.name) and std.mem.indexOfScalar(usize, users.items, si) == null) try users.append(self.a, si);
                if (wf.writesShared(i, shi) and std.mem.indexOfScalar(usize, loaders.items, si) == null) try loaders.append(self.a, si);
            }
            if (users.items.len == 0) continue;
            try out.append(self.a, .{ .name = s.name, .service = s.isService(), .mib = s.memory_mib, .users = users.items, .loaders = loaders.items });
        }
        return out.items;
    }

    fn sharedLayer(self: Page, boxes: []const SharedBox, at: StepLayout) !void {
        const w = self.w;
        const l = self.l;
        const top = at.shared_top;
        const width = at.shared_width;
        try w.writeAll("<g class=\"res\">");
        for (boxes, 0..) |b, ri| {
            const off: f64 = @floatFromInt(ri);
            for (b.users, 0..) |si, k| {
                const kf: f64 = @floatFromInt(k);
                const n: f64 = @floatFromInt(b.users.len);
                const sx = b.x + width / 2 + (kf - (n - 1) / 2) * @min(8, (width - 24) / @max(n, 1));
                const chan = at.bottom + 10 + off * 5;
                const gx = at.x[si] - column_gap / 2 + 7 + off * 3;
                try w.print("<path class=\"wire wire-shared\" marker-end=\"url(#arrow)\" d=\"M{d:.1},{d:.1} V{d:.1} H{d:.1} V{d:.1} H{d:.1}\"/>", .{ sx, top, chan, gx, at.y[si] + step_height * 0.72, at.x[si] - 1 });
            }
            for (b.loaders) |pi| {
                const chan = at.bottom + 26 + off * 5;
                const gx = at.x[pi] + at.step_width + column_gap / 2 - 9 - off * 3;
                try w.print("<path class=\"wire wire-loads\" marker-end=\"url(#arrow)\" d=\"M{d:.1},{d:.1} H{d:.1} V{d:.1} H{d:.1} V{d:.1}\"/>", .{ at.x[pi] + at.step_width, at.y[pi] + step_height * 0.88, gx, chan, b.x + width - 14, top - 1 });
            }
        }
        for (boxes) |b| {
            var users: usize = 0;
            var held_mib: ?f64 = if (b.mib) |m| @floatFromInt(m) else null;
            for (l.shared()) |v| if (eql(u8, v.name, b.name)) {
                users = v.users.items.len;
                if (!b.service and v.declared_mib > 0) held_mib = v.declared_mib;
            };
            try w.writeAll("<g><title>");
            try escape(w, b.name);
            try w.print(": a {s}, held once; used by {d} {s} of this launch", .{ if (b.service) "service" else "mapped file input", users, if (users == 1) "rule" else "rules" });
            try w.writeAll("</title>");
            try w.print("<rect class=\"box res-box\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"6\"/>", .{ b.x, top, width, shared_height });
            try w.print("<text class=\"t-name\" x=\"{d:.1}\" y=\"{d:.1}\">", .{ b.x + 10, top + 17 });
            try escape(w, b.name);
            try w.print("</text><text class=\"t-sub\" x=\"{d:.1}\" y=\"{d:.1}\">{s}", .{ b.x + 10, top + 34, if (b.service) "service" else "mapped" });
            var buf: [32]u8 = undefined;
            if (held_mib) |m| {
                var fw: std.Io.Writer = .fixed(&buf);
                try size(&fw, m);
                try w.print(" &middot; {s} once", .{fw.buffered()});
            }
            if (users > 0) try w.print(" &middot; {d} {s}", .{ users, if (users == 1) "user" else "users" });
            try w.writeAll("</text></g>");
        }
        try w.writeAll("</g>\n");
    }
    fn stepBox(self: Page, s: model.Step, si: usize, x: f64, y: f64, bw: f64, bh: f64) !void {
        const w = self.w;
        const l = self.l;
        const active = s.count(.running) + s.count(.stopping) > 0;
        const bad = s.count(.failed) + s.count(.blocked) > 0;
        const done = s.count(.completed) + s.count(.reused);
        try w.writeAll("<g><title>");
        try escape(w, s.name);
        try w.print(": {d} of {d} done", .{ done, s.selected() });
        if (s.count(.reused) > 0) try w.print(" ({d} reused)", .{s.count(.reused)});
        if (s.count(.running) > 0) try w.print(", {d} running", .{s.count(.running)});
        if (s.count(.waiting) > 0) try w.print(", {d} waiting", .{s.count(.waiting)});
        if (s.count(.failed) > 0) try w.print(", {d} failed", .{s.count(.failed)});
        if (s.count(.blocked) > 0) try w.print(", {d} blocked", .{s.count(.blocked)});
        if (s.runs > 0) {
            try w.writeAll("; median ");
            try duration(w, s.median_s);
        }
        if (s.tool) |t| {
            try w.writeAll("; ");
            try escape(w, t);
        }
        try w.writeAll("</title>");
        try w.print("<rect class=\"box{s}\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"/>", .{ if (bad) " bad" else if (active) " active" else "", x, y, bw, bh });
        try w.print("<rect class=\"g{d}\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"4\" height=\"{d:.1}\"/>", .{ self.slotOfStep(si), x + 0.6, y + 0.6, bh - 1.2 });
        var count_buf: [24]u8 = undefined;
        const count_text = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ done, s.selected() }) catch "";
        const chars: usize = @intFromFloat(@max((bw - 12 - 8 - 10 - @as(f64, @floatFromInt(count_text.len)) * 6.8) / 7.2, 6));
        try w.print("<text class=\"t-name\" x=\"{d:.1}\" y=\"{d:.1}\">", .{ x + 12, y + 18 });
        try escape(w, self.short(s.name, chars));
        try w.print("</text><text class=\"t-count\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"end\">{d}/{d}</text>", .{ x + bw - 8, y + 18, done, s.selected() });
        try w.print("<text class=\"t-sub\" x=\"{d:.1}\" y=\"{d:.1}\">", .{ x + 12, y + 34 });
        if (s.tool) |t| try escape(w, self.short(t, 18));
        if (s.runs > 0) {
            if (s.tool != null) try w.writeAll(" &#183; ");
            try duration(w, s.median_s);
        }
        try w.writeAll("</text>");
        const left = x + 12;
        const right = x + bw - 8;
        const cy = y + 44;
        const ch: f64 = 14;
        const n = s.rules.items.len;
        const cell_gap: f64 = 2;
        const cw = (right - left - cell_gap * @as(f64, @floatFromInt(n -| 1))) / @as(f64, @floatFromInt(@max(n, 1)));
        if (cw >= 5) {
            for (s.rules.items, 0..) |ri, k| {
                const r = l.rules[ri];
                try w.print("<rect class=\"st-{s}\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"><title>", .{ @tagName(r.state), left + @as(f64, @floatFromInt(k)) * (cw + cell_gap), cy, cw, ch });
                try escape(w, r.name);
                try w.print(": {s}", .{stateText(r.state)});
                if (r.run) |run| {
                    try w.writeAll(", ");
                    try duration(w, run.wall_s);
                }
                try w.writeAll("</title></rect>");
            }
        } else {
            var at = left;
            const order = [_]model.State{ .completed, .reused, .running, .stopping, .waiting, .failed, .blocked, .cancelled, .pending, .not_run };
            for (order) |st| {
                const k = s.count(st);
                if (k == 0) continue;
                const len = (right - left) * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                try w.print("<rect class=\"st-{s}\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"><title>{d} {s}</title></rect>", .{ @tagName(st), at, cy, @max(len - 1, 1), ch, k, stateText(st) });
                at += len;
            }
        }
        try w.writeAll("</g>\n");
    }

    // --- FIG. 2: CPU time ---

    fn time(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try self.figure("time", "FIG. 2", "Where the CPU time went", "the latest run of every rule");
        const cpu = l.cpu();
        if (cpu.all <= 0) {
            try w.writeAll("<p class=\"muted\">No rule has completed yet.</p>");
            return self.endFigure();
        }
        try w.writeAll("<p class=\"lead\">CPU time of the latest completed run of every rule: ");
        try duration(w, cpu.all);
        if (cpu.here < cpu.all) {
            try w.writeAll(" in all, of which this launch ran ");
            try duration(w, cpu.here);
            try w.writeAll("; the rest is from earlier launches, whose outputs it reused.</p>\n");
        } else try w.writeAll(" in all.</p>\n");
        const by = try self.a.alloc(f64, self.groups.names.len);
        @memset(by, 0);
        for (l.rules) |r| if (r.selected) if (r.run) |run| {
            by[self.groups.of_step[r.step]] += run.cpu_s;
        };
        try w.print("<div class=\"split\" role=\"img\" aria-label=\"CPU time by {s}\">", .{self.groupLabel()});
        for (self.groups.names, by, 0..) |g, v, gi| {
            if (v <= 0) continue;
            try w.print("<i class=\"g{d}\" style=\"flex:{d:.3} 1 0\" title=\"", .{ self.groups.slot(gi), v });
            try escape(w, g);
            try w.writeAll(": ");
            try duration(w, v);
            try w.writeAll(" CPU\"></i>");
        }
        try w.writeAll("</div>\n<ul class=\"legend\">");
        for (self.groups.names, by, 0..) |g, v, gi| {
            if (v <= 0) continue;
            try w.print("<li><i class=\"g{d}\"></i><b>", .{self.groups.slot(gi)});
            try escape(w, g);
            try w.writeAll("</b>&nbsp; ");
            try duration(w, v);
            try w.writeAll(", ");
            try units.percent(w, v, cpu.all);
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>\n");
        const tools = try l.totals(self.a, .tool);
        if (tools.len > 0) {
            var most: f64 = 0;
            for (tools) |t| most = @max(most, t.cpu_s);
            try w.writeAll("<div class=\"wide\" style=\"margin-top:16px\"><table><thead><tr><th>tool</th><th class=\"n\">steps</th><th class=\"n\">runs</th><th class=\"n\">wall time</th><th>CPU time</th></tr></thead><tbody>\n");
            for (tools) |t| {
                try w.writeAll("<tr><td>");
                try escape(w, t.name);
                try w.print("</td><td class=\"n\">{d}</td><td class=\"n\">{d}</td><td class=\"n\">", .{ t.steps, t.runs });
                try duration(w, t.wall_s);
                try w.print("</td><td><div class=\"hbar\"><div class=\"bar\"><i class=\"b-use\" style=\"width:{d:.2}%\"></i></div><span>", .{@max(t.cpu_s / @max(most, 0.001) * 100, 0.5)});
                try duration(w, t.cpu_s);
                try w.writeAll(", ");
                try units.percent(w, t.cpu_s, cpu.all);
                try w.writeAll("</span></div></td></tr>\n");
            }
            try w.writeAll("</tbody></table></div>\n");
        }
        try self.endFigure();
    }

    // --- FIG. 3: samples by step ---

    fn matrix(self: Page) !void {
        const w = self.w;
        const l = self.l;
        if (l.samples.len == 0) return;
        const cells = try self.a.alloc(std.StringHashMapUnmanaged(usize), l.steps.len);
        for (cells, l.steps) |*index, s| {
            index.* = .empty;
            for (s.rules.items) |ri| {
                const r = l.rules[ri];
                const entry = try index.getOrPut(self.a, r.labels.sample orelse "");
                if (!entry.found_existing or (if (r.run) |run| run.wall_s else -1) > (if (l.rules[entry.value_ptr.*].run) |run| run.wall_s else -1)) entry.value_ptr.* = ri;
            }
        }
        try self.figure("samples", "FIG. 3", "Samples by step", "shade: wall time against the step's median");
        try w.writeAll("<p class=\"lead\">One cell for each sample's rule of each step, shaded by its wall time against the median of that step, so a shade means the same in every column. Hover a cell for its numbers.</p>\n");
        var whole = false;
        for (l.rules) |r| whole = whole or (r.selected and r.labels.sample == null);
        try w.writeAll("<div class=\"wide\"><table class=\"matrix\"><thead><tr><th></th>");
        for (l.steps, 0..) |s, si| {
            try w.writeAll("<th class=\"step\" title=\"");
            try escape(w, s.name);
            if (s.category) |c| {
                try w.writeAll(", ");
                try escape(w, c);
            }
            try w.print("\"><i class=\"g{d}\"></i>", .{self.slotOfStep(si)});
            try escape(w, self.short(s.name, 24));
            try w.writeAll("</th>");
        }
        try w.writeAll("<th class=\"n\">CPU time</th></tr></thead><tbody>\n");
        var rows: std.ArrayList(?[]const u8) = .empty;
        for (l.samples) |n| try rows.append(self.a, n);
        if (whole) try rows.append(self.a, null);
        for (rows.items) |sample| {
            try w.writeAll("<tr><td class=\"row\">");
            if (sample) |n| try escape(w, n) else try w.writeAll("<span class=\"muted\">whole run</span>");
            try w.writeAll("</td>");
            var cpu: f64 = 0;
            for (l.steps, 0..) |s, si| {
                const ri = cells[si].get(sample orelse "") orelse {
                    try w.writeAll("<td class=\"none\"></td>");
                    continue;
                };
                const r = l.rules[ri];
                const mark: []const u8 = switch (r.state) {
                    .failed => "x",
                    .cancelled => "-",
                    .blocked => "/",
                    else => "",
                };
                if (r.run) |run| {
                    cpu += run.cpu_s;
                    const slow = l.slow(r);
                    const reused = if (run.reused_from != null) " reused" else "";
                    if (s.runs < 2) {
                        try w.print("<td class=\"cell solo{s}\" title=\"", .{reused});
                    } else try w.print("<td class=\"cell q{d}{s}{s}\" title=\"", .{ shade(run.wall_s, s.median_s), if (slow) " slow" else "", reused });
                    try self.cellTitle(r, sample, s);
                    try w.print("\">{s}</td>", .{if (slow) "!" else mark});
                } else {
                    const cls: []const u8 = switch (r.state) {
                        .failed => "failed",
                        .cancelled => "cancelled",
                        .running, .stopping => "running",
                        .waiting => "waiting",
                        else => "none",
                    };
                    try w.print("<td class=\"cell {s}\" title=\"", .{cls});
                    try self.cellTitle(r, sample, s);
                    try w.print("\">{s}</td>", .{mark});
                }
            }
            try w.writeAll("<td class=\"sum\">");
            try duration(w, cpu);
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n<ul class=\"legend\"><li>against the step's median: under 0.9x&nbsp;<span class=\"scale\"><i class=\"q1\"></i><i class=\"q2\"></i><i class=\"q3\"></i><i class=\"q4\"></i><i class=\"q5\"></i><i class=\"q6\"></i><i class=\"q7\"></i></span>2x or more</li>");
        try w.writeAll("<li><i class=\"q2\"></i>the step's only run</li><li><b>!</b>&nbsp; 1.5 times the median and 2 s longer</li><li><i style=\"background-image:repeating-linear-gradient(135deg,var(--ink) 0 1.5px,transparent 1.5px 5px)\"></i>reused from an earlier launch</li>");
        try w.writeAll("<li><b>x</b>&nbsp; failed</li><li><b>/</b>&nbsp; blocked</li><li><b>-</b>&nbsp; cancelled</li><li><i style=\"background:var(--wash)\"></i>no run</li></ul>\n");
        try self.endFigure();
    }

    fn cellTitle(self: Page, r: model.Rule, sample: ?[]const u8, s: model.Step) !void {
        const w = self.w;
        if (sample) |n| try escape(w, n) else try w.writeAll("whole run");
        try w.writeAll(" &middot; ");
        try escape(w, s.name);
        try w.print(": {s}", .{stateText(r.state)});
        const run = r.run orelse return;
        try w.writeAll(", ");
        try duration(w, run.wall_s);
        try w.print(" wall, {d:.1} s CPU", .{run.cpu_s});
        if (run.peak_mib) |p| {
            try w.writeAll(", peak ");
            try size(w, p);
        }
        if (s.median_s > 0 and s.runs > 1) try w.print(", {d:.2}x the step's median", .{run.wall_s / s.median_s});
        if (run.attempt > 1) try w.print(", attempt {d}", .{run.attempt});
        if (run.reused_from) |from| {
            try w.writeAll(", reused from launch ");
            try escape(w, from);
        }
    }

    // --- TABLE 1: steps ---

    fn stepsTable(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try self.figure("steps", "TABLE 1", "Steps", "the latest run of every rule");
        if (l.steps.len == 0) {
            try w.writeAll("<p class=\"muted\">No step.</p>");
            return self.endFigure();
        }
        try w.writeAll("<p class=\"lead\">Every step in pipeline order. The spread places each run on the step's own time scale, from 0 to its longest run, with the median as a line. Memory used is the largest process memory of a run, or its cgroup peak for rules with shared inputs or containers; the rest of the cgroup peak is page cache. The suggested request covers the memory used with a fifth to spare, as <code>kanit report --suggest</code> prints it.</p>\n");
        try w.writeAll("<div class=\"wide\"><table><thead><tr><th>step</th><th class=\"n\">runs</th><th class=\"n\">median</th><th>spread of wall time</th><th class=\"n\">cores used</th><th>memory used of request</th><th class=\"n\">suggested</th></tr></thead><tbody>\n");
        for (l.steps, 0..) |s, si| {
            try w.print("<tr><td class=\"name\"><i class=\"g{d}\"></i>", .{self.slotOfStep(si)});
            try escape(w, s.name);
            var parts: usize = 0;
            for ([_]?[]const u8{ s.category, s.tool }) |label| if (label) |text| {
                try w.writeAll(if (parts == 0) "<small>" else " &middot; ");
                try escape(w, text);
                parts += 1;
            };
            if (s.samples > 0) {
                try w.writeAll(if (parts == 0) "<small>" else " &middot; ");
                try units.count(w, s.samples, "sample", "samples");
                parts += 1;
            }
            if (parts > 0) try w.writeAll("</small>");
            try w.print("</td><td class=\"n\">{d}", .{s.runs});
            if (s.reused > 0) try w.print("<small class=\"sub\">{d} reused</small>", .{s.reused});
            if (s.failed_attempts > 0) try w.print("<small class=\"sub\" style=\"color:var(--fail)\">{d} failed</small>", .{s.failed_attempts});
            try w.writeAll("</td><td class=\"n\">");
            if (s.runs > 0) try duration(w, s.median_s) else try w.writeAll("-");
            try w.writeAll("</td><td>");
            try self.strip(s);
            try w.writeAll("</td><td class=\"n\">");
            if (s.runs > 0 and s.judged() and !s.mostlyIdle()) try w.print("{d:.1} of {d:.0}", .{ s.cores, s.threads }) else try w.writeAll("-");
            try w.writeAll("</td>");
            if (s.runs == 0 or s.mostlyIdle()) {
                try w.writeAll("<td class=\"muted\">");
                try w.writeAll(if (s.mostlyIdle()) "idle: used almost none of its request" else "-");
                try w.writeAll("</td>");
            } else {
                const req = @max(s.request_mib, 1);
                const cache = @max(s.peak_mib - s.used_mib, 0);
                try w.print("<td><div class=\"hbar\"><div class=\"bar\" title=\"used {d:.0} MiB, cgroup peak {d:.0} MiB, request {d:.0} MiB\"><i class=\"b-cache\" style=\"width:{d:.2}%\"></i><i class=\"b-use\" style=\"width:{d:.2}%\"></i></div><span>", .{ s.used_mib, s.peak_mib, s.request_mib, @min((s.used_mib + cache) / req * 100, 100), @min(@max(s.used_mib / req * 100, 0.5), 100) });
                if (s.used_bound) try w.writeAll("&le;");
                try size(w, s.used_mib);
                try w.writeAll(" of ");
                try size(w, s.request_mib);
                try w.writeAll("</span></div></td>");
            }
            try w.writeAll("<td class=\"n\">");
            switch (s.sizing.note) {
                .none, .idle => try w.writeAll("-"),
                .measured, .out_of_memory => {
                    try w.print("{d:.0} {s}, ", .{ s.sizing.threads, if (s.sizing.threads == 1) "thread" else "threads" });
                    try size(w, s.sizing.memory_mib);
                    if (s.sizing.note == .out_of_memory) try w.writeAll("<small class=\"sub\" style=\"color:var(--fail)\">out of memory: a guess above the request</small>");
                    if (s.sizing.at_thread_limit) try w.writeAll("<small class=\"sub\">kept all its threads busy: it may use more if given them</small>");
                    if (s.runs < 3) try w.print("<small class=\"sub\">from {d} {s}</small>", .{ s.runs, if (s.runs == 1) "run" else "runs" });
                },
            }
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n<ul class=\"legend\"><li><i style=\"background:var(--q5);border-radius:50%\"></i>a run</li><li><i style=\"background:var(--sheet);border:2px solid var(--ink);border-radius:50%\"></i>1.5 times the median and 2 s longer</li><li><i style=\"background:var(--ink);width:2px\"></i>median</li><li><i class=\"b-use\"></i>memory used</li><li><i class=\"b-cache\"></i>page cache in the cgroup peak</li></ul>\n");
        try self.endFigure();
    }

    fn strip(self: Page, s: model.Step) !void {
        const w = self.w;
        const l = self.l;
        if (s.runs < 2) return w.writeAll(if (s.runs == 1) "<span class=\"muted\">one run</span>" else "<span class=\"muted\">-</span>");
        const max = @max(s.walls.items[s.walls.items.len - 1], 0.001);
        const x0: f64 = 7;
        const width: f64 = 130;
        try w.writeAll("<svg class=\"strip\" viewBox=\"0 0 192 26\" role=\"img\" aria-label=\"wall time of each run\">");
        try w.print("<line class=\"gridline\" x1=\"{d:.0}\" y1=\"13\" x2=\"{d:.0}\" y2=\"13\"/>", .{ x0, x0 + width });
        try w.print("<line class=\"med\" x1=\"{d:.1}\" y1=\"5\" x2=\"{d:.1}\" y2=\"21\"/>", .{ x0 + s.median_s / max * width, x0 + s.median_s / max * width });
        for (s.rules.items) |ri| {
            const r = l.rules[ri];
            const run = r.run orelse continue;
            try w.print("<circle cx=\"{d:.1}\" cy=\"13\" r=\"4.5\"{s}><title>", .{ x0 + run.wall_s / max * width, if (l.slow(r)) " class=\"slow\"" else "" });
            try escape(w, r.labels.sample orelse r.name);
            try w.writeAll(": ");
            try duration(w, run.wall_s);
            try w.writeAll("</title></circle>");
        }
        var buf: [32]u8 = undefined;
        var fw: std.Io.Writer = .fixed(&buf);
        try duration(&fw, max);
        try w.print("<text x=\"{d:.0}\" y=\"16\">{s}</text></svg>", .{ x0 + width + 10, fw.buffered() });
    }

    // --- FIG. 4: timeline ---

    const TimelineBar = struct {
        name: []const u8,
        attempt: i64,
        start: f64,
        wall: f64,
        waited: f64,
        status: []const u8,
        slot: usize,
        open: bool = false,
        critical: bool = false,
    };

    const TimelineScale = struct {
        span: f64,
        row: f64,
        labels: bool,
        left: f64,
        plot: f64,
        height: f64,

        const width: f64 = 1180;
        const top: f64 = 46;

        fn of(span: f64, bars: usize) TimelineScale {
            const row: f64 = if (bars <= 60) 18 else if (bars <= 250) 10 else if (bars <= 400) 6 else 3;
            const left: f64 = if (row >= 10) 210 else 16;
            return .{
                .span = span,
                .row = row,
                .labels = row >= 10,
                .left = left,
                .plot = width - left - 14,
                .height = top + @as(f64, @floatFromInt(bars)) * row + 8,
            };
        }

        fn x(t: TimelineScale, s: f64) f64 {
            return t.left + s / t.span * t.plot;
        }

        fn y(t: TimelineScale, i: usize) f64 {
            return top + @as(f64, @floatFromInt(i)) * t.row;
        }
    };

    fn timeline(self: Page) !void {
        const w = self.w;
        try self.figure("timeline", "FIG. 4", "Timeline", "this launch's attempts, in the order they started");
        const bars = try self.timelineBars();
        if (bars.len == 0) {
            try w.writeAll("<p class=\"muted\">No attempt started in this launch.</p>");
            return self.endFigure();
        }
        var span = @max(self.l.elapsed_s, 0.001);
        for (bars) |b| span = @max(span, b.start + b.wall);
        const t: TimelineScale = .of(span, bars.len);
        try w.print("<div class=\"drawing\" style=\"aspect-ratio:{d:.0}/{d:.0}\">", .{ TimelineScale.width, t.height });
        try w.print("<svg viewBox=\"0 0 {d:.0} {d:.0}\" role=\"img\" aria-label=\"Timeline of {d} {s}\">\n", .{ TimelineScale.width, t.height, bars.len, units.plural(bars.len, "attempt", "attempts") });
        try self.timelineAxis(t, bars.len);
        for (bars, 0..) |b, i| try self.timelineBar(t, b, i);
        try w.writeAll("</svg></div>\n");
        try self.timelineLegend(bars);
        try self.endFigure();
    }

    fn timelineBars(self: Page) ![]const TimelineBar {
        const l = self.l;
        const critical = try self.a.alloc(bool, l.rules.len);
        @memset(critical, false);
        for (l.path) |p| critical[p.rule] = true;
        var bars: std.ArrayList(TimelineBar) = .empty;
        for (l.rows) |r| if (r.started_ns > 0) try bars.append(self.a, .{
            .name = r.rule,
            .attempt = r.attempt,
            .start = l.at(r.started_ns),
            .wall = r.wall_s,
            .waited = r.waited_s,
            .status = r.status,
            .slot = self.slotOfRule(r.rule),
            .critical = if (l.rule_index.get(r.rule)) |i| critical[i] else false,
        });
        for (l.rules) |r| if (r.selected and r.state.active() and r.started_ns > 0) {
            const start = l.at(r.started_ns);
            try bars.append(self.a, .{
                .name = r.name,
                .attempt = r.attempts,
                .start = start,
                .wall = @max(l.elapsed_s - start, 0.1),
                .waited = 0,
                .status = "running",
                .slot = self.slotOfRule(r.name),
                .open = true,
            });
        };
        std.mem.sort(TimelineBar, bars.items, {}, struct {
            fn lt(_: void, x: TimelineBar, y: TimelineBar) bool {
                return x.start < y.start;
            }
        }.lt);
        return bars.items;
    }

    fn timelineAxis(self: Page, t: TimelineScale, bars: usize) !void {
        const w = self.w;
        const top = TimelineScale.top;
        try w.writeAll("<defs><marker id=\"dim\" viewBox=\"0 0 8 8\" refX=\"7\" refY=\"4\" markerWidth=\"8\" markerHeight=\"8\" orient=\"auto-start-reverse\"><path class=\"arrow\" d=\"M0,1 L8,4 L0,7 z\"/></marker></defs>");
        var buf: [32]u8 = undefined;
        var elapsed: std.Io.Writer = .fixed(&buf);
        try duration(&elapsed, self.l.elapsed_s);
        const end = t.left + @min(self.l.elapsed_s / t.span, 1) * t.plot;
        const middle_x = (t.left + end) / 2;
        try w.print("<line class=\"dim\" x1=\"{d:.1}\" y1=\"12\" x2=\"{d:.1}\" y2=\"12\" marker-start=\"url(#dim)\" marker-end=\"url(#dim)\"/>", .{ t.left + 1, end - 1 });
        try w.print("<line class=\"dim\" x1=\"{d:.1}\" y1=\"4\" x2=\"{d:.1}\" y2=\"20\"/><line class=\"dim\" x1=\"{d:.1}\" y1=\"4\" x2=\"{d:.1}\" y2=\"20\"/>", .{ t.left, t.left, end, end });
        try w.print("<rect x=\"{d:.1}\" y=\"3\" width=\"112\" height=\"18\" style=\"fill:var(--sheet)\"/><text class=\"dimtext\" x=\"{d:.1}\" y=\"16\" text-anchor=\"middle\">{s}{s}</text>", .{ middle_x - 56, middle_x, if (self.l.finished) "ELAPSED " else "SO FAR ", elapsed.buffered() });
        if (t.labels) for (0..bars) |i| if (i % 2 == 1) {
            try w.print("<rect class=\"zebra\" x=\"0\" y=\"{d:.1}\" width=\"{d:.0}\" height=\"{d:.1}\"/>", .{ t.y(i), TimelineScale.width, t.row });
        };
        const step = tickStep(t.span, 10);
        var tick: f64 = 0;
        while (tick <= t.span + step * 0.001) : (tick += step) {
            const x = t.x(tick);
            try w.print("<line class=\"gridline\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\"/><text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\">{s}</text>", .{ x, top - 6, x, t.height - 6, x, top - 10, tickLabel(&buf, tick, step) });
        }
        try w.writeAll("\n");
    }

    fn timelineBar(self: Page, t: TimelineScale, b: TimelineBar, i: usize) !void {
        const w = self.w;
        const y = t.y(i);
        if (t.labels) {
            const label = if (b.attempt > 1)
                try std.fmt.allocPrint(self.a, "{s} #{d}", .{ self.short(b.name, 24), b.attempt })
            else
                self.short(b.name, 28);
            try w.print("<text x=\"{d:.0}\" y=\"{d:.1}\" text-anchor=\"end\"{s}{s}>", .{ t.left - 10, y + t.row * 0.7, if (t.row < 12) " font-size=\"9\"" else "", if (b.critical) " style=\"fill:var(--ink);font-weight:600\"" else "" });
            try escape(w, label);
            try w.writeAll("</text>");
        }
        const waited_from = t.x(@max(b.start - b.waited, 0));
        const from = t.x(b.start);
        const to = t.x(@min(b.start + b.wall, t.span));
        if (from - waited_from >= 0.5) try w.print("<rect class=\"g0\" opacity=\".4\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"/>", .{ waited_from, y + t.row * 0.42, from - waited_from, t.row * 0.16 });
        const inset: f64 = if (t.row >= 12) 3 else if (t.row >= 6) 1 else 0;
        var class_buf: [24]u8 = undefined;
        const class = if (b.open)
            "st-running"
        else if (eql(u8, b.status, "completed"))
            std.fmt.bufPrint(&class_buf, "g{d}", .{b.slot}) catch "g0"
        else if (eql(u8, b.status, "cancelled")) "st-cancelled" else "st-failed";
        try w.print("<rect class=\"{s}\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"{s}><title>", .{ class, from, y + inset, @max(to - from, 1), t.row - 2 * inset, if (b.critical) " style=\"stroke:var(--ink);stroke-width:2\"" else "" });
        try escape(w, b.name);
        try w.print(", attempt {d}: ", .{b.attempt});
        try escape(w, b.status);
        try w.writeAll("; started at ");
        try duration(w, b.start);
        try w.writeAll(", waited ");
        try duration(w, b.waited);
        try w.writeAll(if (b.open) ", running for " else ", ran ");
        try duration(w, b.wall);
        try w.writeAll("</title></rect>\n");
    }

    fn timelineLegend(self: Page, bars: []const TimelineBar) !void {
        const w = self.w;
        const names = self.groups.names;
        const present = try self.a.alloc(bool, names.len);
        @memset(present, false);
        for (bars) |b| if (self.stepOfRule(b.name)) |step| {
            present[self.groups.of_step[step]] = true;
        };
        try w.writeAll("<ul class=\"legend\">");
        var other: usize = 0;
        for (names, present, 0..) |name, shown, i| {
            if (!shown) continue;
            if (names.len > 8 and i >= 7) {
                other += 1;
                continue;
            }
            try w.print("<li><i class=\"g{d}\"></i>", .{self.groups.slot(i)});
            try escape(w, name);
            try w.writeAll("</li>");
        }
        if (other > 0) try w.print("<li><i class=\"g0\"></i>{d} other {s}</li>", .{ other, if (self.l.by_category) "categories" else "steps" });
        try w.writeAll("<li><i class=\"st-running\"></i>running</li><li><i class=\"st-failed\"></i>failed</li><li><i class=\"st-cancelled\"></i>cancelled</li><li><i class=\"g0\" style=\"opacity:.4;height:4px\"></i>waiting for resources</li><li><i style=\"outline:1.5px solid var(--ink);outline-offset:-1.5px\"></i>critical path</li></ul>\n");
    }

    // --- FIG. 5: the budget ---

    fn budget(self: Page) !void {
        const w = self.w;
        try self.figure("budget", "FIG. 5", "Use of the budget", "run samples every 5 s");
        if (self.l.usage().len < 2) {
            try w.writeAll("<p class=\"muted\">Fewer than two run samples: the launch was too short to chart.</p>");
            return self.endFigure();
        }
        try w.writeAll("<div style=\"display:grid;grid-template-columns:repeat(auto-fit,minmax(380px,1fr));gap:26px\">\n");
        try self.area(false);
        try self.area(true);
        try w.writeAll("</div>\n<ul class=\"legend\"><li><i style=\"background:var(--q2)\"></i>reserved by running rules</li><li><i class=\"shared-band\"></i>held once by shared inputs</li><li><i class=\"g1\"></i>in use: CPU cores; memory with page cache</li><li><i style=\"border-top:1.5px dashed var(--ink2);height:0;margin-top:5px\"></i>the budget</li></ul>\n");
        try self.endFigure();
    }

    fn area(self: Page, memory: bool) !void {
        const w = self.w;
        const l = self.l;
        const samples = l.usage();
        const width: f64 = 560;
        const height: f64 = 220;
        const left: f64 = 70;
        const right: f64 = 12;
        const top: f64 = 14;
        const bottom: f64 = 28;
        const pw = width - left - right;
        const ph = height - top - bottom;
        const span = @max(l.elapsed_s, 0.001);
        const budget_v = if (memory) l.max_memory_mib else l.max_threads;
        var most = budget_v;
        for (samples) |s| most = @max(most, if (memory) @max(s.memory_reserved_mib, if (s.memory_current) |m| @as(f64, @floatFromInt(m)) / 1048576.0 else 0) else @max(s.threads_reserved, s.cpu_cores orelse 0));
        most = @max(most, 1);
        try w.print("<div><div class=\"k\">{s}</div><div class=\"drawing\" style=\"aspect-ratio:{d:.0}/{d:.0}\"><svg viewBox=\"0 0 {d:.0} {d:.0}\" role=\"img\" aria-label=\"{s}\">\n", .{ if (memory) "memory reserved and in use" else "threads reserved, CPU cores in use", width, height, width, height, if (memory) "Memory reserved and in use" else "Threads reserved and CPU cores in use" });
        var buf: [32]u8 = undefined;
        for ([_]f64{ 0, 0.5, 1 }) |f| {
            const y = top + ph - f * ph;
            try w.print("<line class=\"gridline\" x1=\"{d:.0}\" y1=\"{d:.1}\" x2=\"{d:.0}\" y2=\"{d:.1}\"/><text x=\"{d:.0}\" y=\"{d:.1}\" text-anchor=\"end\">", .{ left, y, width - right, y, left - 8, y + 4 });
            if (f == 0) {
                try w.writeAll(if (memory) "0 MiB" else "0 cores");
            } else if (memory) {
                var fw: std.Io.Writer = .fixed(&buf);
                try size(&fw, most * f);
                try w.writeAll(fw.buffered());
            } else try w.print("{d:.0} cores", .{most * f});
            try w.writeAll("</text>");
        }
        const step = tickStep(span, 6);
        var tick: f64 = 0;
        while (tick <= span + step * 0.001) : (tick += step) {
            try w.print("<text x=\"{d:.1}\" y=\"{d:.0}\" text-anchor=\"middle\">{s}</text>", .{ left + tick / span * pw, height - 8, tickLabel(&buf, tick, step) });
        }
        try w.print("<line class=\"axis\" x1=\"{d:.0}\" y1=\"{d:.1}\" x2=\"{d:.0}\" y2=\"{d:.1}\"/>\n", .{ left, top + ph, width - right, top + ph });
        for ([_]bool{ false, true }) |used| {
            try w.print("<polygon style=\"fill:var({s});opacity:{s}\" points=\"", .{ if (used) "--c1" else "--q2", if (used) ".22" else ".85" });
            var points: Points = .{ .w = w };
            try points.add(left, top + ph);
            for (samples) |s| {
                const v: f64 = if (memory) (if (used) (if (s.memory_current) |m| @as(f64, @floatFromInt(m)) / 1048576.0 else continue) else s.memory_reserved_mib) else (if (used) s.cpu_cores orelse continue else s.threads_reserved);
                try points.add(left + @min(l.at(s.ns) / span, 1) * pw, top + ph - @min(v / most, 1) * ph);
            }
            try points.add(left + pw, top + ph);
            try points.finish();
            try w.writeAll("\"/>\n");
            if (memory and !used) {
                var any = false;
                for (samples) |s| any = any or s.shared_reserved_mib > 0;
                if (any) {
                    try w.writeAll("<polygon class=\"shared-band\" points=\"");
                    var shared_points: Points = .{ .w = w };
                    try shared_points.add(left, top + ph);
                    for (samples) |s| try shared_points.add(left + @min(l.at(s.ns) / span, 1) * pw, top + ph - @min(s.shared_reserved_mib / most, 1) * ph);
                    try shared_points.add(left + pw, top + ph);
                    try shared_points.finish();
                    try w.writeAll("\"/>\n");
                }
            }
        }
        try w.writeAll("<polyline style=\"fill:none;stroke:var(--ink);stroke-width:2;stroke-linejoin:round\" points=\"");
        var line: Points = .{ .w = w };
        for (samples) |s| {
            const v: f64 = if (memory) (if (s.memory_current) |m| @as(f64, @floatFromInt(m)) / 1048576.0 else continue) else s.cpu_cores orelse continue;
            try line.add(left + @min(l.at(s.ns) / span, 1) * pw, top + ph - @min(v / most, 1) * ph);
        }
        try line.finish();
        try w.writeAll("\"/>\n");
        if (budget_v > 0) {
            const y = top + ph - @min(budget_v / most, 1) * ph;
            try w.print("<line style=\"stroke:var(--ink2);stroke-width:1.5;stroke-dasharray:5 4\" x1=\"{d:.0}\" y1=\"{d:.1}\" x2=\"{d:.0}\" y2=\"{d:.1}\"/>\n", .{ left, y, width - right, y });
        }
        try w.writeAll("</svg></div></div>\n");
    }

    // --- FIG. 6: what limited the launch ---

    fn limits(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try self.figure("limits", "FIG. 6", "What limited the launch", "this launch only");
        if (l.bounds.len == 0) {
            try w.writeAll("<p class=\"muted\">No attempt ran in this launch.</p>");
            return self.endFigure();
        }
        const span = @max(l.elapsed_s, 0.001);
        try w.writeAll("<p class=\"lead\">");
        var verdict: std.Io.Writer.Allocating = .init(self.a);
        try report.writeVerdict(&verdict.writer, l);
        const text = verdict.written();
        if (text.len > 0) {
            try w.writeAll(&.{std.ascii.toUpper(text[0])});
            try escape(w, text[1..]);
            try w.writeAll(". ");
        }
        try w.writeAll("The launch could not take less than any bound below; a full bar is its elapsed time.</p>\n");
        try w.writeAll("<div class=\"wide\"><table><thead><tr><th>bound</th><th class=\"n\">at least</th><th>use</th><th>against the elapsed time</th></tr></thead><tbody>\n");
        for (l.bounds, 0..) |b, i| {
            try w.print("<tr><td class=\"name\"{s}>", .{if (l.binding == i) " style=\"font-weight:700\"" else ""});
            try boundName(w, b);
            try w.writeAll("</td><td class=\"n\">");
            try duration(w, b.seconds);
            try w.writeAll("</td><td>");
            try report.boundUse(w, l, b);
            try w.print("</td><td><div class=\"bar\"><i class=\"{s}\" style=\"width:{d:.2}%\"></i></div></td></tr>\n", .{ if (l.binding == i) "b-use" else "b-cache", @min(b.seconds / span, 1) * 100 });
        }
        try w.writeAll("</tbody></table></div>\n");

        if (l.path.len > 0) try self.criticalPath(span);
        try self.waits(span);
        for (l.groups) |g| try self.groupVerdict(g);
        try self.endFigure();
    }

    fn criticalPath(self: Page, span: f64) !void {
        const w = self.w;
        const l = self.l;
        try w.writeAll("<div class=\"k\" style=\"margin-top:18px\">critical path</div><p class=\"lead\">The longest chain of work in this launch: ");
        try duration(w, l.path_ran_s);
        try w.writeAll(" of work. Once ready, its rules waited ");
        try duration(w, l.path_waited_s);
        try w.writeAll(", and they were held ");
        try duration(w, l.path_held_s);
        try w.writeAll(" for producers off the path");
        if (l.path_checks_s >= 0.05) {
            try w.writeAll("; the launch's checks took ");
            try duration(w, l.path_checks_s);
            try w.writeAll(" before the first rule");
        }
        if (l.path_between_s >= 0.05) {
            try w.writeAll("; ");
            try duration(w, l.path_between_s);
            try w.writeAll(" passed between attempts");
        }
        if (l.path_after_s >= 0.05) {
            try w.writeAll("; the launch ended ");
            try duration(w, l.path_after_s);
            try w.writeAll(" after the path did");
        }
        try w.writeAll(". Together these make up the elapsed time.</p>\n<div class=\"wide\"><table><thead><tr><th>rule</th><th>step</th><th class=\"n\">started</th><th class=\"n\">held</th><th class=\"n\">waited</th><th class=\"n\">ran</th><th>over the launch</th></tr></thead><tbody>\n");
        for (l.path) |p| {
            const r = l.rules[p.rule];
            try w.print("<tr><td class=\"name\"><i class=\"g{d}\"></i>", .{self.slotOfStep(r.step)});
            try escape(w, r.name);
            if (p.earlier > 0) try w.print("<small>over {d} attempts</small>", .{p.earlier + 1});
            try w.writeAll("</td><td>");
            try escape(w, r.labels.step);
            inline for (.{ p.start_s, p.held_s, p.waited_s, p.ran_s }) |v| {
                try w.writeAll("</td><td class=\"n\">");
                try duration(w, v);
            }
            const ready = @max(p.start_s - p.waited_s, 0);
            const held_from = @max(ready - p.held_s, 0) / span * 100;
            const wait_from = ready / span * 100;
            const at = p.start_s / span * 100;
            const run_w = @max((p.end_s - p.start_s) / span * 100, 0.5);
            try w.print("</td><td><div class=\"bar\" style=\"border-color:var(--hair)\"><i class=\"b-held\" style=\"left:{d:.2}%;width:{d:.2}%\"></i><i class=\"b-wait\" style=\"left:{d:.2}%;width:{d:.2}%\"></i><i class=\"g{d}\" style=\"left:{d:.2}%;width:{d:.2}%\"></i></div></td></tr>\n", .{ held_from, wait_from - held_from, wait_from, at - wait_from, self.slotOfStep(r.step), at, run_w });
        }
        if (l.path_after_s >= 0.05) {
            const last = l.path[l.path.len - 1].end_s;
            try w.writeAll("<tr><td class=\"name muted\">after the path</td><td></td><td class=\"n\">");
            try duration(w, last);
            try w.writeAll("</td><td></td><td></td><td class=\"n\">");
            try duration(w, l.path_after_s);
            try w.print("</td><td><div class=\"bar\" style=\"border-color:var(--hair)\"><i class=\"b-cache\" style=\"left:{d:.2}%;width:{d:.2}%\"></i></div></td></tr>\n", .{ last / span * 100, l.path_after_s / span * 100 });
        }
        try w.print("</tbody></table></div>\n<ul class=\"legend\"><li><i class=\"b-held\"></i>held for producers off the path</li><li><i class=\"b-wait\"></i>ready, waiting for resources</li><li><i class=\"g{d}\"></i>running, in the color of its category</li></ul>\n", .{self.slotOfStep(l.rules[l.path[0].rule].step)});
    }

    fn waits(self: Page, span: f64) !void {
        const w = self.w;
        const l = self.l;
        try w.writeAll("<div class=\"k\" style=\"margin-top:18px\">waiting for resources</div>");
        var most: f64 = 0;
        for (l.waits.values()) |v| most = @max(most, v);
        if (!l.waits_recorded or most < 0.05) {
            try w.writeAll(if (!l.waits_recorded) "<p class=\"muted\">This launch's engine did not record why rules waited.</p>\n" else "<p class=\"muted\">No rule waited for resources once it was ready.</p>\n");
        } else {
            try w.writeAll("<p class=\"lead\">How many ready rules waited for each resource, on average over the launch, and the seconds they waited added up.</p>\n<div class=\"wide\"><table><thead><tr><th>waited for</th><th class=\"n\">rules waiting</th><th>rule-seconds</th></tr></thead><tbody>\n");
            for (l.waits.keys(), l.waits.values()) |k, v| {
                if (v < 0.05) continue;
                try w.writeAll("<tr><td>");
                try escape(w, k);
                const avg = v / span;
                if (avg < 0.05) try w.writeAll("</td><td class=\"n\">&lt;0.1") else try w.print("</td><td class=\"n\">{d:.1}", .{avg});
                try w.print("</td><td><div class=\"hbar\"><div class=\"bar\"><i class=\"b-wait\" style=\"width:{d:.2}%\"></i></div><span>", .{v / @max(most, 0.001) * 100});
                try duration(w, v);
                try w.writeAll("</span></div></td></tr>\n");
            }
            try w.writeAll("</tbody></table></div>\n");
        }
    }

    fn groupVerdict(self: Page, g: model.GroupAdvice) !void {
        const w = self.w;
        try w.writeAll("<p class=\"lead\" style=\"margin-top:10px\">Resource group <b>");
        try escape(w, g.name);
        try w.writeAll("</b>: ");
        try duration(w, g.seconds);
        try w.writeAll(" of waiting. ");
        if (g.fit) |fit| {
            if (g.samples < 3) {
                try w.print("Only {d} run {s} were taken while its rules waited, too few to judge.", .{ g.samples, if (g.samples == 1) "sample" else "samples" });
            } else if (fit >= 0.25) {
                try w.print("In {d:.0}% of the {d} samples taken while a rule waited for it, the free threads and memory would have fitted a waiting rule: a higher <code>max</code> would have started it earlier.", .{ fit * 100, g.samples });
            } else try w.print("The budget was full in {d:.0}% of the {d} samples taken while its rules waited: a higher <code>max</code> would not help much.", .{ (1 - fit) * 100, g.samples });
        } else try w.writeAll("No run samples were taken while its rules waited.");
        try w.writeAll("</p>\n");
    }

    // --- TABLE 2: failures ---

    fn failures(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try w.print("<section class=\"fig\" id=\"failures\"><div class=\"fig-h\"><span class=\"no\">TABLE 2</span><h2>Failures ({d})</h2>", .{failedCount(l)});
        try w.writeAll("<span class=\"note\">attempts that did not complete, with the end of their standard error and diagnostics</span></div><div class=\"fig-b\">\n");
        var shown: usize = 0;
        for (l.rows) |r| {
            if (r.completed()) continue;
            const recovered = if (l.ruleOf(r.rule)) |x| x.run != null and x.run.?.reused_from == null else false;
            const failed = !eql(u8, r.status, "cancelled");
            try w.print("<details class=\"failure{s}\"{s}><summary><span class=\"mono\">", .{ if (recovered) " retried" else "", if (shown < 3 and failed and !recovered) " open" else "" });
            shown += 1;
            try escape(w, r.rule);
            try w.print("</span> attempt {d} &middot; <b>", .{r.attempt});
            try escape(w, r.status);
            try w.writeAll("</b>");
            if (r.reason.len > 0 and !eql(u8, r.reason, r.status)) {
                try w.writeAll(": <span class=\"why\">");
                try escape(w, r.reason);
                try w.writeAll("</span>");
            }
            if (recovered) try w.writeAll(" <span class=\"muted\">&middot; a later attempt completed</span>");
            try w.writeAll("</summary>");
            try self.tail(try std.fs.path.join(self.a, &.{ r.dir, "stderr.log" }), "(no standard error)");
            for (r.diagnostics) |d| {
                try w.writeAll("<p class=\"diag mono\">");
                try escape(w, d);
                try w.writeAll("</p>");
                try self.tail(try std.fs.path.join(self.a, &.{ r.dir, "diagnostics", d }), "(empty)");
            }
            try w.writeAll("</details>\n");
        }
        if (shown == 0) try w.writeAll(if (l.rows.len == 0) "<p class=\"muted\">No attempt ran in this launch.</p>\n" else "<p class=\"muted\">Every attempt of this launch completed.</p>\n");
        var blocked: usize = 0;
        for (l.rules) |r| blocked += @intFromBool(r.selected and r.state == .blocked);
        if (blocked > 0) try w.print("<p class=\"lead\">{d} {s} did not start because a producer failed.</p>\n", .{ blocked, if (blocked == 1) "rule was blocked: it" else "rules were blocked: they" });
        try self.endFigure();
    }

    fn tail(self: Page, path: []const u8, none: []const u8) !void {
        const w = self.w;
        const t = sys.readTail(self.a, path, 8192) catch "";
        var start = t.len;
        var lines: usize = 0;
        while (start > 0 and lines < 41) : (start -= 1) {
            if (t[start - 1] == '\n') lines += 1;
        }
        try w.writeAll("<pre>");
        if (std.mem.trim(u8, t[start..], " \r\n").len == 0) try w.writeAll(none) else {
            var it = std.mem.splitScalar(u8, t[start..], '\n');
            while (it.next()) |line| {
                try self.outputLine(line);
                if (it.peek() != null) try w.writeAll("\n");
            }
        }
        try w.writeAll("</pre>");
    }

    fn outputLine(self: Page, line: []const u8) !void {
        var cells = std.mem.splitScalar(u8, sys.lineShown(line), '\t');
        while (cells.next()) |cell| {
            try escape(self.w, sys.blankControls(try self.a.dupe(u8, cell)));
            if (cells.peek() != null) try self.w.writeAll("\t");
        }
    }

    // --- TABLE 3: attempts ---

    fn attemptsTable(self: Page) !void {
        const w = self.w;
        const l = self.l;
        try w.print("<section class=\"fig\" id=\"attempts\"><div class=\"fig-h\"><span class=\"no\">TABLE 3</span><h2>Attempts ({d})</h2><span class=\"note\">this launch</span></div><div class=\"fig-b\">\n", .{l.rows.len});
        if (l.rows.len == 0) {
            try w.writeAll("<p class=\"muted\">No attempt ran in this launch.</p>");
            return self.endFigure();
        }
        const samples = l.samples.len > 0;
        try w.print("<div class=\"scroll\"><table><thead><tr><th>rule</th><th>step</th>{s}<th class=\"n\">#</th><th>status</th><th class=\"n\">started</th><th class=\"n\">waited</th><th class=\"n\">ran</th><th class=\"n\">CPU</th><th class=\"n\">threads</th><th class=\"n\">request</th><th class=\"n\">peak</th><th>waited for</th></tr></thead><tbody>\n", .{if (samples) "<th>sample</th>" else ""});
        for (l.rows) |r| {
            try w.print("<tr><td class=\"name\"><i class=\"g{d}\"></i>", .{self.slotOfRule(r.rule)});
            try escape(w, r.rule);
            try w.writeAll("</td><td>");
            try escape(w, r.step);
            if (samples) {
                try w.writeAll("</td><td>");
                if (r.sample) |s| try escape(w, s) else try w.writeAll("<span class=\"muted\">-</span>");
            }
            try w.print("</td><td class=\"n\">{d}</td><td>", .{r.attempt});
            try escape(w, r.status);
            try w.writeAll("</td><td class=\"n\">");
            if (r.started_ns > 0) try duration(w, l.at(r.started_ns)) else try w.writeAll("-");
            try w.writeAll("</td><td class=\"n\">");
            try duration(w, r.waited_s);
            try w.writeAll("</td><td class=\"n\">");
            try duration(w, r.wall_s);
            try w.print("</td><td class=\"n\">{d:.1} s</td><td class=\"n\">{d:.0}</td><td class=\"n\">", .{ r.cpu_s, r.threads });
            try size(w, r.request_mib);
            try w.writeAll("</td><td class=\"n\">");
            if (r.peak_mib) |p| try size(w, p) else try w.writeAll("-");
            try w.writeAll("</td><td>");
            try escape(w, r.wait_reason);
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n");
        try self.endFigure();
    }
};

fn failedCount(l: *const model.Launch) usize {
    var n: usize = 0;
    for (l.rows) |r| n += @intFromBool(!r.completed());
    return n;
}

fn stateText(s: model.State) []const u8 {
    return switch (s) {
        .pending => "not ready yet",
        .waiting => "waiting for resources",
        .running => "running",
        .stopping => "stopping",
        .completed => "completed",
        .reused => "reused",
        .failed => "failed",
        .blocked => "blocked by a failed producer",
        .cancelled => "cancelled",
        .not_run => "not run",
    };
}

fn shade(wall: f64, median: f64) usize {
    if (median <= 0) return 3;
    const bounds = [_]f64{ 0.9, 1.0, 1.1, 1.25, 1.5, 2.0 };
    const ratio = wall / median;
    for (bounds, 1..) |b, i| if (ratio < b) return i;
    return 7;
}
