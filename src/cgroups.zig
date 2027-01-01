//! Create a private subtree below an existing user delegation. The parent
//! survives crun deleting the workload leaf so final OOM counters remain
//! readable. Never change controllers on a directory owned by the session.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const linux = std.os.linux;
const files = @import("files.zig");
const Options = @import("options.zig");
const Runtime = @import("containers.zig");
const eq = Options.eq;
const Bytes = []const u8;
const Page = std.heap.pageSize;
const Tree = @import("tree.zig");

pub const Limit = struct {
    type: Bytes,
    soft: u64,
    hard: u64,

    pub fn parse(arena: mem.Allocator, raw: Bytes) !Limit {
        const pair = mem.cutScalar(u8, raw, '=') orelse return error.InvalidUlimit;
        const label = try std.ascii.allocUpperString(arena, pair[0]);
        const supported = [_]Bytes{ "AS", "CORE", "CPU", "DATA", "FSIZE", "LOCKS", "MEMLOCK", "MSGQUEUE", "NICE", "NOFILE", "NPROC", "RSS", "RTPRIO", "RTTIME", "SIGPENDING", "STACK" };
        for (supported) |k| {
            if (eq(label, k)) break;
        } else return error.InvalidUlimit;
        const bounds = mem.cutScalar(u8, pair[1], ':');
        const soft = try limit(if (bounds) |b| b[0] else pair[1]);
        const hard = if (bounds) |b| try limit(b[1]) else soft;
        if (soft > hard) return error.InvalidUlimit;
        return .{ .type = try arena.print("RLIMIT_{s}", .{label}), .soft = soft, .hard = hard };
    }

    fn limit(raw: Bytes) !u64 {
        if (eq(raw, "unlimited") or eq(raw, "-1")) return std.math.maxInt(u64);
        return std.fmt.parseInt(u64, raw, 10) catch return error.InvalidUlimit;
    }
};

pub const Limits = struct {
    memory: ?u64 = null,
    memory_swap: ?i64 = null,
    cpu_quota: ?u64 = null,
    cpu_shares: ?u32 = null,
    cpuset: ?Bytes = null,
    cpuset_mems: ?Bytes = null,
    pids: ?u32 = null,

    pub fn requested(self: Limits) bool {
        return self.memory != null or self.memory_swap != null or self.cpu_quota != null or
            self.cpu_shares != null or self.cpuset != null or self.cpuset_mems != null or self.pids != null;
    }

    pub fn parse(self: *Limits, arena: mem.Allocator, args: []const Bytes, pos: *usize) !bool {
        if (try Options.value(args, pos, "--memory") orelse try Options.value(args, pos, "-m")) |v| {
            self.memory = try bytes(v);
        } else if (try Options.value(args, pos, "--memory-swap")) |v| {
            self.memory_swap = if (eq(v, "-1")) -1 else @intCast(try bytes(v));
        } else if (try Options.value(args, pos, "--cpus")) |v| {
            const f = std.fmt.parseFloat(f64, v) catch return error.InvalidCpuLimit;
            if (!std.math.isFinite(f) or f < 0.01 or f > 1000000) return error.InvalidCpuLimit;
            self.cpu_quota = @intFromFloat(@round(f * 100000));
        } else if (try Options.value(args, pos, "--cpu-shares")) |v| {
            const n = std.fmt.parseInt(u32, v, 10) catch return error.InvalidCpuShares;
            if (n < 2 or n > 262144) return error.InvalidCpuShares;
            self.cpu_shares = n;
        } else if (try Options.value(args, pos, "--cpuset-cpus")) |v| {
            self.cpuset = try parseList(arena, v);
        } else if (try Options.value(args, pos, "--cpuset-mems")) |v| {
            self.cpuset_mems = try parseList(arena, v);
        } else if (try Options.value(args, pos, "--pids-limit")) |v| {
            const n = std.fmt.parseInt(u32, v, 10) catch return error.InvalidPidsLimit;
            if (n == 0) return error.InvalidPidsLimit;
            self.pids = n;
        } else return false;
        return true;
    }

    fn bytes(raw: Bytes) !u64 {
        const n = @import("logs.zig").Config.parseSize(raw) catch return error.InvalidMemoryLimit;
        if (n == 0 or n > std.math.maxInt(i64) - 65536) return error.InvalidMemoryLimit;
        return std.mem.alignForward(u64, n, Page());
    }

    pub fn validate(self: Limits) !void {
        if (self.memory_swap) |total| {
            const ram = self.memory orelse return error.MemorySwapRequiresMemory;
            if (total != -1 and total < ram) return error.InvalidSwapLimit;
        }
    }

    fn apply(self: Limits, init: std.process.Init, dir: Dir) !void {
        try self.applyIo(init.arena.allocator(), init.io, dir);
    }

    fn applyIo(self: Limits, arena: mem.Allocator, io: Io, dir: Dir) !void {
        if (self.memory) |bytes_max| try set(io, dir, "memory.max", try arena.print("{d}", .{bytes_max}));
        if (self.memory_swap) |total| {
            const value = if (total == -1) "max" else try arena.print("{d}", .{@as(u64, @intCast(total)) - self.memory.?});
            try set(io, dir, "memory.swap.max", value);
        }
        if (self.cpu_quota) |quota| try set(io, dir, "cpu.max", try arena.print("{d} 100000", .{quota}));
        if (self.cpu_shares) |shares| try set(io, dir, "cpu.weight", try arena.print("{d}", .{1 + @as(u64, shares - 2) * 9999 / 262142}));
        if (self.cpuset) |cores| {
            try set(io, dir, "cpuset.cpus", cores);
            var buf: [8192]u8 = undefined;
            if (!eq(try read(io, dir, "cpuset.cpus.effective", &buf), cores)) return error.CpuSetNotEffective;
        }
        if (self.cpuset_mems) |nodes| {
            try set(io, dir, "cpuset.mems", nodes);
            var buf: [8192]u8 = undefined;
            if (!eq(try read(io, dir, "cpuset.mems.effective", &buf), nodes)) return error.CpuSetNotEffective;
        }
        if (self.pids) |pids| try set(io, dir, "pids.max", try arena.print("{d}", .{pids}));
    }
};

