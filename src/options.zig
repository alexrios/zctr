//! Parse engine flags only up to IMAGE. The rest belongs to the workload.
const std = @import("std");
const policy_spec = @import("policy.zig");
const image = @import("image.zig");
const Runtime = @import("containers.zig");
const cg = @import("cgroups.zig");
const networks = @import("networks.zig");
const Network = @import("network.zig");
const volumes = @import("volumes.zig");
const Log = @import("logs.zig");
const files = @import("files.zig");
const linux = std.os.linux;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);
const Options = @This();
const Config = @import("config.zig");

detached: bool = false,
remove: bool = false,
name: ?Bytes = null,
log: ?Log.Config = null,
policy: image.Policy = .missing,
platform: ?image.Platform = null,
local: bool = false,
target: Bytes = "",
command: []const Bytes = &.{},
env: List = .empty,
env_files: List = .empty,
default_env: []const Bytes = &.{},
workdir: ?Bytes = null,
entrypoint: ?Bytes = null,
entrypoint_args: ?[]const Bytes = null,
clear_command: bool = false,
user: ?Bytes = null,
stop_signal: ?u8 = null,
spec: Spec = .{},
health: policy_spec.Overrides = .{},

pub const Project = struct { name: Bytes, owner: Bytes, service: Bytes, hash: Bytes };

pub const Spec = struct {
    project: ?Project = null,
    argv: []const Bytes = &.{},
    env: []const Bytes = &.{},
    cwd: Bytes = "/",
    hostname: Bytes = "zctr",
    user: Bytes = "",
    groups: []const Bytes = &.{},
    userns: Config.Userns = .auto,
    privileged: bool = false,
    seccomp_unconfined: bool = false,
    cgroupns: enum { host, private } = .host,
    sysctls: []const Bytes = &.{},
    devices: []const Bytes = &.{},
    keep_uid: u32 = 0,
    keep_gid: u32 = 0,
    uid_count: u32 = 0,
    gid_count: u32 = 0,
    build_step: bool = false,
    interactive: bool = false,
    tty: bool = false,
    discard_logs: bool = false,
    read_only: bool = false,
    rootfs: ?Bytes = null,
    root_identity: ?struct { inode: u64, major: u32, minor: u32 } = null,
    digest: ?Bytes = null,
    stop_signal: u8 = 15,
    stop_timeout: u16 = 3,
    health: ?policy_spec.Health = null,
    restart: policy_spec.Restart = .{},
    network: Bytes = "pasta",
    networks: []const networks.Endpoint = &.{},
    ports: []const Network.Port = &.{},
    limits: cg.Limits = .{},
    ulimits: []const cg.Limit = &.{},
    mounts: []const volumes.Mount = &.{},
    tmpfs: []const Bytes = &.{},
    caps_add: []const Bytes = &.{},
    caps_drop: []const Bytes = &.{},
    labels: []const Bytes = &.{},
    annotations: []const Bytes = &.{},
    shm_size: ?Bytes = null,
    extra_hosts: []const Bytes = &.{},
    build_mounts: []const @import("buildmounts.zig").Spec = &.{},
    compose_mounts: []const @import("buildmounts.zig").Spec = &.{},
};

pub fn validHostName(host: Bytes) bool {
    if (host.len == 0 or host.len > 253) return false;
    if (host[0] == '.' or host[0] == '-' or host[host.len - 1] == '.' or host[host.len - 1] == '-') return false;
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return false;
    }
    return true;
}

pub fn parseAddHost(raw: Bytes) !Bytes {
    const pair = std.mem.cutScalar(u8, raw, ':') orelse return error.InvalidAddHost;
    if (!validHostName(pair[0]) or pair[1].len == 0) return error.InvalidAddHost;
    if (!eq(pair[1], "host-gateway")) {
        _ = std.Io.net.IpAddress.parse(pair[1], 0) catch return error.InvalidAddHost;
    }
    return raw;
}

pub fn usesHostGateway(extra_hosts: []const Bytes) bool {
    for (extra_hosts) |entry| {
        const pair = std.mem.cutScalar(u8, entry, ':') orelse continue;
        if (eq(pair[1], "host-gateway")) return true;
    }
    return false;
}

// Linux glibc/Docker/Podman/systemd define SIGRTMIN=34 and SIGRTMAX=64.
// zctr links musl (whose C SIGRTMIN is 35), so hardcode the ABI numbers.
const rt_signal_min: u8 = 34;
const rt_signal_max: u8 = 64;

