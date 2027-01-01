//! Definition creation, restart and per-container supervision.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const files = @import("files.zig");
const Runtime = @import("containers.zig");
const image = @import("image.zig");
const unpacked = @import("unpacked.zig");
const overlay = @import("overlay.zig");
const Options = @import("options.zig");
const cg = @import("cgroups.zig");
const network = @import("network.zig");
const users = @import("users.zig");
const oci = @import("oci.zig");
const Log = @import("logs.zig");
const attach = @import("attach.zig");
const health = @import("health.zig");
const events = @import("events.zig");
const Terminal = @import("terminal.zig");
const libcrun = @import("crun.zig");
const Bytes = []const u8;
const eq = Options.eq;

pub fn launch(init: std.process.Init, args: []const Bytes, create: bool, config_path: ?Bytes) !u8 {
    const config = try @import("config.zig").load(init, config_path);
    return launchOptions(init, try Options.configured(init, args, if (create) .create else .run, config), create, null);
}

pub fn launchOptions(init: std.process.Init, selected: Options, create: bool, result_id: ?*Bytes) !u8 {
    var opt = selected;
    const io = init.io;
    const arena = init.arena.allocator();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    var store: ?image.Store = null;
    defer if (store) |*s| s.close();
    var img: ?image.Image = null;
    if (opt.local) {
        const path = try Dir.cwd().realPathFileAlloc(io, opt.target, arena);
        if (eq(path, "/")) return error.HostRootForbidden;
        const dir = try Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
        defer dir.close(io);
        const st = try @import("tree.zig").stat(dir, ".");
        if (st.uid != linux.getuid()) return error.RootfsMustBeOwnedByCaller;
        opt.spec.rootfs = path;
        opt.spec.root_identity = .{ .inode = st.ino, .major = st.dev_major, .minor = st.dev_minor };
    } else if (create and eq(opt.target, "scratch")) {
        store = try image.Store.open(init, "local/scratch", .never);
        store.?.target = null;
        store.?.publish_reference = false;
        img = try store.?.emptyScratch(opt.platform orelse .{});
        opt.spec.digest = img.?.digest;
    } else {
        store = try image.Store.open(init, opt.target, opt.policy);
        if (opt.platform) |p| store.?.target = p;
        img = try store.?.resolve();
        if (!create and !img.?.platform.matches(.{})) return error.NoMatchingPlatform;
        if (opt.spec.digest) |expected| {
            if (!eq(expected, img.?.digest)) return error.ImageChangedDuringStartup;
        }
        opt.spec.digest = img.?.digest;
    }
    try opt.resolve(init, if (img) |i| i.defaults else .{});
    opt.spec.annotations = try Options.resolveImageAnnotations(arena, img, opt.spec.labels);
    try users.select(init, &opt.spec, opt.user == null);
    const temporary = opt.remove or (opt.spec.restart.mode == .no and !create and !opt.detached and (opt.name == null or opt.local));
    const bundle = try runtime.create(.{
        .name = opt.name,
        .image = if (opt.local) null else opt.target,
        .auto_remove = temporary,
        .log = if (create or opt.detached) opt.log orelse Log.Config{} else null,
        .created_at_ms = files.now(io),
        .stop_signal = opt.spec.stop_signal,
        .stop_timeout = opt.spec.stop_timeout,
    });
    var keep = false;
    defer bundle.close(&runtime, keep);
    const layers = if (img) |i| try unpacked.prepare(&store.?, i, bundle.path, if (temporary) null else try runtime.storage(bundle.id)) else null;
    defer if (layers) |l| l.close(io);
    try runtime.persist(bundle, opt.spec);
    events.record(init, bundle.id, opt.name, "create", null);
    if (store) |*s| {
        s.close();
        store = null;
    }
    if (create) {
        keep = true;
        if (result_id) |out| {
            out.* = bundle.id;
            return 0;
        }
        return files.stdout(init, "{s}\n", .{bundle.id});
    }
    const result = try startBundle(&runtime, bundle, layers, opt.detached);
    keep = opt.detached or !temporary;
    return result;
}

