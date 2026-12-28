//! Per-user runtime bundles. The foreground crun process holds the liveness
//! lock and the image lease even when the CLI has detached.
const std = @import("std");
const linux = std.os.linux;
const unpacked = @import("unpacked.zig");
const output = @import("logs.zig");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Runtime = @This();

init: std.process.Init,
arena: mem.Allocator,
dir: Dir,
path: Bytes,

pub const Info = struct {
    name: ?Bytes,
    image: ?Bytes,
    auto_remove: bool,
    log: ?output.Config = null,

    pub fn read(init: std.process.Init, dir: Dir) !Info {
        const arena = init.arena.allocator();
        const data = try dir.readFileAlloc(init.io, "info.json", arena, .limited(8192));
        return std.json.parseFromSliceLeaky(Info, arena, data, .{});
    }
};

pub const Bundle = struct {
    id: Bytes,
    path: Bytes,
    dir: Dir,
    live: Io.File,
    info: Info,

    pub fn close(self: Bundle, runtime: *Runtime, keep: bool) void {
        self.live.close(runtime.init.io);
        self.dir.close(runtime.init.io);
        if (!keep) runtime.remove(self.id, self.info) catch |err| {
            std.debug.print("zctr: cleaning {s}: {s}\n", .{ self.id, @errorName(err) });
        };
    }
};

pub fn open(init: std.process.Init) !Runtime {
    const io = init.io;
    const arena = init.arena.allocator();
    const xdg = init.environ_map.get("XDG_RUNTIME_DIR") orelse "";
    const base = if (std.fs.path.isAbsolute(xdg))
        try std.fs.path.join(arena, &.{ xdg, "zctr" })
    else
        try arena.print("/tmp/zctr-runtime-{d}", .{linux.getuid()});
    const parent = try Dir.cwd().createDirPathOpen(io, base, .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .follow_symlinks = false },
    });
    defer parent.close(io);
    try checkPrivate(parent);
    const dir = try parent.createDirPathOpen(io, "containers", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true, .follow_symlinks = false },
    });
    errdefer dir.close(io);
    try checkPrivate(dir);
    return .{ .init = init, .arena = arena, .dir = dir, .path = try dir.realPathFileAlloc(io, ".", arena) };
}

fn checkPrivate(dir: Dir) !void {
    var stat: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.UID or !stat.mask.MODE or
        stat.uid != linux.getuid() or stat.mode & 0o077 != 0) return error.UnsafeRuntimeDirectory;
}

pub fn close(self: *Runtime) void {
    self.dir.close(self.init.io);
}

