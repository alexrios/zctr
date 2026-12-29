//! A per-container network helper owns private TUN handles and the DNS
//! listener. Its lifetime is bounded by the supervisor or live workload.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const mem = std.mem;
const Runtime = @import("containers.zig");
const networks = @import("networks.zig");
const Device = @import("tun.zig");
const Dns = @import("dns.zig");
const files = @import("files.zig");
const eq = @import("options.zig").eq;
const max = networks.max_networks;
pub const local_dns = "nameserver 127.0.0.11\noptions timeout:2 attempts:3\n";
pub const external_dns = "nameserver 169.254.1.1\noptions timeout:2 attempts:3\n";

fn directory(init: std.process.Init) !Dir {
    const parent = try files.private(init.io, .cwd(), try files.base(init, .runtime));
    defer parent.close(init.io);
    return files.private(init.io, parent, "links");
}

pub fn cleanup(init: std.process.Init, key: Bytes) !void {
    if (!Runtime.validId(key)) return error.InvalidNetwork;
    const dir = try directory(init);
    defer dir.close(init.io);
    try dir.deleteTree(init.io, key);
}

fn pidfd(pid: linux.pid_t) !linux.fd_t {
    const fd = linux.pidfd_open(pid, 0);
    if (linux.errno(fd) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    return @intCast(fd);
}

fn wait(io: Io, dir: Dir, token: Bytes, fd: linux.fd_t) !void {
    const started = Io.Clock.awake.now(io);
    var buf: [128]u8 = undefined;
    while (started.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5) {
        const status = dir.readFile(io, "links.reply", &buf) catch "";
        if (eq(status, token)) return;
        if (mem.startsWith(u8, status, token)) {
            std.debug.print("zctr: network update failed ({s})\n", .{status[token.len..]});
            return error.NetworkUpdateFailed;
        }
        if (fd >= 0) {
            if (try Runtime.exited(fd, 5)) {
                var message: [1024]u8 = undefined;
                const log = dir.readFile(io, "links.log", &message) catch "";
                try Io.File.stderr().writeStreamingAll(io, log);
                return error.NetworkHelperFailed;
            }
        } else try Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return error.NetworkSetupTimeout;
}

pub fn start(init: std.process.Init, dir: Dir, pid: linux.pid_t, live: ?Bytes) !std.process.Child {
    const arena = init.arena.allocator();
    const io = init.io;
    const fd = try pidfd(pid);
    defer _ = linux.close(fd);
    if (live) |path| {
        const current = try Runtime.state(io, arena, path) orelse return error.ContainerNotRunning;
        if (current.pid != pid or try Runtime.exited(fd, 0)) return error.ContainerIdentityMismatch;
    }
    const token = try files.nonce(init);
    dir.deleteFile(io, "links.stop") catch |err| if (err != error.FileNotFound) return err;
    try files.atomic(io, dir, "links.request", token);
    const log = try dir.createFile(io, "links.log", .{ .permissions = .fromMode(0o600) });
    defer log.close(io);
    const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/proc/self/exe", "__links", try arena.print("{d}", .{fd}), try arena.print("{d}", .{if (live == null) linux.getpid() else @as(linux.pid_t, 0)}) },
        .inherit_files = &.{file},
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = log },
    });
    errdefer child.kill(io);
    const watch = try pidfd(child.id.?);
    defer _ = linux.close(watch);
    try wait(io, dir, token, watch);
    return child;
}

pub fn stop(init: std.process.Init, child: *std.process.Child) void {
    if (child.id == null) return;
    const io = init.io;
    const fd = pidfd(child.id.?) catch return child.kill(io);
    defer _ = linux.close(fd);
    files.atomic(io, .cwd(), "links.stop", "") catch return child.kill(io);
    if (Runtime.exited(fd, 500) catch false) {
        _ = child.wait(io) catch {};
    } else child.kill(io);
}

