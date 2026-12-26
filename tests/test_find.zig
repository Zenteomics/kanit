//! Words that name a rule: its name, its step and sample, or a file it writes.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const workflow = kanit.workflow;
const find = kanit.find;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;

const text = helpers.head ++
    "[[rules]]\nname = \"S1__trim\"\ninput = [\"in.txt\"]\noutput = [\"S1/trim.txt\"]\nlog = \"logs/trim.log\"\nshell = \"x\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"S2__trim\"\ninput = [\"in.txt\"]\noutput = [\"S2/trim.txt\"]\nbenchmark = \"S2.bench\"\nshell = \"x\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"all.txt\"\ninput = [\"S1/trim.txt\"]\noutput = [\"join.txt\"]\nshell = \"x\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"pack\"\ninput = [\"join.txt\"]\noutput = [\"all.txt\"]\nshell = \"x\"\nmemory = \"1M\"\n";

const Bench = struct {
    s: Scratch,
    arena: std.heap.ArenaAllocator,
    wf: workflow.Workflow,

    fn init(self: *Bench) !void {
        self.* = .{ .s = try .init(), .arena = .init(testing.allocator), .wf = undefined };
        _ = try self.s.dir("S1");
        try self.s.link("link", "S1");
        var problem: workflow.Problem = .{};
        self.wf = try helpers.loadText(&self.s, text, &problem);
    }

    fn deinit(self: *Bench) void {
        self.wf.deinit();
        self.arena.deinit();
        self.s.deinit();
    }

    fn expect(self: *Bench, here: []const u8, word: []const u8, want: []const u8) !void {
        const a = self.arena.allocator();
        const at = try std.fs.path.join(a, &.{ self.s.path, here });
        const got = if (try find.rule(a, &self.wf, at, word)) |i| self.wf.rules[i].name else try find.unknown(a, &self.wf, at, word);
        try testing.expectEqualStrings(want, got);
    }
};

test "[unit] - [find]: a rule is found by its name, its step and sample, and by each file it writes" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{ "S1__trim", "trim/S1", "S1/trim.txt", "./S1/../S1/trim.txt", "logs/trim.log", "link/trim.txt" }) |word| try b.expect("", word, "S1__trim");
    try b.expect("", "S2.bench", "S2__trim");
    try b.expect("", try std.fs.path.join(b.arena.allocator(), &.{ b.s.path, "S2/trim.txt" }), "S2__trim");
}

test "[unit] - [find]: a path is read from the current directory first, then as the workflow spells it, and a name wins over a path" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("S1", "trim.txt", "S1__trim");
    try b.expect("S1", "../S2/trim.txt", "S2__trim");
    try b.expect("S1", "S2/trim.txt", "S2__trim");
    try b.expect("", "all.txt", "all.txt");
    try b.expect("", "./all.txt", "pack");
}

test "[failure] - [find]: a word that names no rule says what the path is, or the name probably meant" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.expect("", "in.txt", "no rule writes in.txt; it is an input of trim/S1 and 1 more");
    try b.expect("", "trim_S2", "unknown rule 'trim_S2'; did you mean 'trim/S2'?");
    try b.expect("", "pick", "unknown rule 'pick'; did you mean 'pack'?");
    try b.expect("", "S1/stats.json", "no rule declares S1/stats.json; trim/S1 writes other files in that folder");
    try b.expect("", "wf.toml", "no rule writes wf.toml");
    try b.expect("", "nope", "unknown rule 'nope'");
    try b.expect("", "", "unknown rule ''");
}
