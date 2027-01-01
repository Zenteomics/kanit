//! The engine: it starts the rules that fit the budget, holds shared inputs for
//! them, and records how each attempt ended.
//!
//! One thread waits for signals, for shared inputs to load and for the nearest
//! deadline; the decisions are made in `schedule.zig`. A result counts once its
//! record and the state's log are written, so a killed engine loses at most the
//! attempts it had not recorded.
//!
//! Version commands run before the first rule. A container's answer recorded
//! for the same image ID is reused, since an image's tools cannot change while
//! its ID stays the same.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const workflow = @import("workflow.zig");
const graph = @import("graph.zig");
const state = @import("state.zig");
const records = @import("records.zig");
const process = @import("process.zig");
const lint = @import("lint.zig");
const commands = @import("commands.zig");
const cgroup = @import("cgroup.zig");
const naming = @import("names.zig");
const fields = @import("fields.zig");
const logging = @import("log.zig");
const summary_text = @import("summary.zig");
const container = @import("container.zig");
const plan = @import("plan.zig");
const taking = @import("take.zig");
const model = @import("model.zig");
const html = @import("html.zig");
const units = @import("units.zig");
const schedule = @import("schedule.zig");
const Allocator = std.mem.Allocator;

const version = @import("package").version;

pub const Options = struct {
    jobs: ?u32 = null,
    max_threads: ?u32 = null,
    max_memory_mib: ?u64 = null,
    keep_going: bool = false,
    retry: u32 = 0,
    retry_on: workflow.RetryOn = workflow.RetryOn.initFull(),
    min_free_disk_mib: ?u64 = null,
    ceiling: cgroup.Ceiling = .{},
    check_reads: bool = false,
    timeout_s: ?u64 = null,
    rerun: bool = false,
    rerun_rules: []const []const u8 = &.{},
    from: ?[]const u8 = null,
    copied: bool = false,

    input_manifest: ?[]const u8 = null,
    isolation: bool = true,
    pass_env: []const []const u8 = &.{},
    thread_overrides: []const []const u8 = &.{},
    grace_s: u64 = 10,
    quiet: bool = false,
    verbose: bool = false,
    json: bool = false,
    color: bool = true,
    slice: ?[]const u8 = null,

    fn forced(self: Options, name: []const u8) bool {
        if (self.rerun) return true;
        for (self.rerun_rules) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

pub const Outcome = enum(u8) { ok = 0, failed = 1, invalid = 2, interrupted = 130 };

const Status = schedule.Status;

const after_failure = "cancelled: the launch stopped after a failure";
const after_interrupt = "cancelled: the launch was interrupted";

const Group = struct {
    selected: u32 = 0,
    completed: u32 = 0,
    reused: u32 = 0,
    failed: u32 = 0,
    blocked: u32 = 0,
    cancelled: u32 = 0,
    not_started: u32 = 0,
    running: u32 = 0,

    fn ended(g: Group) u32 {
        return g.completed + g.reused + g.failed + g.blocked + g.cancelled + g.not_started;
    }

    fn slot(g: *Group, s: Status) ?*u32 {
        return switch (s) {
            .completed => &g.completed,
            .reused => &g.reused,
            .failed => &g.failed,
            .blocked => &g.blocked,
            .cancelled => &g.cancelled,
            .not_started => &g.not_started,
            .running, .staging => &g.running,
            else => null,
        };
    }

    fn move(g: *Group, old: Status, new: Status) void {
        if (g.slot(old)) |c| c.* -= 1;
        if (g.slot(new)) |c| c.* += 1;
    }
};

const Tally = struct {
    status: [@typeInfo(Status).@"enum".fields.len]usize = @splat(0),
    steps: []Group = &.{},
    samples: []Group = &.{},
};

const Task = struct {
    status: Status = .pending,
    attempts: u32 = 0,
    max_attempts: u32 = 1,
    memory_mib: u64 = 0,
    key: ?state.Key = null,
    pid: linux.pid_t = 0,
    cg: ?cgroup.Group = null,
    anon_peak: ?u64 = null,
    stop_why: []const u8 = "stopped",
    dir: []const u8 = "",
    started_ns: i128 = 0,
    started_real: i128 = 0,
    engine_rss_kib: i64 = 0,
    deadline_ns: ?i128 = null,
    kill_at: ?i128 = null,
    ended: ?process.Reaped = null,
    timed_out: bool = false,
    cancelled: bool = false,
    lost_service: ?[]const u8 = null,
    spawned: bool = false,
    unchanged: []bool = &.{},
    check: bool = false,
    undeclared: []const commands.Seen = &.{},
    reason: []const u8 = "",
    diagnostics: []const []const u8 = &.{},
    ready_ns: i128 = 0,
    wait_reason: ?[]const u8 = null,
    wait_since: i128 = 0,
    waits: std.ArrayList(Wait) = .empty,
    queued_s: f64 = 0,
    container_name: ?[]const u8 = null,
};

const Ended = struct {
    reaped: process.Reaped,
    real_ns: i128,
    wall_s: f64,
    counters: ?cgroup.Counters,
    end: schedule.End = .{},
    ok: bool = false,
    kind: ?workflow.Retry = null,
    reason: []const u8 = "",
    brief: []const u8 = "",
    released: bool = false,

    fn fail(self: *Ended, kind: ?workflow.Retry, reason: []const u8) void {
        self.ok = false;
        self.kind = kind;
        self.reason = reason;
    }

    fn cpu(self: *const Ended) f64 {
        return taskCpu(self.counters, self.reaped);
    }

    fn status(self: *const Ended, t: *const Task) []const u8 {
        return if (self.ok) "completed" else if (t.cancelled) "cancelled" else "failed";
    }
};

const Wait = struct { reason: []const u8, seconds: f64 };

const Listed = packed struct { woken: bool = false, active: bool = false, staged: bool = false, ready: bool = false };

fn topoOrder(pos: []const usize, x: usize, y: usize) std.math.Order {
    return std.math.order(pos[x], pos[y]);
}

const Version = struct {
    command: []const u8,
    container: ?[]const u8,
    image: ?[]const u8,
    file: []const u8,
    rule: usize = 0,
    pid: linux.pid_t = 0,
    started: bool = false,
    running: bool = false,
    exit_code: ?u32 = null,
    stopped: bool = false,
};

const TaskKeys = struct {
    tasks: []const Task,
    pub fn get(self: TaskKeys, p: usize) ?[]const u8 {
        return if (self.tasks[p].key) |k| k.key else null;
    }
};

const Guard = struct {
    pid: linux.pid_t,
    fd: sys.Fd,

    fn start(a: Allocator, envp: *const process.Vec, devnull: sys.Fd) !Guard {
        var pipe: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
        defer sys.close(pipe[0]);
        errdefer sys.close(pipe[1]);
        const exe = try sys.childExe(a);
        const argv = try process.Vec.init(a, &.{ "kanit", "__guard" });
        const spec: process.Spec = .{
            .path = exe.ptr,
            .argv = argv.items.ptr,
            .envp = envp.items.ptr,
            .cwd = "/",
            .stdin = pipe[0],
            .stdout = devnull,
            .stderr = 2,
        };
        return .{ .pid = try process.spawn(&spec), .fd = pipe[1] };
    }

    fn ended(self: Guard, pgid: linux.pid_t) void {
        process.note(self.fd, '-', pgid);
    }

    fn stop(self: Guard) void {
        sys.close(self.fd);
        if (self.pid == 0) return;
        var status: u32 = 0;
        _ = linux.wait4(self.pid, &status, 0, null);
    }
};

const Network = struct {
    pid: linux.pid_t,
    userns: sys.Fd,
    netns: sys.Fd,
    alive: sys.Fd,

    fn start(gpa: Allocator, a: Allocator, envp: *const process.Vec, run_cgroup: []const u8) !Network {
        var pipe: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
        defer sys.close(pipe[0]);
        var alive: [2]i32 = undefined;
        _ = sys.check(linux.pipe2(&alive, .{ .CLOEXEC = true })) catch |err| {
            sys.close(pipe[1]);
            return err;
        };
        defer sys.close(alive[0]);
        errdefer sys.close(alive[1]);
        const exe = try sys.childExe(a);
        const argv = try process.Vec.init(a, &.{ "kanit", "__netns", try std.fmt.allocPrint(a, "{s}/cgroup.kill", .{run_cgroup}) });
        const spec: process.Spec = .{
            .path = exe.ptr,
            .argv = argv.items.ptr,
            .envp = envp.items.ptr,
            .cwd = "/",
            .stdin = alive[0],
            .stdout = pipe[1],
            .stderr = 2,
        };
        const pid = process.spawn(&spec) catch |err| {
            sys.close(pipe[1]);
            return err;
        };
        sys.close(pipe[1]);
        var buf: [16]u8 = undefined;
        const n = sys.read(pipe[0], &buf) catch 0;
        errdefer {
            process.signalPid(pid, .KILL);
            var status: u32 = 0;
            _ = linux.wait4(pid, &status, 0, null);
        }
        if (n < 5 or !std.mem.startsWith(u8, buf[0..n], "ready")) return error.NetworkNotReady;
        const user_path = try std.fmt.allocPrint(gpa, "/proc/{d}/ns/user", .{pid});
        defer gpa.free(user_path);
        const net_path = try std.fmt.allocPrint(gpa, "/proc/{d}/ns/net", .{pid});
        defer gpa.free(net_path);
        const userns = try sys.openRead(gpa, user_path);
        errdefer sys.close(userns);
        return .{ .pid = pid, .userns = userns, .netns = try sys.openRead(gpa, net_path), .alive = alive[1] };
    }

    fn stop(self: Network) void {
        sys.close(self.userns);
        sys.close(self.netns);
        if (self.pid > 0) {
            process.signalPid(self.pid, .KILL);
            var status: u32 = 0;
            _ = linux.wait4(self.pid, &status, 0, null);
        }
        sys.close(self.alive);
    }
};

const HolderState = enum { idle, loading, ready, stopping, failed };

const Holder = struct {
    bytes: u64,
    mib: u64,
    reserve_mib: u64,
    measured: bool = true,
    writers: []const usize = &.{},
    users: u32 = 0,
    st: HolderState = .idle,
    pid: linux.pid_t = 0,
    pipe: sys.Fd = -1,
    cg: ?cgroup.Group = null,
    container_name: ?[]const u8 = null,
    stop_fd: sys.Fd = -1,
    starts: u32 = 0,
    served: u32 = 0,
    started_ns: i128 = 0,
    kill_at: ?i128 = null,
    failure: ?[]const u8 = null,
    failed_starts: u32 = 0,
    held: bool = false,
    ready_deadline: ?i128 = null,
    timed_out: bool = false,
};

pub fn defaultThreads(ceiling: cgroup.Ceiling) u32 {
    const cpus: u32 = @intCast(std.Thread.getCpuCount() catch 1);
    return @min(cpus, ceiling.threads orelse cpus);
}

pub fn defaultMemoryMib(gpa: Allocator, ceiling: cgroup.Ceiling) u64 {
    const machine = machineMemoryMib(gpa) orelse return @min(4096, ceiling.memory_mib orelse 4096);
    return @min(machine, ceiling.memory_mib orelse machine) * 3 / 4;
}

fn machineMemoryMib(gpa: Allocator) ?u64 {
    const text = sys.readFile(gpa, "/proc/meminfo") catch return null;
    defer gpa.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        var parts = std.mem.tokenizeScalar(u8, line[9..], ' ');
        const kib = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
        return kib / 1024;
    }
    return null;
}

const Engine = struct {
    gpa: Allocator,
    a: Allocator,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
    opts: Options,
    budget: schedule.Budget,
    disk_floor_mib: ?u64 = null,
    disk_free_mib: u64 = 0,
    disk_reserved_mib: u64 = 0,
    reads: ?commands.ReadWatch = null,
    reading: ?usize = null,
    read_seen: std.StringHashMapUnmanaged(void) = .empty,
    undeclared: u32 = 0,
    starts: u64 = 0,
    full_save: bool = false,

    tasks: []Task,
    holders: []Holder,
    usage: schedule.Usage = .{},
    group_needs: []const []const schedule.GroupNeed = &.{},
    group_reasons: []const []const u8 = &.{},
    priorities: []const i64 = &.{},
    ready_seq: []u64 = &.{},
    ready_counter: u64 = 0,
    topo_pos: []const usize = &.{},
    wake: std.PriorityQueue(usize, []const usize, topoOrder),
    by_pid: std.AutoHashMapUnmanaged(linux.pid_t, usize) = .empty,
    active: std.ArrayList(usize) = .empty,
    staged: std.ArrayList(usize) = .empty,
    ready_list: std.ArrayList(usize) = .empty,
    listed: []Listed = &.{},

    st: *state.State,
    ids: *state.Identities,
    cut: *state.Cutoff,
    events: *records.Events,
    journal: *records.Journal,
    launch_dir: []const u8,
    launch_id: []const u8,
    engine_id: []const u8,
    env_text: []const u8,
    env: *commands.Environment,
    envp: process.Vec,
    bash: [:0]const u8,
    devnull: sys.Fd,
    tree: ?cgroup.Tree,
    network: ?Network,
    guard: ?Guard = null,
    ranks: []const f64 = &.{},
    control_path: []const u8 = "",
    control_watch: sys.Fd = -1,
    control_offset: u64 = 0,
    control_skip: bool = false,
    podman: ?[]const u8 = null,
    containers_cg: ?cgroup.Group = null,
    images: std.StringHashMapUnmanaged([]const u8) = .empty,
    image_digests: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    rebuild: []const bool = &.{},
    planned: []const bool,
    extras: []const []const u8 = &.{},
    sigfd: sys.Fd,

    stopping: bool = false,
    ending: bool = false,
    interrupted: bool = false,
    interrupted_at: i128 = 0,
    signalled_at: ?i128 = null,
    fatal: ?[]const u8 = null,
    dirty: bool = false,
    pending_done: std.ArrayList([]const u8) = .empty,
    dead_services: std.ArrayList([]const u8) = .empty,
    pending_files: std.ArrayList([]const u8) = .empty,
    pending_envs: std.ArrayList([]const u8) = .empty,
    last_save_ns: i128 = 0,
    freed_ns: i128 = 0,
    next_sample_ns: i128 = 0,
    last_sample_ns: i128 = 0,
    last_cpu_us: ?u64 = null,
    page_path: ?[]const u8 = null,
    next_page_ns: i128 = 0,
    leftover_cgroups: std.ArrayList([]const u8) = .empty,
    helpers: std.ArrayList(linux.pid_t) = .empty,
    protects: std.ArrayList(struct { pid: linux.pid_t, mib: u64 }) = .empty,
    path_env: []const u8,
    folders: commands.Folders,
    came: []const bool = &.{},
    taken: usize = 0,
    finished: usize = 0,
    selected: usize = 0,
    previous_bytes: u64 = 0,
    versions: std.ArrayList(Version) = .empty,
    start_mono: i128 = 0,
    names: naming.Names,
    log: logging.Log,
    tally: Tally = .{},
    blocked_by: []usize = &.{},
    stop_cause: ?usize = null,
    next_beat_ns: i128 = 0,
    view_steps: std.ArrayList(logging.StepProgress) = .empty,
    view_running: std.ArrayList(logging.Running) = .empty,
    footer_text: std.Io.Writer.Allocating,
    ended_log: bool = false,
    latest_shown: []const u8 = "",
    dir_option: []const u8 = "",

    // --- The run log ---

    fn say(self: *Engine, word: logging.Word, i: usize, f: logging.Figures) void {
        self.log.emit(word, .{ .step = self.names.step[i], .sample = self.names.sample[i], .tool = self.names.tool[i] }, f);
    }

    fn figures(self: *Engine, i: usize, x: *const Ended) logging.Figures {
        const r = self.rule(i);
        return .{
            .took_s = x.wall_s,
            .used_mib = usedMib(r, &self.tasks[i], x.counters, x.reaped),
            .request_mib = self.tasks[i].memory_mib,
            .cores = if (x.wall_s >= 0.1) x.cpu() / x.wall_s else null,
            .threads = r.threads,
        };
    }

    fn request(self: *Engine, i: usize) logging.Figures {
        const r = self.rule(i);
        return .{ .request_mib = self.tasks[i].memory_mib, .threads = r.threads };
    }

    fn quoteStderr(self: *Engine, dir: []const u8, n: usize) bool {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const lines = records.lastLines(self.gpa, sa, std.fs.path.join(sa, &.{ dir, "stderr.log" }) catch return false, n, 1000);
        for (lines) |l| self.log.quoteLine(l);
        return lines.len > 0;
    }

    fn quoteDiagnostics(self: *Engine, dir: []const u8, kept: []const []const u8) bool {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var any = false;
        for (kept) |d| {
            const lines = records.lastLines(self.gpa, sa, std.fs.path.join(sa, &.{ dir, "diagnostics", d }) catch continue, 3, 1000);
            if (lines.len == 0) continue;
            self.log.quoteLine(std.fmt.allocPrint(sa, "{s}:", .{d}) catch continue);
            for (lines) |l| self.log.quoteLine(l);
            any = true;
        }
        return any;
    }

    fn hintLogs(self: *Engine, i: usize, dir: []const u8) void {
        const command = std.fmt.allocPrint(
            self.a,
            "kanit logs{s} {s}",
            .{ self.dir_option, naming.quoted(self.a, self.names.word[i]) catch return },
        ) catch return;
        var where: [4096]u8 = undefined;
        var latest: [4096]u8 = undefined;
        const real = std.fmt.bufPrint(&where, "{s}/", .{naming.shownPath(self.a, dir)}) catch "";
        const short = std.fmt.bufPrint(&latest, "{s}{s}/", .{ self.latest_shown, dir[self.launch_dir.len..] }) catch real;
        self.log.hintLine(command, real, short);
    }

    fn rootOf(self: *Engine, i: usize) ?usize {
        var fallback: ?usize = null;
        for (self.g.parents[i]) |p| switch (self.tasks[p].status) {
            .failed, .cancelled, .not_started => return p,
            .blocked => if (fallback == null) {
                fallback = self.blocked_by[p];
            },
            else => {},
        };
        return fallback;
    }

    fn rootText(self: *Engine, root: usize) []const u8 {
        return switch (self.tasks[root].status) {
            .failed => "failed",
            .cancelled => "was stopped",
            else => "did not start",
        };
    }

    fn setStatus(self: *Engine, i: usize, new: Status) void {
        const t = &self.tasks[i];
        const old = t.status;
        t.status = new;
        if (old == new or !self.mask[i]) return;
        self.tally.status[@intFromEnum(old)] -= 1;
        self.tally.status[@intFromEnum(new)] += 1;
        const c = &self.tally.status;
        self.log.done = c[@intFromEnum(Status.completed)] + c[@intFromEnum(Status.reused)];
        self.tally.steps[self.names.step_of[i]].move(old, new);
        if (self.names.sample_of[i]) |k| self.tally.samples[k].move(old, new);
        self.log.footer_dirty = true;
    }

    fn progressNow(self: *Engine) logging.Progress {
        const c = &self.tally.status;
        self.view_steps.clearRetainingCapacity();
        self.view_steps.ensureTotalCapacity(self.gpa, self.tally.steps.len) catch {};
        for (self.tally.steps, self.names.steps) |g, st| {
            if (g.selected == 0) continue;
            self.view_steps.appendAssumeCapacity(.{
                .name = st.name,
                .tool = st.tool orelse "",
                .selected = g.selected,
                .done = g.completed + g.reused,
                .failed = g.failed,
                .blocked = g.blocked,
                .stopped = g.cancelled + g.not_started,
                .running = g.running,
                .ended = g.ended() == g.selected,
            });
        }
        self.view_running.clearRetainingCapacity();
        const now = sys.monoNs();
        for (self.active.items) |i| {
            const t = self.tasks[i];
            if (t.status != .running) continue;
            self.view_running.append(self.gpa, .{ .word = self.names.word[i], .seconds = units.seconds(now - t.started_ns) }) catch {};
        }
        std.mem.sort(logging.Running, self.view_running.items, {}, struct {
            fn longer(_: void, x: logging.Running, y: logging.Running) bool {
                return x.seconds > y.seconds;
            }
        }.longer);
        return .{
            .selected = self.selected,
            .done = c[@intFromEnum(Status.completed)] + c[@intFromEnum(Status.reused)],
            .running = c[@intFromEnum(Status.running)] + c[@intFromEnum(Status.staging)],
            .failed = c[@intFromEnum(Status.failed)],
            .blocked = c[@intFromEnum(Status.blocked)],
            .cancelled = c[@intFromEnum(Status.cancelled)] + c[@intFromEnum(Status.not_started)],
            .elapsed_s = units.seconds(now - self.start_mono),
            .steps = self.view_steps.items,
            .grouped = self.view_steps.items.len < self.selected or self.names.samples.len > 0,
            .running_list = self.view_running.items,
        };
    }

    fn tick(self: *Engine, force: bool) void {
        const now = sys.monoNs();
        if (now >= self.next_beat_ns) {
            self.next_beat_ns = now + logging.heartbeat_ns;
            self.log.beat(self.progressNow());
        }
        var footer: ?[]const u8 = null;
        var lines: usize = 0;
        if (self.log.terminal()) |s| if (!self.ended_log and (force or self.log.footerDue(now) or s.pending.items.len > 0)) {
            const size = sys.terminalSize(2);
            s.style.cols = size.cols;
            s.style.rows = size.rows;
            self.footer_text.clearRetainingCapacity();
            lines = logging.footer(&self.footer_text.writer, s.style, self.progressNow()) catch 0;
            footer = self.footer_text.written();
        };
        self.log.flush(now, force, footer, lines);
    }

    fn endLog(self: *Engine) void {
        self.ended_log = true;
        self.log.flush(sys.monoNs(), true, null, 0);
    }

    fn rule(self: *Engine, i: usize) *const workflow.Rule {
        return &self.wf.rules[i];
    }

    // --- Readiness and reuse ---

    fn wakeTask(self: *Engine, i: usize) void {
        if (self.listed[i].woken) return;
        self.listed[i].woken = true;
        self.wake.push(self.gpa, i) catch unreachable;
    }

    fn settled(self: *Engine, i: usize) void {
        for (self.g.children[i]) |c| self.wakeTask(c);
    }

    fn listActive(self: *Engine, i: usize) void {
        if (self.listed[i].active) return;
        self.listed[i].active = true;
        self.active.appendAssumeCapacity(i);
    }

    fn listStaged(self: *Engine, i: usize) void {
        if (self.listed[i].staged) return;
        self.listed[i].staged = true;
        self.staged.appendAssumeCapacity(i);
    }

    fn listReady(self: *Engine, i: usize) void {
        if (self.listed[i].ready) return;
        self.listed[i].ready = true;
        self.ready_list.appendAssumeCapacity(i);
    }

    fn keepListed(self: *Engine, list: *std.ArrayList(usize), status: Status, comptime flag: []const u8) void {
        var kept: usize = 0;
        for (list.items) |i| {
            if (self.tasks[i].status == status) {
                list.items[kept] = i;
                kept += 1;
            } else @field(self.listed[i], flag) = false;
        }
        list.shrinkRetainingCapacity(kept);
    }

    fn updateReadiness(self: *Engine) !void {
        const Cause = struct { root: ?usize, first: usize, count: usize };
        var causes: std.ArrayList(Cause) = .empty;
        defer causes.deinit(self.gpa);
        while (self.wake.pop()) |i| {
            self.listed[i].woken = false;
            const t = &self.tasks[i];
            if (t.status != .pending) continue;
            switch (schedule.parents(self.tasks, self.g.parents[i])) {
                .blocked => {
                    const root = self.rootOf(i);
                    self.blocked_by[i] = root orelse i;
                    self.setStatus(i, .blocked);
                    t.reason = "it needs a rule that did not complete";
                    self.finished += 1;
                    self.settled(i);
                    self.events.emit("task_blocked", .{ .rule = self.rule(i).name });
                    for (causes.items) |*c| {
                        if (c.root == root) {
                            c.count += 1;
                            break;
                        }
                    } else try causes.append(self.gpa, .{ .root = root, .first = i, .count = 1 });
                },
                .waiting => {},
                .ready => if (!self.stopping) try self.makeReady(i),
            }
        }
        for (causes.items) |c| {
            const w = self.log.text();
            if (c.root) |r|
                w.print("after {s} {s}", .{ self.names.word[r], self.rootText(r) }) catch {}
            else
                w.writeAll("after a rule it needs did not complete") catch {};
            if (c.count > 1) {
                w.writeAll(", with ") catch {};
                logging.thousands(w, c.count - 1) catch {};
                w.print(" more {s}", .{if (c.count == 2) "rule" else "rules"}) catch {};
            }
            self.say(.blocked, c.first, .{});
        }
    }

    fn guardFd(self: *const Engine) sys.Fd {
        return if (self.guard) |gd| gd.fd else -1;
    }

    fn neededAgain(self: *Engine, i: usize) !bool {
        if (self.st.data.removed.map.count() == 0) return false;
        for (self.rule(i).output_abs) |o| {
            if (!self.st.data.removed.map.contains(o) or sys.exists(self.gpa, o)) continue;
            for (self.g.children[i]) |c| {
                if (!self.mask[c]) continue;
                const reads_it = for (self.rule(c).input_abs) |in| {
                    if (std.mem.eql(u8, in, o)) break true;
                } else false;
                if (reads_it and try self.mayRun(c, i)) return true;
            }
        }
        return false;
    }

    fn keyOf(
        self: *Engine,
        a: Allocator,
        ids: *state.Identities,
        cut: *const state.Cutoff,
        i: usize,
        env_text: []const u8,
        missing: *?[]const u8,
    ) !?state.Key {
        const keys: TaskKeys = .{ .tasks = self.tasks };
        return state.ruleKey(a, ids, self.wf, self.g.parents[i], i, self.st, cut, keys, env_text, self.engine_id, self.extras[i], missing);
    }

    fn failInput(self: *Engine, i: usize, reason: []const u8, shown: []const u8) void {
        self.setStatus(i, .failed);
        self.tasks[i].reason = reason;
        self.finished += 1;
        self.settled(i);
        self.events.emit("task_failed", .{ .rule = self.rule(i).name, .attempt = @as(?u32, null), .reason = reason });
        self.log.text().writeAll(shown) catch {};
        self.say(.failed, i, .{});
        self.stopAfter(i);
    }

    fn reuse(self: *Engine, i: usize, e: state.Entry) !void {
        if (!self.st.data.envs.map.contains(e.env)) {
            const sa = self.st.allocator();
            try self.st.data.envs.map.put(sa, try sa.dupe(u8, e.env), try sa.dupe(u8, self.env_text));
            try self.pending_envs.append(self.gpa, e.env);
            self.dirty = true;
        }
        self.setStatus(i, .reused);
        self.finished += 1;
        self.settled(i);
        if (self.came.len == 0 or !self.came[i]) return self.events.emit("task_reused", .{ .rule = self.rule(i).name });
        self.taken += 1;
        self.events.emit("task_reused", .{ .rule = self.rule(i).name, .taken = true });
    }

    fn mayRun(self: *Engine, i: usize, reused: usize) anyerror!bool {
        if (!self.planned[i]) return false;
        const r = self.rule(i);
        if (self.opts.forced(r.name)) return true;
        for (self.g.parents[i]) |p| {
            if (p != reused and self.planned[p] and self.tasks[p].status != .completed and self.tasks[p].status != .reused) return true;
        }
        const e = self.st.data.rules.map.get(r.name) orelse return true;
        var missing: ?[]const u8 = null;
        const found = self.keyOf(self.a, self.ids, self.cut, i, try self.env.of(self.st, r), &missing) catch |err|
            return if (err == error.Unreadable) true else err;
        const key = found orelse return true;
        return try state.reuseCheck(self.gpa, self.ids, &e, &key) != .reuse or try self.neededAgain(i);
    }

    fn makeReady(self: *Engine, i: usize) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        var missing: ?[]const u8 = null;
        const env_text = try self.env.of(self.st, r);
        const key = self.keyOf(self.a, self.ids, self.cut, i, env_text, &missing) catch |err|
            return if (err == error.Unreadable) self.failInput(i, self.ids.problem, self.ids.problem) else err;
        t.key = key orelse return self.failInput(
            i,
            try std.fmt.allocPrint(self.a, "missing input {s}", .{missing.?}),
            try std.fmt.allocPrint(self.a, "missing input {s}", .{naming.shownPath(self.a, missing.?)}),
        );
        const forced = self.opts.forced(r.name);
        const rebuilds = self.rebuild.len > 0 and self.rebuild[i];
        if (!rebuilds and (self.opts.check_reads or !forced)) if (self.st.data.rules.map.get(r.name)) |e| {
            if (try state.reuseCheck(self.gpa, self.ids, &e, &key.?) == .reuse and !try self.neededAgain(i)) {
                if (!forced) return self.reuse(i, e);
                t.check = !try commands.anyChanged(&self.folders, self.a, self.wf, self.g, i, e.attempt, e.finished);
            }
        };
        if (!t.check and !std.mem.eql(u8, env_text, self.env_text))
            t.key = try self.keyOf(self.a, self.ids, self.cut, i, self.env_text, &missing);
        self.setStatus(i, .ready);
        self.listReady(i);
        self.ready_counter += 1;
        self.ready_seq[i] = self.ready_counter;
        t.ready_ns = sys.monoNs();
    }

    // --- Admission ---

    fn reservedOf(self: *Engine, i: usize) u64 {
        return self.tasks[i].memory_mib + if (self.rule(i).container != null) schedule.container_client_mib else 0;
    }

    fn need(self: *Engine, i: usize) schedule.Need {
        const r = self.rule(i);
        return .{ .threads = r.threads, .memory_mib = self.reservedOf(i), .groups = self.group_needs[i] };
    }

    fn neverFits(self: *Engine, i: usize) ?[]const u8 {
        const r = self.rule(i);
        var mib = self.reservedOf(i);
        var largest: ?usize = null;
        for (r.shared_index) |hi| {
            mib += self.holders[hi].reserve_mib;
            if (largest == null or self.holders[hi].reserve_mib > self.holders[largest.?].reserve_mib) largest = hi;
        }
        if (!schedule.neverFits(self.budget, r.threads, mib)) return null;
        const part: []const u8 = if (largest) |hi|
            std.fmt.allocPrint(self.a, ", {d} MiB of it for shared input {s}", .{ self.holders[hi].reserve_mib, self.wf.shared[hi].name }) catch ""
        else
            "";
        return std.fmt.allocPrint(self.a, "it needs {d} {s} and {d} MiB{s}; the run allows {d} {s} and {d} MiB", .{
            r.threads,
            units.plural(r.threads, "thread", "threads"),
            mib,
            part,
            self.budget.threads,
            units.plural(self.budget.threads, "thread", "threads"),
            self.budget.memory_mib,
        }) catch "it needs more than the run allows";
    }

    fn blocker(self: *Engine, i: usize) ?[]const u8 {
        return self.blockerFreeing(i, 0);
    }

    fn blockerFreeing(self: *Engine, i: usize, freed_mib: u64) ?[]const u8 {
        var n = self.need(i);
        for (self.rule(i).shared_index) |hi| {
            const h = &self.holders[hi];
            if (!h.held) n.memory_mib += h.reserve_mib;
        }
        if (schedule.blocker(self.budget, self.usage, n, freed_mib)) |lack| return switch (lack) {
            .threads => "threads",
            .memory => "memory",
            .jobs => "jobs",
            .group => |gi| self.group_reasons[gi],
        };
        const floor = self.disk_floor_mib orelse return null;
        if (schedule.diskBlocks(self.disk_free_mib, self.disk_reserved_mib, floor, self.rule(i).disk_mib)) return "disk";
        return null;
    }

    fn refreshDisk(self: *Engine) void {
        if (self.disk_floor_mib == null) return;
        const s = sys.space(self.gpa, self.wf.root) catch return;
        self.disk_free_mib = s.free_mib;
    }

    fn setWait(self: *Engine, i: usize, reason: ?[]const u8) !void {
        const t = &self.tasks[i];
        if (t.wait_reason) |cur| {
            if (reason != null and std.mem.eql(u8, cur, reason.?)) return;
            try self.closeWait(t, cur);
        }
        t.wait_reason = reason;
        t.wait_since = sys.monoNs();
        if (reason) |why|
            self.events.emit("task_waiting", .{
                .rule = self.rule(i).name,
                .reason = why,
                .threads = self.rule(i).threads,
                .memory_mib = self.tasks[i].memory_mib,
            });
    }

    fn endWait(self: *Engine, i: usize) !void {
        const t = &self.tasks[i];
        if (t.wait_reason) |cur| if (budgetReason(cur) and self.freed_ns > t.wait_since) {
            const s = units.seconds(self.freed_ns - t.wait_since);
            try self.addWait(t, cur, s);
            t.wait_reason = "starting";
            t.wait_since = self.freed_ns;
        };
        try self.setWait(i, null);
    }

    fn closeWait(self: *Engine, t: *Task, reason: []const u8) !void {
        try self.addWait(t, reason, secondsSince(t.wait_since));
    }

    fn addWait(self: *Engine, t: *Task, reason: []const u8, s: f64) !void {
        for (t.waits.items) |*w| if (std.mem.eql(u8, w.reason, reason)) {
            w.seconds += s;
            return;
        };
        try t.waits.append(self.a, .{ .reason = reason, .seconds = s });
    }

    fn reserve(self: *Engine, i: usize, take: bool) void {
        const disk = self.rule(i).disk_mib;
        if (take) {
            self.usage.take(self.need(i));
            self.disk_reserved_mib += disk;
        } else {
            self.usage.give(self.need(i));
            self.disk_reserved_mib -|= disk;
            self.freed_ns = sys.monoNs();
        }
    }

    fn admit(self: *Engine) !void {
        if (self.stopping) return;
        if (self.reads != null) for (self.holders) |h| if (h.st == .stopping) return;
        self.refreshDisk();
        var ready: std.ArrayList(usize) = .empty;
        defer ready.deinit(self.gpa);
        self.keepListed(&self.ready_list, .ready, "ready");
        try ready.appendSlice(self.gpa, self.ready_list.items);
        if (ready.items.len > 1 and self.ranks.len == 0) try self.computeRanks();
        std.mem.sortUnstable(usize, ready.items, self.order(), schedule.Order.before);
        for (ready.items) |i| {
            if (self.stopping) break;
            if (try self.unmeasurable(i)) |why| {
                try self.setWait(i, null);
                self.endUnstarted(i, false, null, .failed, why);
                continue;
            }
            if (self.neverFits(i)) |why| {
                try self.setWait(i, null);
                self.endUnstarted(i, false, null, .failed, why);
                continue;
            }
            if (self.blocker(i)) |why| {
                const idle = self.idleMib(i);
                if (std.mem.eql(u8, why, "memory") and idle > 0 and self.blockerFreeing(i, idle) == null) self.releaseIdle(i);
                try self.setWait(i, why);
                continue;
            }
            self.reserve(i, true);
            self.setStatus(i, .staging);
            self.listStaged(i);
            const r = self.rule(i);
            var waiting = false;
            var failure: ?[]const u8 = null;
            for (r.shared_index) |hi| {
                const h = &self.holders[hi];
                if (!h.held) self.usage.memory_mib += h.reserve_mib;
                h.held = true;
                h.users += 1;
            }
            for (r.shared_index) |hi| {
                const h = &self.holders[hi];
                if (h.st == .failed and h.failure != null) failure = h.failure;
                if (h.st == .idle) try self.startHolderOrFail(hi);
                if (self.tasks[i].status != .staging) break;
                if (h.st != .ready) waiting = true;
            }
            if (self.tasks[i].status != .staging) continue;
            if (failure) |why| {
                try self.setWait(i, null);
                self.failStaged(i, why);
            } else if (waiting) {
                const name = for (r.shared_index) |hi| {
                    if (self.holders[hi].st != .ready) break self.wf.shared[hi].name;
                } else unreachable;
                try self.setWait(i, try std.fmt.allocPrint(self.a, "loading shared:{s}", .{name}));
            } else try self.start(i);
        }
    }

    fn computeRanks(self: *Engine) !void {
        const n = self.wf.rules.len;
        const steps = try self.a.alloc([]const u8, n);
        const walls = try self.a.alloc(f64, n);
        for (self.wf.rules, steps, walls) |r, *s, *w| {
            s.* = r.labels.step;
            w.* = if (self.st.data.rules.map.get(r.name)) |e| e.wall_s else 0;
        }
        self.ranks = try schedule.ranks(self.a, self.g.order, self.g.children, try schedule.estimates(self.a, steps, walls));
    }

    fn order(self: *Engine) schedule.Order {
        return .{ .priorities = self.priorities, .ranks = self.ranks, .ready_seq = self.ready_seq };
    }

    // --- Starting attempts ---

    fn start(self: *Engine, i: usize) !void {
        self.starts += 1;
        if (self.reads != null) {
            try self.checkReads();
            self.reads.?.forgetMade(self.gpa);
            self.reading = i;
        }
        self.prepareAndSpawn(i) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.failToStart(i, try std.fmt.allocPrint(self.a, "cannot prepare the attempt: {s}", .{sys.errorText(err)}));
        };
    }

    fn prepareAndSpawn(self: *Engine, i: usize) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();

        try self.openAttempt(i);
        const script = try self.writeRequest(sa, i);
        try self.journal.mark(self.gpa, "dispatch", r.name);
        if (try self.keepEarlier(sa, i)) |why| return self.failToStart(i, why);
        if (r.workdir_abs) |d| if (try self.prepareWorkdir(r, d)) |why| return self.failToStart(i, why);
        t.undeclared = try commands.undeclaredNow(&self.folders, self.a, self.wf, self.g, i);

        const out_fd = try sys.openWrite(self.gpa, try std.fmt.allocPrint(sa, "{s}/stdout.log", .{t.dir}), .truncate);
        defer sys.close(out_fd);
        const err_fd = try sys.openWrite(self.gpa, try std.fmt.allocPrint(sa, "{s}/stderr.log", .{t.dir}), .truncate);
        defer sys.close(err_fd);
        const procs = try self.limitAttempt(sa, i);
        defer if (procs >= 0) sys.close(procs);

        var spec = if (r.container) |img| try self.containerSpec(sa, i, img, script) else try self.shellSpec(sa, i, script);
        spec.stdin = self.devnull;
        spec.stdout = out_fd;
        spec.stderr = err_fd;
        spec.cgroup_procs = procs;
        spec.guard = self.guardFd();
        try self.by_pid.ensureUnusedCapacity(self.gpa, 1);
        t.pid = process.spawn(&spec) catch |err| {
            const why = try std.fmt.allocPrint(self.a, "cannot start: {s} ({s})", .{ sys.errorText(err), sys.errnoName() });
            return self.failToStart(i, why);
        };
        self.markStarted(i);
    }

    fn openAttempt(self: *Engine, i: usize) !void {
        const t = &self.tasks[i];
        t.attempts += 1;
        t.cg = null;
        t.anon_peak = null;
        t.stop_why = "cancelled";
        t.timed_out = false;
        t.cancelled = false;
        t.lost_service = null;
        t.spawned = false;
        t.kill_at = null;
        t.ended = null;
        t.container_name = null;
        t.dir = try std.fmt.allocPrint(self.a, "{s}/attempts/{s}/{d:0>3}", .{ self.launch_dir, self.rule(i).name, t.attempts });
        try sys.mkdirAll(self.gpa, t.dir);
        try sys.mkdirAll(self.gpa, try scratchOf(self.a, t.dir));
        try self.endWait(i);
        t.queued_s = secondsSince(t.ready_ns);
    }

    fn writeRequest(self: *Engine, sa: Allocator, i: usize) ![]const u8 {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const script = try std.fmt.allocPrint(sa, "{s}/command.sh", .{t.dir});
        const body = if (r.container != null)
            try container.script(sa, r.shell)
        else
            try std.fmt.allocPrint(sa, "#!/usr/bin/env bash\nset -euo pipefail\n{s}\n", .{r.shell});
        try sys.writeFile(self.gpa, script, body);
        try records.writeJsonNew(self.gpa, try std.fmt.allocPrint(sa, "{s}/request.json", .{t.dir}), .{
            .v = records.record_version,
            .rule = r.name,
            .attempt = t.attempts,
            .shell = r.shell,
            .threads = r.threads,
            .memory_mib = t.memory_mib,
            .groups = r.groups,
            .shared = r.shared,
            .input = r.input,
            .output = r.output,
            .timeout_s = self.timeoutOf(r),
        });
        return script;
    }

    fn keepEarlier(self: *Engine, sa: Allocator, i: usize) !?[]const u8 {
        const t = &self.tasks[i];
        const r = self.rule(i);
        t.unchanged = try self.a.alloc(bool, r.output_abs.len);
        @memset(t.unchanged, false);
        for (r.output_abs, r.output, 0..) |o, shown, k| {
            if (try sys.lstat(self.gpa, o)) |id| {
                t.unchanged[k] = try self.asRecorded(r.name, o);
                const prev = try std.fmt.allocPrint(sa, "{s}/previous", .{t.dir});
                try sys.mkdir(self.gpa, prev);
                const dest = try std.fmt.allocPrint(sa, "{s}/{d}-{s}", .{ prev, k, std.fs.path.basename(o) });
                sys.rename(self.gpa, o, dest) catch |err|
                    return try std.fmt.allocPrint(self.a, "cannot move its earlier output {s} into previous/: {s}", .{ shown, sys.errorText(err) });
                self.events.emit("output_preserved", .{ .rule = r.name, .path = shown, .moved_to = dest, .bytes = id.size });
                self.previous_bytes += id.size;
            }
            self.ids.forget(o);
            if (std.fs.path.dirname(o)) |d| try sys.mkdirAll(self.gpa, d);
        }
        return null;
    }

    fn limitAttempt(self: *Engine, sa: Allocator, i: usize) !sys.Fd {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const tree = self.tree orelse return -1;
        const name = try std.fmt.allocPrint(sa, "task-{d}-{d}", .{ i, t.attempts });
        t.cg = try cgroup.create(self.gpa, self.a, tree, name, .{
            .memory_bytes = t.memory_mib * 1024 * 1024,
            .threads = r.threads,
            .oom_group = true,
        });
        return (if (r.container != null) self.containers_cg.? else t.cg.?).openProcs();
    }

    fn containerSpec(self: *Engine, sa: Allocator, i: usize, image: []const u8, script: []const u8) !process.Spec {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const name = try std.fmt.allocPrint(self.a, "kanit-{s}-{d}-{d}", .{ self.launch_id, i, t.attempts });
        var shared_files: std.ArrayList([]const u8) = .empty;
        for (r.shared_index) |hi| if (self.wf.shared[hi].path_abs) |p| try shared_files.append(sa, p);
        const argv = try container.runArgv(sa, .{
            .podman = self.podman.?,
            .name = name,
            .image_id = self.images.get(image).?,
            .root = self.wf.root,
            .launch = self.launch_id,
            .cgroup_parent = if (t.cg) |cg| cg.path["/sys/fs/cgroup".len..] else null,
            .mounts = try container.mounts(sa, self.wf.root, r, shared_files.items, try scratchOf(sa, t.dir)),
            .env = try self.containerEnv(sa, &try ruleVars(sa, r, t.dir, t.memory_mib)),
            .ipc_service = self.serviceOf(r),
            .image_mounts = r.mounts,
            .workdir = r.workdir_abs,
            .script = script,
        });
        t.container_name = name;
        return .{
            .path = (try sa.dupeZ(u8, self.podman.?)).ptr,
            .argv = (try process.Vec.init(sa, argv)).items.ptr,
            .envp = self.envp.items.ptr,
            .cwd = (try sa.dupeZ(u8, r.workdir_abs orelse self.wf.root)).ptr,
        };
    }

    fn shellSpec(self: *Engine, sa: Allocator, i: usize, script: []const u8) !process.Spec {
        const t = &self.tasks[i];
        const r = self.rule(i);
        return .{
            .path = self.bash.ptr,
            .argv = (try process.Vec.init(sa, &.{ "bash", "-euo", "pipefail", script })).items.ptr,
            .envp = (try self.taskEnv(sa, r, t.dir, t.memory_mib)).items.ptr,
            .cwd = (try sa.dupeZ(u8, r.workdir_abs orelse self.wf.root)).ptr,
            .userns = if (self.network) |n| n.userns else -1,
            .netns = if (self.network) |n| n.netns else -1,
        };
    }

    fn markStarted(self: *Engine, i: usize) void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        t.spawned = true;
        self.setStatus(i, .running);
        self.listActive(i);
        self.by_pid.putAssumeCapacity(t.pid, i);
        self.queueVersion(i) catch {};
        for (r.shared_index) |hi| self.holders[hi].served += 1;
        t.started_ns = sys.monoNs();
        t.started_real = sys.realNs();
        t.engine_rss_kib = engineMaxRssKib();
        t.deadline_ns = schedule.deadline(t.started_ns, self.timeoutOf(r));
        self.events.emit("task_started", .{
            .rule = r.name,
            .attempt = t.attempts,
            .pid = t.pid,
            .cgroup = if (t.cg) |cg| cg.path else null,
            .directory = t.dir,
            .threads = r.threads,
            .memory_mib = t.memory_mib,
            .waited_s = t.queued_s,
            .shared = r.shared,
        });
        const w = self.log.text();
        if (t.max_attempts > 1) w.print("attempt {d} of {d}", .{ t.attempts, t.max_attempts }) catch {};
        if (t.queued_s >= 1) {
            w.writeAll(if (t.max_attempts > 1) ", waited " else "waited ") catch {};
            units.duration(w, t.queued_s) catch {};
        }
        self.say(.started, i, self.request(i));
    }

    fn timeoutOf(self: *Engine, r: *const workflow.Rule) ?u64 {
        return r.timeout_s orelse self.opts.timeout_s;
    }

    fn failToStart(self: *Engine, i: usize, reason: []const u8) void {
        self.reading = null;
        self.restorePrevious(i, false) catch {};
        const t = &self.tasks[i];
        if (schedule.retried(
            t.attempts,
            t.max_attempts,
            false,
            self.stopping,
            false,
            schedule.covers(self.rule(i).retry_on orelse self.opts.retry_on, null),
        )) {
            const r = self.rule(i);
            self.writeUnstartedRecord(i, t.attempts, .failed, reason);
            if (t.cg) |cg| cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
            t.cg = null;
            self.reserve(i, false);
            self.readyAgain(i);
            self.events.emit("task_finished", .{ .rule = r.name, .attempt = t.attempts, .status = "failed", .reason = reason });
            self.events.emit("task_retry", .{ .rule = r.name, .next_attempt = t.attempts + 1, .memory_mib = t.memory_mib });
            self.log.text().print("{s}, attempt {d} of {d}", .{ reason, t.attempts, t.max_attempts }) catch {};
            self.say(.retrying, i, self.request(i));
            return;
        }
        self.endUnstarted(i, true, t.attempts, .failed, reason);
    }

    fn writeUnstartedRecord(self: *Engine, i: usize, n: u32, status: Status, reason: []const u8) void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        if (t.dir.len == 0) return;
        records.writeJson(self.gpa, std.fmt.allocPrint(self.a, "{s}/record.json", .{t.dir}) catch return, .{
            .v = records.record_version,
            .rule = r.name,
            .attempt = n,
            .status = @tagName(status),
            .reason = reason,
            .started = @as(?[]const u8, null),
            .finished = records.timeText(self.a, sys.realNs()) catch "",
            .wall_s = @as(f64, 0),
            .request = .{
                .threads = r.threads,
                .memory_mib = self.tasks[i].memory_mib,
                .reserved_mib = self.reservedOf(i),
                .groups = r.groups,
                .shared = r.shared,
                .container = r.container,
            },
            .labels = r.labels,
            .outputs = &[_]state.Output{},
            .key = if (t.key) |k| k.key else null,
        }) catch {};
    }

    fn restorePrevious(self: *Engine, i: usize, checked: bool) !void {
        const r = self.rule(i);
        var first: ?anyerror = null;
        for (r.output_abs, r.output, 0..) |o, written, k| self.restoreOutput(i, k, o, written, checked) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (first == null) first = err;
        };
        const err = first orelse return;
        self.log.text().print(
            "cannot put its earlier outputs back from {s}/previous: {s}",
            .{ naming.shownPath(self.a, self.tasks[i].dir), sys.errorText(err) },
        ) catch {};
        self.say(.warning, i, .{});
    }

    fn restoreOutput(self: *Engine, i: usize, k: usize, o: []const u8, written: []const u8, checked: bool) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const name = try std.fmt.allocPrint(self.a, "{d}-{s}", .{ k, std.fs.path.basename(o) });
        const prev = try std.fs.path.join(self.a, &.{ t.dir, "previous", name });
        const kept = try sys.lstat(self.gpa, prev);
        if (kept != null or t.spawned) if (try sys.lstat(self.gpa, o)) |left| left: {
            const failed_dir = try std.fs.path.join(self.a, &.{ t.dir, "failed" });
            const dest = try std.fs.path.join(self.a, &.{ failed_dir, name });
            if (checked) {
                try sys.unlink(self.gpa, o);
                break :left;
            }
            sys.mkdir(self.gpa, failed_dir) catch |err| if (err != error.PathAlreadyExists) return err;
            try sys.rename(self.gpa, o, dest);
            self.ids.forget(o);
            self.events.emit("output_failed", .{ .rule = r.name, .path = written, .moved_to = dest, .bytes = left.size });
        };
        const kept_id = kept orelse return;
        try putBack(self.gpa, prev, o);
        self.ids.forget(o);
        self.previous_bytes -|= kept_id.size;
        self.events.emit("output_restored", .{ .rule = r.name, .path = written, .moved_from = prev, .bytes = kept_id.size });
        if (!t.unchanged[k]) return;
        const was = recordedOutput(self.st, r.name, o) orelse return;
        if (self.st.data.restored) |*m| _ = m.map.swapRemove(o);
        const id = (try self.ids.get(o)) orelse return;
        self.ids.forget(o);
        const sa = self.st.allocator();
        if (self.st.data.restored == null) self.st.data.restored = .{};
        try self.st.data.restored.?.map.put(sa, try sa.dupe(u8, o), .{ .id = try sa.dupe(u8, id), .was = was });
        self.full_save = true;
        self.dirty = true;
    }

    fn asRecorded(self: *Engine, name: []const u8, path: []const u8) !bool {
        const was = recordedOutput(self.st, name, path) orelse return false;
        self.ids.forget(path);
        return std.mem.eql(u8, was, (try self.ids.get(path)) orelse return false);
    }

    fn recordedOutput(st: *const state.State, name: []const u8, path: []const u8) ?[]const u8 {
        const e = st.data.rules.map.get(name) orelse return null;
        for (e.outputs) |out| if (std.mem.eql(u8, out.path, path)) return out.id;
        return null;
    }

    fn endUnstarted(self: *Engine, i: usize, admitted: bool, attempt: ?u32, status: Status, reason: []const u8) void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        if (t.cg) |cg| cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
        t.cg = null;
        if (admitted) {
            self.reserve(i, false);
            self.releaseShared(i);
        }
        self.setStatus(i, status);
        t.reason = reason;
        self.finished += 1;
        self.settled(i);
        if (attempt) |n| self.writeUnstartedRecord(i, n, status, reason);
        if (status == .failed) {
            self.events.emit("task_failed", .{ .rule = r.name, .attempt = attempt, .reason = reason });
            self.log.text().writeAll(reason) catch {};
            self.say(.failed, i, .{});
            self.stopAfter(i);
        } else {
            self.events.emit("task_finished", .{ .rule = r.name, .attempt = attempt, .status = "cancelled", .reason = reason });
            self.stopDetail(self.log.text(), reason);
            self.say(.cancelled, i, .{});
        }
    }

    fn prepareWorkdir(self: *Engine, r: *const workflow.Rule, dir: []const u8) !?[]const u8 {
        sys.mkdirAll(self.gpa, dir) catch |err|
            return try std.fmt.allocPrint(self.a, "cannot make workdir {s}: {s}", .{ r.workdir.?, sys.errorText(err) });
        for (r.links) |l| {
            const path = try std.fs.path.join(self.a, &.{ dir, l.name });
            if (try sys.lstat(self.gpa, path)) |id| {
                if (id.mode & 0o170000 != 0o120000)
                    return try std.fmt.allocPrint(
                        self.a,
                        "link {s} in workdir {s} would replace a file that is not a link",
                        .{ l.name, r.workdir.? },
                    );
                _ = try sys.check(linux.unlinkat(linux.AT.FDCWD, try self.a.dupeZ(u8, path), 0));
            }
            _ = sys.check(linux.symlinkat(try self.a.dupeZ(u8, l.target_abs), linux.AT.FDCWD, try self.a.dupeZ(u8, path))) catch |err|
                return try std.fmt.allocPrint(self.a, "cannot make link {s}: {s}", .{ l.name, sys.errorText(err) });
        }
        return null;
    }

    fn containerEnv(self: *Engine, a: Allocator, extra: []const []const u8) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (self.envp.items) |e| {
            const kv = std.mem.span(e.?);
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const name = kv[0..eq];
            const keyed = for (state.keyed_env) |k| {
                if (std.mem.eql(u8, k, "PATH")) continue;
                if (std.mem.eql(u8, k, name)) break true;
            } else false;
            const passed = for (self.opts.pass_env) |k| {
                if (std.mem.eql(u8, k, name)) break true;
            } else false;
            if (passed) try list.append(a, name) else if (keyed) try list.append(a, kv);
        }
        try list.appendSlice(a, extra);
        return list.items;
    }

    fn taskEnv(self: *Engine, a: Allocator, r: *const workflow.Rule, dir: []const u8, memory_mib: u64) !process.Vec {
        var list: std.ArrayList([]const u8) = .empty;
        for (self.envp.items) |e| try list.append(a, std.mem.span(e.?));
        try list.appendSlice(a, &try ruleVars(a, r, dir, memory_mib));
        return process.Vec.init(a, list.items);
    }

    fn ruleVars(a: Allocator, r: *const workflow.Rule, dir: []const u8, memory_mib: u64) ![5][]const u8 {
        return .{
            try std.fmt.allocPrint(a, "KANIT_RULE={s}", .{r.name}),
            try std.fmt.allocPrint(a, "KANIT_ATTEMPT_DIR={s}", .{dir}),
            try std.fmt.allocPrint(a, "KANIT_THREADS={d}", .{r.threads}),
            try std.fmt.allocPrint(a, "KANIT_MEMORY_MIB={d}", .{memory_mib}),
            try std.fmt.allocPrint(a, "KANIT_SCRATCH={s}", .{try scratchOf(a, dir)}),
        };
    }

    // --- Shared input holders ---

    fn unmeasurable(self: *Engine, i: usize) !?[]const u8 {
        var grew = false;
        for (self.rule(i).shared_index) |hi| {
            const h = &self.holders[hi];
            if (h.measured or h.held) continue;
            var why: []const u8 = "";
            const size = schedule.mappedSize(self.gpa, self.a, self.wf.shared[hi], &why) catch |err| switch (err) {
                error.Unmeasurable => {
                    if (grew) self.protectShared();
                    return why;
                },
                else => return err,
            };
            grew = grew or size.mib != h.mib;
            h.bytes = size.bytes;
            h.mib = size.mib;
            h.reserve_mib = size.reserve_mib;
            h.measured = true;
        }
        if (grew) self.protectShared();
        return null;
    }

    fn protectShared(self: *Engine) void {
        const tree = self.tree orelse return;
        var mib: u64 = 0;
        for (self.holders) |h| mib += h.mib;
        const argv = protectArgv(self.gpa, self.a, tree, mib, self.path_env) orelse return;
        const spec: process.Spec = .{
            .path = (self.a.dupeZ(u8, argv[0]) catch return).ptr,
            .argv = (process.Vec.init(self.a, argv) catch return).items.ptr,
            .envp = self.envp.items.ptr,
            .cwd = "/",
            .stdin = self.devnull,
            .stdout = self.devnull,
            .stderr = self.devnull,
        };
        const pid = process.spawn(&spec) catch return;
        self.protects.append(self.gpa, .{ .pid = pid, .mib = mib }) catch return self.helper(pid);
    }

    fn protected(self: *Engine, rp: process.Reaped) bool {
        for (self.protects.items, 0..) |p, k| if (p.pid == rp.pid) {
            self.events.emit("memory_protected", .{ .memory_low_mib = p.mib, .ok = rp.exitCode() == @as(?u8, 0) });
            _ = self.protects.swapRemove(k);
            return true;
        };
        return false;
    }

    fn startHolder(self: *Engine, hi: usize) !void {
        self.holders[hi].starts += 1;
        self.holders[hi].started_ns = sys.monoNs();
        if (self.wf.shared[hi].isService()) return self.startService(hi);
        const h = &self.holders[hi];
        const s = self.wf.shared[hi];
        const argv = try process.Vec.init(self.a, &.{ "kanit", "__hold", s.path_abs.? });
        const exe = try sys.childExe(self.a);

        var pipe: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
        defer sys.close(pipe[1]);
        errdefer sys.close(pipe[0]);
        var procs: sys.Fd = -1;
        errdefer if (h.cg) |cg| {
            cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
            h.cg = null;
        };
        if (self.tree) |tree| {
            h.cg = try cgroup.create(self.gpa, self.a, tree, try std.fmt.allocPrint(self.a, "shared-{s}-{d}", .{ s.name, h.starts }), .{});
            procs = try h.cg.?.openProcs();
        }
        defer if (procs >= 0) sys.close(procs);
        const spec: process.Spec = .{
            .path = exe.ptr,
            .argv = argv.items.ptr,
            .envp = self.envp.items.ptr,
            .cwd = "/",
            .stdin = self.devnull,
            .stdout = pipe[1],
            .stderr = 2,
            .cgroup_procs = procs,
            .guard = self.guardFd(),
        };
        h.pid = try process.spawn(&spec);
        h.pipe = pipe[0];
        h.st = .loading;
        self.events.emit("shared_loading", .{
            .name = s.name,
            .path = s.path,
            .bytes = h.bytes,
            .pid = h.pid,
            .cgroup = if (h.cg) |cg| cg.path else null,
        });
        self.log.text().writeAll("loading") catch {};
        self.log.emit(.shared, .{ .step = s.name }, .{ .request_mib = h.mib });
    }

    fn startService(self: *Engine, hi: usize) !void {
        const h = &self.holders[hi];
        const s = self.wf.shared[hi];
        const dir = try std.fmt.allocPrint(self.a, "{s}/shared", .{self.launch_dir});
        try sys.mkdirAll(self.gpa, dir);
        const script = try std.fmt.allocPrint(self.a, "{s}/{s}-{d}.sh", .{ dir, s.name, h.starts });
        try sys.writeFile(self.gpa, script, try container.serviceScript(self.a, s.command.?));
        const log_fd = try sys.openWrite(self.gpa, try std.fmt.allocPrint(self.a, "{s}/{s}-{d}.stderr.log", .{ dir, s.name, h.starts }), .truncate);
        defer sys.close(log_fd);
        const fifo = try std.fmt.allocPrint(self.a, "{s}/{s}-{d}.stop", .{ dir, s.name, h.starts });
        const stop_fd = try sys.openFifo(self.gpa, fifo);
        errdefer sys.close(stop_fd);

        var procs: sys.Fd = -1;
        errdefer if (h.cg) |cg| {
            cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
            h.cg = null;
        };
        if (self.tree) |tree| {
            h.cg = try cgroup.create(
                self.gpa,
                self.a,
                tree,
                try std.fmt.allocPrint(self.a, "shared-{s}-{d}", .{ s.name, h.starts }),
                .{ .memory_bytes = h.mib * 1024 * 1024, .oom_group = true },
            );
            procs = try self.containers_cg.?.openProcs();
        }
        defer if (procs >= 0) sys.close(procs);
        const name = try std.fmt.allocPrint(self.a, "kanit-{s}-shared-{s}-{d}", .{ self.launch_id, s.name, h.starts });
        var ro: std.ArrayList(container.Mount) = .empty;
        try ro.append(self.a, .{ .dir = self.wf.root, .write = false });
        if (s.path_abs) |pth| if (!workflow.within(self.wf.root, pth)) try ro.append(self.a, .{ .dir = pth, .write = false });
        const argv = try container.runArgv(self.a, .{
            .podman = self.podman.?,
            .name = name,
            .image_id = self.images.get(s.container.?).?,
            .root = self.wf.root,
            .launch = self.launch_id,
            .cgroup_parent = if (h.cg) |cg| cg.path["/sys/fs/cgroup".len..] else null,
            .mounts = ro.items,
            .env = try self.containerEnv(self.a, &.{
                try std.fmt.allocPrint(self.a, "KANIT_SHARED={s}", .{s.name}),
                try std.fmt.allocPrint(self.a, "KANIT_MEMORY_MIB={d}", .{h.mib}),
                try std.fmt.allocPrint(self.a, "KANIT_SERVICE_STOP={s}", .{fifo}),
            }),
            .service = true,
            .image_mounts = s.mounts,
            .script = script,
        });

        var out: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&out, .{ .CLOEXEC = true }));
        defer sys.close(out[1]);
        errdefer sys.close(out[0]);
        const spec: process.Spec = .{
            .path = (try self.a.dupeZ(u8, self.podman.?)).ptr,
            .argv = (try process.Vec.init(self.a, argv)).items.ptr,
            .envp = self.envp.items.ptr,
            .cwd = "/",
            .stdin = self.devnull,
            .stdout = out[1],
            .stderr = log_fd,
            .cgroup_procs = procs,
            .guard = self.guardFd(),
        };
        h.pid = try process.spawn(&spec);
        h.pipe = out[0];
        h.stop_fd = stop_fd;
        h.container_name = name;
        h.st = .loading;
        h.timed_out = false;
        h.ready_deadline = if (s.timeout_s) |t| sys.monoNs() + @as(i128, t) * std.time.ns_per_s else null;
        self.events.emit("shared_loading", .{
            .name = s.name,
            .container = name,
            .memory_mib = h.mib,
            .reserved_mib = h.reserve_mib,
            .pid = h.pid,
            .cgroup = if (h.cg) |cg| cg.path else null,
        });
        self.log.text().writeAll("starting the service") catch {};
        self.log.emit(.shared, .{ .step = s.name }, .{ .request_mib = h.mib });
    }

    fn stopHolder(self: *Engine, h: *Holder) void {
        const loading = h.st == .loading;
        h.st = .stopping;
        if (h.stop_fd >= 0) {
            sys.close(h.stop_fd);
            h.stop_fd = -1;
        }
        if (h.container_name) |name| {
            if (loading) self.helper(container.stopAsync(self.a, self.podman.?, name, self.opts.grace_s, &self.envp, self.devnull));
        } else process.signalPid(h.pid, .TERM);
        h.kill_at = sys.monoNs() + (@as(i128, self.opts.grace_s) + 10) * std.time.ns_per_s;
    }

    fn holderReady(self: *Engine, hi: usize) !void {
        const h = &self.holders[hi];
        var buf: [128]u8 = undefined;
        const n = sys.read(h.pipe, &buf) catch 0;
        sys.close(h.pipe);
        h.pipe = -1;
        if (h.timed_out or h.st == .stopping) return;
        h.ready_deadline = null;
        if (n == 0 or !std.mem.startsWith(u8, buf[0..n], "ready")) {
            if (h.pid > 0) self.stopHolder(h);
            h.st = .failed;
            return;
        }
        h.st = .ready;
        const file = if (h.cg) |cg| cg.stat("file") else null;
        self.events.emit("shared_loaded", .{ .name = self.wf.shared[hi].name, .bytes = h.bytes, .holder_file_bytes = file });
        self.log.text().writeAll("ready") catch {};
        self.log.emit(.shared, .{ .step = self.wf.shared[hi].name }, .{ .took_s = secondsSince(h.started_ns) });
        for (self.tasks, 0..) |*t, i| {
            if (t.status != .staging) continue;
            if (self.sharedReady(i)) try self.start(i);
        }
    }

    fn serviceOf(self: *Engine, r: *const workflow.Rule) ?[]const u8 {
        for (r.shared_index) |hi| {
            const h = self.holders[hi];
            if (h.container_name) |name| return name;
        }
        return null;
    }

    fn sharedReady(self: *Engine, i: usize) bool {
        for (self.rule(i).shared_index) |hi| if (self.holders[hi].st != .ready) return false;
        return true;
    }

    fn releaseShared(self: *Engine, i: usize) void {
        for (self.rule(i).shared_index) |hi| {
            const h = &self.holders[hi];
            h.users -= 1;
            if (h.users == 0 and (self.stopping or !self.holderNeeded(hi))) self.releaseHolder(hi);
        }
    }

    fn holderNeeded(self: *Engine, hi: usize) bool {
        for (self.tasks, 0..) |t, i| {
            if (t.status != .pending and t.status != .ready) continue;
            if (std.mem.indexOfScalar(usize, self.rule(i).shared_index, hi) != null) return true;
        }
        return false;
    }

    fn releaseHolder(self: *Engine, hi: usize) void {
        const h = &self.holders[hi];
        if (h.pid > 0 and (h.st == .loading or h.st == .ready)) {
            self.stopHolder(h);
        } else if (h.pid == 0 and h.held) {
            self.usage.memory_mib -= h.reserve_mib;
            self.freed_ns = sys.monoNs();
            h.held = false;
        }
    }

    fn idleMib(self: *Engine, i: usize) u64 {
        var mib: u64 = 0;
        for (self.holders, 0..) |h, hi| {
            if (h.users > 0 or !h.held or h.st == .stopping) continue;
            const uses = std.mem.indexOfScalar(usize, self.rule(i).shared_index, hi) != null;
            if (!uses) mib += h.reserve_mib;
        }
        return mib;
    }

    fn releaseIdle(self: *Engine, i: ?usize) void {
        for (self.holders, 0..) |h, hi| {
            if (h.users > 0 or !h.held or h.st == .stopping) continue;
            if (i) |ri| {
                const uses = std.mem.indexOfScalar(usize, self.rule(ri).shared_index, hi) != null;
                if (uses) continue;
            } else if (!self.stopping and self.holderNeeded(hi)) continue;
            self.releaseHolder(hi);
        }
    }

    fn holderExited(self: *Engine, hi: usize, reaped: process.Reaped) !void {
        const h = &self.holders[hi];
        const s = self.wf.shared[hi];
        const was = h.st;
        if (self.guard) |gd| gd.ended(h.pid);
        h.pid = 0;
        h.kill_at = null;
        for ([_]*sys.Fd{ &h.pipe, &h.stop_fd }) |fd| if (fd.* >= 0) {
            sys.close(fd.*);
            fd.* = -1;
        };
        var counters: ?cgroup.Counters = null;
        if (h.cg) |cg| {
            counters = cg.counters();
            cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
            h.cg = null;
        }
        const code = reaped.exitCode();
        if (h.container_name) |name| {
            if (code == null or code.? != 0) {
                self.helper(container.removeAsync(self.a, self.podman.?, name, &self.envp, self.devnull));
                try self.dead_services.append(self.a, name);
            }
            h.container_name = null;
        }
        const peak = if (counters) |c| c.memory_peak else null;
        if (h.held and h.users == 0) {
            self.usage.memory_mib -= h.reserve_mib;
            self.freed_ns = sys.monoNs();
            h.held = false;
        }
        if (was == .stopping) {
            h.st = .idle;
            self.events.emit("shared_released", .{
                .name = s.name,
                .memory_peak = peak,
                .cpu_s = taskCpu(counters, reaped),
                .users = h.served,
                .held_s = secondsSince(h.started_ns),
            });
            h.served = 0;
            if (h.users > 0) try self.startHolderOrFail(hi);
            return;
        }
        const lost = was == .ready and (h.users == 0 or !s.isService());
        h.st = if (lost) .idle else .failed;
        var why: []const u8 = "the holder ended";
        if (h.timed_out) {
            why = try std.fmt.allocPrint(self.a, "did not become ready within {d} s", .{s.timeout_s.?});
        } else if (counters != null and counters.?.oom_kill > 0) {
            why = try std.fmt.allocPrint(self.a, "out of memory: could not stay within its {d} MiB", .{h.mib});
        } else if (s.isService()) {
            const log = try std.fmt.allocPrint(self.a, "{s}/shared/{s}-{d}.stderr.log", .{ self.launch_dir, s.name, h.starts });
            const last = self.lastLine(log);
            const when = if (was == .ready) "after it was ready" else "before it was ready";
            why = if (code) |c|
                try std.fmt.allocPrint(self.a, "exited with status {d} {s}: {s}", .{ c, when, last })
            else
                try std.fmt.allocPrint(self.a, "killed by signal {d} {s}: {s}", .{ reaped.signal() orelse 0, when, last });
        }
        if (lost) {
            self.events.emit("shared_released", .{
                .name = s.name,
                .memory_peak = peak,
                .cpu_s = taskCpu(counters, reaped),
                .users = h.served,
                .held_s = secondsSince(h.started_ns),
                .reason = why,
            });
            h.served = 0;
            self.log.text().print("ended early, loads again for the next rule: {s}", .{why}) catch {};
            self.log.emit(.shared, .{ .step = s.name }, .{});
            const wanted = for (self.tasks, 0..) |t, i| {
                if (t.status == .staging and std.mem.indexOfScalar(usize, self.rule(i).shared_index, hi) != null) break true;
            } else false;
            if (wanted and !self.stopping) try self.startHolderOrFail(hi);
            return;
        }
        if (was != .ready and h.failed_starts < s.retries and h.users > 0 and !self.stopping) {
            h.failed_starts += 1;
            self.events.emit("shared_retry", .{ .name = s.name, .reason = why, .next_start = h.starts + 1 });
            self.log.text().print("restarting: {s}", .{why}) catch {};
            self.log.emit(.shared, .{ .step = s.name }, .{});
            try self.startHolderOrFail(hi);
            return;
        }
        try self.failHolder(hi, why, peak);
    }

    fn startHolderOrFail(self: *Engine, hi: usize) !void {
        self.startHolder(hi) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => try self.failHolder(hi, try std.fmt.allocPrint(self.a, "could not start: {s}", .{sys.errorText(err)}), null),
        };
    }

    fn failHolder(self: *Engine, hi: usize, why: []const u8, peak: ?u64) !void {
        const h = &self.holders[hi];
        const s = self.wf.shared[hi];
        h.st = .failed;
        h.failure = try std.fmt.allocPrint(self.a, "shared input {s} could not be loaded: {s}", .{ s.name, why });
        self.events.emit("shared_failed", .{ .name = s.name, .reason = why, .memory_peak = peak });
        self.log.text().print("failed: {s}", .{why}) catch {};
        self.log.emit(.shared, .{ .step = s.name }, .{});
        const lost = try std.fmt.allocPrint(self.a, "shared service {s} failed while the rule used it: {s}", .{ s.name, why });
        for (self.tasks, 0..) |*t, i| {
            if (std.mem.indexOfScalar(usize, self.rule(i).shared_index, hi) == null) continue;
            if (t.status == .staging) self.failStaged(i, h.failure.?);
            if (t.status == .running and s.isService() and t.lost_service == null) {
                t.lost_service = lost;
                self.terminate(t, @as(i128, self.opts.grace_s) * std.time.ns_per_s);
                self.events.emit("task_cancelling", .{ .rule = self.rule(i).name });
            }
        }
    }

    fn failStaged(self: *Engine, i: usize, reason: []const u8) void {
        self.endUnstarted(i, true, null, .failed, reason);
    }

    // --- Finishing attempts ---

    fn finish(self: *Engine, i: usize, reaped: process.Reaped) !void {
        const t = &self.tasks[i];
        if (self.guard) |guard| guard.ended(t.pid);
        var x: Ended = .{ .reaped = reaped, .real_ns = sys.realNs(), .wall_s = secondsSince(t.started_ns), .counters = self.leaveCgroup(t) };
        self.reserve(i, false);
        errdefer if (!x.released) {
            self.setStatus(i, .failed);
            t.reason = "the engine could not record the attempt";
            self.releaseShared(i);
            self.finished += 1;
            self.settled(i);
        };
        try self.judge(i, &x);
        const checked = x.ok and t.check;
        const outputs = if (x.ok and !checked) try self.outputsOf(i) else &.{};
        try self.writeRecord(i, &x, outputs, checked);
        if (!x.ok) return self.endWithout(i, &x);

        self.setStatus(i, .completed);
        if (checked) try self.restorePrevious(i, true);
        for (self.holders) |*h| if (std.mem.indexOfScalar(usize, h.writers, i) != null) {
            h.measured = false;
        };
        self.settled(i);
        self.releaseShared(i);
        x.released = true;
        if (!checked) try self.keepResult(i, &x, outputs);
        self.dirty = true;
        try self.pending_done.append(self.gpa, self.rule(i).name);
        self.finished += 1;
        self.events.emit("task_finished", .{
            .rule = self.rule(i).name,
            .attempt = t.attempts,
            .status = "completed",
            .wall_s = x.wall_s,
            .cpu_s = x.cpu(),
            .maxrss_kib = reaped.usage.maxrss,
            .memory_peak = if (x.counters) |c| c.memory_peak else null,
        });
        if (checked) self.log.text().writeAll("checked; its earlier outputs are back") catch {};
        if (!checked and t.attempts > 1) self.log.text().print("after {d} attempts", .{t.attempts}) catch {};
        self.say(.completed, i, self.figures(i, &x));
    }

    fn leaveCgroup(self: *Engine, t: *Task) ?cgroup.Counters {
        const cg = t.cg orelse {
            process.signalGroup(t.pid, .KILL);
            return null;
        };
        var counters = cg.counters();
        counters.anon_peak = t.anon_peak;
        cgroup.remove(self.gpa, cg) catch self.leftover_cgroups.append(self.gpa, cg.path) catch {};
        t.cg = null;
        return counters;
    }

    fn judge(self: *Engine, i: usize, x: *Ended) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const code = x.reaped.exitCode();
        const container_failed = r.container != null and code != null and code.? != 0;
        const stderr_log = try std.fs.path.join(self.a, &.{ t.dir, "stderr.log" });
        x.end = .{
            .lost_service = t.lost_service,
            .cancelled = t.cancelled,
            .stop_why = t.stop_why,
            .timed_out = t.timed_out,
            .timeout_s = self.timeoutOf(r) orelse 0,
            .oom_kills = if (x.counters) |c| c.oom_kill else 0,
            .memory_mib = t.memory_mib,
            .exit_code = code,
            .signal = x.reaped.signal(),
            .container = r.container != null,
            .last_line = if (container_failed) self.lastLine(stderr_log) else "",
        };
        const failure = try schedule.failure(self.a, x.end);
        var said: []const u8 = "";
        if (failure) |f| {
            x.fail(f.kind, f.reason);
            if (f.quote_stderr) said = try self.errorLine(stderr_log);
        } else try self.checkWritten(r, x);
        self.writeSideFiles(r, t, x) catch |err|
            x.fail(.output, try std.fmt.allocPrint(self.a, "cannot write its log or benchmark file: {s}", .{sys.errorText(err)}));
        t.diagnostics = if (!x.ok and !t.cancelled) self.keepDiagnostics(r, t.dir) catch &.{} else &.{};
        if (failure) |f| if (f.quote_stderr and said.len == 0) for (t.diagnostics) |d| {
            said = try self.errorLine(try std.fs.path.join(self.a, &.{ t.dir, "diagnostics", d }));
            if (said.len > 0) break;
        };
        x.brief = x.reason;
        if (said.len > 0) x.reason = try std.fmt.allocPrint(self.a, "{s}: {s}", .{ x.reason, said });
        if (t.container_name) |name| if (!x.ok)
            self.helper(container.removeAsync(self.a, self.podman.?, name, &self.envp, self.devnull));
    }

    fn checkWritten(self: *Engine, r: *const workflow.Rule, x: *Ended) !void {
        x.ok = true;
        for ([_]?[]const u8{ r.log_abs, r.benchmark_abs, r.workdir_abs }) |p| if (p) |path| self.ids.forget(path);
        for (r.output_abs, r.output) |o, written| {
            self.ids.forget(o);
            const id = (try sys.lstat(self.gpa, o)) orelse
                return x.fail(.output, try std.fmt.allocPrint(self.a, "exited 0 without output {s}", .{written}));
            if (!id.isReg())
                return x.fail(.output, try std.fmt.allocPrint(self.a, "exited 0, but its output {s} is not a regular file", .{written}));
        }
    }

    fn outputsOf(self: *Engine, i: usize) ![]const state.Output {
        const r = self.rule(i);
        const sa = self.st.allocator();
        const out = try sa.alloc(state.Output, r.output_abs.len);
        for (out, r.output_abs) |*x, o| x.* = .{
            .path = try sa.dupe(u8, o),
            .id = try sa.dupe(u8, (try self.ids.get(o)) orelse ""),
            .sha256 = if (r.cutoff) try sa.dupe(u8, &try sys.sha256File(self.gpa, o)) else null,
        };
        if (r.cutoff) try self.cut.record(self.a, i, out);
        return out;
    }

    fn writeRecord(self: *Engine, i: usize, x: *const Ended, outputs: []const state.Output, checked: bool) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        try records.writeJson(self.gpa, try std.fmt.allocPrint(self.a, "{s}/record.json", .{t.dir}), .{
            .v = records.record_version,
            .rule = r.name,
            .attempt = t.attempts,
            .status = x.status(t),
            .reason = if (checked) "its reads were checked, and its earlier outputs put back" else x.reason,
            .exit_code = x.reaped.exitCode(),
            .signal = x.reaped.signal(),
            .started = try records.timeText(self.a, t.started_real),
            .finished = try records.timeText(self.a, x.real_ns),
            .wall_s = x.wall_s,
            .cpu_s = x.cpu(),
            .cpu_source = if (cgroupCpu(x.counters) != null) "cgroup" else "rusage",
            .rusage = .{
                .cpu_s = x.reaped.cpuSeconds(),
                .maxrss_kib = x.reaped.usage.maxrss,
                .engine_maxrss_kib = t.engine_rss_kib,
            },
            .cgroup = x.counters,
            .request = .{
                .threads = r.threads,
                .memory_mib = t.memory_mib,
                .reserved_mib = self.reservedOf(i),
                .groups = r.groups,
                .shared = r.shared,
                .container = r.container,
            },
            .image = if (r.container) |img| self.images.get(img) else null,
            .image_digests = if (r.container) |img| self.image_digests.get(img) else null,
            .version = r.version,
            .labels = r.labels,
            .outputs = outputs,
            .diagnostics = t.diagnostics,
            .queue = .{ .waited_s = t.queued_s, .reasons = t.waits.items },
            .key = if (t.key) |k| k.key else null,
            .undeclared = if (x.ok) try commands.untouched(&self.folders, self.a, self.wf.root, t.undeclared) else &.{},
        });
    }

    fn keepResult(self: *Engine, i: usize, x: *const Ended, outputs: []const state.Output) !void {
        const t = &self.tasks[i];
        const r = self.rule(i);
        const k = t.key.?;
        const data = &self.st.data;
        const sa = self.st.allocator();
        const input_ids = try sa.alloc(state.InputId, k.input_ids.len);
        for (input_ids, k.input_ids) |*o, in| o.* = .{ .path = try sa.dupe(u8, in.path), .id = try sa.dupe(u8, in.id) };
        try data.rules.map.put(sa, try sa.dupe(u8, r.name), .{
            .key = try sa.dupe(u8, k.key),
            .command = try sa.dupe(u8, k.command),
            .env = try sa.dupe(u8, k.env),
            .request = try sa.dupe(u8, k.request),
            .writes = try sa.dupe(u8, k.writes),
            .inputs = try sa.dupe(u8, k.inputs),
            .parents = try sa.dupe(u8, k.parents),
            .engine = try sa.dupe(u8, k.engine),
            .outputs = outputs,
            .attempt = try sa.dupe(u8, t.dir),
            .finished = try records.timeText(sa, x.real_ns),
            .wall_s = x.wall_s,
            .input_ids = input_ids,
        });
        if (!data.envs.map.contains(k.env)) {
            try data.envs.map.put(sa, try sa.dupe(u8, k.env), try sa.dupe(u8, self.env_text));
            try self.pending_envs.append(self.gpa, k.env);
        }
        for (outputs) |o| {
            if (data.removed.map.swapRemove(o.path)) self.full_save = true;
            if (data.restored) |*m| if (m.map.swapRemove(o.path)) {
                self.full_save = true;
            };
        }
        try self.recordFiles(r);
    }

    fn endWithout(self: *Engine, i: usize, x: *Ended) !void {
        const t = &self.tasks[i];
        t.reason = x.reason;
        self.events.emit("task_finished", .{
            .rule = self.rule(i).name,
            .attempt = t.attempts,
            .status = x.status(t),
            .reason = x.reason,
            .exit_code = x.reaped.exitCode(),
            .signal = x.reaped.signal(),
            .wall_s = x.wall_s,
        });
        try self.restorePrevious(i, false);
        if (self.retryAfter(i, x)) return;
        self.setStatus(i, if (t.cancelled) .cancelled else .failed);
        self.releaseShared(i);
        x.released = true;
        self.finished += 1;
        self.settled(i);
        if (t.cancelled) {
            self.stopDetail(self.log.text(), t.stop_why);
            return self.say(.cancelled, i, self.figures(i, x));
        }
        const w = self.log.text();
        const block = self.writeEnding(w, x);
        if (t.attempts > 1) w.print(", attempt {d} of {d}", .{ t.attempts, t.max_attempts }) catch {};
        self.say(.failed, i, self.figures(i, x));
        var quoted = false;
        if (block == .stderr) quoted = self.quoteStderr(t.dir, 3);
        if (self.quoteDiagnostics(t.dir, t.diagnostics)) quoted = true;
        if (block == .memory)
            self.log.hintLine(std.fmt.allocPrint(self.a, "raise its memory, or see kanit report{s} --suggest", .{self.dir_option}) catch "", "", "");
        if (quoted) self.hintLogs(i, t.dir);
        self.stopAfter(i);
    }

    fn retryAfter(self: *Engine, i: usize, x: *Ended) bool {
        const t = &self.tasks[i];
        const r = self.rule(i);
        var covered = schedule.covers(r.retry_on orelse self.opts.retry_on, x.kind);
        var grown: ?u64 = null;
        if (covered and x.kind == .memory) {
            const client: u64 = if (r.container != null) schedule.container_client_mib else 0;
            grown = schedule.grownMemory(t.memory_mib, r.memory_max_mib, self.budget.memory_mib -| client);
            covered = grown != null;
        }
        if (!schedule.retried(t.attempts, t.max_attempts, t.cancelled, self.stopping, t.lost_service != null, covered)) return false;
        const used = self.figures(i, x);
        if (grown) |mib| t.memory_mib = mib;
        self.readyAgain(i);
        x.released = true;
        self.events.emit("task_retry", .{ .rule = r.name, .next_attempt = t.attempts + 1, .memory_mib = t.memory_mib });
        const w = self.log.text();
        const block = self.writeEnding(w, x);
        w.print(", attempt {d} of {d}", .{ t.attempts, t.max_attempts }) catch {};
        if (grown) |mib| {
            w.writeAll(", next with ") catch {};
            units.size(w, @floatFromInt(mib)) catch {};
        }
        self.say(.retrying, i, used);
        if (block == .stderr) _ = self.quoteStderr(t.dir, 1);
        return true;
    }

    fn readyAgain(self: *Engine, i: usize) void {
        const t = &self.tasks[i];
        self.setStatus(i, .ready);
        self.listReady(i);
        self.releaseShared(i);
        self.ready_counter += 1;
        self.ready_seq[i] = self.ready_counter;
        t.ready_ns = sys.monoNs();
        t.waits = .empty;
        t.wait_reason = null;
    }

    fn writeEnding(self: *Engine, w: *std.Io.Writer, x: *const Ended) logging.Block {
        const block = logging.ending(w, x.end) catch .none;
        if (self.log.detail.written().len == 0) w.writeAll(x.brief) catch {};
        return block;
    }

    fn writeSideFiles(self: *Engine, r: *const workflow.Rule, t: *const Task, x: *const Ended) !void {
        if (r.log_abs) |log| {
            if (std.fs.path.dirname(log)) |d| try sys.mkdirAll(self.gpa, d);
            const fd = try sys.openWrite(self.gpa, log, .truncate);
            defer sys.close(fd);
            for ([_][]const u8{ "stdout", "stderr" }) |stream| {
                const head = try std.fmt.allocPrint(self.a, "=== {s} ===\n", .{stream});
                try sys.writeAll(fd, head);
                const src = try std.fmt.allocPrint(self.a, "{s}/{s}.log", .{ t.dir, stream });
                const in = sys.openRead(self.gpa, src) catch continue;
                defer sys.close(in);
                var buf: [64 * 1024]u8 = undefined;
                while (true) {
                    const n = try sys.read(in, &buf);
                    if (n == 0) break;
                    try sys.writeAll(fd, buf[0..n]);
                }
            }
        }
        if (r.benchmark_abs) |b| if (x.ok) {
            if (std.fs.path.dirname(b)) |d| try sys.mkdirAll(self.gpa, d);
            try records.writeJson(self.gpa, b, .{
                .rule = r.name,
                .wall_time_secs = x.wall_s,
                .cpu_seconds = x.cpu(),
                .max_rss_mb = @as(f64, @floatFromInt(x.reaped.usage.maxrss)) / 1024.0,
                .memory_peak_mb = if (x.counters) |c| if (c.memory_peak) |p| @as(f64, @floatFromInt(p)) / 1048576.0 else null else null,
                .memory_limit_mb = t.memory_mib,
                .retries = t.attempts - 1,
            });
        };
    }

    fn lastLine(self: *Engine, path: []const u8) []const u8 {
        return records.lastLine(self.gpa, self.a, path, std.math.maxInt(usize));
    }

    fn errorLine(self: *Engine, path: []const u8) ![]const u8 {
        const line = self.lastLine(path);
        const cut = sys.utf8Prefix(line, 200);
        return if (cut.len < line.len) std.fmt.allocPrint(self.a, "{s}...", .{cut}) else line;
    }

    fn keepDiagnostics(self: *Engine, r: *const workflow.Rule, dir: []const u8) ![]const []const u8 {
        if (r.diagnostics.len == 0) return &.{};
        const root = (try sys.realpath(self.a, self.wf.root)) orelse return &.{};
        var kept: std.ArrayList([]const u8) = .empty;
        for (r.diagnostics, r.diagnostics_abs) |written, abs| {
            const real = (sys.realpath(self.a, abs) catch null) orelse continue;
            if (!workflow.within(root, real) or workflow.inRecords(root, real)) continue;
            const id = (sys.stat(self.gpa, real) catch null) orelse continue;
            if (!id.isReg()) continue;
            const tail = sys.readTail(self.gpa, real, diagnostics_max) catch continue;
            defer self.gpa.free(tail);
            const copy = try std.fs.path.join(self.a, &.{ dir, "diagnostics", written });
            try sys.mkdirAll(self.gpa, std.fs.path.dirname(copy).?);
            try sys.writeFile(self.gpa, copy, tail);
            try kept.append(self.a, written);
        }
        return kept.items;
    }

    fn recordFiles(self: *Engine, r: *const workflow.Rule) !void {
        const sa = self.st.allocator();
        for ([_][]const []const u8{ r.input_abs, r.output_abs }) |paths| for (paths) |p| {
            const id = (try self.ids.get(p)) orelse continue;
            const gop = try self.st.data.files.map.getOrPut(sa, p);
            if (!gop.found_existing) gop.key_ptr.* = try sa.dupe(u8, p);
            gop.value_ptr.* = try sa.dupe(u8, id);
            try self.pending_files.append(self.gpa, p);
        };
    }

    fn checkReads(self: *Engine) !void {
        const w = if (self.reads) |*w| w else return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var read: std.ArrayList([]const u8) = .empty;
        try w.drain(self.gpa, scratch.allocator(), &read);
        const i = self.reading orelse return;
        const r = self.rule(i);
        for (read.items) |path| {
            if (commands.isDeclared(r, path, self.tasks[i].dir)) continue;
            const key = try std.fmt.allocPrint(scratch.allocator(), "{s}\x00{s}", .{ r.name, path });
            const seen = try self.read_seen.getOrPut(self.gpa, key);
            if (seen.found_existing) continue;
            seen.key_ptr.* = try self.a.dupe(u8, key);
            self.undeclared += 1;
            const shown = if (workflow.within(self.wf.root, path) and path.len > self.wf.root.len) path[self.wf.root.len + 1 ..] else path;
            self.events.emit("undeclared_read", .{ .rule = r.name, .path = shown });
            self.log.text().print("reads {s} without declaring it", .{shown}) catch {};
            self.say(.warning, i, .{});
        }
    }

    // --- Control ---

    fn readControl(self: *Engine) !void {
        var drain: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        _ = linux.read(self.control_watch, &drain, drain.len);
        const fd = sys.openRead(self.gpa, self.control_path) catch return;
        defer sys.close(fd);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = sys.check(linux.pread(fd, &buf, buf.len, @intCast(self.control_offset))) catch return;
            if (n == 0) return;
            if (self.control_skip) {
                const nl = std.mem.indexOfScalar(u8, buf[0..n], '\n') orelse {
                    self.control_offset += n;
                    continue;
                };
                self.control_offset += nl + 1;
                self.control_skip = false;
                continue;
            }
            const end = (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n') orelse {
                if (n < buf.len) return;
                self.log.text().print("control: ignored a line of over {d} bytes", .{buf.len}) catch {};
                self.log.emit(.control, .{}, .{});
                self.control_offset += n;
                self.control_skip = true;
                continue;
            }) + 1;
            self.control_offset += end;
            var it = std.mem.splitScalar(u8, buf[0..end], '\n');
            while (it.next()) |raw| {
                if (raw.len == 0) continue;
                const line = try sys.utf8Text(self.a, raw);
                var words = std.mem.tokenizeScalar(u8, line, ' ');
                const cmd = words.next() orelse continue;
                const name = words.next() orelse "";
                const result = try self.control(cmd, name);
                self.events.emit("control", .{ .command = cmd, .rule = name, .result = result });
                if (self.wf.findRule(name)) |ri| {
                    self.log.text().print("control {s}: {s}", .{ cmd, result }) catch {};
                    self.say(.control, ri, .{});
                } else {
                    self.log.text().print("control {s}{s}{s}: {s}", .{ cmd, if (name.len > 0) " " else "", name, result }) catch {};
                    self.log.emit(.control, .{}, .{});
                }
            }
        }
    }

    fn control(self: *Engine, cmd: []const u8, name: []const u8) ![]const u8 {
        const eql = std.mem.eql;
        if (self.ending) return "the launch is ending";
        if (eql(u8, cmd, "cancel")) {
            if (self.stopping) return "already stopping";
            self.interrupted = true;
            self.interrupted_at = sys.monoNs();
            self.beginStop();
            return "stopping the launch";
        }
        const i = self.wf.findRule(name) orelse return "no such rule";
        const t = &self.tasks[i];
        if (eql(u8, cmd, "stop")) switch (t.status) {
            .running => {
                if (t.cancelled) return "already stopping";
                t.cancelled = true;
                t.stop_why = "stopped on request";
                self.terminate(t, @as(i128, self.opts.grace_s) * std.time.ns_per_s);
                self.events.emit("task_cancelling", .{ .rule = name });
                return "stopping";
            },
            .pending, .ready, .staging => {
                try self.setWait(i, null);
                self.endUnstarted(i, t.status == .staging, null, .cancelled, "stopped on request");
                return "stopped before it started";
            },
            else => return "not running",
        };
        if (eql(u8, cmd, "retry")) {
            if (self.stopping) return "the launch is stopping";
            if (t.status != .failed and t.status != .cancelled) return "not failed";
            self.setStatus(i, .pending);
            t.reason = "";
            t.cancelled = false;
            t.max_attempts = t.attempts + 1;
            self.finished -= 1;
            self.wakeTask(i);
            var queue: std.ArrayList(usize) = .empty;
            defer queue.deinit(self.gpa);
            try queue.append(self.gpa, i);
            while (queue.pop()) |q| for (self.g.children[q]) |c| if (self.tasks[c].status == .blocked) {
                self.setStatus(c, .pending);
                self.tasks[c].reason = "";
                self.finished -= 1;
                self.wakeTask(c);
                try queue.append(self.gpa, c);
            };
            return "retrying";
        }
        return "unknown command";
    }

    // --- Stopping ---

    fn beginEnding(self: *Engine) void {
        if (self.ending) return;
        self.ending = true;
        self.events.emit("launch_ending", .{});
    }

    fn stopDetail(self: *Engine, w: *std.Io.Writer, reason: []const u8) void {
        if (std.mem.eql(u8, reason, after_failure)) {
            if (self.stop_cause) |c|
                w.print("stopped after {s} failed", .{self.names.word[c]}) catch {}
            else
                w.writeAll("stopped after a failure") catch {};
        } else if (std.mem.eql(u8, reason, after_interrupt)) {
            w.writeAll("stopped by an interrupt") catch {};
        } else w.writeAll(reason) catch {};
    }

    fn stopAfter(self: *Engine, i: usize) void {
        if (self.opts.keep_going) return;
        if (self.stop_cause == null) self.stop_cause = i;
        self.beginStop();
    }

    fn beginStop(self: *Engine) void {
        if (self.stopping) return;
        self.stopping = true;
        const grace = @as(i128, self.opts.grace_s) * std.time.ns_per_s;
        const why = if (self.interrupted) after_interrupt else after_failure;
        for (self.tasks, 0..) |*t, i| switch (t.status) {
            .running => {
                t.cancelled = true;
                t.stop_why = why;
                self.terminate(t, grace);
                self.events.emit("task_cancelling", .{ .rule = self.rule(i).name });
            },
            .staging => self.endUnstarted(i, true, null, .cancelled, why),
            else => {},
        };
        self.releaseIdle(null);
    }

    fn terminate(self: *Engine, t: *Task, grace: i128) void {
        if (t.kill_at != null) return;
        t.deadline_ns = null;
        process.signalGroup(t.pid, .TERM);
        if (t.container_name) |name|
            self.helper(container.stopAsync(self.a, self.podman.?, name, self.opts.grace_s, &self.envp, self.devnull));
        t.kill_at = schedule.killAt(sys.monoNs(), grace, t.container_name != null);
    }

    fn checkTimers(self: *Engine) void {
        const now = sys.monoNs();
        const grace = @as(i128, self.opts.grace_s) * std.time.ns_per_s;
        for (self.holders, 0..) |*h, hi| if (h.ready_deadline) |d| if (now >= d) {
            h.ready_deadline = null;
            if (h.st == .loading) {
                h.timed_out = true;
                self.events.emit("shared_timeout", .{ .name = self.wf.shared[hi].name });
                self.stopHolder(h);
                h.st = .loading;
            }
        };
        for (self.holders) |*h| if (h.kill_at) |k| if (now >= k) {
            process.signalPid(h.pid, .KILL);
            if (h.cg) |cg| cg.kill();
            h.kill_at = null;
        };
        for (self.active.items) |i| {
            const t = &self.tasks[i];
            if (t.status != .running) continue;
            switch (schedule.timer(now, t.deadline_ns, t.kill_at, t.timed_out)) {
                .none => {},
                .kill => {
                    process.signalGroup(t.pid, .KILL);
                    if (t.cg) |cg| cg.kill();
                    t.kill_at = null;
                },
                .terminate => {
                    t.timed_out = true;
                    self.terminate(t, grace);
                    self.events.emit("task_timeout", .{ .rule = self.rule(i).name, .attempt = t.attempts });
                },
            }
        }
    }

    fn stillRuns(t: *const Task) bool {
        if (t.cg) |cg| return cg.populated();
        return process.groupAlive(t.pid);
    }

    fn finishEnded(self: *Engine) !void {
        for (self.active.items) |i| {
            const t = &self.tasks[i];
            if (t.status != .running) continue;
            const rp = t.ended orelse continue;
            if (t.kill_at != null and stillRuns(t)) continue;
            t.ended = null;
            try self.checkReads();
            self.reading = null;
            try self.finish(i, rp);
        }
    }

    fn nextDeadline(self: *Engine) ?i128 {
        var best: ?i128 = null;
        for (self.holders) |h| for ([_]?i128{ h.kill_at, h.ready_deadline }) |d| if (d) |v| {
            best = if (best) |b| @min(b, v) else v;
        };
        for (self.active.items) |i| {
            const t = self.tasks[i];
            if (t.status != .running) continue;
            const drain: ?i128 = if (t.ended != null) sys.monoNs() + 20 * std.time.ns_per_ms else null;
            for ([_]?i128{ t.deadline_ns, t.kill_at, drain }) |d| if (d) |v| {
                best = if (best) |b| @min(b, v) else v;
            };
        }
        if (self.dirty) {
            const save_at = self.last_save_ns + std.time.ns_per_s;
            best = if (best) |b| @min(b, save_at) else save_at;
        }
        best = if (best) |b| @min(b, self.next_sample_ns) else self.next_sample_ns;
        if (self.page_path != null) best = @min(best.?, self.next_page_ns);
        if (self.log.deadline()) |d| best = @min(best.?, d);
        if (self.log.terminal() != null) best = @min(best.?, self.log.footer_ns + std.time.ns_per_s);
        best = @min(best.?, self.next_beat_ns);
        return best;
    }

    fn sample(self: *Engine) void {
        const now = sys.monoNs();
        if (now < self.next_sample_ns) return;
        var running_n: usize = 0;
        var ready_n: usize = 0;
        for (self.tasks) |t| switch (t.status) {
            .running, .staging => running_n += 1,
            .ready => ready_n += 1,
            else => {},
        };
        var memory_current: ?u64 = null;
        var cpu_cores: ?f64 = null;
        if (self.tree) |tree| {
            memory_current = cgroup.readNumber(self.gpa, tree.root, "memory.current");
            for (self.tasks) |*t| if (t.status == .running) if (t.cg) |cg| if (cg.stat("anon")) |b| {
                t.anon_peak = @max(t.anon_peak orelse 0, b);
            };
            const cpu = cgroup.cpuUsage(self.gpa, tree.root);
            if (cpu != null and self.last_cpu_us != null and now > self.last_sample_ns)
                cpu_cores = @as(f64, @floatFromInt(cpu.? -| self.last_cpu_us.?)) / (@as(f64, @floatFromInt(now - self.last_sample_ns)) / 1e3);
            self.last_cpu_us = cpu;
        }
        var shared_mib: u64 = 0;
        for (self.holders) |h| if (h.held) {
            shared_mib += h.reserve_mib;
        };
        self.events.emit("sample", .{
            .running = running_n,
            .ready = ready_n,
            .threads_reserved = self.usage.threads,
            .memory_reserved_mib = self.usage.memory_mib,
            .shared_reserved_mib = shared_mib,
            .memory_current = memory_current,
            .cpu_cores_used = cpu_cores,
        });
        self.last_sample_ns = now;
        self.next_sample_ns = now + sample_interval_ns;
    }

    fn drawPage(self: *Engine) void {
        const path = self.page_path orelse return;
        const t0 = sys.monoNs();
        writePage(self.gpa, path, self.launch_dir, .{ .wf = self.wf, .g = self.g }) catch |err| {
            self.log.text().print(
                "cannot write {s} ({s}); the page stops updating",
                .{ naming.shownPath(self.a, path), sys.errorText(err) },
            ) catch {};
            self.log.emit(.warning, .{}, .{});
            self.page_path = null;
            return;
        };
        const now = sys.monoNs();
        self.next_page_ns = now + @max(@as(i128, html.refresh_seconds) * std.time.ns_per_s, (now - t0) * 20);
    }

    fn saveState(self: *Engine, force: bool) !void {
        if (!self.dirty) return;
        const now = sys.monoNs();
        if (!force and now - self.last_save_ns < std.time.ns_per_s) return;
        if (force or self.full_save or self.st.logIsLarge()) {
            try self.st.save(self.gpa);
            self.full_save = false;
        } else try self.st.appendLog(self.gpa, self.pending_done.items, self.pending_files.items, self.pending_envs.items);
        for (self.pending_done.items) |name| try self.journal.mark(self.gpa, "done", name);
        self.pending_done.clearRetainingCapacity();
        self.pending_files.clearRetainingCapacity();
        self.pending_envs.clearRetainingCapacity();
        self.dirty = false;
        self.last_save_ns = now;
    }

    fn running(self: *Engine) usize {
        self.keepListed(&self.active, .running, "active");
        self.keepListed(&self.staged, .staging, "staged");
        var n: usize = self.active.items.len + self.staged.items.len;
        for (self.holders) |h| n += @intFromBool(h.pid > 0);
        return n;
    }

    fn busy(self: *Engine) usize {
        self.keepListed(&self.active, .running, "active");
        self.keepListed(&self.staged, .staging, "staged");
        var n: usize = self.active.items.len + self.staged.items.len;
        for (self.holders) |h| n += @intFromBool(h.pid > 0 and (h.users > 0 or h.st != .ready));
        return n;
    }

    // --- Tool versions ---

    fn queueVersion(self: *Engine, i: usize) !void {
        if (try self.addVersion(i)) self.startVersion();
    }

    fn addVersion(self: *Engine, i: usize) !bool {
        const r = self.rule(i);
        const command = r.version orelse return false;
        const image: ?[]const u8 = if (r.container) |img| self.images.get(img) else null;
        for (self.versions.items) |v| {
            const same_image = if (v.image) |x| (image != null and std.mem.eql(u8, x, image.?)) else image == null;
            if (same_image and std.mem.eql(u8, v.command, command)) return false;
        }
        const dir = try std.fs.path.join(self.a, &.{ self.launch_dir, "versions" });
        try sys.mkdirAll(self.gpa, dir);
        try self.versions.append(self.a, .{
            .command = command,
            .container = r.container,
            .image = image,
            .file = try std.fmt.allocPrint(self.a, "{s}/{d}.log", .{ dir, self.versions.items.len + 1 }),
            .rule = i,
        });
        return true;
    }

    fn measureVersions(self: *Engine) !void {
        for (self.mask, 0..) |on, i| if (on) {
            _ = try self.addVersion(i);
        };
        self.recordedAnswers();
        const most = 4;
        const deadline = sys.monoNs() + versions_wait_ns;
        var next: usize = 0;
        var waiting: std.ArrayList(struct { v: usize, pidfd: sys.Fd }) = .empty;
        defer {
            for (waiting.items) |r| sys.close(r.pidfd);
            waiting.deinit(self.gpa);
        }
        while (sys.monoNs() < deadline) {
            while (waiting.items.len < most and next < self.versions.items.len) : (next += 1) {
                const v = &self.versions.items[next];
                if (v.started) continue;
                v.started = true;
                v.pid = self.spawnVersion(v) catch |err| {
                    const text = std.fmt.allocPrint(self.a, "kanit: cannot start the version command: {s}\n", .{sys.errorText(err)}) catch continue;
                    sys.writeFile(self.gpa, v.file, text) catch {};
                    continue;
                };
                v.running = true;
                const fd = sys.check(linux.pidfd_open(v.pid, 0)) catch continue;
                try waiting.append(self.gpa, .{ .v = next, .pidfd = @intCast(fd) });
            }
            if (waiting.items.len == 0) break;
            var fds: [most + 1]linux.pollfd = undefined;
            for (waiting.items, 0..) |r, k| fds[k] = .{ .fd = r.pidfd, .events = linux.POLL.IN, .revents = 0 };
            fds[waiting.items.len] = .{ .fd = self.sigfd, .events = linux.POLL.IN, .revents = 0 };
            process.wait(fds[0 .. waiting.items.len + 1], deadline);
            if (fds[waiting.items.len].revents != 0) {
                const seen = process.readSignals(self.sigfd);
                var stop = false;
                for ([_]linux.SIG{ .INT, .TERM, .HUP }) |sig| if (process.has(seen, sig)) {
                    _ = linux.kill(linux.getpid(), sig);
                    stop = true;
                };
                if (stop) break;
            }
            var k: usize = waiting.items.len;
            while (k > 0) {
                k -= 1;
                if (fds[k].revents == 0) continue;
                const r = waiting.items[k];
                const v = &self.versions.items[r.v];
                var status: u32 = 0;
                var usage: linux.rusage = undefined;
                if (linux.errno(linux.wait4(v.pid, &status, 0, &usage)) == .SUCCESS) {
                    if (self.guard) |gd| gd.ended(v.pid);
                    v.exit_code = if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else 128 + @as(u32, @intFromEnum(linux.W.TERMSIG(status)));
                    v.running = false;
                }
                sys.close(r.pidfd);
                _ = waiting.swapRemove(k);
            }
        }
    }

    fn recordedAnswers(self: *Engine) void {
        var open: usize = 0;
        for (self.versions.items) |v| open += @intFromBool(v.image != null);
        if (open == 0) return;
        const launches_dir = std.fs.path.dirname(self.launch_dir) orelse return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        const launches = records.launchNames(self.gpa, s, std.fs.path.dirname(launches_dir) orelse return) catch return;
        var k = launches.len;
        var read: usize = 0;
        while (k > 0 and read < 20 and open > 0) {
            k -= 1;
            if (std.mem.eql(u8, launches[k], self.launch_id)) continue;
            const path = std.fs.path.join(s, &.{ launches_dir, launches[k], "versions.json" }) catch return;
            const text = sys.readFile(self.gpa, path) catch continue;
            defer self.gpa.free(text);
            read += 1;
            const v = std.json.parseFromSliceLeaky(std.json.Value, s, text, .{}) catch continue;
            const list = fields.get(v, "commands") orelse continue;
            if (list != .array) continue;
            for (list.array.items) |e| {
                if (fields.int(e, "exit_code") != 0) continue;
                const image = fields.str(e, "image") orelse continue;
                const command = fields.str(e, "command") orelse continue;
                const output = fields.str(e, "output") orelse continue;
                for (self.versions.items) |*ver| {
                    if (ver.started) continue;
                    const own = ver.image orelse continue;
                    if (!std.mem.eql(u8, own, image) or !std.mem.eql(u8, ver.command, command)) continue;
                    sys.writeFile(self.gpa, ver.file, output) catch continue;
                    ver.started = true;
                    ver.exit_code = 0;
                    open -= 1;
                }
            }
        }
    }

    fn versionOf(self: *Engine, i: usize) []const u8 {
        const r = self.rule(i);
        const command = r.version orelse return "";
        const image: ?[]const u8 = if (r.container) |img| self.images.get(img) else null;
        for (self.versions.items) |v| {
            const same_image = if (v.image) |x| (image != null and std.mem.eql(u8, x, image.?)) else image == null;
            if (!same_image or !std.mem.eql(u8, v.command, command)) continue;
            if (v.running or !v.started) return "measuring";
            if (v.stopped) return "no answer";
            if (v.exit_code != 0) return "failed";
            const head = sys.readHead(self.gpa, v.file, version_output_max) catch return "";
            defer self.gpa.free(head);
            const text = logging.versionText(self.names.tool[i], logging.firstLine(head));
            return self.a.dupe(u8, units.cut(text, 40)) catch "";
        }
        return "";
    }

    fn versionsRunning(self: *const Engine) bool {
        for (self.versions.items) |v| if (v.running) return true;
        return false;
    }

    fn startVersion(self: *Engine) void {
        if (self.versionsRunning() or self.interrupted) return;
        for (self.versions.items) |*v| {
            if (v.started) continue;
            v.started = true;
            v.pid = self.spawnVersion(v) catch |err| {
                const text = std.fmt.allocPrint(self.a, "kanit: cannot start the version command: {s}\n", .{sys.errorText(err)}) catch continue;
                sys.writeFile(self.gpa, v.file, text) catch {};
                continue;
            };
            v.running = true;
            return;
        }
    }

    fn spawnVersion(self: *Engine, v: *const Version) !linux.pid_t {
        const fd = try sys.openWrite(self.gpa, v.file, .truncate);
        defer sys.close(fd);
        var spec: process.Spec = undefined;
        if (v.image) |id| {
            const argv = try process.Vec.init(self.a, &.{
                self.podman.?,                      "run",
                "--rm",                             "--pull=never",
                "--label",                          try std.fmt.allocPrint(self.a, "kanit.workdir={s}", .{self.wf.root}),
                "--label",                          try std.fmt.allocPrint(self.a, "kanit.launch={s}", .{self.launch_id}),
                "--network=none",                   "--cap-drop=ALL",
                "--security-opt=no-new-privileges", "--security-opt=label=disable",
                "--read-only",                      "--log-driver=none",
                "--entrypoint",                     "/bin/sh",
                id,                                 "-c",
                v.command,
            });
            spec = .{
                .path = (try self.a.dupeZ(u8, self.podman.?)).ptr,
                .argv = argv.items.ptr,
                .envp = self.envp.items.ptr,
                .cwd = "/",
                .stdin = self.devnull,
                .stdout = fd,
                .stderr = fd,
            };
        } else {
            const argv = try process.Vec.init(self.a, &.{ "bash", "-c", v.command });
            spec = .{
                .path = self.bash.ptr,
                .argv = argv.items.ptr,
                .envp = self.envp.items.ptr,
                .cwd = (try self.a.dupeZ(u8, self.wf.root)).ptr,
                .stdin = self.devnull,
                .stdout = fd,
                .stderr = fd,
                .userns = if (self.network) |n| n.userns else -1,
                .netns = if (self.network) |n| n.netns else -1,
            };
        }
        spec.guard = self.guardFd();
        return process.spawn(&spec);
    }

    fn versionOfPid(self: *const Engine, pid: linux.pid_t) ?usize {
        for (self.versions.items, 0..) |v, vi| if (v.running and v.pid == pid) return vi;
        return null;
    }

    fn versionExited(self: *Engine, vi: usize, rp: process.Reaped) void {
        const v = &self.versions.items[vi];
        if (self.guard) |gd| gd.ended(v.pid);
        v.exit_code = rp.exitCode() orelse if (rp.signal()) |s| 128 + @as(u32, @intCast(s)) else null;
        v.running = false;
        self.startVersion();
    }

    fn writeVersions(self: *Engine) !void {
        if (self.versions.items.len == 0) return;
        for (self.versions.items) |*v| if (v.running) {
            process.signalGroup(v.pid, .KILL);
            process.signalPid(v.pid, .KILL);
            v.stopped = true;
        };
        const Entry = struct {
            command: []const u8,
            container: ?[]const u8,
            image: ?[]const u8,
            status: []const u8,
            exit_code: ?u32,
            output: []const u8,
        };
        var entries: std.ArrayList(Entry) = .empty;
        for (self.versions.items) |v| {
            const head = try sys.readHead(self.gpa, v.file, version_output_max);
            defer self.gpa.free(head);
            try entries.append(self.a, .{
                .command = v.command,
                .container = v.container,
                .image = v.image,
                .status = if (!v.started) "not run" else if (v.stopped) "stopped" else if (v.exit_code == 0) "completed" else "failed",
                .exit_code = v.exit_code,
                .output = try sys.utf8Text(self.a, try self.a.dupe(u8, std.mem.trim(u8, head, " \t\r\n"))),
            });
        }
        try records.writeJson(
            self.gpa,
            try std.fs.path.join(self.a, &.{ self.launch_dir, "versions.json" }),
            .{ .v = records.record_version, .commands = entries.items },
        );
    }

    fn keeperEnded(self: *Engine, rp: process.Reaped) bool {
        if (self.network) |*n| if (n.pid == rp.pid) {
            n.pid = 0;
            self.events.emit("network_holder_ended", .{ .exit_code = rp.exitCode(), .signal = rp.signal() });
            self.log.text().writeAll("the run's network holder ended; a killed engine would no longer end its tasks") catch {};
            self.log.emit(.warning, .{}, .{});
            return true;
        };
        if (self.guard) |*g| if (g.pid == rp.pid) {
            g.pid = 0;
            self.events.emit("guard_ended", .{ .exit_code = rp.exitCode(), .signal = rp.signal() });
            self.log.text().writeAll("the guard of tasks without isolation ended; a killed engine would leave its tasks running") catch {};
            self.log.emit(.warning, .{}, .{});
            return true;
        };
        return false;
    }

    fn helper(self: *Engine, pid: ?linux.pid_t) void {
        if (pid) |p| self.helpers.append(self.gpa, p) catch {};
    }

    fn awaitVersions(self: *Engine, limit_s: u64) void {
        const until = sys.monoNs() + @as(i128, limit_s) * std.time.ns_per_s;
        while (self.versionsRunning() and !self.interrupted and sys.monoNs() < until) {
            var fds = [_]linux.pollfd{.{ .fd = self.sigfd, .events = linux.POLL.IN, .revents = 0 }};
            process.wait(&fds, until);
            const seen = process.readSignals(self.sigfd);
            if (process.has(seen, .INT) or process.has(seen, .TERM) or process.has(seen, .HUP)) break;
            self.reapAll() catch {};
        }
    }

    fn awaitHelpers(self: *Engine, limit_s: u64) void {
        const until = sys.monoNs() + @as(i128, limit_s) * std.time.ns_per_s;
        while (self.helpers.items.len + self.protects.items.len > 0 and sys.monoNs() < until) {
            var fds = [_]linux.pollfd{.{ .fd = self.sigfd, .events = linux.POLL.IN, .revents = 0 }};
            process.wait(&fds, until);
            _ = process.readSignals(self.sigfd);
            self.reapAll() catch {};
        }
    }

    fn reapAll(self: *Engine) !void {
        while (process.reap()) |rp| {
            if (self.by_pid.fetchRemove(rp.pid)) |kv| {
                const i = kv.value;
                const t = &self.tasks[i];
                if (t.status == .running and t.ended == null and t.pid == rp.pid) {
                    if (t.kill_at != null and stillRuns(t)) t.ended = rp else try self.finish(i, rp);
                    continue;
                }
            }
            for (self.holders, 0..) |*h, hi| {
                if (h.pid == rp.pid) {
                    try self.holderExited(hi, rp);
                    break;
                }
            } else if (self.versionOfPid(rp.pid)) |vi| {
                self.versionExited(vi, rp);
            } else if (self.keeperEnded(rp) or self.protected(rp)) {
                continue;
            } else for (self.helpers.items, 0..) |pid, k| {
                if (pid == rp.pid) {
                    _ = self.helpers.swapRemove(k);
                    break;
                }
            }
        }
    }

    fn signals(self: *Engine, seen: u64) void {
        if (!(process.has(seen, .INT) or process.has(seen, .TERM) or process.has(seen, .HUP))) return;
        const now = sys.monoNs();
        switch (schedule.interrupt(self.signalled_at, now)) {
            .ignore => {},
            .kill => {
                self.log.text().writeAll("interrupted again: killing the running rules") catch {};
                self.log.emit(.control, .{}, .{});
                for (self.tasks) |*t| if (t.status == .running) {
                    t.kill_at = now;
                };
                for (self.holders) |*h| if (h.pid > 0) {
                    h.kill_at = now;
                };
            },
            .stop => {
                self.signalled_at = now;
                self.events.emit("cancel_requested", .{
                    .signal = if (process.has(seen, .INT)) "SIGINT" else if (process.has(seen, .TERM)) "SIGTERM" else "SIGHUP",
                });
                if (self.interrupted) {
                    self.log.text().writeAll("interrupted: the launch is already stopping; interrupt again to kill") catch {};
                    self.log.emit(.control, .{}, .{});
                } else {
                    self.interrupted = true;
                    self.interrupted_at = now;
                    self.log.text().writeAll("interrupted: stopping the running rules; interrupt again to kill") catch {};
                    self.log.emit(.control, .{}, .{});
                    self.beginStop();
                }
            },
        }
    }

    // --- Setting up and ending ---

    fn deinit(self: *Engine) void {
        const gpa = self.gpa;
        self.read_seen.deinit(gpa);
        if (self.reads) |*r| r.deinit(gpa);
        if (self.control_watch >= 0) sys.close(self.control_watch);
        self.ready_list.deinit(gpa);
        self.staged.deinit(gpa);
        self.active.deinit(gpa);
        self.by_pid.deinit(gpa);
        self.wake.deinit(gpa);
        self.folders.deinit();
        self.protects.deinit(gpa);
        self.helpers.deinit(gpa);
        self.leftover_cgroups.deinit(gpa);
        self.pending_envs.deinit(gpa);
        self.pending_files.deinit(gpa);
        self.pending_done.deinit(gpa);
        if (self.guard) |guard| guard.stop();
        if (self.network) |network| network.stop();
        self.view_running.deinit(gpa);
        self.view_steps.deinit(gpa);
        self.footer_text.deinit();
        self.log.deinit();
    }

    fn prepareTasks(self: *Engine) !void {
        const a = self.a;
        const rules = self.wf.rules;
        for (self.tasks, rules, self.mask) |*t, r, on| t.* = .{
            .status = if (on) .pending else .excluded,
            .max_attempts = 1 +| (r.retries orelse self.opts.retry),
            .memory_mib = r.memory_mib,
        };
        try self.prepareGroups();
        const priorities = try a.alloc(i64, rules.len);
        for (priorities, rules) |*p, r| p.* = r.priority;
        self.priorities = priorities;
        self.ready_seq = try a.alloc(u64, rules.len);
        @memset(self.ready_seq, 0);
        self.listed = try a.alloc(Listed, rules.len);
        @memset(self.listed, .{});
        self.blocked_by = try a.alloc(usize, rules.len);
        @memset(self.blocked_by, 0);

        self.tally.steps = try a.alloc(Group, self.names.steps.len);
        @memset(self.tally.steps, .{});
        self.tally.samples = try a.alloc(Group, self.names.samples.len);
        @memset(self.tally.samples, .{});
        for (self.mask, self.names.step_of, self.names.sample_of) |on, step, sample_index| if (on) {
            self.tally.status[@intFromEnum(Status.pending)] += 1;
            self.tally.steps[step].selected += 1;
            if (sample_index) |k| self.tally.samples[k].selected += 1;
        };

        const topo_pos = try a.alloc(usize, rules.len);
        for (self.g.order, 0..) |i, k| topo_pos[i] = k;
        self.topo_pos = topo_pos;
        self.wake = .initContext(topo_pos);
        try self.wake.ensureTotalCapacity(self.gpa, rules.len);
        for ([_]*std.ArrayList(usize){ &self.active, &self.staged, &self.ready_list }) |list| try list.ensureTotalCapacity(self.gpa, rules.len);
        for (self.g.order) |i| self.wakeTask(i);

        if (sys.space(self.gpa, self.wf.root)) |disk| {
            self.disk_floor_mib = self.opts.min_free_disk_mib orelse schedule.diskFloor(disk.total_mib);
            self.disk_free_mib = disk.free_mib;
        } else |_| {}
        self.last_save_ns = sys.monoNs();
        self.last_sample_ns = self.last_save_ns;
        self.next_sample_ns = self.last_save_ns + sample_interval_ns;
        if (self.tree) |t| self.last_cpu_us = cgroup.cpuUsage(self.gpa, t.root);
    }

    fn prepareGroups(self: *Engine) !void {
        const a = self.a;
        const groups = self.wf.groups;
        const most = try a.alloc(u32, groups.len);
        const reasons = try a.alloc([]const u8, groups.len);
        for (most, reasons, groups) |*m, *reason, group| {
            m.* = group.max;
            reason.* = try std.fmt.allocPrint(a, "group:{s}", .{group.name});
        }
        self.budget.groups = most;
        self.group_reasons = reasons;
        self.usage.groups = try a.alloc(u32, groups.len);
        @memset(self.usage.groups, 0);
        const needs = try a.alloc([]const schedule.GroupNeed, self.wf.rules.len);
        for (needs, self.wf.rules) |*n, r| {
            const list = try a.alloc(schedule.GroupNeed, r.groups.len);
            for (list, r.groups) |*x, used| x.* = .{ .index = groupIndex(self.wf, used.name), .count = used.count };
            n.* = list;
        }
        self.group_needs = needs;
    }

    fn openControl(self: *Engine) !void {
        self.control_path = try std.fs.path.join(self.a, &.{ self.launch_dir, "control" });
        const file = sys.openWrite(self.gpa, self.control_path, .append) catch |err| {
            std.debug.print(
                "kanit: cannot create {s} ({s}); `kanit control` will not reach this launch\n",
                .{ self.control_path, sys.errorText(err) },
            );
            return;
        };
        sys.close(file);
        self.control_watch = watchModified(try self.a.dupeZ(u8, self.control_path)) catch |err| {
            std.debug.print("kanit: cannot watch the control file ({s}); `kanit control` will not reach this launch\n", .{sys.errorText(err)});
            return;
        };
    }

    fn watchReads(self: *Engine) void {
        self.reads = commands.ReadWatch.init(self.gpa, self.wf.root) catch |err| {
            std.debug.print("kanit: cannot watch the working directory for --check-reads ({s}); it reports nothing\n", .{sys.errorText(err)});
            return;
        };
    }

    fn runToEnd(self: *Engine) void {
        self.drawPage();
        self.tick(true);
        self.loop() catch |err| {
            self.fatal = sys.errorText(err);
            self.stopEverything();
        };
        self.beginEnding();
        self.awaitVersions(10);
        self.awaitHelpers(self.opts.grace_s +| 10);
        if (self.dead_services.items.len > 0) container.removeDead(self.a, self.podman.?, self.dead_services.items, &self.envp, self.devnull);
        self.writeVersions() catch |err| std.debug.print("kanit: cannot write versions.json: {s}\n", .{sys.errorText(err)});
    }

    fn stopEverything(self: *Engine) void {
        self.beginStop();
        self.beginEnding();
        while (self.running() > 0) {
            var fds = [_]linux.pollfd{.{ .fd = self.sigfd, .events = linux.POLL.IN, .revents = 0 }};
            process.wait(&fds, self.nextDeadline());
            _ = process.readSignals(self.sigfd);
            self.reapAll() catch {};
            self.checkTimers();
            self.finishEnded() catch {};
        }
    }

    fn recheckInputs(self: *Engine) !void {
        for (self.tasks) |t| {
            if (t.status == .completed) break;
        } else return;
        var ids = state.Identities.initFor(self.gpa, self.st);
        defer ids.deinit();
        var cut = try state.Cutoff.init(self.a, self.gpa, self.wf, self.st, &ids, false);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (self.tasks, self.wf.rules, 0..) |*t, r, i| {
            if (t.status != .completed) continue;
            const ran_with = t.key orelse continue;
            _ = scratch.reset(.retain_capacity);
            var missing: ?[]const u8 = null;
            const now = self.keyOf(scratch.allocator(), &ids, &cut, i, self.env_text, &missing) catch |err|
                if (err == error.Unreadable) null else return err;
            if (now) |k| if (std.mem.eql(u8, k.inputs, ran_with.inputs)) continue;
            self.fatal = try std.fmt.allocPrint(self.a, "inputs of rule {s} changed during the run", .{r.name});
            self.setStatus(i, .failed);
            t.reason = "its inputs changed while the launch ran; run it again";
            self.events.emit("task_failed", .{ .rule = r.name, .attempt = t.attempts, .reason = t.reason });
            self.log.text().writeAll("its inputs changed while the launch ran") catch {};
            self.say(.failed, i, .{});
            _ = self.st.data.rules.map.swapRemove(r.name);
            self.dirty = true;
        }
    }

    fn concludeReads(self: *Engine) !void {
        const watch = self.reads orelse return;
        if (watch.unwatched > 0) {
            self.log.text().print(
                "--check-reads could not watch {d} director{s} (permissions, or fs.inotify.max_user_watches); reads there went unseen",
                .{ watch.unwatched, units.plural(watch.unwatched, "y", "ies") },
            ) catch {};
            self.log.emit(.warning, .{}, .{});
        }
        if (watch.overflowed) {
            self.log.text().writeAll("--check-reads missed reads: the kernel's event queue overflowed") catch {};
            self.log.emit(.warning, .{}, .{});
        }
        if (self.undeclared > 0 and self.fatal == null)
            self.fatal = try std.fmt.allocPrint(
                self.a,
                "--check-reads found {d} undeclared read{s}",
                .{ self.undeclared, units.plural(self.undeclared, "", "s") },
            );
    }

    fn loop(self: *Engine) !void {
        var idle_passes: u32 = 0;
        self.signals(process.readSignals(self.sigfd));
        if (self.control_watch >= 0) try self.readControl();
        while (true) {
            const starts = self.starts;
            try self.updateReadiness();
            self.releaseIdle(null);
            try self.admit();
            try self.saveState(false);
            if (self.busy() == 0) {
                var any_ready = false;
                for (self.tasks) |t| any_ready = any_ready or t.status == .ready or t.status == .pending;
                if (!any_ready or self.stopping) break;
                idle_passes = if (self.starts == starts) idle_passes + 1 else 0;
                if (idle_passes >= 2) {
                    self.fatal = "ready rules cannot fit the budget";
                    for (self.tasks, 0..) |t, i| if (t.status == .ready) if (self.blocker(i)) |why| {
                        self.fatal = try std.fmt.allocPrint(
                            self.a,
                            "rule {s} cannot start: it waits for {s} with nothing running",
                            .{ self.rule(i).name, why },
                        );
                        if (std.mem.eql(u8, why, "disk"))
                            self.fatal = try std.fmt.allocPrint(
                                self.a,
                                "rule {s} cannot start: it waits for disk with nothing running: {d} MiB free in the working directory, with a floor of {d} MiB and a disk request of {d} MiB",
                                .{ self.rule(i).name, self.disk_free_mib, self.disk_floor_mib orelse 0, self.rule(i).disk_mib },
                            );
                        break;
                    };
                    if (self.running() == 0) break;
                    self.beginStop();
                }
                continue;
            }
            idle_passes = 0;
            var fds: std.ArrayList(linux.pollfd) = .empty;
            defer fds.deinit(self.gpa);
            try fds.append(self.gpa, .{ .fd = self.sigfd, .events = linux.POLL.IN, .revents = 0 });
            for (self.holders) |h|
                if (h.st == .loading and h.pipe >= 0) try fds.append(self.gpa, .{ .fd = h.pipe, .events = linux.POLL.IN, .revents = 0 });
            if (self.control_watch >= 0) try fds.append(self.gpa, .{ .fd = self.control_watch, .events = linux.POLL.IN, .revents = 0 });
            if (self.reads) |w| try fds.append(self.gpa, .{ .fd = w.fd, .events = linux.POLL.IN, .revents = 0 });
            process.wait(fds.items, self.nextDeadline());
            self.signals(process.readSignals(self.sigfd));
            for (fds.items[1..]) |f| if (f.revents != 0) {
                if (f.fd == self.control_watch) try self.readControl();
                if (self.reads) |w| if (f.fd == w.fd) try self.checkReads();
                for (self.holders, 0..) |h, hi| if (h.pipe == f.fd) try self.holderReady(hi);
            };
            try self.reapAll();
            self.checkTimers();
            try self.finishEnded();
            self.sample();
            if (self.page_path != null and sys.monoNs() >= self.next_page_ns) self.drawPage();
            self.tick(false);
        }
    }
};

