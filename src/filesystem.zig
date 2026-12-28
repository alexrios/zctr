//! Rootless filesystem access. A per-operation process owns private mounts.
//! Only the lock, verified lower directories and explicit file handles cross exec.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Tree = @import("tree.zig");
const layer = @import("layer.zig");
const files = @import("files.zig");
const image = @import("image.zig");
const overlay = @import("overlay.zig");
const unpacked = @import("unpacked.zig");
const Pack = @import("pack.zig");
const Changes = @import("changes.zig");
const Reference = @import("registry.zig").Reference;
const Action = enum { extract, insert, diff, commit, mount, @"export" };
const Request = struct {
    action: Action,
    target: Bytes,
    host: Bytes = "",
    inside: Bytes = "",
    preserve: bool = false,
    json: bool = false,
    timeout: u32 = 900,
    output: Bytes = "-",
    tag: ?Bytes = null,
    format: image.Schema = .oci,
    squash: bool = false,
    rm_after: bool = false,
    author: ?Bytes = null,
};

fn split(raw: Bytes) ?[2]Bytes {
    const pair = mem.cutScalar(u8, raw, ':') orelse return null;
    if (!Runtime.validName(pair[0])) return null;
    return pair;
}

fn parse(init: std.process.Init, cmd: Bytes, args: []const Bytes) !Request {
    var pos: usize = 0;
    var req = Request{ .action = .diff, .target = "" };
    if (eq(cmd, "cp")) {
        if (args.len == 3 and (eq(args[0], "-a") or eq(args[0], "--archive"))) {
            req.preserve = true;
            pos = 1;
        }
        if (args.len != pos + 2) return error.Usage;
        const src = split(args[pos]);
        const dst = split(args[pos + 1]);
        if ((src == null) == (dst == null)) return error.ExpectedOneContainerPath;
        const pair = src orelse dst.?;
        req.target = pair[0];
        req.action = if (src != null) .extract else .insert;
        if (pair[1].len == 0) return error.InvalidContainerPath;
        const arena = init.arena.allocator();
        req.inside = if (pair[1][0] == '/') pair[1] else try arena.print("/{s}", .{pair[1]});
        const host = args[pos + @as(usize, @intFromBool(src != null))];
        if (host.len == 0 or eq(host, "-")) return error.InvalidHostPath;
        const cwd = try std.process.currentPathAlloc(init.io, arena);
        req.host = try std.fs.path.resolve(arena, &.{ cwd, host });
        if (eq(req.host, "/")) return error.HostRootForbidden;
        return req;
    }
    req.action = std.meta.stringToEnum(Action, cmd) orelse return error.Usage;
    if (args.len > 0) switch (req.action) {
        .diff => if (eq(args[0], "--json")) {
            req.json = true;
            pos = 1;
        },
        .mount => if (try Options.value(args, &pos, "--timeout")) |v| {
            req.timeout = std.fmt.parseInt(u32, v, 10) catch return error.InvalidMountLifetime;
            if (req.timeout == 0 or req.timeout > 86400) return error.InvalidMountLifetime;
            pos += 1;
        },
        .@"export" => if (try Options.value(args, &pos, "--output") orelse try Options.value(args, &pos, "-o")) |v| {
            req.output = v;
            pos += 1;
        },
        .commit => while (pos < args.len and mem.startsWith(u8, args[pos], "-")) : (pos += 1) {
            if (eq(args[pos], "--squash")) {
                req.squash = true;
            } else if (eq(args[pos], "--rm")) {
                req.rm_after = true;
            } else if (try Options.value(args, &pos, "--format") orelse try Options.value(args, &pos, "-f")) |v| {
                req.format = std.meta.stringToEnum(image.Schema, v) orelse return error.InvalidImageFormat;
            } else if (try Options.value(args, &pos, "--author")) |v| {
                req.author = v;
            } else return error.Usage;
        },
        else => {},
    };
    if (args.len <= pos) return error.Usage;
    req.target = args[pos];
    if (req.action == .commit and args.len == pos + 2) req.tag = args[pos + 1] else if (args.len != pos + 1) return error.Usage;
    return req;
}

