//! On-demand Docker Engine compatible HTTP/1.1 server over a private Unix
//! socket (`zctr api serve`). Supports systemd socket activation, idle timeout
//! exit, and strict SO_PEERCRED UID verification on every connection.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const json = std.json;
const http = @import("api_http.zig");
const ops = @import("api_ops.zig");
const files = @import("files.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Bytes = []const u8;
const version = @import("build_options").version;

const ServeOpt = struct {
    socket: ?Bytes = null,
    idle_ms: ?u64 = null,
    once: bool = false,
};

var stop_requested: std.atomic.Value(bool) = .init(false);

fn handleStopSignal(_: linux.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len == 0 or !eq(args[0], "serve")) return error.Usage;
    const arena = init.arena.allocator();
    var opt = ServeOpt{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--once")) {
            opt.once = true;
        } else if (try Options.value(args, &i, "--socket")) |v| {
            if (opt.socket != null or v.len == 0) return error.Usage;
            try files.absolute(v);
            opt.socket = v;
        } else if (try Options.value(args, &i, "--idle-timeout")) |v| {
            opt.idle_ms = try @import("time.zig").durationMs(v);
        } else return error.Usage;
    }

    var adopted = false;
    var bound_path: ?Bytes = null;
    const listen_fd = try openListener(init, opt.socket, &adopted, &bound_path);
    defer {
        _ = linux.close(listen_fd);
        if (!adopted) {
            if (bound_path) |p| Dir.cwd().deleteFile(init.io, p) catch {};
        }
    }

    stop_requested.store(false, .release);
    const sa = linux.Sigaction{
        .handler = .{ .handler = handleStopSignal },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(linux.SIG.INT, &sa, null);
    _ = linux.sigaction(linux.SIG.TERM, &sa, null);

    const exe = try std.process.executablePathAlloc(init.io, arena);
    var srv = ops.Server{
        .init = init,
        .exe = exe,
        .exec_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
    };
    defer srv.deinit();

    var fds = [_]linux.pollfd{
        .{ .fd = listen_fd, .events = linux.POLL.IN },
    };
    while (true) {
        if (stop_requested.load(.acquire)) return 0;
        const timeout_ms: i32 = if (opt.idle_ms) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;
        const rc = linux.poll(&fds, fds.len, timeout_ms);
        if (linux.errno(rc) == .INTR) {
            if (stop_requested.load(.acquire)) return 0;
            continue;
        }
        if (linux.errno(rc) != .SUCCESS) return error.PollFailed;
        if (rc == 0) return 0; // idle timeout reached
        if (fds[0].revents == 0) continue;

        const conn_rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(conn_rc) != .SUCCESS) continue;
        const conn: linux.fd_t = @intCast(conn_rc);
        defer _ = linux.close(conn);

        http.verifyPeerUid(conn) catch continue;
        var req_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer req_arena.deinit();
        handleConnection(&srv, req_arena.allocator(), conn) catch {};
        if (opt.once) return 0;
    }
}

fn openListener(init: std.process.Init, socket_opt: ?Bytes, adopted: *bool, bound_path: *?Bytes) !linux.fd_t {
    const lf = init.environ_map.get("LISTEN_FDS") orelse "";
    const lp = init.environ_map.get("LISTEN_PID") orelse "";
    if (eq(lf, "1") and (std.fmt.parseInt(linux.pid_t, lp, 10) catch 0) == linux.getpid()) {
        adopted.* = true;
        return 3;
    }
    const arena = init.arena.allocator();
    const path = socket_opt orelse try std.fs.path.join(arena, &.{ try files.base(init, .runtime), "docker.sock" });
    if (path.len >= @sizeOf(@FieldType(linux.sockaddr.un, "path"))) return error.SocketPathTooLong;
    const parent = std.fs.path.dirname(path) orelse return error.InvalidSocketPath;
    const dir = try files.private(init.io, .cwd(), parent);
    dir.close(init.io);
    Dir.cwd().deleteFile(init.io, path) catch |err| if (err != error.FileNotFound) return err;

    const sock_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock_rc) != .SUCCESS) return error.SocketCreateFailed;
    const fd: linux.fd_t = @intCast(sock_rc);
    errdefer _ = linux.close(fd);
    var addr = linux.sockaddr.un{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(2 + path.len + 1);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.SocketBindFailed;
    errdefer Dir.cwd().deleteFile(init.io, path) catch {};
    const path_z = try arena.dupeSentinel(u8, path, 0);
    if (linux.errno(linux.fchmodat(linux.AT.FDCWD, path_z.ptr, 0o600)) != .SUCCESS) return error.SocketChmodFailed;
    if (linux.errno(linux.listen(fd, 64)) != .SUCCESS) return error.SocketListenFailed;
    bound_path.* = path;
    return fd;
}

