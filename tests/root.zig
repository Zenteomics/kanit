//! Unit tests for kanit modules, one suite per area. Process behaviour is
//! checked separately by validation/process.sh with real children, cgroups
//! and signals.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");

test {
    inline for (comptime std.meta.declarations(kanit)) |d| {
        const module = @field(kanit, d.name);
        if (@TypeOf(module) == type) testing.refAllDecls(module);
    }
    _ = @import("test_workflow.zig");
    _ = @import("test_reuse.zig");
    _ = @import("test_take.zig");
    _ = @import("test_commands.zig");
    _ = @import("test_engine.zig");
    _ = @import("test_views.zig");
    _ = @import("test_reports.zig");
    _ = @import("test_cli.zig");
    _ = @import("test_names.zig");
}

test "[unit] - [module]: the names that programs use to read a run stay public" {
    _ = kanit.records.recordsDir;
    _ = kanit.records.launchActive;
    _ = kanit.fields.newer;
    _ = kanit.model.load;
    _ = kanit.model.State;
    _ = kanit.model.Attempt.usedIsPeak;
    _ = kanit.model.Attempt.usedIsBound;
    _ = kanit.methods.collect;
}

test "[unit] - [version]: the version is a semantic version" {
    var it = std.mem.splitScalar(u8, kanit.version, '.');
    var parts: usize = 0;
    while (it.next()) |p| : (parts += 1) _ = try std.fmt.parseInt(u32, p, 10);
    try std.testing.expectEqual(@as(usize, 3), parts);
}
