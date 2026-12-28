const std = @import("std");
const Archive = @import("archive.zig");
const image = @import("image.zig");
const Content = @import("content.zig");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const linux = std.os.linux;
const Bytes = []const u8;

pub fn decode(store: *image.Store, desc: image.Descriptor, tar: ?Io.File, limit: usize) !Content {
    const io = store.io;
    const blob = try store.dir.openFile(io, try store.blobPath(desc.digest), .{ .follow_symlinks = false });
    defer blob.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var in = blob.reader(io, &buf);
    switch (try desc.compression()) {
        .none => return Content.copy(io, &in.interface, tar, limit),
        .gzip => {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var gzip = std.compress.flate.Decompress.init(&in.interface, .gzip, &window);
            return Content.copy(io, &gzip.reader, tar, limit);
        },
        .zstd => {
            const zstd = std.compress.zstd;
            const window = try std.heap.page_allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
            defer std.heap.page_allocator.free(window);
            var decoder = zstd.Decompress.init(&in.interface, window, .{});
            return Content.copy(io, &decoder.reader, tar, limit);
        },
    }
}

fn validName(name: Bytes) bool {
    return name.len != 0 and !mem.eql(u8, name, ".") and !mem.eql(u8, name, "..") and mem.findScalar(u8, name, 0) == null;
}

