//! Local reporting, conservative cleanup and optional systemd user units.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const Bytes = []const u8;
const files = @import("files.zig");
const image = @import("image.zig");
const Runtime = @import("containers.zig");
const cgroups = @import("cgroups.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const version = @import("build_options").version;
const arch = @tagName(builtin.cpu.arch);

fn details(init: std.process.Init, name: Bytes) !?Bytes {
    const proc = std.process.run(init.arena.allocator(), init.io, .{
        .argv = &.{ name, "--version" },
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (!proc.term.success()) return null;
    var lines = std.mem.tokenizeAny(u8, proc.stdout, "\r\n");
    return lines.next();
}

fn info(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const tmpl_mod = @import("template.zig");
    var mode: enum { text, json, template } = .text;
    var tmpl: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--json")) {
            if (mode == .template) return error.ConflictingOutputOptions;
            mode = .json;
        } else if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (eq(trimmed, "json") or eq(trimmed, "{{json .}}") or eq(trimmed, "{{ json . }}")) {
                if (mode == .template) return error.ConflictingOutputOptions;
                mode = .json;
            } else {
                if (mode != .text) return error.ConflictingOutputOptions;
                try tmpl_mod.validate(arena, raw);
                mode = .template;
                tmpl = raw;
            }
        } else return error.Usage;
    }
    const runtime: Bytes = try arena.print("libcrun {s} (static)", .{@import("crun.zig").version});
    const network = try details(init, "pasta");
    const is_v2 = cgroups.isV2(init.io);
    const group = try cgroups.delegated(init);
    const ctrls: []const Bytes = if (group) |g| try cgroups.delegatedControllers(init, g) else &.{};
    const cgroup_driver: Bytes = if (group) |g|
        (if (std.mem.find(u8, g, ".slice") != null or std.mem.find(u8, g, ".service") != null or std.mem.find(u8, g, ".scope") != null) "systemd" else "cgroupfs")
    else
        "cgroupfs";
    const sec_opts = &[_]Bytes{ "name=seccomp,profile=default", "name=userns", "name=rootless", "name=cgroupns" };
    const ncpu = std.Thread.getCpuCount() catch 1;
    var si: linux.Sysinfo = undefined;
    const mem_total: u64 = if (linux.errno(linux.sysinfo(&si)) == .SUCCESS)
        @as(u64, si.totalram) * @as(u64, si.mem_unit)
    else
        0;
    const data = try files.base(init, .data);
    const cache = try image.cachePath(init);
    const run_dir = try files.base(init, .runtime);
    const nnp = linux.prctl(@backingInt(linux.PR.GET_NO_NEW_PRIVS), 0, 0, 0, 0) != 0;
    const payload = .{
        .version = version,
        .arch = arch,
        .os = "linux",
        .uid = linux.getuid(),
        .rootless = true,
        .daemonless = true,
        .crun = runtime,
        .pasta = network,
        .cgroup_delegated = group != null,
        .no_new_privileges = nnp,
        .data = data,
        .cache = cache,
        .runtime = run_dir,
        .ID = "zctr",
        .ServerVersion = version,
        .Driver = "overlayfs",
        .DriverStatus = &[_]Bytes{},
        .OSType = "linux",
        .Architecture = arch,
        .NCPU = ncpu,
        .MemTotal = mem_total,
        .CgroupVersion = if (is_v2) "2" else "1",
        .CgroupDriver = cgroup_driver,
        .SecurityOptions = sec_opts,
        .MemoryLimit = cgroups.hasController(ctrls, "memory"),
        .PidsLimit = cgroups.hasController(ctrls, "pids"),
        .CPUShares = cgroups.hasController(ctrls, "cpu"),
        .CPUSet = cgroups.hasController(ctrls, "cpuset"),
        .host = .{
            .cgroupVersion = if (is_v2) "v2" else "v1",
            .cgroupControllers = ctrls,
            .security = .{ .rootless = true },
        },
    };
    if (mode == .json) return files.json(init, payload);
    if (mode == .template) {
        const json_raw = try std.json.Stringify.valueAlloc(arena, payload, .{});
        const root_val = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_raw, .{});
        const rendered = try tmpl_mod.render(arena, tmpl.?, .{ .root = root_val });
        return files.stdout(init, "{s}\n", .{rendered});
    }
    return files.stdout(init, "zctr {s} linux/{s}\nUID\t{d} (rootless)\nRuntime\t{s}\nNetwork\t{s}\nDelegated cgroups\t{}\nNoNewPrivs\t{}\nData\t{s}\nCache\t{s}\nRuntime files\t{s}\n", .{ version, arch, linux.getuid(), runtime, network orelse "pasta unavailable", group != null, nnp, data, cache, run_dir });
}