const set_capacity: u32 = 4096;

// Linux cgroup v2 rewrites cpuset.cpus and cpuset.mems into canonical sorted
// ranges (for example, "0,1" becomes "0-1"). Normalize upfront so read-back
// verification matches kernel output while rejecting malformed ranges early.
pub fn parseList(arena: mem.Allocator, raw: Bytes) !Bytes {
    std.debug.assert(set_capacity == 4096);
    if (raw.len == 0 or raw.len > 4096 or mem.findNone(u8, raw, "0123456789,-") != null) return error.InvalidCpuSet;
    var bits: std.StaticBitSet(set_capacity) = .empty;
    var parts = mem.splitScalar(u8, raw, ',');
    var segments: u32 = 0;
    while (parts.next()) |part| : (segments += 1) {
        if (part.len == 0 or segments >= set_capacity) return error.InvalidCpuSet;
        const range = mem.cutScalar(u8, part, '-');
        const first = std.fmt.parseInt(u16, if (range) |r| r[0] else part, 10) catch return error.InvalidCpuSet;
        const last = if (range) |r| (std.fmt.parseInt(u16, r[1], 10) catch return error.InvalidCpuSet) else first;
        if (first > last or last >= set_capacity) return error.InvalidCpuSet;
        bits.setRangeValue(.{ .start = first, .end = @as(usize, last) + 1 }, true);
    }
    var out = Io.Writer.Allocating.init(arena);
    var index: u32 = 0;
    while (index < set_capacity) {
        if (!bits.isSet(index)) {
            index += 1;
            continue;
        }
        var end = index;
        while (end + 1 < set_capacity and bits.isSet(end + 1)) : (end += 1) {}
        if (out.written().len > 0) try out.writer.writeByte(',');
        if (index == end) {
            try out.writer.print("{d}", .{index});
        } else {
            try out.writer.print("{d}-{d}", .{ index, end });
        }
        index = end + 1;
    }
    std.debug.assert(out.written().len > 0);
    return out.written();
}

fn read(io: Io, dir: Dir, name: Bytes, buf: []u8) !Bytes {
    const f = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer f.close(io);
    const n = try f.readPositionalAll(io, buf, 0);
    if (n == buf.len) return error.CgroupValueTooLong;
    return mem.trim(u8, buf[0..n], " \t\n");
}

