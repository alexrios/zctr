//! Shared list flags. Validation is independent of the number of rows.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const Options = @import("options.zig");
const tmpl_mod = @import("template.zig");
const Network = @import("network.zig");
const eq = Options.eq;
const List = @This();

const Kind = enum { containers, images, volumes };
const Field = enum { name, id, status, image, label, created, digest, layers, size, references, dangling };
const Filter = struct { key: Field, value: Bytes };

format: enum { table, json, quiet, template } = .table,
template: ?Bytes = null,
all: bool = false,
sort: Field = .name,
desc: bool = false,
filters: std.ArrayList(Filter) = .empty,

pub const ContainerFields = struct {
    id: Bytes,
    name: ?Bytes,
    image: ?Bytes,
    status: Bytes,
    labels: []const Bytes,
    ports: []const Network.Port = &.{},
};

fn isJsonTemplate(raw: Bytes) bool {
    const trimmed = mem.trim(u8, raw, " \t\r\n");
    if (eq(trimmed, "json")) return true;
    const inner = mem.cutPrefix(u8, trimmed, "{{") orelse return false;
    const expr = mem.cutSuffix(u8, inner, "}}") orelse return false;
    return eq(mem.trim(u8, expr, " \t"), "json .");
}

fn validateTemplate(arena: mem.Allocator, tmpl: Bytes) !void {
    if (tmpl.len == 0) return error.InvalidFormat;
    try tmpl_mod.validate(arena, tmpl);
}

fn formatPorts(arena: mem.Allocator, ports: []const Network.Port) !Bytes {
    var out = std.Io.Writer.Allocating.init(arena);
    for (ports, 0..) |p, idx| {
        if (idx != 0) try out.writer.writeAll(", ");
        try out.writer.print("{s}:{d}->{d}/{t}", .{ p.host_ip, p.host_port, p.container_port, p.protocol });
    }
    return out.written();
}

pub fn renderContainer(self: List, arena: mem.Allocator, writer: *std.Io.Writer, fields: ContainerFields) !void {
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "ID", .{ .string = fields.id });
    try obj.put(arena, "Names", .{ .string = fields.name orelse "" });
    try obj.put(arena, "Image", .{ .string = fields.image orelse "--rootfs" });
    try obj.put(arena, "Status", .{ .string = fields.status });
    try obj.put(arena, "State", .{ .string = fields.status });
    try obj.put(arena, "Ports", .{ .string = try formatPorts(arena, fields.ports) });
    var labels_str = std.Io.Writer.Allocating.init(arena);
    var label_map = std.json.ObjectMap.empty;
    for (fields.labels, 0..) |raw, idx| {
        if (idx != 0) try labels_str.writer.writeByte(',');
        try labels_str.writer.writeAll(raw);
        if (mem.cutScalar(u8, raw, '=')) |kv| {
            try label_map.put(arena, kv[0], .{ .string = kv[1] });
        } else {
            try label_map.put(arena, raw, .{ .string = "" });
        }
    }
    try obj.put(arena, "Labels", .{ .string = labels_str.written() });
    const expanded = try tmpl_mod.expandEscapes(arena, self.template.?);
    const rendered = try tmpl_mod.render(arena, expanded, .{
        .root = .{ .object = obj },
        .labels = label_map,
    });
    try writer.writeAll(rendered);
}

pub fn parse(arena: mem.Allocator, args: []const Bytes, kind: Kind) !List {
    var result = List{ .sort = if (kind == .containers) .id else .name };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "-q") or eq(a, "--quiet") or (kind == .containers and (eq(a, "-aq") or eq(a, "-qa")))) {
            if (result.format == .json or result.format == .template) return error.ConflictingOutputOptions;
            result.format = .quiet;
            if (kind == .containers and (eq(a, "-aq") or eq(a, "-qa"))) result.all = true;
        } else if (eq(a, "--json")) {
            if (result.format == .quiet or result.format == .template) return error.ConflictingOutputOptions;
            result.format = .json;
        } else if (try Options.value(args, &i, "--format")) |raw| {
            if (isJsonTemplate(raw)) {
                if (result.format == .quiet or result.format == .template) return error.ConflictingOutputOptions;
                result.format = .json;
            } else if (kind == .containers) {
                if (result.format != .table) return error.ConflictingOutputOptions;
                try validateTemplate(arena, raw);
                result.format = .template;
                result.template = raw;
            } else return error.Usage;
        } else if (kind == .containers and (eq(a, "-a") or eq(a, "--all"))) {
            result.all = true;
        } else if (try Options.value(args, &i, "--filter") orelse try Options.value(args, &i, "-f")) |raw| {
            const pair = mem.cutScalar(u8, raw, '=') orelse return error.InvalidFilter;
            const key = std.meta.stringToEnum(Field, pair[0]) orelse return error.InvalidFilter;
            if (pair[1].len == 0 or result.filters.items.len >= 32) return error.InvalidFilter;
            switch (key) {
                .name => {},
                .id, .image, .status, .label => {
                    if (kind != .containers) return error.InvalidFilter;
                    if (key == .status) {
                        if (std.meta.stringToEnum(enum { created, starting, running, restarting, paused, stopped, exited }, pair[1]) == null) return error.InvalidFilter;
                        result.all = true;
                    }
                },
                .digest => if (kind != .images) return error.InvalidFilter,
                .dangling => if (kind != .volumes or (!eq(pair[1], "true") and !eq(pair[1], "false"))) return error.InvalidFilter,
                else => return error.InvalidFilter,
            }
            try result.filters.append(arena, .{ .key = key, .value = pair[1] });
        } else if (try Options.value(args, &i, "--sort")) |raw| {
            result.desc = mem.startsWith(u8, raw, "-");
            result.sort = std.meta.stringToEnum(Field, raw[@intFromBool(result.desc)..]) orelse return error.InvalidSortField;
            const valid = switch (result.sort) {
                .name => true,
                .id, .status, .image, .created => kind == .containers,
                .digest, .layers, .size => kind == .images,
                .references => kind == .volumes,
                else => false,
            };
            if (!valid) return error.InvalidSortField;
        } else return error.Usage;
    }
    return result;
}

