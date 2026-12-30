//! Resource endpoint handlers for the on-demand Docker Engine HTTP API.
//! Each call invokes `/proc/self/exe` with bounded arenas so locks, cwd, and
//! errors stay isolated per request.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const mem = std.mem;
const json = std.json;
const http = @import("api_http.zig");
const files = @import("files.zig");
const eq = @import("options.zig").eq;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const version = @import("build_options").version;

pub const ExecRecord = struct {
    id: Bytes,
    container_id: Bytes,
    cmd: []const Bytes,
    env: []const Bytes,
    user: ?Bytes = null,
    cwd: ?Bytes = null,
    tty: bool = false,
    privileged: bool = false,
    exit_code: ?i64 = null,
    running: bool = false,
};

pub const Server = struct {
    init: std.process.Init,
    exe: Bytes,
    execs: std.StringHashMapUnmanaged(ExecRecord) = .empty,
    exec_arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Server) void {
        self.exec_arena.deinit();
    }
};

pub const CliResult = struct {
    code: u8,
    stdout: Bytes,
    stderr: Bytes,
};

pub fn runCli(arena: mem.Allocator, io: Io, exe: Bytes, args: []const Bytes) !CliResult {
    var argv = List.empty;
    try argv.append(arena, exe);
    try argv.appendSlice(arena, args);
    const res = try std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        .signal => |s| @min(@as(u8, 128) +| @as(u8, @intCast(@backingInt(s))), 255),
        else => 125,
    };
    return .{ .code = code, .stdout = res.stdout, .stderr = res.stderr };
}

pub fn errorStatus(err_msg: Bytes) u16 {
    if (mem.find(u8, err_msg, "NotFound") != null or mem.find(u8, err_msg, "NotCached") != null) return 404;
    if (mem.find(u8, err_msg, "InUse") != null or mem.find(u8, err_msg, "Exists") != null or
        mem.find(u8, err_msg, "Running") != null or mem.find(u8, err_msg, "AlreadyConnected") != null or
        mem.find(u8, err_msg, "InvalidContainerState") != null) return 409;
    return 400;
}

pub fn extractErr(arena: mem.Allocator, stderr: Bytes) Bytes {
    var lines = mem.splitBackwardsScalar(u8, mem.trim(u8, stderr, " \t\r\n"), '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (mem.startsWith(u8, trimmed, "{")) {
            const parsed = json.parseFromSliceLeaky(json.Value, arena, trimmed, .{}) catch continue;
            if (parsed == .object) {
                if (parsed.object.get("error")) |ev| if (ev == .string) return ev.string;
            }
        }
        return trimmed;
    }
    return "operation failed";
}

pub fn sendCliErr(arena: mem.Allocator, fd: linux.fd_t, stderr: Bytes) !void {
    const msg = extractErr(arena, stderr);
    return http.sendError(arena, fd, errorStatus(msg), msg);
}

fn jsonStr(obj: json.ObjectMap, key: Bytes) ?Bytes {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn jsonBool(obj: json.ObjectMap, key: Bytes) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

fn jsonInt(obj: json.ObjectMap, key: Bytes) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn dockerStatus(status: Bytes) Bytes {
    if (eq(status, "running") or eq(status, "starting")) return "running";
    if (eq(status, "paused")) return "paused";
    if (eq(status, "created")) return "created";
    if (eq(status, "restarting")) return "restarting";
    return "exited";
}

pub fn listContainers(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    var args = List.empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "ps", "--json" });
    if (try req.paramBool(arena, "all")) try args.append(arena, "-a");
    if (try req.param(arena, "filters")) |raw_f| {
        const parsed = json.parseFromSliceLeaky(json.Value, arena, raw_f, .{}) catch {
            return http.sendError(arena, fd, 400, "invalid filters JSON");
        };
        if (parsed == .object) {
            try appendContainerFilters(arena, &args, parsed.object);
        }
    }
    const res = try runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return sendCliErr(arena, fd, res.stderr);
    const items = json.parseFromSliceLeaky([]const json.Value, arena, res.stdout, .{}) catch return http.send(arena, fd, 200, "application/json", "[]", false);
    var out = std.ArrayList(json.Value).empty;
    const limit = if (try req.param(arena, "limit")) |l| std.fmt.parseInt(usize, l, 10) catch items.len else items.len;
    for (items) |it| {
        if (out.items.len >= limit) break;
        if (it != .object) continue;
        const o = it.object;
        const id = jsonStr(o, "id") orelse continue;
        const st = jsonStr(o, "status") orelse "exited";
        const name = jsonStr(o, "name");
        const img = jsonStr(o, "image") orelse "";
        const created_ms = jsonInt(o, "created_at_ms") orelse 0;
        var row = json.ObjectMap.empty;
        try row.put(arena, "Id", .{ .string = id });
        var names = json.Array.init(arena);
        if (name) |n| try names.append(.{ .string = try arena.print("/{s}", .{n}) });
        try row.put(arena, "Names", .{ .array = names });
        try row.put(arena, "Image", .{ .string = img });
        try row.put(arena, "State", .{ .string = dockerStatus(st) });
        try row.put(arena, "Status", .{ .string = st });
        try row.put(arena, "Created", .{ .integer = @divFloor(created_ms, 1000) });
        try row.put(arena, "Labels", .{ .object = json.ObjectMap.empty });
        if (runCli(arena, srv.init.io, srv.exe, &.{ "inspect", id })) |ins| {
            if (ins.code == 0) {
                if (json.parseFromSliceLeaky(json.Value, arena, ins.stdout, .{})) |iv| {
                    if (iv == .object) {
                        if (iv.object.get("labels")) |lv| if (lv == .object) try row.put(arena, "Labels", lv);
                        if (iv.object.get("ports")) |pv| try row.put(arena, "Ports", try mapListPorts(arena, pv));
                    }
                } else |_| {}
            }
        } else |_| {}
        try out.append(arena, .{ .object = row });
    }
    return http.sendJson(arena, fd, 200, out.items);
}

