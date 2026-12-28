//! Visit the merged root for export, or only its upper for diff and commit.
//! Convert kernel whiteouts and opaque directories to OCI layer entries.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Tree = @import("tree.zig");
const Pack = @import("pack.zig");
const layer = @import("layer.zig");
const eq = @import("options.zig").eq;
const Changes = @This();

init: std.process.Init,
writer: ?*Pack = null,
layers: usize,
flatten: bool = false,
json: bool = false,
remaining: usize = 500000,
paths: usize = 64 * 1024 * 1024,

fn less(_: void, a: Bytes, b: Bytes) bool {
    return mem.lessThan(u8, a, b);
}

fn attr(dir: Dir, name: [*:0]const u8) !bool {
    var value: [1]u8 = undefined;
    const n = linux.fgetxattr(dir.handle, name, &value, 1);
    return switch (linux.errno(n)) {
        .SUCCESS => n == 1 and value[0] == 'y',
        .NODATA, .OPNOTSUPP => false,
        else => error.ReadAttributeFailed,
    };
}

fn removed(parent: Dir, name: Bytes, st: linux.Statx) !bool {
    if (st.mode & 0o170000 == 0o020000 and st.rdev_major == 0 and st.rdev_minor == 0) return true;
    if (st.mode & 0o170000 != 0o100000 or st.size != 0) return false;
    const fd = try std.posix.openat(parent.handle, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    defer _ = linux.close(fd);
    return attr(.{ .handle = fd }, "user.overlay.whiteout");
}

fn lower(self: *Changes, path: Bytes) !bool {
    const io = self.init.io;
    for (0..self.layers) |i| {
        var buf: [64]u8 = undefined;
        const loc = try mem.print(&buf, "scratch/l{d}", .{i});
        var dir = try Dir.cwd().openDir(io, loc, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var parts = mem.tokenizeScalar(u8, std.fs.path.dirname(path) orelse "", '/');
        var hidden = false;
        var missing = false;
        while (parts.next()) |part| {
            hidden = hidden or try attr(dir, "user.overlay.opaque");
            const child = dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => {
                    missing = true;
                    break;
                },
                error.NotDir, error.SymLinkLoop => return false,
                else => return err,
            };
            dir.close(io);
            dir = child;
        }
        if (!missing) {
            hidden = hidden or try attr(dir, "user.overlay.opaque");
            const name = std.fs.path.basename(path);
            if (Tree.stat(dir, name)) |st| return !try removed(dir, name, st) else |err| if (err != error.FileNotFound) return err;
        }
        if (hidden) return false;
    }
    return false;
}

fn report(self: *Changes, kind: Bytes, path: Bytes) !void {
    if (self.json) {
        _ = try @import("files.zig").json(self.init, .{ .kind = kind, .path = try self.init.arena.allocator().print("/{s}", .{path}) });
    } else {
        var buf: [Dir.max_path_bytes + 8]u8 = undefined;
        if (mem.findAny(u8, path, "\r\n") != null) return error.UseJsonForUnusualPaths;
        try Io.File.stdout().writeStreamingAll(self.init.io, try mem.print(&buf, "{s} /{s}\n", .{ kind, path }));
    }
}

pub fn walk(self: *Changes, dir: Dir, prefix: Bytes, depth: usize) anyerror!void {
    if (depth > 128) return error.TreeTooDeep;
    const io = self.init.io;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const arena = tmp.allocator();
    var names: std.ArrayList(Bytes) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (self.remaining == 0 or entry.name.len + prefix.len + 1 > self.paths) return error.TooManyEntries;
        self.remaining -= 1;
        self.paths -= entry.name.len + prefix.len + 1;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    mem.sortUnstable(Bytes, names.items, {}, less);
    if (!self.flatten and try attr(dir, "user.overlay.opaque")) {
        if (self.writer) |w| try w.empty(try arena.print("{s}.wh..wh..opq", .{prefix})) else try self.report("C", prefix);
    }
    for (names.items) |name| {
        const st = try Tree.stat(dir, name);
        const path = try arena.print("{s}{s}", .{ prefix, name });
        if (!self.flatten and try removed(dir, name, st)) {
            if (self.writer) |w| try w.empty(try arena.print("{s}.wh.{s}", .{ prefix, name })) else try self.report("D", path);
            continue;
        }
        if (self.writer) |w| {
            if (mem.startsWith(u8, name, ".wh.")) return error.ReservedWhiteoutName;
            try w.add(dir, name, path, st);
        } else try self.report(if (try self.lower(path)) "C" else "A", path);
        if (st.mode & 0o170000 == 0o040000) {
            const child = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io);
            try self.walk(child, try arena.print("{s}/", .{path}), depth + 1);
        }
    }
}
