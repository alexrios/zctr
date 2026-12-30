//! Operations on existing definitions. Pin a pidfd before trusting crun state.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const files = @import("files.zig");
const engine = @import("engine.zig");
const Bytes = []const u8;

pub fn stateName(entry: Runtime.Entry, s: Runtime.Status, paused: bool) Bytes {
    if (!entry.active) return if (s.state == .running or s.state == .restarting) "exited" else @tagName(s.state);
    if (s.state == .restarting) return "restarting";
    if (paused) return "paused";
    return if (entry.pid == null) "starting" else "running";
}

fn formatRfc3339(arena: std.mem.Allocator, ms: i64) !Bytes {
    const secs_i: i64 = @divFloor(ms, 1000);
    if (secs_i < 0) return "1970-01-01T00:00:00Z";
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(secs_i) };
    const day = epoch.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = epoch.getDaySeconds();
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn dockerContainerJson(
    init: std.process.Init,
    runtime: *Runtime,
    target: Bytes,
) !std.json.Value {
    const arena = init.arena.allocator();
    const io = init.io;
    const entry = try runtime.lookup(target);
    const pause_file = try arena.print("{s}/paused", .{entry.id});
    const paused = entry.active and if (runtime.dir.access(io, pause_file, .{})) |_| true else |_| false;
    const s = try runtime.readStatus(entry.id);
    const def = try runtime.definition(entry.id);
    const state = stateName(entry, s, paused);
    const labels_val = try labelsObject(arena, def.spec.labels);
    var ports_obj = std.json.ObjectMap.empty;
    for (def.spec.ports) |p| {
        const key = try arena.print("{d}/{t}", .{ p.container_port, p.protocol });
        var arr = std.json.Array.init(arena);
        var b = std.json.ObjectMap.empty;
        try b.put(arena, "HostIp", .{ .string = p.host_ip });
        try b.put(arena, "HostPort", .{ .string = try arena.print("{d}", .{p.host_port}) });
        try arr.append(.{ .object = b });
        try ports_obj.put(arena, key, .{ .array = arr });
    }
    var nets_obj = std.json.ObjectMap.empty;
    for (def.spec.networks) |ep| {
        var nobj = std.json.ObjectMap.empty;
        try nobj.put(arena, "NetworkID", .{ .string = ep.key });
        try nobj.put(arena, "IPAddress", .{ .string = try arena.print("10.231.{d}.{d}", .{ ep.prefix, ep.address }) });
        const v6 = if (ep.ipv6) try arena.print("fd7a:6374:7200:{x}::{x}", .{ ep.prefix, ep.address }) else "";
        try nobj.put(arena, "GlobalIPv6Address", .{ .string = v6 });
        try nets_obj.put(arena, ep.name, .{ .object = nobj });
    }
    const name_str = if (entry.info.name) |n| try arena.print("/{s}", .{n}) else try arena.print("/{s}", .{entry.id});
    const doc = .{
        .Id = entry.id,
        .Name = name_str,
        .Created = try formatRfc3339(arena, entry.info.created_at_ms),
        .Image = def.spec.digest orelse entry.info.image orelse "",
        .State = .{
            .Status = state,
            .Running = eq(state, "running") or eq(state, "starting"),
            .Paused = paused,
            .Restarting = eq(state, "restarting"),
            .OOMKilled = s.oom_killed,
            .Dead = false,
            .Pid = entry.pid orelse 0,
            .ExitCode = s.exit_code orelse 0,
        },
        .Config = .{
            .Hostname = def.spec.hostname,
            .Image = entry.info.image orelse "",
            .Cmd = def.spec.argv,
            .WorkingDir = def.spec.cwd,
            .User = def.spec.user,
            .Tty = def.spec.tty,
            .OpenStdin = def.spec.interactive,
            .Labels = labels_val,
        },
        .Labels = labels_val,
        .HostConfig = .{
            .Privileged = def.spec.privileged,
            .AutoRemove = entry.info.auto_remove,
            .NetworkMode = if (def.spec.networks.len > 0) def.spec.networks[0].name else def.spec.network,
            .CgroupnsMode = @tagName(def.spec.cgroupns),
            .ReadonlyRootfs = def.spec.read_only or def.spec.rootfs != null,
            .RestartPolicy = .{
                .Name = @tagName(def.spec.restart.mode),
                .MaximumRetryCount = def.spec.restart.limit orelse 0,
            },
        },
        .Mounts = def.spec.mounts,
        .NetworkSettings = .{
            .Ports = std.json.Value{ .object = ports_obj },
            .Networks = std.json.Value{ .object = nets_obj },
        },
    };
    const raw = try std.json.Stringify.valueAlloc(arena, doc, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
}

pub fn inspectCmd(init: std.process.Init, args: []const Bytes, docker_mode: bool) !u8 {
    if (args.len == 0) return error.Usage;
    const arena = init.arena.allocator();
    const tmpl_mod = @import("template.zig");
    var fmt: ?Bytes = null;
    var kind: enum { auto, container, image } = if (docker_mode) .auto else .container;
    var targets: std.ArrayList(Bytes) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |v| {
            fmt = v;
        } else if (try Options.value(args, &i, "--type")) |t| {
            if (eq(t, "image")) {
                kind = .image;
            } else if (eq(t, "container")) {
                kind = .container;
            } else return error.Usage;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.Usage;
        } else {
            try targets.append(arena, a);
        }
    }
    if (targets.items.len == 0) return error.Usage;
    if (!docker_mode and fmt == null and kind == .container and targets.items.len == 1) {
        return run(init, "inspect", targets.items);
    }
    if (kind == .image) {
        return @import("distribution.zig").inspectDockerImages(init, targets.items, fmt);
    }
    var runtime = try Runtime.open(init);
    defer runtime.close();
    var items: std.ArrayList(std.json.Value) = .empty;
    for (targets.items) |target| {
        const val = dockerContainerJson(init, &runtime, target) catch |err| {
            if (err == error.ContainerNotFound and kind == .auto) {
                const img_val = @import("distribution.zig").dockerImageJson(init, target) catch {
                    std.debug.print("Error: No such object: {s}\n", .{target});
                    return 1;
                };
                try items.append(arena, img_val);
                continue;
            }
            if (docker_mode and err == error.ContainerNotFound) {
                std.debug.print("Error: No such object: {s}\n", .{target});
                return 1;
            }
            return err;
        };
        try items.append(arena, val);
    }
    if (fmt) |tmpl| {
        var out = Io.Writer.Allocating.init(arena);
        for (items.items) |item| {
            try out.writer.writeAll(try tmpl_mod.render(arena, tmpl, .{ .root = item }));
            try out.writer.writeByte('\n');
        }
        try Io.File.stdout().writeStreamingAll(init.io, out.written());
        return 0;
    }
    return files.json(init, items.items);
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    if (args.len == 0) return error.Usage;
    const io = init.io;
    const arena = init.arena.allocator();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    var pos: usize = 0;
    var sig: u8 = 9;
    if (eq(cmd, "kill")) {
        if (try Options.value(args, &pos, "--signal") orelse try Options.value(args, &pos, "-s")) |raw| {
            sig = try Options.signal(raw);
            pos += 1;
        }
    }
    if (pos + 1 != args.len) return error.Usage;
    const target = args[pos];
    if (eq(cmd, "wait")) return wait(&runtime, target);
    const entry = try runtime.lookup(target);
    const path = try std.fs.path.join(arena, &.{ runtime.path, entry.id });
    if (eq(cmd, "restart")) {
        if (entry.info.auto_remove) return error.AutoRemoveContainer;
        if (entry.active) try runtime.stop(entry, entry.info.stop_timeout);
        return engine.start(init, entry.id, false);
    }
    const pause_file = try arena.print("{s}/paused", .{entry.id});
    const paused = entry.active and if (runtime.dir.access(io, pause_file, .{})) |_| true else |_| false;
    if (eq(cmd, "inspect")) {
        const s = try runtime.readStatus(entry.id);
        const def = try runtime.definition(entry.id);
        const state = stateName(entry, s, paused);
        return files.json(init, .{
            .id = entry.id,
            .name = entry.info.name,
            .image = entry.info.image,
            .digest = def.spec.digest,
            .state = state,
            .pid = entry.pid,
            .exit_code = s.exit_code,
            .reason = if (!entry.active and s.state == .running) "runtime-lost" else s.reason,
            .created_at_ms = entry.info.created_at_ms,
            .started_at_ms = s.started_at_ms,
            .finished_at_ms = s.finished_at_ms,
            .restart_count = s.restarts,
            .restart_policy = def.spec.restart,
            .health = if (def.spec.health != null) try @import("health.zig").read(&runtime, entry.id) else null,
            .auto_remove = entry.info.auto_remove,
            .project = if (def.spec.project) |p| p.name else null,
            .service = if (def.spec.project) |p| p.service else null,
            .user = def.spec.user,
            .userns = def.spec.userns,
            .privileged = def.spec.privileged,
            .seccomp_unconfined = def.spec.seccomp_unconfined,
            .cgroupns = def.spec.cgroupns,
            .shm_size = def.spec.shm_size,
            .sysctls = def.spec.sysctls,
            .devices = def.spec.devices,
            .extra_hosts = def.spec.extra_hosts,
            .tmpfs = def.spec.tmpfs,
            .cwd = def.spec.cwd,
            .hostname = def.spec.hostname,
            .tty = def.spec.tty,
            .interactive = def.spec.interactive,
            .read_only = def.spec.read_only or def.spec.rootfs != null,
            .limits = def.spec.limits,
            .ulimits = def.spec.ulimits,
            .oom_killed = s.oom_killed,
            .mounts = def.spec.mounts,
            .network = def.spec.network,
            .networks = def.spec.networks,
            .ports = def.spec.ports,
            .labels = try labelsObject(arena, def.spec.labels),
            .stop_signal = def.spec.stop_signal,
            .stop_timeout = def.spec.stop_timeout,
        });
    }
    const pid = entry.pid orelse return error.ContainerNotRunning;
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const current = try Runtime.state(io, arena, path) orelse return error.ContainerNotRunning;
    if (current.pid != pid or try Runtime.exited(fd, 0)) return error.ContainerIdentityMismatch;
    if (eq(cmd, "pause") or eq(cmd, "unpause")) {
        const stop = eq(cmd, "pause");
        if (stop == paused) return error.InvalidContainerState;
        try @import("cgroups.zig").freeze(&runtime, entry.id, stop);
        if (stop) try files.atomic(io, runtime.dir, pause_file, "") else try runtime.dir.deleteFile(io, pause_file);
    } else try Runtime.send(fd, @fromBackingInt(@intCast(sig)));
    @import("events.zig").record(init, entry.id, entry.info.name, cmd, null);
    return files.stdout(init, "{s}\n", .{entry.id});
}