pub fn start(init: std.process.Init, target: Bytes, attached: bool) !u8 {
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const bundle = try runtime.claim(target);
    defer bundle.close(&runtime, true);
    const def = try runtime.definition(bundle.id);
    var layers: ?unpacked.Layers = null;
    defer if (layers) |l| l.close(init.io);
    if (def.spec.digest) |digest| {
        var store = try image.Store.openCache(init, .read);
        defer store.close();
        store.target = null;
        const img = try store.inspect(digest);
        if (!img.platform.matches(.{})) return error.NoMatchingPlatform;
        for (img.layers) |desc| try store.ensureLayer(desc);
        layers = try unpacked.prepare(&store, img, bundle.path, if (bundle.info.auto_remove) null else try runtime.storage(bundle.id));
    }
    return startBundle(&runtime, bundle, layers, !attached);
}

pub fn startBundle(runtime: *Runtime, bundle: Runtime.Bundle, layers: ?unpacked.Layers, detached: bool) !u8 {
    const init = runtime.init;
    const io = init.io;
    const arena = runtime.arena;
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{ "/proc/self/exe", "__watch", if (detached) "detached" else "foreground" });
    try argv.append(arena, try arena.print("{d}", .{if (layers) |l| l.lease.handle else @as(linux.fd_t, -1)}));
    if (layers) |l| {
        if (l.file_whiteouts) try argv.append(arena, "--whiteouts");
        for (l.dirs) |d| try argv.append(arena, try arena.print("{d}", .{d.handle}));
    }
    const startup = try bundle.dir.openFile(io, ".", .{ .lock = .exclusive });
    defer startup.close(io);
    if (bundle.info.auto_remove) {
        const exit = try bundle.dir.createFile(io, "exit", .{ .permissions = .fromMode(0o600) });
        exit.close(io);
    }
    const log = try bundle.dir.createFile(io, "runtime.log", .{ .permissions = .fromMode(0o600) });
    defer log.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = bundle.dir },
        .inherit_dirs = if (layers) |l| l.dirs else &.{},
        .inherit_files = if (layers) |l| &.{ bundle.live, l.lease } else &.{bundle.live},
        .stdin = if (detached or bundle.info.build_step) .ignore else .inherit,
        .stdout = if (bundle.info.build_step) .{ .file = .stderr() } else if (detached) .ignore else .inherit,
        .stderr = if (detached) .{ .file = log } else .inherit,
    });
    if (detached) {
        if (!try runtime.started(bundle, child)) return error.ContainerStartFailed;
        return files.stdout(init, "{s}\n", .{bundle.id});
    }
    const result = try Terminal.wait(io, &child);
    if (try Runtime.readPid(io, bundle.dir) == null) return error.ContainerStartFailed;
    return result;
}