pub fn matches(self: List, key: Field, value: Bytes) bool {
    for (self.filters.items) |filter| {
        if (key != filter.key) continue;
        const ok = switch (key) {
            .id, .digest => mem.startsWith(u8, value, filter.value),
            .name, .image => mem.find(u8, value, filter.value) != null,
            else => eq(value, filter.value),
        };
        if (!ok) return false;
    }
    return true;
}

pub fn hasLabelFilter(self: List) bool {
    for (self.filters.items) |filter| {
        if (filter.key == .label) return true;
    }
    return false;
}

pub fn needsLabels(self: List) bool {
    if (self.hasLabelFilter()) return true;
    if (self.format != .template) return false;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    return tmpl_mod.usesField(arena_state.allocator(), self.template.?, "Labels");
}

pub fn needsPorts(self: List) bool {
    if (self.format != .template) return false;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    return tmpl_mod.usesField(arena_state.allocator(), self.template.?, "Ports");
}

pub fn matchesLabels(self: List, labels: []const Bytes) bool {
    for (self.filters.items) |filter| {
        if (filter.key != .label) continue;
        const pair = mem.cutScalar(u8, filter.value, '=');
        const found = for (labels) |raw| {
            const kv = mem.cutScalar(u8, raw, '=') orelse continue;
            if (pair) |p| {
                if (eq(kv[0], p[0]) and eq(kv[1], p[1])) break true;
            } else if (eq(kv[0], filter.value)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

pub fn before(self: List, order: std.math.Order, tie: std.math.Order) bool {
    return if (order == .eq) tie == .lt else order == (if (self.desc) std.math.Order.gt else .lt);
}

test "filter flags are checked for the resource and sort direction" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const l = try parse(a, &.{ "-aq", "-f", "name=web", "--sort=-created" }, .containers);
    try std.testing.expect(l.all and l.format == .quiet and l.desc and l.matches(.name, "one-web-1"));
    try std.testing.expect(!l.matches(.name, "none"));
    try std.testing.expectError(error.InvalidFilter, parse(a, &.{"--filter=status=running"}, .images));
    try std.testing.expectError(error.InvalidSortField, parse(a, &.{"--sort=layers"}, .volumes));
}

test "container ps --format parses and renders templates" {
    var temp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const sample: ContainerFields = .{
        .id = "0123456789abcdef0123456789abcdef",
        .name = "kind-control-plane",
        .image = "kindest/node:v1",
        .status = "running",
        .labels = &.{ "io.x-k8s.kind.cluster=zctr-test", "role=control-plane", "flag" },
    };

    const cases = [_]struct { tmpl: Bytes, expected: Bytes, uses_labels: bool }{
        .{ .tmpl = "{{.Names}}", .expected = "kind-control-plane", .uses_labels = false },
        .{ .tmpl = "{{.ID}}\\t{{.Image}}\\t{{.Status}}\\t{{.State}}", .expected = "0123456789abcdef0123456789abcdef\tkindest/node:v1\trunning\trunning", .uses_labels = false },
        .{ .tmpl = "{{.Labels}}", .expected = "io.x-k8s.kind.cluster=zctr-test,role=control-plane,flag", .uses_labels = true },
        .{ .tmpl = "{{.Label \"io.x-k8s.kind.cluster\"}}", .expected = "zctr-test", .uses_labels = true },
        .{ .tmpl = "{{index .Labels \"io.x-k8s.kind.cluster\"}}", .expected = "zctr-test", .uses_labels = true },
        .{ .tmpl = "{{ .Label 'role' }}", .expected = "control-plane", .uses_labels = true },
        .{ .tmpl = "{{index .Labels 'missing'}}", .expected = "", .uses_labels = true },
        .{ .tmpl = "{{.Label \"flag\"}}", .expected = "", .uses_labels = true },
    };

    for (cases) |c| {
        const l = try parse(a, &.{ "-a", "--format", c.tmpl }, .containers);
        try std.testing.expect(l.format == .template);
        try std.testing.expectEqual(c.uses_labels, l.needsLabels());
        var out = std.Io.Writer.Allocating.init(a);
        try l.renderContainer(a, &out.writer, sample);
        try std.testing.expectEqualStrings(c.expected, out.written());
    }

    const j1 = try parse(a, &.{ "--format", "{{json .}}" }, .containers);
    try std.testing.expect(j1.format == .json);
    const j2 = try parse(a, &.{"--format=json"}, .containers);
    try std.testing.expect(j2.format == .json);

    try std.testing.expectError(error.ConflictingOutputOptions, parse(a, &.{ "-q", "--format", "{{.Names}}" }, .containers));
    try std.testing.expectError(error.ConflictingOutputOptions, parse(a, &.{ "--format", "{{.Names}}", "--json" }, .containers));
    try std.testing.expectError(error.InvalidFormat, parse(a, &.{ "--format", "{{bad .ID}}" }, .containers));
    try std.testing.expectError(error.InvalidFormat, parse(a, &.{ "--format", "{{.Names" }, .containers));
    try std.testing.expectError(error.InvalidFormat, parse(a, &.{ "--format", ".Names}}" }, .containers));
    try std.testing.expectError(error.Usage, parse(a, &.{ "--format", "{{.Names}}" }, .images));
}
