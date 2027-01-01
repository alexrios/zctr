//! Internal rootless OCI Runtime CLI adapter backed by bundled libcrun.
//! Used to exercise zctr's embedded runtime against opencontainers/runtime-tools.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mem = std.mem;
const libcrun = @import("crun.zig");
const Options = @import("options.zig");
const files = @import("files.zig");
const eq = Options.eq;
const Bytes = []const u8;

fn validId(id: Bytes) bool {
    if (id.len == 0 or eq(id, ".") or eq(id, "..")) return false;
    return mem.indexOfScalar(u8, id, '/') == null and mem.indexOfScalar(u8, id, 0) == null;
}

fn defaultRoot(init: std.process.Init) !Bytes {
    const arena = init.arena.allocator();
    if (init.environ_map.get("XDG_RUNTIME_DIR")) |xdg| {
        if (xdg.len > 0 and std.fs.path.isAbsolute(xdg)) {
            return std.fs.path.join(arena, &.{ xdg, "zctr-oci" });
        }
    }
    return arena.print("/tmp/zctr-oci-{d}", .{linux.getuid()});
}

fn resolveAbs(io: Io, arena: mem.Allocator, path: Bytes) !Bytes {
    if (std.fs.path.isAbsolute(path)) return path;
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    return std.fs.path.join(arena, &.{ cwd, path });
}

fn ensureStateRoot(io: Io, path: Bytes) !void {
    try Io.Dir.cwd().createDirPath(io, path);
}

fn flagVal(args: []const Bytes, i: *usize, comptime long: Bytes, comptime short: ?Bytes) !?Bytes {
    if (try Options.value(args, i, long)) |v| return v;
    if (short) |s| return Options.value(args, i, s);
    return null;
}

pub fn run(init: std.process.Init, raw_args: []const Bytes) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var state_root: ?Bytes = null;
    var i: usize = 0;
    while (i < raw_args.len) : (i += 1) {
        if (try flagVal(raw_args, &i, "--root", null)) |v| {
            state_root = v;
        } else if (eq(raw_args[i], "--systemd-cgroup")) {
            // Ignored in rootless adapter; libcrun runs without systemd cgroup manager.
        } else break;
    }
    if (i >= raw_args.len) return error.Usage;
    const sub = raw_args[i];
    const args = raw_args[i + 1 ..];
    const root_path = try resolveAbs(io, arena, state_root orelse try defaultRoot(init));

    if (eq(sub, "create")) {
        var bundle: Bytes = ".";
        var pid_file: ?Bytes = null;
        var console_socket: ?Bytes = null;
        var id: ?Bytes = null;
        var j: usize = 0;
        while (j < args.len) : (j += 1) {
            if (try flagVal(args, &j, "--bundle", "-b")) |v| {
                bundle = v;
            } else if (try flagVal(args, &j, "--pid-file", null)) |v| {
                pid_file = v;
            } else if (try flagVal(args, &j, "--console-socket", null)) |v| {
                console_socket = v;
            } else if (std.mem.startsWith(u8, args[j], "-")) {
                return error.Usage;
            } else {
                if (id != null) return error.Usage;
                id = args[j];
            }
        }
        const cid = id orelse return error.Usage;
        if (!validId(cid)) return error.InvalidContainerId;
        try ensureStateRoot(io, root_path);
        const abs_bundle = try Io.Dir.cwd().realPathFileAlloc(io, bundle, arena);
        const abs_pid = if (pid_file) |pf| try resolveAbs(io, arena, pf) else null;
        const abs_sock = if (console_socket) |cs| try resolveAbs(io, arena, cs) else null;
        const abs_bundle_z = try arena.dupeSentinel(u8, abs_bundle, 0);
        if (linux.errno(linux.chdir(abs_bundle_z.ptr)) != .SUCCESS) return error.InvalidBundle;
        const listen_fds: c_int = if (init.environ_map.get("LISTEN_FDS")) |raw|
            std.fmt.parseInt(c_int, raw, 10) catch 0
        else
            0;
        try libcrun.ensureCloned();
        try libcrun.create(arena, .{
            .id = cid,
            .state_root = root_path,
            .bundle_path = abs_bundle,
            .pid_file = abs_pid,
            .console_socket = abs_sock,
            .listen_fds = @max(listen_fds, 0),
        });
        return 0;
    }
    if (eq(sub, "start")) {
        if (args.len != 1 or !validId(args[0])) return error.Usage;
        try libcrun.start(arena, root_path, args[0], false);
        return 0;
    }
    if (eq(sub, "state")) {
        if (args.len != 1 or !validId(args[0])) return error.Usage;
        const json = (try libcrun.stateJsonRoot(arena, root_path, args[0])) orelse return error.ContainerNotFound;
        return files.stdout(init, "{s}\n", .{json});
    }
    if (eq(sub, "kill")) {
        var signal: ?Bytes = null;
        var pos: std.ArrayList(Bytes) = .empty;
        var j: usize = 0;
        while (j < args.len) : (j += 1) {
            if (try flagVal(args, &j, "--signal", "-s")) |v| {
                signal = v;
            } else if (std.mem.startsWith(u8, args[j], "-")) {
                return error.Usage;
            } else {
                try pos.append(arena, args[j]);
            }
        }
        if (pos.items.len < 1 or pos.items.len > 2 or !validId(pos.items[0])) return error.Usage;
        if (pos.items.len == 2) {
            if (signal != null) return error.Usage;
            signal = pos.items[1];
        }
        try libcrun.kill(arena, root_path, pos.items[0], signal orelse "TERM");
        return 0;
    }
    if (eq(sub, "delete")) {
        var force = false;
        var id: ?Bytes = null;
        for (args) |a| {
            if (eq(a, "-f") or eq(a, "--force")) {
                force = true;
            } else if (std.mem.startsWith(u8, a, "-")) {
                return error.Usage;
            } else {
                if (id != null) return error.Usage;
                id = a;
            }
        }
        const cid = id orelse return error.Usage;
        if (!validId(cid)) return error.Usage;
        try libcrun.delete(arena, root_path, cid, force);
        return 0;
    }
    return error.UnknownCommand;
}