comptime {
    std.debug.assert(rt_signal_min < rt_signal_max);
    std.debug.assert(rt_signal_max <= 64);
}

fn parseSignalOffset(raw: Bytes) !u8 {
    if (raw.len == 0 or raw.len > 2) return error.InvalidSignal;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidSignal;
    }
    const offset = std.fmt.parseInt(u8, raw, 10) catch return error.InvalidSignal;
    const max_offset: u8 = rt_signal_max - rt_signal_min;
    if (offset > max_offset) return error.InvalidSignal;
    return offset;
}

pub fn signal(name: Bytes) !u8 {
    var upper_buf: [16]u8 = undefined;
    if (name.len == 0 or name.len > upper_buf.len) return error.InvalidSignal;
    for (name, 0..) |c, i| {
        upper_buf[i] = std.ascii.toUpper(c);
    }
    const upper = upper_buf[0..name.len];
    const short = std.mem.cutPrefix(u8, upper, "SIG") orelse upper;
    if (short.len == 0) return error.InvalidSignal;
    if (std.meta.stringToEnum(linux.SIG, short)) |sig| return @intCast(@backingInt(sig));
    if (eq(short, "CLD")) return @intCast(@backingInt(linux.SIG.CHLD));
    if (eq(short, "IOT")) return @intCast(@backingInt(linux.SIG.ABRT));
    if (eq(short, "POLL")) return @intCast(@backingInt(linux.SIG.IO));
    if (eq(short, "RTMIN")) return rt_signal_min;
    if (std.mem.cutPrefix(u8, short, "RTMIN+")) |rest| {
        return rt_signal_min + try parseSignalOffset(rest);
    }
    if (eq(short, "RTMAX")) return rt_signal_max;
    if (std.mem.cutPrefix(u8, short, "RTMAX-")) |rest| {
        return rt_signal_max - try parseSignalOffset(rest);
    }
    for (short) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidSignal;
    }
    const n = std.fmt.parseInt(u8, short, 10) catch return error.InvalidSignal;
    if (n == 0 or n > rt_signal_max) return error.InvalidSignal;
    std.debug.assert(n >= 1);
    std.debug.assert(n <= 64);
    return n;
}

pub fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn value(args: []const Bytes, pos: *usize, comptime key: Bytes) !?Bytes {
    const arg = args[pos.*];
    if (std.mem.cutPrefix(u8, arg, key ++ "=")) |v| return v;
    if (key.len == 2 and arg.len > 2 and std.mem.startsWith(u8, arg, key)) return arg[2..];
    if (!eq(arg, key)) return null;
    pos.* += 1;
    if (pos.* == args.len) return error.Usage;
    return args[pos.*];
}

const Mode = enum { run, create, exec };

pub fn parse(init: std.process.Init, args: []const Bytes, mode: Mode) !Options {
    return configured(init, args, mode, .{});
}

const max_sysctls: usize = 64;
const max_devices: usize = 32;

fn validateSysctl(raw: Bytes) !struct { key: Bytes, val: Bytes } {
    std.debug.assert(max_sysctls > 0);
    const pair = std.mem.cutScalar(u8, raw, '=') orelse return error.InvalidSysctl;
    const key = pair[0];
    const val = pair[1];
    if (key.len == 0 or key.len > 128 or val.len > 256) return error.InvalidSysctl;
    if (std.mem.findAny(u8, val, "\x00\r\n") != null) return error.InvalidSysctl;
    if (key[0] == '.' or key[key.len - 1] == '.' or std.mem.find(u8, key, "..") != null) {
        return error.InvalidSysctl;
    }
    for (key) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') {
            return error.InvalidSysctl;
        }
    }
    const allowed_prefixes = [_]Bytes{
        "net.",
        "fs.mqueue.",
        "kernel.shm",
        "kernel.sem",
        "kernel.msg",
    };
    const ok = for (allowed_prefixes) |prefix| {
        if (std.mem.startsWith(u8, key, prefix)) break true;
    } else false;
    if (!ok) return error.InvalidSysctl;
    std.debug.assert(key.len > 0);
    return .{ .key = key, .val = val };
}

