const std = @import("std");
const linux = std.os.linux;
const Dir = std.Io.Dir;

const image = @import("image.zig");
const catalog = @import("catalog.zig");
const Runtime = @import("containers.zig");
const Log = @import("logs.zig");
const unpacked = @import("unpacked.zig");
const overlay = @import("overlay.zig");
const Bytes = []const u8;
const Root = union(enum) { local: Bytes, layers: unpacked.Layers };

const Options = struct {
    detached: bool = false,
    remove: bool = false,
    name: ?Bytes = null,
    log: ?Log.Config = null,
    policy: image.Policy = .missing,
    local: bool = false,
};

const usage =
    \\usage: zctr pull IMAGE
    \\       zctr images
    \\       zctr rmi IMAGE
    \\       zctr gc [--dry-run]
    \\       zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] [--pull=missing|always|never] IMAGE [COMMAND [ARG...]]
    \\       zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] --rootfs DIR COMMAND [ARG...]
    \\       zctr ps [-a|--all]
    \\       zctr logs [-f|--follow] CONTAINER
    \\       zctr stop [-t|--time SECONDS] CONTAINER
    \\       zctr rm [-f|--force] CONTAINER
    \\
    \\Detached log options: --log-max-size SIZE (default 10MiB) --log-max-files COUNT (1-32, default 3)
    \\
