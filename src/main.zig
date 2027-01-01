const std = @import("std");
const linux = std.os.linux;

// Keep Zig's 256 KiB alternate signal stack for debug stack-overflow traces.
// Release supervisors use the normal stack for signal handling.
pub const std_options: std.Options = if (@import("builtin").mode == .debug) .{} else .{ .signal_stack_size = null };

const catalog = @import("catalog.zig");
const Runtime = @import("containers.zig");
const engine = @import("engine.zig");
const Options = @import("options.zig");
const Listing = @import("listing.zig");
const eq = Options.eq;
const Bytes = []const u8;

const Cli = @import("cli.zig");
const help = @import("help.zig");

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("zctr requires Linux");
}

pub fn main(init: std.process.Init) u8 {
    // libarchive converts POSIX pax link targets and paths to LC_CTYPE.
    _ = std.c.setlocale(.CTYPE, "C.UTF-8");
    var cli: Cli = .{};
    const began = std.Io.Clock.awake.now(init.io);
    const result = run(init, &cli) catch |err| {
        cli.trace("failed", began.durationTo(std.Io.Clock.awake.now(init.io)).toMilliseconds(), 125);
        cli.failure(init, err);
        return 125;
    };
    cli.trace("finished", began.durationTo(std.Io.Clock.awake.now(init.io)).toMilliseconds(), result);
    return result;
}