fn appendContainerFilters(arena: mem.Allocator, args: *List, obj: json.ObjectMap) !void {
    for (obj.keys(), obj.values()) |k, v| {
        if (v != .array) continue;
        for (v.array.items) |entry| {
            if (entry != .string) continue;
            const val = entry.string;
            if (eq(k, "id") or eq(k, "name") or eq(k, "label")) {
                try args.appendSlice(arena, &.{ "--filter", try arena.print("{s}={s}", .{ k, val }) });
            } else if (eq(k, "status")) {
                const mapped = if (eq(val, "running") or eq(val, "paused") or eq(val, "created") or eq(val, "restarting") or eq(val, "exited") or eq(val, "stopped")) val else continue;
                try args.appendSlice(arena, &.{ "--filter", try arena.print("status={s}", .{mapped}) });
            }
        }
    }
}

fn mapListPorts(arena: mem.Allocator, pv: json.Value) !json.Value {
    var arr = json.Array.init(arena);
    if (pv == .array) {
        for (pv.array.items) |p| {
            if (p != .object) continue;
            var obj = json.ObjectMap.empty;
            try obj.put(arena, "IP", .{ .string = jsonStr(p.object, "host_ip") orelse "127.0.0.1" });
            try obj.put(arena, "PrivatePort", .{ .integer = jsonInt(p.object, "container_port") orelse 0 });
            try obj.put(arena, "PublicPort", .{ .integer = jsonInt(p.object, "host_port") orelse 0 });
            try obj.put(arena, "Type", .{ .string = jsonStr(p.object, "protocol") orelse "tcp" });
            try arr.append(.{ .object = obj });
        }
    }
    return .{ .array = arr };
}

