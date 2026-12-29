//! Scope single-label names to the caller's network memberships. Forward
//! external, qualified questions only to the existing pasta resolver.
const std = @import("std");
const linux = std.os.linux;
const mem = std.mem;
const Io = std.Io;
const Bytes = []const u8;
const Address = linux.sockaddr.in;
const Server = @This();
const Pending = struct { client: Address, original: [2]u8, token: [2]u8, expires: i64 };
const Query = struct { name: Bytes, end: usize, kind: u16 };

local: linux.fd_t,
upstream: linux.fd_t,
pending: [64]?Pending = @splat(null),

fn socket() !linux.fd_t {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.DnsSocketUnavailable;
    return @intCast(rc);
}

pub fn open(external: bool) !Server {
    const local = try socket();
    errdefer _ = linux.close(local);
    const port = mem.nativeToBig(u16, 53);
    const addr = Address{ .port = port, .addr = @bitCast([4]u8{ 127, 0, 0, 11 }) };
    if (linux.errno(linux.bind(local, @ptrCast(&addr), @sizeOf(Address))) != .SUCCESS) return error.LocalDnsAddressBusy;
    const upstream = if (external) try socket() else -1;
    errdefer if (upstream >= 0) {
        _ = linux.close(upstream);
    };
    if (external) {
        const ns = Address{ .port = port, .addr = @bitCast([4]u8{ 169, 254, 1, 1 }) };
        if (linux.errno(linux.connect(upstream, &ns, @sizeOf(Address))) != .SUCCESS) return error.UpstreamDnsUnavailable;
    }
    return .{ .local = local, .upstream = upstream };
}

pub fn close(self: *Server) void {
    _ = linux.close(self.local);
    if (self.upstream >= 0) _ = linux.close(self.upstream);
}

// A single uncompressed IN question fits in 255 octets. Local replies
// contain that question and at most one short A record (RFC 1035).
fn question(packet: Bytes, name: *[255]u8) ?Query {
    if (packet.len < 17 or packet[2] & 0xf8 != 0 or mem.readInt(u16, packet[4..6], .big) != 1) return null;
    var pos: usize = 12;
    var len: usize = 0;
    while (pos < packet.len) {
        const n = packet[pos];
        pos += 1;
        if (n == 0) break;
        if (n > 63 or pos + n > packet.len or len + n + 1 > name.len) return null;
        if (len != 0) {
            name[len] = '.';
            len += 1;
        }
        for (packet[pos .. pos + n]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
            name[len] = std.ascii.toLower(c);
            len += 1;
        }
        pos += n;
    }
    if (len == 0 or pos + 4 > packet.len or mem.readInt(u16, packet[pos + 2 ..][0..2], .big) != 1) return null;
    return .{ .name = name[0..len], .end = pos + 4, .kind = mem.readInt(u16, packet[pos..][0..2], .big) };
}

fn lookup(io: Io, dir: Io.Dir, name: Bytes) !?u8 {
    var records = dir.iterate();
    while (try records.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const slot = std.fmt.parseInt(u8, mem.cutSuffix(u8, entry.name, ".member") orelse continue, 10) catch continue;
        const file = dir.openFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer file.close(io);
        // Only a live owner holds this lock. A crash leaves stale files.
        if (try file.tryLock(io, .shared)) continue;
        var data: [2048]u8 = undefined;
        const n = try file.readPositionalAll(io, &data, 0);
        var names = mem.tokenizeScalar(u8, data[0..n], '\n');
        while (names.next()) |alias| if (std.ascii.eqlIgnoreCase(name, alias)) return slot;
    }
    return null;
}

fn send(fd: linux.fd_t, client: Address, data: Bytes) void {
    _ = linux.sendto(fd, data.ptr, data.len, linux.MSG.NOSIGNAL, @ptrCast(&client), @sizeOf(Address));
}

fn forward(self: *Server, io: Io, client: Address, data: []u8) bool {
    if (self.upstream < 0) return false;
    const now = Io.Clock.awake.now(io).toMilliseconds();
    for (&self.pending, 0..) |*slot, i| {
        if (slot.*) |old| if (old.expires > now) continue;
        var token: [2]u8 = undefined;
        io.random(&token);
        token[1] = (token[1] & 0xc0) | @as(u8, @intCast(i));
        const original = data[0..2].*;
        data[0..2].* = token;
        defer data[0..2].* = original;
        if (linux.sendto(self.upstream, data.ptr, data.len, linux.MSG.NOSIGNAL, null, 0) != data.len) return false;
        slot.* = .{ .client = client, .original = original, .token = token, .expires = now + 4000 };
        return true;
    }
    return false;
}

pub fn reply(self: *Server, io: Io) void {
    var packet: [4096]u8 = undefined;
    const size = linux.recvfrom(self.upstream, &packet, packet.len, linux.MSG.TRUNC, null, null);
    if (size < 12 or size > packet.len or packet[2] & 0x80 == 0) return;
    const slot = &self.pending[packet[1] & 63];
    const request = slot.* orelse return;
    if (!mem.eql(u8, &request.token, packet[0..2]) or request.expires < Io.Clock.awake.now(io).toMilliseconds()) return;
    slot.* = null;
    packet[0..2].* = request.original;
    send(self.local, request.client, packet[0..size]);
}