pub fn internal(init: std.process.Init, args: []const Bytes) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    if (args.len < 2) return error.InvalidBundle;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(io, arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const saved_def = try runtime.definition(id);
    if (!eq(saved_def.bundle, path)) return error.InvalidBundle;
    const def = files.read(init, .cwd(), "step.json", Runtime.Definition) catch |err| switch (err) {
        error.FileNotFound => saved_def,
        else => return err,
    };
    if (!eq(def.bundle, path)) return error.InvalidBundle;
    const detached = eq(args[1], "detached");
    if (eq(args[0], "__runtime")) {
        const group = try cg.recorded(init, .cwd(), id);
        const cgroup = if (group) |path_group| try arena.print("{s}/payload", .{path_group["/sys/fs/cgroup".len..]}) else null;
        if (cgroup == null and def.spec.limits.requested()) return error.CgroupDelegationUnavailable;
        const storage = if (def.info.auto_remove and !def.info.build_step) null else try runtime.storage(id);
        if (args.len < 3) return error.InvalidBundle;
        // Keep inherited gate/layer fds alive if libcrun clones /proc/self/exe before entering namespaces.
        for (args[2..]) |raw| {
            const fd = std.fmt.parseInt(linux.fd_t, raw, 10) catch continue;
            if (fd >= 3) _ = linux.fcntl(fd, linux.F.SETFD, 0);
        }
        try libcrun.ensureCloned();
        try users.enter(init, def.spec);
        if (eq(def.spec.network, "pasta")) try network.enter(io, try std.fmt.parseInt(linux.fd_t, args[2], 10));
        if (def.spec.rootfs == null) try overlay.enter(io, arena, args[3..], storage, def.spec);
        // The supervisor supplies an existing PTY through inherited stdio.
        var spec = def.spec;
        const console_pty: ?Bytes = if (detached and spec.tty)
            Dir.cwd().realPathFileAlloc(io, "/proc/self/fd/1", arena) catch null
        else
            null;
        if (detached) spec.tty = false;
        try oci.writeConsole(init, spec, cgroup, console_pty);
        const rc = try libcrun.run(arena, .{
            .id = id,
            .bundle_path = path,
            .pid_file = try arena.print("{s}/pid", .{path}),
            .log_path = if (detached) try arena.print("{s}/crun.log", .{path}) else null,
            .detach = detached,
            .cgroupfs = cgroup != null,
            .keep_id = def.spec.keep_uid != 0,
        });
        // libcrun chowns payload/ to nested container root (subuid) for keep-id;
        // restore it to outer userns root (host caller) so host `zctr exec` can join it.
        if (detached and def.spec.keep_uid != 0) {
            if (group) |path_group| cg.restoreOwner(path_group);
        }
        return rc;
    }
    if (detached and linux.errno(linux.setsid()) != .SUCCESS) return error.SessionSetupFailed;
    _ = std.posix.prctl(.SET_NAME, .{@intFromPtr("zctr-watch")}) catch {};
    if (args.len < 3) return error.InvalidBundle;
    const lease = try std.fmt.parseInt(linux.fd_t, args[2], 10);
    const result = try retryLoop(&runtime, id, def, args, detached);
    if (def.info.auto_remove and detached and try Runtime.readPid(io, .cwd()) != null) {
        if (lease >= 3) _ = linux.close(lease);
        runtime.finishTemporary(id, def.info) catch |err| {
            std.debug.print("zctr: cleanup: {s}\n", .{@errorName(err)});
        };
    }
    return result;
}

fn retryLoop(runtime: *Runtime, id: Bytes, def: Runtime.Definition, args: []const Bytes, detached: bool) !u8 {
    const io = runtime.init.io;
    const initial = (try runtime.readStatus(id)).restarts;
    var attempts: u32 = 0;
    var step: u32 = 0;
    while (true) {
        // A long-lived restart policy must not accumulate per-run allocations.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        var temp = runtime.*;
        temp.arena = scratch.allocator();
        temp.init.arena = &scratch;
        const began = Io.Clock.awake.now(io);
        // A live network attachment may have changed since the last run.
        const configured = if (attempts == 0) def else try temp.definition(id);
        const result = try supervise(temp.init, &temp, id, configured, args, detached, initial +| attempts);
        if (!def.spec.restart.retry(result, attempts) or try Runtime.readPid(io, .cwd()) == null) return result;
        var status = try temp.readStatus(id);
        if (status.state == .stopped) return result;
        if (detached and attempts == 0) {
            // Give the launcher time to observe even a very short first PID.
            const startup = try Dir.cwd().openFile(io, ".", .{ .lock = .shared });
            startup.close(io);
        }
        status.state = .restarting;
        try temp.setStatus(id, status);
        if (began.durationTo(Io.Clock.awake.now(io)).toSeconds() >= 10) step = 0;
        const delay = @import("policy.zig").Restart.delay(step);
        const backoff = Io.Clock.awake.now(io);
        while (true) {
            if (Dir.cwd().access(io, "stop.request", .{})) |_| {
                status.state = .stopped;
                status.reason = "stopped";
                try temp.setStatus(id, status);
                events.record(temp.init, id, def.info.name, "stop", result);
                return result;
            } else |err| if (err != error.FileNotFound) return err;
            if (backoff.durationTo(Io.Clock.awake.now(io)).toMilliseconds() >= delay) break;
            try Io.sleep(io, .fromMilliseconds(20), .awake);
        }
        // An overlapping live copy can still hold a reference to the old root.
        const lock = while (true) {
            if (temp.filesystem(id)) |file| break file else |err| if (err != error.FilesystemBusy) return err;
            if (Dir.cwd().access(io, "stop.request", .{})) |_| return result else |_| {}
            try Io.sleep(io, .fromMilliseconds(20), .awake);
        };
        defer lock.close(io);
        try Runtime.reset(io, .cwd(), false);
        attempts +|= 1;
        step +|= 1;
        events.record(temp.init, id, def.info.name, "restart", result);
    }
}