fn overridden(overrides: []const []const u8, step: []const u8) bool {
    for (overrides) |o| {
        const eq = std.mem.lastIndexOfScalar(u8, o, '=') orelse continue;
        if (std.mem.eql(u8, o[0..eq], step)) return true;
    }
    return false;
}

fn putBack(gpa: Allocator, kept: []const u8, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try sys.mkdirAll(gpa, d);
    try sys.rename(gpa, kept, path);
}

fn recoverPrevious(
    gpa: Allocator,
    a: Allocator,
    wf: *const workflow.Workflow,
    rec: []const u8,
    current: []const u8,
    ids: *state.Identities,
    events: *records.Events,
) !void {
    var first: ?anyerror = null;
    for (try records.pendingAttempts(gpa, a, rec, current)) |p| {
        const name = p.rule;
        const dir = p.dir;
        const r = &wf.rules[wf.ruleIndex(name) orelse continue];
        for (r.output_abs) |o| ids.forget(o);
        for (r.output_abs, r.output, 0..) |o, written, n| recoverOutput(gpa, a, dir, name, n, o, written, events) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (first == null) first = err;
        };
    }
    if (first) |err| return err;
}

fn recoverOutput(
    gpa: Allocator,
    a: Allocator,
    dir: []const u8,
    rule: []const u8,
    n: usize,
    o: []const u8,
    written: []const u8,
    events: *records.Events,
) !void {
    const file = try std.fmt.allocPrint(a, "{d}-{s}", .{ n, std.fs.path.basename(o) });
    const prev = try std.fs.path.join(a, &.{ dir, "previous", file });
    const kept = (try sys.lstat(gpa, prev)) orelse return;
    if (try sys.lstat(gpa, o)) |_| {
        const failed_dir = try std.fs.path.join(a, &.{ dir, "failed" });
        sys.mkdir(gpa, failed_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        try sys.rename(gpa, o, try std.fs.path.join(a, &.{ failed_dir, file }));
    }
    try putBack(gpa, prev, o);
    events.emit("output_restored", .{ .rule = rule, .path = written, .moved_from = prev, .bytes = kept.size });
}

fn takeResults(
    decide: *plan.Context,
    mask: []const bool,
    from: []const u8,
    launch_dir: []const u8,
    opts: Options,
    events: *records.Events,
    why: *[]const u8,
) ![]const bool {
    const gpa = decide.gpa;
    const a = decide.a;
    const began = sys.monoNs();
    const here = try decide.decideAll(mask);
    for (here, mask) |d, m| {
        if (m and d.run) break;
    } else return &.{};
    const src = try taking.Source.open(gpa, a, from, decide.wf, try std.fs.path.join(a, &.{ launch_dir, "workflow" }), true, why);
    defer src.deinit();
    const lookalikes = try src.copied(a, opts.copied, mask);
    if (lookalikes > 0) {
        var note: std.Io.Writer.Allocating = .init(a);
        try plan.writeCopiesNote(&note.writer, lookalikes, from);
        std.debug.print("kanit: {s}", .{note.written()});
    }
    var choice = taking.choose(decide, src, mask, here, true) catch |err| {
        if (err == error.Unreadable and src.ids.problem.len > 0) why.* = try a.dupe(u8, src.ids.problem);
        return err;
    };
    const space = try sys.space(gpa, decide.wf.root);
    const t = taking.carry(
        decide,
        src,
        &choice,
        launch_dir,
        opts.min_free_disk_mib orelse schedule.diskFloor(space.total_mib),
        why,
    ) catch |err| switch (err) {
        error.OutOfMemory, error.Refused, error.Unreadable => return err,
        else => {
            why.* = try std.fmt.allocPrint(a, "{s}: {s}", .{ sys.failedPath(err) orelse from, sys.errorText(err) });
            return error.Refused;
        },
    };
    events.emit("results_taken", .{
        .from = from,
        .rules = t.rules,
        .waiting = t.waiting,
        .files = t.files,
        .undeclared = t.undeclared,
        .unreadable = t.unreadable,
        .bytes = t.bytes,
        .copied_bytes = t.copied_bytes,
        .seconds = secondsSince(began),
    });
    decide.rebuild = .empty;
    const came = try a.alloc(bool, mask.len);
    for (came, 0..) |*c, i| c.* = choice.comes(i);
    if (opts.quiet) return came;
    if (t.rules + t.waiting == 0) {
        std.debug.print("kanit: nothing to take from {s}; kanit plan --from {s} --rules says why\n", .{ from, try naming.quoted(a, from) });
        return came;
    }
    std.debug.print("kanit: took {d} {s} from {s}", .{ t.rules, units.plural(t.rules, "result", "results"), from });
    if (t.undeclared > 0) std.debug.print(", with {d} undeclared {s}", .{ t.undeclared, units.plural(t.undeclared, "file", "files") });
    std.debug.print("\n", .{});
    if (t.waiting > 0)
        std.debug.print(
            "kanit: {d} more came along and {s} if the rules before {s} write the same bytes again\n",
            .{ t.waiting, units.plural(t.waiting, "counts", "count"), units.plural(t.waiting, "it", "them") },
        );
    if (t.unreadable > 0)
        std.debug.print(
            "kanit: {d} undeclared {s} beside them could not be read, and stayed there\n",
            .{ t.unreadable, units.plural(t.unreadable, "file or folder", "files or folders") },
        );
    return came;
}

fn budgetReason(reason: []const u8) bool {
    for ([_][]const u8{ "jobs", "threads", "memory" }) |r| if (std.mem.eql(u8, reason, r)) return true;
    return std.mem.startsWith(u8, reason, "group:");
}

const version_output_max = 4096;
const versions_wait_ns: i128 = 5 * std.time.ns_per_s;

const diagnostics_max = 64 * 1024;

const sample_interval_ns: i128 = 5 * std.time.ns_per_s;

fn watchModified(path: [:0]const u8) !sys.Fd {
    const fd: sys.Fd = @intCast(try sys.check(linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK)));
    errdefer sys.close(fd);
    _ = try sys.check(linux.inotify_add_watch(fd, path, linux.IN.MODIFY));
    return fd;
}

