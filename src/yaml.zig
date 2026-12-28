//! Bounded, single-document Compose input via the libyaml 0.2 event API.
//! Scalar values stay strings until the consuming directive assigns a type.
const std = @import("std");
const Bytes = []const u8;
const Value = std.json.Value;
const Yaml = @This();
const Mark = extern struct { index: usize, line: usize, column: usize };
const Kind = enum(c_int) { none, stream_start, stream_end, document_start, document_end, alias, scalar, sequence_start, sequence_end, mapping_start, mapping_end };
const Header = extern struct { anchor: ?[*:0]const u8, tag: ?[*:0]const u8 };
const Scalar = extern struct {
    anchor: ?[*:0]const u8,
    tag: ?[*:0]const u8,
    value: [*]const u8,
    length: usize,
    plain: c_int,
    quoted: c_int,
    style: c_int,
};
const Event = extern struct {
    kind: Kind,
    data: extern union { header: Header, scalar: Scalar },
    start: Mark,
    end: Mark,
};
// yaml_parser_t is caller-allocated. Only the initial diagnostics fields
// are accessed. The rest is reserved for libyaml on the Linux LP64 ABI.
const Parser = extern struct {
    code: c_int,
    problem: ?[*:0]const u8,
    offset: usize,
    value: c_int,
    at: Mark,
    private: [424]u8,
};
comptime {
    if (@sizeOf(Parser) != 480 or @offsetOf(Parser, "at") != 32 or @sizeOf(Event) != 104 or @offsetOf(Event, "start") != 56) @compileError("unsupported libyaml ABI");
}
const Api = struct {
    parser_initialize: *const fn (*Parser) callconv(.c) c_int,
    parser_delete: *const fn (*Parser) callconv(.c) void,
    parser_set_input_string: *const fn (*Parser, [*]const u8, usize) callconv(.c) void,
    parser_parse: *const fn (*Parser, *Event) callconv(.c) c_int,
    event_delete: *const fn (*Event) callconv(.c) void,
};

const Token = struct { kind: Kind, text: Bytes = "", null_value: bool = false };

arena: std.mem.Allocator,
api: Api,
parser: Parser = undefined,
remaining: usize = 50000,

pub fn parse(arena: std.mem.Allocator, data: Bytes) !Value {
    if (data.len > 2 * 1024 * 1024) return error.ComposeFileTooLarge;
    var lib = std.DynLib.open("libyaml-0.so.2") catch return error.LibyamlRequired;
    defer lib.close();
    var api: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| @field(api, name) = lib.lookup(T, "yaml_" ++ name) orelse return error.LibyamlRequired;
    var self = Yaml{ .arena = arena, .api = api };
    if (api.parser_initialize(&self.parser) == 0) return error.YamlInitializationFailed;
    defer api.parser_delete(&self.parser);
    api.parser_set_input_string(&self.parser, data.ptr, data.len);
    try self.require(.stream_start);
    try self.require(.document_start);
    const doc = try self.node(try self.next(), 0);
    try self.require(.document_end);
    if ((try self.next()).kind != .stream_end) return error.MultipleYamlDocuments;
    return doc;
}

fn require(self: *Yaml, kind: Kind) !void {
    if ((try self.next()).kind != kind) return error.InvalidComposeYaml;
}

fn next(self: *Yaml) !Token {
    if (self.remaining == 0) return error.TooManyYamlEntries;
    self.remaining -= 1;
    var event: Event = undefined;
    if (self.api.parser_parse(&self.parser, &event) == 0) {
        std.debug.print("zctr: invalid YAML at line {d}, column {d}\n", .{ self.parser.at.line + 1, self.parser.at.column + 1 });
        return error.InvalidComposeYaml;
    }
    defer self.api.event_delete(&event);
    if (event.kind == .alias) return error.YamlAliasesUnsupported;
    if (event.kind == .scalar or event.kind == .sequence_start or event.kind == .mapping_start) {
        if (event.data.header.anchor != null or event.data.header.tag != null) return error.YamlAnchorsAndTagsUnsupported;
    }
    if (event.kind != .scalar) return .{ .kind = event.kind };
    const s = event.data.scalar;
    if (s.length > 131072 or std.mem.findScalar(u8, s.value[0..s.length], 0) != null) return error.InvalidYamlScalar;
    const bytes = try self.arena.dupe(u8, s.value[0..s.length]);
    const empty = bytes.len == 0 or std.mem.eql(u8, bytes, "~") or std.ascii.eqlIgnoreCase(bytes, "null");
    return .{ .kind = .scalar, .text = bytes, .null_value = s.style == 1 and empty };
}

fn node(self: *Yaml, token: Token, depth: usize) anyerror!Value {
    if (depth > 48) return error.YamlTooDeep;
    switch (token.kind) {
        .scalar => return if (token.null_value) .null else .{ .string = token.text },
        .sequence_start => {
            var array = std.json.Array.init(self.arena);
            while (true) {
                const element = try self.next();
                if (element.kind == .sequence_end) break;
                try array.append(try self.node(element, depth + 1));
            }
            return .{ .array = array };
        },
        .mapping_start => {
            var map: std.json.ObjectMap = .empty;
            while (true) {
                const key = try self.next();
                if (key.kind == .mapping_end) break;
                if (key.kind != .scalar or key.text.len == 0 or std.mem.eql(u8, key.text, "<<")) return error.InvalidYamlKey;
                if (map.contains(key.text)) return error.DuplicateYamlKey;
                try map.put(self.arena, key.text, try self.node(try self.next(), depth + 1));
            }
            return .{ .object = map };
        },
        else => return error.InvalidComposeYaml,
    }
}

test "libyaml events preserve scalar spelling and reject duplicate keys and aliases" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const result = try parse(a, "services:\n  api: {command: ['yes', 'x:1', 045]}\nvolumes: {db: }\n");
    const cmd = result.object.get("services").?.object.get("api").?.object.get("command").?;
    try std.testing.expectEqualStrings("045", cmd.array.items[2].string);
    try std.testing.expect(result.object.get("volumes").?.object.get("db").? == .null);
    try std.testing.expectError(error.DuplicateYamlKey, parse(a, "a: x\na: y"));
    try std.testing.expectError(error.YamlAnchorsAndTagsUnsupported, parse(a, "a: &a 1\nb: *a"));
    try std.testing.expectError(error.MultipleYamlDocuments, parse(a, "---\na: b\n---\nc: d\n"));
}
