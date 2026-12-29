//! BuildKit-style RUN mounts (`cache`, `secret`, `ssh`, `tmpfs`, `bind`),
//! `--secret`, `--ssh`, and registry cache reference parsing. Secret plaintext
//! never enters `definition.json`, `build-v1` records, or final image layers.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const mem = std.mem;
const linux = std.os.linux;
const Bytes = []const u8;
const files = @import("files.zig");
const Content = @import("content.zig");
const syntax = @import("buildsyntax.zig");
const layer = @import("layer.zig");
const oci = @import("oci.zig");
const users = @import("users.zig");
const eq = @import("options.zig").eq;

pub const Kind = enum { cache, secret, ssh, tmpfs, bind };
pub const Sharing = enum { shared, private, locked };
pub const CacheMode = enum { min, max };

pub const Spec = struct {
    kind: Kind,
    source: Bytes = "",
    target: Bytes,
    from: ?Bytes = null,
    sub_source: ?Bytes = null,
    read_only: bool = false,
    file: bool = false,
    required: bool = true,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16 = 0,
    size: ?Bytes = null,
    id: Bytes = "",
    sharing: Sharing = .shared,
};

pub const SecretArg = struct {
    id: Bytes,
    src: ?Bytes = null,
    env: ?Bytes = null,
};

pub const SshArg = struct {
    id: Bytes,
    socket: ?Bytes = null,
};

pub const CacheRef = struct {
    ref: Bytes,
    mode: CacheMode = .min,
};

pub const RunOpts = struct {
    network: ?Bytes = null,
    mounts: []const Spec = &.{},
    command: Bytes = "",
};

const max_mounts: usize = 32;
const cache_subdir: Bytes = "build-mounts";

pub fn parseSecretFlag(raw: Bytes) !SecretArg {
    if (raw.len == 0) return error.InvalidSecretOption;
    var id: ?Bytes = null;
    var src: ?Bytes = null;
    var env_name: ?Bytes = null;
    var it = mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const kv = mem.cutScalar(u8, part, '=') orelse return error.InvalidSecretOption;
        if (eq(kv[0], "id")) {
            id = kv[1];
        } else if (eq(kv[0], "src") or eq(kv[0], "source")) {
            src = kv[1];
        } else if (eq(kv[0], "env")) {
            env_name = kv[1];
        } else return error.InvalidSecretOption;
    }
    const clean_id = id orelse return error.InvalidSecretOption;
    try validateId(clean_id);
    if (src != null and env_name != null) return error.InvalidSecretOption;
    return .{ .id = clean_id, .src = src, .env = env_name };
}

pub fn parseSshFlag(raw: Bytes) !SshArg {
    if (raw.len == 0) return error.InvalidSshOption;
    const kv = mem.cutScalar(u8, raw, '=');
    const id = if (kv) |p| p[0] else raw;
    try validateId(id);
    const sock = if (kv) |p| (if (p[1].len > 0) p[1] else null) else null;
    return .{ .id = id, .socket = sock };
}

pub fn parseCacheRef(raw: Bytes) !CacheRef {
    if (raw.len == 0) return error.InvalidCacheOption;
    if (mem.findScalar(u8, raw, '=') == null) return .{ .ref = raw };
    var ref: ?Bytes = null;
    var mode: CacheMode = .min;
    var it = mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const kv = mem.cutScalar(u8, part, '=') orelse return error.InvalidCacheOption;
        if (eq(kv[0], "type")) {
            if (!eq(kv[1], "registry")) return error.UnsupportedCacheType;
        } else if (eq(kv[0], "ref")) {
            ref = kv[1];
        } else if (eq(kv[0], "mode")) {
            mode = std.meta.stringToEnum(CacheMode, kv[1]) orelse return error.InvalidCacheOption;
        } else return error.InvalidCacheOption;
    }
    const clean = ref orelse return error.InvalidCacheOption;
    if (clean.len == 0) return error.InvalidCacheOption;
    return .{ .ref = clean, .mode = mode };
}

fn validateId(id: Bytes) !void {
    if (id.len == 0 or id.len > 128) return error.InvalidMountId;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidMountId;
    }
}

