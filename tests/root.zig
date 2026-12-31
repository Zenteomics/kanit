//! Unit tests for kanit modules, one suite per area. Process behaviour is
//! checked separately by validation/process.sh with real children, cgroups
//! and signals.
const std = @import("std");
const testing = std.testing;
const kanit = @import("kanit");

test {
    testing.refAllDecls(kanit);
    testing.refAllDecls(kanit.workflow);
    testing.refAllDecls(kanit.graph);
    testing.refAllDecls(kanit.state);
    testing.refAllDecls(kanit.records);
    testing.refAllDecls(kanit.process);
    testing.refAllDecls(kanit.cgroup);
    testing.refAllDecls(kanit.plan);
    testing.refAllDecls(kanit.take);
    testing.refAllDecls(kanit.monitor);
    testing.refAllDecls(kanit.tracker);
    testing.refAllDecls(kanit.fields);
    testing.refAllDecls(kanit.flat);
    testing.refAllDecls(kanit.report);
    testing.refAllDecls(kanit.sys);
    testing.refAllDecls(kanit.run);
    testing.refAllDecls(kanit.reads);
    testing.refAllDecls(kanit.container);
    testing.refAllDecls(kanit.clean);
    testing.refAllDecls(kanit.logs);
    testing.refAllDecls(kanit.html);
    testing.refAllDecls(kanit.model);
    testing.refAllDecls(kanit.units);
    testing.refAllDecls(kanit.term);
    testing.refAllDecls(kanit.tui);
    testing.refAllDecls(kanit.views);
    testing.refAllDecls(kanit.methods);
    testing.refAllDecls(kanit.lint);
    testing.refAllDecls(kanit.named);
    testing.refAllDecls(kanit.programs);
    testing.refAllDecls(kanit.schema);
    testing.refAllDecls(kanit.prepare);
    testing.refAllDecls(kanit.cli);
    testing.refAllDecls(kanit.schedule);
    testing.refAllDecls(kanit.names);
    testing.refAllDecls(kanit.quotes);
    testing.refAllDecls(kanit.copies);
    testing.refAllDecls(kanit.find);
    testing.refAllDecls(kanit.wait);
    testing.refAllDecls(kanit.clock);
    testing.refAllDecls(kanit.log);
    testing.refAllDecls(kanit.summary);
    _ = @import("test_workflow.zig");
    _ = @import("test_reuse.zig");
    _ = @import("test_take.zig");
    _ = @import("test_copies.zig");
    _ = @import("test_named.zig");
    _ = @import("test_programs.zig");
    _ = @import("test_quotes.zig");
    _ = @import("test_engine.zig");
    _ = @import("test_views.zig");
    _ = @import("test_reports.zig");
    _ = @import("test_cli.zig");
    _ = @import("test_schedule.zig");
    _ = @import("test_names.zig");
    _ = @import("test_find.zig");
    _ = @import("test_wait.zig");
    _ = @import("test_log.zig");
    _ = @import("test_flat.zig");
}

test "[unit] - [version]: the version is a semantic version" {
    var it = std.mem.splitScalar(u8, kanit.version, '.');
    var parts: usize = 0;
    while (it.next()) |p| : (parts += 1) _ = try std.fmt.parseInt(u32, p, 10);
    try std.testing.expectEqual(@as(usize, 3), parts);
}
