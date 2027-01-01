//! Save and load a single selected OCI image or Docker archive. Archive
//! paths are keys only. The loader never creates paths named by tar records.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const mem = std.mem;
const image = @import("image.zig");
const Store = image.Store;
const Descriptor = image.Descriptor;
const Reference = @import("registry.zig").Reference;
const Content = @import("content.zig");
const Options = @import("options.zig");
const eq = Options.eq;
const files = @import("files.zig");
const layer = @import("layer.zig");
const Archive = @import("archive.zig");

const config_mime = "application/vnd.oci.image.config.v1+json";
const layer_mime = "application/vnd.oci.image.layer.v1.tar";
const manifest_mime = "application/vnd.oci.image.manifest.v1+json";
const layout = "{\"imageLayoutVersion\":\"1.0.0\"}\n";
const max_tar: u64 = 4 * 1024 * 1024 * 1024;
const Format = enum { oci, docker, @"oci-dir" };
const Docker = struct { Config: Bytes, RepoTags: ?[]const Bytes = null, Layers: []const Bytes };

pub fn dockerRepoTag(arena: mem.Allocator, canonical: Bytes) !Bytes {
    std.debug.assert(canonical.len > 0);
    var out = canonical;
    if (mem.cutPrefix(u8, out, "registry-1.docker.io/")) |rest| {
        out = rest;
        if (mem.cutPrefix(u8, out, "library/")) |lib_rest| out = lib_rest;
    }
    std.debug.assert(out.len > 0);
    return arena.dupe(u8, out);
}

fn splitRepoTag(raw: Bytes) struct { repo: Bytes, tag: Bytes } {
    if (mem.cutScalarLast(u8, raw, ':')) |pair| {
        if (mem.findScalar(u8, pair[1], '/') == null and pair[1].len > 0) {
            return .{ .repo = pair[0], .tag = pair[1] };
        }
    }
    return .{ .repo = raw, .tag = "latest" };
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    const save = eq(cmd, "save");
    const importing = eq(cmd, "import");
    var path: ?Bytes = null;
    var name: ?Bytes = null;
    var platform: ?image.Platform = null;
    var format: Format = .oci;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try Options.value(args, &i, "--platform")) |v| {
            platform = try image.Platform.parse(v);
        } else if (try Options.value(args, &i, "--output") orelse try Options.value(args, &i, "-o")) |v| {
            if (!save or path != null) return error.Usage;
            path = v;
        } else if (try Options.value(args, &i, "--input") orelse try Options.value(args, &i, "-i")) |v| {
            if (save or path != null) return error.Usage;
            path = v;
        } else if (try Options.value(args, &i, "--format")) |v| {
            if (!save) return error.Usage;
            format = std.meta.stringToEnum(Format, v) orelse return error.InvalidImageFormat;
        } else if (try Options.value(args, &i, "--name")) |v| {
            if (save or name != null) return error.Usage;
            name = v;
        } else if (mem.startsWith(u8, a, "-") and !eq(a, "-")) return error.Usage else if (!save and path == null) {
            path = a;
        } else if (name == null) {
            name = a;
        } else return error.Usage;
    }
    if (save) return write(init, name orelse return error.Usage, path orelse "-", format, platform);
    if (importing and name == null) return error.Usage;
    const io = init.io;
    const arena = init.arena.allocator();
    var store = try Store.open(init, "local", .never);
    defer store.close();
    store.target = platform;
    var source = Input{ .store = &store };
    defer if (source.dir) |d| d.close(io);
    const filename = path orelse "-";
    const dir = !eq(filename, "-") and (try Dir.cwd().statFile(io, filename, .{ .follow_symlinks = false })).kind == .directory;
    var top_digest: Bytes = "";
    if (dir) {
        if (importing) return error.ExpectedTarFile;
        source.dir = try Dir.cwd().openDir(io, filename, .{ .follow_symlinks = false });
    } else {
        const file = try inputFile(&store, filename);
        defer file.close(io);
        if (importing) {
            const desc = try store.putFile(try media(file, io), file, image.max_compressed);
            const diff = try layer.decode(&store, desc, null, image.max_uncompressed);
            const target = platform orelse image.Platform{};
            const img = try store.assemble(.{
                .os = "linux",
                .architecture = target.architecture,
                .variant = target.variant,
                .config = .{ .Cmd = &.{"/bin/sh"}, .Env = &.{"PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"} },
                .history = &.{.{ .created_by = "zctr import" }},
                .rootfs = .{ .type = "layers", .diff_ids = &.{&diff.digest} },
            }, &.{desc});
            try @import("unpacked.zig").verify(&store, img);
            top_digest = img.digest;
        } else try source.readArchive(file);
    }
    if (!importing) top_digest = try source.load(&name);
    const ref = try Reference.parse(arena, name orelse return error.ImageNameRequired);
    try store.tag(ref, top_digest);
    return files.stdout(init, "{s}\t{s}\n", .{ try ref.canonical(arena), top_digest });
}

