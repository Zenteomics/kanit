//! Paths that a command holds without the quotes they need: where the shell
//! reads them bare, and how the rules that hold them are noted.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const quotes = kanit.quotes;
const helpers = @import("helpers.zig");

fn expect(want: bool, path: []const u8, commands: []const []const u8) !void {
    for (commands) |c| if (try quotes.bare(testing.allocator, c, path) != want) {
        std.debug.print("{s} in: {s}\n", .{ path, c });
        return error.TestUnexpectedResult;
    };
}

test "[unit] - [quotes]: a path needs quotes for a space or a sign of the shell, and for ~ or # at its start" {
    for ([_][]const u8{ "my reads/a.fq", "a&b", "a;b", "it's", "a(1).txt", "a$b", "a\\b", "a\tb", "~x", "#x" }) |p| try testing.expect(quotes.needed(p));
    for ([_][]const u8{ "", "reads/a-1_2.fq.gz", "a#b", "a~", "a=b,c+d@e:f%g", "é.txt" }) |p| try testing.expect(!quotes.needed(p));
}

test "[unit] - [quotes]: a path is bare outside quotes, in a substitution inside quotes, and after an option's equals sign" {
    try expect(true, "my a", &.{ "cat my a > b", "my a", "tool --in=my a", "echo \"$(cat my a)\"", "(cat my a)", "echo 'x' \"y\" my a", "x=$(cat \"b\" my a)", "echo \"a\\\"b\" my a", "cat $PWD/my a", "cat <<E\nbody\nE\ncat my a", "a <<< 'x' my a", "echo $((1<<2)) \n my a", "cat my a;" });
    try expect(false, "my a", &.{ "cat 'my a' > b", "cat \"my a\"", "cat my\\ a", "echo \"$(cat 'my a')\"", "echo \"($x) my a\"", "true # my a", "cat <<'E'\nmy a\nE\n", "cat <<-E\n\tmy a\n\tE\n", "cat my ab", "cat xmy a", "cat my a/b", "cat 'my a", "" });
    try expect(true, "b&c.fq", &.{"cat b&c.fq"});
    try expect(false, "b&c.fq", &.{ "cat 'b&c.fq'", "cat b && c.fq" });
    try expect(true, "it's", &.{"cat it's"});
}

const text = helpers.head ++
    "[[rules]]\nname = \"S1__trim\"\ninput = [\"my reads/1.fq\"]\noutput = [\"1.txt\"]\nshell = \"cat my reads/1.fq > 1.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"S2__trim\"\ninput = [\"my reads/2.fq\", \"b&c\"]\noutput = [\"2.txt\"]\nshell = \"cat my reads/2.fq b&c > 2.txt\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"fine\"\ninput = [\"my reads/1.fq\"]\noutput = [\"o p.txt\"]\nshell = \"cat 'my reads/1.fq' > 'o p.txt'\"\nmemory = \"1M\"\n" ++
    "[[rules]]\nname = \"logs\"\noutput = [\"l.txt\"]\nlog = \"my log\"\nshell = \"touch l.txt 2> my log\"\nmemory = \"1M\"\n";

test "[unit] - [quotes]: the rules of a step are noted together, only selected ones, and a quoted path is left alone" {
    var s = try helpers.Scratch.init();
    defer s.deinit();
    var problem: kanit.workflow.Problem = .{};
    var wf = try helpers.loadText(&s, text, &problem);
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