fn runningRoot(init: std.process.Init, entry: Runtime.Entry, path: Bytes) !Dir {
    const pid = entry.pid orelse return error.ContainerStarting;
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const current = try Runtime.state(init.io, init.arena.allocator(), path) orelse return error.ContainerNotRunning;
    if (current.pid != pid) return error.ContainerIdentityMismatch;
    const proc = try init.arena.allocator().print("/proc/{d}/root", .{pid});
    const root = Dir.cwd().openDir(init.io, proc, .{ .iterate = true }) catch return error.StopContainerForFilesystemAccess;
    errdefer root.close(init.io);
    if (try Runtime.exited(fd, 0)) return error.ContainerNotRunning;
    return root;
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    var runtime = try Runtime.open(init);
    defer runtime.close();
    if (eq(cmd, "unmount") or eq(cmd, "umount")) {
        if (args.len != 1) return error.Usage;
        return unmount(&runtime, args[0]);
    }
    const req = try parse(init, cmd, args);
    const io = init.io;
    const arena = runtime.arena;
    const guard = try runtime.guard();
    var held = true;
    defer if (held) guard.close(io);
    const entry = try runtime.lookupLocked(req.target);
    const def = try runtime.definition(entry.id);
    if (def.spec.rootfs != null) return error.ImageFilesystemRequired;
    if (entry.active and req.action != .extract and req.action != .insert) return error.StopContainerForFilesystemAccess;
    if (req.action == .insert and def.spec.read_only) return error.ReadOnlyContainer;
    const lock = try runtime.filesystem(entry.id);
    var lock_open = true;
    defer if (lock_open) lock.close(io);
    const dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const path = try std.fs.path.join(arena, &.{ runtime.path, entry.id });
    const running = if (entry.active) try runningRoot(init, entry, path) else null;
    defer if (running) |root| root.close(io);
    const overrides = if (req.action == .commit) try @import("workbuild.zig").loadOverrides(&runtime, entry.id) else @import("workbuild.zig").Overrides{};
    guard.close(io);
    held = false;

    var store = try image.Store.open(init, "local", .never);
    defer store.close();
    store.target = null;
    const img = try store.inspect(def.spec.digest.?);
    var layers: ?unpacked.Layers = null;
    defer if (layers) |l| l.close(io);
    if (running == null) {
        for (img.layers) |desc| try store.ensureLayer(desc);
        layers = try unpacked.prepare(&store, img, path, try runtime.storage(entry.id));
    }
    const parent = if (req.action == .@"export" and !eq(req.output, "-")) try files.outputParent(init, req.output, false) else null;
    defer if (parent) |dir_out| dir_out.close(io);
    var dest = if (parent) |dir_out| try dir_out.createFileAtomic(io, std.fs.path.basename(req.output), .{ .replace = true, .permissions = .fromMode(0o600) }) else null;
    defer if (dest) |*file| file.deinit(io);
    const tar = if (req.action == .commit) try store.temporary() else null;
    defer if (tar) |file| file.close(io);
    const output = if (dest) |d| d.file else Io.File.stdout();
    if (req.action == .@"export" and try output.isTty(io)) return error.RefuseBinaryTerminal;
    const nonce = try files.nonce(init);
    const detached = req.action == .mount;
    const log = if (detached) try dir.createFile(io, "mount.log", .{ .permissions = .fromMode(0o600) }) else null;
    defer if (log) |file| file.close(io);
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{ "/proc/self/exe", "__fs", try std.json.Stringify.valueAlloc(arena, req, .{}), nonce, try arena.print("{d}", .{if (running) |d| d.handle else @as(linux.fd_t, -1)}) });
    if (layers) |l| {
        if (l.file_whiteouts) try argv.append(arena, "--whiteouts");
        for (l.dirs) |d| try argv.append(arena, try arena.print("{d}", .{d.handle}));
    }
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = dir },
        .inherit_files = &.{lock},
        .inherit_dirs = if (running) |root| &.{root} else layers.?.dirs,
        .stdin = .ignore,
        .stdout = if (tar) |t| .{ .file = t } else if (detached) .ignore else if (req.action == .@"export") .{ .file = output } else .inherit,
        .stderr = if (log) |l| .{ .file = l } else .inherit,
    });
    errdefer if (child.id != null) child.kill(io);
    if (detached) return mounted(init, dir, path, nonce, child.id.?);
    const result = files.code(try child.wait(io));
    if (result != 0) return result;
    if (dest) |*file| try file.replace(io);
    if (tar) |file| {
        const out_digest = try commit(&store, img, entry.id, file, req, overrides);
        if (req.rm_after) {
            lock.close(io);
            lock_open = false;
            try runtime.removeCommitted(entry.id, entry.info);
        }
        return files.stdout(init, "{s}\n", .{out_digest});
    }
    return 0;
}

