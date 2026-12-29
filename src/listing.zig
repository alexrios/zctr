//! Shared list flags. Validation is independent of the number of rows.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const Options = @import("options.zig");
const eq = Options.eq;
const List = @This();

const Kind = enum { containers, images, volumes };
const Field = enum { name, id, status, image, label, created, digest, layers, size, references, dangling };
const Filter = struct { key: Field, value: Bytes };

format: enum { table, json, quiet } = .table,
all: bool = false,
sort: Field = .name,
desc: bool = false,
filters: std.ArrayList(Filter) = .empty,

pub fn parse(arena: mem.Allocator, args: []const Bytes, kind: Kind) !List {
    var result = List{ .sort = if (kind == .containers) .id else .name };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "-q") or eq(a, "--quiet") or (kind == .containers and (eq(a, "-aq") or eq(a, "-qa")))) {
            if (result.format == .json) return error.ConflictingOutputOptions;
            result.format = .quiet;
            if (kind == .containers and (eq(a, "-aq") or eq(a, "-qa"))) result.all = true;
        } else if (eq(a, "--json") or eq(a, "--format=json")) {
            if (result.format == .quiet) return error.ConflictingOutputOptions;
            result.format = .json;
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