pub fn inspectContainer(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, id: Bytes) !void {
    const res = try runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "inspect", id });
    if (res.code != 0) return sendCliErr(arena, fd, res.stderr);
    const v = json.parseFromSliceLeaky(json.Value, arena, res.stdout, .{}) catch {
        return http.sendError(arena, fd, 500, "invalid inspect output");
    };
    if (v != .object) return http.sendError(arena, fd, 500, "invalid inspect output");
    const o = v.object;
    const cid = jsonStr(o, "id") orelse id;
    const st = jsonStr(o, "state") orelse "exited";
    const status = dockerStatus(st);
    const running = eq(status, "running");
    const paused = eq(status, "paused");
    const name = if (jsonStr(o, "name")) |n| try arena.print("/{s}", .{n}) else try arena.print("/{s}", .{cid[0..@min(cid.len, 12)]});
    var ports_map = json.ObjectMap.empty;
    if (o.get("ports")) |pv| if (pv == .array) {
        for (pv.array.items) |p| {
            if (p != .object) continue;
            const cport = jsonInt(p.object, "container_port") orelse continue;
            const hport = jsonInt(p.object, "host_port") orelse continue;
            const proto = jsonStr(p.object, "protocol") orelse "tcp";
            const hip = jsonStr(p.object, "host_ip") orelse "127.0.0.1";
            const key = try arena.print("{d}/{s}", .{ cport, proto });
            var bind = json.ObjectMap.empty;
            try bind.put(arena, "HostIp", .{ .string = hip });
            try bind.put(arena, "HostPort", .{ .string = try arena.print("{d}", .{hport}) });
            var list = json.Array.init(arena);
            try list.append(.{ .object = bind });
            try ports_map.put(arena, key, .{ .array = list });
        }
    };
    const labels_val: json.Value = if (o.get("labels")) |lv| if (lv == .object) lv else .{ .object = json.ObjectMap.empty } else .{ .object = json.ObjectMap.empty };
    const exit_code = jsonInt(o, "exit_code") orelse 0;
    const pid = jsonInt(o, "pid") orelse 0;
    const oom = jsonBool(o, "oom_killed");
    const net_mode = jsonStr(o, "network") orelse "pasta";
    var nets_map = json.ObjectMap.empty;
    if (o.get("networks")) |nv| if (nv == .array) {
        for (nv.array.items) |ep| {
            if (ep != .object) continue;
            const nname = jsonStr(ep.object, "name") orelse continue;
            const prefix = jsonInt(ep.object, "prefix") orelse 0;
            const addr = jsonInt(ep.object, "address") orelse 0;
            var info = json.ObjectMap.empty;
            try info.put(arena, "IPAddress", .{ .string = try arena.print("10.231.{d}.{d}", .{ prefix, addr }) });
            try info.put(arena, "NetworkID", .{ .string = jsonStr(ep.object, "key") orelse nname });
            try nets_map.put(arena, nname, .{ .object = info });
        }
    };
    var cfg = json.ObjectMap.empty;
    try cfg.put(arena, "Hostname", .{ .string = jsonStr(o, "hostname") orelse "zctr" });
    try cfg.put(arena, "User", .{ .string = jsonStr(o, "user") orelse "" });
    try cfg.put(arena, "Tty", .{ .bool = jsonBool(o, "tty") });
    try cfg.put(arena, "OpenStdin", .{ .bool = jsonBool(o, "interactive") });
    try cfg.put(arena, "Image", .{ .string = jsonStr(o, "image") orelse "" });
    try cfg.put(arena, "WorkingDir", .{ .string = jsonStr(o, "cwd") orelse "/" });
    try cfg.put(arena, "Labels", labels_val);
    var host_cfg = json.ObjectMap.empty;
    try host_cfg.put(arena, "NetworkMode", .{ .string = net_mode });
    try host_cfg.put(arena, "AutoRemove", .{ .bool = jsonBool(o, "auto_remove") });
    try host_cfg.put(arena, "ReadonlyRootfs", .{ .bool = jsonBool(o, "read_only") });
    try host_cfg.put(arena, "Privileged", .{ .bool = jsonBool(o, "privileged") });
    if (jsonStr(o, "cgroupns")) |cgm| {
        try host_cfg.put(arena, "CgroupnsMode", .{ .string = cgm });
    }
    if (jsonStr(o, "shm_size")) |shm| {
        if (std.fmt.parseInt(i64, shm, 10)) |n| {
            try host_cfg.put(arena, "ShmSize", .{ .integer = n });
        } else |_| {}
    }
    if (jsonBool(o, "seccomp_unconfined")) {
        var so = json.Array.init(arena);
        try so.append(.{ .string = "seccomp=unconfined" });
        try host_cfg.put(arena, "SecurityOpt", .{ .array = so });
    }
    if (o.get("sysctls")) |sv| if (sv == .array and sv.array.items.len > 0) {
        var sm = json.ObjectMap.empty;
        for (sv.array.items) |it| {
            if (it != .string) continue;
            const pair = mem.cutScalar(u8, it.string, '=') orelse continue;
            try sm.put(arena, pair[0], .{ .string = pair[1] });
        }
        try host_cfg.put(arena, "Sysctls", .{ .object = sm });
    };
    if (o.get("devices")) |dv| if (dv == .array and dv.array.items.len > 0) {
        var da = json.Array.init(arena);
        for (dv.array.items) |it| {
            if (it != .string) continue;
            const pair = mem.cutScalar(u8, it.string, ':') orelse continue;
            var dobj = json.ObjectMap.empty;
            try dobj.put(arena, "PathOnHost", .{ .string = pair[0] });
            try dobj.put(arena, "PathInContainer", .{ .string = pair[1] });
            try dobj.put(arena, "CgroupPermissions", .{ .string = "rwm" });
            try da.append(.{ .object = dobj });
        }
        try host_cfg.put(arena, "Devices", .{ .array = da });
    };
    if (o.get("extra_hosts")) |ev| if (ev == .array and ev.array.items.len > 0) {
        try host_cfg.put(arena, "ExtraHosts", ev);
    };
    try host_cfg.put(arena, "PortBindings", .{ .object = ports_map });
    const mounts_val: json.Value = if (o.get("mounts")) |mv|
        if (mv == .array) mv else .{ .array = json.Array.init(arena) }
    else
        .{ .array = json.Array.init(arena) };
    var state = json.ObjectMap.empty;
    try state.put(arena, "Status", .{ .string = status });
    try state.put(arena, "Running", .{ .bool = running });
    try state.put(arena, "Paused", .{ .bool = paused });
    try state.put(arena, "Restarting", .{ .bool = eq(status, "restarting") });
    try state.put(arena, "OOMKilled", .{ .bool = oom });
    try state.put(arena, "Pid", .{ .integer = pid });
    try state.put(arena, "ExitCode", .{ .integer = exit_code });
    var net_settings = json.ObjectMap.empty;
    try net_settings.put(arena, "Ports", .{ .object = ports_map });
    try net_settings.put(arena, "Networks", .{ .object = nets_map });
    var resp = json.ObjectMap.empty;
    try resp.put(arena, "Id", .{ .string = cid });
    try resp.put(arena, "Name", .{ .string = name });
    try resp.put(arena, "Image", .{ .string = jsonStr(o, "digest") orelse "" });
    try resp.put(arena, "State", .{ .object = state });
    try resp.put(arena, "Config", .{ .object = cfg });
    try resp.put(arena, "HostConfig", .{ .object = host_cfg });
    try resp.put(arena, "Mounts", mounts_val);
    try resp.put(arena, "NetworkSettings", .{ .object = net_settings });
    return http.sendJson(arena, fd, 200, json.Value{ .object = resp });
}

