//! ID mappings are installed by the existing host map helpers. The parent
//! of the mapping helper waits inside the new namespace until both succeed.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mem = std.mem;
const files = @import("files.zig");
const Spec = @import("options.zig").Spec;
const eq = @import("options.zig").eq;
const Bytes = []const u8;
const Range = struct { start: u32, length: u32 };

pub const User = struct {
    uid: u32 = 0,
    gid: u32 = 0,
    additionalGids: []const u32 = &.{},
};

fn account(init: std.process.Init) !Bytes {
    const arena = init.arena.allocator();
    const data = try Io.Dir.cwd().readFileAlloc(init.io, "/etc/passwd", arena, .limited(4 * 1024 * 1024));
    const uid = try arena.print("{d}", .{linux.getuid()});
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var parts = mem.splitScalar(u8, line, ':');
        const name = parts.next() orelse continue;
        _ = parts.next();
        if (eq(parts.next() orelse continue, uid)) return name;
    }
    return uid;
}

fn subordinate(init: std.process.Init, path: Bytes) !Range {
    const name = try account(init);
    const uid = try init.arena.allocator().print("{d}", .{linux.getuid()});
    const data = try Io.Dir.cwd().readFileAlloc(init.io, path, init.arena.allocator(), .limited(16 * 1024 * 1024));
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var parts = mem.splitScalar(u8, line, ':');
        const key = parts.next() orelse continue;
        if (!eq(key, name) and !eq(key, uid)) continue;
        const start = std.fmt.parseInt(u32, parts.next() orelse continue, 10) catch continue;
        const len = std.fmt.parseInt(u32, parts.next() orelse continue, 10) catch continue;
        if (start != 0 and len != 0 and start <= 0xffffffff - len) return .{ .start = start, .length = len };
    }
    return error.MissingSubordinateIds;
}

pub fn select(init: std.process.Init, spec: *Spec, image_user: bool) !void {
    const requested = spec.userns == .private or spec.userns == .@"keep-id";
    const single = spec.userns == .single or (!requested and spec.rootfs != null);
    const no_privs = linux.prctl(@backingInt(linux.PR.GET_NO_NEW_PRIVS), 0, 0, 0, 0) != 0;
    if (requested and no_privs) return error.MapHelpersBlockedByNoNewPrivileges;
    var mapped = !single and !no_privs;
    if (mapped) {
        inline for (.{ "/etc/subuid", "/etc/subgid" }) |path| {
            _ = subordinate(init, path) catch |err| {
                if (requested) return err;
                mapped = false;
            };
        }
        inline for (.{ "/usr/bin/newuidmap", "/usr/bin/newgidmap" }) |path| {
            Io.Dir.accessAbsolute(init.io, path, .{}) catch {
                if (requested) return error.MissingMapHelpers;
                mapped = false;
            };
        }
    }
    if (!mapped) {
        spec.userns = .single;
        const user = spec.user;
        if (user.len != 0 and !eq(user, "0") and !eq(user, "root") and !eq(user, "0:0") and !eq(user, "root:root"))
            return if (image_user) error.UnmappedImageUser else error.UserRequiresSubordinateIds;
        if (spec.groups.len > 0) return error.GroupsRequireSubordinateIds;
    } else if (spec.userns == .@"keep-id") {
        spec.keep_uid = linux.getuid();
        spec.keep_gid = linux.getgid();
        spec.uid_count = (try subordinate(init, "/etc/subuid")).length;
        spec.gid_count = (try subordinate(init, "/etc/subgid")).length;
        if (spec.keep_uid >= spec.uid_count or spec.keep_gid >= spec.gid_count or spec.keep_gid == 0) return error.InsufficientSubordinateIds;
        if (spec.user.len == 0) spec.user = try init.arena.allocator().print("{d}:{d}", .{ linux.getuid(), linux.getgid() });
    } else spec.userns = .private;
}

fn mapOne(init: std.process.Init, pid: Bytes, group: bool) !void {
    const arena = init.arena.allocator();
    const range = try subordinate(init, if (group) "/etc/subgid" else "/etc/subuid");
    const host = if (group) linux.getgid() else linux.getuid();
    const args = [_]Bytes{
        if (group) "/usr/bin/newgidmap" else "/usr/bin/newuidmap", pid,
        "0",                                                       try arena.print("{d}", .{host}),
        "1",                                                       "1",
        try arena.print("{d}", .{range.start}),                    try arena.print("{d}", .{range.length}),
    };
    var child = try std.process.spawn(init.io, .{ .argv = &args, .stdin = .ignore });
    if (!(try child.wait(init.io)).success()) return error.IdMappingFailed;
}

pub fn mapper(init: std.process.Init) !u8 {
    const pid = linux.getppid();
    var ready: [1]u8 = undefined;
    if (pid <= 1 or try Io.File.stdin().readStreaming(init.io, &.{&ready}) != 1 or ready[0] != '1' or linux.getppid() != pid)
        return error.MappingCancelled;
    const id = try init.arena.allocator().print("{d}", .{pid});
    try mapOne(init, id, false);
    try mapOne(init, id, true);
    return 0;
}

