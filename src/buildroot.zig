//! Disposable build roots share the normal runtime and read-only layer
//! mounts. A completed RUN is archived only after crun has returned.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Dir = Io.Dir;
const mem = std.mem;
const Bytes = []const u8;
const Options = @import("options.zig");
const Runtime = @import("containers.zig");
const engine = @import("engine.zig");
const image = @import("image.zig");
const unpacked = @import("unpacked.zig");
const users = @import("users.zig");
const overlay = @import("overlay.zig");
const files = @import("files.zig");
const Pack = @import("pack.zig");
const Changes = @import("changes.zig");
const Context = @import("context.zig");
const Operation = union(enum) { run, workdir: Bytes, copy: Context.Plan, destination: Bytes };
pub const Destination = struct { path: Bytes, directory: bool };

pub const mime = "application/vnd.oci.image.layer.v1.tar";

pub const SecretPayload = struct {
    target_idx: usize,
    data: Bytes,
};

pub fn execute(init: std.process.Init, store: *image.Store, base: image.Image, spec_in: Options.Spec, op: Operation) !image.Descriptor {
    return executeWithSecrets(init, store, base, spec_in, op, &.{});
}

pub fn executeWithSecrets(
    init: std.process.Init,
    store: *image.Store,
    base: image.Image,
    spec_in: Options.Spec,
    op: Operation,
    secrets: []const SecretPayload,
) !image.Descriptor {
    const tar = try inRoot(init, store, base, spec_in, op, secrets);
    defer tar.close(init.io);
    return store.putFile(mime, tar, image.max_compressed);
}

pub fn destination(init: std.process.Init, store: *image.Store, base: image.Image, plan: *Context.Plan) !void {
    if (base.layers.len == 0 or mem.eql(u8, plan.dest, "/")) return;
    const out = try inRoot(init, store, base, .{ .network = "none" }, .{ .destination = plan.dest }, &.{});
    defer out.close(init.io);
    var buf: [Dir.max_path_bytes * 6 + 64]u8 = undefined;
    const n = try out.readPositionalAll(init.io, &buf, 0);
    const result = try std.json.parseFromSliceLeaky(Destination, store.arena, buf[0..n], .{ .allocate = .alloc_always });
    try files.absolute(result.path);
    plan.dest = result.path;
    plan.directory = plan.directory or result.directory;
}

fn inRoot(init: std.process.Init, store: *image.Store, base: image.Image, spec_in: Options.Spec, op: Operation, secrets: []const SecretPayload) !Io.File {
    const io = init.io;
    const arena = store.arena;
    var spec = spec_in;
    spec.digest = base.digest;
    spec.build_step = true;
    try users.select(init, &spec, true);
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const bundle = try runtime.create(.{ .image = "build", .name = null, .auto_remove = true, .created_at_ms = files.now(io), .build_step = true });
    defer bundle.close(&runtime, false);
    const layers = try unpacked.prepare(store, base, bundle.path, null);
    defer layers.close(io);
    // Stage secret payloads inside the private 0700 bundle dir for RUN only and wipe on exit.
    var staged_secrets = false;
    defer if (staged_secrets) {
        for (secrets) |sec| {
            const rel = std.fmt.allocPrint(arena, "secrets/s{d}", .{sec.target_idx}) catch continue;
            if (bundle.dir.openFile(io, rel, .{ .mode = .write_only, .follow_symlinks = false })) |f| {
                const zeros = arena.alloc(u8, sec.data.len) catch null;
                if (zeros) |z| {
                    @memset(z, 0);
                    f.writePositionalAll(io, z, 0) catch {};
                }
                f.close(io);
            } else |_| {}
        }
        bundle.dir.deleteTree(io, "secrets") catch {};
    };
    if (secrets.len > 0) {
        const sdir = try files.private(io, bundle.dir, "secrets");
        defer sdir.close(io);
        staged_secrets = true;
        const mounts = try arena.dupe(@import("buildmounts.zig").Spec, spec.build_mounts);
        for (secrets) |sec| {
            const name = try arena.print("s{d}", .{sec.target_idx});
            const f = try sdir.createFile(io, name, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer f.close(io);
            try f.writeStreamingAll(io, sec.data);
            mounts[sec.target_idx].source = try arena.print("{s}/secrets/{s}", .{ bundle.path, name });
        }
        spec.build_mounts = mounts;
    }
    try runtime.persist(bundle, spec);
    if (op == .run) {
        const code = try engine.startBundle(&runtime, bundle, layers, false);
        if (code != 0) {
            std.debug.print("zctr: RUN exited with status {d}\n", .{code});
            return error.BuildStepFailed;
        }
    }
    try files.write(init, bundle.dir, "build.json", op);
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.appendSlice(arena, &.{ "/proc/self/exe", "__build-layer" });
    if (layers.file_whiteouts) try argv.append(arena, "--whiteouts");
    for (layers.dirs) |d| try argv.append(arena, try arena.print("{d}", .{d.handle}));
    const tar = try store.temporary();
    errdefer tar.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = bundle.dir },
        .inherit_dirs = layers.dirs,
        .stdin = .ignore,
        .stdout = .{ .file = tar },
        .stderr = .inherit,
    });
    if (!(try child.wait(io)).success()) return error.BuildLayerFailed;
    return tar;
}