;

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("zctr requires Linux");
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        switch (err) {
            error.Usage => std.debug.print("{s}", .{usage}),
            error.OverlaySetupFailed => {}, // The failing syscall reported its errno.
            else => std.debug.print("zctr: {s}\n", .{@errorName(err)}),
        }
        return 125;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and (eq(args[1], "--help") or eq(args[1], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }
    if (linux.getuid() == 0 or linux.geteuid() == 0) return error.RequiresUnprivilegedUser;
    if (args.len < 2) return error.Usage;
    if (eq(args[1], "__runtime") or eq(args[1], "__log")) {
        var runtime = try Runtime.open(init);
        defer runtime.close();
        const bundle = try std.process.currentPathAlloc(io, arena);
        try runtime.checkBundle(bundle);
        if (eq(args[1], "__log")) {
            if (args.len != 3 or !eq(args[2], std.fs.path.basename(bundle))) return error.InvalidBundle;
            const info = try Runtime.Info.read(init, .cwd());
            return Log.capture(init, info.log orelse return error.InvalidBundle);
        }
        return startRuntime(init, bundle, args[2..]);
    }
    if (eq(args[1], "ps") or eq(args[1], "logs") or eq(args[1], "stop") or eq(args[1], "rm")) {
        var runtime = try Runtime.open(init);
        defer runtime.close();
        if (eq(args[1], "ps")) {
            if (args.len > 3 or (args.len == 3 and !eq(args[2], "-a") and !eq(args[2], "--all"))) return error.Usage;
            return runtime.list(args.len == 3);
        }
        if (args.len < 3) return error.Usage;
        const target = args[args.len - 1];
        if (eq(args[1], "logs")) {
            if (args.len > 4 or std.mem.startsWith(u8, target, "-") or
                (args.len == 4 and !eq(args[2], "-f") and !eq(args[2], "--follow"))) return error.Usage;
            return runtime.logs(target, args.len == 4);
        }
        if (eq(args[1], "rm")) {
            if (args.len > 4 or (args.len == 4 and !eq(args[2], "-f") and !eq(args[2], "--force"))) return error.Usage;
            return runtime.control(target, .{ .remove = args.len == 4 });
        }
        const time: ?Bytes = switch (args.len) {
            3 => null,
            4 => std.mem.cutPrefix(u8, args[2], "--time=") orelse return error.Usage,
            5 => if (eq(args[2], "-t") or eq(args[2], "--time")) args[3] else return error.Usage,
            else => return error.Usage,
        };
        const seconds = if (time) |n| std.fmt.parseInt(u16, n, 10) catch return error.Usage else 3;
        return runtime.control(target, .{ .stop = seconds });
    }
    if (eq(args[1], "images") and args.len == 2) return catalog.run(init, .images);
    if (eq(args[1], "rmi") and args.len == 3) return catalog.run(init, .{ .rmi = args[2] });
    if (eq(args[1], "gc")) {
        if (args.len > 3 or (args.len == 3 and !eq(args[2], "--dry-run"))) return error.Usage;
        return catalog.run(init, .{ .gc = args.len == 3 });
    }
    if (args.len < 3) return error.Usage;
    if (eq(args[1], "pull")) {
        if (args.len != 3) return error.Usage;
        var store = try image.Store.open(init, args[2], .always);
        defer store.close();
        const img = try store.resolve();
        const ref = store.client.?.ref;
        const pinned = try arena.print("{s}/{s}@{s}\n", .{ ref.host, ref.repository, img.digest });
        try std.Io.File.stdout().writeStreamingAll(io, pinned);
        return 0;
    }
    if (!eq(args[1], "run")) return error.Usage;
    var options: Options = .{};
    var pos: usize = 2;
    while (pos < args.len) : (pos += 1) {
        const arg = args[pos];
        if (eq(arg, "--rm")) {
            options.remove = true;
            continue;
        }
        if (eq(arg, "-d") or eq(arg, "--detach")) {
            options.detached = true;
            continue;
        }
        if (try optionValue(args, &pos, "--name")) |value| {
            if (options.name != null) return error.Usage;
            if (!Runtime.validName(value)) return error.InvalidContainerName;
            options.name = value;
            continue;
        }
        if (try optionValue(args, &pos, "--log-max-size")) |value| {
            if (options.log == null) options.log = .{};
            options.log.?.size = try Log.Config.parseSize(value);
            continue;
        }
        if (try optionValue(args, &pos, "--log-max-files")) |value| {
            if (options.log == null) options.log = .{};
            options.log.?.files = std.fmt.parseInt(u8, value, 10) catch return error.InvalidLogFiles;
            continue;
        }
        if (eq(arg, "--rootfs")) {
            options.local = true;
            pos += 1;
            break;
        }
        if (std.mem.cutPrefix(u8, arg, "--pull=")) |value| {
            options.policy = std.meta.stringToEnum(image.Policy, value) orelse return error.Usage;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return error.Usage;
        break;
    }
    if (pos >= args.len or (options.local and pos + 1 == args.len)) return error.Usage;
    if (options.log) |config| {
        if (!options.detached) return error.LogOptionsRequireDetach;
        try config.validate();
    }
    const name = args[pos];
    const override = args[pos + 1 ..];
    return launch(init, name, override, options);
}

fn optionValue(args: []const [:0]const u8, pos: *usize, comptime key: Bytes) !?Bytes {
    const arg = args[pos.*];
    if (std.mem.cutPrefix(u8, arg, key ++ "=")) |value| return value;
    if (!eq(arg, key)) return null;
    pos.* += 1;
    if (pos.* == args.len) return error.Usage;
    return args[pos.*];
}

fn launch(init: std.process.Init, name: Bytes, override: []const [:0]const u8, options: Options) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const cwd = Dir.cwd();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const bundle = try runtime.create(.{
        .name = options.name,
        .image = if (options.local) null else name,
        .auto_remove = !options.detached or options.remove,
        .log = if (options.detached) options.log orelse Log.Config{} else null,
    });
    var keep = false;
    defer bundle.close(&runtime, keep);
    var defaults: image.Defaults = .{};
    const root: Root = if (options.local) blk: {
        const path = try cwd.realPathFileAlloc(io, name, arena);
        if (eq(path, "/")) return error.HostRootForbidden;
        const dir = try cwd.openDir(io, path, .{});
        dir.close(io);
        break :blk .{ .local = path };
    } else blk: {
        var store = try image.Store.open(init, name, options.policy);
        defer store.close();
        const img = try store.resolve();
        defaults = img.defaults;
        const user = defaults.User orelse "";
        if (user.len != 0 and !eq(user, "0") and !eq(user, "root") and !eq(user, "0:0") and !eq(user, "root:root"))
            return error.UnmappedImageUser;
        break :blk .{ .layers = try unpacked.prepare(&store, img, bundle.path) };
    };
    defer if (root == .layers) root.layers.close(io);

    const entrypoint = defaults.Entrypoint orelse &.{};
    const cmd = defaults.Cmd orelse &.{};
    const argv = try arena.alloc(Bytes, entrypoint.len + (if (override.len != 0) override.len else cmd.len));
    @memcpy(argv[0..entrypoint.len], entrypoint);
    if (override.len != 0) {
        for (override, argv[entrypoint.len..]) |arg, *out| out.* = arg;
    } else @memcpy(argv[entrypoint.len..], cmd);
    if (argv.len == 0 or argv[0].len == 0) return error.MissingCommand;
    const env: []const Bytes = defaults.Env orelse &.{"PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"};
    const wd = defaults.WorkingDir orelse "/";
    const working_dir = if (wd.len == 0) "/" else wd;
    if (!std.fs.path.isAbsolute(working_dir) or hasNul(working_dir)) return error.InvalidWorkingDirectory;
    for (argv) |arg| if (hasNul(arg)) return error.InvalidCommand;
    for (env) |item| if (hasNul(item)) return error.InvalidEnvironment;

    try writeConfig(init, bundle.dir, root, argv, env, working_dir);
    if (options.detached) {
        var logger = try startLogger(io, bundle);
        const child = spawn(init, bundle, root, logger.stdin.?) catch |err| {
            logger.kill(io);
            return err;
        };
        logger.stdin.?.close(io);
        logger.stdin = null;
        if (!try runtime.started(bundle, child)) {
            _ = try logger.wait(io);
            return error.ContainerStartFailed;
        }
        keep = true;
        try std.Io.File.stdout().writeStreamingAll(io, try arena.print("{s}\n", .{bundle.id}));
        return 0;
    }
    var child = try spawn(init, bundle, root, null);
    return switch (try child.wait(io)) {
        .exited => |code| code,
        .signal => |sig| 128 + @as(u8, @intCast(@backingInt(sig))),
        else => 125,
    };
}

