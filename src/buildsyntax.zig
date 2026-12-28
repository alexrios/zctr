//! Bounded Containerfile lines, shell-style words and variable substitution.
//! RUN, CMD and ENTRYPOINT shell forms stay intact for the image's shell.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const eq = @import("options.zig").eq;
pub const Vars = std.StringArrayHashMapUnmanaged(Bytes);
pub const Instruction = enum { FROM, RUN, COPY, ADD, WORKDIR, ENV, ARG, USER, CMD, ENTRYPOINT, LABEL, EXPOSE, VOLUME, STOPSIGNAL, HEALTHCHECK, SHELL };
pub const Line = struct { number: usize, op: Instruction, value: Bytes };
pub const shell = &[_]Bytes{ "/bin/sh", "-c" };

pub fn trim(s: Bytes) Bytes {
    return mem.trim(u8, s, " \t\r");
}

pub fn first(s: Bytes) [2]Bytes {
    const pos = mem.findAny(u8, s, " \t") orelse return .{ s, "" };
    return .{ s[0..pos], trim(s[pos..]) };
}

pub fn parse(arena: mem.Allocator, text: Bytes) ![]const Line {
    if (mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.InvalidContainerfile;
    var rows: std.ArrayList(Line) = .empty;
    var lines = mem.splitScalar(u8, mem.cutPrefix(u8, text, "\xef\xbb\xbf") orelse text, '\n');
    var line: usize = 0;
    var number: usize = 0;
    var joined: std.ArrayList(u8) = .empty;
    while (lines.next()) |part| {
        line += 1;
        const stripped = trim(part);
        if (stripped.len == 0 or stripped[0] == '#') continue;
        if (joined.items.len == 0) number = line;
        const continued = stripped[stripped.len - 1] == '\\';
        try joined.appendSlice(arena, if (continued) stripped[0 .. stripped.len - 1] else stripped);
        if (joined.items.len > 131072 or rows.items.len >= 512) return error.ContainerfileLimit;
        if (continued) continue;
        const pair = first(try joined.toOwnedSlice(arena));
        const opcode = try std.ascii.allocUpperString(arena, pair[0]);
        const op = std.meta.stringToEnum(Instruction, opcode) orelse {
            std.debug.print("zctr: unsupported instruction at line {d}\n", .{number});
            return error.UnsupportedInstruction;
        };
        if (pair[1].len == 0) return error.MissingInstructionArgument;
        try rows.append(arena, .{ .op = op, .number = number, .value = pair[1] });
    }
    if (joined.items.len != 0) return error.UnfinishedInstruction;
    return rows.items;
}

pub fn nameValid(name: Bytes) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn variable(vars: Vars, text: Bytes, index: *usize) !Bytes {
    const start = index.* + 1;
    if (start >= text.len) return "$";
    if (text[start] == '{') {
        const n = mem.findScalar(u8, text[start..], '}') orelse return error.InvalidVariable;
        index.* = start + n;
        const expression = text[start + 1 .. index.*];
        const pair = mem.cut(u8, expression, ":-");
        const key = if (pair) |v| v[0] else expression;
        if (!nameValid(key)) return error.InvalidVariable;
        const val = vars.get(key) orelse "";
        if (val.len == 0 and pair != null) return pair.?[1];
        return val;
    }
    if (text[start] == '$') {
        index.* += 1;
        return "$";
    }
    var end = start;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    if (end == start) return "$";
    index.* = end - 1;
    return vars.get(text[start..end]) orelse "";
}

pub fn expand(arena: mem.Allocator, vars: Vars, value: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] == '$') try out.appendSlice(arena, try variable(vars, value, &i)) else try out.append(arena, value[i]);
        if (out.items.len > 131072) return error.ExpansionLimit;
    }
    return out.items;
}

pub fn words(arena: mem.Allocator, vars: Vars, text: Bytes) ![]const Bytes {
    var result: List = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var active = false;
    var i: usize = 0;
    var total: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote == 0 and (c == ' ' or c == '\t')) {
            if (active) {
                total += word.items.len;
                try result.append(arena, try word.toOwnedSlice(arena));
            }
            active = false;
            continue;
        }
        active = true;
        if (quote == 0 and (c == '\'' or c == '"')) {
            quote = c;
        } else if (quote == c) {
            quote = 0;
        } else if (quote != '\'' and c == '\\') {
            i += 1;
            if (i == text.len) return error.UnfinishedEscape;
            try word.append(arena, text[i]);
        } else if (quote != '\'' and c == '$') {
            try word.appendSlice(arena, try variable(vars, text, &i));
        } else try word.append(arena, c);
        if (total + word.items.len > 131072 or result.items.len > 4096) return error.ExpansionLimit;
    }
    if (quote != 0) return error.UnfinishedQuote;
    if (active) try result.append(arena, word.items);
    return result.items;
}

pub fn jsonArgs(arena: mem.Allocator, text: Bytes) ![]const Bytes {
    const args = std.json.parseFromSliceLeaky([]const Bytes, arena, text, .{}) catch return error.InvalidJsonArguments;
    for (args) |a| if (mem.findScalar(u8, a, 0) != null) return error.InvalidArgument;
    return args;
}

pub fn paths(arena: mem.Allocator, vars: Vars, text: Bytes) ![]const Bytes {
    if (!mem.startsWith(u8, text, "[")) return words(arena, vars, text);
    const values = try jsonArgs(arena, text);
    const out = try arena.alloc(Bytes, values.len);
    for (values, out) |v, *slot| slot.* = try expand(arena, vars, v);
    return out;
}

pub fn command(arena: mem.Allocator, selected: ?[]const Bytes, text: Bytes) ![]const Bytes {
    if (mem.startsWith(u8, text, "[")) return jsonArgs(arena, text);
    return mem.concat(arena, Bytes, &.{ selected orelse shell, &.{text} });
}

pub fn path(arena: mem.Allocator, base: Bytes, raw: Bytes) !Bytes {
    if (raw.len == 0 or mem.findScalar(u8, raw, 0) != null) return error.InvalidContainerPath;
    const resolved = try std.fs.path.resolve(arena, &.{ base, raw });
    try @import("files.zig").absolute(resolved);
    return resolved;
}

pub fn env(arena: mem.Allocator, vars: Vars) ![]const Bytes {
    const result = try arena.alloc(Bytes, vars.count());
    for (vars.keys(), vars.values(), result) |name, value, *item| item.* = try arena.print("{s}={s}", .{ name, value });
    return result;
}

pub fn importEnv(arena: mem.Allocator, vars: *Vars, items: []const Bytes) !void {
    for (items) |item| {
        const kv = mem.cutScalar(u8, item, '=') orelse return error.InvalidEnvironment;
        try vars.put(arena, kv[0], kv[1]);
    }
}

test "Containerfile continuations, exec form, quotes and expansion" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const rows = try parse(arena, "# note\nfrom scratch\nEnv NAME=ok \\\n SECOND=here\n");
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqualStrings("NAME=ok SECOND=here", rows[1].value);
    var vars: Vars = .empty;
    try vars.put(arena, "NAME", "a b");
    const values = try words(arena, vars, "x=\"$NAME\" '$NAME' $$DOLLAR");
    try std.testing.expectEqualStrings("x=a b", values[0]);
    try std.testing.expectEqualStrings("$NAME", values[1]);
    try std.testing.expectEqualStrings("literal", (try command(arena, null, "[\"literal\"]"))[0]);
    try std.testing.expectError(error.UnfinishedQuote, words(arena, vars, "'unfinished"));
}
