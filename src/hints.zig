//! The commands kanit suggests, written to work as typed from the directory
//! the reader stands in, and the paths it shows from there. `run` looks in
//! the workflow file's directory unless `-d` names another; `logs`, `watch`,
//! `report` and `clean` look in the current one.
const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

const default_workflow = "workflow.toml";

// --- Paths ---

pub fn shownPath(a: Allocator, path: []const u8) []const u8 {
    return shownFrom(sys.cwd(a) catch return path, path);
}

pub fn shownFrom(here: []const u8, path: []const u8) []const u8 {
    const below = here.len > 1 and path.len > here.len + 1 and std.mem.startsWith(u8, path, here) and path[here.len] == '/';
    return if (below) path[here.len + 1 ..] else path;
}

// --- Shell words ---

pub fn shellWord(a: Allocator, out: *std.ArrayList(u8), v: []const u8) Allocator.Error!void {
    const plain = v.len > 0 and for (v) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-./:=@%+,", c) != null)) break false;
    } else true;
    if (plain) return out.appendSlice(a, v);
    try out.append(a, '\'');
    for (v) |c| if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    try out.append(a, '\'');
}

pub fn word(a: Allocator, v: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try shellWord(a, &out, v);
    return out.items;
}

pub fn pathWord(a: Allocator, here: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, here, path)) return ".";
    const shown = shownFrom(here, path);
    return word(a, if (std.mem.startsWith(u8, shown, "-")) try std.fmt.allocPrint(a, "./{s}", .{shown}) else shown);
}

// --- Arguments ---

pub fn dirOption(a: Allocator, here: []const u8, root: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, here, root)) return "";
    return std.fmt.allocPrint(a, " -d {s}", .{try pathWord(a, here, root)});
}

pub fn fileArgument(a: Allocator, here: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, shownFrom(here, path), default_workflow)) return "";
    return std.fmt.allocPrint(a, " {s}", .{try pathWord(a, here, path)});
}

pub fn runArguments(a: Allocator, here: []const u8, root: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const file = try fileArgument(a, here, path);
    const beside = std.fs.path.dirname(path) orelse "/";
    const real = (sys.realpath(a, beside) catch null) orelse beside;
    if (std.mem.eql(u8, real, root)) return file;
    return std.fmt.allocPrint(a, "{s} -d {s}", .{ file, try pathWord(a, here, root) });
}