pub fn createContainer(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
    const parsed = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch {
        return http.sendError(arena, fd, 400, "invalid JSON body");
    };
    if (parsed != .object) return http.sendError(arena, fd, 400, "expected JSON object");
    const o = parsed.object;
    const img = jsonStr(o, "Image") orelse return http.sendError(arena, fd, 400, "missing Image");

    var args = List.empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "create" });
    if (try req.param(arena, "name")) |name| try args.appendSlice(arena, &.{ "--name", name });
    if (jsonBool(o, "Tty")) try args.append(arena, "-t");
    if (jsonBool(o, "OpenStdin")) try args.append(arena, "-i");
    if (jsonStr(o, "Hostname")) |h| try args.appendSlice(arena, &.{ "--hostname", h });
    if (jsonStr(o, "WorkingDir")) |w| try args.appendSlice(arena, &.{ "-w", w });
    if (jsonStr(o, "User")) |u| try args.appendSlice(arena, &.{ "-u", u });
    if (o.get("Env")) |ev| if (ev == .array) {
        for (ev.array.items) |it| if (it == .string) try args.appendSlice(arena, &.{ "-e", it.string });
    };
    if (o.get("Labels")) |lv| if (lv == .object) {
        for (lv.object.keys(), lv.object.values()) |k, v| {
            if (v == .string) try args.appendSlice(arena, &.{ "-l", try arena.print("{s}={s}", .{ k, v.string }) });
        }
    };
    if (o.get("Entrypoint")) |ep| {
        if (ep == .string and ep.string.len > 0) try args.appendSlice(arena, &.{ "--entrypoint", ep.string });
        if (ep == .array and ep.array.items.len > 0 and ep.array.items[0] == .string) {
            try args.appendSlice(arena, &.{ "--entrypoint", ep.array.items[0].string });
        }
    }
    if (o.get("HostConfig")) |hc| if (hc == .object) try appendHostConfig(arena, &args, hc.object, o.get("ExposedPorts"));
    try args.append(arena, img);
    if (o.get("Entrypoint")) |ep| if (ep == .array and ep.array.items.len > 1) {
        for (ep.array.items[1..]) |it| if (it == .string) try args.append(arena, it.string);
    };
    if (o.get("Cmd")) |cv| if (cv == .array) {
        for (cv.array.items) |it| if (it == .string) try args.append(arena, it.string);
    };

    const res = try runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return sendCliErr(arena, fd, res.stderr);
    const id = mem.trim(u8, res.stdout, " \t\r\n");
    return http.sendJson(arena, fd, 201, .{ .Id = id, .Warnings = &[_]Bytes{} });
}

fn appendHostConfig(arena: mem.Allocator, args: *List, hc: json.ObjectMap, exposed: ?json.Value) !void {
    if (jsonBool(hc, "AutoRemove")) try args.append(arena, "--rm");
    if (jsonBool(hc, "ReadonlyRootfs")) try args.append(arena, "--read-only");
    if (jsonBool(hc, "Privileged")) try args.append(arena, "--privileged");
    if (jsonStr(hc, "CgroupnsMode")) |cgm| {
        if (cgm.len > 0) try args.appendSlice(arena, &.{ "--cgroupns", cgm });
    }
    if (jsonInt(hc, "ShmSize")) |sz| {
        if (sz > 0) try args.appendSlice(arena, &.{ "--shm-size", try arena.print("{d}", .{sz}) });
    }
    if (hc.get("SecurityOpt")) |sv| if (sv == .array) {
        for (sv.array.items) |s| {
            if (s == .string) try args.appendSlice(arena, &.{ "--security-opt", s.string });
        }
    };
    if (hc.get("Sysctls")) |sv| if (sv == .object) {
        for (sv.object.keys(), sv.object.values()) |k, v| {
            if (v == .string) {
                try args.appendSlice(arena, &.{ "--sysctl", try arena.print("{s}={s}", .{ k, v.string }) });
            }
        }
    };
    if (hc.get("Devices")) |dv| if (dv == .array) {
        for (dv.array.items) |d| {
            if (d != .object) continue;
            const host = jsonStr(d.object, "PathOnHost") orelse continue;
            const dst = jsonStr(d.object, "PathInContainer") orelse host;
            const perm = jsonStr(d.object, "CgroupPermissions") orelse "rwm";
            try args.appendSlice(arena, &.{ "--device", try arena.print("{s}:{s}:{s}", .{ host, dst, perm }) });
        }
    };
    if (hc.get("ExtraHosts")) |ev| if (ev == .array) {
        for (ev.array.items) |e| {
            if (e == .string) try args.appendSlice(arena, &.{ "--add-host", e.string });
        }
    };
    if (hc.get("Mounts")) |mv| if (mv == .array) {
        try appendApiMounts(arena, args, mv.array.items);
    };
    if (jsonStr(hc, "NetworkMode")) |nm| {
        if (!eq(nm, "default") and !eq(nm, "bridge")) try args.appendSlice(arena, &.{ "--network", nm });
    }
    if (hc.get("Binds")) |bv| if (bv == .array) {
        for (bv.array.items) |b| if (b == .string) try args.appendSlice(arena, &.{ "-v", b.string });
    };
    if (hc.get("CapAdd")) |cv| if (cv == .array) {
        for (cv.array.items) |c| if (c == .string) try args.appendSlice(arena, &.{ "--cap-add", c.string });
    };
    if (hc.get("CapDrop")) |cv| if (cv == .array) {
        for (cv.array.items) |c| if (c == .string) try args.appendSlice(arena, &.{ "--cap-drop", c.string });
    };
    if (hc.get("Tmpfs")) |tv| if (tv == .object) {
        for (tv.object.keys(), tv.object.values()) |k, v| {
            const spec = if (v == .string and v.string.len > 0) try arena.print("{s}:{s}", .{ k, v.string }) else k;
            try args.appendSlice(arena, &.{ "--tmpfs", spec });
        }
    };
    if (jsonInt(hc, "Memory")) |m| if (m > 0) try args.appendSlice(arena, &.{ "--memory", try arena.print("{d}", .{m}) });
    if (jsonInt(hc, "NanoCpus")) |nc| if (nc > 0) {
        const cpus = @as(f64, @floatFromInt(nc)) / 1_000_000_000.0;
        try args.appendSlice(arena, &.{ "--cpus", try arena.print("{d:.4}", .{cpus}) });
    };
    if (jsonInt(hc, "CpuShares")) |cs| if (cs >= 2) try args.appendSlice(arena, &.{ "--cpu-shares", try arena.print("{d}", .{cs}) });
    if (jsonStr(hc, "CpusetCpus")) |cp| try args.appendSlice(arena, &.{ "--cpuset-cpus", cp });
    if (jsonInt(hc, "PidsLimit")) |pl| if (pl > 0) try args.appendSlice(arena, &.{ "--pids-limit", try arena.print("{d}", .{pl}) });
    if (hc.get("RestartPolicy")) |rp| if (rp == .object) {
        if (jsonStr(rp.object, "Name")) |rn| {
            if (!eq(rn, "no")) {
                const max_r = jsonInt(rp.object, "MaximumRetryCount") orelse 0;
                const val = if (eq(rn, "on-failure") and max_r > 0) try arena.print("on-failure:{d}", .{max_r}) else rn;
                try args.appendSlice(arena, &.{ "--restart", val });
            }
        }
    };
    var bound_ports = false;
    if (hc.get("PortBindings")) |pb| {
        if (pb == .object and pb.object.count() > 0) {
            bound_ports = true;
            for (pb.object.keys(), pb.object.values()) |cport, binds| {
                if (binds != .array) continue;
                for (binds.array.items) |b| {
                    if (b != .object) continue;
                    const hip = jsonStr(b.object, "HostIp") orelse "127.0.0.1";
                    const hport = jsonStr(b.object, "HostPort") orelse "";
                    const spec = try arena.print("{s}:{s}:{s}", .{ hip, hport, cport });
                    try args.appendSlice(arena, &.{ "-p", spec });
                }
            }
        }
    }
    if (!bound_ports and jsonBool(hc, "PublishAllPorts")) {
        if (exposed) |exp| {
            if (exp == .object) {
                for (exp.object.keys()) |cport| {
                    try args.appendSlice(arena, &.{ "-p", try arena.print("127.0.0.1::{s}", .{cport}) });
                }
            }
        }
    }
}

