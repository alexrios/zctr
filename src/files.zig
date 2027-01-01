//! Engine-owned XDG directories and private atomic records.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;

pub fn base(init: std.process.Init, kind: enum { config, data, runtime }) !Bytes {
    const arena = init.arena.allocator();
    const xdg = init.environ_map.get(switch (kind) {
        .config => "XDG_CONFIG_HOME",
        .data => "XDG_DATA_HOME",
        .runtime => "XDG_RUNTIME_DIR",
    }) orelse "";
    if (std.fs.path.isAbsolute(xdg)) return std.fs.path.join(arena, &.{ xdg, "zctr" });
    if (kind == .runtime) return arena.print("/tmp/zctr-runtime-{d}", .{linux.getuid()});
    const home = init.environ_map.get("HOME") orelse return error.MissingHome;
    if (!std.fs.path.isAbsolute(home)) return error.MissingHome;
    return std.fs.path.join(arena, &.{ home, if (kind == .config) ".config" else ".local/share", "zctr" });
}

pub fn checkPrivate(dir: Dir) !void {
    var stat: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.UID or !stat.mask.MODE or
        stat.uid != linux.getuid() or stat.mode & 0o077 != 0) return error.UnsafeRuntimeDirectory;
}

pub fn private(io: Io, parent: Dir, path: Bytes) !Dir {
    const dir = try parent.createDirPathOpen(io, path, .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true, .follow_symlinks = false },
    });
    errdefer dir.close(io);
    try checkPrivate(dir);
    return dir;
}

pub fn atomicMode(io: Io, dir: Dir, path: Bytes, data: Bytes, mode: std.posix.mode_t) !void {
    var tmp = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = .fromMode(mode) });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, data);
    try tmp.replace(io);
}

pub fn atomic(io: Io, dir: Dir, path: Bytes, data: Bytes) !void {
    return atomicMode(io, dir, path, data, 0o600);
}

pub fn write(init: std.process.Init, dir: Dir, path: Bytes, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(init.arena.allocator(), value, .{});
    if (bytes.len > 4 * 1024 * 1024) return error.MetadataTooLarge;
    try atomic(init.io, dir, path, bytes);
}

pub fn read(init: std.process.Init, dir: Dir, path: Bytes, comptime T: type) !T {
    const arena = init.arena.allocator();
    const bytes = try dir.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{});
}

pub fn now(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

pub fn absolute(path: Bytes) !void {
    if (path.len == 0 or path.len >= Dir.max_path_bytes or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null)
        return error.InvalidContainerPath;
    if (path.len == 1) return;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, ".."))
            return error.InvalidContainerPath;
    }
}

pub fn nonce(init: std.process.Init) !Bytes {
    var bytes: [16]u8 = undefined;
    try init.io.randomSecure(&bytes);
    return init.arena.allocator().print("{x}", .{&bytes});
}

pub fn stdout(init: std.process.Init, comptime fmt: Bytes, args: anytype) !u8 {
    try Io.File.stdout().writeStreamingAll(init.io, try init.arena.allocator().print(fmt, args));
    return 0;
}

pub fn json(init: std.process.Init, value: anytype) !u8 {
    return stdout(init, "{s}\n", .{try std.json.Stringify.valueAlloc(init.arena.allocator(), value, .{})});
}

pub fn code(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |n| n,
        .signal => |sig| 128 + @as(u8, @intCast(@backingInt(sig))),
        else => 125,
    };
}

pub fn chown(dir: Dir, name: Bytes, uid: u32, gid: u32) !void {
    const path = try std.posix.toPosixPath(name);
    switch (linux.errno(linux.fchownat(dir.handle, &path, uid, gid, linux.AT.SYMLINK_NOFOLLOW))) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .INVAL => return error.InsufficientSubordinateIds,
        else => return error.OwnershipChangeFailed,
    }
}

/// Pin the parent before writing a user-selected path. A symlink in an
/// ancestor must not turn a copy or archive into an engine metadata update.
pub fn outputParent(init: std.process.Init, path: Bytes, tree: bool) !Dir {
    const arena = init.arena.allocator();
    const io = init.io;
    const name = std.fs.path.basename(path);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidHostPath;
    const dir = try Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true });
    errdefer dir.close(io);
    const parent = try dir.realPathFileAlloc(io, ".", arena);
    const dest = try std.fs.path.join(arena, &.{ parent, name });
    for ([_]Bytes{ try @import("image.zig").cachePath(init), try base(init, .config), try base(init, .data), try base(init, .runtime) }) |root| {
        const protected = Dir.cwd().realPathFileAlloc(io, root, arena) catch |err| switch (err) {
            error.FileNotFound => root,
            else => return err,
        };
        if (std.mem.eql(u8, dest, protected) or std.mem.startsWith(u8, dest, try arena.print("{s}/", .{protected})) or
            (tree and std.mem.startsWith(u8, protected, try arena.print("{s}/", .{dest})))) return error.EngineStorageWriteForbidden;
    }
    return dir;
}

/// Read a regular configuration file without blocking on a FIFO or device.
pub fn readRegular(init: std.process.Init, dir: Dir, path: Bytes, limit: usize) !Bytes {
    const fd = try std.posix.openat(dir.handle, path, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true, .NOFOLLOW = true }, 0);
    const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(init.io);
    const st = try file.stat(init.io);
    if (st.kind != .file) return error.ExpectedRegularFile;
    if (st.size > limit) return error.ContentTooLarge;
    const bytes = try init.arena.allocator().alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(init.io, bytes, 0) != bytes.len) return error.SourceChanged;
    return bytes;
}