pub fn validName(name: Bytes) bool {
    if (name.len == 0 or name.len > 63 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub fn validId(id: Bytes) bool {
    if (id.len != 32) return false;
    for (id) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
    return true;
}

pub fn checkBundle(self: *Runtime, path: Bytes) !void {
    if (!validId(std.fs.path.basename(path)) or
        !mem.eql(u8, self.path, std.fs.path.dirname(path) orelse "")) return error.InvalidBundle;
}

fn guard(self: *Runtime) !Io.File {
    return self.dir.openFile(self.init.io, ".", .{ .lock = .exclusive });
}

pub fn create(self: *Runtime, info: Info) !Bundle {
    const io = self.init.io;
    const lock = try self.guard();
    defer lock.close(io);
    for (try self.scan()) |entry| {
        if (info.name) |name| {
            if (mem.eql(u8, name, entry.info.name orelse "") or mem.eql(u8, name, entry.id))
                return error.ContainerNameInUse;
        }
    }
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const id = try self.arena.print("{x}", .{&nonce});
    const path = try std.fs.path.join(self.arena, &.{ self.path, id });
    try self.dir.createDir(io, id, .fromMode(0o700));
    errdefer self.dir.deleteTree(io, id) catch {};
    const dir = try self.dir.openDir(io, id, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var tmp = try dir.createFileAtomic(io, "info.json", .{});
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(self.arena, info, .{}));
    try tmp.link(io);
    const live = try dir.openFile(io, "info.json", .{ .lock = .exclusive });
    return .{ .id = id, .path = path, .dir = dir, .live = live, .info = info };
}

const Entry = struct {
    id: Bytes,
    info: Info,
    active: bool,
    pid: ?linux.pid_t,

    fn byId(_: void, a: Entry, b: Entry) bool {
        return mem.order(u8, a.id, b.id) == .lt;
    }
};

fn readPid(io: Io, dir: Dir) !?linux.pid_t {
    var buf: [32]u8 = undefined;
    const data = dir.readFile(io, "pid", &buf) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (data.len == 0) return null;
    const pid = std.fmt.parseInt(linux.pid_t, mem.trim(u8, data, " \n"), 10) catch return error.InvalidContainerPid;
    if (pid <= 1) return error.InvalidContainerPid;
    return pid;
}

const State = struct { id: Bytes, pid: linux.pid_t, bundle: Bytes, status: Bytes };

// A killed runtime can leave PID 1 alive. crun retains its state directory
// in that case and checks the process start time when reporting its state.
fn state(io: Io, arena: mem.Allocator, path: Bytes) !?State {
    const id = std.fs.path.basename(path);
    if (!validId(id) or !std.fs.path.isAbsolute(path)) return error.InvalidBundle;
    const status = try std.fs.path.join(arena, &.{ path, "state", id, "status" });
    Dir.accessAbsolute(io, status, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const args = try crun(arena, path);
    const result = try std.process.run(arena, io, .{
        .argv = &(args ++ [_]Bytes{ "state", id }),
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4096),
    });
    if (!result.term.success()) {
        Dir.accessAbsolute(io, status, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return error.ContainerStateUnavailable;
    }
    const current = try std.json.parseFromSliceLeaky(State, arena, result.stdout, .{ .ignore_unknown_fields = true });
    if (!mem.eql(u8, current.id, id) or !mem.eql(u8, current.bundle, path)) return error.ContainerIdentityMismatch;
    if (mem.eql(u8, current.status, "stopped")) return null;
    return current;
}

pub fn hasWorkload(io: Io, arena: mem.Allocator, path: Bytes) !bool {
    return try state(io, arena, path) != null;
}

fn active(self: *Runtime, dir: Dir, id: Bytes) !bool {
    const file = try dir.openFile(self.init.io, "info.json", .{ .follow_symlinks = false });
    defer file.close(self.init.io);
    if (!try file.tryLock(self.init.io, .shared)) return true;
    return hasWorkload(self.init.io, self.arena, try std.fs.path.join(self.arena, &.{ self.path, id }));
}

// The directory guard serializes name reservations and removal. No guard is
// held while waiting for a workload or writing to the caller's terminal.
fn scan(self: *Runtime) ![]Entry {
    const io = self.init.io;
    var entries: std.ArrayList(Entry) = .empty;
    var expired: std.ArrayList(Entry) = .empty;
    var it = self.dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory or !validId(item.name)) continue;
        const dir = try self.dir.openDir(io, item.name, .{ .follow_symlinks = false });
        defer dir.close(io);
        const info = Info.read(self.init, dir) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const id = try self.arena.dupe(u8, item.name);
        const live = try self.active(dir, id);
        const target = if (info.auto_remove and !live) &expired else &entries;
        try target.append(self.arena, .{ .id = id, .info = info, .active = live, .pid = if (live) try readPid(io, dir) else null });
    }
    for (expired.items) |entry| try self.erase(entry.id, entry.info);
    return entries.items;
}

fn lookupLocked(self: *Runtime, target: Bytes) !Entry {
    if (!validName(target)) return error.InvalidContainerName;
    var match: ?Entry = null;
    var ambiguous = false;
    for (try self.scan()) |entry| {
        if (mem.eql(u8, target, entry.id) or mem.eql(u8, target, entry.info.name orelse "")) return entry;
        if (target.len >= 4 and mem.startsWith(u8, entry.id, target)) {
            if (match != null) ambiguous = true;
            match = entry;
        }
    }
    if (ambiguous) return error.AmbiguousContainer;
    return match orelse error.ContainerNotFound;
}

pub fn logs(self: *Runtime, target: Bytes, follow: bool) !u8 {
    const io = self.init.io;
    // Pin the log while resolving the name. Removal or reuse of that name
    // cannot redirect a follower, and a slow reader never blocks stop/rm.
    const log = blk: {
        const lock = try self.guard();
        defer lock.close(io);
        const entry = try self.lookupLocked(target);
        const dir = try self.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
        defer dir.close(io);
        if (entry.active and entry.pid == null) return error.ContainerStarting;
        break :blk try output.open(self.init, dir, entry.info.log, .read);
    };
    defer log.close(io);
    try log.stream(io, follow);
    return 0;
}

fn remove(self: *Runtime, id: Bytes, info: Info) !void {
    const lock = try self.guard();
    defer lock.close(self.init.io);
    const dir = self.dir.openDir(self.init.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.init.io);
    if (try self.active(dir, id)) return error.ContainerRunning;
    try self.erase(id, info);
}

fn erase(self: *Runtime, id: Bytes, info: Info) !void {
    if (info.image != null) {
        const path = try std.fs.path.join(self.arena, &.{ self.path, id });
        unpacked.release(self.init, path) catch |err| switch (err) {
            error.MissingHome, error.FileNotFound, error.WouldBlock => {},
            else => std.debug.print("zctr: cleaning image lease for {s}: {s}\n", .{ id, @errorName(err) }),
        };
    }
    try self.dir.deleteTree(self.init.io, id);
}

pub fn list(self: *Runtime, all: bool) !u8 {
    const entries = blk: {
        const lock = try self.guard();
        defer lock.close(self.init.io);
        break :blk try self.scan();
    };
    mem.sortUnstable(Entry, entries, {}, Entry.byId);
    var table = Io.Writer.Allocating.init(self.arena);
    try table.writer.writeAll("CONTAINER ID\tNAME\tIMAGE\tSTATUS\tPID\n");
    for (entries) |entry| {
        if (!all and !entry.active) continue;
        try table.writer.print("{s}\t{s}\t{s}\t", .{ entry.id, entry.info.name orelse "-", entry.info.image orelse "--rootfs" });
        if (entry.pid) |pid| {
            try table.writer.print("running\t{d}\n", .{pid});
        } else try table.writer.writeAll(if (entry.active) "starting\t-\n" else "exited\t-\n");
    }
    try Io.File.stdout().writeStreamingAll(self.init.io, table.written());
    return 0;
}

// Keep --root last among root options. Older crun versions also interpret
// the value of --rootless as a state directory.
pub fn crun(arena: mem.Allocator, path: Bytes) ![5]Bytes {
    const root = try std.fs.path.join(arena, &.{ path, "state" });
    return .{ "crun", "--rootless=true", "--root", root, "--cgroup-manager=disabled" };
}

// crun writes --pid-file after starting the workload. Even a short-lived
// successful command leaves this marker, whereas a failed exec does not.
pub fn started(self: *Runtime, bundle: Bundle, child: std.process.Child) !bool {
    while (true) {
        var status: i32 = 0;
        const result = linux.waitpid(child.id.?, &status, linux.W.NOHANG);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.RuntimeWaitFailed,
        }
        if (try readPid(self.init.io, bundle.dir) != null) return true;
        if (result != 0) {
            var buf: [4096]u8 = undefined;
            const log = bundle.dir.readFile(self.init.io, "runtime.log", &buf) catch "";
            if (log.len != 0) try Io.File.stderr().writeStreamingAll(self.init.io, log);
            return false;
        }
        try Io.sleep(self.init.io, .fromMilliseconds(2), .awake);
    }
}

