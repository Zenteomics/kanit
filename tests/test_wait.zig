//! How a launch is found once it has ended, and the exit status it answers with.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");
const records = kanit.records;
const helpers = @import("helpers.zig");
const Scratch = helpers.Scratch;
const launches = helpers.launches;
const refused = helpers.refused;

test "[unit] - [wait]: a launch answers with the exit status it recorded, and an older one with what its outcome and counts tell" {
    const Case = struct { summary: ?[]const u8, code: ?u8 };
    for ([_]Case{
        .{ .summary = "{\"status\":\"refused\",\"exit_status\":2}", .code = 2 },
        .{ .summary = "{\"status\":\"stopped\",\"exit_status\":0,\"counts\":{\"blocked\":1}}", .code = 0 },
        .{ .summary = "{\"status\":\"completed\",\"exit_status\":999}", .code = 1 },
        .{ .summary = "{\"status\":\"completed\",\"exit_status\":7}", .code = 1 },
        .{ .summary = "{\"status\":\"completed\"}", .code = 0 },
        .{ .summary = "{\"status\":\"interrupted\"}", .code = 130 },
        .{ .summary = refused, .code = 1 },
        .{ .summary = "{\"status\":\"failed\"}", .code = 1 },
        .{ .summary = "{\"status\":\"stopped\",\"counts\":{\"cancelled\":1,\"blocked\":0}}", .code = 0 },
        .{ .summary = "{\"status\":\"stopped\",\"counts\":{\"cancelled\":1,\"blocked\":1}}", .code = 1 },
        .{ .summary = "{}", .code = null },
        .{ .summary = "[1", .code = null },
        .{ .summary = null, .code = null },
    }) |case| {
        var s = try Scratch.init();
        defer s.deinit();
        const rec = try launches(&s, &.{case.summary});
        const dir = try std.fs.path.join(testing.allocator, &.{ rec, "launches", "L1" });
        defer testing.allocator.free(dir);
        try testing.expectEqual(case.code, try kanit.wait.exitStatus(testing.allocator, dir));
    }
}

test "[unit] - [wait]: with no engine at work the newest launch is answered at once, and a busy folder runs out of time without naming an ended launch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Scratch.init();
    defer s.deinit();
    const empty = try std.fs.path.join(a, &.{ s.path, "none" });
    try testing.expectEqual(.none, std.meta.activeTag(try kanit.wait.launch(testing.allocator, a, empty, null, null)));
    const rec = try launches(&s, &.{ "{\"status\":\"failed\"}", refused });
    try testing.expectEqualStrings("L2", std.fs.path.basename((try kanit.wait.launch(testing.allocator, a, rec, null, null)).ended));

    const fd = try records.lock(testing.allocator, rec);
    _ = try s.file(".kanit/lock", "");
    defer kanit.sys.close(fd);
    try testing.expectEqual(@as(?[]const u8, null), (try kanit.wait.launch(testing.allocator, a, rec, null, 0)).running);
    const first = try std.fs.path.join(a, &.{ rec, "launches", "L1" });
    try testing.expectEqualStrings(first, (try kanit.wait.launch(testing.allocator, a, rec, first, 0)).ended);
    _ = try s.dir(".kanit/launches/L3");
    try testing.expectEqualStrings("L3", std.fs.path.basename((try kanit.wait.launch(testing.allocator, a, rec, null, 0)).running.?));
}
