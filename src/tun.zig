//! One private, nonpersistent IPv4 TUN interface per named network. Local
//! Unix datagrams carry packets between peers in different net namespaces.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const mem = std.mem;
const files = @import("files.zig");
const Endpoint = @import("networks.zig").Endpoint;
const Bytes = []const u8;
const Device = @This();

ep: Endpoint,
dir: Io.Dir,
member: Io.File,
tun: linux.fd_t,
socket: linux.fd_t,

fn ioctl(fd: linux.fd_t, request: u32, arg: *linux.ifreq) !void {
    if (linux.errno(linux.ioctl(fd, request, @intFromPtr(arg))) != .SUCCESS) return error.PrivateInterfaceSetupFailed;
}

fn address(ip: [4]u8) linux.sockaddr {
    var addr = linux.sockaddr{ .family = linux.AF.INET, .data = @splat(0) };
    addr.data[2..6].* = ip;
    return addr;
}

fn up(fd: linux.fd_t, req: *linux.ifreq) !void {
    try ioctl(fd, linux.SIOCGIFFLAGS, req);
    req.ifru.flags.UP = true;
    try ioctl(fd, linux.SIOCSIFFLAGS, req);
}

fn writeSysctl(path: [*:0]const u8, val: Bytes) void {
    const fd = std.posix.openat(linux.AT.FDCWD, mem.span(path), .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NOFOLLOW = true }, 0) catch return;
    defer _ = linux.close(fd);
    _ = linux.write(fd, val.ptr, val.len);
}

const In6Ifreq = extern struct {
    addr: [16]u8,
    prefixlen: u32,
    ifindex: c_int,
};

const SIOCGIFINDEX: u32 = 0x8933;

fn create(ep: Endpoint) !linux.fd_t {
    if (ep.ipv6) {
        writeSysctl("/proc/sys/net/ipv6/conf/all/disable_ipv6", "0");
        writeSysctl("/proc/sys/net/ipv6/conf/default/disable_ipv6", "0");
        writeSysctl("/proc/sys/net/ipv6/conf/default/accept_dad", "0");
    }
    const dev = std.posix.openat(linux.AT.FDCWD, "/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true }, 0) catch return error.TunDeviceUnavailable;
    errdefer _ = linux.close(dev);
    const sock = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(sock) != .SUCCESS) return error.PrivateInterfaceSetupFailed;
    const ctl: linux.fd_t = @intCast(sock);
    defer _ = linux.close(ctl);
    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..2], "lo");
    try up(ctl, &req);
    req = std.mem.zeroes(linux.ifreq);
    _ = try mem.print(&req.ifrn.name, "zctr{d}", .{ep.prefix});
    req.ifru.flags = @bitCast(@as(u16, 0x0001 | 0x1000)); // IFF_TUN | IFF_NO_PI
    try ioctl(dev, linux.IOCTL.IOW('T', 202, c_int), &req);
    req.ifru.addr = address(ep.ip());
    try ioctl(ctl, linux.SIOCSIFADDR, &req);
    req.ifru.netmask = address(.{ 255, 255, 255, 0 });
    try ioctl(ctl, linux.SIOCSIFNETMASK, &req);
    try up(ctl, &req);
    if (ep.ipv6) {
        var idx_req = std.mem.zeroes(linux.ifreq);
        @memcpy(&idx_req.ifrn.name, &req.ifrn.name);
        try ioctl(ctl, SIOCGIFINDEX, &idx_req);
        const s6 = linux.socket(linux.AF.INET6, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(s6) == .SUCCESS) {
            const ctl6: linux.fd_t = @intCast(s6);
            defer _ = linux.close(ctl6);
            var req6 = In6Ifreq{
                .addr = ep.ip6(),
                .prefixlen = 64,
                .ifindex = idx_req.ifru.ivalue,
            };
            _ = linux.ioctl(ctl6, linux.SIOCSIFADDR, @intFromPtr(&req6));
        }
    }
    return dev;
}

fn peer(dir: Io.Dir, slot: u8) linux.sockaddr.un {
    var addr = linux.sockaddr.un{ .path = @splat(0) };
    _ = mem.print(&addr.path, "/proc/self/fd/{d}/{d}.sock", .{ dir.handle, slot }) catch unreachable;
    return addr;
}