fn writeConfig(init: std.process.Init, dir: Dir, root: Root, argv: []const Bytes, env: []const Bytes, working_dir: Bytes) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const writable = root == .layers;
    const Namespace = struct { type: Bytes };
    const shared_spec = [_]Namespace{
        .{ .type = "pid" }, .{ .type = "mount" }, .{ .type = "uts" }, .{ .type = "ipc" }, .{ .type = "network" },
    };
    const namespaces: []const Namespace = if (writable) &shared_spec else &(shared_spec ++ [_]Namespace{.{ .type = "user" }});
    const spec = .{
        .ociVersion = "1.0.0",
        .hostname = "zctr",
        .root = .{ .path = if (writable) overlay.merged else root.local, .readonly = !writable },
        .process = .{
            .terminal = false,
            .user = .{ .uid = 0, .gid = 0 },
            .args = argv,
            .env = env,
            .cwd = working_dir,
            .noNewPrivileges = true,
            .capabilities = .{ .bounding = .{}, .effective = .{}, .permitted = .{} },
        },
        .mounts = .{
            .{ .destination = "/proc", .type = "proc", .source = "proc", .options = .{ "nosuid", "nodev", "noexec", "ro" } },
            .{ .destination = "/dev", .type = "tmpfs", .source = "tmpfs", .options = .{ "nosuid", "mode=755", "size=4m" } },
            .{ .destination = "/tmp", .type = "tmpfs", .source = "tmpfs", .options = .{ "nosuid", "nodev", "mode=1777", "size=64m" } },
        },
        .linux = .{
            // The overlay process already entered the mapped user namespace.
            .uidMappings = if (writable) null else .{.{ .containerID = 0, .hostID = linux.getuid(), .size = 1 }},
            .gidMappings = if (writable) null else .{.{ .containerID = 0, .hostID = linux.getgid(), .size = 1 }},
            .namespaces = namespaces,
            .maskedPaths = .{ "/proc/kcore", "/proc/keys", "/proc/timer_list", "/proc/sysrq-trigger", "/proc/acpi", "/proc/scsi" },
        },
    };
    const config = try std.json.Stringify.valueAlloc(arena, spec, .{ .emit_null_optional_fields = false });
    try dir.writeFile(io, .{ .sub_path = "config.json", .data = config });
}

