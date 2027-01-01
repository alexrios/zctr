//! Runtime bundles are disposable. The supervisor locks the persistent
//! directory across UID sessions, including while waiting on crun.
const std = @import("std");
const linux = std.os.linux;
const volumes = @import("volumes.zig");
const events = @import("events.zig");
const files = @import("files.zig");
const Options = @import("options.zig");
const unpacked = @import("unpacked.zig");
const output = @import("logs.zig");
const libcrun = @import("crun.zig");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Runtime = @This();

init: std.process.Init,
arena: mem.Allocator,
dir: Dir,
path: Bytes,
data: Dir,
data_path: Bytes,

pub const Status = struct {
    state: enum { created, running, restarting, stopped, exited } = .created,
    started_at_ms: ?i64 = null,
    finished_at_ms: ?i64 = null,
    exit_code: ?u8 = null,
    reason: ?Bytes = null,
    restarts: u32 = 0,
    oom_killed: bool = false,
};

pub const Definition = struct {
    spec: Options.Spec,
    info: Info,
    bundle: Bytes,
};

pub const Info = struct {
    name: ?Bytes,
    image: ?Bytes,
    auto_remove: bool,
    build_step: bool = false,
    log: ?output.Config = null,
    created_at_ms: i64 = 0,
    stop_signal: u8 = 15,
    stop_timeout: u16 = 3,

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
        if (!keep) runtime.remove(self.id, self.info, false) catch |err| {
            std.debug.print("zctr: cleaning {s}: {s}\n", .{ self.id, @errorName(err) });
        };
    }
};

pub fn open(init: std.process.Init) !Runtime {
    const io = init.io;
    const arena = init.arena.allocator();
    const parent = try files.private(io, .cwd(), try files.base(init, .runtime));
    defer parent.close(io);
    const dir = try files.private(io, parent, "containers");
    errdefer dir.close(io);
    const store_dir = try files.private(io, .cwd(), try files.base(init, .data));
    defer store_dir.close(io);
    const data = try files.private(io, store_dir, "containers");
    errdefer data.close(io);
    return .{
        .init = init,
        .arena = arena,
        .dir = dir,
        .data = data,
        .path = try dir.realPathFileAlloc(io, ".", arena),
        .data_path = try data.realPathFileAlloc(io, ".", arena),
    };
}

pub fn close(self: *Runtime) void {
    self.dir.close(self.init.io);
    self.data.close(self.init.io);
}

pub fn storage(self: *Runtime, id: Bytes) !Bytes {
    if (!validId(id)) return error.InvalidContainerName;
    return std.fs.path.join(self.arena, &.{ self.data_path, id });
}

pub fn definition(self: *Runtime, id: Bytes) !Definition {
    const dir = try self.data.openDir(self.init.io, id, .{ .follow_symlinks = false });
    defer dir.close(self.init.io);
    return files.read(self.init, dir, "definition.json", Definition);
}

pub fn readStatus(self: *Runtime, id: Bytes) !Status {
    return files.read(self.init, self.data, try self.arena.print("{s}/status.json", .{id}), Status) catch |err| switch (err) {
        error.FileNotFound => .{ .state = .exited },
        else => return err,
    };
}

pub fn setStatus(self: *Runtime, id: Bytes, value: Status) !void {
    try files.write(self.init, self.data, try self.arena.print("{s}/status.json", .{id}), value);
}

pub fn persist(self: *Runtime, bundle: Bundle, spec: Options.Spec) !void {
    const io = self.init.io;
    const dir = try self.data.openDir(io, bundle.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const lock = try self.guard();
    defer lock.close(io);
    var configured = spec;
    try @import("networks.zig").allocate(self, bundle.id, &configured);
    try volumes.reserve(self.init, spec.mounts, if (spec.project) |project| project.owner else null);
    errdefer volumes.release(self, spec.mounts) catch {};
    try self.setStatus(bundle.id, .{});
    try files.write(self.init, dir, "definition.json", Definition{ .spec = configured, .info = bundle.info, .bundle = bundle.path });
}

// Rehydrate only a complete definition. A live lock in a different session
// prevents two runtime directories from using the same upper at once.
fn restore(self: *Runtime) !void {
    const io = self.init.io;
    var it = self.data.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory or !validId(item.name)) continue;
        try self.restoreOne(item.name);
    }
}