pub fn loadIntoStore(init: std.process.Init, filename: Bytes, tag_filter: ?Bytes, platform: ?image.Platform) !Bytes {
    const io = init.io;
    var store = try Store.open(init, "local", .never);
    defer store.close();
    store.target = platform;
    var source = Input{ .store = &store, .tag_filter = tag_filter };
    defer if (source.dir) |d| d.close(io);
    const is_dir = (try Dir.cwd().statFile(io, filename, .{ .follow_symlinks = false })).kind == .directory;
    if (is_dir) {
        source.dir = try Dir.cwd().openDir(io, filename, .{ .follow_symlinks = false });
    } else {
        const file = try inputFile(&store, filename);
        defer file.close(io);
        try source.readArchive(file);
    }
    var ignored: ?Bytes = "local/ingested:tmp";
    return source.load(&ignored);
}

fn inputFile(store: *Store, filename: Bytes) !Io.File {
    if (!eq(filename, "-")) {
        const file = try Dir.cwd().openFile(store.io, filename, .{ .follow_symlinks = false });
        errdefer file.close(store.io);
        const st = try file.stat(store.io);
        if (st.kind != .file or st.size > max_tar) return error.ExpectedTarFile;
        return file;
    }
    const file = try store.temporary();
    errdefer file.close(store.io);
    var buf: [65536]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(store.io, &buf);
    _ = try Content.copy(store.io, &reader.interface, file, max_tar);
    return file;
}

fn media(file: Io.File, io: Io) !Bytes {
    var buf: [4]u8 = undefined;
    if (try file.readPositionalAll(io, &buf, 0) < 4) return error.InvalidArchive;
    if (mem.eql(u8, buf[0..2], "\x1f\x8b")) return layer_mime ++ "+gzip";
    if (mem.eql(u8, &buf, "\x28\xb5\x2f\xfd")) return layer_mime ++ "+zstd";
    return layer_mime;
}

