const std = @import("std");
const linux = std.os.linux;

// Keep Zig's 256 KiB alternate signal stack for debug stack-overflow traces.
// Release supervisors use the normal stack for signal handling.
pub const std_options: std.Options = if (@import("builtin").mode == .debug) .{} else .{ .signal_stack_size = null };

const catalog = @import("catalog.zig");
const Runtime = @import("containers.zig");
const engine = @import("engine.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Bytes = []const u8;

const usage =
    \\usage: zctr pull [--platform linux/ARCH] IMAGE
    \\       zctr login -u USER --password-stdin [REGISTRY]
    \\       zctr logout [REGISTRY]
    \\       zctr tag IMAGE NEW_NAME
    \\       zctr push|history [--json] IMAGE
    \\       zctr image inspect IMAGE
    \\       zctr save [-o PATH] [--format oci|oci-dir|docker] IMAGE
    \\       zctr load [-i PATH] [--name IMAGE]
    \\       zctr import TAR IMAGE
    \\       zctr export [-o TAR] CONTAINER
    \\       zctr cp [-a] HOST_PATH CONTAINER:PATH  (or reverse)
    \\       zctr diff [--json] CONTAINER
    \\       zctr commit CONTAINER [IMAGE]
    \\       zctr mount [--timeout SECONDS] CONTAINER
    \\       zctr unmount CONTAINER
    \\       zctr build -t IMAGE [-f FILE] [--build-arg NAME=VALUE] [--target STAGE] [--no-cache] CONTEXT
    \\       zctr compose [-f FILE] [-p NAME] up|down|start|stop|restart|ps|logs|exec|build|pull|config [OPTIONS]
    \\       zctr builder ls|du|prune [--json]
    \\       zctr images
    \\       zctr rmi IMAGE
    \\       zctr gc [--dry-run]
    \\       zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] [--pull=missing|always|never] IMAGE [COMMAND [ARG...]]
    \\       zctr run [-d|--detach] [LOG OPTIONS] [--name NAME] [--rm] --rootfs DIR COMMAND [ARG...]
    \\       zctr create [OPTIONS] IMAGE [COMMAND [ARG...]]
    \\       zctr start [-a] CONTAINER
    \\       zctr exec [-itd] [-e VAR=VALUE] [-w DIR] [--user USER] CONTAINER COMMAND [ARG...]
    \\       zctr attach CONTAINER
    \\       zctr restart|pause|unpause|wait|inspect CONTAINER
    \\       zctr kill [-s SIGNAL] CONTAINER
    \\       zctr rename CONTAINER NAME
    \\       zctr volume create [NAME] | volume ls [-q] | volume inspect|rm NAME | volume prune
    \\       zctr stats|top [--json] CONTAINER
    \\       zctr healthcheck run CONTAINER
    \\       zctr events [--container NAME] [--since TIME] [--until TIME] [--json]
    \\       zctr system info|df [--json] | system prune [--volumes|--dry-run]
    \\       zctr version [--json] | generate systemd CONTAINER
    \\       zctr network create [--internal] NAME | network ls [-q|--json]
    \\       zctr network connect [--alias NAME] NETWORK CONTAINER
    \\       zctr network disconnect NETWORK CONTAINER
    \\       zctr network inspect|rm NAME | network prune
    \\       zctr port CONTAINER [PORT[/PROTOCOL]|--json]
    \\       zctr ps [-a|--all]
    \\       zctr logs [-f] [--tail N] [--timestamps] [--since TIME] [--until TIME] [--json] CONTAINER
    \\       zctr stop [-t|--time SECONDS] CONTAINER
    \\       zctr rm [-f|--force] CONTAINER
    \\
    \\Run options: -it -e NAME=VALUE --env-file FILE -w DIR --entrypoint CMD --hostname NAME
    \\  --user USER[:GROUP] --userns auto|single|private|keep-id --group-add GROUP
    \\  --network pasta|none|host|NAME [--network-alias NAME] -p [ADDRESS:][HOST_PORT:]CONTAINER_PORT[/tcp|udp]
    \\  --read-only --tmpfs PATH[:OPTIONS] --cap-add CAP --cap-drop CAP
    \\  -v [HOST_PATH|VOLUME:]PATH[:ro] --mount type=bind|volume,src=SOURCE,dst=PATH[,ro]
    \\  --memory SIZE --memory-swap SIZE --cpus COUNT --cpu-shares SHARES --cpuset-cpus LIST
    \\  --pids-limit COUNT --ulimit NAME=SOFT[:HARD]
    \\  --stop-signal SIGNAL --stop-timeout SECONDS --restart no|always|unless-stopped|on-failure[:N]
    \\  --health-cmd CMD --health-interval TIME --health-timeout TIME --health-retries N
    \\  --health-start-period TIME --health-start-interval TIME --no-healthcheck
    \\Detached log options: --log-driver local|none --log-max-size SIZE (default 10MiB) --log-max-files COUNT (1-32, default 3)
    \\