fn supervise(init: std.process.Init, runtime: *Runtime, id: Bytes, def: Runtime.Definition, args: []const Bytes, detached: bool, restarts: u32) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var dirs: std.ArrayList(Dir) = .empty;
    for (args[3..]) |arg| {
        if (eq(arg, "--whiteouts")) continue;
        const fd = try std.fmt.parseInt(linux.fd_t, arg, 10);
        if (fd < 3) return error.InvalidLayerHandle;
        try dirs.append(arena, .{ .handle = fd });
    }
    var command: std.ArrayList(Bytes) = .empty;
    try command.appendSlice(arena, &.{ "/proc/self/exe", "__runtime" });
    const group = try cg.Group.setup(init, id, def.spec.limits);
    defer if (group) |g| g.close();
    var gate = try network.Gate.open(eq(def.spec.network, "pasta"));
    defer gate.close();
    try command.appendSlice(arena, &.{ args[1], try arena.print("{d}", .{gate.child}) });
    try command.appendSlice(arena, args[3..]);
    const log = if (detached and !def.spec.discard_logs) try Log.open(init, .cwd(), def.info.log orelse Log.Config{}, if (Dir.cwd().access(io, "log.pos", .{})) |_| .reopen else |_| .create) else null;
    defer if (log) |l| l.close(io);
    var pty = if (def.spec.tty and (detached or !Terminal.isTty())) try Terminal.Pty.create() else null;
    defer if (pty) |*p| p.close();
    const channel = if (detached and (def.spec.interactive or def.spec.tty)) try attach.channel(.cwd(), true) else -1;
    defer if (channel >= 0) {
        _ = linux.close(channel);
        Dir.cwd().deleteFile(io, "input") catch {};
    };
    if (detached) _ = try std.posix.prctl(.SET_CHILD_SUBREAPER, .{1});
    var child = try std.process.spawn(io, .{
        .argv = command.items,
        .inherit_dirs = dirs.items,
        .inherit_files = if (gate.child >= 0) &.{Io.File{ .handle = gate.child, .flags = .{ .nonblocking = false } }} else &.{},
        .stdin = if (pty) |p| .{ .file = p.slave } else if (detached) (if (def.spec.interactive) .pipe else .ignore) else .inherit,
        .stdout = if (pty) |p| .{ .file = p.slave } else if (detached) (if (def.spec.discard_logs) .ignore else .pipe) else .inherit,
        .stderr = if (pty) |p| .{ .file = p.slave } else if (detached) (if (def.spec.discard_logs) .ignore else .pipe) else .inherit,
    });
    if (!detached or log == null) {
        if (pty) |*p| p.release();
    }
    errdefer if (child.id != null) child.kill(io);
    var local_network: ?std.process.Child = null;
    defer if (local_network) |*child_link| @import("links.zig").stop(init, child_link);
    var net = try network.start(init, &gate, child.id.?, def.spec, &local_network);
    defer if (net) |*helper| {
        network.stop(init, helper);
        Dir.cwd().deleteFile(io, "pasta.pid") catch {};
    };
    var status = Runtime.Status{ .state = .running, .started_at_ms = files.now(io), .restarts = restarts };
    var timer = if (def.spec.health != null) try health.start(runtime, id) else null;
    defer if (timer) |*helper| helper.kill(io);
    events.record(init, id, def.info.name, "start", null);
    try runtime.setStatus(id, status);
    const helpers = [3]*?std.process.Child{ &net, &local_network, &timer };
    const result = if (detached) try watchDetached(init, &child, log, channel, &pty, helpers) else if (pty) |p| try Terminal.relay(init, &child, p, def.spec.interactive) else try Terminal.wait(io, &child);
    const started = try Runtime.readPid(io, .cwd()) != null;
    const stopped = if (Dir.cwd().access(io, "stop.request", .{})) |_| true else |_| false;
    status.finished_at_ms = files.now(io);
    status.exit_code = result;
    status.state = if (stopped) .stopped else .exited;
    status.oom_killed = if (group) |g| g.oom() else false;
    status.reason = if (status.oom_killed) "oom" else if (!started) "start-failed" else if (stopped) "stopped" else if (result >= 128) "signal" else "exited";
    try runtime.setStatus(id, status);
    events.record(init, id, def.info.name, status.reason.?, result);
    if (def.info.auto_remove) {
        const exit = try Dir.cwd().openFile(io, "exit", .{ .mode = .write_only, .follow_symlinks = false });
        defer exit.close(io);
        try exit.writePositionalAll(io, &.{result}, 0);
    }
    if (!started and detached) {
        var buf: [4096]u8 = undefined;
        const detail = Dir.cwd().readFile(io, "crun.log", &buf) catch "";
        if (detail.len != 0) try Io.File.stderr().writeStreamingAll(io, detail);
    }
    return result;
}