fn run(init: std.process.Init, cli: *Cli) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    // Each subprocess explicitly selects which handles cross exec.
    if (linux.errno(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true })) != .SUCCESS)
        return error.CloseRangeUnavailable;
    const args = try cli.parse(init);
    if (cli.help_path) |path| return help.show(init, path, .stdout());
    if (linux.getuid() == 0 or linux.geteuid() == 0) return error.RequiresUnprivilegedUser;
    const cmd = args[0];
    const params = args[1..];
    cli.trace("started", 0, null);
    if (cli.quiet) try init.environ_map.put("ZCTR_QUIET", "1");
    if (eq(cmd, "completion")) return help.completion(init, params);
    if (eq(cmd, "version") or eq(cmd, "info") or eq(cmd, "system") or eq(cmd, "generate") or eq(cmd, "__unit")) return @import("system.zig").run(init, cmd, params);
    if (eq(cmd, "api")) return @import("api.zig").run(init, params);
    if (eq(cmd, "__health") and params.len == 1) return @import("health.zig").monitor(init, params[0]);
    if (eq(cmd, "healthcheck")) return @import("health.zig").run(init, params);
    if (eq(cmd, "events")) return @import("events.zig").run(init, params);
    if (eq(cmd, "config")) return @import("config.zig").run(init, cli.config, params);
    if (eq(cmd, "compose")) return @import("compose.zig").run(init, params);
    if (eq(cmd, "build")) {
        const rc = try @import("builder.zig").run(init, params);
        if (rc == 0) if (cli.shim_push_tag) |tag| {
            return @import("distribution.zig").run(init, "push", &.{tag});
        };
        return rc;
    }
    if (eq(cmd, "__build-layer")) return @import("buildroot.zig").pack(init, params);
    if (eq(cmd, "__work-copy")) return @import("workbuild.zig").copyInternal(init, params);
    if (eq(cmd, "from")) return @import("workbuild.zig").from(init, params);
    if (eq(cmd, "builder")) return @import("buildcache.zig").run(init, params);
    if (eq(cmd, "manifest")) return @import("manifest.zig").run(init, params);
    if (eq(cmd, "__fs")) return @import("filesystem.zig").internal(init, params);
    if (eq(cmd, "cp") or eq(cmd, "mount") or eq(cmd, "unmount") or eq(cmd, "umount") or eq(cmd, "diff") or eq(cmd, "commit") or eq(cmd, "export")) return @import("filesystem.zig").run(init, cmd, params);
    if (eq(cmd, "save") or eq(cmd, "load") or eq(cmd, "import")) return @import("transport.zig").run(init, cmd, params);
    if (eq(cmd, "login") or eq(cmd, "logout")) return @import("auth.zig").run(init, params, eq(cmd, "login"));
    if (eq(cmd, "attach") and params.len == 1) return @import("attach.zig").run(init, params[0]);
    if (eq(cmd, "stats") or eq(cmd, "top")) return @import("cgroups.zig").show(init, params, eq(cmd, "top"));
    if (eq(cmd, "volume")) return @import("volumes.zig").run(init, params);
    if (eq(cmd, "__clean-volume") and params.len == 1) return @import("volumes.zig").clean(init, params[0]);
    if (eq(cmd, "port")) return @import("network.zig").list(init, params);
    if (eq(cmd, "context") and params.len >= 1 and eq(params[0], "inspect")) {
        return @import("system.zig").contextInspect(init, params[1..]);
    }
    if (eq(cmd, "network")) return @import("networks.zig").runMode(init, params, cli.shim_flavor == .docker);
    if (eq(cmd, "__links")) return @import("links.zig").serve(init, params);
    if (eq(cmd, "__pasta")) return @import("network.zig").pasta(init, params);
    if (eq(cmd, "__clean") and params.len == 2 and Runtime.validId(params[0])) {
        const stage = params[1];
        if (!Runtime.validId(std.mem.cutPrefix(u8, stage, ".remove-") orelse return error.InvalidBundle)) return error.InvalidBundle;
        var runtime = try Runtime.open(init);
        defer runtime.close();
        const id = params[0];
        const dir = try runtime.data.openDir(io, id, .{ .follow_symlinks = false });
        defer dir.close(io);
        const spec = if (runtime.definition(id)) |def| def.spec else |err| switch (err) {
            error.FileNotFound => Options.Spec{ .userns = .single },
            else => return err,
        };
        try @import("users.zig").enter(init, spec);
        try dir.deleteTree(io, stage);
        return 0;
    }
    if (eq(cmd, "__map") and params.len == 0) return @import("users.zig").mapper(init);
    if (eq(cmd, "__exec")) return engine.execInternal(init, params);
    if (eq(cmd, "__oci")) return @import("oci_cli.zig").run(init, params);
    if (eq(cmd, "__runtime") or eq(cmd, "__watch")) {
        const internal = try arena.alloc(Bytes, params.len + 1);
        internal[0] = cmd;
        @memcpy(internal[1..], params);
        return engine.internal(init, internal);
    }
    if (eq(cmd, "run") or eq(cmd, "create")) return engine.launch(init, params, eq(cmd, "create"), cli.config);
    if (eq(cmd, "exec")) return engine.exec(init, params);
    if (eq(cmd, "start")) {
        if (params.len == 1) return engine.start(init, params[0], false);
        if (params.len == 2 and (eq(params[0], "-a") or eq(params[0], "--attach"))) return engine.start(init, params[1], true);
        return error.Usage;
    }
    if (eq(cmd, "rename") and params.len == 2) {
        var runtime = try Runtime.open(init);
        defer runtime.close();
        return runtime.rename(params[0], params[1]);
    }
    if (eq(cmd, "inspect")) {
        const docker_mode = cli.shim_flavor == .docker;
        return @import("control.zig").inspectCmd(init, params, docker_mode);
    }
    if (eq(cmd, "restart") or eq(cmd, "wait") or eq(cmd, "kill") or eq(cmd, "pause") or eq(cmd, "unpause"))
        return @import("control.zig").run(init, cmd, params);
    if (eq(cmd, "ps") or eq(cmd, "logs") or eq(cmd, "stop") or eq(cmd, "rm")) {
        var runtime = try Runtime.open(init);
        defer runtime.close();
        if (eq(cmd, "ps")) return runtime.list(try Listing.parse(arena, params, .containers));
        if (params.len == 0) return error.Usage;
        const target = params[params.len - 1];
        if (eq(cmd, "logs")) {
            const view = try @import("logs.zig").View.parse(io, params);
            return runtime.logs(view.target.?, view);
        }
        if (eq(cmd, "rm")) {
            var force = false;
            var remove_vols = false;
            var after_sep = false;
            var targets: std.ArrayList(Bytes) = .empty;
            for (params) |p| {
                if (!after_sep and eq(p, "--")) {
                    after_sep = true;
                } else if (!after_sep and (eq(p, "-f") or eq(p, "--force"))) {
                    force = true;
                } else if (!after_sep and (eq(p, "-v") or eq(p, "--volumes"))) {
                    remove_vols = true;
                } else if (!after_sep and (eq(p, "-fv") or eq(p, "-vf"))) {
                    force = true;
                    remove_vols = true;
                } else if (!after_sep and std.mem.startsWith(u8, p, "-")) {
                    return error.Usage;
                } else {
                    if (targets.items.len >= 128) return error.Usage;
                    try targets.append(arena, p);
                }
            }
            if (targets.items.len == 0) return error.Usage;
            var rc: u8 = 0;
            for (targets.items) |t| {
                rc = try runtime.control(t, .{ .remove = .{ .force = force, .volumes = remove_vols } });
            }
            return rc;
        }
        const time: ?Bytes = switch (params.len) {
            1 => null,
            2 => std.mem.cutPrefix(u8, params[0], "--time=") orelse return error.Usage,
            3 => if (eq(params[0], "-t") or eq(params[0], "--time")) params[1] else return error.Usage,
            else => return error.Usage,
        };
        const seconds = if (time) |n| std.fmt.parseInt(u16, n, 10) catch return error.Usage else null;
        return runtime.control(target, .{ .stop = seconds });
    }
    if (eq(cmd, "images")) return catalog.run(init, .{ .images = try Listing.parse(arena, params, .images) });
    if (eq(cmd, "rmi")) {
        var force = false;
        var after_sep = false;
        var targets: std.ArrayList(Bytes) = .empty;
        for (params) |p| {
            if (!after_sep and eq(p, "--")) {
                after_sep = true;
            } else if (!after_sep and (eq(p, "-f") or eq(p, "--force"))) {
                force = true;
            } else if (!after_sep and std.mem.startsWith(u8, p, "-")) {
                return error.Usage;
            } else {
                if (targets.items.len >= 128) return error.Usage;
                try targets.append(arena, p);
            }
        }
        if (targets.items.len == 0) return error.Usage;
        return catalog.run(init, .{ .rmi = .{ .names = targets.items, .force = force } });
    }
    if (eq(cmd, "gc")) {
        if (params.len > 1 or (params.len == 1 and !eq(params[0], "--dry-run"))) return error.Usage;
        return catalog.run(init, .{ .gc = params.len == 1 });
    }
    if (eq(cmd, "image") and params.len > 0) {
        if (eq(params[0], "inspect")) return @import("distribution.zig").inspectCmd(init, params[1..], cli.shim_flavor == .docker);
        return @import("skopeo.zig").dispatch(init, params[0], params[1..]);
    }
    if (eq(cmd, "copy") or eq(cmd, "sync") or eq(cmd, "list-tags")) return @import("skopeo.zig").dispatch(init, cmd, params);
    if (eq(cmd, "pull") or eq(cmd, "push") or eq(cmd, "tag") or eq(cmd, "history")) return @import("distribution.zig").run(init, cmd, params);
    return error.Usage;
}
