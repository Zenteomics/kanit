//! Whether a command holds a path where the shell would act on it: a path
//! with a space or a sign of the shell, outside quotes. Quotes start afresh
//! in `$( )`, also inside double quotes. Comments and here-documents are
//! passed over, since the shell splits neither.
const std = @import("std");
const Allocator = std.mem.Allocator;

const signs = " \t\n&;|<>()$`'\"\\*?[]{}";

pub fn needed(path: []const u8) bool {
    return path.len > 0 and (path[0] == '~' or path[0] == '#' or std.mem.indexOfAny(u8, path, signs) != null);
}

pub fn bare(a: Allocator, command: []const u8, path: []const u8) !bool {
    var open: std.ArrayList(u8) = .empty;
    defer open.deinit(a);
    var body_end: ?[]const u8 = null;
    var i: usize = 0;
    while (i < command.len) {
        const quoted = open.items.len > 0 and open.items[open.items.len - 1] == '"';
        if (!quoted and at(command, i, path)) return true;
        const rest = command[i..];
        switch (command[i]) {
            '\\' => i += 1,
            '\'' => if (!quoted) {
                i = std.mem.indexOfScalarPos(u8, command, i + 1, '\'') orelse return false;
            },
            '"' => if (quoted) {
                _ = open.pop();
            } else try open.append(a, '"'),
            '$' => if (std.mem.startsWith(u8, rest, "$(")) {
                try open.append(a, ')');
                i += 1;
            },
            '(' => if (!quoted) try open.append(a, ')'),
            ')' => if (!quoted) {
                _ = open.pop();
            },
            '#' => if (!quoted and (i == 0 or std.mem.indexOfScalar(u8, " \t\n;&|()", command[i - 1]) != null)) {
                i = std.mem.indexOfScalarPos(u8, command, i, '\n') orelse return false;
                continue;
            },
            '<' => if (!quoted and std.mem.startsWith(u8, rest, "<<")) {
                if (!std.mem.startsWith(u8, rest, "<<<")) body_end = delimiter(rest[2..]);
                i += std.mem.indexOfNone(u8, rest, "<").? - 1;
            },
            '\n' => if (body_end) |word| {
                body_end = null;
                if (afterBody(command, i + 1, word)) |next| {
                    i = next;
                    continue;
                }
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

fn at(command: []const u8, i: usize, path: []const u8) bool {
    if (!std.mem.startsWith(u8, command[i..], path)) return false;
    const end = i + path.len;
    return (i == 0 or !inWord(command[i - 1])) and (end == command.len or (command[end] != '/' and !inWord(command[end])));
}

fn inWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn delimiter(after: []const u8) ?[]const u8 {
    const start = std.mem.indexOfNone(u8, after, "- \t'\"\\") orelse return null;
    const end = std.mem.indexOfAnyPos(u8, after, start, " \t\n'\";&|<>()") orelse after.len;
    return if (end > start) after[start..end] else null;
}

fn afterBody(command: []const u8, from: usize, word: []const u8) ?usize {
    var start = from;
    while (start < command.len) {
        const end = std.mem.indexOfScalarPos(u8, command, start, '\n') orelse command.len;
        if (std.mem.eql(u8, std.mem.trimStart(u8, command[start..end], "\t"), word)) return end;
        start = end + 1;
    }
    return null;
}