fn groupIndex(wf: *const workflow.Workflow, name: []const u8) usize {
    for (wf.groups, 0..) |g, i| if (std.mem.eql(u8, g.name, name)) return i;
    unreachable;
}

fn protectArgv(gpa: Allocator, a: Allocator, tree: cgroup.Tree, mib: u64, path_env: []const u8) ?[]const []const u8 {
    const systemctl = (process.findProgram(gpa, a, path_env, "systemctl") catch return null) orelse return null;
    const unit = std.fs.path.basename(tree.root);
    const prop = std.fmt.allocPrint(a, "MemoryLow={d}M", .{mib}) catch return null;
    return a.dupe([]const u8, &.{ systemctl, "--user", "set-property", "--runtime", unit, prop }) catch null;
}

fn protectScope(gpa: Allocator, a: Allocator, tree: cgroup.Tree, mib: u64, path_env: []const u8, envp: *const process.Vec, devnull: sys.Fd) bool {
    const argv = protectArgv(gpa, a, tree, mib, path_env) orelse return false;
    var status: u32 = 0;
    _ = process.capture(a, argv, envp, devnull, &status) catch return false;
    return true;
}

fn scratchOf(a: Allocator, attempt_dir: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ attempt_dir, "scratch" });
}

fn usedMib(r: *const workflow.Rule, t: *const Task, counters: ?cgroup.Counters, reaped: process.Reaped) ?f64 {
    const mib = 1048576.0;
    if (counters) |c| if (c.memory_peak) |p| {
        const peak = @as(f64, @floatFromInt(p)) / mib;
        if (c.oom_kill > 0) return peak;
        if (r.shared.len > 0 or r.container != null) return if (t.anon_peak) |b| @as(f64, @floatFromInt(b)) / mib else peak;
    };
    const rss = @as(f64, @floatFromInt(reaped.usage.maxrss)) / 1024.0;
    const anon = if (t.anon_peak) |b| @as(f64, @floatFromInt(b)) / mib else 0;
    if (anon > rss) return anon;
    if (reaped.usage.maxrss > t.engine_rss_kib) return rss;
    return null;
}