fn commit(store: *image.Store, img: image.Image, id: Bytes, tar: Io.File, req: Request, overrides_in: @import("workbuild.zig").Overrides) !Bytes {
    const arena = store.arena;
    const ref = try Reference.parse(arena, req.tag orelse try arena.print("local/snapshot:{s}", .{id[0..12]}));
    const desc = try store.putFile("application/vnd.oci.image.layer.v1.tar", tar, image.max_compressed);
    const layers = if (req.squash) try arena.dupe(image.Descriptor, &.{desc}) else try std.mem.concat(arena, image.Descriptor, &.{ img.layers, &.{desc} });
    var cfg = img.config;
    cfg.rootfs.diff_ids = if (req.squash) try arena.dupe(Bytes, &.{desc.digest}) else try mem.concat(arena, Bytes, &.{ img.diff_ids, &.{desc.digest} });
    var ov = overrides_in;
    if (req.author) |a| ov.author = a;
    try @import("workbuild.zig").applyOverrides(arena, &cfg, ov);
    const hist = image.History{ .created_by = ov.created_by orelse "zctr commit", .author = ov.author };
    cfg.history = if (req.squash) try arena.dupe(image.History, &.{hist}) else try mem.concat(arena, image.History, &.{ cfg.history orelse &.{}, &.{hist} });
    cfg.created = null;
    const result = try store.assembleFormat(cfg, layers, req.format);
    try unpacked.verify(store, result);
    try store.tag(ref, result.digest);
    return result.digest;
}

fn mounted(init: std.process.Init, dir: Dir, path: Bytes, nonce: Bytes, pid: linux.pid_t) !u8 {
    const io = init.io;
    const handle = linux.pidfd_open(pid, 0);
    if (linux.errno(handle) != .SUCCESS) return error.PidfdUnavailable;
    const fd: linux.fd_t = @intCast(handle);
    defer _ = linux.close(fd);
    const started = Io.Clock.awake.now(io);
    var buf: [1024]u8 = undefined;
    while (started.durationTo(Io.Clock.awake.now(io)).toSeconds() < 60) {
        if (try Runtime.exited(fd, 5)) {
            const msg = dir.readFile(io, "mount.log", &buf) catch "";
            try Io.File.stderr().writeStreamingAll(io, msg);
            return error.MountFailed;
        }
        if (eq(dir.readFile(io, "mount.ready", &buf) catch "", nonce)) {
            const link = try init.arena.allocator().print("/proc/{d}/root{s}/" ++ overlay.merged, .{ pid, path });
            const root = Dir.cwd().openDir(io, link, .{}) catch return error.MountNotAccessible;
            root.close(io);
            return files.stdout(init, "{s}\n", .{link});
        }
    }
    return error.MountTimeout;
}

