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
    options: []const Bytes = &.{},
    labels: []const Bytes = &.{},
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

fn create(runtime: *Runtime, dir: Dir, name: Bytes, internal: bool, ipv6: bool, owner: ?Bytes, options: []const Bytes, labels: []const Bytes) !void {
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
        .options = options,
        .labels = labels,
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

fn matchAnchored(value: Bytes, pattern: Bytes) bool {
    const start_anchor = mem.startsWith(u8, pattern, "^");
    const end_anchor = mem.endsWith(u8, pattern, "$");
    var core = pattern;
    if (start_anchor) core = core[1..];
    if (end_anchor and core.len > 0) core = core[0 .. core.len - 1];
    if (start_anchor and end_anchor) return eq(value, core);
    if (start_anchor) return mem.startsWith(u8, value, core);
    if (end_anchor) return mem.endsWith(u8, value, core);
    return mem.find(u8, value, core) != null;
}

fn nativeOptionsObject(arena: mem.Allocator, opts: []const Bytes) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    for (opts) |raw| {
        const pair = mem.cutScalar(u8, raw, '=') orelse continue;
        try obj.put(arena, pair[0], .{ .string = pair[1] });
    }
    return .{ .object = obj };
}

const ParsedIp = union(enum) {
    v4: [4]u8,
    v6: [16]u8,
};

const ParsedCidr = struct {
    ip: ParsedIp,
    prefix: u8,
};

fn parseIpLiteral(raw: Bytes) !ParsedIp {
    if (raw.len == 0) return error.InvalidIpAddress;
    if (mem.findAny(u8, raw, "/[%] \t\r\n") != null) return error.InvalidIpAddress;
    const addr = Io.net.IpAddress.parse(raw, 0) catch return error.InvalidIpAddress;
    return switch (addr) {
        .ip4 => |v4| .{ .v4 = v4.bytes },
        .ip6 => |v6| .{ .v6 = v6.bytes },
    };
}

fn parseCidr(raw: Bytes) !ParsedCidr {
    const pair = mem.cutScalar(u8, raw, '/') orelse return error.InvalidSubnet;
    if (pair[0].len == 0 or pair[1].len == 0) return error.InvalidSubnet;
    if (mem.findNone(u8, pair[1], "0123456789") != null) return error.InvalidSubnet;
    const ip = parseIpLiteral(pair[0]) catch return error.InvalidSubnet;
    const prefix = std.fmt.parseInt(u8, pair[1], 10) catch return error.InvalidSubnet;
    const max_bits: u8 = switch (ip) {
        .v4 => 32,
        .v6 => 128,
    };
    if (prefix > max_bits) return error.InvalidSubnet;
    std.debug.assert(prefix <= max_bits);
    return .{ .ip = ip, .prefix = prefix };
}

fn bytesMatchPrefix(a: []const u8, b: []const u8, prefix: u8) bool {
    std.debug.assert(a.len == b.len);
    std.debug.assert(prefix <= a.len * 8);
    const full: usize = prefix / 8;
    const rem: u3 = @intCast(prefix % 8);
    if (!mem.eql(u8, a[0..full], b[0..full])) return false;
    if (rem == 0) return true;
    const shift: u3 = @intCast(8 - @as(u4, rem));
    const mask: u8 = @as(u8, 0xff) << shift;
    return (a[full] & mask) == (b[full] & mask);
}

fn cidrContains(cidr: ParsedCidr, ip: ParsedIp) bool {
    return switch (cidr.ip) {
        .v4 => |net| switch (ip) {
            .v4 => |addr| bytesMatchPrefix(&net, &addr, cidr.prefix),
            .v6 => false,
        },
        .v6 => |net| switch (ip) {
            .v4 => false,
            .v6 => |addr| bytesMatchPrefix(&net, &addr, cidr.prefix),
        },
    };
}

fn sameFamily(a: ParsedIp, b: ParsedIp) bool {
    return std.meta.activeTag(a) == std.meta.activeTag(b);
}

fn validateGateways(subnets: []const ParsedCidr, gateways: []const ParsedIp) !void {
    std.debug.assert(subnets.len <= 8);
    std.debug.assert(gateways.len <= 8);
    for (gateways) |gw| {
        var saw_family = false;
        var matched = false;
        for (subnets) |sub| {
            if (!sameFamily(sub.ip, gw)) continue;
            saw_family = true;
            if (cidrContains(sub, gw)) {
                matched = true;
                break;
            }
        }
        if (saw_family and !matched) return error.GatewayOutsideSubnet;
    }
}