pub fn parseMount(raw: Bytes) !Spec {
    var kind: ?Kind = null;
    var target: ?Bytes = null;
    var id: ?Bytes = null;
    var from: ?Bytes = null;
    var sub_source: ?Bytes = null;
    var ro: ?bool = null;
    var required: bool = true;
    var uid: u32 = 0;
    var gid: u32 = 0;
    var mode: u16 = 0;
    var size: ?Bytes = null;
    var sharing: Sharing = .shared;

    var it = mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        if (eq(part, "ro") or eq(part, "readonly")) {
            ro = true;
        } else if (eq(part, "rw") or eq(part, "readwrite")) {
            ro = false;
        } else if (mem.cutScalar(u8, part, '=')) |kv| {
            const k = kv[0];
            const v = kv[1];
            if (eq(k, "type")) {
                kind = std.meta.stringToEnum(Kind, v) orelse return error.UnsupportedMountType;
            } else if (eq(k, "target") or eq(k, "dst") or eq(k, "destination")) {
                try files.absolute(v);
                target = v;
            } else if (eq(k, "id")) {
                try validateId(v);
                id = v;
            } else if (eq(k, "from")) {
                if (v.len == 0) return error.InvalidMountOption;
                from = v;
            } else if (eq(k, "source") or eq(k, "src")) {
                if (v.len == 0) return error.InvalidMountOption;
                sub_source = v;
            } else if (eq(k, "sharing")) {
                sharing = std.meta.stringToEnum(Sharing, v) orelse return error.InvalidMountOption;
            } else if (eq(k, "readonly") or eq(k, "ro")) {
                ro = eq(v, "true") or eq(v, "1");
            } else if (eq(k, "readwrite") or eq(k, "rw")) {
                ro = !(eq(v, "true") or eq(v, "1"));
            } else if (eq(k, "required")) {
                required = eq(v, "true") or eq(v, "1");
            } else if (eq(k, "uid")) {
                uid = std.fmt.parseInt(u32, v, 10) catch return error.InvalidMountOption;
            } else if (eq(k, "gid")) {
                gid = std.fmt.parseInt(u32, v, 10) catch return error.InvalidMountOption;
            } else if (eq(k, "mode")) {
                mode = std.fmt.parseInt(u12, v, 8) catch return error.InvalidMountOption;
            } else if (eq(k, "size")) {
                if (try @import("logs.zig").Config.parseSize(v) == 0) return error.InvalidMountOption;
                size = v;
            } else return error.InvalidMountOption;
        } else return error.InvalidMountOption;
    }
    const k = kind orelse return error.InvalidMountOption;
    const default_id = id orelse (if (k == .ssh) "default" else "");
    const dst = target orelse switch (k) {
        .secret => return error.MountTargetRequired,
        .ssh => "/run/buildkit/ssh_agent.0",
        else => return error.MountTargetRequired,
    };
    if (eq(dst, "/")) return error.ReservedMountPath;
    return .{
        .kind = k,
        .target = dst,
        .from = from,
        .sub_source = sub_source,
        .read_only = ro orelse (k == .secret or k == .bind),
        .file = (k == .secret or k == .ssh),
        .required = required,
        .uid = uid,
        .gid = gid,
        .mode = if (mode != 0) mode else switch (k) {
            .secret => 0o400,
            .ssh => 0o600,
            else => 0o755,
        },
        .size = size,
        .id = default_id,
        .sharing = sharing,
    };
}

pub fn parseRun(arena: mem.Allocator, raw: Bytes) !RunOpts {
    var cur = syntax.trim(raw);
    var mounts = std.ArrayList(Spec).empty;
    var network: ?Bytes = null;
    while (mem.startsWith(u8, cur, "--")) {
        const pair = syntax.first(cur);
        cur = pair[1];
        if (mem.cutPrefix(u8, pair[0], "--mount=")) |v| {
            if (mounts.items.len >= max_mounts) return error.TooManyMounts;
            const m = try parseMount(v);
            if (m.kind == .secret and m.id.len == 0) return error.InvalidSecretOption;
            try mounts.append(arena, m);
        } else if (mem.cutPrefix(u8, pair[0], "--network=")) |v| {
            if (eq(v, "none") or eq(v, "host")) {
                network = v;
            } else if (eq(v, "default")) {
                network = null;
            } else return error.InvalidBuildNetwork;
        } else return error.UnsupportedRunOption;
    }
    if (cur.len == 0) return error.MissingCommand;
    return .{ .network = network, .mounts = mounts.items, .command = cur };
}

