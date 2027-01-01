//! Builds the kanit executable and its unit tests.
const std = @import("std");
const package = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug information") orelse (optimize != .Debug);

    const toml = b.dependency("z_toml", .{ .target = target, .optimize = optimize }).module("toml");

    const kanit = b.addModule("kanit", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    kanit.addImport("toml", toml);
    const options = b.addOptions();
    options.addOption([]const u8, "version", package.version);
    kanit.addOptions("package", options);

    const exe = b.addExecutable(.{
        .name = "kanit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });
    exe.root_module.addImport("kanit", kanit);
    b.installArtifact(exe);
    b.installFile("LICENSE", "share/doc/kanit/LICENSE");
    b.installFile("THIRD_PARTY.md", "share/doc/kanit/THIRD_PARTY.md");

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run kanit").dependOn(&run.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport("kanit", kanit);
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