fn taskCpu(counters: ?cgroup.Counters, reaped: process.Reaped) f64 {
    return cgroupCpu(counters) orelse reaped.cpuSeconds();
}

fn cgroupCpu(counters: ?cgroup.Counters) ?f64 {
    const c = counters orelse return null;
    const us = c.cpu_usage_usec orelse return null;
    return @as(f64, @floatFromInt(us)) / 1e6;
}

const EngineCost = struct { cpu_s: f64, max_rss_mib: f64 };

const Summary = struct {
    v: u32 = records.record_version,
    engine: []const u8,
    engine_key: u32 = state.engine_key,
    launch: []const u8,
    status: []const u8,
    exit_status: u8,
    counts: struct {
        completed: usize = 0,
        reused: usize = 0,
        failed: usize = 0,
        blocked: usize = 0,
        cancelled: usize = 0,
        not_started: usize = 0,
        running: usize = 0,
        waiting: usize = 0,
        pending: usize = 0,
    },
    selected: usize,
    elapsed_s: f64,
    finished: []const u8,
    @"error": ?[]const u8,
    engine_cost: EngineCost,
    launch_dir: []const u8,
    failures: []const Failure = &.{},
    changed_outputs: []const ChangedOutput = &.{},
    previous_bytes: u64 = 0,
    taken: usize = 0,
};

