const std = @import("std");
const layer = @import("layer.zig");
const linux = std.os.linux;
const Io = std.Io;
const flags = linux.MS.NOSUID | linux.MS.NODEV;

pub const merged = "scratch/merged";

/// Runs in a fresh, single-threaded process with the bundle as its cwd.
/// The parent never sees the mounts. crun inherits them through exec.
pub fn enter(io: Io, arena: std.mem.Allocator, args: []const [:0]const u8) !void {
    const uid = linux.getuid();
    const gid = linux.getgid();
    try check(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS), "create user and mount namespaces");
    var buf: [48]u8 = undefined;
    try writeProc(io, "/proc/self/uid_map", try std.fmt.bufPrint(&buf, "0 {d} 1\n", .{uid}));
    try writeProc(io, "/proc/self/setgroups", "deny");
    try writeProc(io, "/proc/self/gid_map", try std.fmt.bufPrint(&buf, "0 {d} 1\n", .{gid}));
    try check(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0), "make mount propagation private");

    // Keep the upper and work directories on the same disposable filesystem.
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, "scratch", .fromMode(0o700));
    try check(linux.mount("tmpfs", "scratch", "tmpfs", flags, @intFromPtr("mode=0700")), "mount private tmpfs");
    try cwd.createDir(io, "scratch/upper", .fromMode(0o755));
    try cwd.createDir(io, "scratch/work", .fromMode(0o700));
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
    for (layers, 0..) |arg, i| {
        const fd = try std.fmt.parseInt(linux.fd_t, arg, 10);
        if (fd < 3) return error.InvalidLayerHandle;
        // A bind source must be on this side of unshare(NEWNS). Resolve
        // the inherited handle, then compare the mount to that pinned inode.
        const lower = Io.Dir{ .handle = fd };
        defer lower.close(io);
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
    try opts.writer.writeAll(",upperdir=scratch/upper,workdir=scratch/work,userxattr");
    const options = try opts.toOwnedSliceSentinel(0);
    try check(linux.mount("overlay", merged, "overlay", flags, @intFromPtr(options.ptr)), "mount rootless OverlayFS");

    // Supply missing runtime mount points only in the private writable view.
    const root = try cwd.openDir(io, merged, .{});
    defer root.close(io);
    for ([_][]const u8{ "dev", "proc", "tmp" }) |name| {
        root.createDir(io, name, .fromMode(0o755)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const mount = try root.openDir(io, name, .{ .follow_symlinks = false });
        mount.close(io);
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
    const options = "lowerdir=scratch/probe:scratch/upper,userxattr";
    try check(linux.mount("overlay", merged, "overlay", flags | linux.MS.RDONLY, @intFromPtr(options)), "check OverlayFS whiteouts");
    if (cwd.access(io, merged ++ "/deleted", .{})) |_| {
        return error.OverlayWhiteoutsUnsupported;
    } else |err| if (err != error.FileNotFound) return err;
    try check(linux.umount(merged), "unmount OverlayFS probe");
}

fn writeProc(io: Io, path: []const u8, value: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, value);
}

fn check(result: usize, operation: []const u8) !void {
    const err = linux.errno(result);
    if (err != .SUCCESS) {
        std.debug.print("zctr: cannot {s} (E{t})\n", .{ operation, err });
        return error.OverlaySetupFailed;
    }
}