pub fn open(init: std.process.Init, root: Io.Dir, ep: Endpoint, id: Bytes, name: ?Bytes) !Device {
    const io = init.io;
    const arena = init.arena.allocator();
    try ep.validate();
    const dir = try files.private(io, root, ep.key);
    errdefer dir.close(io);
    const member = try dir.createFile(io, try arena.print("{d}.member", .{ep.address}), .{ .truncate = false, .permissions = .fromMode(0o600), .lock = .exclusive, .lock_nonblocking = true });
    errdefer member.close(io);
    const tun = try create(ep);
    errdefer _ = linux.close(tun);
    const sock = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(sock) != .SUCCESS) return error.PeerSocketUnavailable;
    const fd: linux.fd_t = @intCast(sock);
    errdefer _ = linux.close(fd);
    const addr = peer(dir, ep.address);
    const path = try arena.print("{d}.sock", .{ep.address});
    dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.PeerSocketUnavailable;
    errdefer dir.deleteFile(io, path) catch {};
    var device = Device{ .dir = dir, .member = member, .ep = ep, .tun = tun, .socket = fd };
    try device.publish(io, id, name);
    return device;
}

pub fn publish(self: Device, io: Io, id: Bytes, name: ?Bytes) !void {
    var bytes: [2048]u8 = undefined;
    var writer = Io.Writer.fixed(&bytes);
    try writer.print("{s}\n{s}\n{s}\n", .{ id, id[0..12], name orelse "" });
    for (self.ep.aliases) |a| try writer.print("{s}\n", .{a});
    const data = writer.buffered();
    try self.member.writePositionalAll(io, data, 0);
    try self.member.setLength(io, data.len);
}

pub fn close(self: Device, io: Io) void {
    _ = linux.close(self.tun);
    _ = linux.close(self.socket);
    var buf: [64]u8 = undefined;
    self.dir.deleteFile(io, mem.print(&buf, "{d}.sock", .{self.ep.address}) catch unreachable) catch {};
    self.dir.deleteFile(io, mem.print(&buf, "{d}.member", .{self.ep.address}) catch unreachable) catch {};
    self.member.close(io);
    self.dir.close(io);
}

// A point-to-point interface has no broadcast domain or ARP/NDP. Never forward
// traffic for another subnet, or an address the local endpoint does not own.
pub fn transfer(self: Device, from_tun: bool) void {
    var packet: [65536]u8 = undefined;
    const n = if (from_tun) linux.read(self.tun, &packet, packet.len) else linux.recvfrom(self.socket, &packet, packet.len, linux.MSG.TRUNC, null, null);
    if (n < 20 or n > packet.len) return;
    switch (packet[0] >> 4) {
        4 => {
            if (mem.readInt(u16, packet[2..4], .big) != n) return;
            const own = self.ep.ip();
            const src = packet[12..16];
            const dest = packet[16..20];
            if (from_tun) {
                if (!mem.eql(u8, src, &own) or !mem.eql(u8, dest[0..3], own[0..3]) or dest[3] < 2 or dest[3] == 255) return;
                const addr = peer(self.dir, dest[3]);
                _ = linux.sendto(self.socket, &packet, n, linux.MSG.NOSIGNAL, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
            } else {
                if (!mem.eql(u8, dest, &own) or !mem.eql(u8, src[0..3], own[0..3]) or src[3] < 2 or src[3] == 255) return;
                _ = linux.write(self.tun, &packet, n);
            }
        },
        6 => {
            if (!self.ep.ipv6 or n < 40) return;
            const payload_len = @as(usize, mem.readInt(u16, packet[4..6], .big));
            if (40 + payload_len != n) return;
            const own6 = self.ep.ip6();
            const src6 = packet[8..24];
            const dest6 = packet[24..40];
            if (from_tun) {
                if (!mem.eql(u8, src6, &own6) or !mem.eql(u8, dest6[0..15], own6[0..15]) or dest6[15] < 2 or dest6[15] == 255) return;
                const addr = peer(self.dir, dest6[15]);
                _ = linux.sendto(self.socket, &packet, n, linux.MSG.NOSIGNAL, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
            } else {
                if (!mem.eql(u8, dest6, &own6) or !mem.eql(u8, src6[0..15], own6[0..15]) or src6[15] < 2 or src6[15] == 255) return;
                _ = linux.write(self.tun, &packet, n);
            }
        },
        else => return,
    }
}