fn unmount(runtime: *Runtime, target: Bytes) !u8 {
    const io = runtime.init.io;
    const entry = try runtime.lookup(target);
    const dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const nonce = dir.readFileAlloc(io, "mount.ready", runtime.arena, .limited(33)) catch |err| switch (err) {
        error.FileNotFound => return error.NotMounted,
        else => return err,
    };
    if (!Runtime.validId(nonce)) return error.InvalidMount;
    try files.atomic(io, dir, "mount.stop", nonce);
    for (0..500) |_| {
        if (runtime.filesystem(entry.id)) |lock| {
            defer lock.close(io);
            dir.deleteFile(io, "mount.ready") catch {};
            dir.deleteFile(io, "mount.stop") catch {};
            return files.stdout(runtime.init, "{s}\n", .{entry.id});
        } else |err| if (err != error.FilesystemBusy) return err;
        try Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.UnmountTimeout;
}

fn serve(init: std.process.Init, nonce: Bytes, timeout: u32) !u8 {
    const io = init.io;
    if (linux.errno(linux.setsid()) != .SUCCESS) return error.SessionSetupFailed;
    const dir = Dir.cwd();
    try files.atomic(io, dir, "mount.ready", nonce);
    defer dir.deleteFile(io, "mount.ready") catch {};
    defer dir.deleteFile(io, "mount.stop") catch {};
    const start = Io.Clock.awake.now(io);
    while (start.durationTo(Io.Clock.awake.now(io)).toSeconds() < timeout) {
        var buf: [64]u8 = undefined;
        if (eq(dir.readFile(io, "mount.stop", &buf) catch "", nonce)) break;
        try Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return 0;
}

fn copy(init: std.process.Init, root: Dir, host: Dir, req: Request) !u8 {
    const io = init.io;
    const incoming = req.action == .insert;
    const inside = mem.trimEnd(u8, req.inside, "/");
    const rel = if (inside.len == 0) "" else inside[1..];
    const at_root = rel.len == 0;
    if (!at_root) try files.absolute(inside);
    const mnt = (try Tree.stat(root, ".")).mnt_id;
    const parent = try layer.openPath(io, root, std.fs.path.dirname(rel) orelse "", false);
    defer parent.close(io);
    if ((try Tree.stat(parent, ".")).mnt_id != mnt) return error.MountedPath;
    const src = if (incoming) host else parent;
    const dest = if (incoming) parent else host;
    const from = std.fs.path.basename(if (incoming) req.host else rel);
    const to = std.fs.path.basename(if (incoming) rel else req.host);
    var copier = Tree{ .io = io, .preserve = req.preserve, .safe_links = true, .source_mount = if (incoming) null else mnt, .dest_mount = if (incoming) mnt else null };
    if (!incoming and at_root) {
        dest.createDir(io, to, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        const target = try dest.openDir(io, to, .{ .iterate = true, .follow_symlinks = false });
        defer target.close(io);
        try copier.directory(root, target, 0);
        return 0;
    }
    if (incoming and at_root) {
        try copier.copy(src, from, root, from, 0);
        return 0;
    }
    const existing = Tree.stat(dest, to) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |st| {
        if (incoming and st.mnt_id != mnt) return error.MountedPath;
        if (st.mode & 0o170000 == 0o040000) {
            const target = try dest.openDir(io, to, .{ .iterate = true, .follow_symlinks = false });
            defer target.close(io);
            try copier.copy(src, from, target, from, 0);
            return 0;
        }
        if (st.mode & 0o170000 != 0o100000) return error.UnsafeCopyDestination;
    }
    try copier.copy(src, from, dest, to, 0);
    return 0;
}

pub fn internal(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 3 or !Runtime.validId(args[1])) return error.InvalidBundle;
    const arena = init.arena.allocator();
    const io = init.io;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(io, arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const def = try runtime.definition(id);
    const req = try std.json.parseFromSliceLeaky(Request, arena, args[0], .{});
    const fd = try std.fmt.parseInt(linux.fd_t, args[2], 10);
    const host = if (req.action == .extract or req.action == .insert) blk: {
        if (!std.fs.path.isAbsolute(req.host) or eq(req.host, "/")) return error.InvalidHostPath;
        if (req.action == .extract) break :blk try files.outputParent(init, req.host, true);
        break :blk try Dir.cwd().openDir(io, std.fs.path.dirname(req.host) orelse return error.InvalidHostPath, .{ .iterate = true });
    } else null;
    defer if (host) |dir| dir.close(io);
    const storage = try runtime.storage(id);
    try @import("users.zig").enter(init, def.spec);
    const root = if (fd >= 3) Dir{ .handle = fd } else blk: {
        try overlay.enter(io, arena, args[3..], storage, def.spec);
        break :blk try Dir.cwd().openDir(io, overlay.merged, .{ .iterate = true, .follow_symlinks = false });
    };
    defer root.close(io);
    if (host) |dir| return copy(init, root, dir, req);
    if (req.action == .mount) {
        if (def.spec.read_only and linux.errno(linux.mount(null, overlay.merged, null, linux.MS.REMOUNT | linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV, 0)) != .SUCCESS)
            return error.ReadOnlyRemountFailed;
        return serve(init, args[1], req.timeout);
    }
    const flatten = req.action == .@"export" or (req.action == .commit and req.squash);
    const upper = if (!flatten) try Dir.cwd().openDir(io, "scratch/fs/upper", .{ .iterate = true, .follow_symlinks = false }) else null;
    defer if (upper) |u| u.close(io);
    const count = args.len - 3 - @as(usize, @intFromBool(args.len > 3 and eq(args[3], "--whiteouts")));
    var writer = if (req.action != .diff) try Pack.open(init, def.spec, Io.File.stdout()) else null;
    defer if (writer) |*w| w.close();
    var changes = Changes{ .init = init, .writer = if (writer) |*w| w else null, .flatten = flatten, .layers = count, .json = req.json };
    try changes.walk(upper orelse root, "", 0);
    if (writer) |*w| try w.finish();
    return 0;
}