pub fn contextInspect(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const tmpl_mod = @import("template.zig");
    var tmpl: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |raw| {
            tmpl = raw;
        } else if (std.mem.startsWith(u8, args[i], "-")) {
            return error.Usage;
        }
    }
    const item = .{
        .Name = "default",
        .Endpoints = .{
            .docker = .{
                .Host = "unix:///var/run/docker.sock",
            },
        },
    };
    if (tmpl) |fmt| {
        const raw = try std.json.Stringify.valueAlloc(arena, item, .{});
        const val = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        const rendered = try tmpl_mod.render(arena, fmt, .{ .root = val });
        return files.stdout(init, "{s}\n", .{rendered});
    }
    return files.json(init, [_]@TypeOf(item){item});
}

const Usage = struct {
    allocated_bytes: u64 = 0,
    entries: usize = 0,
    skipped: usize = 0,

    fn scan(self: *Usage, init: std.process.Init, parent: Dir, path: Bytes, seen: *std.AutoHashMapUnmanaged([3]u64, void), depth: u16) anyerror!void {
        const io = init.io;
        if (depth > 256 or self.entries >= 2_000_000) return error.UsageScanLimit;
        const name = try std.posix.toPosixPath(path);
        var st: linux.Statx = undefined;
        const rc = linux.statx(parent.handle, &name, linux.AT.SYMLINK_NOFOLLOW, .{ .BLOCKS = true, .TYPE = true, .NLINK = true, .INO = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => return,
            .ACCES => {
                self.skipped += 1;
                return;
            },
            else => return error.StatFailed,
        }
        self.entries += 1;
        const folder = st.mode & 0o170000 == 0o040000;
        if (!folder and st.nlink > 1 and (try seen.getOrPut(init.arena.allocator(), .{ st.dev_major, st.dev_minor, st.ino })).found_existing) return;
        self.allocated_bytes += st.blocks * 512;
        if (!folder) return;
        const dir = parent.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            error.AccessDenied, error.PermissionDenied => {
                self.skipped += 1;
                return;
            },
            else => return err,
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |child| try self.scan(init, dir, child.name, seen, depth + 1);
    }
};

fn df(init: std.process.Init, json: bool) !u8 {
    var seen: std.AutoHashMapUnmanaged([3]u64, void) = .empty;
    var result: [3]Usage = @splat(.{});
    for (&result, [_]Bytes{ try image.cachePath(init), try files.base(init, .data), try files.base(init, .runtime) }) |*slot, path| {
        try slot.scan(init, .cwd(), path, &seen, 0);
    }
    if (json) return files.json(init, .{ .cache = result[0], .data = result[1], .runtime = result[2] });
    _ = try files.stdout(init, "STORE\tALLOCATED BYTES\tENTRIES\tSKIPPED\n", .{});
    for (result, [_]Bytes{ "cache", "data", "runtime" }) |r, label| {
        _ = try files.stdout(init, "{s}\t{d}\t{d}\t{d}\n", .{ label, r.allocated_bytes, r.entries, r.skipped });
    }
    return 0;
}

fn versionCmd(init: std.process.Init, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const tmpl_mod = @import("template.zig");
    var mode: enum { text, short, json, template } = .text;
    var tmpl: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--json")) {
            if (mode == .template or mode == .short) return error.ConflictingOutputOptions;
            mode = .json;
        } else if (eq(args[i], "--short")) {
            if (mode != .text) return error.ConflictingOutputOptions;
            mode = .short;
        } else if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (eq(trimmed, "json") or eq(trimmed, "{{json .}}") or eq(trimmed, "{{ json . }}")) {
                if (mode == .template or mode == .short) return error.ConflictingOutputOptions;
                mode = .json;
            } else {
                if (mode != .text) return error.ConflictingOutputOptions;
                try tmpl_mod.validate(arena, raw);
                mode = .template;
                tmpl = raw;
            }
        } else return error.Usage;
    }
    return switch (mode) {
        .text => files.stdout(init, "zctr {s} linux/{s} (Zig {s}, {t})\n", .{ version, arch, builtin.zig_version_string, builtin.mode }),
        .short => files.stdout(init, "zctr version {s}\n", .{version}),
        .json => files.json(init, .{ .version = version, .os = "linux", .arch = arch, .zig = builtin.zig_version_string, .optimize = @tagName(builtin.mode) }),
        .template => blk: {
            const payload = .{
                .version = version,
                .os = "linux",
                .arch = arch,
                .zig = builtin.zig_version_string,
                .optimize = @tagName(builtin.mode),
                .Client = .{ .Version = version, .ApiVersion = "1.47", .APIVersion = "1.47", .Os = "linux", .Arch = arch },
                .Server = .{ .Version = version, .ApiVersion = "1.47", .APIVersion = "1.47", .Os = "linux", .Arch = arch },
            };
            const json_raw = try std.json.Stringify.valueAlloc(arena, payload, .{});
            const root_val = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_raw, .{});
            const rendered = try tmpl_mod.render(arena, tmpl.?, .{ .root = root_val });
            break :blk files.stdout(init, "{s}\n", .{rendered});
        },
    };
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    if (eq(cmd, "version")) return versionCmd(init, args);
    if (eq(cmd, "info")) return info(init, args);
    if (args.len == 0) return error.Usage;
    if (eq(cmd, "generate") and args.len == 2 and eq(args[0], "systemd")) return generate(init, args[1]);
    if (eq(cmd, "generate") and args.len >= 1 and eq(args[0], "systemd-socket")) return generateSocket(init, args[1..]);
    if (eq(cmd, "generate") and args.len == 1 and eq(args[0], "docker-shim")) {
        const exe_path = try std.process.executablePathAlloc(init.io, init.arena.allocator());
        if (std.mem.findAny(u8, exe_path, "\n\r\t\"$`\\") != null) return error.InvalidHostPath;
        return files.stdout(init, "#!/bin/sh\nset -eu\nexec \"{s}\" docker \"$@\"\n", .{exe_path});
    }
    if (eq(cmd, "__unit") and args.len == 2) return unit(init, args);
    if (!eq(cmd, "system")) return error.Usage;
    if (eq(args[0], "prune")) {
        var dry = false;
        var volumes = false;
        for (args[1..]) |a| {
            if (eq(a, "--dry-run")) dry = true else if (eq(a, "--volumes")) volumes = true else if (!eq(a, "--force") and !eq(a, "-f")) return error.Usage;
        }
        if (volumes and dry) return error.VolumePruneDryRunUnsupported;
        if (volumes) _ = try @import("volumes.zig").run(init, &.{"prune"});
        return @import("catalog.zig").run(init, .{ .gc = dry });
    }
    if (eq(args[0], "info")) return info(init, args[1..]);
    const json = args.len == 2 and eq(args[1], "--json");
    if (args.len != 1 and !json) return error.Usage;
    if (eq(args[0], "df")) return df(init, json);
    return error.Usage;
}