fn appendApiMounts(arena: mem.Allocator, args: *List, mounts: []const json.Value) !void {
    std.debug.assert(mounts.len <= 1024);
    for (mounts) |mv| {
        if (mv != .object) continue;
        const m = mv.object;
        const mtype = jsonStr(m, "Type") orelse "volume";
        const target = jsonStr(m, "Target") orelse continue;
        if (eq(mtype, "tmpfs")) {
            var opts: List = .empty;
            if (jsonBool(m, "ReadOnly")) try opts.append(arena, "ro");
            if (m.get("TmpfsOptions")) |tv| if (tv == .object) {
                if (jsonInt(tv.object, "SizeBytes")) |sz| {
                    if (sz > 0) try opts.append(arena, try arena.print("size={d}", .{sz}));
                }
                if (jsonInt(tv.object, "Mode")) |mode| {
                    if (mode >= 0 and mode <= 0o7777) {
                        try opts.append(arena, try arena.print("mode={o}", .{@as(u16, @intCast(mode))}));
                    }
                }
            };
            const spec = if (opts.items.len > 0)
                try arena.print("{s}:{s}", .{ target, try mem.join(arena, ",", opts.items) })
            else
                target;
            try args.appendSlice(arena, &.{ "--tmpfs", spec });
            continue;
        }
        var parts: List = .empty;
        try parts.append(arena, try arena.print("type={s}", .{mtype}));
        if (jsonStr(m, "Source")) |src| {
            if (src.len > 0) try parts.append(arena, try arena.print("src={s}", .{src}));
        }
        try parts.append(arena, try arena.print("dst={s}", .{target}));
        if (jsonBool(m, "ReadOnly")) try parts.append(arena, "ro");
        if (eq(mtype, "volume")) {
            if (m.get("VolumeOptions")) |vv| if (vv == .object and jsonBool(vv.object, "NoCopy")) {
                try parts.append(arena, "volume-nocopy");
            };
        }
        try args.appendSlice(arena, &.{ "--mount", try mem.join(arena, ",", parts.items) });
    }
}