// The helper holds the same liveness lock as crun until the pipe drains.
// Its stdout is a one-byte startup acknowledgement, never workload data.
fn startLogger(io: std.Io, bundle: Runtime.Bundle) !std.process.Child {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/proc/self/exe", "__log", bundle.id },
        .cwd = .{ .dir = bundle.dir },
        .inherit_files = &.{bundle.live},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer child.kill(io);
    var ready: [1]u8 = undefined;
    const n = child.stdout.?.readStreaming(io, &.{&ready}) catch return error.LogSetupFailed;
    if (n != 1 or ready[0] != '1') return error.LogSetupFailed;
    child.stdout.?.close(io);
    child.stdout = null;
    return child;
}

// The runtime child enters its own session and namespaces before exec.
fn spawn(init: std.process.Init, bundle: Runtime.Bundle, root: Root, pipe: ?std.Io.File) !std.process.Child {
    const arena = init.arena.allocator();
    const detached = pipe != null;
    const output: std.process.SpawnOptions.StdIo = if (pipe) |file| .{ .file = file } else .inherit;
    var args: std.ArrayList(Bytes) = .empty;
    try args.appendSlice(arena, &.{ "/proc/self/exe", "__runtime", if (detached) "detach" else "attach" });
    if (root == .layers) {
        try args.append(arena, "overlay");
        if (root.layers.file_whiteouts) try args.append(arena, "--whiteouts");
        for (root.layers.dirs) |dir| try args.append(arena, try arena.print("{d}", .{dir.handle}));
    } else try args.append(arena, "local");
    return std.process.spawn(init.io, .{
        .argv = args.items,
        .cwd = .{ .dir = bundle.dir },
        .inherit_dirs = if (root == .layers) root.layers.dirs else &.{},
        .inherit_files = if (root == .layers) &.{ bundle.live, root.layers.lease } else &.{bundle.live},
        .stdin = if (detached) .ignore else .inherit,
        .stdout = output,
        .stderr = output,
    });
}

fn startRuntime(init: std.process.Init, bundle: Bytes, args: []const [:0]const u8) !u8 {
    if (args.len < 2) return error.InvalidBundle;
    const io = init.io;
    const arena = init.arena.allocator();
    const detached = eq(args[0], "detach");
    if (detached and linux.errno(linux.setsid()) != .SUCCESS) return error.SessionSetupFailed;
    if (eq(args[1], "overlay")) {
        try overlay.enter(io, arena, args[2..]);
    } else if (!eq(args[1], "local")) return error.InvalidBundle;
    const base = try Runtime.crun(arena, bundle);
    const command = [_]Bytes{ "run", "--bundle", bundle, "--pid-file", try std.fs.path.join(arena, &.{ bundle, "pid" }), std.fs.path.basename(bundle) };
    const log = [_]Bytes{ "--log", try std.fs.path.join(arena, &.{ bundle, "runtime.log" }) };
    return std.process.replace(io, .{ .argv = if (detached) &(base ++ log ++ command) else &(base ++ command) });
}

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn hasNul(s: Bytes) bool {
    return std.mem.findScalar(u8, s, 0) != null;
}
