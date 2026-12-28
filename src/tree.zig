//! Bounded copies rooted at directory descriptors. Never descend through a
//! symlink, follow a link while copying a file, or replace a directory tree.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const files = @import("files.zig");
const Bytes = []const u8;
const Tree = @This();

io: Io,
preserve: bool,
bytes: u64 = 16 * 1024 * 1024 * 1024,
entries: usize = 500000,

pub fn stat(dir: Dir, name: Bytes) !linux.Statx {
    const z = try std.posix.toPosixPath(name);
    var st: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, &z, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true, .UID = true, .GID = true, .INO = true, .SIZE = true, .MNT_ID = true }, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .ACCES => return error.AccessDenied,
        else => return error.StatFailed,
    }
    if (!st.mask.MODE or !st.mask.TYPE or !st.mask.UID or !st.mask.GID or !st.mask.INO or !st.mask.SIZE) return error.StatFailed;
    return st;
}

pub fn same(a: linux.Statx, b: linux.Statx) bool {
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

pub fn directory(self: *Tree, source: Dir, dest: Dir, depth: usize) anyerror!void {
    if (depth > 128) return error.TreeTooDeep;
    var it = source.iterate();
    while (try it.next(self.io)) |entry| try self.copy(source, entry.name, dest, entry.name, depth);
}

pub fn copy(self: *Tree, source: Dir, src: Bytes, dest: Dir, name: Bytes, depth: usize) !void {
    if (self.entries == 0) return error.TooManyEntries;
    self.entries -= 1;
    for ([_]Bytes{ src, name }) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.findAny(u8, part, "/\x00") != null)
            return error.InvalidContainerPath;
    }
    const io = self.io;
    const st = try stat(source, src);
    const permissions: Io.File.Permissions = .fromMode(st.mode & 0o777);
    switch (st.mode & 0o170000) {
        0o100000 => {
            if (st.size > self.bytes) return error.ContentTooLarge;
            self.bytes -= st.size;
            const fd = try std.posix.openat(source.handle, src, .{ .NONBLOCK = true, .CLOEXEC = true, .NOFOLLOW = true, .NOCTTY = true }, 0);
            const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
            defer file.close(io);
            const info = try file.stat(io);
            if (info.kind != .file or info.inode != st.ino) return error.SourceChanged;
            var temp = try dest.createFileAtomic(io, name, .{ .replace = true, .permissions = .fromMode(0o600) });
            defer temp.deinit(io);
            var input = file.reader(io, &.{});
            var buf: [16384]u8 = undefined;
            var out = temp.file.writer(io, &buf);
            const n = try out.interface.sendFileAll(&input, .limited(st.size));
            if (n != st.size) return error.SourceChanged;
            try out.interface.flush();
            if (self.preserve) try temp.file.setOwner(io, st.uid, st.gid);
            try temp.file.setPermissions(io, permissions);
            try temp.replace(io);
        },
        0o040000 => {
            const from = try source.openDir(io, src, .{ .iterate = true, .follow_symlinks = false });
            defer from.close(io);
            dest.createDir(io, name, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
            const to = try dest.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer to.close(io);
            if (same(st, try stat(to, "."))) return error.RecursiveCopy;
            try self.directory(from, to, depth + 1);
            if (self.preserve) try to.setOwner(io, st.uid, st.gid);
            try to.setPermissions(io, permissions);
        },
        0o120000 => {
            var buf: [Dir.max_path_bytes]u8 = undefined;
            const n = try source.readLink(io, src, &buf);
            try dest.symLink(io, buf[0..n], name, .{});
            if (self.preserve) try files.chown(dest, name, st.uid, st.gid);
        },
        else => return error.UnsupportedFileType,
    }
}
