//! Build records pin intermediate manifests without creating image tags.
//! Builds hold the shared image-store lock. Pruning takes it exclusively.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Store = @import("image.zig").Store;
const files = @import("files.zig");
const Content = @import("content.zig");
const image = @import("image.zig");
const registry = @import("registry.zig");
const Bytes = []const u8;
const eq = @import("options.zig").eq;
const subdir = "build-v1";
pub const Record = struct {
    key: Bytes,
    digest: Bytes,
    instruction: Bytes,
    created_at_ms: i64,
    layer_bytes: u64,
};

pub const RemoteEntry = struct {
    key: Bytes,
    digest: Bytes,
    instruction: Bytes,
    layer_bytes: u64,
    manifest_raw: Bytes,
    config_raw: Bytes,
    layers: []const image.Descriptor,
};

const RemoteIndex = struct {
    version: u32 = 1,
    entries: []const RemoteEntry,
};

pub const RemoteCache = struct {
    ref: registry.Reference,
    base_url: Bytes,
    client: registry.Client,
    entries: std.StringArrayHashMapUnmanaged(RemoteEntry) = .empty,

    pub fn restore(self: *RemoteCache, init: std.process.Init, store: *Store, dir: Dir, key_id: Bytes) !?image.Image {
        const entry = self.entries.get(key_id) orelse return null;
        try Content.validate(entry.digest);
        const prev_client = store.client;
        const prev_policy = store.policy;
        store.client = self.client;
        store.policy = .missing;
        defer {
            store.client = prev_client;
            store.policy = prev_policy;
        }
        // Download only layer blobs missing locally, verifying content digests.
        for (entry.layers) |desc| {
            try store.ensureLayer(desc);
        }
        _ = try store.put("application/vnd.oci.image.config.v1+json", entry.config_raw);
        const m_desc = try store.put("application/vnd.oci.image.manifest.v1+json", entry.manifest_raw);
        if (!eq(m_desc.digest, entry.digest)) return error.DigestMismatch;
        const img = try store.inspect(entry.digest);
        try put(init, dir, entry.key, img.digest, entry.instruction, entry.layer_bytes);
        return img;
    }
};

pub fn pullRemote(init: std.process.Init, store: *Store, ref_str: Bytes) !?RemoteCache {
    const arena = store.arena;
    const clean = std.mem.cutPrefix(u8, ref_str, "docker://") orelse ref_str;
    const ref = try registry.Reference.parse(arena, clean);
    const cfg = try @import("auth.zig").config(init, ref.host);
    var client = registry.Client.init(init, ref, cfg);
    const base_url = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), ref.repository });
    const mresp = client.get(.manifests, ref.selector, null, image.max_json) catch |err| switch (err) {
        error.RegistryObjectNotFound => return null,
        else => return err,
    };
    const mdoc = try store.document(mresp.data);
    try image.verifyMediaType(mresp.content_type, mdoc.mediaType);
    const idx_desc = mdoc.config orelse return error.InvalidRemoteCache;
    const cresp = try client.get(.blobs, idx_desc.digest, null, image.max_json);
    try cresp.content.check(idx_desc.digest, idx_desc.size);
    const idx = try std.json.parseFromSliceLeaky(RemoteIndex, arena, cresp.data, .{ .ignore_unknown_fields = true });
    var map = std.StringArrayHashMapUnmanaged(RemoteEntry).empty;
    for (idx.entries) |e| try map.put(arena, e.key, e);
    return .{ .ref = ref, .base_url = base_url, .client = client, .entries = map };
}

pub fn pushRemote(init: std.process.Init, store: *Store, dir: Dir, ref_str: Bytes, keys: []const Bytes) !void {
    const arena = store.arena;
    const clean = std.mem.cutPrefix(u8, ref_str, "docker://") orelse ref_str;
    const ref = try registry.Reference.parse(arena, clean);
    if (std.mem.startsWith(u8, ref.selector, "sha256:")) return error.TagRequired;
    const cfg = try @import("auth.zig").config(init, ref.host);
    const prev_client = store.client;
    store.client = registry.Client.init(init, ref, cfg);
    defer store.client = prev_client;
    const base_url = try arena.print("{s}/v2/{s}", .{ try cfg.url(arena), ref.repository });

    var entries = std.ArrayList(RemoteEntry).empty;
    var layers = std.ArrayList(image.Descriptor).empty;
    var seen_layers = std.StringHashMapUnmanaged(void).empty;
    for (keys) |k| {
        const rec = (try get(init, dir, k)) orelse continue;
        const img = store.inspect(rec.digest) catch continue;
        const mraw = store.metadata(.manifests, img.manifest_digest, null) catch continue;
        const craw = store.metadata(.blobs, img.config_digest, null) catch continue;
        for (img.layers) |d| {
            if (!(try seen_layers.getOrPut(arena, d.digest)).found_existing) {
                _ = try @import("distribution.zig").uploadBlob(store, base_url, d);
                try layers.append(arena, d);
            }
        }
        try entries.append(arena, .{
            .key = rec.key,
            .digest = img.manifest_digest,
            .instruction = rec.instruction,
            .layer_bytes = rec.layer_bytes,
            .manifest_raw = mraw,
            .config_raw = craw,
            .layers = img.layers,
        });
    }
    if (layers.items.len == 0) {
        const empty_desc = try store.put("application/vnd.oci.image.layer.v1.tar", &.{});
        _ = try @import("distribution.zig").uploadBlob(store, base_url, empty_desc);
        try layers.append(arena, empty_desc);
    }
    const idx_json = try std.json.Stringify.valueAlloc(arena, RemoteIndex{ .entries = entries.items }, .{});
    const idx_desc = try store.put("application/vnd.zctr.buildcache.v1+json", idx_json);
    _ = try @import("distribution.zig").uploadBlob(store, base_url, idx_desc);
    const manifest_obj = .{
        .schemaVersion = 2,
        .mediaType = "application/vnd.oci.image.manifest.v1+json",
        .config = idx_desc,
        .layers = layers.items,
    };
    const manifest_bytes = try std.json.Stringify.valueAlloc(arena, manifest_obj, .{});
    const muri = try std.Uri.parse(try arena.print("{s}/manifests/{s}", .{ base_url, ref.selector }));
    const put_m = try store.client.?.request(.PUT, muri, .{ .data = manifest_bytes }, "application/vnd.oci.image.manifest.v1+json", false);
    if (put_m.status != .created) return error.RegistryManifestUploadFailed;
}

