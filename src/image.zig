const std = @import("std");
const registry = @import("registry.zig");
const Content = @import("content.zig");
const Dir = std.Io.Dir;
const Bytes = []const u8;

pub const max_json = 4 * 1024 * 1024;
pub const max_compressed: usize = 2 * 1024 * 1024 * 1024;
pub const max_uncompressed: usize = 4 * 1024 * 1024 * 1024;
pub const arch = switch (@import("builtin").cpu.arch) {
    .x86_64 => "amd64",
    .aarch64 => "arm64",
    .riscv64 => "riscv64",
    else => @compileError("unsupported image architecture"),
};

pub const max_index_depth: u8 = 4;

pub const Platform = struct {
    os: Bytes = "linux",
    architecture: Bytes = arch,
    variant: ?Bytes = null,
    @"os.version": ?Bytes = null,
    @"os.features": ?[]const Bytes = null,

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
    urls: ?[]const Bytes = null,
    platform: ?Platform = null,
    artifactType: ?Bytes = null,
    annotations: ?std.json.Value = null,
    data: ?Bytes = null,

    pub fn isNonDistributable(self: Descriptor) bool {
        const mime = self.mediaType;
        return eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar") or
            eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip") or
            eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd") or
            eq(mime, "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip");
    }

    pub fn compression(self: Descriptor) !enum { gzip, none, zstd } {
        const mime = self.mediaType;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar+gzip") or
            eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip") or
            eq(mime, "application/vnd.docker.image.rootfs.diff.tar.gzip") or
            eq(mime, "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip")) return .gzip;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar+zstd") or
            eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd")) return .zstd;
        if (eq(mime, "application/vnd.oci.image.layer.v1.tar") or
            eq(mime, "application/vnd.oci.image.layer.nondistributable.v1.tar") or
            eq(mime, "application/vnd.docker.image.rootfs.diff.tar")) return .none;
        return error.UnsupportedLayerType;
    }

    pub fn layerMime(self: Descriptor, schema: Schema) !Bytes {
        if (self.isNonDistributable()) {
            return switch (try self.compression()) {
                .none => "application/vnd.oci.image.layer.nondistributable.v1.tar",
                .gzip => if (schema == .oci) "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip" else "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip",
                .zstd => if (schema == .oci) "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd" else error.DockerZstdLayerUnsupported,
            };
        }
        return switch (try self.compression()) {
            .none => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar" else "application/vnd.docker.image.rootfs.diff.tar",
            .gzip => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar+gzip" else "application/vnd.docker.image.rootfs.diff.tar.gzip",
            .zstd => if (schema == .oci) "application/vnd.oci.image.layer.v1.tar+zstd" else error.DockerZstdLayerUnsupported,
        };
    }

    pub fn decodeInlineData(self: Descriptor, arena: std.mem.Allocator, limit: usize) !?Bytes {
        const raw_b64 = self.data orelse return null;
        if (self.size > limit) return error.ContentTooLarge;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(raw_b64) catch return error.InvalidInlineData;
        if (decoded_len != self.size) return error.SizeMismatch;
        const out = try arena.alloc(u8, decoded_len);
        std.base64.standard.Decoder.decode(out, raw_b64) catch return error.InvalidInlineData;
        const content = Content{ .digest = Content.hash(out), .size = out.len };
        try content.check(self.digest, self.size);
        return out;
    }
};