fn restoreOne(self: *Runtime, id: Bytes) !void {
    const io = self.init.io;
    const key = try self.arena.print("{s}/info.json", .{id});
    self.dir.access(io, key, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        var def = self.definition(id) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        if (try self.locked(id)) return error.ActiveInAnotherSession;
        const path = try std.fs.path.join(self.arena, &.{ self.path, id });
        if (!mem.eql(u8, path, def.bundle)) {
            if (Dir.cwd().openDir(io, def.bundle, .{ .follow_symlinks = false }) catch |e| switch (e) {
                error.FileNotFound => @as(?Dir, null),
                else => return e,
            }) |other| {
                defer other.close(io);
                const live = try other.openFile(io, "info.json", .{ .follow_symlinks = false });
                defer live.close(io);
                if (!try live.tryLock(io, .shared) or try hasWorkload(io, self.arena, def.bundle)) return error.ActiveInAnotherSession;
            }
            def.bundle = path;
            try files.write(self.init, self.data, try self.arena.print("{s}/definition.json", .{id}), def);
        }
        const dir = try files.private(io, self.dir, id);
        defer dir.close(io);
        try files.write(self.init, dir, "info.json", def.info);
    };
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

pub fn guard(self: *Runtime) !Io.File {
    return self.data.openFile(self.init.io, ".", .{ .lock = .exclusive });
}

pub fn create(self: *Runtime, info: Info) !Bundle {
    const io = self.init.io;
    const lock = try self.guard();
    defer lock.close(io);
    if (info.name) |name| {
        for (try self.scan()) |entry| {
            if (mem.eql(u8, name, entry.info.name orelse "") or mem.eql(u8, name, entry.id))
                return error.ContainerNameInUse;
        }
    }
    const id = try files.nonce(self.init);
    try self.data.createDir(io, id, .fromMode(0o700));
    errdefer self.data.deleteTree(io, id) catch {};
    const path = try std.fs.path.join(self.arena, &.{ self.path, id });
    try self.dir.createDir(io, id, .fromMode(0o700));
    errdefer self.dir.deleteTree(io, id) catch {};
    const dir = try self.dir.openDir(io, id, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var tmp = try dir.createFileAtomic(io, "info.json", .{ .permissions = .fromMode(0o600) });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(self.arena, info, .{}));
    try tmp.link(io);
    const live = try self.lockContainer(id);
    return .{ .id = id, .path = path, .dir = dir, .live = live, .info = info };
}

pub const Entry = struct {
    id: Bytes,
    info: Info,
    active: bool,
    pid: ?linux.pid_t,
};

pub fn readPid(io: Io, dir: Dir) !?linux.pid_t {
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

// A killed runtime can leave PID 1 alive. libcrun retains its state directory
// in that case and checks the process start time when reporting its state.
pub fn state(io: Io, arena: mem.Allocator, path: Bytes) !?State {
    const id = std.fs.path.basename(path);
    if (!validId(id) or !std.fs.path.isAbsolute(path)) return error.InvalidBundle;
    const status = try std.fs.path.join(arena, &.{ path, "state", id, "status" });
    Dir.accessAbsolute(io, status, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const raw = (libcrun.stateJson(arena, path, id) catch |err| {
        Dir.accessAbsolute(io, status, .{}) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        return err;
    }) orelse return null;
    const current = try std.json.parseFromSliceLeaky(State, arena, raw, .{ .ignore_unknown_fields = true });
    if (!mem.eql(u8, current.id, id) or !mem.eql(u8, current.bundle, path)) return error.ContainerIdentityMismatch;
    if (mem.eql(u8, current.status, "stopped")) return liveThreadGroup(io, arena, status, id, path);
    return current;
}

fn parseProcStartTime(stat_bytes: Bytes) ?u64 {
    std.debug.assert(stat_bytes.len <= 8192);
    const tail = (mem.cutScalarLast(u8, stat_bytes, ')') orelse return null)[1];
    var fields = mem.tokenizeAny(u8, tail, " \t\n");
    for (0..19) |_| _ = fields.next() orelse return null;
    const raw = fields.next() orelse return null;
    std.debug.assert(raw.len > 0);
    return std.fmt.parseInt(u64, raw, 10) catch null;
}

// crun reports "stopped" when PID 1's leader thread calls pthread_exit() even
// while worker threads keep the thread group alive. Verify via pidfd + start
// time so stop, kill and lease checks still track the live thread group.
fn liveThreadGroup(io: Io, arena: mem.Allocator, status_path: Bytes, id: Bytes, bundle_path: Bytes) !?State {
    std.debug.assert(validId(id));
    std.debug.assert(std.fs.path.isAbsolute(bundle_path));
    const SavedStatus = struct {
        pid: linux.pid_t = 0,
        @"process-start-time": ?u64 = null,
        bundle: ?Bytes = null,
    };
    const raw = Dir.cwd().readFileAlloc(io, status_path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const saved = std.json.parseFromSliceLeaky(SavedStatus, arena, raw, .{ .ignore_unknown_fields = true }) catch return null;
    if (saved.pid <= 1) return null;
    if (saved.bundle) |b| if (!mem.eql(u8, b, bundle_path)) return error.ContainerIdentityMismatch;
    const rc = linux.pidfd_open(saved.pid, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    if (try exited(fd, 0)) return null;
    if (saved.@"process-start-time") |expected| {
        var proc_path: [64]u8 = undefined;
        var stat_buf: [4096]u8 = undefined;
        const stat_path = try mem.print(&proc_path, "/proc/{d}/stat", .{saved.pid});
        const stat_raw = Dir.cwd().readFile(io, stat_path, &stat_buf) catch return null;
        if (try exited(fd, 0)) return null;
        if ((parseProcStartTime(stat_raw) orelse return null) != expected) return null;
    }
    return .{ .id = id, .pid = saved.pid, .bundle = bundle_path, .status = "running" };
}

pub fn hasWorkload(io: Io, arena: mem.Allocator, path: Bytes) !bool {
    return try state(io, arena, path) != null;
}

pub fn lockContainer(self: *Runtime, id: Bytes) !Io.File {
    return self.data.openFile(self.init.io, id, .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.WouldBlock => error.ContainerBusy,
        else => err,
    };
}

fn locked(self: *Runtime, id: Bytes) !bool {
    const owner = self.data.openFile(self.init.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false, // Older runtime-only records.
        else => return err,
    };
    defer owner.close(self.init.io);
    return !try owner.tryLock(self.init.io, .shared);
}

pub fn active(self: *Runtime, dir: Dir, id: Bytes) !bool {
    const file = try dir.openFile(self.init.io, "info.json", .{ .follow_symlinks = false });
    defer file.close(self.init.io);
    if (!try file.tryLock(self.init.io, .shared)) return true;
    const path = try std.fs.path.join(self.arena, &.{ self.path, id });
    if (try self.locked(id)) {
        const def = self.definition(id) catch |err| switch (err) {
            error.FileNotFound => return true, // A name is reserved during creation.
            else => return err,
        };
        if (!mem.eql(u8, def.bundle, path)) return error.ActiveInAnotherSession;
        return true;
    }
    return hasWorkload(self.init.io, self.arena, path);
}

// The directory guard serializes name reservations and removal. No guard is
// held while waiting for a workload or writing to the caller's terminal.
pub fn scan(self: *Runtime) ![]Entry {
    return self.candidates(null);
}

fn readEntry(self: *Runtime, id: Bytes, target: ?Bytes) !?Entry {
    const io = self.init.io;
    const dir = self.dir.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    var info = Info.read(self.init, dir) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (info.created_at_ms != 0) self.data.access(io, id, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            // An earlier session removed the definition.
            if (!try self.active(dir, id)) try self.dir.deleteTree(io, id);
            return null;
        },
        else => return err,
    };
    const new_name = self.data.readFileAlloc(io, try self.arena.print("{s}/name", .{id}), self.arena, .limited(63)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (new_name) |name| {
        if (!validName(name)) return error.InvalidContainerName;
        info.name = name;
    }
    // Name and prefix searches only need a liveness check for candidates.
    if (target) |key| {
        if (!mem.eql(u8, key, info.name orelse "") and !(key.len >= 4 and mem.startsWith(u8, id, key))) return null;
    }
    const live = try self.active(dir, id);
    return .{ .id = try self.arena.dupe(u8, id), .info = info, .active = live, .pid = if (live) try readPid(io, dir) else null };
}

fn candidates(self: *Runtime, target: ?Bytes) ![]Entry {
    const io = self.init.io;
    try self.restore();
    var entries: std.ArrayList(Entry) = .empty;
    var expired: std.ArrayList(Entry) = .empty;
    var it = self.dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory or !validId(item.name)) continue;
        const entry = try self.readEntry(item.name, target) orelse continue;
        const status_created = if (entry.info.auto_remove and !entry.active)
            (try self.readStatus(entry.id)).state == .created
        else
            false;
        const list_out = if (entry.info.auto_remove and !entry.active and !status_created) &expired else &entries;
        try list_out.append(self.arena, entry);
    }
    for (expired.items) |entry| try self.erase(entry.id, entry.info, false);
    return entries.items;
}

pub fn lookupLocked(self: *Runtime, target: Bytes) !Entry {
    if (!validName(target)) return error.InvalidContainerName;
    // A complete ID names a directory directly. Restore and validate it
    // under the same guard as a scan. Old names can also look like IDs.
    if (validId(target)) {
        try self.restoreOne(target);
        if (try self.readEntry(target, null)) |entry| {
            const status_created = if (entry.info.auto_remove and !entry.active)
                (try self.readStatus(entry.id)).state == .created
            else
                false;
            if (!entry.info.auto_remove or entry.active or status_created) return entry;
            try self.erase(entry.id, entry.info, false);
        }
    }
    var match: ?Entry = null;
    var ambiguous = false;
    for (try self.candidates(target)) |entry| {
        if (mem.eql(u8, target, entry.id) or mem.eql(u8, target, entry.info.name orelse "")) return entry;
        if (target.len >= 4 and mem.startsWith(u8, entry.id, target)) {
            if (match != null) ambiguous = true;
            match = entry;
        }
    }
    if (ambiguous) return error.AmbiguousContainer;
    return match orelse error.ContainerNotFound;
}

pub fn lookup(self: *Runtime, target: Bytes) !Entry {
    const lock = try self.guard();
    defer lock.close(self.init.io);
    return self.lookupLocked(target);
}

// A root opened by cp, commit or mount must outlive its users. Startup
// and removal check this lock under the same directory guard.
pub fn filesystem(self: *Runtime, id: Bytes) !Io.File {
    if (!validId(id)) return error.InvalidBundle;
    const path = try self.arena.print("{s}/filesystem.lock", .{id});
    return self.data.createFile(self.init.io, path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    }) catch |err| switch (err) {
        error.WouldBlock => error.FilesystemBusy,
        else => err,
    };
}

pub fn claim(self: *Runtime, target: Bytes) !Bundle {
    const io = self.init.io;
    const lock = try self.guard();
    defer lock.close(io);
    const entry = try self.lookupLocked(target);
    if (entry.active) return error.ContainerRunning;
    var def = self.definition(entry.id) catch |err| switch (err) {
        error.FileNotFound => return error.LegacyContainerNotRestartable,
        else => return err,
    };
    const dir = try self.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    const fs = try self.filesystem(entry.id);
    defer fs.close(io);
    const live = try self.lockContainer(entry.id);
    errdefer live.close(io);
    const path = try std.fs.path.join(self.arena, &.{ self.path, entry.id });
    if (!mem.eql(u8, def.bundle, path)) {
        if (try hasWorkload(io, self.arena, def.bundle)) return error.ActiveInAnotherSession;
        def.bundle = path;
        try files.write(self.init, self.data, try self.arena.print("{s}/definition.json", .{entry.id}), def);
    }
    try reset(io, dir, true);
    return .{ .dir = dir, .id = entry.id, .live = live, .info = entry.info, .path = path };
}

pub fn reset(io: Io, dir: Dir, manual: bool) !void {
    for ([_]Bytes{ "pid", "crun.log", "paused", "input", "winsize", "pasta.pid", "step.json" }) |file| {
        dir.deleteFile(io, file) catch |err| if (err != error.FileNotFound) return err;
    }
    if (manual) {
        for ([_]Bytes{ "runtime.log", "stop.request" }) |file| {
            dir.deleteFile(io, file) catch |err| if (err != error.FileNotFound) return err;
        }
    }
    try dir.deleteTree(io, "state");
}

pub fn rename(self: *Runtime, target: Bytes, name: Bytes) !u8 {
    if (!validName(name)) return error.InvalidContainerName;
    const id = blk: {
        const lock = try self.guard();
        defer lock.close(self.init.io);
        const entry = try self.lookupLocked(target);
        for (try self.scan()) |other| {
            if (mem.eql(u8, name, other.id) or mem.eql(u8, name, other.info.name orelse "")) return error.ContainerNameInUse;
        }
        try files.atomic(self.init.io, self.data, try self.arena.print("{s}/name", .{entry.id}), name);
        if (entry.active) try @import("links.zig").refresh(self, entry.id);
        break :blk entry.id;
    };
    events.record(self.init, id, name, "rename", null);
    return files.stdout(self.init, "{s}\n", .{id});
}

pub fn logs(self: *Runtime, target: Bytes, view: output.View) !u8 {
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
    try log.stream(io, view);
    return 0;
}

pub fn removeCommitted(self: *Runtime, id: Bytes, info: Info) !void {
    try self.remove(id, info, false);
}

fn remove(self: *Runtime, id: Bytes, info: Info, remove_volumes: bool) !void {
    const lock = try self.guard();
    defer lock.close(self.init.io);
    const dir = self.dir.openDir(self.init.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.init.io);
    if (try self.active(dir, id)) return error.ContainerRunning;
    try self.erase(id, info, remove_volumes);
}

// Wait for the launcher to observe the pid file before removing a short
// detached run. The supervisor still owns the persistent container lock.
pub fn finishTemporary(self: *Runtime, id: Bytes, info: Info) !void {
    const io = self.init.io;
    const startup = try Dir.cwd().openFile(io, ".", .{ .lock = .shared });
    defer startup.close(io);
    const lock = try self.guard();
    defer lock.close(io);
    const path = try std.fs.path.join(self.arena, &.{ self.path, id });
    if (!try hasWorkload(io, self.arena, path)) try self.erase(id, info, false);
}

fn erase(self: *Runtime, id: Bytes, info: Info, remove_volumes: bool) !void {
    const io = self.init.io;
    const dir = try self.dir.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const held = self.filesystem(id) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (held) |file| file.close(io);
    try @import("cgroups.zig").cleanup(self.init, dir, id);
    const fs_path = try self.arena.print("{s}/fs", .{id});
    if (self.data.access(io, fs_path, .{})) |_| {
        const stage = try self.arena.print(".remove-{s}", .{id});
        const dest = try self.arena.print("{s}/{s}", .{ id, stage });
        try self.data.renamePreserve(fs_path, self.data, dest, io);
        errdefer self.data.renamePreserve(dest, self.data, fs_path, io) catch {};
        var child = try std.process.spawn(io, .{ .argv = &.{ "/proc/self/exe", "__clean", id, stage }, .stdin = .ignore, .stdout = .ignore });
        if (!(try child.wait(self.init.io)).success()) return error.WritableLayerCleanupFailed;
    } else |err| if (err != error.FileNotFound) return err;
    const mounts = if (info.auto_remove or remove_volumes) blk: {
        const def = self.definition(id) catch |err| switch (err) {
            error.FileNotFound => break :blk @as([]const volumes.Mount, &.{}),
            else => return err,
        };
        break :blk def.spec.mounts;
    } else &.{};
    try self.data.deleteTree(self.init.io, id);
    try volumes.release(self, mounts);
    if (info.image != null) {
        const path = try std.fs.path.join(self.arena, &.{ self.path, id });
        unpacked.release(self.init, path) catch |err| switch (err) {
            error.MissingHome, error.FileNotFound, error.WouldBlock => {},
            else => std.debug.print("zctr: cleaning image lease for {s}: {s}\n", .{ id, @errorName(err) }),
        };
    }
    try self.dir.deleteTree(self.init.io, id);
    events.record(self.init, id, info.name, "remove", null);
}

const Listing = @import("listing.zig");
const ContainerRow = struct {
    id: Bytes,
    name: ?Bytes,
    image: ?Bytes,
    status: Bytes,
    pid: ?linux.pid_t,
    exit_code: ?u8,
    created_at_ms: i64,

    fn less(view: Listing, a: ContainerRow, b: ContainerRow) bool {
        const ids = mem.order(u8, a.id, b.id);
        const order = switch (view.sort) {
            .name => mem.order(u8, a.name orelse "", b.name orelse ""),
            .image => mem.order(u8, a.image orelse "", b.image orelse ""),
            .created => std.math.order(a.created_at_ms, b.created_at_ms),
            .status => mem.order(u8, a.status, b.status),
            else => ids,
        };
        return view.before(order, ids);
    }
};

pub fn list(self: *Runtime, view: Listing) !u8 {
    const ListRow = struct {
        row: ContainerRow,
        labels: []const Bytes,
        ports: []const @import("network.zig").Port,

        fn less(v: Listing, a: @This(), b: @This()) bool {
            return ContainerRow.less(v, a.row, b.row);
        }
    };
    const entries = blk: {
        const lock = try self.guard();
        defer lock.close(self.init.io);
        break :blk try self.scan();
    };
    var rows: std.ArrayList(ListRow) = .empty;
    const load_def = view.needsLabels() or view.needsPorts();
    for (entries) |entry| {
        if ((!view.all and !entry.active) or !view.matches(.id, entry.id) or
            !view.matches(.name, entry.info.name orelse "") or !view.matches(.image, entry.info.image orelse "--rootfs")) continue;
        const status = try self.readStatus(entry.id);
        const paused = entry.active and if (self.dir.access(self.init.io, try self.arena.print("{s}/paused", .{entry.id}), .{})) |_| true else |_| false;
        const label = @import("control.zig").stateName(entry, status, paused);
        if (!view.matches(.status, label)) continue;
        var labels: []const Bytes = &.{};
        var ports: []const @import("network.zig").Port = &.{};
        if (load_def) {
            const def = self.definition(entry.id) catch |err| switch (err) {
                error.FileNotFound => if (view.hasLabelFilter()) continue else null,
                else => return err,
            };
            if (def) |d| {
                labels = d.spec.labels;
                ports = d.spec.ports;
            }
            if (view.hasLabelFilter() and !view.matchesLabels(labels)) continue;
        }
        try rows.append(self.arena, .{
            .row = .{
                .id = entry.id,
                .name = entry.info.name,
                .image = entry.info.image,
                .status = label,
                .pid = entry.pid,
                .exit_code = status.exit_code,
                .created_at_ms = entry.info.created_at_ms,
            },
            .labels = labels,
            .ports = ports,
        });
    }
    mem.sortUnstable(ListRow, rows.items, view, ListRow.less);
    if (view.format == .json) {
        const json_rows = try self.arena.alloc(ContainerRow, rows.items.len);
        for (rows.items, 0..) |item, idx| json_rows[idx] = item.row;
        return files.json(self.init, json_rows);
    }
    var table = Io.Writer.Allocating.init(self.arena);
    if (view.format == .table) try table.writer.writeAll("CONTAINER ID\tNAME\tIMAGE\tSTATUS\tPID\n");
    for (rows.items) |item| {
        const row = item.row;
        if (view.format == .quiet) {
            try table.writer.print("{s}\n", .{row.id});
            continue;
        }
        if (view.format == .template) {
            try view.renderContainer(self.arena, &table.writer, .{
                .id = row.id,
                .name = row.name,
                .image = row.image,
                .status = row.status,
                .labels = item.labels,
                .ports = item.ports,
            });
            try table.writer.writeByte('\n');
            continue;
        }
        // Preserve the original table's exited label for a manual stop.
        const label = if (mem.eql(u8, row.status, "stopped") and view.filters.items.len == 0) "exited" else row.status;
        try table.writer.print("{s}\t{s}\t{s}\t{s}\t", .{ row.id, row.name orelse "-", row.image orelse "--rootfs", label });
        if (row.pid) |pid| try table.writer.print("{d}\n", .{pid}) else try table.writer.writeAll("-\n");
    }
    try Io.File.stdout().writeStreamingAll(self.init.io, table.written());
    return 0;
}

// libcrun keeps state files under <bundle>/state.
pub fn stateRoot(arena: mem.Allocator, path: Bytes) !Bytes {
    return std.fs.path.join(arena, &.{ path, "state" });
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

pub const Action = union(enum) { stop: ?u16, remove: struct { force: bool, volumes: bool = false } };

pub fn control(self: *Runtime, target: Bytes, action: Action) !u8 {
    const entry = blk: {
        const lock = try self.guard();
        defer lock.close(self.init.io);
        break :blk try self.lookupLocked(target);
    };
    if (entry.active) {
        const timeout = switch (action) {
            .stop => |seconds| seconds orelse entry.info.stop_timeout,
            .remove => |rm| if (rm.force) @as(u16, 0) else return error.ContainerRunning,
        };
        try self.stop(entry, timeout);
    }
    const rm_vols = switch (action) {
        .remove => |rm| rm.volumes,
        .stop => false,
    };
    if (action == .remove or entry.info.auto_remove) try self.remove(entry.id, entry.info, rm_vols);
    try Io.File.stdout().writeStreamingAll(self.init.io, try self.arena.print("{s}\n", .{entry.id}));
    return 0;
}

pub fn stop(self: *Runtime, entry: Entry, seconds: u16) !void {
    const io = self.init.io;
    const dir = try self.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    try files.atomic(io, dir, "stop.request", "");
    const pid = entry.pid orelse blk: {
        for (0..500) |_| {
            if (!try self.active(dir, entry.id)) return;
            if (try readPid(io, dir)) |pid| break :blk pid;
            try Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        return error.ContainerStarting;
    };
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
    if (current.pid != pid or (!mem.eql(u8, current.status, "running") and !mem.eql(u8, current.status, "paused"))) return error.ContainerIdentityMismatch;
    const pause_file = try self.arena.print("{s}/paused", .{entry.id});
    if (self.dir.access(self.init.io, pause_file, .{})) |_| {
        try @import("cgroups.zig").freeze(self, entry.id, false);
        try self.dir.deleteFile(self.init.io, pause_file);
    } else |err| if (err != error.FileNotFound) return err;
    if (seconds != 0) try send(fd, @fromBackingInt(@intCast(entry.info.stop_signal)));
    const stop_kill_timeout_ms: i32 = 10_000;
    if (seconds == 0 or !try exited(fd, @as(i32, seconds) * 1000)) {
        try send(fd, .KILL);
        if (!try exited(fd, stop_kill_timeout_ms)) return error.ContainerStopTimeout;
    }
    try self.waitIdle(entry.id);
}

pub fn send(fd: linux.fd_t, signal: linux.SIG) !void {
    switch (linux.errno(linux.pidfd_send_signal(fd, signal, null, 0))) {
        .SUCCESS, .SRCH => {},
        else => return error.ContainerSignalFailed,
    }
}

pub fn exited(fd: linux.fd_t, timeout: i32) !bool {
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
pub fn waitIdle(self: *Runtime, id: Bytes) !void {
    const dir = self.dir.openDir(self.init.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.init.io);
    const stop_idle_timeout_ms: i64 = 10_000;
    const start = Io.Clock.awake.now(self.init.io);
    while (self.active(dir, id) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    }) {
        if (start.durationTo(Io.Clock.awake.now(self.init.io)).toMilliseconds() >= stop_idle_timeout_ms) return error.ContainerStopTimeout;
        try Io.sleep(self.init.io, .fromMilliseconds(5), .awake);
    }
}
