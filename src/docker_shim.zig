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

fn translateBuild(arena: mem.Allocator, out: *List, build_args: []const Bytes) !Translated {
    try out.append(arena, "build");
    var push_after = false;
    var tag: ?Bytes = null;
    var j: usize = 0;
    while (j < build_args.len) : (j += 1) {
        const a = build_args[j];
        if (eq(a, "--load")) continue;
        if (mem.startsWith(u8, a, "--progress=")) continue;
        if (eq(a, "--progress")) {
            j += 1;
            continue;
        }
        if (eq(a, "--pull=true")) {
            try out.append(arena, "--pull=always");
            continue;
        }
        if (eq(a, "--pull=false")) {
            try out.append(arena, "--pull=missing");
            continue;
        }
        if (eq(a, "--push")) {
            push_after = true;
            continue;
        }
        if (eq(a, "--tag") or eq(a, "-t")) {
            try out.append(arena, a);
            j += 1;
            if (j < build_args.len) {
                tag = build_args[j];
                try out.append(arena, build_args[j]);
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

pub const Flavor = enum { docker, podman, nerdctl };

pub fn translate(arena: mem.Allocator, raw_args: []const Bytes) !Translated {
    return translateFor(arena, .docker, raw_args);
}

pub fn translateFor(arena: mem.Allocator, flavor: Flavor, raw_args: []const Bytes) !Translated {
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

    if ((eq(cmd, "-v") or eq(cmd, "--version")) and rest.len == 0) {
        try out.append(arena, "version");
        if (flavor == .podman) try out.append(arena, "--short");
        return .{ .args = out.items };
    }

    if (eq(cmd, "info")) {
        try out.appendSlice(arena, &.{ "system", "info" });
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            if (try Options.value(rest, &j, "--format") orelse try Options.value(rest, &j, "-f")) |fmt| {
                const trimmed = mem.trim(u8, fmt, " \t\r\n");
                if (eq(trimmed, "json") or eq(trimmed, "{{json .}}") or eq(trimmed, "{{ json . }}")) {
                    try out.append(arena, "--json");
                } else {
                    try out.appendSlice(arena, &.{ "--format", fmt });
                }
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
                const trimmed = mem.trim(u8, fmt, " \t\r\n");
                if (eq(trimmed, "json") or eq(trimmed, "{{json .}}") or eq(trimmed, "{{ json . }}")) {
                    try out.append(arena, "--json");
                } else {
                    try out.appendSlice(arena, &.{ "--format", fmt });
                }
            } else if (eq(rest[j], "--json")) {
                try out.append(arena, "--json");
            }
        }
        return .{ .args = out.items };
    }

    if (eq(cmd, "build")) return translateBuild(arena, &out, rest);

    if ((eq(cmd, "buildx") or eq(cmd, "builder")) and rest.len > 0 and eq(rest[0], "build")) {
        return translateBuild(arena, &out, rest[1..]);
    }

    if (eq(cmd, "save") or (eq(cmd, "image") and rest.len > 0 and eq(rest[0], "save"))) {
        const sub = if (eq(cmd, "save")) rest else rest[1..];
        try out.append(arena, "save");
        var has_format = false;
        for (sub) |a| {
            if (eq(a, "--format") or mem.startsWith(u8, a, "--format=")) has_format = true;
        }
        if (!has_format) try out.append(arena, "--format=docker");
        try out.appendSlice(arena, sub);
        return .{ .args = out.items };
    }

    if (eq(cmd, "run") or eq(cmd, "create") or (eq(cmd, "container") and rest.len > 0 and (eq(rest[0], "run") or eq(rest[0], "create")))) {
        try out.append(arena, cmd);
        var j: usize = 0;
        var seen_sep = false;
        if (eq(cmd, "container")) {
            try out.append(arena, rest[0]);
            j = 1;
        }
        while (j < rest.len) : (j += 1) {
            const a = rest[j];
            if (seen_sep or !mem.startsWith(u8, a, "-")) {
                try out.appendSlice(arena, rest[j..]);
                break;
            }
            if (eq(a, "--")) {
                seen_sep = true;
                try out.append(arena, a);
            } else if (eq(a, "--userns=host")) {
                try out.append(arena, "--userns=private");
            } else if (eq(a, "--userns") and j + 1 < rest.len and eq(rest[j + 1], "host")) {
                try out.appendSlice(arena, &.{ "--userns", "private" });
                j += 1;
            } else if (eq(a, "--init") or eq(a, "--init=true")) {
                try out.append(arena, "--init=false");
            } else if (takesValue(a) and j + 1 < rest.len) {
                try out.appendSlice(arena, &.{ a, rest[j + 1] });
                j += 1;
            } else {
                try out.append(arena, a);
            }
        }
        return .{ .args = out.items };
    }

    try out.appendSlice(arena, args);
    return .{ .args = out.items };
}

fn takesValue(flag: Bytes) bool {
    const names = [_]Bytes{
        "--name",            "--hostname",       "-h",               "--env",                 "-e",
        "--env-file",        "--workdir",        "-w",               "--user",                "-u",
        "--label",           "-l",               "--network",        "--net",                 "--network-alias",
        "--publish",         "-p",               "--volume",         "-v",                    "--mount",
        "--tmpfs",           "--shm-size",       "--security-opt",   "--cgroupns",            "--sysctl",
        "--device",          "--add-host",       "--restart",        "--stop-signal",         "--stop-timeout",
        "--entrypoint",      "--pull",           "--platform",       "--cap-add",             "--cap-drop",
        "--group-add",       "--ulimit",         "--log-driver",     "--log-max-size",        "--log-max-files",
        "--memory",          "-m",               "--memory-swap",    "--cpus",                "--cpu-shares",
        "--cpuset-cpus",     "--cpuset-mems",    "--pids-limit",     "--userns",              "--health-cmd",
        "--health-interval", "--health-timeout", "--health-retries", "--health-start-period", "--health-start-interval",
    };
    for (names) |name| {
        if (eq(flag, name)) return true;
    }
    return false;
}

test "docker_shim translates buildx build, build, -v, info, and version json" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const short_v = try translate(a, &.{"-v"});
    try std.testing.expectEqualStrings("version", short_v.args[0]);

    const bd = try translate(a, &.{ "build", "--load", "--progress=plain", "--pull=false", "-t", "app:v1", "." });
    try std.testing.expectEqualStrings("build", bd.args[0]);
    try std.testing.expectEqualStrings("--pull=missing", bd.args[1]);
    try std.testing.expectEqualStrings("-t", bd.args[2]);
    try std.testing.expectEqualStrings("app:v1", bd.args[3]);
    try std.testing.expectEqualStrings(".", bd.args[4]);

    const bx = try translate(a, &.{ "buildx", "build", "--load", "--progress=plain", "--push", "-t", "repo/app:v1", "." });
    try std.testing.expectEqualStrings("build", bx.args[0]);
    try std.testing.expectEqualStrings("-t", bx.args[1]);
    try std.testing.expectEqualStrings("repo/app:v1", bx.push_tag.?);

    try std.testing.expectError(error.Usage, translate(a, &.{ "buildx", "build", "--push", "." }));

    const inf = try translate(a, &.{ "info", "--format", "{{json .}}" });
    try std.testing.expectEqualStrings("system", inf.args[0]);
    try std.testing.expectEqualStrings("info", inf.args[1]);
    try std.testing.expectEqualStrings("--json", inf.args[2]);

    const ver = try translate(a, &.{ "version", "--format={{json .}}" });
    try std.testing.expectEqualStrings("version", ver.args[0]);
    try std.testing.expectEqualStrings("--json", ver.args[1]);

    const ver_tmpl = try translate(a, &.{ "version", "--format", "{{.Server.Version}}" });
    try std.testing.expectEqualStrings("version", ver_tmpl.args[0]);
    try std.testing.expectEqualStrings("--format", ver_tmpl.args[1]);
    try std.testing.expectEqualStrings("{{.Server.Version}}", ver_tmpl.args[2]);

    const pv = try translateFor(a, .podman, &.{"--version"});
    try std.testing.expectEqualStrings("version", pv.args[0]);
    try std.testing.expectEqualStrings("--short", pv.args[1]);

    const pinf = try translateFor(a, .podman, &.{ "info", "--format", "json" });
    try std.testing.expectEqualStrings("system", pinf.args[0]);
    try std.testing.expectEqualStrings("info", pinf.args[1]);
    try std.testing.expectEqualStrings("--json", pinf.args[2]);

    const ninf = try translateFor(a, .nerdctl, &.{ "info", "--format", "{{json .}}" });
    try std.testing.expectEqualStrings("system", ninf.args[0]);
    try std.testing.expectEqualStrings("info", ninf.args[1]);
    try std.testing.expectEqualStrings("--json", ninf.args[2]);

    const tin = try translateFor(a, .docker, &.{ "info", "--format", "{{.CgroupVersion}}" });
    try std.testing.expectEqualStrings("system", tin.args[0]);
    try std.testing.expectEqualStrings("info", tin.args[1]);
    try std.testing.expectEqualStrings("--format", tin.args[2]);
    try std.testing.expectEqualStrings("{{.CgroupVersion}}", tin.args[3]);

    const rin = try translateFor(a, .docker, &.{ "run", "-d", "--init", "--security-opt", "no-new-privileges", "alpine", "sleep", "1" });
    try std.testing.expectEqualStrings("run", rin.args[0]);
    try std.testing.expectEqualStrings("-d", rin.args[1]);
    try std.testing.expectEqualStrings("--init=false", rin.args[2]);
    try std.testing.expectEqualStrings("--security-opt", rin.args[3]);
    try std.testing.expectEqualStrings("no-new-privileges", rin.args[4]);
}