pub fn cacheRoot(init: std.process.Init) !Dir {
    const parent = try files.private(init.io, .cwd(), try @import("image.zig").cachePath(init));
    defer parent.close(init.io);
    return files.private(init.io, parent, cache_subdir);
}

pub fn cacheDir(init: std.process.Init, key_input: Bytes) !struct { dir: Dir, path: Bytes } {
    const arena = init.arena.allocator();
    const root = try cacheRoot(init);
    defer root.close(init.io);
    const hash = Content.hash(key_input);
    const dir = try files.private(init.io, root, hash[7..]);
    errdefer dir.close(init.io);
    return .{ .dir = dir, .path = try dir.realPathFileAlloc(init.io, ".", arena) };
}

pub fn cacheBytes(init: std.process.Init) !u64 {
    const root = cacheRoot(init) catch return 0;
    defer root.close(init.io);
    var total: u64 = 0;
    var it = root.iterate();
    while (try it.next(init.io)) |item| {
        if (item.kind != .directory) continue;
        const sub = root.openDir(init.io, item.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer sub.close(init.io);
        total += dirBytes(init.io, sub, 0);
    }
    return total;
}

fn dirBytes(io: Io, dir: Dir, depth: u16) u64 {
    if (depth > 64) return 0;
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind == .file) {
            const st = dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch continue;
            total += st.size;
        } else if (item.kind == .directory) {
            const sub = dir.openDir(io, item.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            defer sub.close(io);
            total += dirBytes(io, sub, depth + 1);
        }
    }
    return total;
}

pub fn pruneCache(init: std.process.Init) !usize {
    const parent = files.private(init.io, .cwd(), try @import("image.zig").cachePath(init)) catch return 0;
    defer parent.close(init.io);
    const root = parent.openDir(init.io, cache_subdir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer root.close(init.io);
    var removed: usize = 0;
    var it = root.iterate();
    while (try it.next(init.io)) |item| {
        root.deleteTree(init.io, item.name) catch continue;
        removed += 1;
    }
    return removed;
}

pub fn appendOci(init: std.process.Init, root: Dir, spec: @import("options.zig").Spec, user: users.User, mounts: *std.ArrayList(oci.Mount)) !void {
    return appendList(init, root, spec, user, spec.build_mounts, mounts);
}

pub fn appendList(init: std.process.Init, root: Dir, spec: @import("options.zig").Spec, user: users.User, list: []const Spec, mounts: *std.ArrayList(oci.Mount)) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const Tree = @import("tree.zig");
    const volumes = @import("volumes.zig");
    for (list) |m| {
        const clean = mem.trimStart(u8, m.target, "/");
        if (clean.len == 0) return error.ReservedMountPath;
        const resolved_parent = try layer.resolveDir(
            io,
            arena,
            root,
            std.fs.path.dirname(clean) orelse "",
            true,
        );
        defer resolved_parent.dir.close(io);
        const base = std.fs.path.basename(clean);
        const resolved_target = try volumes.joinResolved(arena, resolved_parent.path, base);
        const current = Tree.stat(resolved_parent.dir, base) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (m.kind == .tmpfs) {
            if (current) |st| {
                if (st.mode & 0o170000 != 0o040000) return error.UnsafeMountDestination;
            } else {
                try resolved_parent.dir.createDir(io, base, .fromMode(0o755));
            }
            const sz = m.size orelse "64m";
            try mounts.append(arena, .{
                .destination = resolved_target,
                .type = "tmpfs",
                .source = "tmpfs",
                .options = try arena.dupe(Bytes, &.{
                    "nosuid",
                    "nodev",
                    try arena.print("size={s}", .{sz}),
                    try arena.print("mode={o}", .{m.mode}),
                }),
            });
            continue;
        }
        if (m.file) {
            if (current) |st| {
                if (st.mode & 0o170000 == 0o040000) return error.MountTargetIsDirectory;
                if (st.mode & 0o170000 != 0o100000) return error.UnsafeMountDestination;
            } else {
                const stub = try resolved_parent.dir.createFile(io, base, .{
                    .exclusive = true,
                    .permissions = .fromMode(0o600),
                });
                stub.close(io);
            }
        } else {
            if (current) |st| {
                if (st.mode & 0o170000 != 0o040000) return error.UnsafeMountDestination;
            } else {
                try resolved_parent.dir.createDir(io, base, .fromMode(0o755));
            }
        }
        const outer_uid = if (m.uid != 0) m.uid else user.uid;
        const outer_gid = if (m.gid != 0) m.gid else user.gid;
        if (m.kind == .secret) {
            // Re-apply target ownership/mode on the private runtime copy inside userns.
            const sf = try Dir.cwd().openFile(io, m.source, .{ .follow_symlinks = false });
            defer sf.close(io);
            _ = linux.fchmod(sf.handle, m.mode);
            if (outer_uid != 0 or outer_gid != 0) {
                _ = linux.fchown(sf.handle, users.outer(outer_uid, spec.keep_uid), users.outer(outer_gid, spec.keep_gid));
            }
        }
        var opts = std.ArrayList(Bytes).empty;
        try opts.appendSlice(arena, &.{ "bind", "nosuid", "nodev", "rprivate" });
        if (m.read_only) try opts.append(arena, "ro");
        try mounts.append(arena, .{
            .destination = resolved_target,
            .type = "bind",
            .source = m.source,
            .options = opts.items,
        });
    }
}

