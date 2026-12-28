//! A one-shot socket handshake keeps the init process behind network setup.
//! The supervisor owns pasta and always reaps it before releasing the bundle.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mem = std.mem;
const Options = @import("options.zig");
const eq = Options.eq;
const Runtime = @import("containers.zig");
const files = @import("files.zig");
const Bytes = []const u8;

pub const Port = struct {
    host_ip: Bytes,
    host_port: u16,
    container_port: u16,
    protocol: enum { tcp, udp } = .tcp,

    pub fn parse(io: Io, raw: Bytes) !Port {
        const parts = mem.cutScalar(u8, raw, '/');
        const pair = if (parts) |p| p[0] else raw;
        const proto = if (parts) |p| p[1] else "tcp";
        var result = Port{
            .host_ip = "127.0.0.1",
            .host_port = 0,
            .container_port = 0,
            .protocol = std.meta.stringToEnum(@TypeOf(@as(Port, undefined).protocol), proto) orelse return error.InvalidProtocol,
        };
        const sep = mem.cutScalarLast(u8, pair, ':');
        result.container_port = try number(if (sep) |p| p[1] else pair);
        if (result.container_port == 0) return error.InvalidPort;
        if (sep) |p| {
            const prefix = mem.cutScalarLast(u8, p[0], ':');
            const host = if (prefix) |a| a[1] else p[0];
            if (host.len != 0) result.host_port = try number(host);
            if (prefix) |a| {
                const ip = a[0];
                if (ip.len != 0) result.host_ip = if (ip[0] == '[' and ip[ip.len - 1] == ']') ip[1 .. ip.len - 1] else ip;
            }
        }
        const address = Io.net.IpAddress.parse(result.host_ip, result.host_port) catch return error.InvalidPublishAddress;
        if (result.host_port == 0) {
            if (result.protocol == .udp) {
                const socket = try address.bind(io, .{ .mode = .dgram, .protocol = .udp });
                defer socket.close(io);
                result.host_port = socket.address.getPort();
            } else {
                var socket = try address.listen(io, .{});
                defer socket.deinit(io);
                result.host_port = socket.socket.address.getPort();
            }
        }
        if (result.host_port == 0) return error.PortAllocationFailed;
        return result;
    }

    fn number(raw: Bytes) !u16 {
        if (mem.findNone(u8, raw, "0123456789") != null) return error.InvalidPort;
        return std.fmt.parseInt(u16, raw, 10) catch return error.InvalidPort;
    }
};

pub fn list(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 1 or args.len > 2) return error.Usage;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const entry = try runtime.lookup(args[0]);
    const def = try runtime.definition(entry.id);
    const arena = runtime.arena;
    if (args.len == 2 and eq(args[1], "--json")) return files.json(init, def.spec.ports);
    var found = false;
    for (def.spec.ports) |p| {
        const key = try arena.print("{d}/{t}", .{ p.container_port, p.protocol });
        if (args.len == 2 and !eq(args[1], key) and !eq(args[1], try arena.print("{d}", .{p.container_port}))) continue;
        const addr = if (mem.findScalar(u8, p.host_ip, ':') != null) try arena.print("[{s}]", .{p.host_ip}) else p.host_ip;
        if (args.len == 2) {
            _ = try files.stdout(init, "{s}:{d}\n", .{ addr, p.host_port });
        } else _ = try files.stdout(init, "{s} -> {s}:{d}\n", .{ key, addr, p.host_port });
        found = true;
    }
    if (!found and args.len == 2) return error.PortNotPublished;
    return 0;
}

pub const Gate = struct {
    parent: linux.fd_t = -1,
    child: linux.fd_t = -1,

    pub fn open(enabled: bool) !Gate {
        if (!enabled) return .{};
        var pair: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.NetworkSetupFailed;
        return .{ .parent = pair[0], .child = pair[1] };
    }

    pub fn close(self: *Gate) void {
        if (self.parent >= 0) _ = linux.close(self.parent);
        if (self.child >= 0) _ = linux.close(self.child);
        self.* = .{};
    }
};

fn readReady(fd: linux.fd_t) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
    if (linux.poll(&fds, 1, 30000) != 1) return error.NetworkSetupTimeout;
    var byte: [1]u8 = undefined;
    if (linux.read(fd, &byte, 1) != 1 or byte[0] != '1') return error.NetworkSetupFailed;
}

fn ready(fd: linux.fd_t) !void {
    if (linux.sendto(fd, "1", 1, linux.MSG.NOSIGNAL, null, 0) != 1) return error.NetworkSetupFailed;
}

pub fn enter(io: Io, fd: linux.fd_t) !void {
    if (fd < 3) return error.InvalidBundle;
    defer _ = linux.close(fd);
    if (linux.errno(linux.unshare(linux.CLONE.NEWNET)) != .SUCCESS) return error.NetworkNamespaceUnavailable;
    // Only this private namespace has a single peer (pasta). Older pasta
    // versions copy addresses without IFA_F_NODAD, delaying the first connect.
    const path = "/proc/sys/net/ipv6/conf/default/accept_dad";
    if (Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only, .follow_symlinks = false })) |setting| {
        defer setting.close(io);
        setting.writeStreamingAll(io, "0") catch {};
    } else |_| {}
    try ready(fd);
    try readReady(fd);
    const start_time = Io.Clock.awake.now(io);
    while (try tentative(io)) {
        if (start_time.durationTo(Io.Clock.awake.now(io)).toMilliseconds() >= 5000) return error.Ipv6AddressNotReady;
        try Io.sleep(io, .fromMilliseconds(20), .awake);
    }
}