fn handleConnection(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const req = (try http.readRequestHead(arena, fd)) orelse return;
    const m = req.method;
    const p = req.path;

    if (eq(p, "/_ping") and (eq(m, "GET") or eq(m, "HEAD"))) {
        return http.send(arena, fd, 200, "text/plain; charset=utf-8", "OK", eq(m, "HEAD"));
    }
    if (eq(p, "/version") and eq(m, "GET")) return ops.versionResponse(arena, fd);
    if (eq(p, "/info") and eq(m, "GET")) return infoResponse(srv, arena, fd);
    if (eq(p, "/events") and eq(m, "GET")) return eventsResponse(srv, arena, fd, req);
    if (eq(p, "/build") and eq(m, "POST")) return ops.buildImage(srv, arena, fd, req);

    if (eq(p, "/containers/json") and eq(m, "GET")) return ops.listContainers(srv, arena, fd, req);
    if (eq(p, "/containers/create") and eq(m, "POST")) return ops.createContainer(srv, arena, fd, req);
    if (mem.cutPrefix(u8, p, "/containers/")) |rest| return routeContainer(srv, arena, fd, req, rest);

    if (mem.cutPrefix(u8, p, "/exec/")) |rest| return routeExec(srv, arena, fd, req, rest);

    if (eq(p, "/images/json") and eq(m, "GET")) return listImages(srv, arena, fd);
    if (eq(p, "/images/create") and eq(m, "POST")) return pullImage(srv, arena, fd, req);
    if (eq(p, "/images/prune") and eq(m, "POST")) return pruneImages(srv, arena, fd);
    if (mem.cutPrefix(u8, p, "/images/")) |rest| return routeImage(srv, arena, fd, req, rest);

    if (eq(p, "/volumes") and eq(m, "GET")) return listVolumes(srv, arena, fd);
    if (eq(p, "/volumes/create") and eq(m, "POST")) return createVolume(srv, arena, fd, req);
    if (eq(p, "/volumes/prune") and eq(m, "POST")) return pruneVolumes(srv, arena, fd);
    if (mem.cutPrefix(u8, p, "/volumes/")) |name| return routeVolume(srv, arena, fd, req, name);

    if (eq(p, "/networks") and eq(m, "GET")) return listNetworks(srv, arena, fd);
    if (eq(p, "/networks/create") and eq(m, "POST")) return createNetwork(srv, arena, fd, req);
    if (eq(p, "/networks/prune") and eq(m, "POST")) return pruneNetworks(srv, arena, fd);
    if (mem.cutPrefix(u8, p, "/networks/")) |rest| return routeNetwork(srv, arena, fd, req, rest);

    return http.sendError(arena, fd, 404, "not found");
}

fn routeContainer(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, rest: Bytes) !void {
    const m = req.method;
    const split = mem.cutScalar(u8, rest, '/');
    const id = if (split) |s| s[0] else rest;
    const action = if (split) |s| s[1] else "";
    if (id.len == 0) return http.sendError(arena, fd, 404, "missing container id");

    if (action.len == 0 and eq(m, "DELETE")) {
        var args = std.ArrayList(Bytes).empty;
        try args.appendSlice(arena, &.{ "--diagnostics=json", "rm" });
        if (try req.paramBool(arena, "force")) try args.append(arena, "-f");
        try args.append(arena, id);
        const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "json") and eq(m, "GET")) return ops.inspectContainer(srv, arena, fd, id);
    if (eq(action, "logs") and eq(m, "GET")) return ops.containerLogs(srv, arena, fd, req, id);
    if (eq(action, "exec") and eq(m, "POST")) return ops.createExec(srv, arena, fd, req, id);
    if (eq(action, "archive") and eq(m, "GET")) return ops.archiveOp(srv, arena, fd, req, id, false);
    if (eq(action, "archive") and eq(m, "PUT")) return ops.archiveOp(srv, arena, fd, req, id, true);

    if (!eq(m, "POST")) return http.sendError(arena, fd, 405, "method not allowed");
    if (eq(action, "start")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "start", id });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "stop") or eq(action, "restart")) {
        var args = std.ArrayList(Bytes).empty;
        try args.appendSlice(arena, &.{ "--diagnostics=json", action });
        if (eq(action, "stop")) {
            if (try req.param(arena, "t")) |t| try args.appendSlice(arena, &.{ "-t", t });
        }
        try args.append(arena, id);
        const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "kill")) {
        var args = std.ArrayList(Bytes).empty;
        try args.appendSlice(arena, &.{ "--diagnostics=json", "kill" });
        if (try req.param(arena, "signal")) |s| try args.appendSlice(arena, &.{ "-s", s });
        try args.append(arena, id);
        const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "pause") or eq(action, "unpause")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", action, id });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "rename")) {
        const name = try req.param(arena, "name") orelse return http.sendError(arena, fd, 400, "missing name");
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "rename", id, name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if (eq(action, "wait")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "wait", id });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        const code = std.fmt.parseInt(i64, mem.trim(u8, res.stdout, " \t\r\n"), 10) catch 0;
        return http.sendJson(arena, fd, 200, .{ .StatusCode = code });
    }
    return http.sendError(arena, fd, 404, "not found");
}