fn write(io: Io, dir: Dir, name: Bytes, data: Bytes) !void {
    const file = try dir.openFile(io, name, .{ .mode = .write_only, .follow_symlinks = false });
    defer file.close(io);
    var written: usize = 0;
    while (written < data.len) {
        const rc = linux.write(file.handle, data[written..].ptr, data.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ShortCgroupWrite;
                written += rc;
            },
            .INTR => continue,
            .INVAL, .RANGE => return error.InvalidCgroupValue,
            .BUSY => return error.CgroupBusy,
            .ACCES, .PERM => return error.AccessDenied,
            else => return error.CgroupWriteFailed,
        }
    }
}

fn set(io: Io, dir: Dir, name: Bytes, data: Bytes) !void {
    write(io, dir, name, data) catch |err| {
        std.debug.print("zctr: cannot apply {s} ({s})\n", .{ name, @errorName(err) });
        return error.CgroupLimitUnavailable;
    };
    var buf: [8192]u8 = undefined;
    if (!eq(try read(io, dir, name, &buf), data)) return error.CgroupLimitNotApplied;
}

fn counter(data: Bytes, key: Bytes) !u64 {
    var lines = mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const fields = mem.cutScalar(u8, line, ' ') orelse continue;
        if (eq(fields[0], key)) return std.fmt.parseInt(u64, fields[1], 10);
    }
    return error.CgroupCounterUnavailable;
}

const root = "/sys/fs/cgroup";

pub fn isV2(io: Io) bool {
    Dir.accessAbsolute(io, root ++ "/cgroup.controllers", .{}) catch return false;
    return true;
}

pub fn delegatedControllers(init: std.process.Init, parent: Bytes) ![]const Bytes {
    const dir = Dir.cwd().openDir(init.io, parent, .{ .follow_symlinks = false }) catch return &.{};
    defer dir.close(init.io);
    var buf: [4096]u8 = undefined;
    const raw = read(init.io, dir, "cgroup.controllers", &buf) catch return &.{};
    const arena = init.arena.allocator();
    var list: std.ArrayList(Bytes) = .empty;
    var it = mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |name| {
        if (list.items.len >= 64) break;
        try list.append(arena, try arena.dupe(u8, name));
    }
    return list.items;
}

pub fn hasController(list: []const Bytes, name: Bytes) bool {
    for (list) |item| {
        if (eq(item, name)) return true;
    }
    return false;
}

pub fn delegated(init: std.process.Init) !?Bytes {
    const arena = init.arena.allocator();
    const io = init.io;
    var buf: [16384]u8 = undefined;
    const data = read(io, .cwd(), "/proc/self/cgroup", &buf) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileNotFound => return null,
        else => return err,
    };
    const path = mem.cutPrefix(u8, mem.trim(u8, data, "\n"), "0::") orelse return null;
    const parent = std.fs.path.dirname(path) orelse return null;
    if (eq(parent, "/")) return null;
    files.absolute(parent) catch return null;
    const full = try arena.print("{s}{s}", .{ root, parent });
    const st = Tree.stat(.cwd(), full) catch return null;
    if (st.uid != linux.getuid()) return null;
    Dir.accessAbsolute(io, try arena.print("{s}/cgroup.subtree_control", .{full}), .{ .write = true }) catch return null;
    return full;
}