pub const Document = struct {
    schemaVersion: usize,
    mediaType: ?Bytes = null,
    artifactType: ?Bytes = null,
    manifests: ?[]const Descriptor = null,
    config: ?Descriptor = null,
    layers: ?[]const Descriptor = null,
    subject: ?Descriptor = null,
    annotations: ?std.json.Value = null,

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
    author: ?Bytes = null,
    history: ?[]const History = null,
    os: Bytes,
    architecture: Bytes,
    variant: ?Bytes = null,
    @"os.version": ?Bytes = null,
    @"os.features": ?[]const Bytes = null,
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
    // On-disk stamps live under verified/<hex> so restarts skip re-hashing
    // unchanged compressed layer blobs while still catching metadata or
    // boundary-byte tampering.
    pub const Verified = std.StringHashMapUnmanaged(Stamp);
    const stamp_magic = "zctrst1\x00";
    const stamp_bytes: usize = 64;
    const linux = std.os.linux;

    comptime {
        std.debug.assert(stamp_magic.len == 8);
        std.debug.assert(stamp_bytes == 64);
    }

    pub const Stamp = struct {
        dev_major: u32,
        dev_minor: u32,
        inode: u64,
        size: u64,
        ctime_sec: i64,
        ctime_nsec: u32,
        mtime_sec: i64,
        mtime_nsec: u32,
        edge_hash: u64,

        fn statFile(file: std.Io.File) !linux.Statx {
            std.debug.assert(file.handle >= 0);
            var st: linux.Statx = undefined;
            const mask: linux.STATX = .{
                .TYPE = true,
                .INO = true,
                .SIZE = true,
                .CTIME = true,
                .MTIME = true,
            };
            const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, mask, &st);
            if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
            if (!st.mask.TYPE or !st.mask.INO or !st.mask.SIZE or
                !st.mask.CTIME or !st.mask.MTIME) return error.StatFailed;
            if (st.mode & 0o170000 != 0o100000) return error.InvalidBlob;
            return st;
        }

        fn fromStatx(st: linux.Statx, edge_hash: u64) Stamp {
            std.debug.assert(st.mask.INO);
            std.debug.assert(st.mask.SIZE);
            return .{
                .dev_major = st.dev_major,
                .dev_minor = st.dev_minor,
                .inode = st.ino,
                .size = st.size,
                .ctime_sec = st.ctime.sec,
                .ctime_nsec = st.ctime.nsec,
                .mtime_sec = st.mtime.sec,
                .mtime_nsec = st.mtime.nsec,
                .edge_hash = edge_hash,
            };
        }

        fn edgeHash(io: std.Io, file: std.Io.File, size: u64) !u64 {
            std.debug.assert(file.handle >= 0);
            if (size == 0) return 0;
            var buf: [128]u8 = undefined;
            if (size <= buf.len) {
                const len: usize = @intCast(size);
                const got = try file.readPositionalAll(io, buf[0..len], 0);
                if (got != len) return error.SourceChanged;
                return std.hash.Wyhash.hash(size, buf[0..len]);
            }
            const head = try file.readPositionalAll(io, buf[0..64], 0);
            if (head != 64) return error.SourceChanged;
            const tail = try file.readPositionalAll(io, buf[64..128], size - 64);
            if (tail != 64) return error.SourceChanged;
            return std.hash.Wyhash.hash(size, &buf);
        }

        fn ofFile(io: std.Io, file: std.Io.File) !Stamp {
            const st = try statFile(file);
            const edge = try edgeHash(io, file, st.size);
            return fromStatx(st, edge);
        }

        pub fn encode(self: Stamp) [stamp_bytes]u8 {
            var out: [stamp_bytes]u8 = undefined;
            @memcpy(out[0..8], stamp_magic);
            std.mem.writeInt(u32, out[8..12], self.dev_major, .little);
            std.mem.writeInt(u32, out[12..16], self.dev_minor, .little);
            std.mem.writeInt(u64, out[16..24], self.inode, .little);
            std.mem.writeInt(u64, out[24..32], self.size, .little);
            std.mem.writeInt(i64, out[32..40], self.ctime_sec, .little);
            std.mem.writeInt(u32, out[40..44], self.ctime_nsec, .little);
            std.mem.writeInt(i64, out[44..52], self.mtime_sec, .little);
            std.mem.writeInt(u32, out[52..56], self.mtime_nsec, .little);
            std.mem.writeInt(u64, out[56..64], self.edge_hash, .little);
            return out;
        }

        pub fn decode(bytes: Bytes) ?Stamp {
            if (bytes.len != stamp_bytes) return null;
            if (!eq(bytes[0..8], stamp_magic)) return null;
            return .{
                .dev_major = std.mem.readInt(u32, bytes[8..12], .little),
                .dev_minor = std.mem.readInt(u32, bytes[12..16], .little),
                .inode = std.mem.readInt(u64, bytes[16..24], .little),
                .size = std.mem.readInt(u64, bytes[24..32], .little),
                .ctime_sec = std.mem.readInt(i64, bytes[32..40], .little),
                .ctime_nsec = std.mem.readInt(u32, bytes[40..44], .little),
                .mtime_sec = std.mem.readInt(i64, bytes[44..52], .little),
                .mtime_nsec = std.mem.readInt(u32, bytes[52..56], .little),
                .edge_hash = std.mem.readInt(u64, bytes[56..64], .little),
            };
        }
    };

    pub fn open(init: std.process.Init, name: Bytes, policy: Policy) !Store {
        const ref = try registry.Reference.parse(init.arena.allocator(), name);
        var store = try openCache(init, .use);
        errdefer store.close();
        inline for (.{ "refs", "blobs", "blobs/sha256", "names", "leases", "verified" }) |path| {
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
        const doc = try self.document(top.data);
        try verifyMediaType(top.content_type, doc.mediaType);
        try self.save(try self.blobPath(top_digest), top.data);
        const selected_sub: ?Bytes = if (doc.manifests) |entries|
            (try self.resolveIndexManifest(entries, self.target orelse .{}, 0)).digest
        else
            null;
        if (need_sig) {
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

        var local_verified: Verified = .empty;
        const owns_verified = self.verified == null;
        if (owns_verified) self.verified = &local_verified;
        defer if (owns_verified) {
            self.verified = null;
        };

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
        // Capture the newly written inode before link()/replace() closes tmp.file.
        const expected_st = try Stamp.statFile(tmp.file);
        // Concurrent builds can produce the same layer. Preserve the inode
        // readers are checking unless the existing bytes are corrupt.
        var published = true;
        tmp.link(self.io) catch |err| {
            if (err != error.PathAlreadyExists) return err;
            const valid = self.cachedLayer(try self.blobPath(d), desc) catch |e| switch (e) {
                error.DigestMismatch, error.SizeMismatch => false,
                else => return e,
            };
            if (!valid) {
                try tmp.replace(self.io);
            } else {
                published = false;
            }
        };
        if (published) {
            const published_file = try objects.openFile(self.io, d[7..], .{ .follow_symlinks = false });
            defer published_file.close(self.io);
            const stamp = try Stamp.ofFile(self.io, published_file);
            if (stamp.inode == expected_st.ino and stamp.dev_major == expected_st.dev_major and
                stamp.dev_minor == expected_st.dev_minor)
            {
                try self.writeStamp(d[7..], stamp);
                if (self.verified) |verified| {
                    try verified.put(self.arena, d, stamp);
                }
            }
        }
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
                _ = try @import("layer.zig").decode(self, src, tmp, max_uncompressed);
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

    pub fn resolveIndexManifest(self: *Store, entries: []const Descriptor, target: Platform, depth: u8) anyerror!Descriptor {
        if (depth >= max_index_depth) return error.TooManyIndexLevels;
        for (entries) |entry| {
            const platform = entry.platform orelse continue;
            if (platform.matches(target) and Document.validManifest(entry.mediaType)) return entry;
        }
        for (entries) |entry| {
            if (!Document.validIndex(entry.mediaType)) continue;
            if (entry.platform) |p| if (!p.matches(target)) continue;
            const sub_bytes = try self.metadataDescriptor(.manifests, entry);
            const sub_doc = try self.document(sub_bytes);
            if (sub_doc.manifests) |sub_entries| {
                return self.resolveIndexManifest(sub_entries, target, depth + 1) catch |err| switch (err) {
                    error.NoMatchingPlatform => continue,
                    else => return err,
                };
            }
        }
        return error.NoMatchingPlatform;
    }

    /// Reads the selected manifest and config for startup and collection.
    pub fn inspect(self: *Store, digest: Bytes) !Image {
        const top = try self.metadata(.manifests, digest, null);
        var doc = try self.document(top);
        var manifest_digest = digest;
        if (doc.manifests) |entries| {
            const selected = try self.resolveIndexManifest(entries, self.target orelse .{}, 0);
            manifest_digest = selected.digest;
            doc = try self.document(try self.metadataDescriptor(.manifests, selected));
        }
        const desc = doc.config orelse return error.MissingConfig;
        if (!eq(desc.mediaType, "application/vnd.oci.image.config.v1+json") and
            !eq(desc.mediaType, "application/vnd.docker.container.image.v1+json")) return error.UnsupportedConfig;
        const bytes = try self.metadataDescriptor(.blobs, desc);
        const cfg = try std.json.parseFromSliceLeaky(Config, self.arena, bytes, .{ .ignore_unknown_fields = true });
        const platform = Platform{ .os = cfg.os, .architecture = cfg.architecture, .variant = cfg.variant };
        if (!eq(platform.os, "linux") or (self.target != null and !platform.matches(self.target.?))) return error.NoMatchingPlatform;

        const layers = doc.layers orelse return error.MissingLayers;
        if (!eq(cfg.rootfs.type, "layers") or cfg.rootfs.diff_ids.len != layers.len) return error.InvalidRootfs;
        if (layers.len > 128) return error.TooManyLayers;
        var budget: usize = max_uncompressed;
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

    pub fn metadataDescriptor(self: *Store, kind: registry.Client.Kind, desc: Descriptor) !Bytes {
        if (try desc.decodeInlineData(self.arena, max_json)) |inline_bytes| {
            const path = try self.blobPath(desc.digest);
            const cached = self.dir.readFileAlloc(self.io, path, self.arena, .limited(max_json + 1)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            const valid = if (cached) |data| blk: {
                const content = Content{ .digest = Content.hash(data), .size = data.len };
                break :blk if (content.check(desc.digest, desc.size)) |_| true else |_| false;
            } else false;
            if (!valid) try self.save(path, inline_bytes);
            return inline_bytes;
        }
        return self.metadata(kind, desc.digest, desc.size);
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
        if (kind == .manifests) {
            const doc = try self.document(result.data);
            try verifyMediaType(result.content_type, doc.mediaType);
        }
        try self.save(path, result.data);
        return result.data;
    }

    fn readStamp(self: *Store, hex: Bytes) ?Stamp {
        std.debug.assert(Content.validKey(hex));
        std.debug.assert(hex.len == 64);
        const dir = self.dir.openDir(self.io, "verified", .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir => return null,
                else => return null,
            }
        };
        defer dir.close(self.io);
        const file = dir.openFile(self.io, hex, .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
                else => return null,
            }
        };
        defer file.close(self.io);
        const st = file.stat(self.io) catch return null;
        if (st.kind != .file or st.size != stamp_bytes) return null;
        var buf: [stamp_bytes]u8 = undefined;
        const n = file.readPositionalAll(self.io, &buf, 0) catch return null;
        if (n != stamp_bytes) return null;
        return Stamp.decode(&buf);
    }

    fn writeStamp(self: *Store, hex: Bytes, stamp: Stamp) !void {
        std.debug.assert(Content.validKey(hex));
        std.debug.assert(hex.len == 64);
        const dir = try self.dir.createDirPathOpen(self.io, "verified", .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .follow_symlinks = false },
        });
        defer dir.close(self.io);
        const encoded = stamp.encode();
        try @import("files.zig").atomic(self.io, dir, hex, &encoded);
    }

    fn cachedLayer(self: *Store, path: Bytes, layer: Descriptor) !bool {
        std.debug.assert(path.len > 0);
        try Content.validate(layer.digest);
        const file = self.dir.openFile(self.io, path, .{ .follow_symlinks = false }) catch |err| {
            switch (err) {
                error.FileNotFound => return false,
                else => return err,
            }
        };
        defer file.close(self.io);
        const st = try Stamp.statFile(file);
        if (st.size != layer.size) {
            return if (self.policy == .always) false else error.SizeMismatch;
        }
        const stamp = Stamp.fromStatx(st, try Stamp.edgeHash(self.io, file, st.size));
        if (self.verified) |verified| {
            if (verified.get(layer.digest)) |known| {
                if (std.meta.eql(known, stamp)) return true;
            }
        }
        const hex = layer.digest[7..];
        if (self.readStamp(hex)) |known| {
            if (std.meta.eql(known, stamp)) {
                if (self.verified) |verified| {
                    try verified.put(self.arena, layer.digest, stamp);
                }
                return true;
            }
        }
        var reader = file.reader(self.io, &.{});
        const content = try Content.copy(self.io, &reader.interface, null, layer.size);
        content.check(layer.digest, layer.size) catch |err| {
            return if (self.policy == .always) false else err;
        };
        if (!std.meta.eql(stamp, try Stamp.ofFile(self.io, file))) return error.SourceChanged;
        try self.writeStamp(hex, stamp);
        if (self.verified) |verified| {
            try verified.put(self.arena, layer.digest, stamp);
        }
        return true;
    }

    pub fn ensureLayer(self: *Store, layer: Descriptor) !void {
        const path = try self.blobPath(layer.digest);
        if (try layer.decodeInlineData(self.arena, max_compressed)) |inline_bytes| {
            const ok = self.cachedLayer(path, layer) catch |err| switch (err) {
                error.DigestMismatch, error.SizeMismatch => false,
                else => return err,
            };
            if (!ok) {
                try self.save(path, inline_bytes);
                const file = try self.dir.openFile(self.io, path, .{ .follow_symlinks = false });
                defer file.close(self.io);
                const stamp = try Stamp.ofFile(self.io, file);
                try self.writeStamp(layer.digest[7..], stamp);
                if (self.verified) |verified| {
                    try verified.put(self.arena, layer.digest, stamp);
                }
            }
            return;
        }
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
        const stamp = try Stamp.ofFile(self.io, file);
        try self.writeStamp(layer.digest[7..], stamp);
        if (self.verified) |verified| {
            try verified.put(self.arena, layer.digest, stamp);
        }
    }
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

/// Per OCI Distribution spec: if both Content-Type (stripped of parameters)
/// and the manifest's mediaType field are present, they must match.
pub fn verifyMediaType(content_type: ?Bytes, doc_media_type: ?Bytes) !void {
    const ct = content_type orelse return;
    const mt = doc_media_type orelse return;
    if (ct.len == 0 or mt.len == 0) return;
    if (!std.ascii.eqlIgnoreCase(ct, mt)) return error.ManifestMediaTypeMismatch;
}

pub fn cachePath(init: std.process.Init) !Bytes {
    const arena = init.arena.allocator();
    const xdg = init.environ_map.get("XDG_CACHE_HOME") orelse "";
    const cache = if (std.fs.path.isAbsolute(xdg)) xdg else try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse return error.MissingHome, ".cache" });
    if (!std.fs.path.isAbsolute(cache)) return error.MissingHome;
    return std.fs.path.join(arena, &.{ cache, "zctr" });
}

