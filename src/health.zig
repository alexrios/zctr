//! Probes share exec's user, environment and working directory. A single
//! optional timer process exits with its supervisor or the pinned workload.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const mem = std.mem;
const Runtime = @import("containers.zig");
const engine = @import("engine.zig");
const files = @import("files.zig");
const events = @import("events.zig");
const eq = @import("options.zig").eq;

pub const Status = struct {
    status: enum { starting, healthy, unhealthy } = .starting,
    failing_streak: u32 = 0,
    checked_at_ms: ?i64 = null,
    exit_code: ?u8 = null,
    timed_out: bool = false,
};

pub fn read(runtime: *Runtime, id: Bytes) !Status {
    return files.read(runtime.init, runtime.data, try runtime.arena.print("{s}/health.json", .{id}), Status) catch |err| switch (err) {
        error.FileNotFound => .{},
        else => return err,
    };
}

fn write(runtime: *Runtime, id: Bytes, status: Status) !void {
    std.debug.assert(Runtime.validId(id));
    if (status.exit_code == @as(?u8, 0)) std.debug.assert(status.failing_streak == 0);
    const path = try runtime.arena.print("{s}/health.json", .{id});
    files.write(runtime.init, runtime.data, path, status) catch |err| switch (err) {
        error.FileNotFound => return error.ContainerNotRunning,
        else => return err,
    };
}

pub fn start(runtime: *Runtime, id: Bytes) !std.process.Child {
    try write(runtime, id, .{});
    return std.process.spawn(runtime.init.io, .{
        .argv = &.{ "/proc/self/exe", "__health", try runtime.arena.print("{d}", .{linux.getpid()}) },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
}

fn pidfd(pid: linux.pid_t) !linux.fd_t {
    std.debug.assert(pid > 0);
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {
            const fd: linux.fd_t = @intCast(rc);
            std.debug.assert(fd >= 0);
            return fd;
        },
        .SRCH => return error.ProcessNotFound,
        else => return error.PidfdUnavailable,
    }
}

const task_scan_max: u32 = 65_536;

fn stopping(io: Io, dir: Dir) !bool {
    std.debug.assert(dir.handle != -1);
    std.debug.assert(dir.handle >= 0 or dir.handle == std.posix.AT.FDCWD);
    if (dir.access(io, "stop.request", .{})) |_| {
        return true;
    } else |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    }
}