const Failure = struct { rule: []const u8, status: []const u8, reason: []const u8, stderr: ?[]const u8, diagnostics: []const []const u8 };
const ChangedOutput = struct { rule: []const u8, path: []const u8 };

fn writePage(gpa: Allocator, path: []const u8, launch_dir: []const u8, given: model.Snapshot) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try html.writeFileWith(gpa, arena.allocator(), path, launch_dir, null, given);
}

fn writeSummary(gpa: Allocator, a: Allocator, events: *records.Events, s: Summary) !void {
    events.emit("launch_finished", .{ .status = s.status, .counts = s.counts, .elapsed_s = s.elapsed_s, .@"error" = s.@"error" });
    try records.writeJson(gpa, try std.fs.path.join(a, &.{ s.launch_dir, "summary.json" }), s);
}

fn engineMaxRssKib() i64 {
    var ru: linux.rusage = undefined;
    _ = linux.getrusage(linux.rusage.SELF, &ru);
    return ru.maxrss;
}

fn engineCost() EngineCost {
    var ru: linux.rusage = undefined;
    _ = linux.getrusage(linux.rusage.SELF, &ru);
    const cpu = @as(f64, @floatFromInt(ru.utime.sec + ru.stime.sec)) + @as(f64, @floatFromInt(ru.utime.usec + ru.stime.usec)) / 1e6;
    return .{ .cpu_s = cpu, .max_rss_mib = @as(f64, @floatFromInt(ru.maxrss)) / 1024.0 };
}