fn routeExec(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, rest: Bytes) !void {
    const split = mem.cutScalar(u8, rest, '/') orelse return http.sendError(arena, fd, 404, "not found");
    if (eq(split[1], "start") and eq(req.method, "POST")) return ops.startExec(srv, arena, fd, req, split[0]);
    if (eq(split[1], "json") and eq(req.method, "GET")) {
        const rec = srv.execs.get(split[0]) orelse return http.sendError(arena, fd, 404, "exec not found");
        return http.sendJson(arena, fd, 200, .{
            .ID = rec.id,
            .Running = rec.running,
            .ExitCode = rec.exit_code,
            .ContainerID = rec.container_id,
        });
    }
    return http.sendError(arena, fd, 404, "not found");
}

fn infoResponse(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const ps = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "ps", "-a", "--json" });
    const imgs = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "images", "--json" });
    const c_items = if (ps.code == 0) json.parseFromSliceLeaky([]const json.Value, arena, ps.stdout, .{}) catch &.{} else &.{};
    const i_items = if (imgs.code == 0) json.parseFromSliceLeaky([]const json.Value, arena, imgs.stdout, .{}) catch &.{} else &.{};
    var running: usize = 0;
    var paused: usize = 0;
    for (c_items) |it| if (it == .object) if (it.object.get("status")) |sv| if (sv == .string) {
        if (eq(sv.string, "running") or eq(sv.string, "starting")) running += 1;
        if (eq(sv.string, "paused")) paused += 1;
    };
    return http.sendJson(arena, fd, 200, .{
        .ID = "zctr",
        .ServerVersion = version,
        .Driver = "overlayfs",
        .CgroupVersion = "2",
        .OSType = "linux",
        .Architecture = if (@import("builtin").cpu.arch == .aarch64) "aarch64" else "x86_64",
        .Containers = c_items.len,
        .ContainersRunning = running,
        .ContainersPaused = paused,
        .ContainersStopped = c_items.len -| (running + paused),
        .Images = i_items.len,
        .SecurityOptions = &[_]Bytes{ "name=rootless", "name=seccomp,profile=default", "name=userns" },
    });
}

fn eventsResponse(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    var args = std.ArrayList(Bytes).empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "events", "--json" });
    if (try req.param(arena, "since")) |s| if (s.len > 0) try args.appendSlice(arena, &.{ "--since", s });
    if (try req.param(arena, "until")) |u| if (u.len > 0) try args.appendSlice(arena, &.{ "--until", u });
    const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    return http.send(arena, fd, 200, "application/json", res.stdout, false);
}

fn listImages(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "images", "--json" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    const items = json.parseFromSliceLeaky([]const json.Value, arena, res.stdout, .{}) catch return http.send(arena, fd, 200, "application/json", "[]", false);
    var out = std.ArrayList(json.Value).empty;
    for (items) |it| {
        if (it != .object) continue;
        const digest = if (it.object.get("digest")) |d| if (d == .string) d.string else "" else "";
        const ref = if (it.object.get("reference")) |r| if (r == .string) r.string else "" else "";
        const size = if (it.object.get("size_bytes")) |s| if (s == .integer) s.integer else 0 else 0;
        var row = json.ObjectMap.empty;
        try row.put(arena, "Id", .{ .string = digest });
        var tags = json.Array.init(arena);
        if (ref.len > 0) try tags.append(.{ .string = ref });
        try row.put(arena, "RepoTags", .{ .array = tags });
        try row.put(arena, "Size", .{ .integer = size });
        try out.append(arena, .{ .object = row });
    }
    return http.sendJson(arena, fd, 200, out.items);
}

