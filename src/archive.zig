//! libarchive parses tar records. All filesystem access stays in the caller.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Bytes = []const u8;
const Reader = @This();
const Handle = *opaque {};
const Header = *opaque {};
extern "c" fn archive_read_new() ?Handle;
extern "c" fn archive_read_support_format_tar(Handle) c_int;
extern "c" fn archive_read_support_filter_gzip(Handle) c_int;
extern "c" fn archive_read_support_filter_zstd(Handle) c_int;
extern "c" fn archive_read_open_fd(Handle, c_int, usize) c_int;
extern "c" fn archive_read_next_header(Handle, *Header) c_int;
extern "c" fn archive_read_data(Handle, [*]u8, usize) isize;
extern "c" fn archive_read_free(Handle) c_int;
extern "c" fn archive_entry_pathname(Header) ?[*:0]const u8;
extern "c" fn archive_entry_symlink(Header) ?[*:0]const u8;
extern "c" fn archive_entry_hardlink(Header) ?[*:0]const u8;
extern "c" fn archive_entry_mode(Header) u32;
extern "c" fn archive_entry_size(Header) i64;
extern "c" fn archive_entry_uid(Header) i64;
extern "c" fn archive_entry_gid(Header) i64;
extern "c" fn archive_entry_xattr_reset(Header) c_int;
extern "c" fn archive_entry_xattr_next(Header, *[*:0]const u8, *?[*]const u8, *usize) c_int;

handle: Handle,
header: Header = undefined,
budget: u64,
count: usize = 0,

pub const Entry = struct {
    kind: enum { file, directory, sym_link, hard_link },
    name: Bytes,
    link_name: Bytes = "",
    size: u64,
    mode: u32,
    uid: u32,
    gid: u32,
};

pub fn open(file: Io.File, compressed: bool, limit: u64) !Reader {
    const handle = archive_read_new() orelse return error.OutOfMemory;
    errdefer _ = archive_read_free(handle);
    if (archive_read_support_format_tar(handle) != 0) return error.InvalidArchive;
    if (compressed and (archive_read_support_filter_gzip(handle) != 0 or archive_read_support_filter_zstd(handle) != 0))
        return error.UnsupportedArchiveCompression;
    if (linux.lseek(file.handle, 0, linux.SEEK.SET) != 0) return error.ArchiveSeekFailed;
    if (archive_read_open_fd(handle, file.handle, 65536) != 0) return error.InvalidArchive;
    return .{ .handle = handle, .budget = limit };
}

pub fn close(self: *Reader) void {
    _ = archive_read_free(self.handle);
}

pub fn next(self: *Reader) !?Entry {
    switch (archive_read_next_header(self.handle, &self.header)) {
        1 => return null,
        0 => {},
        else => return error.InvalidArchive,
    }
    self.count += 1;
    if (self.count > 500000) return error.TooManyEntries;
    const h = self.header;
    const size = std.math.cast(u64, archive_entry_size(h)) orelse return error.InvalidArchive;
    if (size > self.budget) return error.ContentTooLarge;
    self.budget -= size;
    const mode = archive_entry_mode(h);
    const hard = archive_entry_hardlink(h);
    const link = hard orelse archive_entry_symlink(h);
    const name = std.mem.span(archive_entry_pathname(h) orelse return error.UnsafeLayerPath);
    const target = if (link) |p| std.mem.span(p) else "";
    if (name.len == 0 or name.len >= Io.Dir.max_path_bytes or target.len >= Io.Dir.max_path_bytes)
        return error.UnsafeLayerPath;
    return .{
        .name = name,
        .kind = if (hard != null) .hard_link else switch (mode & 0o170000) {
            0o100000 => .file,
            0o040000 => .directory,
            0o120000 => .sym_link,
            else => return error.TarUnsupportedHeader,
        },
        .size = size,
        .mode = mode & 0o777,
        .uid = std.math.cast(u32, archive_entry_uid(h)) orelse return error.InvalidArchiveOwner,
        .gid = std.math.cast(u32, archive_entry_gid(h)) orelse return error.InvalidArchiveOwner,
        .link_name = target,
    };
}

pub fn copy(self: *Reader, io: Io, file: Io.File, size: u64) !void {
    var buf: [65536]u8 = undefined;
    var left = size;
    while (left != 0) {
        const rc = archive_read_data(self.handle, &buf, @min(buf.len, left));
        if (rc <= 0) return error.TruncatedArchive;
        const n: usize = @intCast(rc);
        try file.writeStreamingAll(io, buf[0..n]);
        left -= n;
    }
}

pub fn attributes(self: *Reader, fd: linux.fd_t) !void {
    const count = archive_entry_xattr_reset(self.header);
    if (count < 0 or count > 128) return error.InvalidArchiveAttribute;
    for (0..@intCast(count)) |_| {
        var name: [*:0]const u8 = undefined;
        var value: ?[*]const u8 = null;
        var len: usize = 0;
        if (archive_entry_xattr_next(self.header, &name, &value, &len) != 0 or len > 65536)
            return error.InvalidArchiveAttribute;
        // OverlayFS metadata and other namespaces are reserved for the host.
        const key = std.mem.span(name);
        if (!std.mem.startsWith(u8, key, "user.") or std.mem.startsWith(u8, key, "user.overlay.")) continue;
        if (linux.errno(linux.fsetxattr(fd, name, value orelse "", len, 0)) != .SUCCESS)
            return error.LayerXattrUnavailable;
    }
}