fn findBash(gpa: Allocator) ?[:0]const u8 {
    for ([_][:0]const u8{ "/bin/bash", "/usr/bin/bash", "/usr/local/bin/bash" }) |p| {
        if (sys.exists(gpa, p)) return p;
    }
    return null;
}

// --- A launch ---

const Launch = struct {
    gpa: Allocator,
    a: Allocator,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
    opts: Options,
    environ: *const std.process.Environ.Map,
    here: []const u8,
    rec: []const u8,
    id: []const u8,
    dir: []const u8,
    engine_id: []const u8,
    events: records.Events,
    opened_ns: i128,
    selected: usize,
    max_threads: u32,
    max_memory_mib: u64,
    max_jobs: u32,
    refused: Outcome = .failed,

    fn open(
        gpa: Allocator,
        a: Allocator,
        wf: *const workflow.Workflow,
        g: *const graph.Graph,
        mask: []const bool,
        opts: Options,
        environ: *const std.process.Environ.Map,
    ) !Launch {
        const opened_ns = sys.monoNs();
        const max_threads = opts.max_threads orelse defaultThreads(opts.ceiling);
        const rec = try records.recordsDir(a, wf.root);
        const made = try records.newLaunch(gpa, a, rec);
        try sys.writeFile(gpa, try std.fs.path.join(a, &.{ made.dir, "workflow" }), wf.source);
        var events = try records.Events.open(gpa, made.dir);
        errdefer events.close();
        const exe_digest = try sys.sha256File(gpa, sys.self_exe);
        var self: Launch = .{
            .gpa = gpa,
            .a = a,
            .wf = wf,
            .g = g,
            .mask = mask,
            .opts = opts,
            .environ = environ,
            .here = sys.cwd(a) catch "",
            .rec = rec,
            .id = made.id,
            .dir = made.dir,
            .engine_id = try std.fmt.allocPrint(a, "kanit {s} sha256:{s}", .{ version, &exe_digest }),
            .events = events,
            .opened_ns = opened_ns,
            .selected = std.mem.count(bool, mask, &.{true}),
            .max_threads = max_threads,
            .max_memory_mib = opts.max_memory_mib orelse defaultMemoryMib(gpa, opts.ceiling),
            .max_jobs = opts.jobs orelse max_threads,
        };
        try self.writeOptions();
        return self;
    }

    fn close(self: *Launch) void {
        self.events.close();
    }

    fn writeOptions(self: *Launch) !void {
        try records.writeJson(self.gpa, try self.path("launch.json"), .{
            .v = records.record_version,
            .engine = self.engine_id,
            .engine_key = state.engine_key,
            .launch = self.id,
            .workflow = self.wf.path,
            .workflow_sha256 = &sys.sha256Bytes(self.wf.source),
            .workflow_name = self.wf.name,
            .workflow_version = self.wf.version,
            .workdir = self.wf.root,
            .started = try records.timeText(self.a, sys.realNs()),
            .max_threads = self.max_threads,
            .max_memory_mib = self.max_memory_mib,
            .jobs = self.max_jobs,
            .isolation = self.opts.isolation,
            .keep_going = self.opts.keep_going,
            .rerun = self.opts.rerun,
            .from = self.opts.from,
            .copied = self.opts.copied,
            .retry = self.opts.retry,
            .timeout_s = self.opts.timeout_s,
            .input_manifest = self.opts.input_manifest,
            .pass_env = self.opts.pass_env,
            .thread_overrides = self.opts.thread_overrides,
            .slice = self.opts.slice,
            .selected = self.selected,
        });
    }

    fn path(self: *const Launch, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.a, &.{ self.dir, name });
    }

    fn pathEnv(self: *const Launch) []const u8 {
        return process.searchPath(self.environ);
    }

    fn seconds(self: *const Launch) f64 {
        return secondsSince(self.opened_ns);
    }

    fn refuse(self: *Launch, outcome: Outcome, comptime reason: []const u8, args: anytype) anyerror {
        return self.refuseFor(outcome, try std.fmt.allocPrint(self.a, reason, args), &.{});
    }

    fn refuseFor(self: *Launch, outcome: Outcome, reason: []const u8, changed: []const ChangedOutput) anyerror {
        std.debug.print("kanit: {s}\n", .{reason});
        self.events.emit("launch_refused", .{ .reason = reason });
        const summary: Summary = .{
            .engine = self.engine_id,
            .launch = self.id,
            .status = "refused",
            .exit_status = @intFromEnum(outcome),
            .counts = .{ .not_started = self.selected },
            .selected = self.selected,
            .elapsed_s = self.seconds(),
            .finished = try records.timeText(self.a, sys.realNs()),
            .@"error" = reason,
            .engine_cost = engineCost(),
            .launch_dir = self.dir,
            .changed_outputs = changed,
        };
        try writeSummary(self.gpa, self.a, &self.events, summary);
        if (self.opts.json) try self.printJson(summary);
        self.refused = outcome;
        return error.Refused;
    }

    fn printJson(self: *const Launch, summary: Summary) !void {
        var w: std.Io.Writer.Allocating = .init(self.gpa);
        defer w.deinit();
        try w.writer.print("{f}\n", .{std.json.fmt(summary, .{})});
        try sys.writeAll(1, w.written());
    }

    // --- Checks before anything runs ---

    fn checkInputs(self: *Launch, ids: *state.Identities) !void {
        for (self.wf.rules, self.mask) |r, on| if (on) for (r.input_abs, r.input) |in, written| {
            if (self.g.produces(in)) continue;
            const id = ids.get(in) catch |err| return if (err == error.Unreadable)
                self.refuse(.invalid, "rule {s}: {s}", .{ r.name, ids.problem })
            else
                err;
            if (id == null)
                return self.refuse(
                    .invalid,
                    "missing input of rule {s}: {s} (input paths are relative to {s}); create it, or fix the path",
                    .{ r.name, written, self.wf.root },
                );
        };
    }

    fn checkOutputs(self: *Launch, st: *state.State, ids: *state.Identities) !void {
        var changed: std.ArrayList(ChangedOutput) = .empty;
        var copies: usize = 0;
        for (self.wf.rules, self.mask) |r, on| {
            if (!on) continue;
            const e = st.data.rules.map.getPtr(r.name) orelse continue;
            for (e.outputs, 0..) |o, k| {
                switch (try state.checkOutput(self.gpa, ids, o)) {
                    .intact, .missing => continue,
                    .refreshed => |now| {
                        const outs = try st.allocator().dupe(state.Output, e.outputs);
                        outs[k].id = try st.allocator().dupe(u8, now);
                        e.outputs = outs;
                        self.events.emit("output_identity_refreshed", .{ .rule = r.name, .path = o.path });
                        continue;
                    },
                    .changed => if (self.opts.forced(r.name)) continue,
                }
                try changed.append(self.a, .{ .rule = r.name, .path = o.path });
                self.events.emit("output_changed", .{ .rule = r.name, .path = o.path });
                if (try plan.isCopy(ids, o.path, o.id))
                    copies += 1
                else
                    std.debug.print("kanit: output of completed rule {s} changed since it was recorded: {s}\n", .{ r.name, o.path });
            }
        }
        if (changed.items.len == 0) return;
        const reason = if (copies == changed.items.len) try self.copiesReason(copies) else try self.changedReason(changed.items);
        return self.refuseFor(.failed, reason, changed.items);
    }

    fn copiesReason(self: *const Launch, n: usize) ![]const u8 {
        const look = units.plural(n, "output looks like a copy", "outputs look like copies");
        return std.fmt.allocPrint(
            self.a,
            "{d} recorded {s}, with the recorded size and modification time; if this folder was copied, kanit verify{s} --copied lets its results be reused, and --rerun runs every rule again",
            .{ n, look, try naming.dirOption(self.a, self.here, self.wf.root) },
        );
    }

    fn changedReason(self: *const Launch, changed: []const ChangedOutput) ![]const u8 {
        const shown_max = 5;
        var rules: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (changed) |c| try rules.put(self.a, c.rule, {});
        var again: std.Io.Writer.Allocating = .init(self.a);
        for (rules.keys()[0..@min(rules.count(), shown_max)], 0..) |rule, k|
            try again.writer.print("{s}--rerun-rule {s}", .{ if (k == 0) "" else " ", rule });
        const more = rules.count() -| shown_max;
        if (more > 0) try again.writer.print(" (and {d} more {s})", .{ more, units.plural(more, "rule", "rules") });
        const one = changed.len == 1;
        const which = if (one) "a recorded output" else try std.fmt.allocPrint(self.a, "{d} recorded outputs", .{changed.len});
        return std.fmt.allocPrint(
            self.a,
            "{s} changed outside kanit ({s}{s}); to run {s} again, keeping the earlier bytes in previous/, run with {s}, or with --rerun for every rule",
            .{
                which,
                if (one) "" else "first ",
                changed[0].path,
                if (one) "the rule that wrote it" else "the rules that wrote them",
                again.written(),
            },
        );
    }

    fn checkManifestFile(self: *Launch, st: *state.State, ids: *state.Identities) !void {
        const file = self.opts.input_manifest orelse return;
        var notes: std.Io.Writer.Allocating = .init(self.gpa);
        defer notes.deinit();
        const m = try checkManifest(self.gpa, st, ids, file, true, &notes.writer);
        std.debug.print("{s}", .{notes.written()});
        self.events.emit("inputs_checked", .{
            .manifest = file,
            .files = m.files,
            .files_read = m.read,
            .bytes_read = m.bytes_read,
            .seconds = m.seconds,
            .ok = m.ok,
        });
        if (!m.usable) return self.refuse(.invalid, "the input manifest cannot be used", .{});
        if (!m.ok) return self.refuse(.failed, "inputs do not match the input manifest", .{});
    }

    fn setupCgroups(self: *Launch) !?cgroup.Tree {
        if (!self.opts.isolation) return null;
        return cgroup.setup(self.gpa, self.a) catch |err| return switch (err) {
            error.NotDelegated => self.refuse(
                .invalid,
                "the run's scope cannot create cgroups for attempts: delegate the cpu, memory and pids controllers to the systemd user manager (see Installation), or use --no-isolation",
                .{},
            ),
            else => self.refuse(.invalid, "cannot set up the run's cgroup: {s}", .{sys.errorText(err)}),
        };
    }

    const Images = struct {
        podman: ?[]const u8 = null,
        ids: std.StringHashMapUnmanaged([]const u8) = .empty,
        digests: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    };

    fn findImages(self: *Launch, envp: *const process.Vec, devnull: sys.Fd) !Images {
        var out: Images = .{};
        const refs = try container.imageRefs(self.a, self.wf, self.mask);
        if (refs.len == 0) return out;
        const began = sys.monoNs();
        const podman = (try container.findPodman(self.gpa, self.a, self.pathEnv())) orelse
            return self.refuse(.invalid, "the workflow has container rules but podman is not on PATH", .{});
        out.podman = podman;
        var unresolved: ?container.Unresolved = null;
        out.ids = try container.resolveImages(self.a, podman, refs, envp, devnull, &unresolved, &out.digests);
        if (unresolved) |u| return self.refuseFor(.invalid, try u.text(self.a), &.{});
        const removed = try container.removeLeftovers(self.a, podman, self.wf.root, envp, devnull);
        self.events.emit("containers_checked", .{ .images = out.ids.count(), .leftovers_removed = removed, .seconds = secondsSince(began) });
        return out;
    }

    // --- What runs ---

    fn takeFrom(self: *Launch, decide: *plan.Context) ![]const bool {
        const from = self.opts.from orelse return &.{};
        var why: []const u8 = decide.ids.problem;
        return takeResults(decide, self.mask, from, self.dir, self.opts, &self.events, &why) catch |err| return switch (err) {
            error.Refused => self.refuse(.invalid, "cannot take results with --from: {s}", .{why}),
            error.Unreadable => self.refuseFor(.invalid, if (why.len > 0) why else decide.ids.problem, &.{}),
            else => err,
        };
    }

    fn checkBudget(self: *Launch, runs: []const bool) ![]const ?schedule.SharedSize {
        var failure: []const u8 = "";
        const strict = schedule.sharedSizes(self.gpa, self.a, self.wf, runs, runs, &failure) catch |err|
            return if (err == error.Unmeasurable) self.refuseFor(.invalid, failure, &.{}) else err;
        const sizes = schedule.sharedSizes(self.gpa, self.a, self.wf, self.mask, runs, &failure) catch |err|
            if (err == error.Unmeasurable) strict else return err;
        for (self.wf.rules, runs) |r, run_it| {
            if (!run_it) continue;
            if (r.threads > self.max_threads) {
                const by_option = overridden(self.opts.thread_overrides, r.labels.step);
                const lower = if (by_option) try std.fmt.allocPrint(self.a, "--threads {s}", .{r.labels.step}) else "the rule's threads";
                return self.refuse(
                    .invalid,
                    "rule {s} requests {d} threads; the run allows {d}: raise --max-threads, or lower {s}",
                    .{ r.name, r.threads, self.max_threads, lower },
                );
            }
            const need = schedule.neededMib(&r, sizes);
            if (need <= self.max_memory_mib) continue;
            const with: []const u8 = if (r.shared_index.len > 0 and r.container != null)
                " with its shared inputs and its Podman client"
            else if (r.shared_index.len > 0)
                " with its shared inputs"
            else if (r.container != null)
                " with its Podman client"
            else
                "";
            return self.refuse(
                .invalid,
                "rule {s} needs {d} MiB{s}; the run allows {d} MiB: raise --max-memory, or lower the rule's memory",
                .{ r.name, need, with, self.max_memory_mib },
            );
        }
        return sizes;
    }

    fn note(self: *Launch, decide: *plan.Context, decisions: []const plan.Decision, runs: []const bool, copied: usize) !void {
        const a = self.a;
        var notes: std.Io.Writer.Allocating = .init(a);
        try lint.earlierNames(a, &notes.writer, self.wf, runs);
        try lint.unquoted(a, &notes.writer, self.wf, runs);
        if (copied > 0 and std.mem.indexOfScalar(bool, runs, true) != null) try plan.writeCopiesNote(&notes.writer, copied, null);
        const changed_since = try decide.stale(decisions, self.mask);
        try plan.writeStale(&notes.writer, decide, changed_since);
        for (changed_since) |s| self.events.emit("undeclared_changed", .{ .rule = self.wf.rules[s.rule].name, .path = s.path });
        const reused = try a.alloc(bool, self.wf.rules.len);
        for (reused, decisions, self.mask) |*x, d, on| x.* = on and !d.run;
        if (try decide.env.unnamed(decide.st, self.wf.rules, reused)) |u| {
            try plan.writePrograms(&notes.writer, u);
            self.events.emit("programs_moved", .{ .count = u.count, .name = u.first.name, .was = u.first.was, .now = u.first.now });
        }
        var lines = std.mem.tokenizeScalar(u8, notes.written(), '\n');
        while (lines.next()) |line| std.debug.print("kanit: {s}\n", .{line});
    }

    fn makeHolders(self: *Launch, sizes: []const ?schedule.SharedSize) ![]Holder {
        const holders = try self.a.alloc(Holder, self.wf.shared.len);
        for (holders, self.wf.shared, sizes, 0..) |*h, s, known, hi| {
            h.* = .{ .bytes = 0, .mib = 0, .reserve_mib = 0, .measured = false };
            if (known) |z| h.* = .{ .bytes = z.bytes, .mib = z.mib, .reserve_mib = z.reserve_mib, .measured = z.written_by == null };
            if (s.isService()) {
                h.measured = true;
                continue;
            }
            var writers: std.ArrayList(usize) = .empty;
            for (self.mask, 0..) |on, i| if (on and self.wf.writesShared(i, hi)) try writers.append(self.a, i);
            h.writers = writers.items;
        }
        return holders;
    }

    fn protectShared(self: *Launch, tree: cgroup.Tree, holders: []const Holder, envp: *const process.Vec, devnull: sys.Fd) void {
        var mib: u64 = 0;
        for (holders) |h| mib += h.mib;
        if (mib == 0) return;
        const ok = protectScope(self.gpa, self.a, tree, mib, self.pathEnv(), envp, devnull);
        self.events.emit("memory_protected", .{ .memory_low_mib = mib, .ok = ok });
    }

    // --- From start to end ---

    fn run(self: *Launch) !Outcome {
        const gpa = self.gpa;
        const a = self.a;
        const wf = self.wf;
        var st = state.loadRecorded(gpa, a, self.rec) catch |err| switch (err) {
            error.UnsupportedState, error.CorruptState, error.UnsupportedLog, error.CorruptLog => return self.refuseFor(
                .invalid,
                (try state.loadErrorText(a, err, self.rec)).?,
                &.{},
            ),
            else => return err,
        };
        defer st.deinit();
        var ids = state.Identities.init(gpa);
        defer ids.deinit();
        ids.restored = &st.data.restored;
        try self.checkInputs(&ids);
        ids.removed = &st.data.removed;
        const copied = try plan.countCopies(a, &st, &ids, wf, self.mask);
        recoverPrevious(gpa, a, wf, self.rec, self.id, &ids, &self.events) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => std.debug.print("kanit: cannot put back the earlier outputs a killed launch moved aside: {s}\n", .{sys.errorText(err)}),
        };
        try self.checkOutputs(&st, &ids);
        try self.checkManifestFile(&st, &ids);

        var journal = try records.Journal.open(gpa, self.rec);
        defer journal.close();
        const tree = try self.setupCgroups();
        const env_text = try state.envText(a, self.environ, self.opts.pass_env);
        const devnull = try sys.openRead(gpa, "/dev/null");
        defer sys.close(devnull);
        const envp = try process.Vec.init(a, try state.hostEnv(a, self.environ, self.opts.pass_env));
        const images = try self.findImages(&envp, devnull);

        var decide: plan.Context = try .init(gpa, a, wf, self.g, &st, &ids, env_text, self.environ);
        decide.rerun = self.opts.rerun;
        decide.rerun_rules = self.opts.rerun_rules;
        decide.checks = self.opts.check_reads;
        decide.extras = try container.ruleExtras(a, wf, &images.ids);
        const came = try self.takeFrom(&decide);
        var cut = try state.Cutoff.init(a, gpa, wf, &st, &ids, true);
        const decisions = decide.decideAll(self.mask) catch |err|
            return if (err == error.Unreadable) self.refuseFor(.invalid, ids.problem, &.{}) else err;
        const runs = try a.alloc(bool, wf.rules.len);
        for (runs, decisions, self.mask) |*r, d, on| r.* = on and d.run;
        const rebuild = try a.alloc(bool, wf.rules.len);
        for (rebuild, 0..) |*r, i| r.* = decide.rebuild.contains(i);
        const sizes = try self.checkBudget(runs);
        try self.note(&decide, decisions, runs, copied);

        const holders = try self.makeHolders(sizes);
        if (tree) |t| self.protectShared(t, holders, &envp, devnull);
        const containers_cg = if (images.podman != null and tree != null)
            cgroup.create(gpa, a, tree.?, "containers", .{}) catch |err|
                return self.refuse(.invalid, "cannot create the cgroup for container clients: {s}", .{sys.errorText(err)})
        else
            null;
        const sigfd = try process.setupSignals();
        defer sys.close(sigfd);
        const bash = findBash(gpa) orelse return self.refuse(.invalid, "bash not found", .{});

        var engine: Engine = .{
            .gpa = gpa,
            .a = a,
            .wf = wf,
            .g = self.g,
            .mask = self.mask,
            .opts = self.opts,
            .budget = .{ .threads = self.max_threads, .memory_mib = self.max_memory_mib, .jobs = self.max_jobs },
            .tasks = try a.alloc(Task, wf.rules.len),
            .wake = .initContext(&.{}),
            .holders = holders,
            .path_env = self.pathEnv(),
            .folders = .init(gpa, &ids),
            .came = came,
            .st = &st,
            .ids = &ids,
            .cut = &cut,
            .events = &self.events,
            .journal = &journal,
            .launch_dir = self.dir,
            .launch_id = self.id,
            .engine_id = state.engine_key_text,
            .env_text = env_text,
            .env = &decide.env,
            .envp = envp,
            .podman = images.podman,
            .containers_cg = containers_cg,
            .images = images.ids,
            .image_digests = images.digests,
            .rebuild = rebuild,
            .planned = runs,
            .extras = decide.extras,
            .bash = bash,
            .devnull = devnull,
            .tree = tree,
            .network = null,
            .sigfd = sigfd,
            .selected = self.selected,
            .names = try naming.Names.init(a, wf.rules),
            .log = logging.Log.init(gpa, units.Zone.load(gpa, a, self.environ.get("TZ"))),
            .footer_text = .init(gpa),
            .start_mono = self.opened_ns,
        };
        defer engine.deinit();
        try engine.prepareTasks();
        try self.isolate(&engine);
        try engine.openControl();
        if (self.opts.check_reads) engine.watchReads();
        try self.openLog(&engine);
        try self.announce(&engine);
        engine.runToEnd();
        return self.conclude(&engine);
    }

    fn isolate(self: *Launch, engine: *Engine) !void {
        if (engine.tree) |t| {
            engine.network = Network.start(self.gpa, self.a, &engine.envp, t.root) catch |err|
                return self.refuse(.invalid, "cannot create the run's network namespace: {s} ({s})", .{ sys.errorText(err), sys.errnoName() });
            return;
        }
        engine.guard = Guard.start(self.a, &engine.envp, engine.devnull) catch |err| {
            std.debug.print(
                "kanit: cannot start the guard of --no-isolation attempts ({s}); they may outlive a killed engine\n",
                .{sys.errorText(err)},
            );
            return;
        };
    }

    fn openLog(self: *Launch, engine: *Engine) !void {
        const marks = logging.marksFor(self.environ);
        const tty = sys.isTerminal(2);
        const cols = if (tty) sys.terminalSize(2).cols else 0;
        const table, const narrow = try self.logTables(engine, cols);
        const level: logging.Level = if (self.opts.quiet) .quiet else if (self.opts.verbose) .verbose else .normal;
        engine.log.sinks[0] = .{
            .fd = 2,
            .style = .{ .color = self.opts.color and sys.colorOn(2, self.environ), .marks = marks, .table = narrow, .cols = cols },
            .level = level,
            .terminal = tty and level != .quiet,
        };
        if (sys.openWrite(self.gpa, try self.path("launch.log"), .append)) |fd| {
            engine.log.sinks[1] = .{ .fd = fd, .owned = true, .style = .{ .marks = marks, .table = table }, .level = .verbose, .terminal = false };
        } else |err| std.debug.print("kanit: cannot create {s}/launch.log ({s}); the launch keeps no text log\n", .{ self.dir, sys.errorText(err) });
    }

    fn logTables(self: *Launch, engine: *const Engine, cols: usize) !struct { logging.Table, logging.Table } {
        const note_min = 24;
        var widths = engine.names.widths(self.mask);
        for (self.wf.shared) |s| widths.step = @max(widths.step, units.columns(s.name));
        var requests: std.ArrayList(u64) = .empty;
        var threads: u32 = 1;
        for (self.wf.rules, self.mask) |r, on| if (on) {
            try requests.append(self.a, r.memory_mib);
            threads = @max(threads, r.threads);
        };
        for (engine.holders) |h| if (h.mib > 0 or h.writers.len > 0)
            try requests.append(self.a, if (h.measured) h.mib else self.max_memory_mib);
        const bounded = self.opts.isolation;
        var table = logging.Table.of(self.selected, widths, requests.items, threads);
        if (!bounded) table = table.unbounded();
        var narrow = table;
        if (cols > 0 and cols < table.width() + note_min) {
            narrow = logging.Table.of(self.selected, widths.capped(), requests.items, threads);
            if (!bounded) narrow = narrow.unbounded();
        }
        narrow.figures = cols == 0 or cols >= narrow.width() + note_min;
        if (cols > 0) narrow = narrow.fitted(cols);
        return .{ table, narrow };
    }

    fn announce(self: *Launch, engine: *Engine) !void {
        const a = self.a;
        var chosen: std.ArrayList([]const u8) = .empty;
        for (self.wf.rules, self.mask) |r, on| if (on) try chosen.append(a, r.name);
        const shared = try a.alloc(struct { name: []const u8, path: ?[]const u8, container: ?[]const u8, bytes: ?u64 }, self.wf.shared.len);
        for (shared, self.wf.shared, engine.holders) |*x, s, h|
            x.* = .{ .name = s.name, .path = s.path_abs, .container = s.container, .bytes = if (h.measured) h.bytes else null };
        self.events.emit("launch_started", .{
            .launch = self.id,
            .selected = self.selected,
            .rules = chosen.items,
            .max_threads = self.max_threads,
            .max_memory_mib = self.max_memory_mib,
            .jobs = self.max_jobs,
            .min_free_disk_mib = engine.disk_floor_mib,
            .isolation = self.opts.isolation,
            .cgroup = if (engine.tree) |t| t.root else null,
            .shared = shared,
            .checks_s = self.seconds(),
        });
        engine.page_path = try self.path("report.html");
        const budget = try self.budgetText();
        engine.measureVersions() catch {};
        engine.dir_option = try naming.dirOption(a, self.here, self.wf.root);
        engine.latest_shown = naming.shownPath(a, try std.fs.path.join(a, &.{ self.rec, "latest" }));
        var samples: usize = 0;
        for (engine.tally.samples) |s| samples += @intFromBool(s.selected > 0);
        engine.log.opening(.{
            .version = version,
            .workflow = self.wf.name,
            .launch = self.id,
            .rules = self.selected,
            .samples = samples,
            .steps = try self.stepLines(engine),
            .budget = budget,
            .isolated = self.opts.isolation,
            .records = try std.fmt.allocPrint(a, "{s}/", .{engine.latest_shown}),
            .page = engine.page_path != null,
            .arguments = try naming.runArguments(a, self.here, self.wf.root, self.wf.path),
        });
        engine.next_beat_ns = sys.monoNs() + logging.heartbeat_ns;
    }

    fn budgetText(self: *const Launch) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.a);
        const w = &out.writer;
        try units.count(w, self.max_threads, "thread, ", "threads, ");
        try units.size(w, @floatFromInt(self.max_memory_mib));
        try w.writeAll(", ");
        try units.count(w, self.max_jobs, "job", "jobs");
        if (self.opts.max_threads == null and self.opts.max_memory_mib == null) try w.writeAll(" (the defaults)");
        return out.written();
    }

    fn stepLines(self: *const Launch, engine: *Engine) ![]const logging.StepLine {
        const shown = try self.a.alloc(?usize, engine.names.steps.len);
        @memset(shown, null);
        for (self.mask, engine.names.step_of, 0..) |on, k, i| {
            if (!on) continue;
            if (shown[k] == null or (engine.rule(shown[k].?).version == null and engine.rule(i).version != null)) shown[k] = i;
        }
        var lines: std.ArrayList(logging.StepLine) = .empty;
        for (engine.tally.steps, engine.names.steps, shown) |group, step, rule| {
            if (group.selected == 0) continue;
            const named = engine.names.tool[rule.?];
            try lines.append(self.a, .{
                .name = step.name,
                .tool = if (named.len > 0) named else step.tool,
                .rules = group.selected,
                .version = engine.versionOf(rule.?),
            });
        }
        return lines.items;
    }

    // --- The end ---

    fn conclude(self: *Launch, engine: *Engine) !Outcome {
        try engine.recheckInputs();
        for (engine.tasks, 0..) |*t, i| if (t.status == .pending or t.status == .ready) {
            engine.setStatus(i, if (engine.interrupted) .cancelled else .not_started);
            if (engine.interrupted) t.reason = after_interrupt;
        };
        engine.dirty = true;
        try engine.saveState(true);
        try records.Journal.reset(self.gpa, self.rec);
        for (engine.leftover_cgroups.items) |p| cgroup.removePath(self.gpa, p) catch {};
        if (engine.control_watch >= 0) engine.readControl() catch {};
        try engine.concludeReads();

        const summary = try self.summarize(engine);
        try writeSummary(self.gpa, self.a, &self.events, summary);
        engine.drawPage();
        try self.printSummary(engine, summary);
        return @enumFromInt(summary.exit_status);
    }

    fn summarize(self: *Launch, engine: *Engine) !Summary {
        var n: std.EnumArray(Status, usize) = .initFill(0);
        for (engine.tasks) |t| n.getPtr(t.status).* += 1;
        const failed = n.get(.failed) + n.get(.blocked) + n.get(.not_started) > 0 or engine.fatal != null;
        const outcome: Outcome = if (engine.interrupted) .interrupted else if (failed) .failed else .ok;
        const stopped = !engine.interrupted and engine.fatal == null and n.get(.failed) == 0 and n.get(.cancelled) > 0;
        return .{
            .engine = self.engine_id,
            .launch = self.id,
            .status = if (stopped) "stopped" else switch (outcome) {
                .ok => "completed",
                .interrupted => "interrupted",
                else => "failed",
            },
            .exit_status = @intFromEnum(outcome),
            .counts = .{
                .completed = n.get(.completed),
                .reused = n.get(.reused),
                .failed = n.get(.failed),
                .blocked = n.get(.blocked),
                .cancelled = n.get(.cancelled),
                .not_started = n.get(.not_started),
            },
            .selected = self.selected,
            .elapsed_s = self.seconds(),
            .finished = try records.timeText(self.a, sys.realNs()),
            .@"error" = engine.fatal,
            .previous_bytes = engine.previous_bytes,
            .taken = engine.taken,
            .engine_cost = engineCost(),
            .launch_dir = self.dir,
            .failures = try self.failures(engine),
        };
    }

    fn failures(self: *const Launch, engine: *const Engine) ![]const Failure {
        var out: std.ArrayList(Failure) = .empty;
        for (engine.tasks, self.wf.rules) |t, r| switch (t.status) {
            .failed, .blocked, .cancelled => try out.append(self.a, .{
                .rule = r.name,
                .status = @tagName(t.status),
                .reason = t.reason,
                .stderr = if (t.dir.len > 0) try std.fmt.allocPrint(self.a, "{s}/stderr.log", .{t.dir}) else null,
                .diagnostics = try records.diagnosticPaths(self.a, t.dir, t.diagnostics),
            }),
            else => {},
        };
        return out.items;
    }

    fn printSummary(self: *Launch, engine: *Engine, summary: Summary) !void {
        var source: summary_text.Source = undefined;
        const read = source.load(self.gpa, self.dir);
        defer if (read) |_| source.deinit() else |_| {};
        if (engine.log.sinks[1]) |file| {
            var text: std.Io.Writer.Allocating = .init(self.gpa);
            defer text.deinit();
            try text.writer.writeAll("\n");
            if (read) |_| summary_text.render(&source, &text.writer, .{ .marks = file.style.marks }) catch {} else |_| {}
            engine.log.raw(1, text.written());
        }
        engine.endLog();
        if (self.opts.json) return self.printJson(summary);
        try read;
        const tty = sys.isTerminal(1);
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        if (tty and engine.finished > 0 and !self.opts.quiet) try out.writer.writeAll("\n");
        try summary_text.render(&source, &out.writer, .{
            .color = self.opts.color and sys.colorOn(1, self.environ),
            .marks = logging.marksFor(self.environ),
            .cols = if (tty) sys.terminalSize(1).cols else 0,
        });
        try sys.writeAll(1, out.written());
    }
};