pub fn containerLogs(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, id: Bytes) !void {
    const ins = try runCli(arena, srv.init.io, srv.exe, &.{ "--diagnostics=json", "inspect", id });
    if (ins.code != 0) return sendCliErr(arena, fd, ins.stderr);
    const iv = json.parseFromSliceLeaky(json.Value, arena, ins.stdout, .{}) catch return http.sendError(arena, fd, 500, "invalid inspect");
    const tty = iv == .object and jsonBool(iv.object, "tty");
    const want_out = (try req.param(arena, "stdout") == null) or try req.paramBool(arena, "stdout");
    const want_err = try req.paramBool(arena, "stderr");

    var args = List.empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "logs", "--json" });
    if (try req.param(arena, "tail")) |t| if (t.len > 0) try args.appendSlice(arena, &.{ "--tail", t });
    if (try req.param(arena, "since")) |s| if (!eq(s, "0")) try args.appendSlice(arena, &.{ "--since", s });
    if (try req.param(arena, "until")) |u| if (!eq(u, "0")) try args.appendSlice(arena, &.{ "--until", u });
    try args.append(arena, id);
    const res = try runCli(arena, srv.init.io, srv.exe, args.items);
    if (res.code != 0) return sendCliErr(arena, fd, res.stderr);

    var out = std.ArrayList(u8).empty;
    var lines = mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const entry = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch continue;
        if (entry != .object) continue;
        const st = jsonStr(entry.object, "stream") orelse "stdout";
        const is_err = eq(st, "stderr");
        if (is_err and !want_err) continue;
        if (!is_err and !want_out) continue;
        const text = entry.object.get("log") orelse continue;
        if (text != .string) continue;
        const enc = jsonStr(entry.object, "encoding") orelse "utf-8";
        const payload = if (eq(enc, "base64")) blk: {
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(text.string) catch continue;
            const buf = try arena.alloc(u8, n);
            dec.decode(buf, text.string) catch continue;
            break :blk buf;
        } else text.string;
        if (tty) {
            try out.appendSlice(arena, payload);
        } else {
            try out.appendSlice(arena, try http.frameLog(arena, if (is_err) 2 else 1, payload));
        }
    }
    const ctype: Bytes = if (tty) "application/vnd.docker.raw-stream" else "application/vnd.docker.multiplexed-stream";
    return http.send(arena, fd, 200, ctype, out.items, false);
}

pub fn createExec(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, cid: Bytes) !void {
    const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
    const parsed = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch return http.sendError(arena, fd, 400, "invalid JSON");
    if (parsed != .object) return http.sendError(arena, fd, 400, "expected JSON object");
    const ea = srv.exec_arena.allocator();
    const id = try files.nonce(srv.init);
    var cmd = List.empty;
    if (parsed.object.get("Cmd")) |cv| if (cv == .array) {
        for (cv.array.items) |it| if (it == .string) try cmd.append(ea, try ea.dupe(u8, it.string));
    };
    if (cmd.items.len == 0) return http.sendError(arena, fd, 400, "missing Cmd");
    var env = List.empty;
    if (parsed.object.get("Env")) |ev| if (ev == .array) {
        for (ev.array.items) |it| if (it == .string) try env.append(ea, try ea.dupe(u8, it.string));
    };
    const eid = try ea.dupe(u8, id);
    try srv.execs.put(ea, eid, .{
        .id = eid,
        .container_id = try ea.dupe(u8, cid),
        .cmd = cmd.items,
        .env = env.items,
        .user = if (jsonStr(parsed.object, "User")) |u| try ea.dupe(u8, u) else null,
        .cwd = if (jsonStr(parsed.object, "WorkingDir")) |w| try ea.dupe(u8, w) else null,
        .tty = jsonBool(parsed.object, "Tty"),
        .privileged = jsonBool(parsed.object, "Privileged"),
    });
    return http.sendJson(arena, fd, 201, .{ .Id = eid });
}

pub fn startExec(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, eid: Bytes) !void {
    const rec = srv.execs.getPtr(eid) orelse return http.sendError(arena, fd, 404, "exec not found");
    const body = try http.readBodyAlloc(arena, fd, req, http.max_json_body_bytes);
    const detach = if (body.len > 0) blk: {
        const parsed = json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch break :blk false;
        break :blk parsed == .object and jsonBool(parsed.object, "Detach");
    } else false;
    var args = List.empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "exec" });
    if (detach) try args.append(arena, "-d");
    if (rec.privileged) try args.append(arena, "--privileged");
    if (rec.user) |u| try args.appendSlice(arena, &.{ "-u", u });
    if (rec.cwd) |w| try args.appendSlice(arena, &.{ "-w", w });
    for (rec.env) |e| try args.appendSlice(arena, &.{ "-e", e });
    try args.append(arena, rec.container_id);
    try args.appendSlice(arena, rec.cmd);
    const res = try runCli(arena, srv.init.io, srv.exe, args.items);
    rec.exit_code = @as(i64, res.code);
    rec.running = false;
    if (detach) return http.send(arena, fd, 200, "application/json", "", false);
    if (rec.tty) {
        return http.send(arena, fd, 200, "application/vnd.docker.raw-stream", res.stdout, false);
    }
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, try http.frameLog(arena, 1, res.stdout));
    try out.appendSlice(arena, try http.frameLog(arena, 2, res.stderr));
    return http.send(arena, fd, 200, "application/vnd.docker.multiplexed-stream", out.items, false);
}

