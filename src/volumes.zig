//! Volume metadata, references and first-use initialization. Bind sources
//! never enter any deletion path.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const linux = std.os.linux;
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const oci = @import("oci.zig");
const image = @import("image.zig");
const files = @import("files.zig");
const users = @import("users.zig");
const layer = @import("layer.zig");
const Tree = @import("tree.zig");
const eq = Options.eq;
const Bytes = []const u8;

pub const Mount = struct {
    kind: enum { bind, volume },
    source: Bytes,
    destination: Bytes,
    read_only: bool = false,
    anonymous: bool = false,
    no_copy: bool = false,
    inode: u64 = 0,
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    file: bool = false,

    pub fn parse(init: std.process.Init, raw: Bytes, long: bool) !Mount {
        var m = Mount{ .kind = .volume, .source = "", .destination = "" };
        if (long) {
            var parts = mem.splitScalar(u8, raw, ',');
            var typed = false;
            while (parts.next()) |part| {
                if (eq(part, "ro") or eq(part, "readonly") or eq(part, "readonly=true")) {
                    m.read_only = true;
                } else if (eq(part, "rw") or eq(part, "readonly=false")) {
                    m.read_only = false;
                } else if (eq(part, "volume-nocopy")) {
                    m.no_copy = true;
                } else if (mem.cutScalar(u8, part, '=')) |pair| {
                    const key = pair[0];
                    if (eq(key, "type") and !typed) {
                        m.kind = std.meta.stringToEnum(@TypeOf(m.kind), pair[1]) orelse return error.InvalidMountType;
                        typed = true;
                    } else if ((eq(key, "src") or eq(key, "source")) and m.source.len == 0) {
                        m.source = pair[1];
                    } else if ((eq(key, "dst") or eq(key, "target") or eq(key, "destination")) and m.destination.len == 0) {
                        m.destination = pair[1];
                    } else return error.InvalidMountOption;
                } else return error.InvalidMountOption;
            }
        } else {
            var parts = mem.splitScalar(u8, raw, ':');
            const first = parts.next().?;
            if (parts.next()) |dest| {
                m.source = first;
                m.destination = dest;
                if (first.len != 0 and (first[0] == '/' or first[0] == '.')) m.kind = .bind;
                if (parts.next()) |options| {
                    var it = mem.splitScalar(u8, options, ',');
                    while (it.next()) |v| {
                        if (eq(v, "ro")) m.read_only = true else if (eq(v, "rw")) m.read_only = false else if (eq(v, "nocopy")) m.no_copy = true else return error.InvalidMountOption;
                    }
                }
                if (parts.next() != null) return error.InvalidMount;
            } else m.destination = first;
        }
        try checkDestination(m.destination);
        if (m.kind == .volume) {
            if (m.source.len == 0) {
                m.source = try files.nonce(init);
                m.anonymous = true;
            }
            if (!Runtime.validName(m.source)) return error.InvalidVolumeName;
        } else {
            if (m.source.len == 0 or m.no_copy) return error.InvalidBindSource;
            const absolute = try Dir.cwd().realPathFileAlloc(init.io, m.source, init.arena.allocator());
            if (eq(absolute, "/")) return error.HostRootForbidden;
            m.source = absolute;
            const st = try Tree.stat(.cwd(), m.source);
            m.file = st.mode & 0o170000 == 0o100000;
            if (!m.file and st.mode & 0o170000 != 0o040000) return error.InvalidBindSource;
            m.inode = st.ino;
            m.dev_major = st.dev_major;
            m.dev_minor = st.dev_minor;
        }
        return m;
    }
};

pub fn checkDestination(dest: Bytes) !void {
    try files.absolute(dest);
    for ([_]Bytes{ "/", "/dev", "/proc", "/sys", "/etc/resolv.conf", "/etc/hosts" }) |path| {
        if (eq(path, dest) or (path.len > 1 and beneath(dest, path))) return error.ReservedMountPath;
    }
}

fn beneath(path: Bytes, parent: Bytes) bool {
    return path.len > parent.len and path[parent.len] == '/' and mem.startsWith(u8, path, parent);
}