pub const Group = struct {
    path: Bytes,
    dir: Dir,
    io: Io,

    pub fn setup(init: std.process.Init, id: Bytes, limits: Limits) !?Group {
        const parent = try delegated(init) orelse {
            if (limits.requested()) return error.CgroupDelegationUnavailable;
            return null;
        };
        const arena = init.arena.allocator();
        const io = init.io;
        const path = try arena.print("{s}/zctr-{s}", .{ parent, id });
        try cleanupAt(init, .cwd(), id, path);
        Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| {
            if (limits.requested()) return error.CgroupDelegationUnavailable;
            if (err == error.PathAlreadyExists) return error.CgroupBusy;
            return null;
        };
        errdefer Dir.cwd().deleteDir(io, path) catch {};
        const dir = try Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        var buf: [8192]u8 = undefined;
        const available = try read(io, dir, "cgroup.controllers", &buf);
        var controls = Io.Writer.Allocating.init(arena);
        inline for (.{ "cpu", "memory", "pids", "cpuset", "io" }) |name| {
            var it = mem.tokenizeScalar(u8, available, ' ');
            const exists = while (it.next()) |item| {
                if (eq(item, name)) break true;
            } else false;
            if (exists) {
                try controls.writer.print("+{s} ", .{name});
            } else if (eq(name, "cpuset") and (limits.cpuset != null or limits.cpuset_mems != null)) return error.CpuSetControllerNotDelegated else if (eq(name, "cpu") and (limits.cpu_shares != null or limits.cpu_quota != null)) return error.CpuControllerNotDelegated else if (eq(name, "memory") and limits.memory != null) return error.MemoryControllerNotDelegated else if (eq(name, "pids") and limits.pids != null) return error.PidsControllerNotDelegated;
        }
        if (controls.written().len > 0) try write(io, dir, "cgroup.subtree_control", mem.trimEnd(u8, controls.written(), " "));
        try dir.createDir(io, "payload", .fromMode(0o755));
        errdefer dir.deleteDir(io, "payload") catch {};
        const child = try dir.openDir(io, "payload", .{ .follow_symlinks = false });
        defer child.close(io);
        try limits.apply(init, child);
        try files.atomic(io, .cwd(), "cgroup", path);
        return .{ .path = path, .dir = dir, .io = io };
    }

    pub fn close(self: Group) void {
        var buf: [512]u8 = undefined;
        const events = read(self.io, self.dir, "cgroup.events", &buf) catch "";
        if (events.len > 0 and (counter(events, "populated") catch 1) == 0) {
            prunePayload(self.io, self.dir) catch {};
        }
        self.dir.close(self.io);
        Dir.cwd().deleteDir(self.io, self.path) catch {};
    }

    pub fn oom(self: Group) bool {
        var buf: [1024]u8 = undefined;
        const data = read(self.io, self.dir, "memory.events", &buf) catch return false;
        return (counter(data, "oom_kill") catch 0) > 0;
    }
};

pub fn restoreOwner(group_path: Bytes) void {
    var payload_buf: [Dir.max_path_bytes]u8 = undefined;
    const payload = std.fmt.bufPrint(payload_buf[0 .. payload_buf.len - 1], "{s}/payload", .{group_path}) catch return;
    payload_buf[payload.len] = 0;
    _ = linux.fchownat(linux.AT.FDCWD, payload_buf[0..payload.len :0].ptr, 0, 0, linux.AT.SYMLINK_NOFOLLOW);
    for ([_]Bytes{ "cgroup.procs", "cgroup.threads" }) |name| {
        var file_buf: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(file_buf[0 .. file_buf.len - 1], "{s}/payload/{s}", .{ group_path, name }) catch continue;
        file_buf[path.len] = 0;
        _ = linux.fchownat(linux.AT.FDCWD, file_buf[0..path.len :0].ptr, 0, 0, linux.AT.SYMLINK_NOFOLLOW);
    }
}

