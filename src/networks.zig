//! Named network definitions and per-container reservations. The persistent
//! container lock serializes address assignment, attachment and pruning.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Runtime = @import("containers.zig");
const Options = @import("options.zig");
const files = @import("files.zig");
const links = @import("links.zig");
const eq = Options.eq;
const Bytes = []const u8;
pub const max_networks = 8;

pub const Endpoint = struct {
    name: Bytes,
    aliases: []const Bytes = &.{},
    key: Bytes = "",
    prefix: u8 = 0,
    address: u8 = 0,
    internal: bool = false,
    ipv6: bool = false,

    pub fn ip(self: Endpoint) [4]u8 {
        return .{ 10, 231, self.prefix, self.address };
    }

    pub fn ip6(self: Endpoint) [16]u8 {
        return .{ 0xfd, 0x7a, 0x63, 0x74, 0x72, 0x00, 0, self.prefix, 0, 0, 0, 0, 0, 0, 0, self.address };
    }

    pub fn alias(self: *Endpoint, arena: mem.Allocator, value: Bytes) !void {
        if (!Runtime.validName(value) or self.aliases.len >= 16) return error.InvalidNetworkAlias;
        for (self.aliases) |a| if (std.ascii.eqlIgnoreCase(a, value)) return error.DuplicateNetworkAlias;
        self.aliases = try mem.concat(arena, Bytes, &.{ self.aliases, &.{value} });
    }

    pub fn validate(self: Endpoint) !void {
        if (!valid(self.name) or !Runtime.validId(self.key) or self.prefix == 0 or self.prefix > 254 or self.address < 2 or self.address > 254) return error.InvalidEndpoint;
    }
};

pub fn outbound(endpoints: []const Endpoint) bool {
    for (endpoints) |e| if (!e.internal) return true;
    return endpoints.len == 0;
}

pub fn valid(name: Bytes) bool {
    return Runtime.validName(name) and !eq(name, "pasta") and !eq(name, "host") and !eq(name, "none");
}

const Network = struct {
    name: Bytes,
    key: Bytes,
    prefix: u8,
    created_at_ms: i64,
    internal: bool,
    ipv6: bool = false,
    owner: ?Bytes = null,
};

const Member = struct {
    id: Bytes,
    name: ?Bytes,
    ip: Bytes,
    ipv6: ?Bytes = null,
    aliases: []const Bytes,
    active: bool,
};

fn directory(runtime: *Runtime) !Dir {
    return files.private(runtime.init.io, .cwd(), try std.fs.path.join(runtime.arena, &.{ try files.base(runtime.init, .data), "networks" }));
}

fn read(runtime: *Runtime, dir: Dir, name: Bytes) !Network {
    if (!valid(name)) return error.InvalidNetwork;
    const net = files.read(runtime.init, dir, name, Network) catch |err| switch (err) {
        error.FileNotFound => return error.NetworkNotFound,
        else => return err,
    };
    if (!eq(net.name, name) or !Runtime.validId(net.key) or net.prefix == 0 or net.prefix == 255) return error.InvalidNetwork;
    return net;
}

fn less(_: void, a: Network, b: Network) bool {
    return mem.lessThan(u8, a.name, b.name);
}

fn list(runtime: *Runtime, dir: Dir) ![]const Network {
    var result: std.ArrayList(Network) = .empty;
    var it = dir.iterate();
    while (try it.next(runtime.init.io)) |item| {
        if (item.kind != .file or !valid(item.name)) continue;
        try result.append(runtime.arena, try read(runtime, dir, item.name));
        if (result.items.len > 254) return error.InvalidNetwork;
    }
    mem.sortUnstable(Network, result.items, {}, less);
    return result.items;
}

fn create(runtime: *Runtime, dir: Dir, name: Bytes, internal: bool, ipv6: bool, owner: ?Bytes) !void {
    if (!valid(name)) return error.InvalidNetwork;
    var taken: [256]bool = @splat(false);
    for (try list(runtime, dir)) |n| {
        if (eq(n.name, name)) return error.NetworkExists;
        taken[n.prefix] = true;
    }
    const prefix = for (1..255) |i| {
        if (!taken[i]) break i;
    } else return error.NetworkLimit;
    try files.write(runtime.init, dir, name, Network{
        .name = name,
        .key = try files.nonce(runtime.init),
        .prefix = @intCast(prefix),
        .created_at_ms = files.now(runtime.init.io),
        .internal = internal,
        .ipv6 = ipv6,
        .owner = owner,
    });
}

