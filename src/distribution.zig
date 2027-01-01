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

pub fn dockerImageJson(init: std.process.Init, input: Bytes) !std.json.Value {
    const arena = init.arena.allocator();
    var store = try local(init, input);
    defer store.close();
    store.target = image.Platform{};
    const img = try store.resolve();
    const ref = store.client.?.ref;
    const canonical = try ref.canonical(arena);
    const repo_tag = try @import("transport.zig").dockerRepoTag(arena, canonical);
    const repo_base = if (mem.cutScalarLast(u8, repo_tag, ':')) |p| p[0] else repo_tag;
    const repo_no_digest = if (mem.cutScalar(u8, repo_base, '@')) |p| p[0] else repo_base;
    const repo_tags: []const Bytes = if (mem.startsWith(u8, ref.selector, "sha256:")) &.{} else &.{repo_tag};
    const repo_digests: []const Bytes = &.{try arena.print("{s}@{s}", .{ repo_no_digest, img.digest })};
    const doc = .{
        .Id = img.config_digest,
        .RepoTags = repo_tags,
        .RepoDigests = repo_digests,
        .Architecture = img.platform.architecture,
        .Os = img.platform.os,
        .Created = img.config.created orelse "",
        .Config = .{
            .Env = img.defaults.Env,
            .Cmd = img.defaults.Cmd,
            .Entrypoint = img.defaults.Entrypoint,
            .WorkingDir = img.defaults.WorkingDir orelse "",
            .User = img.defaults.User orelse "",
            .Labels = img.defaults.Labels,
            .ExposedPorts = img.defaults.ExposedPorts,
        },
    };
    const raw = try std.json.Stringify.valueAlloc(arena, doc, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
}

pub fn inspectDockerImages(init: std.process.Init, targets: []const Bytes, fmt: ?Bytes) !u8 {
    const arena = init.arena.allocator();
    const tmpl_mod = @import("template.zig");
    var items: std.ArrayList(std.json.Value) = .empty;
    for (targets) |target| {
        const val = dockerImageJson(init, target) catch |err| {
            if (err == error.ImageNotCached) {
                std.debug.print("Error: No such image: {s}\n", .{target});
                return 1;
            }
            return err;
        };
        try items.append(arena, val);
    }
    if (fmt) |tmpl| {
        var out = Io.Writer.Allocating.init(arena);
        for (items.items) |item| {
            try out.writer.writeAll(try tmpl_mod.render(arena, tmpl, .{ .root = item }));
            try out.writer.writeByte('\n');
        }
        try Io.File.stdout().writeStreamingAll(init.io, out.written());
        return 0;
    }
    return files.json(init, items.items);
}

pub fn inspectCmd(init: std.process.Init, args: []const Bytes, docker_mode: bool) !u8 {
    const arena = init.arena.allocator();
    var fmt: ?Bytes = null;
    var targets: std.ArrayList(Bytes) = .empty;
    var passthrough = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try Options.value(args, &i, "--format") orelse try Options.value(args, &i, "-f")) |v| {
            fmt = v;
        } else if (eq(a, "--remote") or eq(a, "--raw") or eq(a, "--config") or eq(a, "--platform") or mem.startsWith(u8, a, "--platform=")) {
            passthrough = true;
        } else if (mem.startsWith(u8, a, "-")) {
            return error.Usage;
        } else {
            try targets.append(arena, a);
        }
    }
    if (passthrough or (!docker_mode and fmt == null)) {
        return run(init, "inspect", args);
    }
    if (targets.items.len == 0) return error.Usage;
    return inspectDockerImages(init, targets.items, fmt);
}

