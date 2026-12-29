//! Per-user cache of unpacked OCI layer changesets, keyed by DiffID.
const std = @import("std");
const image = @import("image.zig");
const layer = @import("layer.zig");
const Content = @import("content.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;

const Info = struct {
    diff_id: Bytes,
    size: usize,
    whiteouts: layer.Whiteouts,
    stamp: u64,
};

const Entry = struct { root: Dir, info: Info };

pub const Layers = struct {
    dirs: []const Dir,
    file_whiteouts: bool,
    lease: Io.File,

    pub fn close(self: Layers, io: Io) void {
        for (self.dirs) |dir| dir.close(io);
        self.lease.close(io);
    }
};

pub const Lease = struct { digest: Bytes, bundle: Bytes, definition: ?Bytes = null };

pub fn readLease(io: Io, file: Io.File, id: Bytes, buf: []u8) !Lease {
    const n = try file.readPositionalAll(io, buf, 0);
    const parts = std.mem.cutScalar(u8, buf[0..n], '\n') orelse return error.InvalidLease;
    const paths = std.mem.cutScalar(u8, parts[1], '\n');
    const bundle = if (paths) |p| p[0] else parts[1];
    if (n == buf.len or !std.fs.path.isAbsolute(bundle) or
        !std.mem.eql(u8, std.fs.path.basename(bundle), id)) return error.InvalidLease;
    if (paths) |p| {
        if (!std.fs.path.isAbsolute(p[1]) or !std.mem.eql(u8, std.fs.path.basename(p[1]), id)) return error.InvalidLease;
    }
    try Content.validate(parts[0]);
    return .{ .digest = parts[0], .bundle = bundle, .definition = if (paths) |p| p[1] else null };
}

// Never hold up lifecycle operations behind a collection. GC removes
// stale leases if the cache is busy or the caller selects a different one.
pub fn release(init: std.process.Init, bundle: Bytes) !void {
    const io = init.io;
    var store = try image.Store.openCache(init, .release);
    defer store.close();
    const leases = try store.dir.openDir(io, "leases", .{ .follow_symlinks = false });
    defer leases.close(io);
    const id = std.fs.path.basename(bundle);
    const file = try leases.openFile(io, id, .{ .follow_symlinks = false });
    defer file.close(io);
    if (!try file.tryLock(io, .exclusive)) return;
    var buf: [2 * Dir.max_path_bytes + 73]u8 = undefined;
    const lease = try readLease(io, file, id, &buf);
    if (std.mem.eql(u8, lease.bundle, bundle)) try leases.deleteFile(io, id);
}

/// Returns open lower directories in OverlayFS order (newest first).
pub fn prepare(store: *image.Store, img: image.Image, bundle: Bytes, definition: ?Bytes) !Layers {
    const io = store.io;
    const cache = try store.dir.createDirPathOpen(io, "layers/v1", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .follow_symlinks = false },
    });
    defer cache.close(io);
    const roots = try store.arena.alloc(Dir, img.layers.len);
    var count: usize = 0;
    errdefer for (roots[0..count]) |dir| dir.close(io);

    var remaining: usize = image.max_uncompressed;
    var hidden = false;
    var file_whiteouts = false;
    var i = img.layers.len;
    while (i > 0) {
        i -= 1;
        const id = img.diff_ids[i];
        const entry = try ensure(store, cache, img.layers[i], id, remaining);
        remaining -= entry.info.size;
        // OverlayFS rejects duplicate lower directories. Only the highest
        // occurrence can affect the visible tree.
        for (img.diff_ids[i + 1 ..]) |higher| {
            if (std.mem.eql(u8, id, higher)) break;
        } else if (!hidden) {
            roots[count] = entry.root;
            count += 1;
            hidden = entry.info.whiteouts.opaque_root;
            file_whiteouts = file_whiteouts or entry.info.whiteouts.files;
            continue;
        }
        entry.root.close(io);
    }
    // One lease per container allows GC to check the surviving workload
    // even if the runtime holding the lock is killed.
    const leases = try store.dir.openDir(io, "leases", .{ .follow_symlinks = false });
    defer leases.close(io);
    const id = std.fs.path.basename(bundle);
    var tmp = try leases.createFileAtomic(io, id, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, try store.arena.print("{s}\n{s}", .{ img.digest, bundle }));
    if (definition) |path| try tmp.file.writeStreamingAll(io, try store.arena.print("\n{s}", .{path}));
    try tmp.replace(io);
    return .{
        .dirs = roots[0..count],
        .file_whiteouts = file_whiteouts,
        .lease = try leases.openFile(io, id, .{ .lock = .shared, .follow_symlinks = false }),
    };
}

/// Check the uncompressed changesets before naming imported content.
pub fn verify(store: *image.Store, img: image.Image) !void {
    const cache = try store.dir.createDirPathOpen(store.io, "layers/v1", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .follow_symlinks = false },
    });
    defer cache.close(store.io);
    var remaining: usize = image.max_uncompressed;
    for (img.layers, img.diff_ids) |desc, id| {
        const entry = try ensure(store, cache, desc, id, remaining);
        remaining -= entry.info.size;
        entry.root.close(store.io);
    }
}