pub fn refresh(runtime: *Runtime, id: Bytes) !void {
    const io = runtime.init.io;
    const dir = try runtime.dir.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const lock = dir.openFile(io, "links.lock", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer lock.close(io);
    if (try lock.tryLock(io, .shared)) return;
    const token = try files.nonce(runtime.init);
    try files.atomic(io, dir, "links.request", token);
    try wait(io, dir, token, -1);
}

pub fn update(runtime: *Runtime, entry: Runtime.Entry, def: Runtime.Definition) !void {
    const io = runtime.init.io;
    const dir = try runtime.dir.openDir(io, entry.id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const lock = try dir.createFile(io, "links.lock", .{ .truncate = false, .permissions = .fromMode(0o600) });
    defer lock.close(io);
    if (!try lock.tryLock(io, .shared)) return refresh(runtime, entry.id);
    lock.unlock(io);
    const pid = entry.pid orelse return error.ContainerStarting;
    _ = try start(runtime.init, dir, pid, def.bundle);
    // The bind mount pins this inode, so switch its contents in place.
    if (!def.spec.privileged or !networks.outbound(def.spec.networks)) {
        const file = try dir.openFile(io, "resolv.conf", .{ .mode = .write_only, .follow_symlinks = false });
        defer file.close(io);
        try file.writePositionalAll(io, local_dns, 0);
        try file.setLength(io, local_dns.len);
    }
}

const State = struct {
    runtime: *Runtime,
    id: Bytes,
    root: Dir,
    config: std.heap.ArenaAllocator,
    active: [max]Device = undefined,
    len: usize = 0,

    fn close(self: *State) void {
        for (self.active[0..self.len]) |dev| dev.close(self.runtime.init.io);
        self.config.deinit();
    }

    fn apply(self: *State) !bool {
        const io = self.runtime.init.io;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer scratch.deinit();
        var temp = self.runtime.*;
        temp.init.arena = &scratch;
        temp.arena = scratch.allocator();
        const def = try temp.definition(self.id);
        const eps = def.spec.networks;
        if (eps.len > max or !eq(def.spec.network, "pasta")) return error.InvalidNetwork;
        const name = temp.data.readFileAlloc(io, try temp.arena.print("{s}/name", .{self.id}), temp.arena, .limited(63)) catch |err| switch (err) {
            error.FileNotFound => def.info.name,
            else => return err,
        };
        var keep: [max]bool = @splat(false);
        var next: [max]Device = undefined;
        var added: [max]bool = @splat(false);
        errdefer for (&next, added) |*dev, new| {
            if (new) dev.close(io);
        };
        for (eps, 0..) |ep, i| {
            try ep.validate();
            for (self.active[0..self.len], 0..) |dev, j| {
                if (!eq(dev.ep.key, ep.key) or dev.ep.address != ep.address) continue;
                keep[j] = true;
                next[i] = dev;
                next[i].ep = ep;
                try next[i].publish(io, self.id, name);
                break;
            } else {
                next[i] = try Device.open(temp.init, self.root, ep, self.id, name);
                added[i] = true;
            }
        }
        for (self.active[0..self.len], 0..) |dev, j| if (!keep[j]) dev.close(io);
        self.len = eps.len;
        self.active = next;
        self.config.deinit();
        self.config = scratch;
        return networks.outbound(eps);
    }
};

pub fn serve(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len != 2) return error.InvalidBundle;
    const io = init.io;
    const dir = Dir.cwd();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(io, runtime.arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const target = try std.fmt.parseInt(linux.fd_t, args[0], 10);
    const owner = try std.fmt.parseInt(linux.pid_t, args[1], 10);
    if (target < 3 or (owner != 0 and linux.getppid() != owner)) return error.InvalidBundle;
    const lifetime = if (owner == 0) target else try pidfd(owner);
    defer _ = linux.close(lifetime);
    const lock = try dir.createFile(io, "links.lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) });
    defer lock.close(io);
    const root = try directory(init);
    defer root.close(io);
    const notify = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(notify) != .SUCCESS) return error.NetworkNotifyUnavailable;
    const change: linux.fd_t = @intCast(notify);
    defer _ = linux.close(change);
    if (linux.errno(linux.inotify_add_watch(change, ".", linux.IN.MOVED_TO)) != .SUCCESS) return error.NetworkNotifyUnavailable;
    var token: [32]u8 = undefined;
    if ((try dir.readFile(io, "links.request", &token)).len != 32 or !Runtime.validId(&token)) return error.InvalidBundle;

    // Atomic setns via the pinned process. Refuse the original namespace
    // before touching any interface, even if the target changed during setup.
    const original = try dir.statFile(io, "/proc/self/ns/net", .{});
    if (linux.errno(linux.setns(target, linux.CLONE.NEWUSER | linux.CLONE.NEWNET)) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    const joined = try dir.statFile(io, "/proc/self/ns/net", .{});
    if (original.inode == joined.inode or linux.getuid() != 0) return error.PrivateNetworkRequired;
    if (target != lifetime) _ = linux.close(target);
    _ = std.posix.prctl(.SET_NAME, .{@intFromPtr("zctr-links")}) catch {};
    if (owner == 0 and linux.errno(linux.setsid()) != .SUCCESS) return error.SessionSetupFailed;
    var state = State{ .runtime = &runtime, .id = id, .root = root, .config = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    defer state.close();
    const outbound = try state.apply();
    var dns = try Dns.open(outbound);
    defer dns.close();
    try files.atomic(io, dir, "links.reply", &token);

    while (true) {
        var fds: [4 + max * 2]linux.pollfd = undefined;
        for ([_]linux.fd_t{ lifetime, change, dns.local, dns.upstream }, 0..) |fd, i| fds[i] = .{ .fd = fd, .events = linux.POLL.IN };
        for (state.active[0..state.len], 0..) |dev, i| {
            fds[4 + i * 2] = .{ .fd = dev.tun, .events = linux.POLL.IN };
            fds[5 + i * 2] = .{ .fd = dev.socket, .events = linux.POLL.IN };
        }
        const rc = linux.poll(&fds, @intCast(4 + 2 * state.len), -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return error.NetworkWaitFailed;
        if (fds[0].revents != 0) return 0;
        if (fds[1].revents != 0) {
            var changes: [4096]u8 = undefined;
            _ = linux.read(change, &changes, changes.len);
            if (dir.access(io, "links.stop", .{})) |_| return 0 else |_| {}
            var next: [32]u8 = undefined;
            const request: Bytes = dir.readFile(io, "links.request", &next) catch "";
            if (request.len == 32 and !eq(&next, &token)) {
                token = next;
                _ = state.apply() catch |err| {
                    var buf: [128]u8 = undefined;
                    try files.atomic(io, dir, "links.reply", try mem.print(&buf, "{s}{s}", .{ &token, @errorName(err) }));
                    continue;
                };
                try files.atomic(io, dir, "links.reply", &token);
                continue;
            }
        }
        const devices = state.active[0..state.len];
        if (fds[2].revents != 0) dns.serve(io, devices);
        if (fds[3].revents != 0) dns.reply(io);
        for (devices, 0..) |dev, i| {
            if (fds[4 + i * 2].revents != 0) dev.transfer(true);
            if (fds[5 + i * 2].revents != 0) dev.transfer(false);
        }
    }
}