const Match = struct { prefix: u8, index: u8, ipv6: bool };

fn buildReply(packet: []u8, q: Query, matched: ?Match, local: bool, has_upstream: bool) usize {
    packet[2] = 0x84 | (packet[2] & 1);
    // RFC 4074: return NOERROR (NODATA) when the name exists for another RR family.
    packet[3] = if (matched != null) 0 else if (local or !has_upstream) 3 else 2;
    @memset(packet[6..12], 0);
    var end = q.end;
    if (matched) |m| {
        if (q.kind == 1) {
            packet[7] = 1;
            packet[end..][0..12].* = .{ 0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4 };
            packet[end + 12 ..][0..4].* = .{ 10, 231, m.prefix, m.index };
            end += 16;
        } else if (q.kind == 28 and m.ipv6) {
            packet[7] = 1;
            packet[end..][0..12].* = .{ 0xc0, 0x0c, 0, 28, 0, 1, 0, 0, 0, 1, 0, 16 };
            packet[end + 12 ..][0..16].* = .{ 0xfd, 0x7a, 0x63, 0x74, 0x72, 0x00, 0, m.prefix, 0, 0, 0, 0, 0, 0, 0, m.index };
            end += 28;
        }
    }
    return end;
}

pub fn serve(self: *Server, io: Io, devices: anytype) void {
    var client: Address = undefined;
    var len: linux.socklen_t = @sizeOf(Address);
    var packet: [4096]u8 = undefined;
    const size = linux.recvfrom(self.local, &packet, packet.len, linux.MSG.TRUNC, @ptrCast(&client), &len);
    if (size > packet.len or @as([4]u8, @bitCast(client.addr))[0] != 127) return;
    var buf: [255]u8 = undefined;
    const q = question(packet[0..size], &buf) orelse return;
    var matched: ?Match = null;
    var local = mem.findScalar(u8, q.name, '.') == null;
    for (devices) |dev| {
        var name = q.name;
        if (q.name.len > dev.ep.name.len + 1) {
            const pos = q.name.len - dev.ep.name.len;
            if (q.name[pos - 1] == '.' and std.ascii.eqlIgnoreCase(q.name[pos..], dev.ep.name)) {
                local = true;
                name = q.name[0 .. pos - 1];
            }
        }
        if (lookup(io, dev.dir, name) catch null) |index| {
            matched = .{ .prefix = dev.ep.prefix, .index = index, .ipv6 = dev.ep.ipv6 };
            break;
        }
    }
    if (matched == null and !local and self.forward(io, client, packet[0..size])) return;
    const end = buildReply(&packet, q, matched, local, self.upstream >= 0);
    send(self.local, client, packet[0..end]);
}

test "parse simple DNS questions and reject malformed lengths and compression" {
    var name: [255]u8 = undefined;
    var packet = [_]u8{ 0, 42, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 'a', 'P', 'P', 0, 0, 1, 0, 1 };
    try std.testing.expectEqualStrings("app", question(&packet, &name).?.name);
    packet[12] = 0xc0;
    try std.testing.expect(question(&packet, &name) == null);
    for (0..packet.len) |len| try std.testing.expect(question(packet[0..len], &name) == null);
}

test "DNS AAAA and RFC 4074 NODATA replies for dual-stack and IPv4-only networks" {
    var name: [255]u8 = undefined;
    var pkt: [64]u8 = @splat(0);
    const hdr = [_]u8{ 0, 99, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 3, 'a', 'p', 'p', 0, 0, 28, 0, 1 };
    @memcpy(pkt[0..hdr.len], &hdr);
    const q = question(pkt[0..hdr.len], &name).?;
    const n_v6 = buildReply(&pkt, q, .{ .prefix = 3, .index = 5, .ipv6 = true }, true, false);
    try std.testing.expectEqual(hdr.len + 28, n_v6);
    try std.testing.expectEqual(@as(u8, 0), pkt[3]); // NOERROR
    try std.testing.expectEqual(@as(u8, 1), pkt[7]); // ANCOUNT=1
    try std.testing.expectEqual(@as(u8, 0xfd), pkt[hdr.len + 12]);
    try std.testing.expectEqual(@as(u8, 3), pkt[hdr.len + 19]);
    try std.testing.expectEqual(@as(u8, 5), pkt[hdr.len + 27]);

    const n_nodata = buildReply(&pkt, q, .{ .prefix = 3, .index = 5, .ipv6 = false }, true, false);
    try std.testing.expectEqual(hdr.len, n_nodata);
    try std.testing.expectEqual(@as(u8, 0), pkt[3]); // NOERROR (NODATA, not NXDOMAIN)
    try std.testing.expectEqual(@as(u8, 0), pkt[7]); // ANCOUNT=0
}