fn parseDevice(arena: std.mem.Allocator, raw: Bytes) !Bytes {
    std.debug.assert(max_devices > 0);
    std.debug.assert(raw.len > 0);
    var parts = std.mem.splitScalar(u8, raw, ':');
    const host = parts.next() orelse return error.UnsupportedDevice;
    const dest_raw = parts.next();
    const perm_raw = parts.next();
    if (parts.next() != null) return error.UnsupportedDevice;
    const dest = if (dest_raw) |d| (if (d.len > 0) d else host) else host;
    var perm_ok = true;
    if (perm_raw) |perm| {
        if (perm.len == 0 or perm.len > 3) return error.UnsupportedDevice;
        if (std.mem.findNone(u8, perm, "rwm") != null) return error.UnsupportedDevice;
        for (perm, 0..) |c, idx| {
            if (std.mem.findScalar(u8, perm[idx + 1 ..], c) != null) return error.UnsupportedDevice;
        }
        // Linux may_open() skips MS_RDONLY on S_ISCHR nodes and rootless userns cannot
        // attach cgroup v2 eBPF device filters, so reject non-rw masks fail-closed.
        if (std.mem.findScalar(u8, perm, 'r') == null or
            std.mem.findScalar(u8, perm, 'w') == null)
        {
            perm_ok = false;
        }
    }
    if (!perm_ok) return error.UnsupportedDevice;
    const allowed = [_]Bytes{
        "/dev/fuse",
        "/dev/net/tun",
        "/dev/null",
        "/dev/zero",
        "/dev/full",
        "/dev/random",
        "/dev/urandom",
        "/dev/tty",
    };
    const ok = for (allowed) |item| {
        if (eq(host, item)) break true;
    } else false;
    if (!ok) return error.UnsupportedDevice;
    if (!std.mem.startsWith(u8, dest, "/dev/")) return error.UnsupportedDevice;
    files.absolute(dest) catch return error.UnsupportedDevice;
    if (eq(dest, "/dev") or eq(dest, "/dev/pts") or eq(dest, "/dev/shm")) {
        return error.UnsupportedDevice;
    }
    if (std.mem.startsWith(u8, dest, "/dev/pts/") or std.mem.startsWith(u8, dest, "/dev/shm/")) {
        return error.UnsupportedDevice;
    }
    std.debug.assert(dest[0] == '/');
    return arena.print("{s}:{s}", .{ host, dest });
}

fn putSysctl(arena: std.mem.Allocator, map: *std.StringArrayHashMapUnmanaged(Bytes), raw: Bytes) !void {
    const kv = try validateSysctl(raw);
    if (!map.contains(kv.key) and map.count() >= max_sysctls) return error.TooManySysctls;
    try map.put(arena, kv.key, kv.val);
}

