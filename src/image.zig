const std = @import("std");
const registry = @import("registry.zig");
const Content = @import("content.zig");
const Dir = std.Io.Dir;
const Bytes = []const u8;

pub const max_json = 4 * 1024 * 1024;
pub const max_compressed = 512 * 1024 * 1024;
pub const arch = switch (@import("builtin").cpu.arch) {
    .x86_64 => "amd64",
    .aarch64 => "arm64",
    .riscv64 => "riscv64",
    else => @compileError("unsupported image architecture"),
};

pub const Platform = struct {
    os: Bytes = "linux",
    architecture: Bytes = arch,
    variant: ?Bytes = null,

    pub fn parse(raw: Bytes) !Platform {
        var it = std.mem.splitScalar(u8, raw, '/');
        if (!eq(it.next() orelse "", "linux")) return error.InvalidPlatform;
        const cpu = it.next() orelse return error.InvalidPlatform;
        const variant = it.next();
        if (it.next() != null or cpu.len == 0 or cpu.len > 32) return error.InvalidPlatform;
        for (cpu) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidPlatform;
        if (variant) |v| {
            if (v.len == 0 or v.len > 16) return error.InvalidPlatform;
            for (v) |c| if (!std.ascii.isAlphanumeric(c) and c != '.') return error.InvalidPlatform;
        }
        return .{ .architecture = cpu, .variant = variant };
    }

    pub fn matches(self: Platform, target: Platform) bool {
        if (!eq(self.os, "linux") or !eq(self.architecture, target.architecture)) return false;
        const actual = self.variant orelse "";
        if (target.variant) |v| return eq(v, actual) or (actual.len == 0 and defaultVariant(self.architecture, v));
        return actual.len == 0 or defaultVariant(self.architecture, actual);
    }

    fn defaultVariant(cpu: Bytes, v: Bytes) bool {
        return (eq(cpu, "arm64") and eq(v, "v8")) or (eq(cpu, "amd64") and eq(v, "v1")) or (eq(cpu, "arm") and eq(v, "v7"));
    }
};

pub const Schema = enum { oci, docker };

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

    pub fn layerMime(self: Descriptor, schema: Schema) !Bytes {
        return switch (try self.compression()) {
            .none => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar" else "application/vnd.docker.image.rootfs.diff.tar",
            .gzip => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar+gzip" else "application/vnd.docker.image.rootfs.diff.tar.gzip",
            .zstd => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar+zstd" else error.DockerZstdLayerUnsupported,
        };
    }
};

pub const Document = struct {
    schemaVersion: usize,
    mediaType: ?Bytes = null,
    manifests: ?[]const Descriptor = null,
    config: ?Descriptor = null,
    layers: ?[]const Descriptor = null,

    pub fn select(entries: []const Descriptor, target: Platform) !Descriptor {
        for (entries) |entry| {
            const platform = entry.platform orelse continue;
            if (platform.matches(target) and isManifest(entry.mediaType)) return entry;
        }
        return error.NoMatchingPlatform;
    }
    pub fn validManifest(mime: Bytes) bool {
        return isManifest(mime);
    }

    pub fn validIndex(mime: Bytes) bool {
        return eq(mime, "application/vnd.oci.image.index.v1+json") or eq(mime, "application/vnd.docker.distribution.manifest.list.v2+json");
    }
};

fn isManifest(mime: Bytes) bool {
    return eq(mime, "application/vnd.oci.image.manifest.v1+json") or eq(mime, "application/vnd.docker.distribution.manifest.v2+json");
}

pub const Health = struct {
    Test: ?[]const Bytes = null,
    Interval: ?u64 = null,
    Timeout: ?u64 = null,
    Retries: ?u32 = null,
    StartPeriod: ?u64 = null,
    StartInterval: ?u64 = null,
};

pub const Defaults = struct {
    Env: ?[]const Bytes = null,
    Cmd: ?[]const Bytes = null,
    Entrypoint: ?[]const Bytes = null,
    WorkingDir: ?Bytes = null,
    User: ?Bytes = null,
    StopSignal: ?Bytes = null,
    Volumes: ?std.json.Value = null,
    Labels: ?std.json.Value = null,
    ExposedPorts: ?std.json.Value = null,
    Healthcheck: ?Health = null,
    Shell: ?[]const Bytes = null,
};

pub const History = struct {
    created: ?Bytes = null,
    created_by: ?Bytes = null,
    author: ?Bytes = null,
    comment: ?Bytes = null,
    empty_layer: ?bool = null,
};

pub const Config = struct {
    created: ?Bytes = null,
    history: ?[]const History = null,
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
    platform: Platform,
    config: Config,
    defaults: Defaults,
    layers: []const Descriptor,
    diff_ids: []const Bytes,
};