// Linux clears a dying init's namespaces in switch_task_namespaces() before
// put_nsproxy() tears down mounts and before exit_notify() sets EXIT_ZOMBIE.
// Check for any live thread namespace so shutdown never records a failed probe.
fn hasLiveNamespace(io: Io, pid: linux.pid_t) !bool {
    std.debug.assert(pid > 0);
    std.debug.assert(task_scan_max == 65_536);
    var path_buf: [64]u8 = undefined;
    const leader_ns = try mem.print(&path_buf, "/proc/{d}/ns/mnt", .{pid});
    if (Dir.accessAbsolute(io, leader_ns, .{ .follow_symlinks = true })) |_| return true else |_| {}
    const tasks_path = try mem.print(&path_buf, "/proc/{d}/task", .{pid});
    var tasks = Dir.cwd().openDir(io, tasks_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer tasks.close(io);
    var it = tasks.iterate();
    var checked: u32 = 0;
    while (checked < task_scan_max) : (checked += 1) {
        const entry = (it.next(io) catch return false) orelse break;
        if (entry.kind != .directory) continue;
        var sub_buf: [48]u8 = undefined;
        const tid_ns = mem.print(&sub_buf, "{s}/ns/mnt", .{entry.name}) catch continue;
        if (tasks.access(io, tid_ns, .{ .follow_symlinks = true })) |_| return true else |_| {}
    }
    return false;
}

fn workloadExiting(io: Io, pid: linux.pid_t, workload: linux.fd_t) !bool {
    std.debug.assert(pid > 1);
    std.debug.assert(workload >= 0);
    if (try Runtime.exited(workload, 0)) return true;
    return !try hasLiveNamespace(io, pid);
}

pub fn monitor(init: std.process.Init, parent_arg: Bytes) !u8 {
    const parent = try std.fmt.parseInt(linux.pid_t, parent_arg, 10);
    if (parent <= 1 or linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or linux.getppid() != parent) return 0;
    _ = std.posix.prctl(.SET_NAME, .{@intFromPtr("zctr-health")}) catch {};
    // Keep short-lived crun exec intermediates local to the probe loop.
    // A supervising subreaper may be waiting on the workload itself.
    _ = try std.posix.prctl(.SET_CHILD_SUBREAPER, .{1});
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(init.io, runtime.arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const def = try runtime.definition(id);
    const hc = def.spec.health orelse return error.HealthCheckNotConfigured;
    if (!eq(path, def.bundle)) return error.InvalidBundle;
    const begin = Io.Clock.awake.now(init.io);
    const pid = while (begin.durationTo(Io.Clock.awake.now(init.io)).toSeconds() < 60) {
        if (try Runtime.readPid(init.io, .cwd())) |value| break value;
        try Io.sleep(init.io, .fromMilliseconds(10), .awake);
    } else return error.ContainerStartTimeout;
    const fd = pidfd(pid) catch return 0;
    defer _ = linux.close(fd);
    var starting = true;
    while (true) {
        const elapsed = begin.durationTo(Io.Clock.awake.now(init.io)).toMilliseconds();
        const delay = if (starting and elapsed < hc.start_period_ms) @min(hc.start_interval_ms, @as(u32, @intCast(hc.start_period_ms - elapsed))) else hc.interval_ms;
        if (try Runtime.exited(fd, @intCast(delay))) return 0;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var temp = runtime;
        temp.init.arena = &arena;
        temp.arena = arena.allocator();
        defer {
            var status: i32 = 0;
            while (true) {
                const result = linux.waitpid(-1, &status, linux.W.NOHANG);
                if (result == 0 or linux.errno(result) != .SUCCESS) break;
            }
        }
        const status = probe(&temp, .cwd(), id, def, pid) catch |err| switch (err) {
            error.ContainerPaused, error.ProbeBusy => continue,
            error.ContainerNotRunning => return 0,
            else => return err,
        };
        starting = status.status == .starting;
    }
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len != 2 or !eq(args[0], "run")) return error.Usage;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(args[1]);
    if (!entry.active or entry.pid == null) return error.ContainerNotRunning;
    const def = try runtime.definition(entry.id);
    const dir = try runtime.dir.openDir(init.io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const status = try probe(&runtime, dir, entry.id, def, entry.pid.?);
    _ = try files.json(init, status);
    return if (status.exit_code == 0) 0 else 1;
}

fn runProbeChild(
    init: std.process.Init,
    def: Runtime.Definition,
    dir: Dir,
    id: Bytes,
    hc: @import("policy.zig").Health,
    user: @import("users.zig").User,
) !struct { timed_out: bool, exit_code: u8 } {
    std.debug.assert(hc.timeout_ms > 0);
    std.debug.assert(hc.argv.len > 0);
    var spec = def.spec;
    spec.argv = hc.argv;
    spec.interactive = false;
    spec.tty = false;
    var child = try engine.spawnExec(init, def.bundle, dir, id, spec, user, false, null, true);
    defer if (child.id != null) child.kill(init.io);
    const fd = try pidfd(child.id.?);
    defer _ = linux.close(fd);
    const timed_out = !try Runtime.exited(fd, @intCast(hc.timeout_ms));
    if (timed_out) {
        var budget: usize = 256;
        try cancelChildren(init.io, child.id.?, fd, &budget, 0);
        if (!try Runtime.exited(fd, 500)) child.kill(init.io);
        return .{ .timed_out = true, .exit_code = 124 };
    }
    return .{ .timed_out = false, .exit_code = files.code(try child.wait(init.io)) };
}

fn probe(
    runtime: *Runtime,
    dir: Dir,
    id: Bytes,
    def: Runtime.Definition,
    pid: linux.pid_t,
) !Status {
    std.debug.assert(pid > 1);
    std.debug.assert(id.len > 0);
    const init = runtime.init;
    const io = init.io;
    const hc = def.spec.health orelse return error.HealthCheckNotConfigured;
    const lock = dir.createFile(io, "health.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    }) catch |err| switch (err) {
        error.WouldBlock => return error.ProbeBusy,
        error.FileNotFound => return error.ContainerNotRunning,
        else => return err,
    };
    defer lock.close(io);
    const workload = pidfd(pid) catch |err| switch (err) {
        error.ProcessNotFound => return error.ContainerNotRunning,
        else => return err,
    };
    defer _ = linux.close(workload);
    if (try stopping(io, dir) or try workloadExiting(io, pid, workload)) {
        return error.ContainerNotRunning;
    }
    if (dir.access(io, "paused", .{})) |_| {
        return error.ContainerPaused;
    } else |err| if (err != error.FileNotFound) return err;
    const current = (Runtime.state(io, runtime.arena, def.bundle) catch |err| switch (err) {
        error.ContainerStateUnavailable => if (try stopping(io, dir) or
            try workloadExiting(io, pid, workload)) null else return err,
        else => return err,
    }) orelse return error.ContainerNotRunning;
    if (current.pid != pid or try stopping(io, dir) or try workloadExiting(io, pid, workload)) {
        return error.ContainerNotRunning;
    }
    const user = engine.execUser(init, dir) catch |err| switch (err) {
        error.FileNotFound => return error.ContainerNotRunning,
        else => return err,
    };
    var status = try read(runtime, id);
    const previous = status.status;
    const container_status = try runtime.readStatus(id);
    if (container_status.state != .running) return error.ContainerNotRunning;
    const started = container_status.started_at_ms orelse return error.ContainerNotRunning;
    const in_grace = previous == .starting and files.now(io) - started < hc.start_period_ms;
    const outcome = try runProbeChild(init, def, dir, id, hc, user);
    status.timed_out = outcome.timed_out;
    status.exit_code = outcome.exit_code;
    if (try stopping(io, dir) or try workloadExiting(io, pid, workload)) {
        return error.ContainerNotRunning;
    }
    status.checked_at_ms = files.now(io);
    if (status.exit_code == 0) {
        status.failing_streak = 0;
        status.status = .healthy;
    } else if (!in_grace) {
        status.failing_streak +|= 1;
        if (status.failing_streak >= hc.retries) status.status = .unhealthy;
    }
    try write(runtime, id, status);
    if (previous != status.status) {
        events.record(init, id, def.info.name, @tagName(status.status), status.exit_code);
    }
    return status;
}

// crun exec is the direct parent of the probe. Pin each child then verify
// parentage again before interrupting it. Never signal the workload PID.
fn children(io: Io, pid: linux.pid_t, buffer: []u8) !Bytes {
    var path: [96]u8 = undefined;
    const file = try Dir.cwd().openFile(io, try mem.print(&path, "/proc/{d}/task/{d}/children", .{ pid, pid }), .{});
    defer file.close(io);
    return buffer[0..try file.readPositionalAll(io, buffer, 0)];
}

fn cancelChildren(io: Io, pid: linux.pid_t, fd: linux.fd_t, budget: *usize, depth: usize) anyerror!void {
    if (depth > 32 or budget.* == 0 or try Runtime.exited(fd, 0)) return;
    var buf: [4096]u8 = undefined;
    var check: [4096]u8 = undefined;
    var list = mem.tokenizeScalar(u8, children(io, pid, &buf) catch return, ' ');
    while (list.next()) |raw| {
        if (budget.* == 0) break;
        budget.* -= 1;
        const child = std.fmt.parseInt(linux.pid_t, raw, 10) catch continue;
        const child_fd = pidfd(child) catch continue;
        defer _ = linux.close(child_fd);
        var again = mem.tokenizeScalar(u8, children(io, pid, &check) catch return, ' ');
        while (again.next()) |now| {
            if (eq(now, raw)) break;
        } else continue;
        if (try Runtime.exited(fd, 0)) return;
        const before = budget.*;
        try cancelChildren(io, child, child_fd, budget, depth + 1);
        // Let a shell reap its own children before orphaning zombies to a
        // container PID 1 which may not implement wait(2).
        if (before != budget.* and try Runtime.exited(child_fd, 20)) continue;
        try Runtime.send(child_fd, .KILL);
    }
}

test "shutdown markers and live mount namespace checks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(!try stopping(io, tmp.dir));
    try files.atomic(io, tmp.dir, "stop.request", "");
    try std.testing.expect(try stopping(io, tmp.dir));
    try std.testing.expect(try hasLiveNamespace(io, linux.getpid()));
    try std.testing.expect(!try hasLiveNamespace(io, std.math.maxInt(linux.pid_t)));
}
