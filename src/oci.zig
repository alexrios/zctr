//! Construct an OCI configuration only after entering the private mount
//! namespace. User lookup and mount validation see the same root as crun.
const Terminal = @import("terminal.zig");
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const files = @import("files.zig");
const users = @import("users.zig");
const layer = @import("layer.zig");
const overlay = @import("overlay.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const Bytes = []const u8;
const List = std.ArrayList(Bytes);

pub const Mount = struct {
    destination: Bytes,
    type: Bytes,
    source: Bytes,
    options: []const Bytes,
};

const known_caps = [_]Bytes{
    "CHOWN",              "DAC_OVERRIDE",   "DAC_READ_SEARCH", "FOWNER",     "FSETID",
    "KILL",               "SETGID",         "SETUID",          "SETPCAP",    "LINUX_IMMUTABLE",
    "NET_BIND_SERVICE",   "NET_BROADCAST",  "NET_ADMIN",       "NET_RAW",    "IPC_LOCK",
    "IPC_OWNER",          "SYS_MODULE",     "SYS_RAWIO",       "SYS_CHROOT", "SYS_PTRACE",
    "SYS_PACCT",          "SYS_ADMIN",      "SYS_BOOT",        "SYS_NICE",   "SYS_RESOURCE",
    "SYS_TIME",           "SYS_TTY_CONFIG", "MKNOD",           "LEASE",      "AUDIT_WRITE",
    "AUDIT_CONTROL",      "SETFCAP",        "MAC_OVERRIDE",    "MAC_ADMIN",  "SYSLOG",
    "WAKE_ALARM",         "BLOCK_SUSPEND",  "AUDIT_READ",      "PERFMON",    "BPF",
    "CHECKPOINT_RESTORE",
};

fn capability(arena: mem.Allocator, key: Bytes) !Bytes {
    const raw = mem.cutPrefix(u8, key, "CAP_") orelse key;
    for (known_caps) |name| {
        if (std.ascii.eqlIgnoreCase(name, raw)) return arena.print("CAP_{s}", .{name});
    }
    return error.InvalidCapability;
}

fn capabilities(arena: mem.Allocator, spec: Options.Spec, uid: u32) ![]const Bytes {
    std.debug.assert(known_caps.len == 41);
    var caps = std.StringArrayHashMapUnmanaged(void).empty;
    if (spec.privileged) {
        for (known_caps) |name| {
            try caps.put(arena, try arena.print("CAP_{s}", .{name}), {});
        }
    } else if (uid == 0 and spec.userns != .single) {
        for ([_]Bytes{ "CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_FOWNER", "CAP_FSETID", "CAP_KILL", "CAP_SETGID", "CAP_SETUID", "CAP_NET_BIND_SERVICE" }) |c| try caps.put(arena, c, {});
    }
    for (spec.caps_drop) |name| {
        if (std.ascii.eqlIgnoreCase(name, "ALL")) caps.clearRetainingCapacity() else _ = caps.orderedRemove(try capability(arena, name));
    }
    for (spec.caps_add) |name| try caps.put(arena, try capability(arena, name), {});
    std.debug.assert(caps.count() <= known_caps.len);
    return caps.keys();
}

fn temporary(arena: mem.Allocator, value: Bytes) !Mount {
    var parts = mem.splitScalar(u8, value, ':');
    const dest = parts.next().?;
    try @import("volumes.zig").checkDestination(dest);
    var flags: List = .empty;
    try flags.appendSlice(arena, &.{ "nosuid", "nodev" });
    var has_size = false;
    if (parts.next()) |opts| {
        var it = mem.splitScalar(u8, opts, ',');
        while (it.next()) |opt| {
            if (mem.cutPrefix(u8, opt, "size=")) |v| {
                if (try @import("logs.zig").Config.parseSize(v) == 0) return error.InvalidTmpfs;
                has_size = true;
            } else if (mem.cutPrefix(u8, opt, "mode=")) |v| {
                _ = std.fmt.parseInt(u12, v, 8) catch return error.InvalidTmpfs;
            } else if (!eq(opt, "ro") and !eq(opt, "rw") and !eq(opt, "noexec") and !eq(opt, "exec") and !eq(opt, "nodev") and !eq(opt, "nosuid")) return error.InvalidTmpfs;
            try flags.append(arena, opt);
        }
    }
    if (parts.next() != null) return error.InvalidTmpfs;
    if (!has_size) try flags.append(arena, "size=64m");
    return .{ .destination = dest, .type = "tmpfs", .source = "tmpfs", .options = flags.items };
}

const blocked = [_]Bytes{
    "acct",            "add_key",     "bpf",           "delete_module",     "finit_module",    "init_module", "ioperm",           "iopl",              "kcmp",
    "kexec_file_load", "kexec_load",  "keyctl",        "lookup_dcookie",    "mount",           "move_mount",  "open_tree",        "fsconfig",          "fsmount",
    "fsopen",          "fspick",      "mount_setattr", "open_by_handle_at", "perf_event_open", "pivot_root",  "process_vm_readv", "process_vm_writev", "ptrace",
    "reboot",          "request_key", "setns",         "settimeofday",      "swapoff",         "swapon",      "syslog",           "umount2",           "unshare",
    "userfaultfd",
};

const default_masked = [_]Bytes{
    "/proc/kcore",         "/proc/keys",        "/proc/latency_stats", "/proc/timer_list",
    "/proc/sysrq-trigger", "/proc/acpi",        "/proc/scsi",          "/proc/asound",
    "/proc/interrupts",    "/proc/sched_debug", "/sys/firmware",       "/sys/devices/virtual/powercap",
};
const default_readonly = [_]Bytes{ "/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys" };

fn appendDevices(
    io: Io,
    arena: mem.Allocator,
    spec: Options.Spec,
    mounts: *std.ArrayList(Mount),
) !void {
    std.debug.assert(mounts.items.len > 0);
    var map = std.StringArrayHashMapUnmanaged(Bytes).empty;
    if (spec.privileged) {
        for ([_]Bytes{ "/dev/fuse", "/dev/net/tun" }) |dev| {
            Io.Dir.accessAbsolute(io, dev, .{}) catch continue;
            try map.put(arena, dev, dev);
        }
    }
    for (spec.devices) |entry| {
        const pair = mem.cutScalar(u8, entry, ':') orelse return error.UnsupportedDevice;
        Io.Dir.accessAbsolute(io, pair[0], .{}) catch return error.DeviceNotFound;
        try map.put(arena, pair[1], pair[0]);
    }
    for (map.keys(), map.values()) |dest, src| {
        std.debug.assert(mem.startsWith(u8, dest, "/dev/"));
        try mounts.append(arena, .{
            .destination = dest,
            .type = "bind",
            .source = src,
            .options = &.{ "bind", "rw", "nosuid", "rprivate" },
        });
    }
}

fn buildSysctl(arena: mem.Allocator, spec: Options.Spec) !?std.json.Value {
    if (spec.sysctls.len == 0) return null;
    std.debug.assert(spec.sysctls.len <= 64);
    var obj = std.json.ObjectMap.empty;
    for (spec.sysctls) |entry| {
        const pair = mem.cutScalar(u8, entry, '=') orelse return error.InvalidSysctl;
        try obj.put(arena, pair[0], .{ .string = pair[1] });
    }
    return .{ .object = obj };
}

pub fn write(init: std.process.Init, spec: Options.Spec, cgroup: ?Bytes) !void {
    return writeConsole(init, spec, cgroup, null);
}

pub fn writeConsole(
    init: std.process.Init,
    spec: Options.Spec,
    cgroup: ?Bytes,
    console_pty: ?Bytes,
) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const path = spec.rootfs orelse overlay.merged;
    const root = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer root.close(io);
    if (spec.root_identity) |identity| {
        const st = try @import("tree.zig").stat(root, ".");
        if (st.ino != identity.inode or st.dev_major != identity.major or st.dev_minor != identity.minor)
            return error.RootfsChanged;
    }
    const user = try users.resolve(init, root, spec);

    if (spec.rootfs == null and !eq(spec.cwd, "/")) {
        const wd = try layer.resolveDir(io, arena, root, spec.cwd[1..], true);
        wd.dir.close(io);
    }
    var mounts: std.ArrayList(Mount) = .empty;
    const shm_opts = try arena.dupe(Bytes, &.{
        "nosuid",
        "nodev",
        "noexec",
        "mode=1777",
        if (spec.shm_size) |sz| try arena.print("size={d}", .{try @import("logs.zig").Config.parseSize(sz)}) else "size=64m",
    });
    const proc_opts: []const Bytes = if (spec.privileged)
        &.{ "nosuid", "nodev", "noexec" }
    else
        &.{ "nosuid", "nodev", "noexec", "ro" };
    try mounts.appendSlice(arena, &.{
        .{ .destination = "/proc", .type = "proc", .source = "proc", .options = proc_opts },
        .{ .destination = "/dev", .type = "tmpfs", .source = "tmpfs", .options = &.{ "nosuid", "mode=755", "size=4m" } },
        .{ .destination = "/dev/pts", .type = "devpts", .source = "devpts", .options = &.{ "nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620" } },
        .{ .destination = "/dev/shm", .type = "tmpfs", .source = "shm", .options = shm_opts },
    });
    if (console_pty) |pty_path| {
        try mounts.append(arena, .{
            .destination = "/dev/console",
            .type = "bind",
            .source = pty_path,
            .options = &.{ "bind", "rw" },
        });
    }
    if (spec.privileged) {
        try mounts.appendSlice(arena, &.{
            .{ .destination = "/sys", .type = "sysfs", .source = "sysfs", .options = &.{ "ro", "nosuid", "nodev", "noexec" } },
            .{ .destination = "/sys/fs/cgroup", .type = "cgroup2", .source = "cgroup2", .options = &.{ "rw", "nosuid", "nodev", "noexec" } },
        });
    }
    try appendDevices(io, arena, spec, &mounts);
    var tmp = false;
    for (spec.tmpfs) |raw| {
        if (eq(@import("volumes.zig").tmpTarget(raw), "/tmp")) tmp = true;
    }
    for (spec.mounts) |m| {
        if (eq(m.destination, "/tmp")) tmp = true;
    }
    if (!tmp and !spec.build_step) try mounts.append(arena, try temporary(arena, "/tmp:mode=1777,size=64m"));
    const user_mount_start = mounts.items.len;
    const volumes = @import("volumes.zig");
    const Tree = @import("tree.zig");
    for (spec.tmpfs) |raw| {
        var m = try temporary(arena, raw);
        const rel = m.destination[1..];
        const resolved_parent = try layer.resolveDir(
            io,
            arena,
            root,
            std.fs.path.dirname(rel) orelse "",
            spec.rootfs == null,
        );
        defer resolved_parent.dir.close(io);
        const name = std.fs.path.basename(rel);
        const resolved_dest = try volumes.joinResolved(arena, resolved_parent.path, name);
        try volumes.checkDestination(resolved_dest);
        for (mounts.items[0..user_mount_start]) |other| {
            if (eq(other.destination, resolved_dest)) return error.DuplicateMount;
        }
        for (mounts.items[user_mount_start..]) |other| {
            try volumes.distinct(resolved_dest, other.destination);
        }
        const current = Tree.stat(resolved_parent.dir, name) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (current) |st| {
            if (st.mode & 0o170000 != 0o040000) return error.UnsafeMountDestination;
        } else if (spec.rootfs != null) {
            return error.MissingMountDestination;
        } else {
            try resolved_parent.dir.createDir(io, name, .fromMode(0o755));
        }
        m.destination = resolved_dest;
        try mounts.append(arena, m);
    }
    try volumes.append(init, root, spec, user, &mounts, user_mount_start);
    std.sort.insertion(Mount, mounts.items[user_mount_start..], {}, struct {
        fn lessThan(_: void, a: Mount, b: Mount) bool {
            return a.destination.len < b.destination.len;
        }
    }.lessThan);
    if (spec.build_mounts.len > 0) try @import("buildmounts.zig").appendOci(init, root, spec, user, &mounts);
    if (spec.compose_mounts.len > 0) try @import("buildmounts.zig").appendList(init, root, spec, user, spec.compose_mounts, &mounts);

    const rw_etc = spec.privileged and !spec.read_only;
    const etc_opts: []const Bytes = if (rw_etc)
        &.{ "bind", "rw", "nosuid", "nodev", "noexec", "rprivate" }
    else
        &.{ "bind", "ro", "nosuid", "nodev", "noexec", "rprivate" };
    if (spec.rootfs == null and !eq(spec.network, "none")) {
        const etc = try layer.openPath(io, root, "etc", true);
        defer etc.close(io);
        const source = if (eq(spec.network, "host")) blk: {
            if (!rw_etc) break :blk "/etc/resolv.conf";
            const host_resolv = Io.Dir.cwd().readFileAlloc(
                io,
                "/etc/resolv.conf",
                arena,
                .limited(64 * 1024),
            ) catch "";
            try files.atomicMode(io, .cwd(), "resolv.conf", host_resolv, 0o644);
            break :blk try Io.Dir.cwd().realPathFileAlloc(io, "resolv.conf", arena);
        } else blk: {
            const links = @import("links.zig");
            const use_local = spec.networks.len != 0 and (!spec.privileged or !@import("networks.zig").outbound(spec.networks));
            try files.atomicMode(io, .cwd(), "resolv.conf", if (use_local) links.local_dns else links.external_dns, 0o644);
            break :blk try Io.Dir.cwd().realPathFileAlloc(io, "resolv.conf", arena);
        };
        const target = etc.statFile(io, "resolv.conf", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (target) |t| if (t.kind != .file) return error.UnsafeResolverPath;
        try mounts.append(arena, .{ .source = source, .type = "bind", .destination = "/etc/resolv.conf", .options = etc_opts });
    }
    if (spec.rootfs == null and (spec.extra_hosts.len > 0 or !eq(spec.network, "none"))) {
        const etc = try layer.openPath(io, root, "etc", true);
        defer etc.close(io);
        const htarget = etc.statFile(io, "hosts", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (htarget) |t| {
            if (t.kind != .file) return error.UnsafeHostsPath;
        } else {
            const stub = try etc.createFile(io, "hosts", .{ .truncate = false, .permissions = .fromMode(0o644) });
            stub.close(io);
        }
        const hosts_text = try buildHostsFile(io, arena, spec);
        try files.atomicMode(io, .cwd(), "hosts", hosts_text, 0o644);
        const hsrc = try Io.Dir.cwd().realPathFileAlloc(io, "hosts", arena);
        try mounts.append(arena, .{ .source = hsrc, .type = "bind", .destination = "/etc/hosts", .options = etc_opts });
    }
    if (spec.rootfs == null and !spec.build_step and spec.privileged and spec.hostname.len > 0) {
        var has_hostname_mount = false;
        for (mounts.items) |m| {
            if (eq(m.destination, "/etc/hostname")) {
                has_hostname_mount = true;
                break;
            }
        }
        if (!has_hostname_mount) {
            const etc = try layer.openPath(io, root, "etc", true);
            defer etc.close(io);
            const hntarget = etc.statFile(io, "hostname", .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (hntarget) |t| {
                if (t.kind != .file) return error.UnsafeHostnamePath;
            } else {
                const stub = try etc.createFile(io, "hostname", .{ .truncate = false, .permissions = .fromMode(0o644) });
                stub.close(io);
            }
            try files.atomicMode(io, .cwd(), "hostname", try arena.print("{s}\n", .{spec.hostname}), 0o644);
            const hnsrc = try Io.Dir.cwd().realPathFileAlloc(io, "hostname", arena);
            try mounts.append(arena, .{ .source = hnsrc, .type = "bind", .destination = "/etc/hostname", .options = etc_opts });
        }
    }
    const Namespace = struct { type: Bytes };
    const namespaces = [_]Namespace{ .{ .type = "pid" }, .{ .type = "mount" }, .{ .type = "uts" }, .{ .type = "ipc" }, .{ .type = "network" }, .{ .type = "user" } };
    var ns: std.ArrayList(Namespace) = .empty;
    try ns.appendSlice(arena, namespaces[0..4]);
    if (spec.cgroupns == .private) try ns.append(arena, .{ .type = "cgroup" });
    if (eq(spec.network, "none")) try ns.append(arena, .{ .type = "network" });
    if (spec.keep_uid != 0) try ns.append(arena, .{ .type = "user" });
    const Rule = struct { names: []const Bytes, action: Bytes, errnoRet: u32 };
    const Seccomp = struct { defaultAction: Bytes, syscalls: []const Rule };
    const default_seccomp: Seccomp = .{
        .defaultAction = "SCMP_ACT_ALLOW",
        .syscalls = &.{.{ .names = &blocked, .action = "SCMP_ACT_ERRNO", .errnoRet = 1 }},
    };
    const seccomp: ?Seccomp = if (spec.privileged or spec.seccomp_unconfined) null else default_seccomp;
    const masked: []const Bytes = if (spec.privileged) &.{} else &default_masked;
    const readonly: []const Bytes = if (spec.privileged) &.{} else &default_readonly;
    const config = .{
        .ociVersion = "1.0.2",
        .hostname = spec.hostname,
        .root = .{ .path = path, .readonly = spec.rootfs != null or spec.read_only },
        .process = try process(arena, spec, user),
        .mounts = mounts.items,
        .annotations = try buildAnnotations(arena, spec),
        .linux = .{
            .namespaces = ns.items,
            .cgroupsPath = cgroup,
            .uidMappings = users.keepMappings(spec.keep_uid, spec.uid_count),
            .gidMappings = users.keepMappings(spec.keep_gid, spec.gid_count),
            .rootfsPropagation = if (spec.privileged) "shared" else "private",
            .maskedPaths = masked,
            .readonlyPaths = readonly,
            .sysctl = try buildSysctl(arena, spec),
            .seccomp = seccomp,
        },
    };
    const json_bytes = try std.json.Stringify.valueAlloc(arena, config, .{ .emit_null_optional_fields = false });
    if (json_bytes.len > 4 * 1024 * 1024) return error.MetadataTooLarge;
    try files.atomic(io, .cwd(), "config.json", json_bytes);
}

fn buildAnnotations(arena: mem.Allocator, spec: Options.Spec) !?std.json.Value {
    const pairs = if (spec.annotations.len != 0) spec.annotations else spec.labels;
    if (pairs.len == 0) return null;
    var obj = std.json.ObjectMap.empty;
    for (pairs) |raw| {
        const pair = mem.cutScalar(u8, raw, '=');
        const k = if (pair) |p| p[0] else raw;
        const v = if (pair) |p| p[1] else "";
        if (k.len == 0) continue;
        try obj.put(arena, k, .{ .string = v });
    }
    if (obj.count() == 0) return null;
    return .{ .object = obj };
}

const Caps = struct {
    bounding: []const Bytes,
    effective: []const Bytes,
    permitted: []const Bytes,
    inheritable: []const Bytes = &.{},
    ambient: []const Bytes = &.{},
};

pub const Process = struct {
    terminal: bool,
    consoleSize: ?Terminal.Size,
    user: users.User,
    args: []const Bytes,
    env: []const Bytes,
    cwd: Bytes,
    noNewPrivileges: bool = true,
    capabilities: Caps,
    rlimits: []const @import("cgroups.zig").Limit,
};

pub fn process(arena: mem.Allocator, spec: Options.Spec, user: users.User) !Process {
    const caps = try capabilities(arena, spec, user.uid);
    return .{
        .terminal = spec.tty,
        .rlimits = spec.ulimits,
        .consoleSize = if (spec.tty) Terminal.size() else null,
        .user = user,
        .args = spec.argv,
        .env = spec.env,
        .cwd = spec.cwd,
        .noNewPrivileges = !spec.privileged,
        .capabilities = .{ .bounding = caps, .effective = caps, .permitted = caps },
    };
}

fn resolveHostGateway(io: Io, arena: mem.Allocator, spec: Options.Spec) !Bytes {
    if (eq(spec.network, "host")) return "127.0.0.1";
    if (!eq(spec.network, "pasta")) return error.HostGatewayUnavailable;
    const file = Io.Dir.cwd().openFile(io, "/proc/net/route", .{}) catch return error.HostGatewayUnavailable;
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return error.HostGatewayUnavailable;
    var lines = mem.tokenizeScalar(u8, buf[0..n], '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        var cols = mem.tokenizeAny(u8, line, " \t");
        _ = cols.next() orelse continue; // iface
        const dest = cols.next() orelse continue;
        const gw_hex = cols.next() orelse continue;
        if (!eq(dest, "00000000") or eq(gw_hex, "00000000")) continue;
        const raw = std.fmt.parseInt(u32, gw_hex, 16) catch continue;
        var b: [4]u8 = undefined;
        mem.writeInt(u32, &b, raw, .little);
        return arena.print("{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] });
    }
    return error.HostGatewayUnavailable;
}

fn buildHostsFile(io: Io, arena: mem.Allocator, spec: Options.Spec) !Bytes {
    var out = Io.Writer.Allocating.init(arena);
    const w = &out.writer;
    try w.writeAll("127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n");
    if (spec.hostname.len > 0) {
        if (spec.networks.len > 0 and spec.networks[0].prefix != 0) {
            const ep = spec.networks[0];
            try w.print("10.231.{d}.{d}\t{s}\n", .{ ep.prefix, ep.address, spec.hostname });
            if (ep.ipv6) {
                try w.print("fd7a:6374:7200:{x}::{x}\t{s}\n", .{ ep.prefix, ep.address, spec.hostname });
            }
        } else {
            try w.print("127.0.1.1\t{s}\n", .{spec.hostname});
        }
    }
    var gw_ip: ?Bytes = null;
    for (spec.extra_hosts) |entry| {
        const pair = mem.cutScalar(u8, entry, ':') orelse continue;
        const host = pair[0];
        const ip = if (eq(pair[1], "host-gateway")) blk: {
            if (gw_ip == null) gw_ip = try resolveHostGateway(io, arena, spec);
            break :blk gw_ip.?;
        } else pair[1];
        try w.print("{s}\t{s}\n", .{ ip, host });
    }
    return out.written();
}
