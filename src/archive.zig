//! libarchive parses tar records. All filesystem access stays in the caller.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Bytes = []const u8;
const Reader = @This();
const Handle = *opaque {};
const Header = *opaque {};
const Api = struct {
    read_new: *const fn () callconv(.c) ?Handle,
    read_support_format_tar: *const fn (Handle) callconv(.c) c_int,
    read_support_filter_gzip: *const fn (Handle) callconv(.c) c_int,
    read_support_filter_zstd: *const fn (Handle) callconv(.c) c_int,
    read_open_fd: *const fn (Handle, c_int, usize) callconv(.c) c_int,
    read_next_header: *const fn (Handle, *Header) callconv(.c) c_int,
    read_data: *const fn (Handle, [*]u8, usize) callconv(.c) isize,
    read_free: *const fn (Handle) callconv(.c) c_int,
    entry_pathname: *const fn (Header) callconv(.c) ?[*:0]const u8,
    entry_symlink: *const fn (Header) callconv(.c) ?[*:0]const u8,
    entry_hardlink: *const fn (Header) callconv(.c) ?[*:0]const u8,
    entry_mode: *const fn (Header) callconv(.c) u32,
    entry_size: *const fn (Header) callconv(.c) i64,
    entry_uid: *const fn (Header) callconv(.c) i64,
    entry_gid: *const fn (Header) callconv(.c) i64,
    entry_xattr_reset: *const fn (Header) callconv(.c) c_int,
    entry_xattr_next: *const fn (Header, *[*:0]const u8, *?[*]const u8, *usize) callconv(.c) c_int,
};

lib: std.DynLib,
api: Api,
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
    var lib = std.DynLib.open("libarchive.so.13") catch return error.LibarchiveRequired;
    errdefer lib.close();
    var api: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(api, name) = lib.lookup(T, "archive_" ++ name) orelse return error.LibarchiveRequired;
    }
    const handle = api.read_new() orelse return error.OutOfMemory;
    errdefer _ = api.read_free(handle);
    if (api.read_support_format_tar(handle) != 0) return error.InvalidArchive;
    if (compressed and (api.read_support_filter_gzip(handle) != 0 or api.read_support_filter_zstd(handle) != 0))
        return error.UnsupportedArchiveCompression;
    if (linux.lseek(file.handle, 0, linux.SEEK.SET) != 0) return error.ArchiveSeekFailed;
    if (api.read_open_fd(handle, file.handle, 65536) != 0) return error.InvalidArchive;
    return .{ .lib = lib, .api = api, .handle = handle, .budget = limit };
}

pub fn close(self: *Reader) void {
    _ = self.api.read_free(self.handle);
    self.lib.close();
}

pub fn next(self: *Reader) !?Entry {
    const api = self.api;
    switch (api.read_next_header(self.handle, &self.header)) {
        1 => return null,
        0 => {},
        else => return error.InvalidArchive,
    }
    self.count += 1;
    if (self.count > 500000) return error.TooManyEntries;
    const h = self.header;
    const size = std.math.cast(u64, api.entry_size(h)) orelse return error.InvalidArchive;
    if (size > self.budget) return error.ContentTooLarge;
    self.budget -= size;
    const mode = api.entry_mode(h);
    const hard = api.entry_hardlink(h);
    const link = hard orelse api.entry_symlink(h);
    const name = std.mem.span(api.entry_pathname(h) orelse return error.UnsafeLayerPath);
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
        .uid = std.math.cast(u32, api.entry_uid(h)) orelse return error.InvalidArchiveOwner,
        .gid = std.math.cast(u32, api.entry_gid(h)) orelse return error.InvalidArchiveOwner,
        .link_name = target,
    };
}

pub fn copy(self: *Reader, io: Io, file: Io.File, size: u64) !void {
    var buf: [65536]u8 = undefined;
    var left = size;
    while (left != 0) {
        const rc = self.api.read_data(self.handle, &buf, @min(buf.len, left));
        if (rc <= 0) return error.TruncatedArchive;
        const n: usize = @intCast(rc);
        try file.writeStreamingAll(io, buf[0..n]);
        left -= n;
    }
}

pub fn attributes(self: *Reader, fd: linux.fd_t) !void {
    const count = self.api.entry_xattr_reset(self.header);
    if (count < 0 or count > 128) return error.InvalidArchiveAttribute;
    for (0..@intCast(count)) |_| {
        var name: [*:0]const u8 = undefined;
        var value: ?[*]const u8 = null;
        var len: usize = 0;
        if (self.api.entry_xattr_next(self.header, &name, &value, &len) != 0 or len > 65536)
            return error.InvalidArchiveAttribute;
        // OverlayFS metadata and other namespaces are reserved for the host.
        const key = std.mem.span(name);
        if (!std.mem.startsWith(u8, key, "user.") or std.mem.startsWith(u8, key, "user.overlay.")) continue;
        if (linux.errno(linux.fsetxattr(fd, name, value orelse "", len, 0)) != .SUCCESS)
            return error.LayerXattrUnavailable;
    }
}
