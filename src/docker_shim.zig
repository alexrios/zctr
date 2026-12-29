//! Translate common `docker` CLI invocations (including `docker buildx build`,
//! `docker info`, `docker version --format '{{json .}}'`) into native `zctr`
//! arguments when invoked as `docker` (symlink) or `zctr docker ...`.
const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const Options = @import("options.zig");
const eq = Options.eq;

pub const Translated = struct {
    args: []const Bytes,
    push_tag: ?Bytes = null,
};

pub fn translate(arena: mem.Allocator, raw_args: []const Bytes) !Translated {
    var args = raw_args;
    var out: List = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--debug") or eq(a, "-D")) {
            try out.append(arena, "--debug");
        } else if (try Options.value(args, &i, "--context")) |_| {
            continue;
        } else if (try Options.value(args, &i, "--host") orelse try Options.value(args, &i, "-H")) |h| {
            if (!eq(h, "unix:///var/run/docker.sock")) return error.UnsupportedDockerHost;
        } else break;
    }
    args = args[i..];
    if (args.len == 0) return .{ .args = &.{"--help"} };
    const cmd = args[0];
    const rest = args[1..];

    if (eq(cmd, "info")) {
        try out.appendSlice(arena, &.{ "system", "info" });
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            if (try Options.value(rest, &j, "--format") orelse try Options.value(rest, &j, "-f")) |fmt| {
                if (mem.find(u8, fmt, "json") != null) try out.append(arena, "--json");
            } else if (eq(rest[j], "--json")) {
                try out.append(arena, "--json");
            } else try out.append(arena, rest[j]);
        }
        return .{ .args = out.items };
    }

    if (eq(cmd, "version")) {
        try out.append(arena, "version");
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            if (try Options.value(rest, &j, "--format") orelse try Options.value(rest, &j, "-f")) |fmt| {
                if (mem.find(u8, fmt, "json") != null) try out.append(arena, "--json");
            } else if (eq(rest[j], "--json")) {
                try out.append(arena, "--json");
            }
        }
        return .{ .args = out.items };
    }

    if ((eq(cmd, "buildx") or eq(cmd, "builder")) and rest.len > 0 and eq(rest[0], "build")) {
        try out.append(arena, "build");
        var push_after = false;
        var tag: ?Bytes = null;
        var j: usize = 1;
        while (j < rest.len) : (j += 1) {
            const a = rest[j];
            if (eq(a, "--load")) continue;
            if (mem.startsWith(u8, a, "--progress=")) continue;
            if (eq(a, "--progress")) {
                j += 1;
                continue;
            }
            if (eq(a, "--push")) {
                push_after = true;
                continue;
            }
            if (eq(a, "--tag") or eq(a, "-t")) {
                try out.append(arena, a);
                j += 1;
                if (j < rest.len) {
                    tag = rest[j];
                    try out.append(arena, rest[j]);
                }
                continue;
            }
            if (mem.cutPrefix(u8, a, "--tag=")) |v| {
                tag = v;
            } else if (mem.cutPrefix(u8, a, "-t=")) |v| {
                tag = v;
            }
            try out.append(arena, a);
        }
        if (push_after and tag == null) return error.Usage;
        return .{ .args = out.items, .push_tag = if (push_after) tag else null };
    }

    try out.appendSlice(arena, args);
    return .{ .args = out.items };
}

test "docker_shim translates buildx build, info, and version json" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const bx = try translate(a, &.{ "buildx", "build", "--load", "--progress=plain", "--push", "-t", "repo/app:v1", "." });
    try std.testing.expectEqualStrings("build", bx.args[0]);
    try std.testing.expectEqualStrings("-t", bx.args[1]);
    try std.testing.expectEqualStrings("repo/app:v1", bx.push_tag.?);

    const inf = try translate(a, &.{ "info", "--format", "{{json .}}" });
    try std.testing.expectEqualStrings("system", inf.args[0]);
    try std.testing.expectEqualStrings("info", inf.args[1]);
    try std.testing.expectEqualStrings("--json", inf.args[2]);

    const ver = try translate(a, &.{ "version", "--format={{json .}}" });
    try std.testing.expectEqualStrings("version", ver.args[0]);
    try std.testing.expectEqualStrings("--json", ver.args[1]);
}
