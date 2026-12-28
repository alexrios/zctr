const std = @import("std");
const registry = @import("registry.zig");
const Content = @import("content.zig");
const Dir = std.Io.Dir;
const Bytes = []const u8;

const max_json = 4 * 1024 * 1024;
const max_compressed = 512 * 1024 * 1024;
const arch = switch (@import("builtin").cpu.arch) {
    .x86_64 => "amd64",
    .aarch64 => "arm64",
    .riscv64 => "riscv64",
    else => @compileError("unsupported image architecture"),
};

const Platform = struct {
    os: Bytes,
    architecture: Bytes,
    variant: ?Bytes = null,

    fn matches(self: Platform) bool {
        if (!eq(self.os, "linux") or !eq(self.architecture, arch)) return false;
        const variant = self.variant orelse return true;
        return variant.len == 0 or (eq(arch, "arm64") and eq(variant, "v8")) or (eq(arch, "amd64") and eq(variant, "v1"));
    }
};

pub const Descriptor = struct {
    mediaType: Bytes,
    digest: Bytes,
    size: usize,
    platform: ?Platform = null,

    pub fn compression(self: Descriptor) !enum { gzip, none, zstd } {
        const mime = self.mediaType;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar+gzip") or
            eq(mime, "application/vnd.docker.image.rootfs.diff.tar.gzip")) return .gzip;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar+zstd")) return .zstd;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar") or
            eq(mime, "application/vnd.docker.image.rootfs.diff.tar")) return .none;
        return error.UnsupportedLayerType;
    }
};

const Document = struct {
    schemaVersion: usize,
    mediaType: ?Bytes = null,
    manifests: ?[]const Descriptor = null,
    config: ?Descriptor = null,
    layers: ?[]const Descriptor = null,

    fn select(entries: []const Descriptor) !Descriptor {
        for (entries) |entry| {
            const platform = entry.platform orelse continue;
            if (platform.matches() and isManifest(entry.mediaType)) return entry;
        }
        return error.NoMatchingPlatform;
    }
};

fn isManifest(mime: Bytes) bool {
    return eq(mime, "application/vnd.oci.image.manifest.v1+json") or eq(mime, "application/vnd.docker.distribution.manifest.v2+json");
}

pub const Defaults = struct {
    Env: ?[]const Bytes = null,
    Cmd: ?[]const Bytes = null,
    Entrypoint: ?[]const Bytes = null,
    WorkingDir: ?Bytes = null,
    User: ?Bytes = null,
    StopSignal: ?Bytes = null,
    Volumes: ?std.json.Value = null,
};

const Config = struct {
    os: Bytes,
    architecture: Bytes,
    variant: ?Bytes = null,
    config: ?Defaults = null,
    rootfs: struct { type: Bytes, diff_ids: []const Bytes },
};

pub const Image = struct {
    digest: Bytes,
    manifest_digest: Bytes,
    config_digest: Bytes,
    defaults: Defaults,
    layers: []const Descriptor,
    diff_ids: []const Bytes,
};

pub const Policy = enum { always, missing, never };