fn apiTempParent(init: std.process.Init, arena: mem.Allocator) !Bytes {
    const base_run = try files.base(init, .runtime);
    const parent = std.fs.path.dirname(base_run) orelse return arena.print("/tmp/zctr-api-{d}", .{linux.getuid()});
    return arena.print("{s}/zctr-api-work", .{parent});
}

pub fn buildImage(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request) !void {
    const io = srv.init.io;
    const temp_root = try apiTempParent(srv.init, arena);
    const parent = try files.private(io, .cwd(), temp_root);
    defer {
        parent.close(io);
        Dir.cwd().deleteDir(io, temp_root) catch {};
    }
    const nonce = try files.nonce(srv.init);
    const stage_name = try arena.print("build-{s}", .{nonce});
    const stage = try files.private(io, parent, stage_name);
    defer {
        stage.close(io);
        parent.deleteTree(io, stage_name) catch {};
    }
    const tar_file = try stage.createFile(io, "context.tar", .{ .read = true, .permissions = .fromMode(0o600) });
    defer tar_file.close(io);
    _ = http.streamBodyToFile(io, fd, req, tar_file, http.max_stream_body_bytes) catch {
        return http.sendError(arena, fd, 400, "invalid build context body");
    };
    const ctx_dir = try files.private(io, stage, "ctx");
    defer ctx_dir.close(io);
    const ctx_path = try ctx_dir.realPathFileAlloc(io, ".", arena);
    try extractArchive(io, tar_file, ctx_dir);
    var args = List.empty;
    try args.appendSlice(arena, &.{ "--diagnostics=json", "build", "-q" });
    if (try req.param(arena, "t")) |tag| try args.appendSlice(arena, &.{ "-t", tag });
    if (try req.param(arena, "dockerfile")) |df| try args.appendSlice(arena, &.{ "-f", try std.fs.path.resolve(arena, &.{ ctx_path, df }) });
    if (try req.param(arena, "target")) |tgt| try args.appendSlice(arena, &.{ "--target", tgt });
    if (try req.paramBool(arena, "nocache")) try args.append(arena, "--no-cache");
    if (try req.param(arena, "buildargs")) |raw_ba| {
        if (json.parseFromSliceLeaky(json.Value, arena, raw_ba, .{})) |bv| {
            if (bv == .object) for (bv.object.keys(), bv.object.values()) |k, v| {
                if (v == .string) try args.appendSlice(arena, &.{ "--build-arg", try arena.print("{s}={s}", .{ k, v.string }) });
            };
        } else |_| {}
    }
    try args.append(arena, ctx_path);
    const res = try runCli(arena, io, srv.exe, args.items);
    if (res.code != 0) {
        const msg = extractErr(arena, res.stderr);
        const body = try json.Stringify.valueAlloc(arena, .{ .@"error" = msg, .errorDetail = .{ .message = msg } }, .{});
        return http.send(arena, fd, 200, "application/json", try arena.print("{s}\n", .{body}), false);
    }
    const digest = mem.trim(u8, res.stdout, " \t\r\n");
    const line1 = try json.Stringify.valueAlloc(arena, .{ .stream = try arena.print("Successfully built {s}\n", .{digest}) }, .{});
    const line2 = try json.Stringify.valueAlloc(arena, .{ .aux = .{ .ID = digest } }, .{});
    return http.send(arena, fd, 200, "application/json", try arena.print("{s}\n{s}\n", .{ line1, line2 }), false);
}

pub fn archiveOp(srv: *Server, arena: mem.Allocator, fd: linux.fd_t, req: http.Request, cid: Bytes, upload: bool) !void {
    const io = srv.init.io;
    const cpath = try req.param(arena, "path") orelse return http.sendError(arena, fd, 400, "missing path");
    const temp_root = try apiTempParent(srv.init, arena);
    const parent = try files.private(io, .cwd(), temp_root);
    defer {
        parent.close(io);
        Dir.cwd().deleteDir(io, temp_root) catch {};
    }
    const stage_name = try arena.print("cp-{s}", .{try files.nonce(srv.init)});
    const stage = try files.private(io, parent, stage_name);
    defer {
        stage.close(io);
        parent.deleteTree(io, stage_name) catch {};
    }
    if (upload) {
        const tar_file = try stage.createFile(io, "in.tar", .{ .read = true, .permissions = .fromMode(0o600) });
        defer tar_file.close(io);
        _ = http.streamBodyToFile(io, fd, req, tar_file, http.max_stream_body_bytes) catch {
            return http.sendError(arena, fd, 400, "invalid archive body");
        };
        const dir = try files.private(io, stage, "tree");
        defer dir.close(io);
        try extractArchive(io, tar_file, dir);
        const tree_path = try dir.realPathFileAlloc(io, ".", arena);
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            const src = try std.fs.path.join(arena, &.{ tree_path, item.name });
            const res = try runCli(arena, io, srv.exe, &.{ "--diagnostics=json", "cp", src, try arena.print("{s}:{s}", .{ cid, cpath }) });
            if (res.code != 0) return sendCliErr(arena, fd, res.stderr);
        }
        return http.send(arena, fd, 200, "application/json", "", false);
    }
    const out_dir = try files.private(io, stage, "out");
    defer out_dir.close(io);
    const out_path = try out_dir.realPathFileAlloc(io, ".", arena);
    const res = try runCli(arena, io, srv.exe, &.{ "--diagnostics=json", "cp", try arena.print("{s}:{s}", .{ cid, cpath }), out_path });
    if (res.code != 0) return sendCliErr(arena, fd, res.stderr);
    const tar_file = try stage.createFile(io, "out.tar", .{ .read = true, .permissions = .fromMode(0o600) });
    defer tar_file.close(io);
    var writer = try @import("pack.zig").open(srv.init, .{}, tar_file);
    defer writer.close();
    try archiveDir(io, arena, &writer, out_dir, "", 0);
    try writer.finish();
    const len = try tar_file.length(io);
    if (len > http.max_json_body_bytes * 16) return http.sendError(arena, fd, 413, "archive too large");
    const data = try arena.alloc(u8, len);
    _ = try tar_file.readPositionalAll(io, data, 0);
    return http.send(arena, fd, 200, "application/x-tar", data, false);
}