fn secondsSince(ns: i128) f64 {
    return units.seconds(sys.monoNs() - ns);
}

fn lockFolder(gpa: Allocator, a: Allocator, root: []const u8) !?sys.Fd {
    return lockRecords(gpa, a, root) catch |err| {
        switch (err) {
            error.Busy => std.debug.print(
                "kanit: another launch is running in {s}; watch it with kanit watch{s}, or run again after it ends\n",
                .{ root, try naming.dirOption(a, sys.cwd(a) catch "", root) },
            ),
            error.TwoRecordDirs => std.debug.print(
                "kanit: {s} holds both .kanit and .workz record directories; keep the one with the launches you want and move the other away\n",
                .{root},
            ),
            else => return err,
        }
        return null;
    };
}

fn lockRecords(gpa: Allocator, a: Allocator, root: []const u8) !sys.Fd {
    try records.migrate(gpa, a, root);
    const rec = try records.recordsDir(a, root);
    try records.makeRecordsDir(gpa, rec);
    return records.lock(gpa, rec);
}

pub fn execute(
    gpa: Allocator,
    a: Allocator,
    wf: *const workflow.Workflow,
    g: *const graph.Graph,
    mask: []const bool,
    opts: Options,
    environ: *const std.process.Environ.Map,
) !Outcome {
    const lock = (try lockFolder(gpa, a, wf.root)) orelse return .failed;
    defer sys.close(lock);
    var launch = try Launch.open(gpa, a, wf, g, mask, opts, environ);
    defer launch.close();
    return launch.run() catch |err| if (err == error.Refused) launch.refused else return err;
}

