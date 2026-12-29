//! Deep-merging helpers for multi-file Compose overrides, `include:` and
//! service `extends:`. Scalar values stay strings per `yaml.zig`.
const std = @import("std");
const mem = std.mem;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const Array = std.json.Array;
const Bytes = []const u8;
const eq = @import("options.zig").eq;

pub fn mergeTopLevel(arena: mem.Allocator, base: Value, override: Value) !Value {
    if (base != .object or override != .object) return override;
    var out = try base.object.clone(arena);
    for (override.object.keys(), override.object.values()) |k, v| {
        if (eq(k, "include")) continue;
        if (out.get(k)) |existing| {
            if (eq(k, "services") and existing == .object and v == .object) {
                var svcs = try existing.object.clone(arena);
                for (v.object.keys(), v.object.values()) |sname, sdef| {
                    if (svcs.get(sname)) |prev_svc| {
                        if (prev_svc == .object and sdef == .object) {
                            try svcs.put(arena, sname, .{ .object = try mergeServiceMap(arena, prev_svc.object, sdef.object, false) });
                            continue;
                        }
                    }
                    try svcs.put(arena, sname, sdef);
                }
                try out.put(arena, k, .{ .object = svcs });
                continue;
            }
            if ((eq(k, "networks") or eq(k, "volumes") or eq(k, "configs") or eq(k, "secrets")) and existing == .object and v == .object) {
                try out.put(arena, k, try mergeGeneric(arena, existing, v));
                continue;
            }
        }
        try out.put(arena, k, v);
    }
    return .{ .object = out };
}

pub fn mergeGeneric(arena: mem.Allocator, base: Value, override: Value) anyerror!Value {
    if (override == .null) return base;
    if (base != .object or override != .object) return override;
    var out = try base.object.clone(arena);
    for (override.object.keys(), override.object.values()) |k, v| {
        if (out.get(k)) |prev| {
            if (prev == .object and v == .object) {
                try out.put(arena, k, try mergeGeneric(arena, prev, v));
                continue;
            }
        }
        try out.put(arena, k, v);
    }
    return .{ .object = out };
}

pub fn normalizeKvMap(arena: mem.Allocator, v: Value) !Map {
    var out: Map = .empty;
    switch (v) {
        .object => |m| return m.clone(arena),
        .array => |arr| for (arr.items) |item| {
            if (item != .string) return error.ExpectedComposeString;
            if (mem.cutScalar(u8, item.string, '=')) |kv| {
                try out.put(arena, kv[0], .{ .string = kv[1] });
            } else {
                try out.put(arena, item.string, .null);
            }
        },
        .null => return out,
        else => return error.ExpectedComposeMapping,
    }
    return out;
}

fn concatUnique(arena: mem.Allocator, base: Value, over: Value) !Value {
    var out = Array.init(arena);
    var seen = std.StringHashMapUnmanaged(void).empty;
    inline for (.{ base, over }) |src| {
        if (src == .array) {
            for (src.array.items) |item| {
                const key = try std.json.Stringify.valueAlloc(arena, item, .{});
                if (!(try seen.getOrPut(arena, key)).found_existing) {
                    try out.append(item);
                }
            }
        } else if (src != .null) {
            const key = try std.json.Stringify.valueAlloc(arena, src, .{});
            if (!(try seen.getOrPut(arena, key)).found_existing) {
                try out.append(src);
            }
        }
    }
    return .{ .array = out };
}

fn normalizeHostsMap(arena: mem.Allocator, v: Value) !Map {
    var out: Map = .empty;
    switch (v) {
        .object => |m| return m.clone(arena),
        .array => |arr| for (arr.items) |item| {
            if (item != .string) return error.ExpectedComposeString;
            if (mem.cutScalar(u8, item.string, '=')) |kv| {
                try out.put(arena, kv[0], .{ .string = kv[1] });
            } else if (mem.cutScalar(u8, item.string, ':')) |kv| {
                try out.put(arena, kv[0], .{ .string = kv[1] });
            } else return error.InvalidAddHost;
        },
        .null => return out,
        else => return error.ExpectedComposeMapping,
    }
    return out;
}