fn clearHelperPid(helpers: [3]*?std.process.Child, exited: linux.pid_t) void {
    std.debug.assert(exited > 0);
    for (helpers) |slot| {
        if (slot.*) |*helper| {
            if (helper.id == exited) {
                std.debug.assert(helper.stdin == null);
                helper.id = null;
            }
        }
    }
}

fn waitStatusCode(status: u32) u8 {
    if (std.posix.W.IFEXITED(status)) return std.posix.W.EXITSTATUS(status);
    if (std.posix.W.IFSIGNALED(status)) {
        const sig: u8 = @intCast(@backingInt(std.posix.W.TERMSIG(status)));
        std.debug.assert(sig > 0);
        return 128 +| sig;
    }
    std.debug.assert(!std.posix.W.IFEXITED(status));
    return 125;
}

// As a subreaper, zctr-watch can inherit transient grandchildren (such as
// crun exec clones inside the container PID namespace when zctr-health exits).
// Reaping every terminated child unblocks zap_pid_ns_processes() on PID 1.
fn waitSubreaper(
    io: Io,
    child: *std.process.Child,
    helpers: [3]*?std.process.Child,
) !u8 {
    const target = child.id orelse unreachable;
    std.debug.assert(target > 1);
    defer {
        if (child.stdin) |f| f.close(io);
        if (child.stdout) |f| f.close(io);
        if (child.stderr) |f| f.close(io);
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        child.id = null;
    }
    for (0..1_048_576) |_| {
        var status: u32 = 0;
        const rc = linux.waitpid(-1, @ptrCast(&status), 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.RuntimeWaitFailed,
        }
        const exited: linux.pid_t = @intCast(rc);
        std.debug.assert(exited > 0);
        if (exited == target) return waitStatusCode(status);
        clearHelperPid(helpers, exited);
    }
    return error.RuntimeWaitFailed;
}

// crun exits after publishing the PID. Keep its pipes open for the
// adopted workload, including when it already exited during startup.
fn watchDetached(
    init: std.process.Init,
    child: *std.process.Child,
    log: ?Log,
    channel: linux.fd_t,
    pty: *?Terminal.Pty,
    helpers: [3]*?std.process.Child,
) !u8 {
    const io = init.io;
    var launcher = child.*;
    launcher.stdin = null;
    launcher.stdout = null;
    launcher.stderr = null;
    child.id = null;
    const term = try launcher.wait(io);
    if (!term.success()) return files.code(term);
    const pid = try Runtime.readPid(io, .cwd()) orelse return error.InvalidContainerPid;
    // The intermediate crun process can outlive its launcher briefly.
    // Verify parentage before forwarding signals or waiting on the PID.
    const flags = linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT;
    for (0..1000) |_| {
        var info = mem.zeroes(linux.siginfo_t);
        switch (linux.errno(linux.waitid(.PID, pid, &info, flags, null))) {
            .SUCCESS => break,
            .INTR => continue,
            .CHILD => try Io.sleep(io, .fromMilliseconds(1), .awake),
            else => return error.RuntimeWaitFailed,
        }
    } else return error.RuntimeWaitFailed;
    // Reap adopted launch helpers without consuming the workload's status.
    for (0..64) |_| {
        var info = mem.zeroes(linux.siginfo_t);
        if (linux.errno(linux.waitid(.ALL, 0, &info, flags, null)) != .SUCCESS) break;
        const exited = info.fields.common.first.piduid.pid;
        if (exited <= 0 or exited == pid) break;
        var status: i32 = 0;
        if (linux.errno(linux.waitpid(exited, &status, 0)) == .SUCCESS) {
            clearHelperPid(helpers, exited);
        }
    }
    child.id = pid;
    if (@import("builtin").mode != .debug) _ = std.c.dl_iterate_phdr(releaseStartupCode, null);
    if (log) |l| return collect(init, child, l, channel, pty, helpers);
    return waitSubreaper(io, child, helpers);
}