fn definitions(runtime: *Runtime, exclude: Bytes, key: Bytes) ![256]bool {
    var used: [256]bool = @splat(false);
    var it = runtime.data.iterate();
    while (try it.next(runtime.init.io)) |item| {
        if (item.kind != .directory or !Runtime.validId(item.name) or eq(exclude, item.name)) continue;
        const def = runtime.definition(item.name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        for (def.spec.networks) |endpoint| if (eq(endpoint.key, key)) {
            used[endpoint.address] = true;
        };
    }
    return used;
}

fn reserve(runtime: *Runtime, dir: Dir, id: Bytes, endpoint: *Endpoint) !void {
    const net = try read(runtime, dir, endpoint.name);
    const used = try definitions(runtime, id, net.key);
    endpoint.address = for (2..255) |i| {
        if (!used[i]) break @as(u8, @intCast(i));
    } else return error.NetworkFull;
    endpoint.prefix = net.prefix;
    endpoint.key = net.key;
    endpoint.internal = net.internal;
    endpoint.ipv6 = net.ipv6;
}

pub fn allocate(runtime: *Runtime, id: Bytes, spec: *Options.Spec) !void {
    if (spec.networks.len == 0) return;
    if (spec.rootfs != null or !eq(spec.network, "pasta")) return error.NamedNetworkRequiresImage;
    const io = runtime.init.io;
    const dir = try directory(runtime);
    defer dir.close(io);
    const endpoints = try runtime.arena.dupe(Endpoint, spec.networks);
    for (endpoints) |*endpoint| {
        if (spec.project) |project| {
            const info = try read(runtime, dir, endpoint.name);
            if (!eq(info.owner orelse "", project.owner)) return error.NetworkOwnedOutsideProject;
        }
        try reserve(runtime, dir, id, endpoint);
    }
    if (spec.ports.len > 0 and !outbound(endpoints)) return error.InternalNetworkCannotPublish;
    spec.networks = endpoints;
}

fn members(runtime: *Runtime, entries: []Runtime.Entry, net: Network) ![]const Member {
    var found: std.ArrayList(Member) = .empty;
    for (entries) |entry| {
        const def = runtime.definition(entry.id) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        for (def.spec.networks) |e| {
            if (!eq(e.key, net.key)) continue;
            try found.append(runtime.arena, .{
                .id = entry.id,
                .name = entry.info.name,
                .ip = try runtime.arena.print("10.231.{d}.{d}", .{ e.prefix, e.address }),
                .ipv6 = if (e.ipv6) try runtime.arena.print("fd7a:6374:7200:{x}::{x}", .{ e.prefix, e.address }) else null,
                .aliases = e.aliases,
                .active = entry.active and entry.pid != null,
            });
        }
    }
    return found.items;
}

fn change(runtime: *Runtime, dir: Dir, args: []const Bytes, attach: bool) !Bytes {
    const arena = runtime.arena;
    var pos: usize = 0;
    var ep = Endpoint{ .name = "" };
    while (attach and pos < args.len) : (pos += 1) {
        const alias = try Options.value(args, &pos, "--alias") orelse break;
        try ep.alias(arena, alias);
    }
    if (args.len != pos + 2) return error.Usage;
    ep.name = args[pos];
    const entry = try runtime.lookupLocked(args[pos + 1]);
    var def = try runtime.definition(entry.id);
    if (!eq(def.spec.network, "pasta") or def.spec.rootfs != null) return error.IncompatibleNetworkMode;
    const old = def;
    var next: std.ArrayList(Endpoint) = .empty;
    for (def.spec.networks) |e| {
        if (eq(e.name, ep.name)) {
            if (attach) return error.AlreadyConnected;
        } else try next.append(arena, e);
    }
    if (attach) {
        if (next.items.len >= max_networks) return error.NetworkLimit;
        try reserve(runtime, dir, entry.id, &ep);
        try next.append(arena, ep);
    } else if (next.items.len == def.spec.networks.len) return error.NotConnected;
    if (entry.active and outbound(old.spec.networks) != outbound(next.items)) return error.StopToChangeOutboundAccess;
    if (!outbound(next.items) and def.spec.ports.len != 0) return error.InternalNetworkCannotPublish;
    def.spec.networks = next.items;
    const file = try arena.print("{s}/definition.json", .{entry.id});
    try files.write(runtime.init, runtime.data, file, def);
    if (entry.active) {
        links.update(runtime, entry, def) catch |err| {
            try files.write(runtime.init, runtime.data, file, old);
            links.refresh(runtime, entry.id) catch {};
            return err;
        };
    }
    @import("events.zig").record(runtime.init, entry.id, entry.info.name, if (attach) "connect" else "disconnect", null);
    return entry.id;
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len == 0) return error.Usage;
    const cmd = args[0];
    const io = init.io;
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const arena = runtime.arena;
    var buf = Io.Writer.Allocating.init(arena);
    const out = &buf.writer;
    {
        const lock = try runtime.guard();
        defer lock.close(io);
        const dir = try directory(&runtime);
        defer dir.close(io);
        const name = args[args.len - 1];
        if (eq(cmd, "create")) {
            var internal = false;
            var ipv6 = true;
            var pos: usize = 1;
            while (pos + 1 < args.len) : (pos += 1) {
                const flag = args[pos];
                if (eq(flag, "--internal")) {
                    internal = true;
                } else if (eq(flag, "--ipv6") or eq(flag, "--ipv6=true")) {
                    ipv6 = true;
                } else if (eq(flag, "--ipv6=false")) {
                    ipv6 = false;
                } else return error.Usage;
            }
            if (args.len < 2 or pos != args.len - 1) return error.Usage;
            try create(&runtime, dir, name, internal, ipv6, null);
            try out.print("{s}\n", .{name});
        } else if (eq(cmd, "connect") or eq(cmd, "disconnect")) {
            const id = try change(&runtime, dir, args[1..], eq(cmd, "connect"));
            try out.print("{s}\n", .{id});
        } else {
            const entries = try runtime.scan();
            const inspect = eq(cmd, "inspect");
            const remove = eq(cmd, "rm");
            const prune = eq(cmd, "prune");
            const ls = eq(cmd, "ls");
            const quiet = ls and args.len == 2 and eq(name, "-q");
            const json = ls and args.len == 2 and eq(name, "--json");
            if (inspect or remove) {
                if (args.len != 2) return error.Usage;
            } else if ((!prune and !ls) or (!quiet and !json and args.len != 1)) return error.Usage;
            const nets = if (inspect or remove) try arena.dupe(Network, &.{try read(&runtime, dir, name)}) else try list(&runtime, dir);
            if (ls and !quiet and !json) try out.writeAll("NAME\tSUBNET\tINTERNAL\tCONTAINERS\n");
            if (json) try out.writeByte('[');
            for (nets, 0..) |net, i| {
                const peers = try members(&runtime, entries, net);
                if (remove or prune) {
                    if (peers.len > 0) {
                        if (remove) return error.NetworkInUse;
                        continue;
                    }
                    try dir.deleteFile(io, net.name);
                    try links.cleanup(init, net.key);
                    try out.print("{s}\n", .{net.name});
                } else if (inspect or json) {
                    const value = .{
                        .name = net.name,
                        .id = net.key,
                        .created_at_ms = net.created_at_ms,
                        .subnet = try arena.print("10.231.{d}.0/24", .{net.prefix}),
                        .ipv6 = net.ipv6,
                        .ipv6_subnet = if (net.ipv6) try arena.print("fd7a:6374:7200:{x}::/64", .{net.prefix}) else null,
                        .internal = net.internal,
                        .containers = peers,
                    };
                    if (json and i != 0) try out.writeByte(',');
                    try out.writeAll(try std.json.Stringify.valueAlloc(arena, value, .{}));
                    if (inspect) try out.writeByte('\n');
                } else if (quiet) try out.print("{s}\n", .{net.name}) else try out.print("{s}\t10.231.{d}.0/24\t{}\t{d}\n", .{ net.name, net.prefix, net.internal, peers.len });
            }
            if (json) try out.writeAll("]\n");
        }
    }
    try Io.File.stdout().writeStreamingAll(io, buf.written());
    return 0;
}

pub fn projectCreate(runtime: *Runtime, name: Bytes, owner: Bytes, internal: bool, ipv6: bool) !void {
    const dir = try directory(runtime);
    defer dir.close(runtime.init.io);
    const info = read(runtime, dir, name) catch |err| switch (err) {
        error.NetworkNotFound => return create(runtime, dir, name, internal, ipv6, owner),
        else => return err,
    };
    if (!eq(info.owner orelse "", owner)) return error.NetworkOwnedOutsideProject;
    if (info.internal != internal or info.ipv6 != ipv6) return error.RecreateProjectNetwork;
}

pub fn projectRemove(runtime: *Runtime, owner: Bytes) !void {
    const dir = try directory(runtime);
    defer dir.close(runtime.init.io);
    const entries = try runtime.scan();
    for (try list(runtime, dir)) |net| {
        if (!eq(net.owner orelse "", owner) or (try members(runtime, entries, net)).len != 0) continue;
        try dir.deleteFile(runtime.init.io, net.name);
        try links.cleanup(runtime.init, net.key);
    }
}