pub fn resolve(init: std.process.Init, spec: *Options.Spec, defaults: image.Defaults) !void {
    const arena = init.arena.allocator();
    var mounts: std.ArrayList(Mount) = .empty;
    try mounts.appendSlice(arena, spec.mounts);
    if (defaults.Volumes) |declared| {
        if (declared != .object) return error.InvalidImageVolumes;
        outer: for (declared.object.keys()) |path| {
            for (mounts.items) |m| if (eq(m.destination, path)) continue :outer;
            for (spec.tmpfs) |v| if (eq(tmpTarget(v), path)) continue :outer;
            try files.absolute(path);
            const m = try Mount.parse(init, try arena.print("type=volume,target={s}", .{path}), true);
            if (m.kind != .volume or !m.anonymous or !eq(m.destination, path)) return error.InvalidImageVolumes;
            try mounts.append(arena, m);
        }
    }
    if (mounts.items.len + spec.tmpfs.len > 128) return error.TooManyMounts;
    for (spec.tmpfs, 0..) |raw, i| {
        try checkDestination(tmpTarget(raw));
        for (spec.tmpfs[0..i]) |prev| try distinct(tmpTarget(raw), tmpTarget(prev));
    }
    for (mounts.items, 0..) |m, i| {
        for (mounts.items[0..i]) |previous| try distinct(m.destination, previous.destination);
        for (spec.tmpfs) |raw| try distinct(m.destination, tmpTarget(raw));
        if (m.kind == .bind) {
            var cache = try image.cachePath(init);
            cache = Dir.cwd().realPathFileAlloc(init.io, cache, arena) catch cache;
            for ([_]Bytes{ cache, try files.base(init, .data), try files.base(init, .runtime), try files.base(init, .config) }) |p| {
                const engine = Dir.cwd().realPathFileAlloc(init.io, p, arena) catch p;
                if (eq(m.source, engine) or beneath(m.source, engine) or beneath(engine, m.source)) return error.EngineStorageBindForbidden;
            }
        }
    }
    spec.mounts = mounts.items;
}

pub fn distinct(a: Bytes, b: Bytes) !void {
    if (eq(a, b) or beneath(a, b) or beneath(b, a)) return error.OverlappingMounts;
}

pub fn joinResolved(arena: mem.Allocator, parent: Bytes, name: Bytes) !Bytes {
    std.debug.assert(parent.len > 0);
    std.debug.assert(parent[0] == '/');
    std.debug.assert(name.len > 0);
    const out = if (eq(parent, "/"))
        try arena.print("/{s}", .{name})
    else
        try arena.print("{s}/{s}", .{ parent, name });
    try files.absolute(out);
    return out;
}

pub fn tmpTarget(raw: Bytes) Bytes {
    return if (mem.cutScalar(u8, raw, ':')) |p| p[0] else raw;
}

const Info = struct { name: Bytes, anonymous: bool, created_at_ms: i64, owner: ?Bytes = null };

fn open(init: std.process.Init) !Dir {
    const base = try files.private(init.io, .cwd(), try files.base(init, .data));
    defer base.close(init.io);
    return files.private(init.io, base, "volumes");
}

fn ensure(init: std.process.Init, volumes: Dir, name: Bytes, anonymous: bool, owner: ?Bytes) !void {
    if (!Runtime.validName(name)) return error.InvalidVolumeName;
    const io = init.io;
    volumes.createDir(io, name, .fromMode(0o700)) catch |err| {
        if (err != error.PathAlreadyExists or anonymous) return err;
        const existing = try volumes.openDir(io, name, .{ .follow_symlinks = false });
        defer existing.close(io);
        try files.checkPrivate(existing);
        const info = try files.read(init, existing, "volume.json", Info);
        if (!eq(info.name, name)) return error.InvalidVolume;
        if (owner) |token| if (!eq(info.owner orelse "", token)) return error.VolumeOwnedOutsideProject;
        return;
    };
    errdefer volumes.deleteTree(io, name) catch {};
    const dir = try volumes.openDir(io, name, .{ .follow_symlinks = false });
    defer dir.close(io);
    try files.write(init, dir, "volume.json", Info{ .name = name, .anonymous = anonymous, .created_at_ms = files.now(io), .owner = owner });
}