// --- The input manifest ---

pub const ManifestCheck = struct { ok: bool, usable: bool = true, files: usize = 0, read: usize = 0, bytes_read: u64 = 0, seconds: f64 = 0 };

pub fn checkManifest(gpa: Allocator, st: *state.State, ids: *state.Identities, mpath: []const u8, save: bool, notes: *std.Io.Writer) !ManifestCheck {
    const t0 = sys.monoNs();
    var res: ManifestCheck = .{ .ok = true };
    const bytes = sys.readFile(gpa, mpath) catch |err| {
        try notes.print("kanit: cannot read input manifest {s}: {s}\n", .{ mpath, sys.errorText(err) });
        return .{ .ok = false, .usable = false };
    };
    defer gpa.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{}) catch {
        try notes.print("kanit: input manifest {s} must be a JSON object of absolute paths\n", .{mpath});
        return .{ .ok = false, .usable = false };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try notes.print("kanit: input manifest {s} must be a JSON object of absolute paths\n", .{mpath});
        return .{ .ok = false, .usable = false };
    }
    const sa = st.allocator();
    var hashed_any = false;
    var it = parsed.value.object.iterator();
    while (it.next()) |e| {
        const path = e.key_ptr.*;
        res.files += 1;
        var want: []const u8 = "";
        var stamp: ?std.json.ObjectMap = null;
        switch (e.value_ptr.*) {
            .string => |s| want = s,
            .object => |o| {
                if (o.get("sha256")) |v| if (v == .string) {
                    want = v.string;
                };
                if (o.get("stamp")) |v| if (v == .object) {
                    stamp = v.object;
                };
            },
            else => {},
        }
        if (!std.fs.path.isAbsolute(path) or !std.mem.startsWith(u8, want, "sha256:") or want.len != 71) {
            try notes.print("kanit: invalid input manifest entry {s}\n", .{path});
            res.ok = false;
            continue;
        }
        if (sys.stat(gpa, path) catch null) |id| if (!id.isReg()) {
            try notes.print("kanit: input manifest entry is not a regular file: {s}\n", .{path});
            res.ok = false;
            continue;
        };
        const id_text = (ids.get(path) catch |err| switch (err) {
            error.Unreadable => {
                try notes.print("kanit: {s}\n", .{ids.problem});
                res.ok = false;
                continue;
            },
            else => return err,
        }) orelse {
            try notes.print("kanit: input manifest file is missing: {s}\n", .{path});
            res.ok = false;
            continue;
        };
        const cached = st.data.manifest.map.get(path);
        var digest: []const u8 = undefined;
        if (cached != null and std.mem.eql(u8, cached.?.id, id_text)) {
            digest = cached.?.sha256;
        } else if (stamp != null and stampMatches(stamp.?, (try sys.stat(gpa, path)).?)) {
            digest = try sa.dupe(u8, want);
            try st.data.manifest.map.put(sa, try sa.dupe(u8, path), .{ .id = try sa.dupe(u8, id_text), .sha256 = digest });
            hashed_any = true;
        } else {
            const id = (try sys.stat(gpa, path)).?;
            res.read += 1;
            res.bytes_read += id.size;
            const d = try sys.sha256File(gpa, path);
            digest = try std.fmt.allocPrint(sa, "sha256:{s}", .{&d});
            try st.data.manifest.map.put(sa, try sa.dupe(u8, path), .{ .id = try sa.dupe(u8, id_text), .sha256 = digest });
            hashed_any = true;
        }
        if (!std.mem.eql(u8, digest, want)) {
            try notes.print("kanit: input does not match its manifest digest: {s}\n", .{path});
            res.ok = false;
        }
    }
    if (save and res.ok and hashed_any) try st.save(gpa);
    res.seconds = secondsSince(t0);
    return res;
}

fn stamped(stamp: std.json.ObjectMap, key: []const u8) ?i128 {
    return switch (stamp.get(key) orelse return null) {
        .integer => |x| x,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch null,
        else => null,
    };
}

fn stampMatches(stamp: std.json.ObjectMap, id: sys.Identity) bool {
    return stamped(stamp, "ino") == @as(i128, id.ino) and stamped(stamp, "size") == @as(i128, id.size) and
        stamped(stamp, "mtime_ns") == id.mtime_ns and stamped(stamp, "ctime_ns") == id.ctime_ns;
}