pub const Store = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    dir: Dir,
    guard: std.Io.File,
    client: ?registry.Client = null,
    policy: Policy = .never,

    pub fn open(init: std.process.Init, name: Bytes, policy: Policy) !Store {
        const ref = try registry.Reference.parse(init.arena.allocator(), name);
        var store = try openCache(init, .use);
        errdefer store.close();
        inline for (.{ "refs", "blobs/sha256", "names", "leases" }) |path| {
            try store.dir.createDirPath(init.io, path);
        }
        store.client = .{ .arena = store.arena, .ref = ref, .http = .{ .allocator = init.gpa, .io = init.io, .read_buffer_size = 32768 } };
        store.policy = policy;
        return store;
    }

    // Pulls and startup share the lock until the image is published and a
    // running container holds its own lease. GC and removal take it exclusively.
    pub fn openCache(init: std.process.Init, mode: enum { use, read, edit, release }) !Store {
        const arena = init.arena.allocator();
        const path = try cachePath(init);
        const dir = if (mode == .use) try Dir.cwd().createDirPathOpen(init.io, path, .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .follow_symlinks = false },
        }) else try Dir.cwd().openDir(init.io, path, .{ .follow_symlinks = false });
        errdefer dir.close(init.io);
        return .{
            .dir = dir,
            .arena = arena,
            .io = init.io,
            .guard = try dir.openFile(init.io, ".", .{
                .lock = if (mode == .edit) .exclusive else .shared,
                .lock_nonblocking = mode == .release,
            }),
        };
    }

    pub fn close(self: *Store) void {
        if (self.client) |*client| client.http.deinit();
        self.guard.close(self.io);
        self.dir.close(self.io);
    }

    pub fn resolve(self: *Store) !Image {
        const ref = self.client.?.ref;
        const pinned = std.mem.startsWith(u8, ref.selector, "sha256:");
        const name = try ref.canonical(self.arena);
        const key = Content.hash(name);
        const pointer = try self.arena.print("refs/{s}", .{key[7..]});
        var known: ?Bytes = null;
        if (self.policy != .always) {
            known = self.dir.readFileAlloc(self.io, pointer, self.arena, .limited(72)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (pinned and known != null and !eq(known.?, ref.selector)) return error.InvalidReference;
        }

        const digest = known orelse if (pinned) ref.selector else blk: {
            if (self.policy == .never) return error.ImageNotCached;
            std.debug.print("Pulling {s}/{s}:{s}\n", .{ ref.host, ref.repository, ref.selector });
            const result = try self.client.?.get(.manifests, ref.selector, null, max_json);
            const d: Bytes = try self.arena.dupe(u8, &result.content.digest);
            try self.save(try self.blobPath(d), result.data);
            break :blk d;
        };
        const img = try self.inspect(digest);
        for (img.layers) |layer| try self.ensureLayer(layer);

        // Keep the original hash-to-digest pointers authoritative. Backfill
        // the display name on first use of a tag from an older cache.
        const label = try self.arena.print("names/{s}", .{key[7..]});
        if (known == null) {
            try self.save(label, name);
            try self.save(pointer, digest);
        } else self.dir.access(self.io, label, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            try self.save(label, name);
        };
        return img;
    }

    /// Reads the same native manifest and config for startup and collection.
    pub fn inspect(self: *Store, digest: Bytes) !Image {
        const top = try self.metadata(.manifests, digest, null);
        var doc = try self.document(top);
        var manifest_digest = digest;
        if (doc.manifests) |entries| {
            const selected = try Document.select(entries);
            manifest_digest = selected.digest;
            doc = try self.document(try self.metadata(.manifests, selected.digest, selected.size));
        }
        const desc = doc.config orelse return error.MissingConfig;
        if (!eq(desc.mediaType, "application/vnd.oci.image.config.v1+json") and
            !eq(desc.mediaType, "application/vnd.docker.container.image.v1+json")) return error.UnsupportedConfig;
        const bytes = try self.metadata(.blobs, desc.digest, desc.size);
        const cfg = try std.json.parseFromSliceLeaky(Config, self.arena, bytes, .{ .ignore_unknown_fields = true });
        const platform = Platform{ .os = cfg.os, .architecture = cfg.architecture, .variant = cfg.variant };
        if (!platform.matches()) return error.NoMatchingPlatform;

        const layers = doc.layers orelse return error.MissingLayers;
        if (!eq(cfg.rootfs.type, "layers") or cfg.rootfs.diff_ids.len != layers.len) return error.InvalidRootfs;
        if (layers.len > 128) return error.TooManyLayers;
        var budget: usize = max_compressed;
        for (layers, cfg.rootfs.diff_ids) |layer, diff_id| {
            _ = try layer.compression();
            try Content.validate(layer.digest);
            try Content.validate(diff_id);
            if (layer.size > budget) return error.ImageTooLarge;
            budget -= layer.size;
        }
        return .{
            .digest = digest,
            .manifest_digest = manifest_digest,
            .config_digest = desc.digest,
            .defaults = cfg.config orelse .{},
            .layers = layers,
            .diff_ids = cfg.rootfs.diff_ids,
        };
    }

    fn document(self: *Store, bytes: Bytes) !Document {
        const doc = try std.json.parseFromSliceLeaky(Document, self.arena, bytes, .{ .ignore_unknown_fields = true });
        if (doc.schemaVersion != 2) return error.UnsupportedSchema;
        if (doc.mediaType) |mime| {
            if (doc.manifests != null) {
                if (!eq(mime, "application/vnd.oci.image.index.v1+json") and
                    !eq(mime, "application/vnd.docker.distribution.manifest.list.v2+json")) return error.UnsupportedIndex;
            } else if (!isManifest(mime)) return error.UnsupportedManifest;
        }
        return doc;
    }

    pub fn blobPath(self: *Store, digest: Bytes) !Bytes {
        try Content.validate(digest);
        return self.arena.print("blobs/sha256/{s}", .{digest[7..]});
    }

    fn save(self: *Store, path: Bytes, bytes: Bytes) !void {
        var tmp = try self.dir.createFileAtomic(self.io, path, .{ .replace = true });
        defer tmp.deinit(self.io);
        try tmp.file.writeStreamingAll(self.io, bytes);
        try tmp.replace(self.io);
    }

    fn metadata(self: *Store, kind: registry.Client.Kind, digest: Bytes, size: ?usize) !Bytes {
        if (size) |n| if (n > max_json) return error.ContentTooLarge;
        const path = try self.blobPath(digest);
        const cached = self.dir.readFileAlloc(self.io, path, self.arena, .limited(max_json + 1)) catch |err| switch (err) {
            error.FileNotFound => null,
            error.StreamTooLong => if (self.policy == .always) null else return err,
            else => return err,
        };
        if (cached) |data| {
            const content = Content{ .digest = Content.hash(data), .size = data.len };
            if (content.check(digest, size)) |_| return data else |err| {
                if (self.policy != .always) return err;
            }
        }
        if (self.policy == .never) return error.ImageNotCached;
        const result = try self.client.?.get(kind, digest, null, max_json);
        try result.content.check(digest, size);
        try self.save(path, result.data);
        return result.data;
    }

    pub fn ensureLayer(self: *Store, layer: Descriptor) !void {
        const path = try self.blobPath(layer.digest);
        if (self.dir.openFile(self.io, path, .{})) |file| {
            defer file.close(self.io);
            if ((try file.stat(self.io)).size == layer.size) {
                var reader = file.reader(self.io, &.{});
                const content = try Content.copy(self.io, &reader.interface, null, layer.size);
                if (content.check(layer.digest, layer.size)) |_| return else |err| {
                    if (self.policy != .always) return err;
                }
            } else if (self.policy != .always) return error.SizeMismatch;
        } else |err| if (err != error.FileNotFound) return err;
        if (self.policy == .never) return error.ImageNotCached;
        std.debug.print("Downloading {s} ({d} bytes)\n", .{ layer.digest[7..19], layer.size });
        var tmp = try self.dir.createFileAtomic(self.io, path, .{ .replace = true });
        defer tmp.deinit(self.io);
        const result = try self.client.?.get(.blobs, layer.digest, tmp.file, layer.size);
        try result.content.check(layer.digest, layer.size);
        try tmp.replace(self.io);
    }
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

pub fn cachePath(init: std.process.Init) !Bytes {
    const arena = init.arena.allocator();
    const xdg = init.environ_map.get("XDG_CACHE_HOME") orelse "";
    const cache = if (std.fs.path.isAbsolute(xdg)) xdg else try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse return error.MissingHome, ".cache" });
    if (!std.fs.path.isAbsolute(cache)) return error.MissingHome;
    return std.fs.path.join(arena, &.{ cache, "zctr" });
}