pub fn recorded(init: std.process.Init, dir: Dir, id: Bytes) !?Bytes {
    const arena = init.arena.allocator();
    const data = dir.readFileAlloc(init.io, "cgroup", arena, .limited(Dir.max_path_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    try files.absolute(data);
    if (!mem.startsWith(u8, data, root ++ "/") or !eq(std.fs.path.basename(data), try arena.print("zctr-{s}", .{id}))) return error.InvalidCgroup;
    return data;
}

pub fn cleanup(init: std.process.Init, bundle: Dir, id: Bytes) !void {
    try cleanupAt(init, bundle, id, null);
}

const max_cgroup_dirs: usize = 4096;
const max_cgroup_depth: u16 = 64;

const CgroupWalkItem = struct {
    rel: Bytes,
    depth: u16,
};

fn listPayloadSubdirs(arena: mem.Allocator, io: Io, payload_dir: Dir) ![]const Bytes {
    var queue: std.ArrayList(CgroupWalkItem) = .empty;
    var subdirs: std.ArrayList(Bytes) = .empty;
    try queue.append(arena, .{ .rel = ".", .depth = 0 });
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const current = queue.items[head];
        std.debug.assert(current.depth <= max_cgroup_depth);
        if (current.depth >= max_cgroup_depth) return error.CgroupTooDeep;
        const dir = payload_dir.openDir(io, current.rel, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (subdirs.items.len >= max_cgroup_dirs) return error.TooManyCgroups;
            const child_rel = if (eq(current.rel, "."))
                try arena.dupe(u8, entry.name)
            else
                try arena.print("{s}/{s}", .{ current.rel, entry.name });
            try subdirs.append(arena, child_rel);
            try queue.append(arena, .{ .rel = child_rel, .depth = current.depth + 1 });
        }
    }
    return subdirs.items;
}

fn prunePayload(io: Io, parent_dir: Dir) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const payload_dir = parent_dir.openDir(io, "payload", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer payload_dir.close(io);
    const subdirs = try listPayloadSubdirs(arena, io, payload_dir);
    var idx: usize = subdirs.len;
    while (idx > 0) {
        idx -= 1;
        payload_dir.deleteDir(io, subdirs[idx]) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    parent_dir.deleteDir(io, "payload") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn collectPayloadPids(arena: mem.Allocator, io: Io, payload_dir: Dir) ![]const i32 {
    const subdirs = try listPayloadSubdirs(arena, io, payload_dir);
    var pids: std.ArrayList(i32) = .empty;
    var index: usize = 0;
    const total = subdirs.len + 1;
    while (index < total) : (index += 1) {
        const rel: Bytes = if (index == 0) "." else subdirs[index - 1];
        const procs_path = if (eq(rel, ".")) "cgroup.procs" else try arena.print("{s}/cgroup.procs", .{rel});
        const procfile = payload_dir.openFile(io, procs_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer procfile.close(io);
        var reader = procfile.readerStreaming(io, &.{});
        const data = reader.interface.allocRemaining(arena, .limited(4 * 1024 * 1024)) catch continue;
        var lines = mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const pid = std.fmt.parseInt(i32, raw, 10) catch continue;
            if (pid > 0) try pids.append(arena, pid);
        }
    }
    std.debug.assert(total >= 1);
    return pids.items;
}

fn cleanupAt(init: std.process.Init, bundle: Dir, id: Bytes, expected: ?Bytes) !void {
    if (!Runtime.validId(id)) return error.InvalidCgroup;
    const saved = try recorded(init, bundle, id);
    // The supervisor and the runtime directory may both be gone. Recover
    // only this ID's empty, private subtree in the current user delegation.
    const path = saved orelse expected orelse blk: {
        const parent = try delegated(init) orelse return;
        break :blk try init.arena.allocator().print("{s}/zctr-{s}", .{ parent, id });
    };
    const io = init.io;
    if (Dir.cwd().openDir(io, path, .{ .follow_symlinks = false })) |dir| {
        defer dir.close(io);
        try files.checkPrivate(dir);
        var buf: [512]u8 = undefined;
        if (try counter(try read(io, dir, "cgroup.events", &buf), "populated") != 0) return error.CgroupBusy;
        prunePayload(io, dir) catch return error.CgroupBusy;
        try Dir.cwd().deleteDir(io, path);
    } else |err| if (err != error.FileNotFound) return err;
    if (saved != null) try bundle.deleteFile(io, "cgroup");
}

pub fn groupPath(runtime: *Runtime, id: Bytes) !Bytes {
    const io = runtime.init.io;
    const dir = try runtime.dir.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    return try recorded(runtime.init, dir, id) orelse error.CgroupDelegationUnavailable;
}

pub fn freeze(runtime: *Runtime, id: Bytes, stop: bool) !void {
    const io = runtime.init.io;
    const path = try groupPath(runtime, id);
    const dir = try Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    try set(io, dir, "cgroup.freeze", if (stop) "1" else "0");
    errdefer write(io, dir, "cgroup.freeze", "0") catch {};
    const start = Io.Clock.awake.now(io);
    while (true) {
        var buf: [1024]u8 = undefined;
        const frozen = try counter(try read(io, dir, "cgroup.events", &buf), "frozen");
        if (frozen == @intFromBool(stop)) break;
        if (start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() > 2000) return error.FreezeTimeout;
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }
}

pub fn show(init: std.process.Init, args: []const Bytes, top: bool) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    var json = false;
    var target: ?Bytes = null;
    for (args) |arg| {
        if (eq(arg, "--json")) json = true else if (!top and eq(arg, "--no-stream")) continue else if (target == null) target = arg else return error.Usage;
    }
    const entry = try runtime.lookup(target orelse return error.Usage);
    if (!entry.active or entry.pid == null) return error.ContainerNotRunning;
    const path = try groupPath(&runtime, entry.id);
    const dir = try Dir.cwd().openDir(io, try arena.print("{s}/payload", .{path}), .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const pid_list = try collectPayloadPids(arena, io, dir);
    var found = false;
    const Process = struct { pid: i32, command: Bytes };
    var processes: std.ArrayList(Process) = .empty;
    for (pid_list) |pid| {
        if (pid == entry.pid.?) found = true;
        if (!top) continue;
        var comm: [256]u8 = undefined;
        const command = try arena.dupe(u8, read(io, .cwd(), try arena.print("/proc/{d}/comm", .{pid}), &comm) catch continue);
        try processes.append(arena, .{ .pid = pid, .command = mem.trim(u8, command, "\n") });
    }
    if (!found) return error.CgroupMembershipMismatch;
    if (top) {
        if (json) return files.json(init, processes.items);
        _ = try files.stdout(init, "PID\tCOMMAND\n", .{});
        for (processes.items) |p| _ = try files.stdout(init, "{d}\t{s}\n", .{ p.pid, p.command });
        return 0;
    }
    var buf: [4096]u8 = undefined;
    const stats = .{
        .id = entry.id,
        .name = entry.info.name,
        .cgroup = path,
        .cpu_usec = try counter(try read(io, dir, "cpu.stat", &buf), "usage_usec"),
        .memory_bytes = try std.fmt.parseInt(u64, try read(io, dir, "memory.current", &buf), 10),
        .pids = try std.fmt.parseInt(u64, try read(io, dir, "pids.current", &buf), 10),
        .oom_kills = try counter(try read(io, dir, "memory.events", &buf), "oom_kill"),
    };
    if (json) return files.json(init, stats);
    return files.stdout(init, "CONTAINER\tCPU US\tMEMORY BYTES\tPIDS\tOOM KILLS\n{s}\t{d}\t{d}\t{d}\t{d}\n", .{ stats.name orelse stats.id, stats.cpu_usec, stats.memory_bytes, stats.pids, stats.oom_kills });
}

test "cpuset list normalization, bounds and effective readback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("0", try parseList(arena, "0-0"));
    try std.testing.expectEqualStrings("0-2,4", try parseList(arena, "4,0,1-2"));
    try std.testing.expectEqualStrings("0-1,4095", try parseList(arena, "4095,1,0"));
    for ([_]Bytes{ "", ",", "0,", ",0", "0,,1", "3-1", "0-1-2", "4096", "cpu0", "+0", "-0", "1_2" }) |bad| {
        try std.testing.expectError(error.InvalidCpuSet, parseList(arena, bad));
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    inline for (.{
        .{ "memory.max", "" },
        .{ "memory.swap.max", "" },
        .{ "cpu.max", "" },
        .{ "cpu.weight", "" },
        .{ "cpuset.cpus", "" },
        .{ "cpuset.cpus.effective", "0-1" },
        .{ "cpuset.mems", "" },
        .{ "cpuset.mems.effective", "0" },
        .{ "pids.max", "" },
    }) |entry| {
        const f = try tmp.dir.createFile(io, entry[0], .{});
        defer f.close(io);
        try f.writeStreamingAll(io, entry[1]);
    }
    var limits: Limits = .{};
    const argv = [_]Bytes{ "--memory=256m", "--memory-swap=384m", "--cpus=0.5", "--cpu-shares=1024", "--cpuset-cpus=1,0", "--cpuset-mems=0-0", "--pids-limit=128" };
    var pos: usize = 0;
    while (pos < argv.len) : (pos += 1) try std.testing.expect(try limits.parse(arena, &argv, &pos));
    try limits.validate();
    try limits.applyIo(arena, io, tmp.dir);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("0-1", try read(io, tmp.dir, "cpuset.cpus", &buf));
    try std.testing.expectEqualStrings("0", try read(io, tmp.dir, "cpuset.mems", &buf));
    const eff = try tmp.dir.createFile(io, "cpuset.cpus.effective", .{});
    defer eff.close(io);
    try eff.writeStreamingAll(io, "0");
    try std.testing.expectError(error.CpuSetNotEffective, limits.applyIo(arena, io, tmp.dir));
}
