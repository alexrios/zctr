const users = @import("users.zig");
const Spec = @import("options.zig").Spec;
const files = @import("files.zig");
const std = @import("std");
const layer = @import("layer.zig");
const linux = std.os.linux;
const Io = std.Io;
const flags = linux.MS.NOSUID | linux.MS.NODEV;

pub const merged = "scratch/merged";

/// Runs in a fresh, single-threaded process with the bundle as its cwd.
/// The parent never sees the mounts. crun inherits them through exec.
pub fn enter(io: Io, arena: std.mem.Allocator, args: []const []const u8, storage: ?[]const u8, spec: Spec) !void {
    // Only mount staging and temporary containers use tmpfs.
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "scratch");
    try check(linux.mount("tmpfs", "scratch", "tmpfs", flags, @intFromPtr("mode=0700")), "mount private tmpfs");
    try cwd.createDir(io, "scratch/fs", .fromMode(0o700));
    if (storage) |path| {
        const dir = try cwd.openDir(io, path, .{ .follow_symlinks = false });
        defer dir.close(io);
        try dir.createDirPath(io, "fs");
        const source = try arena.printSentinel("{s}/fs", .{path}, 0);
        try check(linux.mount(source, "scratch/fs", null, linux.MS.BIND, 0), "bind writable layer");
    }
    try cwd.createDirPath(io, "scratch/fs/upper");
    try cwd.createDirPath(io, "scratch/fs/work");
    try cwd.createDir(io, merged, .fromMode(0o700));
    const layers = if (args.len > 0 and std.mem.eql(u8, args[0], "--whiteouts")) blk: {
        try checkWhiteouts(io);
        break :blk args[1..];
    } else args;
    var opts = Io.Writer.Allocating.init(arena);
    try opts.writer.writeAll("lowerdir=");
    if (layers.len == 0) {
        try cwd.createDir(io, "scratch/empty", .fromMode(0o755));
        try opts.writer.writeAll("scratch/empty");
    }
    defer for (layers) |arg| {
        const fd = std.fmt.parseInt(linux.fd_t, arg, 10) catch continue;
        if (fd >= 3) _ = linux.close(fd);
    };
    for (layers, 0..) |arg, i| {
        const fd = try std.fmt.parseInt(linux.fd_t, arg, 10);
        if (fd < 3) return error.InvalidLayerHandle;
        // A bind source must be on this side of unshare(NEWNS). Resolve
        // the inherited handle, then compare the mount to that pinned inode.
        const lower = Io.Dir{ .handle = fd };

        var path: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try lower.realPath(io, path[0 .. path.len - 1]);
        path[n] = 0;
        const source = path[0..n :0];
        const dest = try arena.printSentinel("scratch/l{d}", .{i}, 0);
        try cwd.createDir(io, dest, .fromMode(0o700));
        try check(linux.mount(source, dest, null, linux.MS.BIND, 0), "bind cached layer");
        var original: linux.Statx = undefined;
        var mounted: linux.Statx = undefined;
        try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &original), "stat cached layer");
        try check(linux.statx(linux.AT.FDCWD, dest, 0, .{ .INO = true }, &mounted), "stat mounted layer");
        if (!original.mask.INO or !mounted.mask.INO or original.ino != mounted.ino or
            original.dev_major != mounted.dev_major or original.dev_minor != mounted.dev_minor)
            return error.LayerChanged;
        try check(linux.mount(null, dest, null, linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY | flags, 0), "make cached layer read-only");
        if (i > 0) try opts.writer.writeByte(':');
        try opts.writer.writeAll(dest);
    }
    try opts.writer.writeAll(",upperdir=scratch/fs/upper,workdir=scratch/fs/work,userxattr");
    const options = try opts.toOwnedSliceSentinel(0);
    try check(linux.mount("overlay", merged, "overlay", flags, @intFromPtr(options.ptr)), "mount rootless OverlayFS");

    // Supply missing runtime mount points only in the private writable view.
    const root = try cwd.openDir(io, merged, .{ .iterate = true });
    defer root.close(io);
    if (spec.userns != .single and !exists(io, cwd, "scratch/fs/initialized")) {
        if (spec.keep_uid != 0) try mapRoot(io, root, arena);
        for (0..layers.len) |index| {
            // Process older layers first. Each owner is applied in the private
            // merged view and never written to a shared lower directory.
            const fd = try std.fmt.parseInt(linux.fd_t, layers[layers.len - index - 1], 10);
            try owners(io, .{ .handle = fd }, root, spec);
        }
        try cwd.writeFile(io, .{ .sub_path = "scratch/fs/initialized", .data = "" });
    }
    for ([_][]const u8{ "dev", "proc", "tmp" }) |name| {
        root.createDir(io, name, .fromMode(0o755)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const mount = try root.openDir(io, name, .{ .follow_symlinks = false });
        mount.close(io);
    }
    if (spec.privileged) {
        root.createDir(io, "sys", .fromMode(0o755)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const sys_mount = try root.openDir(io, "sys", .{ .follow_symlinks = false });
        sys_mount.close(io);
    }
}

// Older kernels can accept userxattr yet expose whiteouts as empty files.
// Check the actual lookup behavior on private tmpfs before mounting the image.
fn checkWhiteouts(io: Io) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, "scratch/probe", .fromMode(0o700));
    const probe = try cwd.openDir(io, "scratch/probe", .{ .iterate = true });
    defer probe.close(io);
    try layer.createWhiteout(io, probe, "deleted");
    const options = "lowerdir=scratch/probe:scratch/fs/upper,userxattr";
    try check(linux.mount("overlay", merged, "overlay", flags | linux.MS.RDONLY, @intFromPtr(options)), "check OverlayFS whiteouts");
    if (cwd.access(io, merged ++ "/deleted", .{})) |_| {
        return error.OverlayWhiteoutsUnsupported;
    } else |err| if (err != error.FileNotFound) return err;
    try check(linux.umount(merged), "unmount OverlayFS probe");
}