fn isConcatList(k: Bytes) bool {
    return eq(k, "ports") or eq(k, "volumes") or eq(k, "cap_add") or
        eq(k, "cap_drop") or eq(k, "group_add") or eq(k, "profiles") or
        eq(k, "configs") or eq(k, "secrets") or eq(k, "expose") or
        eq(k, "tmpfs") or eq(k, "env_file");
}

fn isKvMap(k: Bytes) bool {
    return eq(k, "environment") or eq(k, "labels");
}

pub fn mergeServiceMap(arena: mem.Allocator, base: Map, override: Map, is_extends: bool) !Map {
    var out: Map = .empty;
    for (base.keys(), base.values()) |k, v| {
        if (is_extends and (eq(k, "depends_on") or eq(k, "volumes_from"))) continue;
        try out.put(arena, k, v);
    }
    for (override.keys(), override.values()) |k, v| {
        if (is_extends and eq(k, "extends")) continue;
        if (out.get(k)) |prev| {
            if (eq(k, "extra_hosts")) {
                var m = try normalizeHostsMap(arena, prev);
                const ov = try normalizeHostsMap(arena, v);
                for (ov.keys(), ov.values()) |mk, mv| try m.put(arena, mk, mv);
                try out.put(arena, k, .{ .object = m });
                continue;
            }
            if (isKvMap(k)) {
                var m = try normalizeKvMap(arena, prev);
                const ov = try normalizeKvMap(arena, v);
                for (ov.keys(), ov.values()) |mk, mv| try m.put(arena, mk, mv);
                try out.put(arena, k, .{ .object = m });
                continue;
            }
            if (eq(k, "build") and prev == .object and v == .object) {
                var bm = try prev.object.clone(arena);
                for (v.object.keys(), v.object.values()) |bk, bv| {
                    if (eq(bk, "args") and bm.get("args") != null) {
                        var am = try normalizeKvMap(arena, bm.get("args").?);
                        const aov = try normalizeKvMap(arena, bv);
                        for (aov.keys(), aov.values()) |ak, av| try am.put(arena, ak, av);
                        try bm.put(arena, bk, .{ .object = am });
                    } else {
                        try bm.put(arena, bk, bv);
                    }
                }
                try out.put(arena, k, .{ .object = bm });
                continue;
            }
            if (eq(k, "command") or eq(k, "entrypoint")) {
                try out.put(arena, k, v);
                continue;
            }
            if (isConcatList(k)) {
                try out.put(arena, k, try concatUnique(arena, prev, v));
                continue;
            }
            if (prev == .object and v == .object) {
                try out.put(arena, k, try mergeGeneric(arena, prev, v));
                continue;
            }
        }
        try out.put(arena, k, v);
    }
    return out;
}

test "composemerge merges services, kv lists, build args, and excludes depends_on on extends" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const yaml = @import("yaml.zig");
    const base = try yaml.parse(a,
        \\services:
        \\  web:
        \\    image: app:1
        \\    depends_on: [db]
        \\    environment: [A=1, B=2]
        \\    ports: ["8080:80"]
        \\    command: ["old"]
    );
    const over = try yaml.parse(a,
        \\services:
        \\  web:
        \\    environment: {B: "override", C: "3"}
        \\    ports: ["8080:80", "8443:443"]
        \\    command: ["new"]
    );
    const merged = try mergeTopLevel(a, base, over);
    const web = merged.object.get("services").?.object.get("web").?.object;
    try std.testing.expectEqualStrings("app:1", web.get("image").?.string);
    try std.testing.expect(web.get("depends_on") != null);
    try std.testing.expectEqualStrings("1", web.get("environment").?.object.get("A").?.string);
    try std.testing.expectEqualStrings("override", web.get("environment").?.object.get("B").?.string);
    try std.testing.expectEqual(@as(usize, 2), web.get("ports").?.array.items.len);
    try std.testing.expectEqualStrings("new", web.get("command").?.array.items[0].string);

    const ext = try mergeServiceMap(a, base.object.get("services").?.object.get("web").?.object, over.object.get("services").?.object.get("web").?.object, true);
    try std.testing.expect(ext.get("depends_on") == null);
}