// A detached supervisor spends most of its life waiting. Drop only full
// file-backed pages of the main executable's read-only text. The kernel
// faults log handling and exit paths back in on demand.
fn releaseStartupCode(info: *std.c.dl_phdr_info, _: usize, _: ?*anyopaque) callconv(.c) c_int {
    if (@intFromPtr(info.phdr) != std.c.getauxval(std.elf.AT.PHDR)) return 0;
    const page = std.heap.pageSize();
    for (info.phdr[0..info.phnum]) |segment| {
        if (segment.type != .LOAD or !segment.flags.X or segment.flags.W) continue;
        const addr = info.addr + segment.vaddr;
        const first = mem.alignForward(usize, addr, page);
        const end = mem.alignBackward(usize, addr + segment.filesz, page);
        if (end > first) _ = linux.madvise(@ptrFromInt(first), end - first, linux.MADV.DONTNEED);
    }
    return 1;
}

fn collect(
    init: std.process.Init,
    child: *std.process.Child,
    log: Log,
    channel: linux.fd_t,
    pty: *?Terminal.Pty,
    helpers: [3]*?std.process.Child,
) !u8 {
    std.debug.assert(child.id != null);
    std.debug.assert(child.id.? > 1);
    const io = init.io;
    const input = if (pty.*) |p| p.master else if (child.stdin) |stdin| stdin.handle else -1;
    if (input >= 0) {
        const flags = linux.fcntl(input, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS or linux.errno(linux.fcntl(input, linux.F.SETFL, flags | linux.SOCK.NONBLOCK)) != .SUCCESS) return error.TerminalSetupFailed;
    }
    var pid_fd: linux.fd_t = -1;
    if (pty.* != null) {
        const rc = linux.pidfd_open(child.id.?, 0);
        if (linux.errno(rc) != .SUCCESS) return error.PidfdUnavailable;
        pid_fd = @intCast(rc);
    }
    defer if (pid_fd >= 0) {
        _ = linux.close(pid_fd);
    };
    var fds = [_]linux.pollfd{
        .{ .fd = if (pty.*) |p| p.master else child.stdout.?.handle, .events = linux.POLL.IN },
        .{ .fd = if (pty.* != null) -1 else child.stderr.?.handle, .events = linux.POLL.IN },
        .{ .fd = channel, .events = linux.POLL.IN },
        .{ .fd = -1, .events = linux.POLL.OUT },
        .{ .fd = pid_fd, .events = linux.POLL.IN },
    };
    var packet: [4096]u8 = undefined;
    var pending: Bytes = "";
    var pos = try log.length(io);
    var failed = false;
    var buf: [32768]u8 = undefined;
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        switch (linux.errno(linux.poll(&fds, fds.len, -1))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.LogWaitFailed,
        }
        if (fds[2].revents != 0) {
            const n = linux.read(channel, &packet, packet.len);
            if (linux.errno(n) == .SUCCESS and n > 1) {
                if (packet[0] == 'w' and n == 5 and pty.* != null) {
                    Terminal.Pty.resize(input, .{ .height = mem.readInt(u16, packet[1..3], .little), .width = mem.readInt(u16, packet[3..5], .little) });
                    _ = linux.kill(child.id.?, .WINCH);
                } else if (packet[0] == 'i' and input >= 0) {
                    pending = packet[1..n];
                    fds[2].fd = -1;
                    fds[3].fd = input;
                }
            }
        }
        if (fds[3].revents != 0) {
            const n = linux.write(input, pending.ptr, pending.len);
            if (linux.errno(n) == .SUCCESS) pending = pending[n..] else if (linux.errno(n) != .AGAIN and linux.errno(n) != .INTR) pending = "";
            if (pending.len == 0) {
                fds[3].fd = -1;
                fds[2].fd = channel;
            }
        }
        for (fds[0..2], 0..) |*stream, number| {
            if (stream.revents == 0) continue;
            const n = linux.read(stream.fd, &buf, buf.len);
            if (linux.errno(n) == .INTR or linux.errno(n) == .AGAIN) continue;
            if (n == 0 or linux.errno(n) != .SUCCESS) {
                stream.fd = -1;
                continue;
            }
            if (!failed) pos = log.append(io, pos, buf[0..n], if (pty.* != null) .tty else if (number == 0) .stdout else .stderr) catch {
                failed = true;
                continue;
            };
        }
        if (fds[4].revents != 0) {
            if (pty.*) |*p| p.release();
            fds[4].fd = -1;
        }
    }
    return waitSubreaper(io, child, helpers);
}