;

comptime {
    if (@import("builtin").os.tag != .linux) @compileError("zctr requires Linux");
}

pub fn main(init: std.process.Init) u8 {
    // libarchive converts POSIX pax link targets and paths to LC_CTYPE.
    _ = std.c.setlocale(.CTYPE, "C.UTF-8");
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
    // Each subprocess explicitly selects which handles cross exec.
    if (linux.errno(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true })) != .SUCCESS)
        return error.CloseRangeUnavailable;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and (eq(args[1], "--help") or eq(args[1], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }
    if (linux.getuid() == 0 or linux.geteuid() == 0) return error.RequiresUnprivilegedUser;
    if (args.len < 2) return error.Usage;
    const params = try arena.alloc(Bytes, args.len - 2);
    for (params, args[2..]) |*out, in| out.* = in;
    const cmd = args[1];
    if (eq(cmd, "version") or eq(cmd, "system") or eq(cmd, "generate") or eq(cmd, "__unit")) return @import("system.zig").run(init, cmd, params);
    if (eq(cmd, "__health") and params.len == 1) return @import("health.zig").monitor(init, params[0]);
    if (eq(cmd, "healthcheck")) return @import("health.zig").run(init, params);
    if (eq(cmd, "events")) return @import("events.zig").run(init, params);
    if (eq(cmd, "compose")) return @import("compose.zig").run(init, params);
    if (eq(cmd, "build")) return @import("builder.zig").run(init, params);
    if (eq(cmd, "__build-layer")) return @import("buildroot.zig").pack(init, params);
    if (eq(cmd, "builder")) return @import("buildcache.zig").run(init, params);
    if (eq(cmd, "__fs")) return @import("filesystem.zig").internal(init, params);
    if (eq(cmd, "cp") or eq(cmd, "mount") or eq(cmd, "unmount") or eq(cmd, "diff") or eq(cmd, "commit") or eq(cmd, "export")) return @import("filesystem.zig").run(init, cmd, params);
    if (eq(cmd, "save") or eq(cmd, "load") or eq(cmd, "import")) return @import("transport.zig").run(init, cmd, params);
    if (eq(cmd, "login") or eq(cmd, "logout")) return @import("auth.zig").run(init, params, eq(cmd, "login"));
    if (eq(cmd, "attach") and params.len == 1) return @import("attach.zig").run(init, params[0]);
    if (eq(cmd, "stats") or eq(cmd, "top")) return @import("cgroups.zig").show(init, params, eq(cmd, "top"));
    if (eq(cmd, "volume")) return @import("volumes.zig").run(init, params);
    if (eq(cmd, "__clean-volume") and params.len == 1) return @import("volumes.zig").clean(init, params[0]);
    if (eq(cmd, "port")) return @import("network.zig").list(init, params);
    if (eq(cmd, "network")) return @import("networks.zig").run(init, params);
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
    if (eq(cmd, "__runtime") or eq(cmd, "__watch")) {
        const internal = try arena.alloc(Bytes, params.len + 1);
        internal[0] = cmd;
        @memcpy(internal[1..], params);
        return engine.internal(init, internal);
    }
    if (eq(cmd, "run") or eq(cmd, "create")) return engine.launch(init, params, eq(cmd, "create"));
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
    if (eq(cmd, "inspect") or eq(cmd, "restart") or eq(cmd, "wait") or eq(cmd, "kill") or eq(cmd, "pause") or eq(cmd, "unpause"))
        return @import("control.zig").run(init, cmd, params);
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
            const view = try @import("logs.zig").View.parse(io, params);
            return runtime.logs(view.target.?, view);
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
        const seconds = if (time) |n| std.fmt.parseInt(u16, n, 10) catch return error.Usage else null;
        return runtime.control(target, .{ .stop = seconds });
    }
    if (eq(args[1], "images") and args.len == 2) return catalog.run(init, .images);
    if (eq(args[1], "rmi") and args.len == 3) return catalog.run(init, .{ .rmi = args[2] });
    if (eq(args[1], "gc")) {
        if (args.len > 3 or (args.len == 3 and !eq(args[2], "--dry-run"))) return error.Usage;
        return catalog.run(init, .{ .gc = args.len == 3 });
    }
    if (eq(cmd, "image") and params.len > 0 and eq(params[0], "inspect")) return @import("distribution.zig").run(init, "inspect", params[1..]);
    if (eq(cmd, "pull") or eq(cmd, "push") or eq(cmd, "tag") or eq(cmd, "history")) return @import("distribution.zig").run(init, cmd, params);
    return error.Usage;
}