pub fn open(store: *Store) !Dir {
    return files.private(store.io, store.dir, subdir);
}

pub fn key(arena: std.mem.Allocator, input: anytype) !Bytes {
    const text = try std.json.Stringify.valueAlloc(arena, input, .{});
    const hash = Content.hash(text);
    return arena.dupe(u8, hash[7..]);
}

pub fn get(init: std.process.Init, dir: Dir, id: Bytes) !?Record {
    if (!Content.validKey(id)) return error.InvalidCacheKey;
    const record = files.read(init, dir, id, Record) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (!eq(id, record.key)) return error.InvalidCacheKey;
    try Content.validate(record.digest);
    return record;
}

pub fn put(init: std.process.Init, dir: Dir, id: Bytes, digest: Bytes, instruction: Bytes, size: u64) !void {
    try files.write(init, dir, id, Record{ .key = id, .digest = digest, .instruction = instruction, .layer_bytes = size, .created_at_ms = files.now(init.io) });
}

pub fn retain(store: *Store, roots: *std.StringHashMap(void)) !void {
    const dir = store.dir.openDir(store.io, subdir, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(store.io);
    try files.checkPrivate(dir);
    var it = dir.iterate();
    while (try it.next(store.io)) |item| {
        if (item.kind != .file or !Content.validKey(item.name)) continue;
        const data = try dir.readFileAlloc(store.io, item.name, store.arena, .limited(4096));
        const record = try std.json.parseFromSliceLeaky(Record, store.arena, data, .{});
        if (!eq(record.key, item.name)) return error.InvalidCacheKey;
        try Content.validate(record.digest);
        try roots.put(record.digest, {});
    }
}

pub fn run(init: std.process.Init, args: []const Bytes) !u8 {
    if (args.len >= 1) {
        const work = @import("workbuild.zig");
        if (eq(args[0], "from")) return work.from(init, args[1..]);
        if (eq(args[0], "config")) return work.config(init, args[1..]);
        if (eq(args[0], "copy") or eq(args[0], "add")) return work.copy(init, args[1..], eq(args[0], "add"));
        if (eq(args[0], "run")) return work.runStep(init, args[1..]);
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    const prune = eq(args[0], "prune");
    const json = args.len == 2 and eq(args[1], "--json");
    if (!prune and !eq(args[0], "du") and !eq(args[0], "ls")) return error.Usage;
    if (args.len == 2 and !json and !(prune and (eq(args[1], "-f") or eq(args[1], "--force")))) return error.Usage;
    var out = Io.Writer.Allocating.init(init.arena.allocator());
    var count: usize = 0;
    {
        var store = Store.openCache(init, if (prune) .edit else .read) catch |err| switch (err) {
            error.FileNotFound => return files.stdout(init, "{s}\n", .{if (json) "[]" else "No build cache"}),
            else => return err,
        };
        defer store.close();
        const dir = try open(&store);
        defer dir.close(init.io);
        var it = dir.iterate();
        if (json) try out.writer.writeByte('[') else if (!prune) try out.writer.writeAll("CACHE KEY\tSTEP\tLAYER BYTES\tIMAGE\n");
        while (try it.next(init.io)) |item| {
            if (item.kind != .file or !Content.validKey(item.name)) continue;
            if (prune) {
                try dir.deleteFile(init.io, item.name);
                if (json) {
                    if (count > 0) try out.writer.writeByte(',');
                    try out.writer.print("\"{s}\"", .{item.name});
                }
            } else {
                const record = try get(init, dir, item.name) orelse continue;
                if (json) {
                    if (count > 0) try out.writer.writeByte(',');
                    try out.writer.writeAll(try std.json.Stringify.valueAlloc(store.arena, record, .{}));
                } else try out.writer.print("{s}\t{s}\t{d}\t{s}\n", .{ record.key, record.instruction, record.layer_bytes, record.digest });
            }
            count += 1;
        }
    }
    const mount_bytes = if (eq(args[0], "du")) try @import("buildmounts.zig").cacheBytes(init) else 0;
    const pruned_mounts = if (prune) try @import("buildmounts.zig").pruneCache(init) else 0;
    if (json) try out.writer.writeAll("]\n") else if (prune) try out.writer.print("Removed {d} build records and {d} cache mounts\n", .{ count, pruned_mounts }) else if (eq(args[0], "du") and mount_bytes > 0) try out.writer.print("build-mounts\tCACHE\t{d}\t-\n", .{mount_bytes});
    try Io.File.stdout().writeStreamingAll(init.io, out.written());
    if (prune and !json) return @import("catalog.zig").run(init, .{ .gc = false });
    if (prune) {
        var gc_out = Io.Writer.Allocating.init(init.arena.allocator());
        try @import("catalog.zig").execute(init, .{ .gc = false }, &gc_out.writer);
    }
    return 0;
}