pub fn reserve(init: std.process.Init, mounts: []const Mount, owner: ?Bytes) !void {
    if (mounts.len == 0) return;
    const volumes = try open(init);
    defer volumes.close(init.io);
    for (mounts) |m| {
        if (m.kind == .volume) try ensure(init, volumes, m.source, m.anonymous, owner);
    }
}

fn initialized(init: std.process.Init, target: Dir, m: Mount, spec: Options.Spec, user: users.User, existed: bool) !Bytes {
    const io = init.io;
    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ try files.base(init, .data), "volumes", m.source });
    const dir = try Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    const lock = try dir.openFile(io, "volume.json", .{ .lock = .exclusive, .follow_symlinks = false });
    defer lock.close(io);
    const info = try files.read(init, dir, "volume.json", Info);
    if (!eq(info.name, m.source)) return error.InvalidVolume;
    if (spec.userns != .single) try files.atomic(io, dir, "mapped", "");
    dir.access(io, "data", .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        try dir.deleteTree(io, "initializing");
        try dir.createDir(io, "initializing", .fromMode(0o700));
        errdefer dir.deleteTree(io, "initializing") catch {};
        const dest = try dir.openDir(io, "initializing", .{ .iterate = true, .follow_symlinks = false });
        defer dest.close(io);
        if (!m.no_copy and existed) {
            var copy = Tree{ .io = io, .preserve = true };
            try copy.directory(target, dest, 0);
        }
        const st = try Tree.stat(target, ".");
        const uid = if (existed) st.uid else users.outer(user.uid, spec.keep_uid);
        const gid = if (existed) st.gid else users.outer(user.gid, spec.keep_gid);
        try dest.setOwner(io, uid, gid);
        try dest.setPermissions(io, .fromMode(st.mode & 0o1777));
        try dir.renamePreserve("initializing", dir, "data", io);
    };
    const data = try dir.openDir(io, "data", .{ .follow_symlinks = false });
    defer data.close(io);
    return data.realPathFileAlloc(io, ".", arena);
}