fn ensure(store: *image.Store, cache: Dir, desc: image.Descriptor, id: Bytes, limit: usize) !Entry {
    const io = store.io;
    const arena = store.arena;
    const key = id[7..]; // Image resolution validates SHA-256 syntax.
    const proof = try arena.print("verified-{s}-{t}", .{ desc.digest[7..], try desc.compression() });
    // Published trees never change. Readers can validate them concurrently.
    // A writer must recheck after waiting for another process to publish.
    var lock: ?Io.File = null;
    defer if (lock) |file| file.close(io);
    cache.access(io, try arena.print("{s}/{s}", .{ key, proof }), .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        const name = try arena.print(".{s}.lock", .{key});
        lock = try cache.createFile(io, name, .{ .truncate = false, .lock = .exclusive, .permissions = .fromMode(0o600) });
    };

    if (cache.openDir(io, key, .{ .follow_symlinks = false })) |dir| {
        defer dir.close(io);
        const cached = try openCached(store, dir, id, limit);
        errdefer cached.root.close(io);

        // Another compression of the same tar can share the tree, but only
        // after verifying that this blob really expands to the claimed DiffID.
        if (lock != null) dir.access(io, proof, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            const content = try layer.decode(store, desc, null, limit);
            try content.check(id, cached.info.size);
            try @import("files.zig").atomic(io, dir, proof, "");
        };
        dir.access(io, "owners", .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            try layer.recoverOwners(store, dir, desc, limit);
        };
        return cached;
    } else |err| if (err != error.FileNotFound) return err;

    // The lock is also held during recovery of an interrupted extraction.
    if (lock == null) return error.InvalidLayerCache;
    const stage = try arena.print(".{s}.partial", .{key});
    try cache.deleteTree(io, stage);
    try cache.createDir(io, stage, .fromMode(0o700));
    errdefer cache.deleteTree(io, stage) catch {};
    const dir = try cache.openDir(io, stage, .{});
    defer dir.close(io);
    try dir.createDir(io, "rootfs", .fromMode(0o755));
    const root = try dir.openDir(io, "rootfs", .{ .iterate = true });
    errdefer root.close(io);
    // Plain OCI layers are already seekable tar files. Hash and extract
    // through the same read-only descriptor, then check for concurrent edits.
    const plain = try desc.compression() == .none;
    const tar = if (plain)
        try store.dir.openFile(io, try store.blobPath(desc.digest), .{ .follow_symlinks = false })
    else
        try dir.createFile(io, "layer.tar", .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    defer tar.close(io);
    if (!plain) try dir.deleteFile(io, "layer.tar");
    const before = if (plain) try tar.stat(io) else null;
    const content = if (before) |stat| blk: {
        if (stat.kind != .file) return error.InvalidBlob;
        var reader = tar.reader(io, &.{});
        const data = try Content.copy(io, &reader.interface, null, limit);
        try data.check(desc.digest, desc.size);
        break :blk data;
    } else try layer.decode(store, desc, tar, limit);
    try content.check(id, null);
    const owners = try dir.createFile(io, "owners", .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer owners.close(io);
    const whiteouts = try layer.extract(io, root, tar, owners);
    if (before) |stat| {
        if ((try tar.stat(io)).ctime.nanoseconds != stat.ctime.nanoseconds) return error.SourceChanged;
    }
    const info = Info{
        .diff_id = id,
        .size = content.size,
        .whiteouts = whiteouts,
        .stamp = try stamp(io, root, arena, content.size, whiteouts),
    };
    const files = @import("files.zig");
    try files.atomic(io, dir, "info.json", try std.json.Stringify.valueAlloc(arena, info, .{}));
    try files.atomic(io, dir, proof, "");
    try cache.renamePreserve(stage, cache, key, io);
    return .{ .root = root, .info = info };
}

fn openCached(store: *image.Store, dir: Dir, id: Bytes, limit: usize) !Entry {
    const io = store.io;
    const data = dir.readFileAlloc(io, "info.json", store.arena, .limited(1024)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return error.InvalidLayerCache,
        else => return err,
    };
    const info = std.json.parseFromSliceLeaky(Info, store.arena, data, .{}) catch return error.InvalidLayerCache;
    if (!std.mem.eql(u8, info.diff_id, id)) return error.InvalidLayerCache;
    if (info.size > limit) return error.ContentTooLarge;
    const root = dir.openDir(io, "rootfs", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.InvalidLayerCache,
        else => return err,
    };
    errdefer root.close(io);
    if (try stamp(io, root, store.arena, info.size, info.whiteouts) != info.stamp) return error.InvalidLayerCache;
    return .{ .root = root, .info = info };
}

// Detect local edits without re-reading every file. Exclude access times and
// combine entries independently of the order returned by the filesystem.
fn stamp(io: Io, root: Dir, allocator: std.mem.Allocator, size: usize, whiteouts: layer.Whiteouts) !u64 {
    var result = std.hash.Wyhash.hash(size, &.{ @intFromBool(whiteouts.opaque_root), @intFromBool(whiteouts.files) });
    result ^= entryStamp("", try root.stat(io));
    var walker = try root.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
        result ^= entryStamp(entry.path, stat);
    }
    return result;
}

fn entryStamp(path: Bytes, stat: Io.File.Stat) u64 {
    var h = std.hash.Wyhash.init(stat.inode);
    h.update(path);
    h.update(std.mem.asBytes(&stat.size));
    h.update(std.mem.asBytes(&stat.permissions));
    const ctime: i128 = stat.ctime.nanoseconds;
    h.update(std.mem.asBytes(&ctime));
    return h.final();
}