pub fn configured(init: std.process.Init, args: []const Bytes, mode: Mode, cfg: Config) !Options {
    const arena = init.arena.allocator();
    var opt: Options = .{ .workdir = cfg.workdir, .policy = cfg.pull, .default_env = cfg.env };
    opt.spec.stop_timeout = cfg.stop_timeout;
    opt.spec.userns = cfg.userns;
    var userns_explicit = false;
    if (cfg.hostname) |hostname| opt.spec.hostname = hostname;
    const logging = try cfg.logging();
    var pos: usize = 0;
    var tmpfs: List = .empty;
    var mounts: std.ArrayList(volumes.Mount) = .empty;
    var ulimits: std.ArrayList(cg.Limit) = .empty;
    var ports: std.ArrayList(Network.Port) = .empty;
    var network: ?Bytes = null;
    var endpoints: std.ArrayList(networks.Endpoint) = .empty;
    var groups: List = .empty;
    var caps_add: List = .empty;
    var caps_drop: List = .empty;
    var labels: List = .empty;
    var extra_hosts: List = .empty;
    var sysctl_map = std.StringArrayHashMapUnmanaged(Bytes).empty;
    var devices: List = .empty;
    var cgroupns_explicit = false;
    while (pos < args.len) : (pos += 1) {
        const arg = args[pos];
        if (eq(arg, "--")) {
            pos += 1;
            break;
        }
        if (arg.len == 0 or arg[0] != '-') break;
        if (arg.len > 1 and arg[1] != '-' and std.mem.findNone(u8, arg[1..], "dit") == null) {
            for (arg[1..]) |c| switch (c) {
                'd' => opt.detached = true,
                'i' => opt.spec.interactive = true,
                't' => opt.spec.tty = true,
                else => unreachable,
            };
            continue;
        }
        if (eq(arg, "--detach")) {
            opt.detached = true;
        } else if (eq(arg, "--interactive")) {
            opt.spec.interactive = true;
        } else if (eq(arg, "--tty")) {
            opt.spec.tty = true;
        } else if (try value(args, &pos, "--env") orelse try value(args, &pos, "-e")) |v| {
            try opt.env.append(arena, v);
        } else if (try value(args, &pos, "--env-file")) |v| {
            try opt.env_files.append(arena, v);
        } else if (try value(args, &pos, "--workdir") orelse try value(args, &pos, "-w")) |v| {
            files.absolute(v) catch return error.InvalidWorkingDirectory;
            opt.workdir = v;
        } else if (try value(args, &pos, "--user") orelse try value(args, &pos, "-u")) |v| {
            if (v.len == 0) return error.InvalidUser;
            opt.user = v;
        } else if (eq(arg, "--privileged")) {
            opt.spec.privileged = true;
        } else if (mode == .exec) {
            return error.Usage;
        } else if (try value(args, &pos, "--security-opt")) |v| {
            if (eq(v, "seccomp=unconfined")) {
                opt.spec.seccomp_unconfined = true;
            } else if (!eq(v, "apparmor=unconfined") and !eq(v, "label=disable") and !eq(v, "no-new-privileges") and !eq(v, "no-new-privileges=true") and !eq(v, "no-new-privileges:true")) {
                return error.InvalidSecurityOpt;
            }
        } else if (try value(args, &pos, "--cgroupns")) |v| {
            opt.spec.cgroupns = std.meta.stringToEnum(@TypeOf(opt.spec.cgroupns), v) orelse return error.InvalidCgroupNamespace;
            cgroupns_explicit = true;
        } else if (try value(args, &pos, "--sysctl")) |v| {
            try putSysctl(arena, &sysctl_map, v);
        } else if (try value(args, &pos, "--device")) |v| {
            if (devices.items.len >= max_devices) return error.TooManyDevices;
            try devices.append(arena, try parseDevice(arena, v));
        } else if (eq(arg, "--init=false")) {
            continue;
        } else if (eq(arg, "--init") or eq(arg, "--init=true")) {
            return error.InitUnsupported;
        } else if (std.mem.startsWith(u8, arg, "--init=")) {
            return error.Usage;
        } else if (try opt.spec.limits.parse(arena, args, &pos)) {
            continue;
        } else if (try value(args, &pos, "--ulimit")) |v| {
            const limit = try cg.Limit.parse(arena, v);
            for (ulimits.items) |prev| if (eq(prev.type, limit.type)) return error.DuplicateUlimit;
            try ulimits.append(arena, limit);
        } else if (eq(arg, "--rm")) {
            opt.remove = true;
        } else if (eq(arg, "--read-only")) {
            opt.spec.read_only = true;
        } else if (try value(args, &pos, "--name")) |v| {
            if (opt.name != null) return error.Usage;
            if (!Runtime.validName(v)) return error.InvalidContainerName;
            opt.name = v;
        } else if (try value(args, &pos, "--entrypoint")) |v| {
            opt.entrypoint = v;
        } else if (try value(args, &pos, "--hostname") orelse try value(args, &pos, "-h")) |v| {
            if (!Runtime.validName(v) or std.mem.findScalar(u8, v, '_') != null) return error.InvalidHostname;
            opt.spec.hostname = v;
        } else if (try value(args, &pos, "--userns")) |v| {
            opt.spec.userns = std.meta.stringToEnum(@TypeOf(opt.spec.userns), v) orelse return error.InvalidUserNamespace;
            userns_explicit = true;
        } else if (try value(args, &pos, "--group-add")) |v| {
            try groups.append(arena, v);
        } else if (try value(args, &pos, "--cap-add")) |v| {
            try caps_add.append(arena, v);
        } else if (try value(args, &pos, "--cap-drop")) |v| {
            try caps_drop.append(arena, v);
        } else if (try value(args, &pos, "--label") orelse try value(args, &pos, "-l")) |v| {
            try labels.append(arena, v);
        } else if (try value(args, &pos, "--add-host")) |v| {
            try extra_hosts.append(arena, try parseAddHost(v));
        } else if (eq(arg, "--host-gateway")) {
            try extra_hosts.append(arena, "host.docker.internal:host-gateway");
            try extra_hosts.append(arena, "host.containers.internal:host-gateway");
        } else if (try opt.health.parse(arena, args, &pos)) {
            continue;
        } else if (try value(args, &pos, "--restart")) |v| {
            opt.spec.restart = try policy_spec.Restart.parse(v);
        } else if (try value(args, &pos, "--stop-signal")) |v| {
            opt.stop_signal = try signal(v);
        } else if (try value(args, &pos, "--stop-timeout")) |v| {
            opt.spec.stop_timeout = std.fmt.parseInt(u16, v, 10) catch return error.InvalidStopTimeout;
        } else if (try value(args, &pos, "--network") orelse try value(args, &pos, "--net")) |v| {
            if (eq(v, "pasta") or eq(v, "none") or eq(v, "host")) {
                if (endpoints.items.len > 0 or network != null) return error.IncompatibleNetworkMode;
                network = v;
            } else {
                if (!networks.valid(v) or network != null) return error.InvalidNetwork;
                if (endpoints.items.len >= networks.max_networks) return error.NetworkLimit;
                for (endpoints.items) |ep| if (eq(v, ep.name)) return error.AlreadyConnected;
                try endpoints.append(arena, .{ .name = v });
            }
        } else if (try value(args, &pos, "--network-alias")) |v| {
            if (endpoints.items.len == 0) return error.NamedNetworkRequired;
            try endpoints.items[endpoints.items.len - 1].alias(arena, v);
        } else if (try value(args, &pos, "--publish") orelse try value(args, &pos, "-p")) |v| {
            const port = try Network.Port.parse(init.io, v);
            for (ports.items) |p| if (port.host_port == p.host_port and port.protocol == p.protocol and eq(port.host_ip, p.host_ip)) return error.DuplicatePort;
            if (ports.items.len >= 128) return error.TooManyPorts;
            try ports.append(arena, port);
        } else if (try value(args, &pos, "-v") orelse try value(args, &pos, "--volume")) |v| {
            try mounts.append(arena, try volumes.Mount.parse(init, v, false));
        } else if (try value(args, &pos, "--mount")) |v| {
            try mounts.append(arena, try volumes.Mount.parse(init, v, true));
        } else if (try value(args, &pos, "--tmpfs")) |v| {
            try tmpfs.append(arena, v);
        } else if (try value(args, &pos, "--shm-size")) |v| {
            if (try Log.Config.parseSize(v) == 0) return error.InvalidShmSize;
            opt.spec.shm_size = v;
        } else if (try value(args, &pos, "--log-driver")) |v| {
            if (!eq(v, "local") and !eq(v, "none")) return error.InvalidLogDriver;
            opt.spec.discard_logs = eq(v, "none");
        } else if (try value(args, &pos, "--log-max-size")) |v| {
            if (opt.log == null) opt.log = logging orelse Log.Config{};
            opt.log.?.size = try Log.Config.parseSize(v);
        } else if (try value(args, &pos, "--log-max-files")) |v| {
            if (opt.log == null) opt.log = logging orelse Log.Config{};
            opt.log.?.files = std.fmt.parseInt(u8, v, 10) catch return error.InvalidLogFiles;
        } else if (eq(arg, "--rootfs")) {
            opt.local = true;
            pos += 1;
            break;
        } else if (try value(args, &pos, "--pull")) |v| {
            opt.policy = std.meta.stringToEnum(image.Policy, v) orelse return error.Usage;
        } else if (try value(args, &pos, "--platform")) |v| {
            opt.platform = try image.Platform.parse(v);
        } else return error.Usage;
    }
    if (pos >= args.len or ((opt.local or mode == .exec) and pos + 1 == args.len)) return error.Usage;
    if (opt.spec.restart.mode != .no and opt.remove) return error.AutoRemoveWithRestart;
    if (mode == .create and opt.detached) return error.Usage;
    if (opt.spec.discard_logs and (opt.log != null or opt.spec.interactive or opt.spec.tty or (!opt.detached and mode == .run))) return error.IncompatibleLogDriver;
    if (opt.log == null and !opt.spec.discard_logs and (mode == .create or opt.detached)) opt.log = logging;
    if (opt.log) |config| {
        if (!opt.detached and mode == .run) return error.LogOptionsRequireDetach;
        try config.validate();
    }
    if (opt.spec.privileged) {
        if (mode != .exec and userns_explicit and (opt.spec.userns == .single or opt.spec.userns == .@"keep-id")) {
            return error.PrivilegedRequiresPrivateUserns;
        }
        if (!userns_explicit or opt.spec.userns == .auto) opt.spec.userns = .private;
        if (!cgroupns_explicit) opt.spec.cgroupns = .private;
    }
    const sysctl_out = try arena.alloc(Bytes, sysctl_map.count());
    for (sysctl_map.keys(), sysctl_map.values(), sysctl_out) |k, v, *slot| {
        slot.* = try arena.print("{s}={s}", .{ k, v });
    }
    opt.spec.sysctls = sysctl_out;
    opt.spec.devices = devices.items;
    opt.target = args[pos];
    opt.command = args[pos + 1 ..];
    opt.spec.groups = groups.items;
    opt.spec.caps_add = caps_add.items;
    opt.spec.caps_drop = caps_drop.items;
    opt.spec.labels = labels.items;
    opt.spec.extra_hosts = extra_hosts.items;
    try opt.spec.limits.validate();
    opt.spec.ulimits = ulimits.items;
    opt.spec.mounts = mounts.items;
    opt.spec.tmpfs = tmpfs.items;
    opt.spec.network = network orelse if (endpoints.items.len > 0 or ports.items.len > 0) "pasta" else if (opt.local) "none" else @tagName(cfg.network);
    if (ports.items.len != 0 and !eq(opt.spec.network, "pasta")) return error.PortRequiresPasta;
    opt.spec.networks = endpoints.items;
    opt.spec.ports = ports.items;
    return opt;
}

