//! Compose interpolation. Explicit process variables take precedence over
//! the local .env. Never include a substituted value in an error message.
const std = @import("std");
const mem = std.mem;
const syntax = @import("buildsyntax.zig");
const Bytes = []const u8;
const Env = @This();
arena: mem.Allocator,
host: ?*const std.process.Environ.Map = null,
values: syntax.Vars = .empty,
remaining: usize = 8 * 1024 * 1024,

pub fn get(self: *const Env, key: Bytes) ?Bytes {
    if (self.host) |host| if (host.get(key)) |v| return v;
    return self.values.get(key);
}

pub fn load(self: *Env, text: Bytes) !void {
    var lines = mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var s = syntax.trim(raw);
        if (s.len == 0 or s[0] == '#') continue;
        if (mem.cutPrefix(u8, s, "export ")) |rest| s = rest;
        const kv = mem.cutScalar(u8, s, '=') orelse return error.InvalidDotEnv;
        const key = syntax.trim(kv[0]);
        if (!syntax.nameValid(key)) return error.InvalidDotEnv;
        var value = syntax.trim(kv[1]);
        var literal = false;
        if (value.len != 0 and (value[0] == '\'' or value[0] == '"')) {
            const quote = value[0];
            const last = mem.findScalarLast(u8, value, quote) orelse return error.InvalidDotEnv;
            if (last == 0) return error.InvalidDotEnv;
            const comment = syntax.trim(value[last + 1 ..]);
            if (comment.len != 0 and comment[0] != '#') return error.InvalidDotEnv;
            value = value[1..last];
            literal = quote == '\'';
        } else if (mem.find(u8, value, " #")) |at| value = syntax.trim(value[0..at]);
        if (!literal) value = try self.expand(value, 0);
        try self.values.put(self.arena, key, value);
    }
}

fn replacement(self: *Env, expr: Bytes, depth: u8) !Bytes {
    const split = mem.findAny(u8, expr, ":-?+") orelse expr.len;
    const key = expr[0..split];
    if (!syntax.nameValid(key)) return error.InvalidComposeVariable;
    const value = self.get(key);
    if (split == expr.len) {
        if (value == null) std.debug.print("zctr: variable {s} is unset, using an empty string\n", .{key});
        return value orelse "";
    }
    const colon = expr[split] == ':';
    const pos = split + @as(usize, @intFromBool(colon));
    if (pos >= expr.len) return error.InvalidComposeVariable;
    const present = value != null and (!colon or value.?.len != 0);
    switch (expr[pos]) {
        '-' => if (present) return value.?,
        '+' => if (!present) return "",
        '?' => {
            if (present) return value.?;
            const raw_msg = expr[pos + 1 ..];
            if (raw_msg.len > 0) {
                var clean: std.ArrayList(u8) = .empty;
                for (raw_msg) |c| {
                    if (c >= 0x20 and c != 0x7f) try clean.append(self.arena, c);
                }
                if (clean.items.len > 0) {
                    std.debug.print("zctr: required variable {s}: {s}\n", .{ key, clean.items });
                    return error.MissingComposeVariable;
                }
            }
            std.debug.print("zctr: required variable {s} is unset\n", .{key});
            return error.MissingComposeVariable;
        },
        else => return error.InvalidComposeVariable,
    }
    return self.expand(expr[pos + 1 ..], depth + 1);
}

pub fn expand(self: *Env, value: Bytes, depth: u8) anyerror!Bytes {
    if (depth > 12) return error.ExpansionLimit;
    if (mem.findScalar(u8, value, '$') == null) return value;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] != '$' or i + 1 == value.len) {
            try out.append(self.arena, value[i]);
        } else if (value[i + 1] == '$') {
            try out.append(self.arena, '$');
            i += 1;
        } else if (value[i + 1] == '{') {
            var end = i + 2;
            var braces: usize = 1;
            while (end < value.len) : (end += 1) {
                if (value[end] == '{') braces += 1;
                if (value[end] == '}') braces -= 1;
                if (braces == 0) break;
            }
            if (end >= value.len) return error.InvalidComposeVariable;
            try out.appendSlice(self.arena, try self.replacement(value[i + 2 .. end], depth));
            i = end;
        } else if (std.ascii.isAlphabetic(value[i + 1]) or value[i + 1] == '_') {
            var end = i + 2;
            while (end < value.len and (std.ascii.isAlphanumeric(value[end]) or value[end] == '_')) end += 1;
            try out.appendSlice(self.arena, try self.replacement(value[i + 1 .. end], depth));
            i = end - 1;
        } else try out.append(self.arena, '$');
        if (out.items.len > 131072 or out.items.len > self.remaining) return error.ExpansionLimit;
    }
    self.remaining -= out.items.len;
    return out.items;
}

pub fn apply(self: *Env, v: *std.json.Value) anyerror!void {
    switch (v.*) {
        .string => |s| v.string = try self.expand(s, 0),
        .array => |arr| for (arr.items) |*item| try self.apply(item),
        .object => |obj| for (obj.values()) |*item| try self.apply(item),
        .null => {},
        else => return error.InvalidComposeValue,
    }
}

test "compose variables, defaults, empty values, literal dollars and local dotenv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = Env{ .arena = arena.allocator() };
    try env.load("A=one\nB=\"$A two\" # ok\nC=\nD='$A'\n");
    try std.testing.expectEqualStrings("one two $A $A", try env.expand("$B $D $$A", 0));
    try std.testing.expectEqualStrings("one||fallback", try env.expand("${X:-${A}}|${C-default}|${C:-fallback}", 0));
    try std.testing.expectError(error.InvalidComposeVariable, env.expand("${INVALID", 0));
}
