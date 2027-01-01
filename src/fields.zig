//! Fields of JSON records: events, attempt records, summaries. A missing field,
//! or one of another type, reads as null, so a record that an earlier version
//! wrote still reads.
//!
//! `readFlat` reads one line without building a tree, for the event logs that
//! `status`, `watch` and the reports read whole. It declines every line that
//! `std.json` might read otherwise, and the caller then parses that one.
const std = @import("std");
const Value = std.json.Value;

pub fn get(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn str(v: Value, key: []const u8) ?[]const u8 {
    return strOf(get(v, key));
}

pub fn nonEmpty(v: ?Value, key: []const u8) ?[]const u8 {
    const s = str(v orelse return null, key) orelse return null;
    return if (s.len > 0) s else null;
}

pub fn int(v: Value, key: []const u8) ?i64 {
    return intOf(get(v, key));
}

pub fn whole(comptime T: type, v: Value, key: []const u8) ?T {
    return std.math.cast(T, int(v, key) orelse return null);
}

pub fn float(v: Value, key: []const u8) ?f64 {
    return number(get(v, key));
}

pub fn strOf(x: ?Value) ?[]const u8 {
    const y = x orelse return null;
    return if (y == .string) y.string else null;
}

pub fn intOf(x: ?Value) ?i64 {
    const y = x orelse return null;
    return if (y == .integer and y.integer >= 0) y.integer else null;
}

pub fn newerOf(x: ?Value, known: i64) bool {
    const y = x orelse return false;
    return y != .integer or y.integer > known;
}

pub fn number(x: ?Value) ?f64 {
    const f: f64 = switch (x orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |g| g,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(f)) f else null;
}

pub fn newer(v: Value, known: i64) bool {
    return newerOf(get(v, "v"), known);
}

// --- Flat lines ---

pub const max_fields = 40;

pub const Flat = struct {
    keys: [max_fields][]const u8 = undefined,
    values: [max_fields]Slot = undefined,
    len: usize = 0,

    const Slot = union(enum) { string: []const u8, number: []const u8, boolean: bool, null, array: []const u8 };

    fn find(self: *const Flat, key: []const u8) ?Slot {
        for (self.keys[0..self.len], self.values[0..self.len]) |k, v| if (std.mem.eql(u8, k, key)) return v;
        return null;
    }

    pub fn get(self: *const Flat, key: []const u8) ?Value {
        return switch (self.find(key) orelse return null) {
            .string => |s| .{ .string = s },
            .number => |s| Value.parseFromNumberSlice(s),
            .boolean => |b| .{ .bool = b },
            .null => .null,
            .array => null,
        };
    }

    pub fn isArray(self: *const Flat, key: []const u8) bool {
        const v = self.find(key) orelse return false;
        return v == .array;
    }

    pub fn strings(self: *const Flat, key: []const u8) Strings {
        const v = self.find(key) orelse return .{ .text = "" };
        return switch (v) {
            .array => |text| .{ .text = text[1 .. text.len - 1] },
            else => .{ .text = "" },
        };
    }
};

pub const Strings = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Strings) ?[]const u8 {
        while (true) {
            var i = space(self.text, self.at);
            if (i >= self.text.len) return null;
            if (self.text[i] == ',') i = space(self.text, i + 1);
            if (i >= self.text.len) return null;
            if (self.text[i] == '"') {
                const s = string(self.text, &i) orelse return null;
                self.at = i;
                return s;
            }
            while (i < self.text.len and self.text[i] != ',') i += 1;
            self.at = i;
        }
    }
};

pub fn readFlat(f: *Flat, line: []const u8) bool {
    f.len = 0;
    var i = space(line, 0);
    if (i >= line.len or line[i] != '{') return false;
    i = space(line, i + 1);
    if (i < line.len and line[i] == '}') return space(line, i + 1) == line.len;
    while (true) {
        if (f.len == max_fields) return false;
        const key = string(line, &i) orelse return false;
        for (f.keys[0..f.len]) |k| if (std.mem.eql(u8, k, key)) return false;
        i = space(line, i);
        if (i >= line.len or line[i] != ':') return false;
        i = space(line, i + 1);
        if (i >= line.len) return false;
        f.values[f.len] = switch (line[i]) {
            '"' => .{ .string = string(line, &i) orelse return false },
            '-', '0'...'9' => .{ .number = numberText(line, &i) orelse return false },
            't' => if (word(line, &i, "true")) .{ .boolean = true } else return false,
            'f' => if (word(line, &i, "false")) .{ .boolean = false } else return false,
            'n' => if (word(line, &i, "null")) .null else return false,
            '[' => .{ .array = array(line, &i) orelse return false },
            else => return false,
        };
        f.keys[f.len] = key;
        f.len += 1;
        i = space(line, i);
        if (i >= line.len) return false;
        switch (line[i]) {
            ',' => i = space(line, i + 1),
            '}' => return space(line, i + 1) == line.len,
            else => return false,
        }
    }
}

fn space(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\n' or line[i] == '\r')) i += 1;
    return i;
}

fn string(line: []const u8, i: *usize) ?[]const u8 {
    if (i.* >= line.len or line[i.*] != '"') return null;
    const start = i.* + 1;
    var j = start;
    var high: u8 = 0;
    while (j < line.len) : (j += 1) switch (line[j]) {
        '"' => {
            const text = line[start..j];
            if (high >= 0x80 and !std.unicode.utf8ValidateSlice(text)) return null;
            i.* = j + 1;
            return text;
        },
        '\\', 0...0x1f => return null,
        else => |c| high |= c,
    };
    return null;
}

fn numberText(line: []const u8, i: *usize) ?[]const u8 {
    const start = i.*;
    var j = start;
    if (j < line.len and line[j] == '-') j += 1;
    if (j >= line.len) return null;
    if (line[j] == '0') {
        j += 1;
    } else if (line[j] >= '1' and line[j] <= '9') {
        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
    } else return null;
    if (j < line.len and line[j] == '.') {
        j += 1;
        const digits = j;
        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
        if (j == digits) return null;
    }
    if (j < line.len and (line[j] == 'e' or line[j] == 'E')) {
        j += 1;
        if (j < line.len and (line[j] == '+' or line[j] == '-')) j += 1;
        const digits = j;
        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
        if (j == digits) return null;
    }
    i.* = j;
    return line[start..j];
}

fn array(line: []const u8, i: *usize) ?[]const u8 {
    const start = i.*;
    var j = space(line, start + 1);
    if (j < line.len and line[j] == ']') {
        i.* = j + 1;
        return line[start .. j + 1];
    }
    while (true) {
        if (j >= line.len) return null;
        switch (line[j]) {
            '"' => _ = string(line, &j) orelse return null,
            '-', '0'...'9' => _ = numberText(line, &j) orelse return null,
            't' => if (!word(line, &j, "true")) return null,
            'f' => if (!word(line, &j, "false")) return null,
            'n' => if (!word(line, &j, "null")) return null,
            else => return null,
        }
        j = space(line, j);
        if (j >= line.len) return null;
        switch (line[j]) {
            ',' => j = space(line, j + 1),
            ']' => {
                i.* = j + 1;
                return line[start .. j + 1];
            },
            else => return null,
        }
    }
}

fn word(line: []const u8, i: *usize, text: []const u8) bool {
    if (!std.mem.startsWith(u8, line[i.*..], text)) return false;
    i.* += text.len;
    return true;
}