pub fn resolve(self: *Options, init: std.process.Init, defaults: image.Defaults) !void {
    const arena = init.arena.allocator();
    const spec = &self.spec;
    var argv: List = .empty;
    if (self.entrypoint_args) |values| {
        try argv.appendSlice(arena, values);
    } else if (self.entrypoint) |v| {
        if (v.len != 0) try argv.append(arena, v);
    } else try argv.appendSlice(arena, defaults.Entrypoint orelse &.{});
    if (self.command.len != 0) {
        try argv.appendSlice(arena, self.command);
    } else if (self.entrypoint == null and self.entrypoint_args == null and !self.clear_command) try argv.appendSlice(arena, defaults.Cmd orelse &.{});
    if (argv.items.len == 0 or argv.items[0].len == 0) return error.MissingCommand;
    for (argv.items) |arg| if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidCommand;
    spec.argv = argv.items;
    const wd = self.workdir orelse defaults.WorkingDir orelse "/";
    spec.cwd = if (wd.len == 0) "/" else if (wd.len > 1) std.mem.trimEnd(u8, wd, "/") else wd;
    files.absolute(spec.cwd) catch return error.InvalidWorkingDirectory;
    spec.user = self.user orelse defaults.User orelse "";
    const stop = defaults.StopSignal orelse "";
    spec.stop_signal = self.stop_signal orelse if (stop.len != 0) try signal(stop) else 15;
    spec.health = try self.health.resolve(arena, defaults);
    try volumes.resolve(init, spec, defaults);
    spec.env = try self.environment(init, defaults.Env orelse &.{});
    spec.labels = try mergeLabels(arena, defaults.Labels, spec.labels);
}