const Output = struct {
    io: Io,
    dir: ?Dir = null,
    tar: ?*std.tar.Writer = null,

    fn bytes(out: Output, path: Bytes, data: Bytes) !void {
        if (out.dir) |dir| return files.atomic(out.io, dir, path, data);
        try out.tar.?.writeFileBytes(path, data, .{ .mode = 0o600 });
    }

    fn file(out: Output, path: Bytes, src: Io.File) !void {
        var reader = src.reader(out.io, &.{});
        if (out.dir) |dir| {
            const target = try dir.createFile(out.io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
            defer target.close(out.io);
            var buf: [16384]u8 = undefined;
            var writer = target.writer(out.io, &buf);
            const size = try reader.getSize();
            if (try writer.interface.sendFileAll(&reader, .limited(size)) != size) return error.SizeMismatch;
            try writer.interface.flush();
        } else try out.tar.?.writeFile(path, &reader, 0);
    }

    fn emit(out: Output, store: *Store, img: image.Image, name: Bytes, docker: bool) !void {
        const arena = store.arena;
        const manifest = try store.metadata(.manifests, img.manifest_digest, null);
        const doc = try store.document(manifest);
        const config_path = try store.blobPath(img.config_digest);
        const config_file = try store.dir.openFile(out.io, config_path, .{ .follow_symlinks = false });
        defer config_file.close(out.io);
        var seen = std.StringHashMap(void).init(arena);
        if (docker) {
            const cfg = try arena.print("{s}.json", .{img.config_digest[7..]});
            try out.file(cfg, config_file);
            const names = try arena.alloc(Bytes, img.layers.len);
            var remaining: usize = image.max_uncompressed;
            for (img.layers, img.diff_ids, names) |desc, diff, *path| {
                path.* = try arena.print("{s}/layer.tar", .{diff[7..]});
                if ((try seen.getOrPut(diff)).found_existing) continue;
                const tar = try store.temporary();
                defer tar.close(out.io);
                const data = try layer.decode(store, desc, tar, remaining);
                try data.check(diff, null);
                remaining -= data.size;
                try out.file(path.*, tar);
            }
            const repo_tag = try dockerRepoTag(arena, name);
            const contents = [_]Docker{.{ .Config = cfg, .Layers = names, .RepoTags = &.{repo_tag} }};
            try out.bytes("manifest.json", try std.json.Stringify.valueAlloc(arena, contents, .{}));
            const rt = splitRepoTag(repo_tag);
            const top_id = if (img.diff_ids.len > 0) img.diff_ids[img.diff_ids.len - 1][7..] else img.config_digest[7..];
            var tag_obj = std.json.ObjectMap.empty;
            try tag_obj.put(arena, rt.tag, .{ .string = top_id });
            var repos_obj = std.json.ObjectMap.empty;
            try repos_obj.put(arena, rt.repo, .{ .object = tag_obj });
            return out.bytes("repositories", try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = repos_obj }, .{}));
        }
        if (out.dir) |d| try d.createDirPath(out.io, "blobs/sha256");
        try out.bytes("oci-layout", layout);
        const index = .{ .schemaVersion = @as(u8, 2), .mediaType = "application/vnd.oci.image.index.v1+json", .manifests = .{.{
            .mediaType = doc.mediaType orelse manifest_mime,
            .digest = img.manifest_digest,
            .size = manifest.len,
            .platform = img.platform,
            .annotations = .{ .@"org.opencontainers.image.ref.name" = name },
        }} };
        try out.bytes("index.json", try std.json.Stringify.valueAlloc(arena, index, .{ .emit_null_optional_fields = false }));
        try out.bytes(try store.blobPath(img.manifest_digest), manifest);
        try out.file(config_path, config_file);
        for (img.layers) |desc| {
            if ((try seen.getOrPut(desc.digest)).found_existing) continue;
            const path = try store.blobPath(desc.digest);
            const file_obj = try store.dir.openFile(out.io, path, .{ .follow_symlinks = false });
            defer file_obj.close(out.io);
            try out.file(path, file_obj);
        }
    }

    fn emitIndex(out: Output, store: *Store, top_digest: Bytes, top_raw: Bytes, entries: []const Descriptor, name: Bytes) !void {
        const arena = store.arena;
        const top_doc = try store.document(top_raw);
        if (out.dir) |d| try d.createDirPath(out.io, "blobs/sha256");
        try out.bytes("oci-layout", layout);
        const outer = .{ .schemaVersion = @as(u8, 2), .mediaType = "application/vnd.oci.image.index.v1+json", .manifests = .{.{
            .mediaType = top_doc.mediaType orelse "application/vnd.oci.image.index.v1+json",
            .digest = top_digest,
            .size = top_raw.len,
            .annotations = .{ .@"org.opencontainers.image.ref.name" = name },
        }} };
        try out.bytes("index.json", try std.json.Stringify.valueAlloc(arena, outer, .{ .emit_null_optional_fields = false }));
        var seen = std.StringHashMap(void).init(arena);
        _ = try seen.put(top_digest, {});
        try out.bytes(try store.blobPath(top_digest), top_raw);
        var reader = store.*;
        reader.target = null;
        for (entries) |entry| {
            const img = try reader.inspect(entry.digest);
            if (!(try seen.getOrPut(img.manifest_digest)).found_existing) {
                const m_raw = try reader.metadata(.manifests, img.manifest_digest, null);
                try out.bytes(try store.blobPath(img.manifest_digest), m_raw);
            }
            if (!(try seen.getOrPut(img.config_digest)).found_existing) {
                const cfg_path = try store.blobPath(img.config_digest);
                const cfg_file = try store.dir.openFile(out.io, cfg_path, .{ .follow_symlinks = false });
                defer cfg_file.close(out.io);
                try out.file(cfg_path, cfg_file);
            }
            for (img.layers) |desc| {
                if ((try seen.getOrPut(desc.digest)).found_existing) continue;
                const l_path = try store.blobPath(desc.digest);
                const l_file = try store.dir.openFile(out.io, l_path, .{ .follow_symlinks = false });
                defer l_file.close(out.io);
                try out.file(l_path, l_file);
            }
        }
    }
};