test "Stamp encode and decode round-trip and validation" {
    const original = Store.Stamp{
        .dev_major = 8,
        .dev_minor = 2,
        .inode = 0x1234_5678_9abc_def0,
        .size = 363 * 1024 * 1024,
        .ctime_sec = 1_700_000_001,
        .ctime_nsec = 123_456_789,
        .mtime_sec = 1_700_000_002,
        .mtime_nsec = 987_654_321,
        .edge_hash = 0xfedc_ba98_7654_3210,
    };
    const encoded = original.encode();
    const decoded = Store.Stamp.decode(&encoded) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(original, decoded);

    try std.testing.expect(Store.Stamp.decode(encoded[0 .. encoded.len - 1]) == null);
    var bad_magic = encoded;
    bad_magic[0] ^= 1;
    try std.testing.expect(Store.Stamp.decode(&bad_magic) == null);
}

test "Descriptor supports non-distributable layers and preserves media type" {
    const oci_tar = Descriptor{ .mediaType = "application/vnd.oci.image.layer.nondistributable.v1.tar", .digest = "sha256:0000000000000000000000000000000000000000000000000000000000000000", .size = 0 };
    const oci_gz = Descriptor{ .mediaType = "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip", .digest = oci_tar.digest, .size = 0 };
    const oci_zstd = Descriptor{ .mediaType = "application/vnd.oci.image.layer.nondistributable.v1.tar+zstd", .digest = oci_tar.digest, .size = 0 };
    const docker_foreign = Descriptor{ .mediaType = "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip", .digest = oci_tar.digest, .size = 0 };
    const normal_gz = Descriptor{ .mediaType = "application/vnd.oci.image.layer.v1.tar+gzip", .digest = oci_tar.digest, .size = 0 };

    try std.testing.expect(oci_tar.isNonDistributable());
    try std.testing.expect(oci_gz.isNonDistributable());
    try std.testing.expect(oci_zstd.isNonDistributable());
    try std.testing.expect(docker_foreign.isNonDistributable());
    try std.testing.expect(!normal_gz.isNonDistributable());

    try std.testing.expectEqual(.none, try oci_tar.compression());
    try std.testing.expectEqual(.gzip, try oci_gz.compression());
    try std.testing.expectEqual(.zstd, try oci_zstd.compression());
    try std.testing.expectEqual(.gzip, try docker_foreign.compression());

    try std.testing.expectEqualStrings("application/vnd.oci.image.layer.nondistributable.v1.tar", try oci_tar.layerMime(.oci));
    try std.testing.expectEqualStrings("application/vnd.oci.image.layer.nondistributable.v1.tar+gzip", try oci_gz.layerMime(.oci));
    try std.testing.expectEqualStrings("application/vnd.docker.image.rootfs.foreign.diff.tar.gzip", try oci_gz.layerMime(.docker));
    try std.testing.expectEqualStrings("application/vnd.oci.image.layer.nondistributable.v1.tar+gzip", try docker_foreign.layerMime(.oci));
    try std.testing.expectError(error.DockerZstdLayerUnsupported, oci_zstd.layerMime(.docker));
}

test "Descriptor decodeInlineData validates base64, size, and digest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty_json = "{}";
    const empty_digest = Content.hash(empty_json);
    const valid = Descriptor{
        .mediaType = "application/vnd.oci.empty.v1+json",
        .digest = &empty_digest,
        .size = empty_json.len,
        .data = "e30=",
    };
    const decoded = (try valid.decodeInlineData(arena, max_json)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("{}", decoded);

    var bad_b64 = valid;
    bad_b64.data = "!!!";
    try std.testing.expectError(error.InvalidInlineData, bad_b64.decodeInlineData(arena, max_json));

    var bad_size = valid;
    bad_size.size = 3;
    try std.testing.expectError(error.SizeMismatch, bad_size.decodeInlineData(arena, max_json));

    var bad_digest = valid;
    bad_digest.digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectError(error.DigestMismatch, bad_digest.decodeInlineData(arena, max_json));

    var no_data = valid;
    no_data.data = null;
    try std.testing.expect((try no_data.decodeInlineData(arena, max_json)) == null);
}