pub fn enter(init: std.process.Init, spec: Spec) !void {
    const io = init.io;
    const uid = linux.getuid();
    const gid = linux.getgid();
    if (spec.userns == .single) {
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return error.UserNamespaceUnavailable;
        var buf: [64]u8 = undefined;
        try writeProc(io, "/proc/self/uid_map", try std.fmt.bufPrint(&buf, "0 {d} 1\n", .{uid}));
        _ = linux.setgroups(0, &.{});
        try writeProc(io, "/proc/self/setgroups", "deny");
        try writeProc(io, "/proc/self/gid_map", try std.fmt.bufPrint(&buf, "0 {d} 1\n", .{gid}));
    } else {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "/proc/self/exe", "__map" },
            .stdin = .pipe,
            .stdout = .ignore,
        });
        errdefer if (child.id != null) child.kill(io);
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) return error.UserNamespaceUnavailable;
        try child.stdin.?.writeStreamingAll(io, "1");
        if (!(try child.wait(io)).success()) return error.IdMappingFailed;
        if (linux.errno(linux.setgroups(0, &.{})) != .SUCCESS or linux.errno(linux.setresgid(0, 0, 0)) != .SUCCESS or linux.errno(linux.setresuid(0, 0, 0)) != .SUCCESS) return error.IdMappingFailed;
    }
    if (linux.getuid() != 0 or linux.getgid() != 0) return error.IdMappingFailed;
    if (linux.errno(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) return error.PrivateMountsUnavailable;
}

fn writeProc(io: Io, path: Bytes, value: Bytes) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writeStreamingAll(io, value);
}

fn database(init: std.process.Init, root: Io.Dir, name: Bytes) !Bytes {
    const io = init.io;
    const etc = root.openDir(io, "etc", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    defer etc.close(io);
    const db = etc.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    defer db.close(io);
    const stat = try db.stat(io);
    if (stat.kind != .file or stat.size > 4 * 1024 * 1024) return error.InvalidUserDatabase;
    const data = try init.arena.allocator().alloc(u8, @intCast(stat.size));
    return data[0..try db.readPositionalAll(io, data, 0)];
}

fn numeric(s: Bytes) ?u32 {
    if (s.len == 0 or mem.findNone(u8, s, "0123456789") != null) return null;
    const id = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (id == 0xffffffff) null else id;
}

fn groupId(data: Bytes, key: Bytes) !u32 {
    if (numeric(key)) |id| return id;
    if (eq(key, "root")) return 0;
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = mem.splitScalar(u8, line, ':');
        if (!eq(fields.next() orelse continue, key)) continue;
        _ = fields.next();
        return numeric(fields.next() orelse continue) orelse error.InvalidGroup;
    }
    return error.UnknownGroup;
}

pub fn resolve(init: std.process.Init, root: Io.Dir, spec: Spec) !User {
    var result: User = .{};
    if (spec.user.len == 0 and spec.groups.len == 0) return result;
    const split = mem.cutScalar(u8, spec.user, ':');
    const name = if (split) |p| p[0] else spec.user;
    const group = if (split) |p| p[1] else "";
    var uid: ?u32 = if (name.len == 0 or eq(name, "root")) 0 else numeric(name);
    var uname: ?Bytes = null;
    var lines = mem.splitScalar(u8, try database(init, root, "passwd"), '\n');
    while (lines.next()) |line| {
        var parts = mem.splitScalar(u8, line, ':');
        const login = parts.next() orelse continue;
        _ = parts.next();
        const id = numeric(parts.next() orelse continue) orelse continue;
        if (if (uid) |n| id != n else !eq(login, name)) continue;
        uid = id;
        uname = login;
        result.gid = numeric(parts.next() orelse continue) orelse return error.InvalidGroup;
        break;
    }
    result.uid = uid orelse return error.UnknownUser;
    const data = try database(init, root, "group");
    if (group.len != 0) result.gid = try groupId(data, group);
    var ids: std.ArrayList(u32) = .empty;
    const numeric_user = name.len != 0 and numeric(name) != null;
    if (spec.userns != .single and !numeric_user and group.len == 0 and uname != null) {
        lines = mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var parts = mem.splitScalar(u8, line, ':');
            _ = parts.next();
            _ = parts.next();
            const id = numeric(parts.next() orelse continue) orelse continue;
            if (id == result.gid) continue;
            var members = mem.splitScalar(u8, parts.next() orelse continue, ',');
            while (members.next()) |member| if (eq(member, uname.?)) {
                try ids.append(init.arena.allocator(), id);
                break;
            };
        }
    }
    for (spec.groups) |g| {
        const id = try groupId(data, g);
        if (mem.findScalar(u32, ids.items, id) == null) try ids.append(init.arena.allocator(), id);
    }
    if (ids.items.len > 1024) return error.TooManyGroups;
    result.additionalGids = ids.items;
    return result;
}

// Place the user at the original ID in a nested OCI namespace. The runtime
// stays mapped to the caller so its private state remains host-readable.
pub const Mapping = struct { containerID: u32, hostID: u32, size: u32 };

pub fn keepMappings(id: u32, count: u32) ?[3]Mapping {
    if (id == 0) return null;
    return .{
        .{ .containerID = 0, .hostID = 1, .size = id },
        .{ .containerID = id, .hostID = 0, .size = 1 },
        .{ .containerID = id + 1, .hostID = id + 1, .size = count - id },
    };
}

pub fn outer(id: u32, keep: u32) u32 {
    if (keep == 0 or id > keep) return id;
    return if (id == keep) 0 else id + 1;
}