pub fn resolveImageAnnotations(arena: std.mem.Allocator, img: ?image.Image, merged_labels: []const Bytes) ![]const Bytes {
    var map = std.StringArrayHashMapUnmanaged(Bytes).empty;
    if (img) |i| {
        const cfg = i.config;
        const defs = i.defaults;
        if (cfg.os.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.os", cfg.os);
        if (cfg.architecture.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.architecture", cfg.architecture);
        if (cfg.variant) |v| if (v.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.variant", v);
        if (cfg.@"os.version") |v| if (v.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.os.version", v);
        if (cfg.@"os.features") |feats| if (feats.len != 0) {
            try putAnnotation(arena, &map, "org.opencontainers.image.os.features", try std.mem.join(arena, ",", feats));
        };
        if (cfg.author) |v| if (v.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.author", v);
        if (cfg.created) |v| if (v.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.created", v);
        if (defs.StopSignal) |v| if (v.len != 0) try putAnnotation(arena, &map, "org.opencontainers.image.stopSignal", v);
        if (defs.ExposedPorts) |ep| {
            if (ep == .object and ep.object.count() > 0) {
                try putAnnotation(arena, &map, "org.opencontainers.image.exposedPorts", try std.mem.join(arena, ",", ep.object.keys()));
            }
        }
    }
    for (merged_labels) |raw| {
        const pair = std.mem.cutScalar(u8, raw, '=');
        const k = if (pair) |p| p[0] else raw;
        const v = if (pair) |p| p[1] else "";
        try putAnnotation(arena, &map, k, v);
    }
    const out = try arena.alloc(Bytes, map.count());
    for (map.keys(), map.values(), out) |k, v, *slot| {
        slot.* = try arena.print("{s}={s}", .{ k, v });
    }
    return out;
}

fn putAnnotation(arena: std.mem.Allocator, map: *std.StringArrayHashMapUnmanaged(Bytes), k: Bytes, v: Bytes) !void {
    if (k.len == 0 or k.len > 255 or v.len > 4096) return error.InvalidLabel;
    if (std.mem.findAny(u8, k, "\x00\r\n=") != null or std.mem.findAny(u8, v, "\x00\r\n") != null) return error.InvalidLabel;
    if (!map.contains(k) and map.count() >= 256) return error.TooManyLabels;
    try map.put(arena, k, v);
}

pub fn mergeLabels(arena: std.mem.Allocator, base: ?std.json.Value, cli_labels: []const Bytes) ![]const Bytes {
    var map = std.StringArrayHashMapUnmanaged(Bytes).empty;
    if (base) |obj| {
        if (obj == .object) {
            for (obj.object.keys(), obj.object.values()) |k, v| {
                if (v == .string) try putLabel(arena, &map, k, v.string);
            }
        }
    }
    for (cli_labels) |raw| {
        const pair = std.mem.cutScalar(u8, raw, '=');
        const k = if (pair) |p| p[0] else raw;
        const v = if (pair) |p| p[1] else "";
        try putLabel(arena, &map, k, v);
    }
    const out = try arena.alloc(Bytes, map.count());
    for (map.keys(), map.values(), out) |k, v, *slot| {
        slot.* = try arena.print("{s}={s}", .{ k, v });
    }
    return out;
}

fn putLabel(arena: std.mem.Allocator, map: *std.StringArrayHashMapUnmanaged(Bytes), k: Bytes, v: Bytes) !void {
    if (k.len == 0 or k.len > 255 or v.len > 4096) return error.InvalidLabel;
    if (std.mem.findAny(u8, k, "\x00\r\n=") != null or std.mem.findAny(u8, v, "\x00\r\n") != null) return error.InvalidLabel;
    if (!map.contains(k) and map.count() >= 128) return error.TooManyLabels;
    try map.put(arena, k, v);
}

pub fn environment(self: Options, init: std.process.Init, base_env: []const Bytes) ![]const Bytes {
    const arena = init.arena.allocator();
    var env = std.StringArrayHashMapUnmanaged(Bytes).empty;
    for (base_env) |item| try setEnv(init, &env, item, false);
    if (!env.contains("PATH")) try env.put(arena, "PATH", "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin");
    for (self.default_env) |item| try setEnv(init, &env, item, false);
    if (self.spec.tty and !env.contains("TERM")) try env.put(arena, "TERM", "TERM=xterm");
    for (self.env_files.items) |path| {
        const data = try files.readRegular(init, .cwd(), path, 1024 * 1024);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
            if (line.len != 0 and line[0] != '#') try setEnv(init, &env, line, true);
        }
    }
    for (self.env.items) |v| try setEnv(init, &env, v, true);
    return env.values();
}

fn setEnv(init: std.process.Init, env: *std.StringArrayHashMapUnmanaged(Bytes), raw: Bytes, inherit: bool) !void {
    const arena = init.arena.allocator();
    if (std.mem.findScalar(u8, raw, 0) != null) return error.InvalidEnvironment;
    const pair = std.mem.cutScalar(u8, raw, '=');
    const name = if (pair) |p| p[0] else raw;
    if (name.len == 0 or std.mem.findAny(u8, name, "\n\r \t") != null) return error.InvalidEnvironment;
    const item = if (pair != null) raw else if (inherit) blk: {
        const val = init.environ_map.get(name) orelse {
            _ = env.orderedRemove(name);
            return;
        };
        break :blk try arena.print("{s}={s}", .{ name, val });
    } else return error.InvalidEnvironment;
    try env.put(arena, name, item);
}

test "signal parses standard names, aliases, real-time offsets, and rejects invalid inputs" {
    try std.testing.expectEqual(@as(u8, 15), try signal("SIGTERM"));
    try std.testing.expectEqual(@as(u8, 15), try signal("TERM"));
    try std.testing.expectEqual(@as(u8, 15), try signal("sigterm"));
    try std.testing.expectEqual(@as(u8, 9), try signal("SIGKILL"));
    try std.testing.expectEqual(@as(u8, 17), try signal("SIGCLD"));
    try std.testing.expectEqual(@as(u8, 6), try signal("IOT"));
    try std.testing.expectEqual(@as(u8, 29), try signal("SIGPOLL"));

    try std.testing.expectEqual(@as(u8, 34), try signal("SIGRTMIN"));
    try std.testing.expectEqual(@as(u8, 34), try signal("RTMIN"));
    try std.testing.expectEqual(@as(u8, 34), try signal("SIGRTMIN+0"));
    try std.testing.expectEqual(@as(u8, 37), try signal("SIGRTMIN+3"));
    try std.testing.expectEqual(@as(u8, 37), try signal("RTMIN+3"));
    try std.testing.expectEqual(@as(u8, 37), try signal("sigrtmin+3"));
    try std.testing.expectEqual(@as(u8, 49), try signal("SIGRTMIN+15"));
    try std.testing.expectEqual(@as(u8, 64), try signal("SIGRTMIN+30"));

    try std.testing.expectEqual(@as(u8, 64), try signal("SIGRTMAX"));
    try std.testing.expectEqual(@as(u8, 64), try signal("SIGRTMAX-0"));
    try std.testing.expectEqual(@as(u8, 63), try signal("SIGRTMAX-1"));
    try std.testing.expectEqual(@as(u8, 50), try signal("SIGRTMAX-14"));
    try std.testing.expectEqual(@as(u8, 34), try signal("SIGRTMAX-30"));

    try std.testing.expectEqual(@as(u8, 1), try signal("1"));
    try std.testing.expectEqual(@as(u8, 37), try signal("37"));
    try std.testing.expectEqual(@as(u8, 64), try signal("64"));

    const invalid = [_]Bytes{
        "",
        "SIG",
        "0",
        "65",
        "+15",
        "-15",
        "SIGRTMIN+31",
        "SIGRTMIN+",
        "SIGRTMIN++3",
        "SIGRTMIN-1",
        "SIGRTMAX-31",
        "SIGRTMAX-",
        "SIGRTMAX+1",
        "BOGUS",
    };
    for (invalid) |bad| {
        try std.testing.expectError(error.InvalidSignal, signal(bad));
    }
}

test "validateSysctl and parseDevice accept safe rootless values and reject unsafe ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ok = try validateSysctl("net.ipv6.conf.all.forwarding=1");
    try std.testing.expectEqualStrings("net.ipv6.conf.all.forwarding", ok.key);
    try std.testing.expectEqualStrings("1", ok.val);
    _ = try validateSysctl("fs.mqueue.msg_max=10");
    _ = try validateSysctl("kernel.shmmax=65536");
    _ = try validateSysctl("kernel.sem=250 32000 32 128");
    _ = try validateSysctl("kernel.msgmnb=16384");
    try std.testing.expectError(error.InvalidSysctl, validateSysctl("kernel.core_pattern=/tmp/x"));
    try std.testing.expectError(error.InvalidSysctl, validateSysctl("net..bad=1"));
    try std.testing.expectError(error.InvalidSysctl, validateSysctl("noequals"));

    try std.testing.expectEqualStrings("/dev/fuse:/dev/fuse", try parseDevice(a, "/dev/fuse"));
    try std.testing.expectEqualStrings("/dev/fuse:/dev/fuse", try parseDevice(a, "/dev/fuse:/dev/fuse:rwm"));
    try std.testing.expectEqualStrings("/dev/fuse:/dev/fuse", try parseDevice(a, "/dev/fuse:/dev/fuse:rw"));
    try std.testing.expectEqualStrings("/dev/fuse:/dev/fuse", try parseDevice(a, "/dev/fuse:/dev/fuse:wr"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/sda"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/etc/fuse"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:r"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:rm"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:x"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:w"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:m"));
    try std.testing.expectError(error.UnsupportedDevice, parseDevice(a, "/dev/fuse:/dev/fuse:rr"));
}