fn optionsObject(arena: mem.Allocator, opts: []const Bytes) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "com.docker.network.driver.mtu", .{ .string = "1500" });
    for (opts) |raw| {
        const pair = mem.cutScalar(u8, raw, '=') orelse continue;
        try obj.put(arena, pair[0], .{ .string = pair[1] });
    }
    return .{ .object = obj };
}

fn labelsObject(arena: mem.Allocator, labels: []const Bytes) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    for (labels) |raw| {
        const pair = mem.cutScalar(u8, raw, '=') orelse continue;
        try obj.put(arena, pair[0], .{ .string = pair[1] });
    }
    return .{ .object = obj };
}

fn matchesLabelFilters(filters: []const Bytes, labels: []const Bytes) bool {
    for (filters) |filter| {
        const pair = mem.cutScalar(u8, filter, '=');
        const found = for (labels) |raw| {
            const kv = mem.cutScalar(u8, raw, '=') orelse continue;
            if (pair) |p| {
                if (eq(kv[0], p[0]) and eq(kv[1], p[1])) break true;
            } else if (eq(kv[0], filter)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

fn dockerNetworkJson(
    arena: mem.Allocator,
    runtime: *Runtime,
    entries: []Runtime.Entry,
    net: Network,
) !std.json.Value {
    var cfg_arr = std.json.Array.init(arena);
    var v4 = std.json.ObjectMap.empty;
    try v4.put(arena, "Subnet", .{ .string = try arena.print("10.231.{d}.0/24", .{net.prefix}) });
    try v4.put(arena, "Gateway", .{ .string = try arena.print("10.231.{d}.1", .{net.prefix}) });
    try cfg_arr.append(.{ .object = v4 });
    if (net.ipv6) {
        var v6 = std.json.ObjectMap.empty;
        try v6.put(arena, "Subnet", .{ .string = try arena.print("fd7a:6374:7200:{x}::/64", .{net.prefix}) });
        try v6.put(arena, "Gateway", .{ .string = try arena.print("fd7a:6374:7200:{x}::1", .{net.prefix}) });
        try cfg_arr.append(.{ .object = v6 });
    }
    const peers = try members(runtime, entries, net);
    var conts = std.json.ObjectMap.empty;
    for (peers) |m| {
        var cobj = std.json.ObjectMap.empty;
        try cobj.put(arena, "Name", .{ .string = m.name orelse m.id });
        try cobj.put(arena, "IPv4Address", .{ .string = try arena.print("{s}/24", .{m.ip}) });
        if (m.ipv6) |ip6| try cobj.put(arena, "IPv6Address", .{ .string = try arena.print("{s}/64", .{ip6}) });
        try conts.put(arena, m.id, .{ .object = cobj });
    }
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "Name", .{ .string = net.name });
    try obj.put(arena, "Id", .{ .string = net.key });
    try obj.put(arena, "Driver", .{ .string = "bridge" });
    try obj.put(arena, "Scope", .{ .string = "local" });
    try obj.put(arena, "EnableIPv6", .{ .bool = net.ipv6 });
    try obj.put(arena, "Internal", .{ .bool = net.internal });
    try obj.put(arena, "Options", try optionsObject(arena, net.options));
    try obj.put(arena, "Labels", try labelsObject(arena, net.labels));
    var ipam = std.json.ObjectMap.empty;
    try ipam.put(arena, "Driver", .{ .string = "default" });
    try ipam.put(arena, "Config", .{ .array = cfg_arr });
    try obj.put(arena, "IPAM", .{ .object = ipam });
    try obj.put(arena, "Containers", .{ .object = conts });
    return .{ .object = obj };
}

fn syntheticBridge(arena: mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap.empty;
    try obj.put(arena, "Name", .{ .string = "bridge" });
    try obj.put(arena, "Id", .{ .string = "00000000000000000000000000000000" });
    try obj.put(arena, "Driver", .{ .string = "bridge" });
    try obj.put(arena, "Scope", .{ .string = "local" });
    try obj.put(arena, "EnableIPv6", .{ .bool = false });
    try obj.put(arena, "Internal", .{ .bool = false });
    try obj.put(arena, "Options", try optionsObject(arena, &.{}));
    try obj.put(arena, "Labels", .{ .object = std.json.ObjectMap.empty });
    var ipam = std.json.ObjectMap.empty;
    try ipam.put(arena, "Driver", .{ .string = "default" });
    try ipam.put(arena, "Config", .{ .array = std.json.Array.init(arena) });
    try obj.put(arena, "IPAM", .{ .object = ipam });
    try obj.put(arena, "Containers", .{ .object = std.json.ObjectMap.empty });
    return .{ .object = obj };
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    return runMode(init, args, false);
}

pub fn runMode(init: std.process.Init, args: []const Bytes, docker_mode: bool) !u8 {
    if (args.len == 0) return error.Usage;
    const cmd = args[0];
    const io = init.io;
    const tmpl_mod = @import("template.zig");
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const arena = runtime.arena;
    var buf = Io.Writer.Allocating.init(arena);
    const out = &buf.writer;
    var rc: u8 = 0;
    {
        const lock = try runtime.guard();
        defer lock.close(io);
        const dir = try directory(&runtime);
        defer dir.close(io);
        if (eq(cmd, "create")) {
            var internal = false;
            var ipv6 = true;
            var net_opts: std.ArrayList(Bytes) = .empty;
            var raw_labels: std.ArrayList(Bytes) = .empty;
            var subnets: std.ArrayList(ParsedCidr) = .empty;
            var gateways: std.ArrayList(ParsedIp) = .empty;
            var pos: usize = 1;
            while (pos + 1 < args.len) : (pos += 1) {
                const flag = args[pos];
                if (eq(flag, "--internal")) {
                    internal = true;
                } else if (eq(flag, "--ipv6") or eq(flag, "--ipv6=true")) {
                    ipv6 = true;
                } else if (eq(flag, "--ipv6=false")) {
                    ipv6 = false;
                } else if (try Options.value(args, &pos, "--driver") orelse try Options.value(args, &pos, "-d")) |drv| {
                    if (!eq(drv, "bridge") and !eq(drv, "zctr")) return error.UnsupportedNetworkDriver;
                } else if (try Options.value(args, &pos, "--opt") orelse try Options.value(args, &pos, "-o")) |kv| {
                    if (mem.cutScalar(u8, kv, '=') == null or net_opts.items.len >= 32) return error.InvalidNetworkOption;
                    try net_opts.append(arena, kv);
                } else if (try Options.value(args, &pos, "--label")) |kv| {
                    try raw_labels.append(arena, kv);
                } else if (try Options.value(args, &pos, "--subnet")) |v| {
                    if (subnets.items.len >= 8) return error.InvalidNetworkOption;
                    try subnets.append(arena, try parseCidr(v));
                } else if (try Options.value(args, &pos, "--gateway")) |v| {
                    if (gateways.items.len >= 8) return error.InvalidNetworkOption;
                    const gw = parseIpLiteral(v) catch return error.InvalidGateway;
                    try gateways.append(arena, gw);
                } else return error.Usage;
            }
            if (args.len < 2 or pos != args.len - 1) return error.Usage;
            try validateGateways(subnets.items, gateways.items);
            const labels = try Options.mergeLabels(arena, null, raw_labels.items);
            const name = args[pos];
            try create(&runtime, dir, name, internal, ipv6, null, net_opts.items, labels);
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
            var quiet = false;
            var json = false;
            var fmt: ?Bytes = null;
            var name_filter: ?Bytes = null;
            var driver_filter: ?Bytes = null;
            var label_filters: std.ArrayList(Bytes) = .empty;
            var targets: std.ArrayList(Bytes) = .empty;
            if (ls) {
                var pos: usize = 1;
                while (pos < args.len) : (pos += 1) {
                    const a = args[pos];
                    if (eq(a, "-q") or eq(a, "--quiet")) {
                        quiet = true;
                    } else if (eq(a, "--json")) {
                        json = true;
                    } else if (try Options.value(args, &pos, "--filter")) |raw| {
                        const pair = mem.cutScalar(u8, raw, '=') orelse return error.InvalidFilter;
                        if (eq(pair[0], "name")) {
                            name_filter = pair[1];
                        } else if (eq(pair[0], "driver")) {
                            driver_filter = pair[1];
                        } else if (eq(pair[0], "label")) {
                            try label_filters.append(arena, pair[1]);
                        } else return error.InvalidFilter;
                    } else if (try Options.value(args, &pos, "--format") orelse try Options.value(args, &pos, "-f")) |raw| {
                        // On `network ls`, `-f` may be either `--filter` (KEY=VAL) or Docker's format.
                        if (eq(a, "-f") or (mem.startsWith(u8, a, "-f") and !mem.startsWith(u8, raw, "{{"))) {
                            if (mem.cutScalar(u8, raw, '=')) |pair| {
                                if (eq(pair[0], "name")) {
                                    name_filter = pair[1];
                                } else if (eq(pair[0], "driver")) {
                                    driver_filter = pair[1];
                                } else if (eq(pair[0], "label")) {
                                    try label_filters.append(arena, pair[1]);
                                } else return error.InvalidFilter;
                                continue;
                            }
                        }
                        if (eq(mem.trim(u8, raw, " \t"), "json") or eq(mem.trim(u8, raw, " \t"), "{{json .}}")) {
                            json = true;
                        } else {
                            fmt = try tmpl_mod.expandEscapes(arena, raw);
                        }
                    } else return error.Usage;
                }
            } else if (inspect) {
                var pos: usize = 1;
                while (pos < args.len) : (pos += 1) {
                    const a = args[pos];
                    if (try Options.value(args, &pos, "--format") orelse try Options.value(args, &pos, "-f")) |raw| {
                        fmt = try tmpl_mod.expandEscapes(arena, raw);
                    } else if (mem.startsWith(u8, a, "-")) {
                        return error.Usage;
                    } else {
                        try targets.append(arena, a);
                    }
                }
                if (targets.items.len == 0) return error.Usage;
            } else if (remove) {
                if (args.len != 2) return error.Usage;
                try targets.append(arena, args[1]);
            } else if (!prune or args.len != 1) {
                return error.Usage;
            }

            if (inspect and (docker_mode or fmt != null)) {
                var vals: std.ArrayList(std.json.Value) = .empty;
                for (targets.items) |tname| {
                    const val = blk: {
                        const found = read(&runtime, dir, tname) catch |err| {
                            if (err == error.NetworkNotFound and eq(tname, "bridge")) {
                                break :blk try syntheticBridge(arena);
                            }
                            if (err == error.NetworkNotFound and docker_mode) {
                                std.debug.print("Error: No such network: {s}\n", .{tname});
                                rc = 1;
                                continue;
                            }
                            return err;
                        };
                        break :blk try dockerNetworkJson(arena, &runtime, entries, found);
                    };
                    try vals.append(arena, val);
                }
                if (fmt) |tmpl| {
                    for (vals.items) |val| {
                        try out.writeAll(try tmpl_mod.render(arena, tmpl, .{ .root = val }));
                        try out.writeByte('\n');
                    }
                } else if (rc == 0) {
                    try out.writeAll(try std.json.Stringify.valueAlloc(arena, vals.items, .{}));
                    try out.writeByte('\n');
                }
            } else {
                const nets = if (inspect or remove) blk: {
                    var selected: std.ArrayList(Network) = .empty;
                    for (targets.items) |tname| {
                        try selected.append(arena, try read(&runtime, dir, tname));
                    }
                    break :blk selected.items;
                } else try list(&runtime, dir);
                const array_mode = json or (inspect and nets.len > 1);
                if (ls and !quiet and !json and fmt == null) try out.writeAll("NAME\tSUBNET\tINTERNAL\tCONTAINERS\n");
                if (array_mode) try out.writeByte('[');
                var emitted: usize = 0;
                for (nets) |net| {
                    if (ls) {
                        if (name_filter) |pat| if (!matchAnchored(net.name, pat)) continue;
                        if (driver_filter) |drv| if (!eq(drv, "bridge") and !eq(drv, "zctr")) continue;
                        if (label_filters.items.len > 0 and !matchesLabelFilters(label_filters.items, net.labels)) continue;
                    }
                    const peers = try members(&runtime, entries, net);
                    if (remove or prune) {
                        if (peers.len > 0) {
                            if (remove) return error.NetworkInUse;
                            continue;
                        }
                        try dir.deleteFile(io, net.name);
                        try links.cleanup(init, net.key);
                        try out.print("{s}\n", .{net.name});
                    } else if (ls and fmt != null) {
                        var row = std.json.ObjectMap.empty;
                        try row.put(arena, "ID", .{ .string = net.key });
                        try row.put(arena, "Name", .{ .string = net.name });
                        try row.put(arena, "Driver", .{ .string = "bridge" });
                        try row.put(arena, "Scope", .{ .string = "local" });
                        try out.writeAll(try tmpl_mod.render(arena, fmt.?, .{ .root = .{ .object = row } }));
                        try out.writeByte('\n');
                    } else if (inspect or json) {
                        const value = .{
                            .name = net.name,
                            .id = net.key,
                            .created_at_ms = net.created_at_ms,
                            .subnet = try arena.print("10.231.{d}.0/24", .{net.prefix}),
                            .ipv6 = net.ipv6,
                            .ipv6_subnet = if (net.ipv6) try arena.print("fd7a:6374:7200:{x}::/64", .{net.prefix}) else null,
                            .internal = net.internal,
                            .options = try nativeOptionsObject(arena, net.options),
                            .labels = try labelsObject(arena, net.labels),
                            .containers = peers,
                        };
                        if (array_mode and emitted != 0) try out.writeByte(',');
                        try out.writeAll(try std.json.Stringify.valueAlloc(arena, value, .{}));
                        if (inspect and !array_mode) try out.writeByte('\n');
                        emitted += 1;
                    } else if (quiet) {
                        try out.print("{s}\n", .{net.name});
                    } else {
                        try out.print("{s}\t10.231.{d}.0/24\t{}\t{d}\n", .{ net.name, net.prefix, net.internal, peers.len });
                    }
                }
                if (array_mode) try out.writeAll("]\n");
            }
        }
    }
    if (buf.written().len > 0) try Io.File.stdout().writeStreamingAll(io, buf.written());
    return rc;
}

pub fn projectCreate(runtime: *Runtime, name: Bytes, owner: Bytes, internal: bool, ipv6: bool) !void {
    const dir = try directory(runtime);
    defer dir.close(runtime.init.io);
    const info = read(runtime, dir, name) catch |err| switch (err) {
        error.NetworkNotFound => return create(runtime, dir, name, internal, ipv6, owner, &.{}, &.{}),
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

test "parseCidr and validateGateways enforce IPv4 and IPv6 bounds" {
    const v4 = try parseCidr("10.20.0.0/24");
    const gw_ok = try parseIpLiteral("10.20.0.1");
    const gw_bad = try parseIpLiteral("10.21.0.1");
    try std.testing.expect(cidrContains(v4, gw_ok));
    try std.testing.expect(!cidrContains(v4, gw_bad));
    try validateGateways(&.{v4}, &.{gw_ok});
    try std.testing.expectError(error.GatewayOutsideSubnet, validateGateways(&.{v4}, &.{gw_bad}));

    const v6 = try parseCidr("fc00:f853:ccd:e793::/64");
    const gw6_ok = try parseIpLiteral("fc00:f853:ccd:e793::1");
    const gw6_bad = try parseIpLiteral("fc00:f853:ccd:e794::1");
    try std.testing.expect(cidrContains(v6, gw6_ok));
    try std.testing.expect(!cidrContains(v6, gw6_bad));
    try validateGateways(&.{ v4, v6 }, &.{ gw_ok, gw6_ok });
    try std.testing.expectError(error.GatewayOutsideSubnet, validateGateways(&.{v6}, &.{gw6_bad}));

    try std.testing.expectError(error.InvalidSubnet, parseCidr("not-a-cidr"));
    try std.testing.expectError(error.InvalidSubnet, parseCidr("10.0.0.0/33"));
    try std.testing.expectError(error.InvalidSubnet, parseCidr("fc00::/129"));
    try std.testing.expectError(error.InvalidSubnet, parseCidr("10.0.0.0/"));
    try std.testing.expectError(error.InvalidIpAddress, parseIpLiteral("10.0.0.1/24"));
    try std.testing.expectError(error.InvalidIpAddress, parseIpLiteral("bad-ip"));
}