pub fn append(
    init: std.process.Init,
    root: Dir,
    spec: Options.Spec,
    user: users.User,
    mounts: *std.ArrayList(oci.Mount),
    user_mount_start: usize,
) !void {
    std.debug.assert(user_mount_start <= mounts.items.len);
    const io = init.io;
    const arena = init.arena.allocator();
    for (spec.mounts, 0..) |m, i| {
        try files.absolute(m.destination);
        if (m.kind == .volume and !Runtime.validName(m.source)) return error.InvalidVolumeName;
        const path = m.destination[1..];
        const resolved_parent = try layer.resolveDir(
            io,
            arena,
            root,
            std.fs.path.dirname(path) orelse "",
            spec.rootfs == null,
        );
        defer resolved_parent.dir.close(io);
        const name = std.fs.path.basename(path);
        const resolved_dest = try joinResolved(arena, resolved_parent.path, name);
        try checkDestination(resolved_dest);
        for (mounts.items[0..user_mount_start]) |other| {
            if (eq(other.destination, resolved_dest)) return error.OverlappingMounts;
        }
        for (mounts.items[user_mount_start..]) |other| {
            try distinct(resolved_dest, other.destination);
        }
        const current = Tree.stat(resolved_parent.dir, name) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (current) |st| {
            if (st.mode & 0o170000 != @as(u16, if (m.file) 0o100000 else 0o040000)) {
                return error.UnsafeMountDestination;
            }
        } else if (spec.rootfs != null) {
            return error.MissingMountDestination;
        } else if (m.file) {
            const file = try resolved_parent.dir.createFile(io, name, .{ .exclusive = true });
            file.close(io);
        } else {
            try resolved_parent.dir.createDir(io, name, .fromMode(0o755));
        }
        const source = if (m.kind == .volume) blk: {
            const target = try resolved_parent.dir.openDir(io, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
            defer target.close(io);
            break :blk try initialized(init, target, m, spec, user, current != null);
        } else blk: {
            const st = try Tree.stat(.cwd(), m.source);
            if (st.ino != m.inode or st.dev_minor != m.dev_minor or st.dev_major != m.dev_major) return error.BindSourceChanged;
            break :blk m.source;
        };
        const mountpoint = try arena.printSentinel("source-{d}", .{i}, 0);
        if (m.file) {
            const file = try Dir.cwd().createFile(io, mountpoint, .{ .truncate = false, .permissions = .fromMode(0o600) });
            file.close(io);
        } else try Dir.cwd().createDirPath(io, mountpoint);
        const before = try Tree.stat(.cwd(), source);
        const z = try std.posix.toPosixPath(source);
        if (linux.errno(linux.mount(&z, mountpoint, null, linux.MS.BIND, 0)) != .SUCCESS) return error.BindMountFailed;
        if (!Tree.same(before, try Tree.stat(.cwd(), mountpoint))) return error.BindSourceChanged;
        try mounts.append(arena, .{
            .destination = resolved_dest,
            .type = "bind",
            .source = try Dir.cwd().realPathFileAlloc(io, mountpoint, arena),
            .options = if (m.read_only) &.{ "bind", "ro", "nodev", "nosuid", "rprivate" } else &.{ "bind", "rw", "nodev", "nosuid", "rprivate" },
        });
    }
}

fn references(runtime: *Runtime) !std.StringHashMap(usize) {
    var counts = std.StringHashMap(usize).init(runtime.arena);
    var it = runtime.data.iterate();
    while (try it.next(runtime.init.io)) |entry| {
        if (entry.kind != .directory or !Runtime.validId(entry.name)) continue;
        const def = runtime.definition(entry.name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        for (def.spec.mounts) |m| {
            if (m.kind == .volume) try counts.put(m.source, (counts.get(m.source) orelse 0) + 1);
        }
    }
    return counts;
}

fn remove(init: std.process.Init, volumes: Dir, name: Bytes) !void {
    if (!Runtime.validName(name)) return error.InvalidVolumeName;
    const dir = try volumes.openDir(init.io, name, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    try files.checkPrivate(dir);
    const info = try files.read(init, dir, "volume.json", Info);
    if (!eq(info.name, name)) return error.InvalidVolume;
    const stage = try init.arena.allocator().print(".remove-{s}", .{try files.nonce(init)});
    try volumes.renamePreserve(name, volumes, stage, init.io);
    errdefer volumes.renamePreserve(stage, volumes, name, init.io) catch {};
    var child = try std.process.spawn(init.io, .{ .argv = &.{ "/proc/self/exe", "__clean-volume", stage }, .stdin = .ignore, .stdout = .ignore });
    if (!(try child.wait(init.io)).success()) return error.VolumeCleanupFailed;
}

pub fn clean(init: std.process.Init, stage: Bytes) !u8 {
    if (!Runtime.validId(mem.cutPrefix(u8, stage, ".remove-") orelse return error.InvalidVolumeName)) return error.InvalidVolumeName;
    const volumes = try open(init);
    defer volumes.close(init.io);
    const dir = try volumes.openDir(init.io, stage, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    try files.checkPrivate(dir);
    const mapped = if (dir.access(init.io, "mapped", .{})) |_| true else |_| false;
    try users.enter(init, .{ .userns = if (mapped) .private else .single });
    try volumes.deleteTree(init.io, stage);
    return 0;
}

pub fn release(runtime: *Runtime, mounts: []const Mount) !void {
    for (mounts) |m| {
        if (m.kind != .volume or !m.anonymous) continue;
        const counts = try references(runtime);
        if (counts.contains(m.source)) continue;
        const volumes = try open(runtime.init);
        defer volumes.close(runtime.init.io);
        try remove(runtime.init, volumes, m.source);
    }
}

const Listing = @import("listing.zig");
const VolumeRow = struct {
    name: Bytes,
    references: usize,

    fn less(view: Listing, a: VolumeRow, b: VolumeRow) bool {
        const names = mem.order(u8, a.name, b.name);
        return view.before(if (view.sort == .references) std.math.order(a.references, b.references) else names, names);
    }
};

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 1 or (args.len > 2 and !eq(args[0], "ls"))) return error.Usage;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const io = init.io;
    const arena = runtime.arena;
    const volumes = try open(init);
    defer volumes.close(io);
    var out = Io.Writer.Allocating.init(arena);
    {
        const lock = try runtime.guard();
        defer lock.close(io);
        const cmd = args[0];
        const arg = if (args.len == 2) args[1] else "";
        if (eq(cmd, "create")) {
            const name = if (args.len == 1) try files.nonce(init) else arg;
            try ensure(init, volumes, name, args.len == 1, null);
            try out.writer.print("{s}\n", .{name});
        } else {
            const counts = try references(&runtime);
            if (eq(cmd, "ls") or eq(cmd, "prune")) {
                const prune = eq(cmd, "prune");
                if (prune and args.len != 1) return error.Usage;
                const view = try Listing.parse(arena, args[1..], .volumes);
                var rows: std.ArrayList(VolumeRow) = .empty;
                var it = volumes.iterate();
                while (try it.next(io)) |item| {
                    if (item.kind != .directory or !Runtime.validName(item.name) or !view.matches(.name, item.name)) continue;
                    const refs = counts.get(item.name) orelse 0;
                    if (!view.matches(.dangling, if (refs == 0) "true" else "false")) continue;
                    try rows.append(arena, .{ .name = try arena.dupe(u8, item.name), .references = refs });
                }
                mem.sortUnstable(VolumeRow, rows.items, view, VolumeRow.less);
                if (view.format == .json) {
                    try out.writer.print("{s}\n", .{try std.json.Stringify.valueAlloc(arena, rows.items, .{})});
                } else {
                    if (!prune and view.format == .table) try out.writer.writeAll("NAME\tREFERENCES\n");
                    for (rows.items) |row| {
                        if (prune) {
                            if (row.references != 0) continue;
                            try remove(init, volumes, row.name);
                        }
                        if (prune or view.format == .quiet) try out.writer.print("{s}\n", .{row.name}) else try out.writer.print("{s}\t{d}\n", .{ row.name, row.references });
                    }
                }
            } else if (eq(cmd, "rm") or eq(cmd, "inspect")) {
                if (!Runtime.validName(arg)) return error.InvalidVolumeName;
                const dir = volumes.openDir(io, arg, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => return error.VolumeNotFound,
                    else => return err,
                };
                defer dir.close(io);
                const info = try files.read(init, dir, "volume.json", Info);
                const refs = counts.get(arg) orelse 0;
                if (eq(cmd, "rm")) {
                    if (refs != 0) return error.VolumeInUse;
                    try remove(init, volumes, arg);
                    try out.writer.print("{s}\n", .{arg});
                } else {
                    const root = try dir.realPathFileAlloc(io, ".", arena);
                    const view = .{ .name = info.name, .created_at_ms = info.created_at_ms, .anonymous = info.anonymous, .references = refs, .mountpoint = if (dir.access(io, "data", .{})) |_| try arena.print("{s}/data", .{root}) else |err| if (err == error.FileNotFound) null else return err };
                    try out.writer.print("{s}\n", .{try std.json.Stringify.valueAlloc(arena, view, .{})});
                }
            } else return error.Usage;
        }
    }
    try Io.File.stdout().writeStreamingAll(io, out.written());
    return 0;
}

// The caller holds the same guard used for container definitions.
pub fn projectCreate(init: std.process.Init, name: Bytes, owner: Bytes) !void {
    const dir = try open(init);
    defer dir.close(init.io);
    try ensure(init, dir, name, false, owner);
}

pub fn projectRemove(runtime: *Runtime, owner: Bytes) !void {
    const init = runtime.init;
    const dir = try open(init);
    defer dir.close(init.io);
    const counts = try references(runtime);
    var it = dir.iterate();
    var names: std.ArrayList(Bytes) = .empty;
    while (try it.next(init.io)) |item| {
        if (item.kind != .directory or !Runtime.validName(item.name) or counts.contains(item.name)) continue;
        const sub = try dir.openDir(init.io, item.name, .{ .follow_symlinks = false });
        defer sub.close(init.io);
        const info = try files.read(init, sub, "volume.json", Info);
        if (eq(info.owner orelse "", owner)) try names.append(runtime.arena, try runtime.arena.dupe(u8, item.name));
    }
    for (names.items) |name| try remove(init, dir, name);
}