pub const Action = union(enum) { stop: u16, remove: bool };

pub fn control(self: *Runtime, target: Bytes, action: Action) !u8 {
    const entry = blk: {
        const lock = try self.guard();
        defer lock.close(self.init.io);
        break :blk try self.lookupLocked(target);
    };
    if (entry.active) {
        const timeout = switch (action) {
            .stop => |seconds| seconds,
            .remove => |force| if (force) @as(u16, 0) else return error.ContainerRunning,
        };
        try self.stop(entry, timeout);
    }
    if (action == .remove or entry.info.auto_remove) try self.remove(entry.id, entry.info);
    try Io.File.stdout().writeStreamingAll(self.init.io, try self.arena.print("{s}\n", .{entry.id}));
    return 0;
}

fn stop(self: *Runtime, entry: Entry, seconds: u16) !void {
    const pid = entry.pid orelse return error.ContainerStarting;
    const path = try std.fs.path.join(self.arena, &.{ self.path, entry.id });
    // Pin the process before asking crun to confirm the ID, bundle and PID.
    // Never signal a numeric PID read from the filesystem.
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return self.waitIdle(entry.id),
        else => return error.PidfdUnavailable,
    }
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const current = try state(self.init.io, self.arena, path) orelse return self.waitIdle(entry.id);
    if (try exited(fd, 0)) return self.waitIdle(entry.id);
    if (current.pid != pid or !mem.eql(u8, current.status, "running")) return error.ContainerIdentityMismatch;
    if (seconds != 0) try send(fd, .TERM);
    if (seconds == 0 or !try exited(fd, @as(i32, seconds) * 1000)) {
        try send(fd, .KILL);
        if (!try exited(fd, 2000)) return error.ContainerStopTimeout;
    }
    try self.waitIdle(entry.id);
}

fn send(fd: linux.fd_t, signal: linux.SIG) !void {
    switch (linux.errno(linux.pidfd_send_signal(fd, signal, null, 0))) {
        .SUCCESS, .SRCH => {},
        else => return error.ContainerSignalFailed,
    }
}

fn exited(fd: linux.fd_t, timeout: i32) !bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
    while (true) {
        const rc = linux.poll(&fds, 1, timeout);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => return rc != 0,
            else => return error.RuntimeWaitFailed,
        }
    }
}

// crun releases the record and image lease after reaping the container.
fn waitIdle(self: *Runtime, id: Bytes) !void {
    const dir = self.dir.openDir(self.init.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.init.io);
    const start = Io.Clock.awake.now(self.init.io);
    while (self.active(dir, id) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    }) {
        if (start.durationTo(Io.Clock.awake.now(self.init.io)).toMilliseconds() >= 2000) return error.ContainerStopTimeout;
        try Io.sleep(self.init.io, .fromMilliseconds(5), .awake);
    }
}