pub fn exec(init: std.process.Init, args: []const Bytes) !u8 {
    const opt = try Options.parse(init, args, .exec);
    const arena = init.arena.allocator();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(opt.target);
    if (!entry.active or entry.pid == null) return error.ContainerNotRunning;
    const path = try std.fs.path.join(arena, &.{ runtime.path, entry.id });
    const current = try Runtime.state(init.io, arena, path) orelse return error.ContainerNotRunning;
    if (current.pid != entry.pid.?) return error.ContainerIdentityMismatch;
    Dir.accessAbsolute(init.io, try arena.print("/proc/{d}/ns/mnt", .{current.pid}), .{ .follow_symlinks = true }) catch {
        return error.ContainerNotRunning;
    };
    const def = try runtime.definition(entry.id);
    var spec = def.spec;
    spec.argv = opt.command;
    spec.env = try opt.environment(init, def.spec.env);
    spec.cwd = opt.workdir orelse spec.cwd;
    spec.tty = opt.spec.tty;
    spec.interactive = opt.spec.interactive;
    if (opt.spec.privileged) {
        if (def.spec.userns != .private) return error.PrivilegedRequiresPrivateUserns;
        spec.privileged = true;
    }
    if (opt.detached and spec.tty) return error.DetachedExecTtyUnsupported;
    const dir = try runtime.dir.openDir(init.io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(init.io);
    const user = if (opt.user) |u| blk: {
        spec.user = u;
        spec.groups = &.{};
        const root = try Dir.cwd().openDir(init.io, try arena.print("/proc/{d}/root", .{current.pid}), .{});
        defer root.close(init.io);
        break :blk try users.resolve(init, root, spec);
    } else try execUser(init, dir);
    var pty = if (spec.tty and !Terminal.isTty()) try Terminal.Pty.create() else null;
    defer if (pty) |*p| p.close();
    var child = try spawnExec(init, path, dir, entry.id, spec, user, opt.detached, pty, false);
    if (pty) |*p| {
        p.release();
        return Terminal.relay(init, &child, p.*, opt.spec.interactive);
    }
    return Terminal.wait(init.io, &child);
}

pub fn execUser(init: std.process.Init, dir: Dir) !users.User {
    const arena = init.arena.allocator();
    const data = try dir.readFileAlloc(init.io, "config.json", arena, .limited(4 * 1024 * 1024));
    const saved = try std.json.parseFromSliceLeaky(struct { process: struct { user: users.User } }, arena, data, .{ .ignore_unknown_fields = true });
    return saved.process.user;
}

fn joinOuterNetns(arena: std.mem.Allocator, pid: i32) !void {
    const path = try arena.print("/proc/{d}/ns/net\x00", .{pid});
    const raw_net = linux.open(path[0 .. path.len - 1 :0].ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(raw_net) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    const net_fd: linux.fd_t = @intCast(raw_net);
    defer _ = linux.close(net_fd);
    const ns_get_userns: u32 = 0xb701;
    const raw_user = linux.ioctl(net_fd, ns_get_userns, 0);
    if (linux.errno(raw_user) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    const user_fd: linux.fd_t = @intCast(raw_user);
    defer _ = linux.close(user_fd);
    if (linux.errno(linux.setns(user_fd, linux.CLONE.NEWUSER)) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    if (linux.errno(linux.setns(net_fd, linux.CLONE.NEWNET)) != .SUCCESS) return error.NetworkNamespaceUnavailable;
}

pub fn execInternal(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 4 or args.len > 5) return error.InvalidBundle;
    const bundle_path = args[0];
    const id = args[1];
    const cgroupfs = eq(args[2], "cgroupfs");
    if (!cgroupfs and !eq(args[2], "disabled")) return error.InvalidBundle;
    const fd = try std.fmt.parseInt(linux.fd_t, args[3], 10);
    if (fd < 3) return error.ProcessConfigUnavailable;
    const detach = args.len == 5 and eq(args[4], "detach");
    if (args.len == 5 and !detach) return error.InvalidBundle;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    try runtime.checkBundle(bundle_path);
    const proc_file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer proc_file.close(init.io);
    const arena = init.arena.allocator();
    const len = try proc_file.length(init.io);
    if (len == 0 or len > 4 * 1024 * 1024) return error.ProcessConfigUnavailable;
    const json_buf = try arena.alloc(u8, len);
    const n = try proc_file.readPositionalAll(init.io, json_buf, 0);
    if (n != len) return error.ProcessConfigUnavailable;
    // Keep the memfd alive if libcrun clones /proc/self/exe before exec.
    if (linux.errno(linux.fcntl(fd, linux.F.SETFD, 0)) != .SUCCESS) return error.ProcessConfigUnavailable;
    try libcrun.ensureCloned();
    const def = try runtime.definition(id);
    if (def.spec.keep_uid != 0 and eq(def.spec.network, "pasta")) {
        const current = try Runtime.state(init.io, arena, bundle_path) orelse return error.ContainerNotRunning;
        try joinOuterNetns(arena, current.pid);
    }
    return libcrun.execJson(arena, .{
        .id = id,
        .bundle_path = bundle_path,
        .process_json = json_buf,
        .detach = detach,
        .cgroupfs = cgroupfs,
    });
}

pub fn spawnExec(init: std.process.Init, path: Bytes, dir: Dir, id: Bytes, spec: Options.Spec, user: users.User, detached: bool, pty: ?Terminal.Pty, quiet: bool) !std.process.Child {
    const arena = init.arena.allocator();
    const proc = try oci.process(arena, spec, user);
    const fd = linux.memfd_create("zctr-exec", linux.MFD.CLOEXEC);
    if (linux.errno(fd) != .SUCCESS) return error.ProcessConfigUnavailable;
    const process_file: Io.File = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    defer process_file.close(init.io);
    try process_file.writePositionalAll(init.io, try std.json.Stringify.valueAlloc(arena, proc, .{ .emit_null_optional_fields = false }), 0);
    const cgroup_mode: Bytes = if (try cg.recorded(init, dir, id) != null) "cgroupfs" else "disabled";
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{
        "/proc/self/exe",
        "__exec",
        path,
        id,
        cgroup_mode,
        try arena.print("{d}", .{fd}),
    });
    if (detached) try argv.append(arena, "detach");
    return std.process.spawn(init.io, .{
        .argv = argv.items,
        .inherit_files = &.{process_file},
        .stdin = if (pty) |p| .{ .file = p.slave } else if ((spec.interactive or spec.tty) and !detached) .inherit else .ignore,
        .stdout = if (pty) |p| .{ .file = p.slave } else if (detached or quiet) .ignore else .inherit,
        .stderr = if (pty) |p| .{ .file = p.slave } else if (detached or quiet) .ignore else .inherit,
    });
}