pub const Policy = enum { always, missing, never };

pub const Store = struct {
    init: std.process.Init,
    io: std.Io,
    arena: std.mem.Allocator,
    dir: Dir,
    guard: std.Io.File,
    client: ?registry.Client = null,
    policy: Policy = .never,
    policy_path: ?Bytes = null,
    target: ?Platform = .{},
    publish_reference: bool = true,
    quiet: bool = false,
    verified: ?*Verified = null,

    // A single build can reference the same base through many cached steps.
    // Never carry a verification result across commands or a file change.
    pub const Verified = std.StringHashMapUnmanaged(Stamp);
    const Stamp = struct {
        inode: std.Io.File.INode,
        size: u64,
        ctime: i128,
        mtime: i128,

        fn of(st: std.Io.File.Stat) Stamp {
            return .{ .inode = st.inode, .size = st.size, .ctime = st.ctime.nanoseconds, .mtime = st.mtime.nanoseconds };
        }
    };

    pub fn open(init: std.process.Init, name: Bytes, policy: Policy) !Store {
        const ref = try registry.Reference.parse(init.arena.allocator(), name);
        var store = try openCache(init, .use);
        errdefer store.close();
        inline for (.{ "refs", "blobs", "blobs/sha256", "names", "leases" }) |path| {
            const sub = try store.dir.createDirPathOpen(init.io, path, .{
                .permissions = .fromMode(0o700),
                .open_options = .{ .follow_symlinks = false },
            });
            sub.close(init.io);
        }
        store.client = registry.Client.init(init, ref, if (policy == .never) .{ .host = ref.host } else try @import("auth.zig").config(init, ref.host));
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
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true, .MODE = true }, &st)) != .SUCCESS or
            !st.mask.UID or !st.mask.GID or !st.mask.MODE or st.uid != linux.getuid() or
            st.mode & 0o002 != 0 or (st.mode & 0o020 != 0 and st.gid != linux.getgid())) return error.UnsafeRuntimeDirectory;
        return .{
            .init = init,
            .dir = dir,
            .quiet = @import("cli.zig").silent(init),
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

    fn isLocallyComplete(self: *Store, digest: Bytes) bool {
        std.debug.assert(digest.len > 0);
        if (self.policy == .always) return false;
        var local_only = self.*;
        local_only.policy = .never;
        std.debug.assert(local_only.policy == .never);
        const img = local_only.inspect(digest) catch return false;
        for (img.layers) |l| {
            const path = local_only.blobPath(l.digest) catch return false;
            const ok = local_only.cachedLayer(path, l) catch false;
            if (!ok) return false;
        }
        return true;
    }

    fn pullVerifiedManifest(self: *Store, ref: registry.Reference, pinned: bool) !Bytes {
        std.debug.assert(self.policy != .never);
        std.debug.assert(self.client != null);
        const trust = @import("trust.zig");
        const need_sig = try trust.precheckPolicy(self.init, self.policy_path, "docker", ref, &.{});
        if (!self.quiet and !pinned) {
            std.debug.print("Pulling {s}/{s}:{s}\n", .{ ref.host, ref.repository, ref.selector });
        }
        const top = try self.client.?.get(.manifests, ref.selector, null, max_json);
        const top_digest: Bytes = try self.arena.dupe(u8, &top.content.digest);
        if (pinned and !eq(ref.selector, top_digest)) return error.DigestMismatch;
        if (need_sig) {
            const doc = try self.document(top.data);
            const selected_sub: ?Bytes = if (doc.manifests) |entries|
                (try Document.select(entries, self.target orelse .{})).digest
            else
                null;
            try trust.verifyPolicy(
                self.init,
                self.policy_path,
                "docker",
                ref,
                &self.client.?,
                top_digest,
                selected_sub,
                &.{},
            );
        }
        try self.save(try self.blobPath(top_digest), top.data);
        return top_digest;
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

        const cached_digest: ?Bytes = if (self.policy == .never)
            (known orelse if (pinned) ref.selector else return error.ImageNotCached)
        else if (known) |d|
            (if (self.isLocallyComplete(d)) d else null)
        else if (pinned and self.isLocallyComplete(ref.selector))
            ref.selector
        else
            null;

        const digest = if (cached_digest) |d| d else blk: {
            known = null;
            break :blk try self.pullVerifiedManifest(ref, pinned);
        };
        const img = try self.inspect(digest);
        for (img.layers) |layer| try self.ensureLayer(layer);

        if (!self.publish_reference) return img;
        // Store a directly selected manifest for a foreign platform. Native
        // tags keep the original index digest for older zctr versions.
        if (self.target != null and !img.platform.matches(.{})) {
            var local = ref;
            if (pinned) local.selector = img.manifest_digest;
            try self.tag(local, img.manifest_digest);
            var selected = img;
            selected.digest = img.manifest_digest;
            return selected;
        }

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

    pub fn tag(self: *Store, ref: registry.Reference, digest: Bytes) !void {
        try Content.validate(digest);
        if (std.mem.startsWith(u8, ref.selector, "sha256:") and !eq(ref.selector, digest)) return error.InvalidReference;
        const name = try ref.canonical(self.arena);
        const key = Content.hash(name);
        try self.save(try self.arena.print("names/{s}", .{key[7..]}), name);
        try self.save(try self.arena.print("refs/{s}", .{key[7..]}), digest);
    }

    pub fn put(self: *Store, mime: Bytes, data: Bytes) !Descriptor {
        const hash = Content.hash(data);
        const digest = try self.arena.dupe(u8, &hash);
        try self.save(try self.blobPath(digest), data);
        return .{ .mediaType = mime, .digest = digest, .size = data.len };
    }

    pub fn temporary(self: *Store) !std.Io.File {
        var bytes: [8]u8 = undefined;
        try self.io.randomSecure(&bytes);
        const path = try self.arena.print("blobs/sha256/{x}", .{&bytes});
        const file = try self.dir.createFile(self.io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        errdefer file.close(self.io);
        try self.dir.deleteFile(self.io, path);
        return file;
    }

    // Atomically publish the exact bytes that were hashed, even if a caller
    // is concurrently modifying a local archive.
    pub fn putFile(self: *Store, mime: Bytes, file: std.Io.File, limit: usize) !Descriptor {
        const objects = try self.dir.openDir(self.io, "blobs/sha256", .{ .follow_symlinks = false });
        defer objects.close(self.io);
        var tmp = try objects.createFileAtomic(self.io, "pending", .{ .replace = true, .permissions = .fromMode(0o600) });
        defer tmp.deinit(self.io);
        var reader = file.reader(self.io, &.{});
        const value = try Content.copy(self.io, &reader.interface, tmp.file, limit);
        const d = try self.arena.dupe(u8, &value.digest);
        const desc = Descriptor{ .mediaType = mime, .digest = d, .size = value.size };
        tmp.dest_sub_path = d[7..];
        // Concurrent builds can produce the same layer. Preserve the inode
        // readers are checking unless the existing bytes are corrupt.
        tmp.link(self.io) catch |err| {
            if (err != error.PathAlreadyExists) return err;
            const valid = self.cachedLayer(try self.blobPath(d), desc) catch |e| switch (e) {
                error.DigestMismatch, error.SizeMismatch => false,
                else => return e,
            };
            if (!valid) try tmp.replace(self.io);
        };
        return desc;
    }

    pub fn assemble(self: *Store, cfg: Config, layers: []const Descriptor) !Image {
        return self.assembleFormat(cfg, layers, .oci);
    }

    pub fn assembleFormat(self: *Store, cfg: Config, layers: []const Descriptor, schema: Schema) !Image {
        const opt: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
        const data = try std.json.Stringify.valueAlloc(self.arena, cfg, opt);
        if (data.len > max_json) return error.ContentTooLarge;
        const cfg_mime: Bytes = if (schema == .oci) "application/vnd.oci.image.config.v1+json" else "application/vnd.docker.container.image.v1+json";
        const man_mime: Bytes = if (schema == .oci) "application/vnd.oci.image.manifest.v1+json" else "application/vnd.docker.distribution.manifest.v2+json";
        const desc = try self.put(cfg_mime, data);
        const mapped = try self.arena.alloc(Descriptor, layers.len);
        for (layers, mapped) |src, *dst| {
            if (schema == .docker and (try src.compression()) == .zstd) {
                const tmp = try self.temporary();
                defer tmp.close(self.io);
                _ = try @import("layer.zig").decode(self, src, tmp, 1024 * 1024 * 1024);
                dst.* = try self.putFile("application/vnd.docker.image.rootfs.diff.tar", tmp, max_compressed);
            } else {
                dst.* = src;
                dst.mediaType = try src.layerMime(schema);
            }
        }
        const manifest = Document{ .schemaVersion = 2, .mediaType = man_mime, .config = desc, .layers = mapped };
        const blob = try self.put(man_mime, try std.json.Stringify.valueAlloc(self.arena, manifest, opt));
        const saved_target = self.target;
        self.target = null;
        defer self.target = saved_target;
        return self.inspect(blob.digest);
    }

    pub fn emptyScratch(self: *Store, target: Platform) !Image {
        return self.assemble(.{
            .architecture = target.architecture,
            .variant = target.variant,
            .os = "linux",
            .config = .{},
            .rootfs = .{ .type = "layers", .diff_ids = &.{} },
        }, &.{});
    }

    /// Reads the selected manifest and config for startup and collection.
    pub fn inspect(self: *Store, digest: Bytes) !Image {
        const top = try self.metadata(.manifests, digest, null);
        var doc = try self.document(top);
        var manifest_digest = digest;
        if (doc.manifests) |entries| {
            const selected = try Document.select(entries, self.target orelse .{});
            manifest_digest = selected.digest;
            doc = try self.document(try self.metadata(.manifests, selected.digest, selected.size));
        }
        const desc = doc.config orelse return error.MissingConfig;
        if (!eq(desc.mediaType, "application/vnd.oci.image.config.v1+json") and
            !eq(desc.mediaType, "application/vnd.docker.container.image.v1+json")) return error.UnsupportedConfig;
        const bytes = try self.metadata(.blobs, desc.digest, desc.size);
        const cfg = try std.json.parseFromSliceLeaky(Config, self.arena, bytes, .{ .ignore_unknown_fields = true });
        const platform = Platform{ .os = cfg.os, .architecture = cfg.architecture, .variant = cfg.variant };
        if (!eq(platform.os, "linux") or (self.target != null and !platform.matches(self.target.?))) return error.NoMatchingPlatform;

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
            .platform = platform,
            .config = cfg,
            .defaults = cfg.config orelse .{},
            .layers = layers,
            .diff_ids = cfg.rootfs.diff_ids,
        };
    }

    pub fn document(self: *Store, bytes: Bytes) !Document {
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

    pub fn save(self: *Store, path: Bytes, bytes: Bytes) !void {
        var tmp = try self.dir.createFileAtomic(self.io, path, .{ .replace = true, .permissions = .fromMode(0o600) });
        defer tmp.deinit(self.io);
        try tmp.file.writeStreamingAll(self.io, bytes);
        try tmp.replace(self.io);
    }

    pub fn metadata(self: *Store, kind: registry.Client.Kind, digest: Bytes, size: ?usize) !Bytes {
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

    fn cachedLayer(self: *Store, path: Bytes, layer: Descriptor) !bool {
        const file = self.dir.openFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer file.close(self.io);
        const st = try file.stat(self.io);
        if (st.kind != .file) return error.InvalidBlob;
        if (st.size != layer.size) return if (self.policy == .always) false else error.SizeMismatch;
        const stamp = Stamp.of(st);
        if (self.verified) |verified| {
            if (verified.get(layer.digest)) |known| {
                if (std.meta.eql(known, stamp)) return true;
            }
        }
        var reader = file.reader(self.io, &.{});
        const content = try Content.copy(self.io, &reader.interface, null, layer.size);
        content.check(layer.digest, layer.size) catch |err| return if (self.policy == .always) false else err;
        if (self.verified) |verified| {
            if (!std.meta.eql(stamp, Stamp.of(try file.stat(self.io)))) return error.SourceChanged;
            try verified.put(self.arena, layer.digest, stamp);
        }
        return true;
    }

    pub fn ensureLayer(self: *Store, layer: Descriptor) !void {
        const path = try self.blobPath(layer.digest);
        if (try self.cachedLayer(path, layer)) return;
        if (self.policy == .never) return error.ImageNotCached;
        const part = try self.arena.print("{s}.part", .{path});
        const fd = try std.posix.openat(self.dir.handle, part, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0o600);
        const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        try file.lock(self.io, .exclusive);
        const st = try file.stat(self.io);
        if (st.kind != .file) return error.InvalidTransferFile;
        // A concurrent pull can publish this inode while the lock is pending.
        if (try self.cachedLayer(path, layer)) {
            if (self.dir.statFile(self.io, part, .{ .follow_symlinks = false })) |v| {
                if (v.inode == st.inode) try self.dir.deleteFile(self.io, part);
            } else |err| if (err != error.FileNotFound) return err;
            return;
        }
        const on_disk = try self.dir.statFile(self.io, part, .{ .follow_symlinks = false });
        if (on_disk.inode != st.inode or st.nlink != 1) return error.InvalidTransferFile;
        if (st.size >= layer.size) try file.setLength(self.io, 0);
        if (!self.quiet) std.debug.print("Downloading {s} ({d} bytes)\n", .{ layer.digest[7..19], layer.size });
        const result = self.client.?.get(.blobs, layer.digest, file, layer.size) catch |err| {
            if (err == error.DigestMismatch or err == error.InvalidRegistryRange) try file.setLength(self.io, 0);
            return err;
        };
        result.content.check(layer.digest, layer.size) catch |err| {
            if (err == error.DigestMismatch) try file.setLength(self.io, 0);
            return err;
        };
        try self.dir.rename(part, self.dir, path, self.io);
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