pub fn run(init: std.process.Init, cmd: Bytes, args: []const Bytes) !u8 {
    const arena = init.arena.allocator();
    const pull = eq(cmd, "pull");
    const history = eq(cmd, "history");
    var platform: ?image.Platform = null;
    var format: ?image.Schema = null;
    var policy_path: ?Bytes = null;
    var remote_inspect = false;
    var raw_inspect = false;
    var config_inspect = false;
    var json = false;
    var name: ?Bytes = null;
    var dest: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (try Options.value(args, &i, "--platform")) |v| {
            platform = try image.Platform.parse(v);
        } else if (eq(cmd, "push") and mem.startsWith(u8, arg, "--format")) {
            const v = (try Options.value(args, &i, "--format")) orelse return error.Usage;
            format = std.meta.stringToEnum(image.Schema, v) orelse return error.InvalidImageFormat;
        } else if (pull and mem.startsWith(u8, arg, "--policy")) {
            policy_path = (try Options.value(args, &i, "--policy")) orelse return error.Usage;
        } else if (eq(cmd, "inspect") and eq(arg, "--remote")) {
            remote_inspect = true;
        } else if (eq(cmd, "inspect") and eq(arg, "--raw")) {
            raw_inspect = true;
        } else if (eq(cmd, "inspect") and eq(arg, "--config")) {
            config_inspect = true;
        } else if (eq(arg, "--json")) {
            json = true;
        } else if (mem.startsWith(u8, arg, "-")) return error.Usage else if (name == null) {
            name = arg;
        } else if (eq(cmd, "tag") and dest == null) {
            dest = arg;
        } else return error.Usage;
    }
    const input = name orelse return error.Usage;
    if (eq(cmd, "inspect") and (remote_inspect or raw_inspect or config_inspect or mem.startsWith(u8, input, "docker://"))) {
        if (!remote_inspect and !mem.startsWith(u8, input, "docker://")) {
            var local_store = try local(init, input);
            defer local_store.close();
            local_store.target = platform orelse image.Platform{};
            if (local_store.resolve()) |img| {
                if (config_inspect) {
                    const cfg_raw = try local_store.metadata(.blobs, img.config_digest, null);
                    return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, cfg_raw, "\r\n")});
                }
                const man_raw = try local_store.metadata(.manifests, if (platform == null) img.digest else img.manifest_digest, null);
                return files.stdout(init, "{s}\n", .{mem.trimEnd(u8, man_raw, "\r\n")});
            } else |err| if (err != error.ImageNotCached) return err;
        }
        return @import("skopeo.zig").inspectRemote(init, input, platform, raw_inspect, config_inspect);
    }
    if (pull) {
        return runVerifiedPull(init, input, platform, policy_path, json);
    }
    if (eq(cmd, "push") and platform == null) {
        const dst_ref = try registry.Reference.parse(arena, input);
        if (mem.startsWith(u8, dst_ref.selector, "sha256:")) return error.TagRequired;
        var edit_store = try local(init, input);
        defer edit_store.close();
        const canonical = try dst_ref.canonical(arena);
        const key = Content.hash(canonical);
        const top_digest = edit_store.dir.readFileAlloc(init.io, try arena.print("refs/{s}", .{key[7..]}), arena, .limited(72)) catch |err| switch (err) {
            error.FileNotFound => return error.ImageNotCached,
            else => return err,
        };
        return @import("manifest.zig").pushAny(init, &edit_store, top_digest, dst_ref, format, json);
    }
    var store = try local(init, input);
    defer store.close();
    store.target = platform orelse image.Platform{};
    const img = try store.resolve();
    const ref = store.client.?.ref;
    if (eq(cmd, "tag")) {
        const to = try registry.Reference.parse(arena, dest orelse return error.Usage);
        if (mem.startsWith(u8, to.selector, "sha256:")) return error.TagRequired;
        try store.tag(to, img.digest);
        return files.stdout(init, "{s}\n", .{try to.canonical(arena)});
    }
    if (eq(cmd, "push")) {
        const dst_ref = store.client.?.ref;
        if (mem.startsWith(u8, dst_ref.selector, "sha256:")) return error.TagRequired;
        return @import("manifest.zig").pushAny(init, &store, img.manifest_digest, dst_ref, format, json);
    }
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

pub fn uploadBlob(store: *image.Store, base: Bytes, desc: image.Descriptor) !bool {
    return uploadBlobFrom(store, base, desc, null);
}

pub fn uploadBlobFrom(store: *image.Store, base: Bytes, desc: image.Descriptor, mount_from: ?Bytes) !bool {
    if (desc.isNonDistributable()) return false;
    const file = try store.dir.openFile(store.io, try store.blobPath(desc.digest), .{ .follow_symlinks = false });
    defer file.close(store.io);
    return uploadLocalFile(&store.client.?, base, file, desc.size, desc.digest, mount_from);
}

fn appendDigestQuery(arena: mem.Allocator, uri: std.Uri, digest: Bytes) !std.Uri {
    const raw = try arena.print("{f}", .{uri});
    if (mem.findScalar(u8, raw, '#') != null) return error.InvalidUploadLocation;
    const target = try arena.print("{s}{c}digest={s}", .{ raw, if (mem.findScalar(u8, raw, '?') != null) @as(u8, '&') else '?', digest });
    var buf = try arena.alloc(u8, target.len + 256);
    @memcpy(buf[0..target.len], target);
    return uri.resolveInPlace(target.len, &buf);
}

fn resolveUploadLocation(arena: mem.Allocator, base_uri: std.Uri, loc: Bytes) !std.Uri {
    if (mem.findScalar(u8, loc, '#') != null) return error.InvalidUploadLocation;
    var buf = try arena.alloc(u8, loc.len + 8192);
    @memcpy(buf[0..loc.len], loc);
    return base_uri.resolveInPlace(loc.len, &buf);
}