pub fn pack(init: std.process.Init, args: []const Bytes) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var runtime = try Runtime.open(init);
    defer runtime.close();
    const path = try std.process.currentPathAlloc(io, arena);
    try runtime.checkBundle(path);
    const id = std.fs.path.basename(path);
    const def = try runtime.definition(id);
    if (!def.info.build_step or !def.spec.build_step or !Options.eq(path, def.bundle)) return error.InvalidBundle;
    const operation = try files.read(init, .cwd(), "build.json", Operation);
    const storage = try runtime.storage(id);
    try users.enter(init, def.spec);
    try overlay.enter(io, arena, args, storage, def.spec);
    const root = try Dir.cwd().openDir(io, overlay.merged, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    switch (operation) {
        .destination => |dest| return files.json(init, try resolveDestination(init, root, dest)),
        .copy => |plan| {
            try Context.archive(init, root, null, plan, def.spec, .stdout());
            return 0;
        },
        .workdir => |wd| {
            try files.absolute(wd);
            const layer = @import("layer.zig");
            if (layer.openPath(io, root, wd[1..], false)) |existing| {
                existing.close(io);
            } else |err| switch (err) {
                error.FileNotFound => {
                    const dir = try layer.openPath(io, root, wd[1..], true);
                    defer dir.close(io);
                    const user = try users.resolve(init, root, def.spec);
                    if (user.uid != 0 or user.gid != 0) try dir.setOwner(io, user.uid, user.gid);
                },
                else => return err,
            }
        },
        .run => {},
    }
    const upper = try Dir.cwd().openDir(io, "scratch/fs/upper", .{ .iterate = true, .follow_symlinks = false });
    defer upper.close(io);
    if (def.spec.build_mounts.len > 0) @import("buildmounts.zig").cleanMountStubs(io, upper, def.spec.build_mounts);
    var out = try Pack.open(init, def.spec, .stdout());
    defer out.close();
    var changes = Changes{ .init = init, .writer = &out, .layers = 0 };
    try changes.walk(upper, "", 0);
    try out.finish();
    return 0;
}

// Resolve existing destination components against the merged image. A COPY
// to /bin/tool on a merged-/usr image must leave /bin -> usr/bin intact.
// openat2 anchors absolute links and ".." at the image root. No host paths
// are opened through a path supplied by the image.
pub fn resolveDestination(init: std.process.Init, root: Dir, path: Bytes) !Destination {
    try files.absolute(path);
    const arena = init.arena.allocator();
    const root_path = try root.realPathFileAlloc(init.io, ".", arena);
    const in_root = 0x10;
    const no_magiclinks = 0x02;
    const how = extern struct { flags: u64, mode: u64, resolve: u64 }{
        .flags = @as(u32, @bitCast(linux.O{ .PATH = true, .CLOEXEC = true })),
        .mode = 0,
        .resolve = in_root | no_magiclinks,
    };
    var prefix = path;
    while (true) {
        const z = try std.posix.toPosixPath(prefix);
        const rc = linux.syscall4(.openat2, @intCast(root.handle), @intFromPtr(&z), @intFromPtr(&how), @sizeOf(@TypeOf(how)));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => {
                prefix = std.fs.path.dirname(prefix) orelse return error.InvalidCopyDestination;
                continue;
            },
            .NOSYS => return error.Openat2Required,
            else => return error.InvalidCopyDestination,
        }
        const pinned = Dir{ .handle = @intCast(rc) };
        defer pinned.close(init.io);
        const directory = (try pinned.stat(init.io)).kind == .directory;
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const n = try pinned.realPath(init.io, &buf);
        const relative = mem.cutPrefix(u8, buf[0..n], root_path) orelse return error.InvalidCopyDestination;
        if (relative.len != 0 and relative[0] != '/') return error.InvalidCopyDestination;
        const resolved = if (relative.len == 0) "/" else relative;
        if (prefix.len == path.len) return .{ .path = try arena.dupe(u8, resolved), .directory = directory };
        if (!directory) return error.InvalidCopyDestination;
        const tail = mem.trimStart(u8, path[prefix.len..], "/");
        const first = if (mem.cutScalar(u8, tail, '/')) |pair| pair[0] else tail;
        // A dangling symlink must not be replaced by an implicit directory.
        if (@import("tree.zig").stat(pinned, first)) |_| return error.InvalidCopyDestination else |err| if (err != error.FileNotFound) return err;
        return .{ .path = try std.fs.path.join(arena, &.{ resolved, tail }), .directory = false };
    }
}
