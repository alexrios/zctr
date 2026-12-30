//! Streaming pax archives for OCI changesets and flattened filesystems.
//! libarchive owns tar headers, long names, checksums and xattr encoding.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Tree = @import("tree.zig");
const Spec = @import("options.zig").Spec;
const image = @import("image.zig");
const Writer = @This();
pub const max_bytes: u64 = image.max_uncompressed;
comptime {
    std.debug.assert(max_bytes == 4 * 1024 * 1024 * 1024);
}
pub const Owner = struct { uid: u32 = 0, gid: u32 = 0 };
const Handle = *opaque {};
const Entry = *opaque {};
extern "c" fn archive_write_new() ?Handle;
extern "c" fn archive_write_set_format_pax_restricted(Handle) c_int;
extern "c" fn archive_write_open_fd(Handle, c_int) c_int;
extern "c" fn archive_write_header(Handle, Entry) c_int;
extern "c" fn archive_write_data(Handle, [*]const u8, usize) isize;
extern "c" fn archive_write_finish_entry(Handle) c_int;
extern "c" fn archive_write_close(Handle) c_int;
extern "c" fn archive_write_free(Handle) c_int;
extern "c" fn archive_entry_new() ?Entry;
extern "c" fn archive_entry_free(Entry) void;
extern "c" fn archive_entry_set_pathname(Entry, [*:0]const u8) void;
extern "c" fn archive_entry_set_symlink(Entry, [*:0]const u8) void;
extern "c" fn archive_entry_set_hardlink(Entry, [*:0]const u8) void;
extern "c" fn archive_entry_set_mode(Entry, u32) void;
extern "c" fn archive_entry_set_size(Entry, i64) void;
extern "c" fn archive_entry_set_uid(Entry, i64) void;
extern "c" fn archive_entry_set_gid(Entry, i64) void;
extern "c" fn archive_entry_set_mtime(Entry, i64, c_long) void;
extern "c" fn archive_entry_xattr_add_entry(Entry, [*:0]const u8, [*]const u8, usize) void;

handle: Handle,
io: Io,
spec: Spec,
arena: mem.Allocator,
owner: ?Owner = null,
mode: ?u16 = null,
host_context: bool = false,
links: std.AutoHashMapUnmanaged([3]u64, [:0]const u8) = .empty,
remaining: u64 = max_bytes,

pub fn open(init: std.process.Init, spec: Spec, file: Io.File) !Writer {
    const handle = archive_write_new() orelse return error.OutOfMemory;
    errdefer _ = archive_write_free(handle);
    if (archive_write_set_format_pax_restricted(handle) != 0 or archive_write_open_fd(handle, file.handle) != 0)
        return error.ArchiveWriteFailed;
    return .{ .handle = handle, .io = init.io, .spec = spec, .arena = init.arena.allocator() };
}

pub fn close(self: *Writer) void {
    _ = archive_write_free(self.handle);
}

pub fn finish(self: *Writer) !void {
    if (archive_write_close(self.handle) != 0) return error.ArchiveWriteFailed;
}

fn inner(id: u32, keep: u32) u32 {
    if (keep == 0 or id > keep) return id;
    return if (id == 0) keep else id - 1;
}

pub fn empty(self: *Writer, path: Bytes) !void {
    const e = archive_entry_new() orelse return error.OutOfMemory;
    defer archive_entry_free(e);
    const z = try std.posix.toPosixPath(path);
    archive_entry_set_pathname(e, &z);
    archive_entry_set_mode(e, 0o100600);
    archive_entry_set_size(e, 0);
    archive_entry_set_mtime(e, 0, 0);
    if (archive_write_header(self.handle, e) != 0 or archive_write_finish_entry(self.handle) != 0)
        return error.ArchiveWriteFailed;
}

fn attributes(self: *Writer, e: Entry, fd: linux.fd_t) !void {
    _ = self;
    var keys: [65536]u8 = undefined;
    const n = linux.flistxattr(fd, &keys, keys.len);
    switch (linux.errno(n)) {
        .SUCCESS => {},
        .OPNOTSUPP => return,
        else => return error.ListAttributesFailed,
    }
    var value: [65536]u8 = undefined;
    var it = mem.tokenizeScalar(u8, keys[0..n], 0);
    while (it.next()) |key| {
        if (!mem.startsWith(u8, key, "user.") or mem.startsWith(u8, key, "user.overlay.")) continue;
        const name = try std.posix.toPosixPath(key);
        const len = linux.fgetxattr(fd, &name, &value, value.len);
        if (linux.errno(len) != .SUCCESS) return error.ReadAttributeFailed;
        archive_entry_xattr_add_entry(e, &name, &value, len);
    }
}

pub fn add(self: *Writer, parent: Dir, name: Bytes, path: Bytes, st: linux.Statx) !void {
    const kind = st.mode & 0o170000;
    if (kind != 0o100000 and kind != 0o040000 and kind != 0o120000) return error.UnsupportedFileType;
    const e = archive_entry_new() orelse return error.OutOfMemory;
    defer archive_entry_free(e);
    const z = try std.posix.toPosixPath(path);
    archive_entry_set_pathname(e, &z);
    archive_entry_set_uid(e, if (self.owner) |o| o.uid else inner(st.uid, self.spec.keep_uid));
    archive_entry_set_gid(e, if (self.owner) |o| o.gid else inner(st.gid, self.spec.keep_gid));
    archive_entry_set_mode(e, if (self.mode) |mode| kind | mode else st.mode & 0o171777);
    archive_entry_set_size(e, 0);
    archive_entry_set_mtime(e, 0, 0);
    var target: [Dir.max_path_bytes]u8 = undefined;
    var link = false;
    if (kind == 0o120000) {
        const n = try parent.readLink(self.io, name, target[0 .. target.len - 1]);
        target[n] = 0;
        archive_entry_set_symlink(e, target[0..n :0]);
    } else if (kind == 0o100000 and st.nlink > 1) {
        const found = try self.links.getOrPut(self.arena, .{ st.dev_major, st.dev_minor, st.ino });
        if (found.found_existing) {
            link = true;
            archive_entry_set_hardlink(e, found.value_ptr.*);
        } else found.value_ptr.* = try self.arena.dupeSentinel(u8, path, 0);
    }
    const fd = if (kind != 0o120000 and !link) try std.posix.openat(parent.handle, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0) else -1;
    defer if (fd >= 0) {
        _ = linux.close(fd);
    };
    if (fd >= 0) {
        const source = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
        if ((try source.stat(self.io)).inode != st.ino) return error.SourceChanged;
        if (!self.host_context) try attributes(self, e, fd);
        if (kind == 0o100000) {
            if (st.size > self.remaining) return error.ContentTooLarge;
            self.remaining -= st.size;
            archive_entry_set_size(e, @intCast(st.size));
        }
    }
    if (archive_write_header(self.handle, e) != 0) return error.ArchiveWriteFailed;
    if (kind == 0o100000 and !link) try self.data(fd, st.size);
    if (archive_write_finish_entry(self.handle) != 0) return error.ArchiveWriteFailed;
}

fn data(self: *Writer, fd: linux.fd_t, size: u64) !void {
    var buf: [65536]u8 = undefined;
    var left = size;
    while (left > 0) {
        const n = linux.read(fd, &buf, @min(left, buf.len));
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.SourceChanged;
        if (archive_write_data(self.handle, &buf, n) != n) return error.ArchiveWriteFailed;
        left -= n;
    }
}