fn tentative(io: Io) !bool {
    const file = Io.Dir.cwd().openFile(io, "/proc/net/if_inet6", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(io);
    var buf: [32768]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    if (n == buf.len) return error.TooManyIpv6Addresses;
    var lines = mem.tokenizeScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        var fields = mem.tokenizeScalar(u8, line, ' ');
        for (0..4) |_| _ = fields.next() orelse return error.InvalidIpv6State;
        const flags = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidIpv6State, 16);
        if (flags & 0x40 != 0) return true;
    }
    return false;
}

pub fn start(init: std.process.Init, gate: *Gate, pid: linux.pid_t, spec: Options.Spec, local: *?std.process.Child) !?std.process.Child {
    if (gate.parent < 0) return null;
    _ = linux.close(gate.child);
    gate.child = -1;
    try readReady(gate.parent);
    if (!@import("networks.zig").outbound(spec.networks)) {
        local.* = try @import("links.zig").start(init, .cwd(), pid, null);
        try ready(gate.parent);
        gate.close();
        return null;
    }
    const io = init.io;
    const arena = init.arena.allocator();
    const path = try std.process.currentPathAlloc(io, arena);
    const pidfile = try arena.print("{s}/pasta.pid", .{path});
    // The namespace outlives its launcher. The supervisor owns pasta's
    // lifetime and also arms a parent-death signal before exec.
    var args: std.ArrayList(Bytes) = .empty;
    try args.appendSlice(arena, &.{
        "/proc/self/exe",  "__pasta",                                   try arena.print("{d}", .{linux.getpid()}),
        "-f",              "-q",                                        "--config-net",
        "--no-netns-quit", "--no-map-gw",                               "--dns-forward",
        "169.254.1.1",     "--userns",                                  try arena.print("/proc/{d}/ns/user", .{pid}),
        "--netns",         try arena.print("/proc/{d}/ns/net", .{pid}), "-P",
        pidfile,           "-T",                                        "none",
        "-U",              "none",
    });
    var tcp = false;
    var udp = false;
    for (spec.ports) |p| {
        if (p.protocol == .tcp) tcp = true else udp = true;
        try args.appendSlice(arena, &.{ if (p.protocol == .tcp) "-t" else "-u", try arena.print("{s}/{d}:{d}", .{ p.host_ip, p.host_port, p.container_port }) });
    }
    if (!tcp) try args.appendSlice(arena, &.{ "-t", "none" });
    if (!udp) try args.appendSlice(arena, &.{ "-u", "none" });
    const log = try Io.Dir.cwd().createFile(io, "pasta.log", .{ .permissions = .fromMode(0o600) });
    defer log.close(io);
    var child = try std.process.spawn(io, .{ .argv = args.items, .stdin = .ignore, .stdout = .ignore, .stderr = .{ .file = log } });
    errdefer if (child.id != null) child.kill(io);
    const watch = linux.pidfd_open(child.id.?, 0);
    if (linux.errno(watch) != .SUCCESS) return error.PidfdUnavailable;
    const fd: linux.fd_t = @intCast(watch);
    defer _ = linux.close(fd);
    const before = Io.Clock.awake.now(io);
    while (true) {
        if (try Runtime.exited(fd, 1)) {
            var buf: [1024]u8 = undefined;
            const diagnostic = Io.Dir.cwd().readFile(io, "pasta.log", &buf) catch "";
            if (diagnostic.len != 0) try Io.File.stderr().writeStreamingAll(io, diagnostic);
            return error.PastaStartFailed;
        }
        var buf: [32]u8 = undefined;
        const data = Io.Dir.cwd().readFile(io, "pasta.pid", &buf) catch "";
        const reported = std.fmt.parseInt(linux.pid_t, mem.trim(u8, data, " \n"), 10) catch 0;
        if (reported == child.id.?) break;
        if (before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() > 10000) return error.PastaStartTimeout;
    }
    if (spec.networks.len != 0) local.* = try @import("links.zig").start(init, .cwd(), pid, null);
    try ready(gate.parent);
    gate.close();
    return child;
}

pub fn pasta(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len < 2) return error.Usage;
    const parent = try std.fmt.parseInt(linux.pid_t, args[0], 10);
    if (parent <= 1 or linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or linux.getppid() != parent) return error.NetworkSetupFailed;
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.append(init.arena.allocator(), "pasta");
    try argv.appendSlice(init.arena.allocator(), args[1..]);
    const err = std.process.replace(init.io, .{ .argv = argv.items });
    return switch (err) {
        error.FileNotFound => error.PastaRequired,
        else => err,
    };
}