pub fn uploadLocalFile(client: *registry.Client, base: Bytes, file: std.Io.File, size: u64, digest: Bytes, mount_from: ?Bytes) !bool {
    const arena = client.arena;
    const blob = try std.Uri.parse(try arena.print("{s}/blobs/{s}", .{ base, digest }));
    const check = try client.request(.HEAD, blob, null, "", false);
    if (check.status == .ok) {
        if (check.digest) |d| if (!eq(d, digest)) return error.DigestMismatch;
        return false;
    }
    if (check.status != .not_found) return error.RegistryBlobCheckFailed;

    var post_uri: std.Uri = undefined;
    var post: registry.Client.Reply = undefined;
    var mounted = false;
    if (mount_from) |src_repo| {
        if (!eq(src_repo, client.ref.repository)) {
            const src_comp = std.Uri.Component{ .raw = src_repo };
            post_uri = try std.Uri.parse(try arena.print("{s}/blobs/uploads/?mount={s}&from={f}", .{
                base, digest, std.fmt.alt(src_comp, .formatEscaped),
            }));
            post = try client.requestOpts(.POST, post_uri, .{ .data = "" }, "", false, .{ .mount_from = src_repo });
            if (post.status == .created) {
                if (post.digest) |d| if (!eq(d, digest)) return error.DigestMismatch;
                return false;
            }
            if (post.status != .accepted) return error.RegistryUploadRejected;
            mounted = true;
        }
    }
    if (!mounted) {
        post_uri = try std.Uri.parse(try arena.print("{s}/blobs/uploads/", .{base}));
        post = try client.request(.POST, post_uri, .{ .data = "" }, "", false);
        if (post.status != .accepted) return error.RegistryUploadRejected;
    }
    const loc = post.location orelse return error.MissingUploadLocation;
    var active_uri: ?std.Uri = try resolveUploadLocation(arena, post_uri, loc);
    errdefer if (active_uri) |u| client.cancelUpload(u);

    if (post.oci_chunk_min_length) |min_len| {
        if (size > 0) {
            const chunk_size: usize = @intCast(@min(@max(min_len, 64 * 1024), 4 * 1024 * 1024));
            const chunk_buf = try arena.alloc(u8, chunk_size);
            var offset: u64 = 0;
            while (offset < size) {
                const want: usize = @intCast(@min(size - offset, chunk_size));
                const n = try file.readPositionalAll(client.http.io, chunk_buf[0..want], offset);
                if (n != want) return error.SizeMismatch;
                const end = offset + n - 1;
                const range_hdr = try arena.print("{d}-{d}", .{ offset, end });
                const patch = try client.requestOpts(
                    .PATCH,
                    active_uri.?,
                    .{ .data = chunk_buf[0..n] },
                    "application/octet-stream",
                    false,
                    .{
                        .allow_foreign_host = true,
                        .extra_headers = &.{.{ .name = "Content-Range", .value = range_hdr }},
                    },
                );
                if (patch.status != .accepted) return error.RegistryBlobUploadFailed;
                if (patch.range) |r| {
                    const expect_suffix = try arena.print("-{d}", .{end});
                    if (!mem.endsWith(u8, mem.trim(u8, r, " \t"), expect_suffix)) return error.InvalidRegistryRange;
                }
                if (patch.location) |next_loc| {
                    active_uri = try resolveUploadLocation(arena, active_uri.?, next_loc);
                }
                offset += n;
            }
            const close_uri = try appendDigestQuery(arena, active_uri.?, digest);
            const put = try client.requestOpts(.PUT, close_uri, .{ .data = "" }, "", false, .{ .allow_foreign_host = true });
            if (put.status != .created) return error.RegistryBlobUploadFailed;
            if (put.digest) |d| if (!eq(d, digest)) return error.DigestMismatch;
            active_uri = null;
            return true;
        }
    }

    const put_uri = try appendDigestQuery(arena, active_uri.?, digest);
    const put = try client.requestOpts(.PUT, put_uri, .{ .blob = .{ .file = file, .size = size } }, "application/octet-stream", false, .{ .allow_foreign_host = true });
    if (put.status != .created) return error.RegistryBlobUploadFailed;
    if (put.digest) |d| if (!eq(d, digest)) return error.DigestMismatch;
    active_uri = null;
    return true;
}

fn runVerifiedPull(init: std.process.Init, raw_input: Bytes, platform: ?image.Platform, policy_path: ?Bytes, json: bool) !u8 {
    const arena = init.arena.allocator();
    const clean = mem.cutPrefix(u8, raw_input, "docker://") orelse raw_input;
    var store = try image.Store.open(init, clean, .always);
    defer store.close();
    store.target = platform orelse image.Platform{};
    store.policy_path = policy_path;
    const img = try store.resolve();
    const ref = store.client.?.ref;
    const pin = try arena.print("{s}/{s}@{s}", .{ ref.host, ref.repository, img.digest });
    if (json) return files.json(init, .{ .reference = pin, .digest = img.digest, .platform = img.platform });
    return files.stdout(init, "{s}\n", .{pin});
}