fn check(result: usize, operation: []const u8) !void {
    const err = linux.errno(result);
    if (err != .SUCCESS) {
        std.debug.print("zctr: cannot {s} (E{t})\n", .{ operation, err });
        return error.OverlaySetupFailed;
    }
}

fn exists(io: Io, dir: Io.Dir, name: []const u8) bool {
    dir.access(io, name, .{}) catch return false;
    return true;
}

fn mapRoot(io: Io, root: Io.Dir, arena: std.mem.Allocator) !void {
    try root.setOwner(io, 1, 1);
    var walker = try root.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        try files.chown(entry.dir, entry.basename, 1, 1);
    }
}

fn owners(io: Io, lower: Io.Dir, root: Io.Dir, spec: Spec) !void {
    const file = lower.openFile(io, "../owners", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    var meta: [10]u8 = undefined;
    while (true) {
        const got = try reader.interface.readSliceShort(&meta);
        if (got == 0) return;
        if (got != meta.len) return error.InvalidLayerCache;
        const uid = std.mem.readInt(u32, meta[0..4], .little);
        const gid = std.mem.readInt(u32, meta[4..8], .little);
        const len = std.mem.readInt(u16, meta[8..10], .little);
        if (len >= Io.Dir.max_path_bytes or len == 0) return error.InvalidLayerCache;
        const path = try reader.interface.take(len);
        const name = std.fs.path.basename(path);
        if (std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".") or std.mem.findScalar(u8, name, 0) != null) return error.InvalidLayerCache;
        const parent = layer.openPath(io, root, std.fs.path.dirname(path) orelse "", false) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
            else => return err,
        };
        defer parent.close(io);
        files.chown(parent, name, users.outer(uid, spec.keep_uid), users.outer(gid, spec.keep_gid)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
}