fn pullImage(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    const from_img = try req.param(arena, "fromImage") orelse return http.sendError(arena, fd, 400, "missing fromImage");
    const tag = try req.param(arena, "tag");
    const ref = if (tag) |t| (if (t.len > 0 and mem.findScalar(u8, from_img, '@') == null) try arena.print("{s}:{s}", .{ from_img, t }) else from_img) else from_img;
    var args = std.ArrayList(Bytes).empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "pull", "-q" });
    if (try req.param(arena, "platform")) |pl| if (pl.len > 0) try args.appendSlice(arena, &.{ "--platform", pl });
    try args.append(arena, ref);
    const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    const body = try json.Stringify.valueAlloc(arena, .{ .status = "Downloaded", .id = ref }, .{});
    return http.send(arena, fd, 200, "application/json", try arena.print("{s}\n", .{body}), false);
}

fn pruneImages(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "gc" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    return http.sendJson(arena, fd, 200, .{ .ImagesDeleted = &[_]Bytes{}, .SpaceReclaimed = 0 });
}

fn routeImage(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, rest: Bytes) !void {
    if (mem.cutSuffix(u8, rest, "/json")) |name| {
        if (!eq(req.method, "GET")) return http.sendError(arena, fd, 405, "method not allowed");
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "image", "inspect", name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        const v = json.parseFromSliceLeaky(json.Value, arena, res.stdout, .{}) catch return http.send(arena, fd, 200, "application/json", res.stdout, false);
        if (v == .object) {
            const id = if (v.object.get("digest")) |d| if (d == .string) d.string else "" else "";
            var out = json.ObjectMap.empty;
            try out.put(arena, "Id", .{ .string = id });
            try out.put(arena, "Os", .{ .string = "linux" });
            if (v.object.get("config")) |cfg| try out.put(arena, "Config", cfg);
            return http.sendJson(arena, fd, 200, json.Value{ .object = out });
        }
        return http.send(arena, fd, 200, "application/json", res.stdout, false);
    }
    if (mem.cutSuffix(u8, rest, "/tag")) |name| {
        if (!eq(req.method, "POST")) return http.sendError(arena, fd, 405, "method not allowed");
        const repo = try req.param(arena, "repo") orelse return http.sendError(arena, fd, 400, "missing repo");
        const tag = try req.param(arena, "tag") orelse "latest";
        const dest = try arena.print("{s}:{s}", .{ repo, tag });
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "tag", name, dest });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 201, "application/json", "", false);
    }
    if (eq(req.method, "DELETE")) {
        const force = if (try req.param(arena, "force")) |f| (eq(f, "1") or eq(f, "true")) else false;
        const argv: []const Bytes = if (force)
            &.{ "--diagnostics=json", "rmi", "-f", "--", rest }
        else
            &.{ "--diagnostics=json", "rmi", "--", rest };
        const res = try ops.runCli(arena, srv.init.io, srv.exe, argv);
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.sendJson(arena, fd, 200, &[_]struct { Deleted: Bytes }{.{ .Deleted = rest }});
    }
    return http.sendError(arena, fd, 404, "not found");
}

fn listVolumes(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "volume", "ls", "--json" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    const items = json.parseFromSliceLeaky([]const json.Value, arena, res.stdout, .{}) catch return http.sendJson(arena, fd, 200, .{ .Volumes = &[_]Bytes{} });
    var vols = std.ArrayList(json.Value).empty;
    for (items) |it| if (it == .object) if (it.object.get("name")) |n| if (n == .string) {
        var vo = json.ObjectMap.empty;
        try vo.put(arena, "Name", n);
        try vo.put(arena, "Driver", .{ .string = "local" });
        try vols.append(arena, .{ .object = vo });
    };
    return http.sendJson(arena, fd, 200, .{ .Volumes = vols.items });
}

fn createVolume(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
    const parsed = if (body.len > 0) json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch return http.sendError(arena, fd, 400, "invalid JSON") else json.Value{ .object = json.ObjectMap.empty };
    var args = std.ArrayList(Bytes).empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "volume", "create" });
    if (parsed == .object) if (parsed.object.get("Name")) |n| if (n == .string and n.string.len > 0) try args.append(arena, n.string);
    const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    const name = mem.trim(u8, res.stdout, " \t\r\n");
    return http.sendJson(arena, fd, 201, .{ .Name = name, .Driver = "local" });
}

