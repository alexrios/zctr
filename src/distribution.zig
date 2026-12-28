//! Image names, platform selection and OCI Distribution uploads.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Bytes = []const u8;
const image = @import("image.zig");
const registry = @import("registry.zig");
const files = @import("files.zig");
const Content = @import("content.zig");
const Options = @import("options.zig");
const eq = Options.eq;

pub fn local(init: std.process.Init, name: Bytes) !image.Store {
    const arena = init.arena.allocator();
    const input = if (mem.startsWith(u8, name, "sha256:")) try arena.print("local@{s}", .{name}) else name;
    var store = try image.Store.open(init, input, .never);
    store.target = null;
    store.publish_reference = false;
    return store;
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const pull = eq(cmd, "pull");
    const history = eq(cmd, "history");
    var platform: ?image.Platform = null;
    var json = false;
    var name: ?Bytes = null;
    var dest: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (try Options.value(args, &i, "--platform")) |v| {
            platform = try image.Platform.parse(v);
        } else if (eq(arg, "--json")) {
            json = true;
        } else if (mem.startsWith(u8, arg, "-")) return error.Usage else if (name == null) {
            name = arg;
        } else if (eq(cmd, "tag") and dest == null) {
            dest = arg;
        } else return error.Usage;
    }
    const input = name orelse return error.Usage;
    var store = if (pull) try image.Store.open(init, input, .always) else try local(init, input);
    defer store.close();
    if (platform) |p| store.target = p;
    const img = try store.resolve();
    const ref = store.client.?.ref;
    if (pull) {
        const pin = try arena.print("{s}/{s}@{s}", .{ ref.host, ref.repository, img.digest });
        if (json) return files.json(init, .{ .reference = pin, .digest = img.digest, .platform = img.platform });
        return files.stdout(init, "{s}\n", .{pin});
    }
    if (eq(cmd, "tag")) {
        const to = try registry.Reference.parse(arena, dest orelse return error.Usage);
        if (mem.startsWith(u8, to.selector, "sha256:")) return error.TagRequired;
        try store.tag(to, img.digest);
        return files.stdout(init, "{s}\n", .{try to.canonical(arena)});
    }
    if (eq(cmd, "push")) return push(init, &store, img, json);
    if (history) {
        const records = img.config.history orelse &.{};
        if (json) return files.json(init, records);
        var out = Io.Writer.Allocating.init(arena);
        try out.writer.writeAll("CREATED\tEMPTY LAYER\tCREATED BY\n");
        var j = records.len;
        while (j > 0) {
            j -= 1;
            const record = records[j];
            const line = record.created_by orelse "-";
            try out.writer.print("{s}\t{}\t", .{ record.created orelse "-", record.empty_layer orelse false });
            for (line) |c| try out.writer.writeByte(if (c < 32 or c == 127) ' ' else c);
            try out.writer.writeByte('\n');
        }
        try Io.File.stdout().writeStreamingAll(init.io, out.written());
        return 0;
    }
    var defaults = img.defaults;
    const env = defaults.Env orelse &.{};
    const keys = try arena.alloc(Bytes, env.len);
    for (env, keys) |v, *key| key.* = if (mem.cutScalar(u8, v, '=')) |kv| kv[0] else v;
    defaults.Env = null;
    return files.json(init, .{
        .reference = try ref.canonical(arena),
        .digest = img.digest,
        .manifest_digest = img.manifest_digest,
        .config_digest = img.config_digest,
        .platform = img.platform,
        .created = img.config.created,
        .config = defaults,
        .environment_keys = keys,
        .layers = img.layers,
        .diff_ids = img.diff_ids,
    });
}

fn upload(store: *image.Store, base: Bytes, desc: image.Descriptor) !bool {
    const client = &store.client.?;
    const arena = store.arena;
    const blob = try std.Uri.parse(try arena.print("{s}/blobs/{s}", .{ base, desc.digest }));
    const check = try client.request(.HEAD, blob, null, "", false);
    if (check.status == .ok) {
        if (check.digest) |d| if (!eq(d, desc.digest)) return error.DigestMismatch;
        return false;
    }
    if (check.status != .not_found) return error.RegistryBlobCheckFailed;
    const url = try std.Uri.parse(try arena.print("{s}/blobs/uploads/", .{base}));
    const post = try client.request(.POST, url, .{ .data = "" }, "application/octet-stream", false);
    if (post.status != .accepted) return error.RegistryUploadRejected;
    const loc = post.location orelse return error.MissingUploadLocation;
    if (mem.findScalar(u8, loc, '#') != null) return error.InvalidUploadLocation;
    const target = try arena.print("{s}{c}digest={s}", .{ loc, if (mem.findScalar(u8, loc, '?') != null) @as(u8, '&') else '?', desc.digest });
    var buf = try arena.alloc(u8, target.len + 8192);
    @memcpy(buf[0..target.len], target);
    const uri = try url.resolveInPlace(target.len, &buf);
    const file = try store.dir.openFile(store.io, try store.blobPath(desc.digest), .{ .follow_symlinks = false });
    defer file.close(store.io);
    const put = try client.request(.PUT, uri, .{ .blob = .{ .file = file, .size = desc.size } }, "application/octet-stream", false);
    if (put.status != .created) return error.RegistryBlobUploadFailed;
    if (put.digest) |d| if (!eq(d, desc.digest)) return error.DigestMismatch;
    return true;
}

fn push(init: std.process.Init, store: *image.Store, img: image.Image, json: bool) !u8 {
    const client = &store.client.?;
    const ref = client.ref;
    if (mem.startsWith(u8, ref.selector, "sha256:")) return error.TagRequired;
    const arena = store.arena;
    client.cfg = try @import("auth.zig").config(init, ref.host);
    const base = try arena.print("{s}/v2/{s}", .{ try client.cfg.url(arena), ref.repository });
    const data = try store.metadata(.manifests, img.manifest_digest, null);
    const doc = try store.document(data);
    var uploaded: usize = @intFromBool(try upload(store, base, doc.config.?));
    for (img.layers) |layer| uploaded += @intFromBool(try upload(store, base, layer));
    const uri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base, ref.selector }));
    const reply = try client.request(.PUT, uri, .{ .data = data }, doc.mediaType orelse "application/vnd.oci.image.manifest.v1+json", false);
    if (reply.status != .created) return error.RegistryManifestUploadFailed;
    if (reply.digest) |d| if (!eq(img.manifest_digest, d)) return error.DigestMismatch;
    const reused = img.layers.len + 1 - uploaded;
    if (json) return files.json(init, .{ .digest = img.manifest_digest, .uploaded = uploaded, .reused = reused });
    return files.stdout(init, "{s} uploaded={d} reused={d}\n", .{ img.manifest_digest, uploaded, reused });
}