pub fn cleanMountStubs(io: Io, upper: Dir, build_mounts: []const Spec) void {
    for (build_mounts) |m| {
        const clean = mem.trimStart(u8, m.target, "/");
        if (clean.len == 0) continue;
        if (m.file) {
            const st = upper.statFile(io, clean, .{ .follow_symlinks = false }) catch continue;
            if (st.kind == .file and st.size == 0) upper.deleteFile(io, clean) catch {};
        } else {
            upper.deleteDir(io, clean) catch {};
        }
        var cur = std.fs.path.dirname(clean);
        while (cur) |parent| {
            upper.deleteDir(io, parent) catch break;
            cur = std.fs.path.dirname(parent);
        }
    }
}

test "buildmounts parses secret, ssh, cache flags and RUN --mount options" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sec = try parseSecretFlag("id=tok,src=/tmp/t");
    try std.testing.expectEqualStrings("tok", sec.id);
    try std.testing.expectEqualStrings("/tmp/t", sec.src.?);
    try std.testing.expectError(error.InvalidSecretOption, parseSecretFlag("id=tok,src=a,env=B"));

    const ssh = try parseSshFlag("default");
    try std.testing.expectEqualStrings("default", ssh.id);
    try std.testing.expect(ssh.socket == null);

    const cr = try parseCacheRef("type=registry,ref=localhost:5000/cache:v1,mode=max");
    try std.testing.expectEqualStrings("localhost:5000/cache:v1", cr.ref);
    try std.testing.expectEqual(CacheMode.max, cr.mode);

    const ro = try parseRun(arena, "--network=none --mount=type=cache,target=/root/.cache,id=go,sharing=locked --mount=type=secret,id=tok,target=/run/secrets/tok cat /run/secrets/tok");
    try std.testing.expectEqualStrings("none", ro.network.?);
    try std.testing.expectEqual(@as(usize, 2), ro.mounts.len);
    try std.testing.expectEqual(Kind.cache, ro.mounts[0].kind);
    try std.testing.expectEqual(Sharing.locked, ro.mounts[0].sharing);
    try std.testing.expectEqual(Kind.secret, ro.mounts[1].kind);
    try std.testing.expect(ro.mounts[1].file and ro.mounts[1].read_only);
    try std.testing.expectEqualStrings("cat /run/secrets/tok", ro.command);
}