fn wait(runtime: *Runtime, target: Bytes) !u8 {
    const io = runtime.init.io;
    const lock = try runtime.guard();
    var held = true;
    defer if (held) lock.close(io);
    const entry = try runtime.lookupLocked(target);
    const dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    // Pin the exit byte so an already waiting client survives --rm.
    const exit = if (entry.info.auto_remove) try dir.openFile(io, "exit", .{ .follow_symlinks = false }) else null;
    defer if (exit) |file| file.close(io);
    // Pin the lifetime lock before releasing the directory guard. Waiting
    // on it spans restart backoff without polling the definition.
    const owner = if (entry.active) runtime.data.openFile(io, entry.id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    } else null;
    defer if (owner) |file| file.close(io);
    lock.close(io);
    held = false;
    if (owner) |file| {
        try file.lock(io, .shared);
        file.unlock(io);
    }
    // Legacy runtimes and a surviving workload after supervisor loss can
    // outlive the lock. Recheck their state with bounded scratch storage.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var current = runtime.*;
    current.arena = scratch.allocator();
    current.init.arena = &scratch;
    while (entry.active) {
        _ = scratch.reset(.retain_capacity);
        if (!(current.active(dir, entry.id) catch |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        })) break;
        try Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    if (exit) |file| {
        var result: [1]u8 = undefined;
        if (try file.readPositionalAll(io, &result, 0) != 1) return error.ExitCodeUnavailable;
        return files.stdout(runtime.init, "{d}\n", .{result[0]});
    }
    const s = try runtime.readStatus(entry.id);
    return files.stdout(runtime.init, "{d}\n", .{s.exit_code orelse return error.ExitCodeUnavailable});
}

fn labelsObject(arena: std.mem.Allocator, labels: []const Bytes) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    for (labels) |raw| {
        const pair = std.mem.cutScalar(u8, raw, '=') orelse continue;
        try obj.put(arena, pair[0], .{ .string = pair[1] });
    }
    return .{ .object = obj };
}
