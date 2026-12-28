//! Disposable build roots share the normal runtime and read-only layer
//! mounts. A completed RUN is archived only after crun has returned.
const std = @import("std");
const Io = std.Io;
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
const Operation = union(enum) { run, workdir: Bytes, copy: Context.Plan };

pub const mime = "application/vnd.oci.image.layer.v1.tar";

pub fn execute(init: std.process.Init, store: *image.Store, base: image.Image, spec_in: Options.Spec, op: Operation) !image.Descriptor {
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
    defer tar.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .dir = bundle.dir },
        .inherit_dirs = layers.dirs,
        .stdin = .ignore,
        .stdout = .{ .file = tar },
        .stderr = .inherit,
    });
    if (!(try child.wait(io)).success()) return error.BuildLayerFailed;
    return store.putFile(mime, tar, image.max_compressed);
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
    var out = try Pack.open(init, def.spec, .stdout());
    defer out.close();
    var changes = Changes{ .init = init, .writer = &out, .layers = 0 };
    try changes.walk(upper, "", 0);
    try out.finish();
    return 0;
}