pub fn versionResponse(arena: mem.Allocator, fd: linux.fd_t) !void {
    var uts: linux.utsname = undefined;
    _ = linux.uname(&uts);
    const release = mem.sliceTo(&uts.release, 0);
    const arch = if (@import("builtin").cpu.arch == .aarch64) "arm64" else "amd64";
    return http.sendJson(arena, fd, 200, .{
        .Version = version,
        .ApiVersion = http.api_version,
        .MinAPIVersion = http.min_api_version,
        .Os = "linux",
        .Arch = arch,
        .KernelVersion = release,
        .Components = &[_]struct { Name: Bytes, Version: Bytes }{
            .{ .Name = "zctr", .Version = version },
            .{ .Name = "libcrun", .Version = @import("crun.zig").version },
        },
    });
}

fn extractArchive(io: Io, tar_file: Io.File, dest: Dir) !void {
    if (linux.lseek(tar_file.handle, 0, linux.SEEK.SET) != 0) return error.ArchiveSeekFailed;
    var reader = try @import("archive.zig").open(tar_file, true, http.max_stream_body_bytes);
    defer reader.close();
    while (try reader.next()) |entry| {
        const clean = mem.trimStart(u8, mem.trimStart(u8, entry.name, "./"), "/");
        if (clean.len == 0 or eq(clean, ".")) continue;
        if (mem.findScalar(u8, clean, 0) != null) return error.UnsafeArchivePath;
        var parts = mem.splitScalar(u8, clean, '/');
        while (parts.next()) |seg| {
            if (eq(seg, "..")) return error.UnsafeArchivePath;
        }
        const parent_path = std.fs.path.dirname(clean);
        const name = std.fs.path.basename(clean);
        const parent = if (parent_path) |pp| try @import("layer.zig").openPath(io, dest, pp, true) else dest;
        defer if (parent_path != null) parent.close(io);
        switch (entry.kind) {
            .directory => {
                parent.createDir(io, name, .fromMode(if (entry.mode != 0) entry.mode & 0o777 else 0o755)) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
            },
            .file => {
                const f = try parent.createFile(io, name, .{ .truncate = true, .permissions = .fromMode(if (entry.mode != 0) entry.mode & 0o777 else 0o644) });
                defer f.close(io);
                try reader.copy(io, f, entry.size);
            },
            .sym_link => {
                if (entry.link_name.len == 0) return error.InvalidArchive;
                parent.deleteFile(io, name) catch {};
                try parent.symLink(io, entry.link_name, name, .{});
            },
            .hard_link => {
                const target = mem.trimStart(u8, mem.trimStart(u8, entry.link_name, "./"), "/");
                if (target.len == 0 or mem.startsWith(u8, entry.link_name, "/")) return error.UnsafeArchivePath;
                var tparts = mem.splitScalar(u8, target, '/');
                while (tparts.next()) |seg| {
                    if (eq(seg, "..")) return error.UnsafeArchivePath;
                }
                const tparent_path = std.fs.path.dirname(target);
                const tname = std.fs.path.basename(target);
                const tparent = if (tparent_path) |pp| try @import("layer.zig").openPath(io, dest, pp, false) else dest;
                defer if (tparent_path != null) tparent.close(io);
                parent.deleteFile(io, name) catch {};
                const from_z = try std.posix.toPosixPath(tname);
                const to_z = try std.posix.toPosixPath(name);
                if (linux.errno(linux.linkat(tparent.handle, &from_z, parent.handle, &to_z, 0)) != .SUCCESS) {
                    return error.HardLinkFailed;
                }
            },
        }
    }
}

fn archiveDir(io: Io, arena: mem.Allocator, writer: *@import("pack.zig"), dir: Dir, prefix: Bytes, depth: u16) anyerror!void {
    if (depth > 64) return error.ArchiveDepthLimit;
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        const rel = if (prefix.len == 0) try arena.dupe(u8, item.name) else try arena.print("{s}/{s}", .{ prefix, item.name });
        const st = try @import("tree.zig").stat(dir, item.name);
        try writer.add(dir, item.name, rel, st);
        if (st.mode & 0o170000 == 0o040000) {
            const sub = try dir.openDir(io, item.name, .{ .iterate = true, .follow_symlinks = false });
            defer sub.close(io);
            try archiveDir(io, arena, writer, sub, rel, depth + 1);
        }
    }
}