fn multiIndexIfComplete(store: *Store) !?struct { digest: Bytes, raw: Bytes, entries: []const Descriptor } {
    const ref = store.client.?.ref;
    const digest = if (mem.startsWith(u8, ref.selector, "sha256:")) ref.selector else blk: {
        const canonical = try ref.canonical(store.arena);
        const key = Content.hash(canonical);
        break :blk store.dir.readFileAlloc(store.io, try store.arena.print("refs/{s}", .{key[7..]}), store.arena, .limited(72)) catch |err| switch (err) {
            error.FileNotFound => return error.ImageNotCached,
            else => return err,
        };
    };
    const raw = try store.metadata(.manifests, digest, null);
    const doc = try store.document(raw);
    const entries = doc.manifests orelse return null;
    if (entries.len == 0) return .{ .digest = digest, .raw = raw, .entries = entries };
    for (entries) |entry| {
        store.dir.access(store.io, try store.blobPath(entry.digest), .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    }
    return .{ .digest = digest, .raw = raw, .entries = entries };
}

fn write(init: std.process.Init, name: Bytes, path: Bytes, format: Format, target: ?image.Platform) !u8 {
    const io = init.io;
    var store = try @import("distribution.zig").local(init, name);
    defer store.close();
    const multi = if (target == null and format != .docker) try multiIndexIfComplete(&store) else null;
    var single: ?image.Image = null;
    if (multi == null) {
        store.target = target orelse image.Platform{};
        single = try store.resolve();
    }
    const display = try store.client.?.ref.canonical(store.arena);
    const parent = if (eq(path, "-")) null else try files.outputParent(init, path, false);
    defer if (parent) |dir| dir.close(io);
    const dest_name = std.fs.path.basename(path);
    if (format == .@"oci-dir") {
        if (eq(path, "-")) return error.OutputDirectoryRequired;
        const stage = try store.arena.print("{s}.partial-{s}", .{ dest_name, try files.nonce(init) });
        try parent.?.createDir(io, stage, .fromMode(0o700));
        errdefer parent.?.deleteTree(io, stage) catch {};
        const dir = try parent.?.openDir(io, stage, .{ .follow_symlinks = false });
        defer dir.close(io);
        if (multi) |idx| {
            try (Output{ .io = io, .dir = dir }).emitIndex(&store, idx.digest, idx.raw, idx.entries, display);
        } else {
            try (Output{ .io = io, .dir = dir }).emit(&store, single.?, display, false);
        }
        try parent.?.renamePreserve(stage, parent.?, dest_name, io);
        return 0;
    }
    var dest = if (parent == null) null else try parent.?.createFileAtomic(io, dest_name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer if (dest) |*file| file.deinit(io);
    const output = if (dest) |file| file.file else Io.File.stdout();
    if (try output.isTty(io)) return error.RefuseBinaryTerminal;
    var buf: [65536]u8 = undefined;
    var writer = output.writerStreaming(io, &buf);
    var tar = std.tar.Writer{ .underlying_writer = &writer.interface };
    if (multi) |idx| {
        try (Output{ .io = io, .tar = &tar }).emitIndex(&store, idx.digest, idx.raw, idx.entries, display);
    } else {
        try (Output{ .io = io, .tar = &tar }).emit(&store, single.?, display, format == .docker);
    }
    try tar.finishPedantically();
    try writer.interface.flush();
    if (dest) |*file| try file.replace(io);
    return 0;
}

pub fn saveDigest(
    init: std.process.Init,
    store: *Store,
    digest: Bytes,
    display: Bytes,
    path: Bytes,
    docker: bool,
) !void {
    std.debug.assert(digest.len > 7);
    std.debug.assert(display.len > 0);
    std.debug.assert(path.len > 0);
    const io = init.io;
    const top_raw = try store.metadata(.manifests, digest, null);
    const top_doc = try store.document(top_raw);
    if (docker and top_doc.manifests != null) return error.DockerArchiveRequiresSingleImage;
    var reader = store.*;
    reader.target = null;
    const single = if (top_doc.manifests == null) try reader.inspect(digest) else null;
    const parent = if (eq(path, "-")) null else try files.outputParent(init, path, false);
    defer if (parent) |dir| dir.close(io);
    const dest_name = std.fs.path.basename(path);
    var dest = if (parent == null) null else try parent.?.createFileAtomic(io, dest_name, .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer if (dest) |*file| file.deinit(io);
    const output = if (dest) |file| file.file else Io.File.stdout();
    if (try output.isTty(io)) return error.RefuseBinaryTerminal;
    var buf: [65536]u8 = undefined;
    var writer = output.writerStreaming(io, &buf);
    var tar = std.tar.Writer{ .underlying_writer = &writer.interface };
    if (top_doc.manifests) |entries| {
        try (Output{ .io = io, .tar = &tar }).emitIndex(store, digest, top_raw, entries, display);
    } else {
        try (Output{ .io = io, .tar = &tar }).emit(store, single.?, display, docker);
    }
    try tar.finishPedantically();
    try writer.interface.flush();
    if (dest) |*file| try file.replace(io);
}

const Input = struct {
    store: *Store,
    dir: ?Dir = null,
    tag_filter: ?Bytes = null,
    objects: std.StringHashMapUnmanaged(Descriptor) = .empty,
    remaining: u64 = max_tar,

    fn safe(path: Bytes) !Bytes {
        var name = path;
        while (mem.cutPrefix(u8, name, "./")) |n| name = n;
        if (name.len == 0 or name.len > 4095) return error.UnsafeArchivePath;
        var components = mem.splitScalar(u8, name, '/');
        while (components.next()) |part| {
            if (part.len == 0 or eq(part, ".") or eq(part, "..") or mem.findScalar(u8, part, 0) != null) return error.UnsafeArchivePath;
        }
        return name;
    }

    fn readArchive(self: *Input, file: Io.File) !void {
        const io = self.store.io;
        const arena = self.store.arena;
        var reader = try Archive.open(file, true, max_tar);
        defer reader.close();
        while (try reader.next()) |entry| {
            if (reader.count > 4096) return error.TooManyEntries;
            if (entry.kind == .directory) {
                const dir = mem.trimEnd(u8, entry.name, "/");
                if (!eq(dir, ".")) _ = try safe(dir);
                continue;
            }
            if (entry.kind != .file) return error.UnsupportedArchiveEntry;
            const name = try safe(entry.name);
            if (self.objects.contains(name)) return error.DuplicateArchiveEntry;
            if (entry.size > image.max_compressed) return error.ContentTooLarge;
            const tmp = try self.store.temporary();
            defer tmp.close(io);
            try reader.copy(io, tmp, entry.size);
            const desc = try self.store.putFile("", tmp, entry.size);
            try self.objects.put(arena, try arena.dupe(u8, name), desc);
        }
    }

    fn get(self: *Input, path: Bytes, limit: usize) !Descriptor {
        const key = try safe(path);
        const io = self.store.io;
        if (self.dir) |dir| {
            const parent = try layer.openPath(io, dir, std.fs.path.dirname(key) orelse "", false);
            defer parent.close(io);
            const fd = try std.posix.openat(parent.handle, std.fs.path.basename(key), .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0);
            const file = Io.File{ .handle = fd, .flags = .{ .nonblocking = true } };
            defer file.close(io);
            const st = try file.stat(io);
            if (st.kind != .file or st.size > self.remaining or st.size > limit) return error.InvalidLayoutFile;
            const desc = try self.store.putFile("", file, @min(self.remaining, limit));
            self.remaining -= desc.size;
            return desc;
        }
        const desc = self.objects.get(key) orelse return error.MissingArchiveEntry;
        if (desc.size > limit) return error.ContentTooLarge;
        return desc;
    }

    fn bytes(self: *Input, path: Bytes) !Bytes {
        const obj = try self.get(path, image.max_json);
        return self.store.metadata(.blobs, obj.digest, obj.size);
    }

    fn fetch(self: *Input, expected: Descriptor, limit: usize) !void {
        const inline_bytes = try expected.decodeInlineData(self.store.arena, limit);
        const desc = self.get(try self.store.blobPath(expected.digest), limit) catch |err| switch (err) {
            error.FileNotFound, error.MissingArchiveEntry => {
                if (inline_bytes) |data| {
                    const put = try self.store.put(expected.mediaType, data);
                    if (!eq(put.digest, expected.digest)) return error.DigestMismatch;
                    return;
                }
                return err;
            },
            else => return err,
        };
        if (!eq(desc.digest, expected.digest)) return error.DigestMismatch;
        if (desc.size != expected.size) return error.SizeMismatch;
    }

    fn loadSingle(self: *Input, selected: Descriptor) !image.Image {
        try self.fetch(selected, image.max_json);
        const manifest = try self.store.document(try self.store.metadata(.manifests, selected.digest, selected.size));
        try self.fetch(manifest.config orelse return error.MissingConfig, image.max_json);
        var reader = self.store.*;
        reader.target = self.store.target;
        const img = try reader.inspect(selected.digest);
        for (img.layers) |desc| try self.fetch(desc, image.max_compressed);
        try @import("unpacked.zig").verify(self.store, img);
        return img;
    }

    fn loadEntry(self: *Input, entry: Descriptor, depth: u8) anyerror!Bytes {
        if (depth >= image.max_index_depth) return error.TooManyIndexLevels;
        if (image.Document.validManifest(entry.mediaType)) {
            return (try self.loadSingle(entry)).digest;
        }
        if (!image.Document.validIndex(entry.mediaType)) return error.UnsupportedManifest;
        try self.fetch(entry, image.max_json);
        const top = try self.store.document(try self.store.metadata(.manifests, entry.digest, entry.size));
        const nested = top.manifests orelse return error.InvalidLayout;
        if (self.store.target) |plat| {
            for (nested) |child| {
                const cp = child.platform orelse continue;
                if (cp.matches(plat) and image.Document.validManifest(child.mediaType)) {
                    return (try self.loadSingle(child)).digest;
                }
            }
            for (nested) |child| {
                if (!image.Document.validIndex(child.mediaType)) continue;
                if (child.platform) |cp| if (!cp.matches(plat)) continue;
                return self.loadEntry(child, depth + 1) catch |err| switch (err) {
                    error.NoMatchingPlatform => continue,
                    else => return err,
                };
            }
            return error.NoMatchingPlatform;
        }
        const saved_target = self.store.target;
        self.store.target = null;
        defer self.store.target = saved_target;
        for (nested) |child| {
            if (!image.Document.validManifest(child.mediaType) and !image.Document.validIndex(child.mediaType)) continue;
            _ = try self.loadEntry(child, depth + 1);
        }
        return entry.digest;
    }

    fn load(self: *Input, name: *?Bytes) !Bytes {
        if (self.dir == null and !self.objects.contains("oci-layout")) {
            const img = try self.docker(name);
            try @import("unpacked.zig").verify(self.store, img);
            return img.digest;
        }
        const arena = self.store.arena;
        const opts = std.json.ParseOptions{ .ignore_unknown_fields = true };
        const version = try std.json.parseFromSliceLeaky(struct { imageLayoutVersion: Bytes }, arena, try self.bytes("oci-layout"), opts);
        if (!eq(version.imageLayoutVersion, "1.0.0")) return error.InvalidLayout;
        const index = try self.bytes("index.json");
        const doc = try self.store.document(index);
        const manifests = doc.manifests orelse return error.InvalidLayout;
        if (manifests.len == 0) return error.InvalidLayout;
        const Names = struct { manifests: []const struct { digest: Bytes, annotations: ?struct { @"org.opencontainers.image.ref.name": ?Bytes = null } = null } };
        const labels = try std.json.parseFromSliceLeaky(Names, arena, index, opts);
        if (labels.manifests.len != manifests.len) return error.InvalidLayout;

        var filtered_entry: ?Descriptor = null;
        if (self.tag_filter) |want| {
            const suffix = if (mem.findAny(u8, want, ":/") == null) try arena.print(":{s}", .{want}) else null;
            for (manifests, labels.manifests) |entry, label| {
                const ref_name = if (label.annotations) |anno| anno.@"org.opencontainers.image.ref.name" orelse continue else continue;
                if (eq(ref_name, want)) {
                    filtered_entry = entry;
                    break;
                }
                if (filtered_entry == null and suffix != null and mem.endsWith(u8, ref_name, suffix.?)) {
                    filtered_entry = entry;
                }
            }
            if (filtered_entry == null) return error.ImageReferenceNotFound;
        }

        if (filtered_entry) |sel| {
            if (!image.Document.validManifest(sel.mediaType) and !image.Document.validIndex(sel.mediaType)) {
                return error.UnsupportedManifest;
            }
            if (name.* == null) {
                for (labels.manifests) |label| if (eq(label.digest, sel.digest)) {
                    if (label.annotations) |anno| name.* = anno.@"org.opencontainers.image.ref.name";
                    break;
                };
            }
            return self.loadEntry(sel, 0);
        }

        var runnable: std.ArrayList(Descriptor) = .empty;
        for (manifests) |m| {
            if (image.Document.validManifest(m.mediaType) or image.Document.validIndex(m.mediaType)) {
                try runnable.append(arena, m);
            }
        }
        if (runnable.items.len == 0) return error.UnsupportedManifest;

        if (runnable.items.len > 1) {
            for (runnable.items) |m| {
                if (m.platform == null) return error.TagRequired;
            }
            if (self.store.target == null) {
                for (runnable.items) |entry| {
                    var sub_input = self.*;
                    sub_input.store.target = null;
                    _ = try sub_input.loadEntry(entry, 0);
                }
                if (name.* == null) {
                    for (labels.manifests) |label| if (label.annotations) |anno| if (anno.@"org.opencontainers.image.ref.name") |ref_name| {
                        name.* = ref_name;
                        break;
                    };
                }
                const stored = try self.store.put(doc.mediaType orelse "application/vnd.oci.image.index.v1+json", index);
                return stored.digest;
            }
        }

        const selected = if (runnable.items.len == 1) runnable.items[0] else blk: {
            const plat = self.store.target.?;
            for (runnable.items) |entry| {
                if (image.Document.validManifest(entry.mediaType) and entry.platform.?.matches(plat)) break :blk entry;
            }
            for (runnable.items) |entry| {
                if (!image.Document.validIndex(entry.mediaType)) continue;
                if (entry.platform.?.matches(plat)) break :blk entry;
            }
            return error.NoMatchingPlatform;
        };
        if (name.* == null) {
            for (labels.manifests) |label| if (eq(label.digest, selected.digest)) {
                if (label.annotations) |anno| name.* = anno.@"org.opencontainers.image.ref.name";
                break;
            };
        }
        return self.loadEntry(selected, 0);
    }

    fn docker(self: *Input, name: *?Bytes) !image.Image {
        const arena = self.store.arena;
        const records = try std.json.parseFromSliceLeaky([]const Docker, arena, try self.bytes("manifest.json"), .{ .ignore_unknown_fields = true });
        if (records.len != 1) return error.ExpectedSingleImage;
        const record = records[0];
        if (name.* == null) if (record.RepoTags) |tags| {
            if (tags.len != 0) name.* = tags[0];
        };
        if (record.Layers.len > 128) return error.TooManyLayers;
        var config = try self.get(record.Config, image.max_json);
        config.mediaType = config_mime;
        const descriptors = try arena.alloc(Descriptor, record.Layers.len);
        for (record.Layers, descriptors) |path, *desc| {
            desc.* = try self.get(path, image.max_compressed);
            const file = try self.store.dir.openFile(self.store.io, try self.store.blobPath(desc.digest), .{ .follow_symlinks = false });
            defer file.close(self.store.io);
            desc.mediaType = try media(file, self.store.io);
        }
        const manifest = image.Document{ .schemaVersion = 2, .mediaType = manifest_mime, .config = config, .layers = descriptors };
        const obj = try self.store.put(manifest_mime, try std.json.Stringify.valueAlloc(arena, manifest, .{ .emit_null_optional_fields = false }));
        return self.store.inspect(obj.digest);
    }
};