/// Open one component at a time. An archive symlink must never become a
/// directory traversed by the host, including during whiteout processing.
pub fn openPath(io: Io, root: Dir, path: Bytes, create: bool) !Dir {
    if (std.fs.path.isAbsolute(path)) return error.UnsafeLayerPath;
    var dir = try root.openDir(io, ".", .{ .iterate = true });
    errdefer dir.close(io);
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (mem.eql(u8, part, ".")) continue;
        if (!validName(part)) return error.UnsafeLayerPath;
        if (create) dir.createDir(io, part, .fromMode(0o755)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        const child = try dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    return dir;
}

pub const Whiteouts = struct {
    opaque_root: bool = false,
    files: bool = false,
};

// Whiteouts only hide older layers, never files introduced by this tar.
// Set opaque directories first so a whiteout cannot overwrite their marker.
pub fn extract(io: Io, root: Dir, tar: Io.File, owners: Io.File) !Whiteouts {
    if (!try apply(io, root, tar, owners, .entries)) return .{};
    _ = try apply(io, root, tar, owners, .opaque_dirs);
    return .{ .files = try apply(io, root, tar, owners, .deletions), .opaque_root = try isOpaque(root) };
}

fn isOpaque(dir: Dir) !bool {
    var byte: [1]u8 = undefined;
    const n = linux.fgetxattr(dir.handle, "user.overlay.opaque", &byte, 1);
    return switch (linux.errno(n)) {
        .SUCCESS => n == 1 and byte[0] == 'y',
        .NODATA => false,
        else => error.LayerXattrUnavailable,
    };
}

fn mark(fd: std.posix.fd_t, name: [*:0]const u8, value: *const [1]u8) !void {
    if (linux.errno(linux.fsetxattr(fd, name, value, 1, 0)) != .SUCCESS) return error.LayerXattrUnavailable;
}

pub fn createWhiteout(io: Io, parent: Dir, name: Bytes) !void {
    const file = try parent.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try mark(file.handle, "user.overlay.whiteout", "y");
    try mark(parent.handle, "user.overlay.opaque", "x");
}

fn apply(io: Io, root: Dir, tar: Io.File, owners: Io.File, pass: enum { entries, opaque_dirs, deletions }) !bool {
    var whiteouts = false;
    var it = try Archive.open(tar, false, 1024 * 1024 * 1024);
    defer it.close();
    while (try it.next()) |entry| {
        if (std.fs.path.isAbsolute(entry.name)) return error.UnsafeLayerPath;
        if (entry.kind != .directory and mem.endsWith(u8, entry.name, "/")) return error.UnsafeLayerPath;
        const name = std.fs.path.basename(entry.name);
        if (entry.kind == .directory and mem.eql(u8, name, ".")) continue;
        if (!validName(name)) return error.UnsafeLayerPath;
        const whiteout = mem.cutPrefix(u8, name, ".wh.");
        if (pass != .entries and whiteout == null) continue;
        const parent = try openPath(io, root, std.fs.path.dirname(entry.name) orelse "", true);
        defer parent.close(io);
        if (whiteout) |target| {
            if (!validName(target) or entry.kind != .file or entry.size != 0) return error.InvalidWhiteout;
            if (pass == .entries) {
                whiteouts = true;
                continue;
            }
            if (mem.eql(u8, target, ".wh..opq")) {
                if (pass == .opaque_dirs) try mark(parent.handle, "user.overlay.opaque", "y");
                continue;
            }
            const existing = parent.statFile(io, target, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (existing) |stat| {
                if (pass == .opaque_dirs and stat.kind == .directory) {
                    const dir = try parent.openDir(io, target, .{ .iterate = true, .follow_symlinks = false });
                    defer dir.close(io);
                    try mark(dir.handle, "user.overlay.opaque", "y");
                }
            } else if (pass == .deletions and !try isOpaque(parent)) {
                try createWhiteout(io, parent, target);
                whiteouts = true;
            }
            continue;
        }
        try writeOwner(io, owners, entry);
        if (entry.kind == .directory) {
            const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (stat == null or stat.?.kind != .directory) {
                try parent.deleteTree(io, name);
                try parent.createDir(io, name, .fromMode(0o700));
            }
            const dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(io);
            try dir.setPermissions(io, .fromMode(0o700 | (entry.mode & 0o077)));
            try it.attributes(dir.handle);
            continue;
        }
        try parent.deleteTree(io, name);
        switch (entry.kind) {
            .directory => unreachable,
            .hard_link => {
                const target = std.fs.path.basename(entry.link_name);
                if (!validName(target) or std.fs.path.isAbsolute(entry.link_name)) return error.UnsafeLayerPath;
                const src = try openPath(io, root, std.fs.path.dirname(entry.link_name) orelse "", false);
                defer src.close(io);
                if ((try src.statFile(io, target, .{ .follow_symlinks = false })).kind != .file) return error.UnsafeLayerPath;
                const from = try std.posix.toPosixPath(target);
                const to = try std.posix.toPosixPath(name);
                if (linux.errno(linux.linkat(src.handle, &from, parent.handle, &to, 0)) != .SUCCESS) return error.LayerLinkFailed;
            },
            .sym_link => {
                if (entry.link_name.len == 0 or mem.findScalar(u8, entry.link_name, 0) != null) return error.UnsafeLayerPath;
                try parent.symLink(io, entry.link_name, name, .{});
            },
            .file => {
                const out = try parent.createFile(io, name, .{ .exclusive = true });
                defer out.close(io);
                try it.copy(io, out, entry.size);
                try it.attributes(out.handle);
                try out.setPermissions(io, .fromMode(entry.mode & 0o777));
            },
        }
    }
    return whiteouts;
}

fn writeOwner(io: Io, owners: Io.File, entry: Archive.Entry) !void {
    if (entry.uid != 0 or entry.gid != 0) {
        if (entry.uid == 0xffffffff or entry.gid == 0xffffffff) return error.InvalidArchiveOwner;
        var meta: [10]u8 = undefined;
        mem.writeInt(u32, meta[0..4], entry.uid, .little);
        mem.writeInt(u32, meta[4..8], entry.gid, .little);
        mem.writeInt(u16, meta[8..10], @intCast(entry.name.len), .little);
        try owners.writeStreamingAll(io, &meta);
        try owners.writeStreamingAll(io, entry.name);
    }
}

// Older trees lack the ownership index. Recover it from the verified encoding
// without editing any file in the shared lower.
pub fn recoverOwners(store: *image.Store, dir: Dir, desc: image.Descriptor, limit: usize) !void {
    const io = store.io;
    const blob = try store.dir.openFile(io, try store.blobPath(desc.digest), .{ .follow_symlinks = false });
    defer blob.close(io);
    var tar = try Archive.open(blob, true, limit);
    defer tar.close();
    var record = try dir.createFileAtomic(io, "owners", .{ .permissions = .fromMode(0o600), .replace = true });
    defer record.deinit(io);
    while (try tar.next()) |entry| {
        if (std.mem.startsWith(u8, std.fs.path.basename(entry.name), ".wh.")) continue;
        try writeOwner(io, record.file, entry);
    }
    try record.replace(io);
}