fn pruneVolumes(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "volume", "prune" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    return http.sendJson(arena, fd, 200, .{ .VolumesDeleted = &[_]Bytes{}, .SpaceReclaimed = 0 });
}

fn routeVolume(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, name: Bytes) !void {
    if (eq(req.method, "GET")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "volume", "inspect", name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        const v = json.parseFromSliceLeaky(json.Value, arena, res.stdout, .{}) catch return http.sendError(arena, fd, 500, "invalid volume inspect");
        const mount = if (v == .object) (if (v.object.get("path")) |mp| if (mp == .string) mp.string else "" else "") else "";
        return http.sendJson(arena, fd, 200, .{ .Name = name, .Driver = "local", .Mountpoint = mount });
    }
    if (eq(req.method, "DELETE")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "volume", "rm", name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    return http.sendError(arena, fd, 405, "method not allowed");
}

fn listNetworks(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "network", "ls", "--json" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    const items = json.parseFromSliceLeaky([]const json.Value, arena, res.stdout, .{}) catch return http.send(arena, fd, 200, "application/json", "[]", false);
    var out = std.ArrayList(json.Value).empty;
    for (items) |it| if (it == .object) {
        var row = json.ObjectMap.empty;
        if (it.object.get("name")) |n| try row.put(arena, "Name", n);
        if (it.object.get("id")) |id| try row.put(arena, "Id", id);
        if (it.object.get("internal")) |b| try row.put(arena, "Internal", b);
        try row.put(arena, "Driver", .{ .string = "zctr" });
        try out.append(arena, .{ .object = row });
    };
    return http.sendJson(arena, fd, 200, out.items);
}

fn createNetwork(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
    const parsed = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch return http.sendError(arena, fd, 400, "invalid JSON");
    if (parsed != .object) return http.sendError(arena, fd, 400, "expected JSON object");
    const name = if (parsed.object.get("Name")) |n| if (n == .string) n.string else return http.sendError(arena, fd, 400, "missing Name") else return http.sendError(arena, fd, 400, "missing Name");
    var args = std.ArrayList(Bytes).empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "network", "create" });
    if (parsed.object.get("Internal")) |b| if (b == .bool and b.bool) try args.append(arena, "--internal");
    try args.append(arena, name);
    const res = try ops.runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    return http.sendJson(arena, fd, 201, .{ .Id = name, .Warning = "" });
}

fn pruneNetworks(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t) !void {
    const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "network", "prune" });
    if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
    return http.sendJson(arena, fd, 200, .{ .NetworksDeleted = &[_]Bytes{} });
}

fn routeNetwork(srv: *ops.Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, rest: Bytes) !void {
    const split = mem.cutScalar(u8, rest, '/');
    const name = if (split) |s| s[0] else rest;
    const action = if (split) |s| s[1] else "";
    if (action.len == 0 and eq(req.method, "GET")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "network", "inspect", name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        const v = json.parseFromSliceLeaky(json.Value, arena, res.stdout, .{}) catch return http.send(arena, fd, 200, "application/json", res.stdout, false);
        if (v == .object) {
            var row = json.ObjectMap.empty;
            if (v.object.get("name")) |n| try row.put(arena, "Name", n);
            if (v.object.get("id")) |id| try row.put(arena, "Id", id);
            if (v.object.get("internal")) |b| try row.put(arena, "Internal", b);
            try row.put(arena, "Driver", .{ .string = "zctr" });
            return http.sendJson(arena, fd, 200, json.Value{ .object = row });
        }
        return http.send(arena, fd, 200, "application/json", res.stdout, false);
    }
    if (action.len == 0 and eq(req.method, "DELETE")) {
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "network", "rm", name });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 204, "application/json", "", false);
    }
    if ((eq(action, "connect") or eq(action, "disconnect")) and eq(req.method, "POST")) {
        const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
        const parsed = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch return http.sendError(arena, fd, 400, "invalid JSON");
        if (parsed != .object) return http.sendError(arena, fd, 400, "expected JSON object");
        const cid = if (parsed.object.get("Container")) |c| if (c == .string) c.string else return http.sendError(arena, fd, 400, "missing Container") else return http.sendError(arena, fd, 400, "missing Container");
        const res = try ops.runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "network", action, name, cid });
        if (res.code != 0) return ops.sendCliErr(arena, fd, res.stderr);
        return http.send(arena, fd, 200, "application/json", "", false);
    }
    return http.sendError(arena, fd, 404, "not found");
}