fn generate(init: std.process.Init, target: Bytes) !u8 {
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(target);
    if (entry.info.auto_remove) return error.AutoRemoveContainer;
    _ = try runtime.definition(entry.id);
    const path = try std.process.executablePathAlloc(init.io, runtime.arena);
    if (std.mem.findAny(u8, path, "\n\r\t\\\"$%") != null) return error.UnsupportedUnitPath;
    return files.stdout(init,
        \\[Unit]
        \\Description=zctr container {s}
        \\
        \\[Service]
        \\Type=exec
        \\Delegate=yes
        \\ExecStart="{s}" __unit start {s}
        \\ExecStop="{s}" __unit stop {s}
        \\KillMode=mixed
        \\TimeoutStopSec={d}
        \\
        \\[Install]
        \\WantedBy=default.target
        \\
    , .{ entry.id, path, entry.id, path, entry.id, @as(u32, entry.info.stop_timeout) + 10 });
}

fn generateSocket(init: std.process.Init, args: []const Bytes) !u8 {
    var socket_path: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try @import("options.zig").value(args, &i, "--socket")) |v| {
            if (socket_path != null or v.len == 0) return error.Usage;
            socket_path = v;
        } else return error.Usage;
    }
    const arena = init.arena.allocator();
    const sock = socket_path orelse try std.fs.path.join(arena, &.{ try files.base(init, .runtime), "docker.sock" });
    try files.absolute(sock);
    if (std.mem.findAny(u8, sock, "\n\r\t\\\"$%") != null) return error.UnsupportedUnitPath;
    const exe = try std.process.executablePathAlloc(init.io, arena);
    if (std.mem.findAny(u8, exe, "\n\r\t\\\"$%") != null) return error.UnsupportedUnitPath;
    return files.stdout(init,
        \\# Save as zctr-api.socket
        \\[Unit]
        \\Description=zctr Docker-compatible API socket
        \\
        \\[Socket]
        \\ListenStream={s}
        \\SocketMode=0600
        \\DirectoryMode=0700
        \\RemoveOnStop=yes
        \\
        \\[Install]
        \\WantedBy=sockets.target
        \\
        \\# Save as zctr-api.service
        \\[Unit]
        \\Description=zctr on-demand Docker-compatible API server
        \\Requires=zctr-api.socket
        \\
        \\[Service]
        \\Type=simple
        \\Delegate=yes
        \\ExecStart="{s}" api serve --socket "{s}" --idle-timeout 60s
        \\KillMode=mixed
        \\TimeoutStopSec=15
        \\
    , .{ sock, exe, sock });
}

fn unit(init: std.process.Init, args: []const Bytes) !u8 {
    if (!Runtime.validId(args[1])) return error.InvalidContainerName;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(args[1]);
    if (entry.info.auto_remove) return error.AutoRemoveContainer;
    const def = try runtime.definition(entry.id);
    if (eq(args[0], "start")) {
        const status = try runtime.readStatus(entry.id);
        if (def.spec.restart.mode == .@"unless-stopped" and status.state == .stopped and !eq(status.reason orelse "", "unit-shutdown")) return 0;
        const code = try @import("engine.zig").start(init, entry.id, true);
        if (code != 0 and (try runtime.readStatus(entry.id)).state == .stopped) return 0;
        return code;
    }
    if (!eq(args[0], "stop")) return error.Usage;
    if (entry.active) {
        try runtime.stop(entry, entry.info.stop_timeout);
        const lock = try runtime.guard();
        defer lock.close(init.io);
        if (!(try runtime.lookupLocked(entry.id)).active) {
            var status = try runtime.readStatus(entry.id);
            status.reason = "unit-shutdown";
            try runtime.setStatus(entry.id, status);
        }
    }
    return 0;
}
